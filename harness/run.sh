#!/usr/bin/env bash
# =============================================================================
#  🚀 DockerComposeDeploymentServer – Mock-Harness
#  Testet install/doco-cd.sh End-to-End gegen gemockte Proxmox-/Docker-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pveam/pvesm/qm/curl/apt/docker/systemctl/ip/hostname/getent als Mocks (Fakebin)
#   - Inner-Script läuft ECHT (nur Pfade auf Mock-Root umgeschrieben, Docker &
#     systemctl gemockt) – inkl. Bootstrap-Reihenfolge (nacktes Debian: kein
#     curl, kein docker → apt "installiert" curl, get.docker.com docker)
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="/home/phil/Proxmox-Scripts/DocoCD-Proxmox/install/doco-cd.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/dococd-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"                       # Mock-Status (ct_list, Calls, Hebel)
HOSTBIN="$MK/bin-host"               # Mocks für das HOST-Script
INNERBIN="$MK/bin-inner"             # Mocks für pct-exec (im CT)
CASES="$MK/cases"; mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" \
    "$MK/etc" "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
CT_IP="10.120.5.42"
VER="0.143.0"
TMPL="debian-13-standard_13.6-1_amd64.tar.zst"
TMPL_ARM="debian-13-standard_13.6-1_arm64.tar.zst"

echo "$CT_IP" > "$HS/ct_ip"
: > "$HS/ct_list"                    # Zeilen: "VMID Status [Lock] Name(=Name letztes Feld)"
: > "$HS/qm_list"
echo "getent_mode=ok" > "$HS/getent_mode"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht (korrekt): $1"; fi
}
assert_file() {
    if [[ -f "$1" ]]; then pass "Datei: $1"
    else fail "Datei fehlt: $1"; fi
}
assert_dir() {
    if [[ -d "$1" ]]; then pass "Verzeichnis: $1"
    else fail "Verzeichnis fehlt: $1"; fi
}
assert_perm() {
    local got
    got=$(stat -c %a "$1" 2>/dev/null || true)
    if [[ "$got" == "$2" ]]; then pass "Rechte $1 = $got"
    else fail "Rechte $1 = ${got:-?}, erwartet $2"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$(basename "$1") matcht: $2"
    else fail "$(basename "$1") matcht NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_calls() { # COUNT needle in calls.log (host-mocks: pct/systemctl/apt/pvesm)
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_docker() { # COUNT needle in docker_calls.log (docker compose …)
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"
    else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() { # needle darf NICHT in calls.log vorkommen
    if /bin/grep -qF -- "$1" "$HS/calls.log" 2>/dev/null; then fail "Call vorhanden (sollte nicht): $1"
    else pass "Call fehlt (korrekt): $1"; fi
}

# ── Mock-Umgebung bauen (env -i: Profil-Funktionen wie grep→ugrep meiden) ──
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() { # echte Binaries per Symlink verfügbar halten (Shadowing via PATH-Reihenfolge)
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id uname hostname
ln -sf "$MK/mock-curl"  "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"   "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm" "$HOSTBIN/pvesm"
ln -sf "$MK/mock-qm"    "$HOSTBIN/qm"
ln -sf "$MK/mock-sleep" "$HOSTBIN/sleep"
ln -sf "$MK/mock-sleep" "$INNERBIN/sleep"

# ── Inner-Fakebin: nacktes Debian simulieren (KEIN curl, KEIN docker) ──────
# PATH im Inner ist AUSSCHLIESSLICH $INNERBIN (kein /usr/bin!) – sonst würde
# ein echtes curl/docker des Desktops das Bootstrap-Design aushebeln.
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64
ln -sf "$MK/mock-aptget"    "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-ip"        "$INNERBIN/ip"
ln -sf "$MK/mock-hostname"  "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"    "$INNERBIN/getent"

seed_inner_tools() { # simuliert bereits installiertes curl+docker+nginx (Update-Pfad)
    ln -sf "$MK/mock-curl"   "$INNERBIN/curl"
    ln -sf "$MK/mock-docker" "$INNERBIN/docker"
    ln -sf "$MK/mock-nginx"  "$INNERBIN/nginx"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/curl" "$INNERBIN/docker" "$INNERBIN/nginx"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = dirname davon
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    create)
        # pct create ID TEMPLATE --flags...
        echo "pct $*" >> "$HS/calls.log"
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"
        prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        # spawn_fail (Live-Fund ProxSmartHome CT 210): pct create --start meldet
        # gescheiterten Spawn NICHT über den Exit-Code – CT existiert, bleibt
        # aber gestoppt, Exit trotzdem 0 (sync_wait-Fehler nur auf stderr).
        if [[ -f "$HS/spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2
            /bin/sed -i "s|^$id .*|$id stopped $hostname|" "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            exit 0
        fi
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname"
        exit 0 ;;
    push)
        src="$1"; dst="$2"; shift 2
        mkdir -p "$MK$(dirname "$dst")"
        # Inner-Script: /etc/ und /tmp/-Pfade auf Mock-Root umschreiben.
        # Reihenfolge WICHTIG: /tmp zuerst – die /etc-Ersetzung injiziert selbst
        # ein /tmp/ (Mock-Root liegt unter /tmp) und würde doppelt umgeschrieben.
        /bin/sed -e "s|/tmp/|$MK/tmp/|g" -e "s|/etc/|$MK/etc/|g" "$src" > "$MK$dst"
        exit 0 ;;
    exec)
        # pct exec ID -- env K=V... cmd...   (Grube 10: gestoppter CT → Exit 255)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then
            echo "mock: exec erzwingt Fehler" >&2
            exit 255
        fi
        # Quoted-Heredoc: INNERBIN erst zur LAUFZEIT ableiten ($MK = dirname($HS))
        INNERBIN="$MK/bin-inner"
        # Pfad-Umschreibung: Kommando-Args UND env-Args (Mock-Root).
        # /etc auch umschreiben – sonst schreibt der DNS-Fallback des Installers
        # ins echte /etc der Sandbox!
        rewrite_path() {
            local a="$1"
            a="${a//\/opt\/doco-cd/$MK/opt/doco-cd}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/var\/log/$MK/var/log}"
            a="${a//\/etc\//$MK/etc/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do
            newargs+=("$(rewrite_path "$a")")
        done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do
            newenvs+=("$(rewrite_path "$a")")
        done
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    enter|config|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex|set)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
# qm-Mock: VM-IDs getrennt von CT-IDs (find_free_id muss beide beachten)
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
case "${1:-}" in
    list)
        printf '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'
        [[ -s "$HS/qm_list" ]] && cat "$HS/qm_list"
        exit 0 ;;
    status)
        if [[ -f "$HS/qm_${2:-}.status" ]]; then exit 0; else exit 2; fi ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
# pvesm-Mock: liefert Storage-Tabelle (KiB, wie PVE 9). Zeilen überschreibbar
# über $HARNESS_STATE/pvesm_rows (body ohne Header).
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
printf 'Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %%\n'
if [[ -f "$HS/pvesm_rows" ]]; then
    cat "$HS/pvesm_rows"
else
    # Default wie ProxSmartHome 2026-12-21: local (dir) 7.9 GB frei,
    # local-lvm (lvmthin) 32.6 GB frei von 157.5 GB → 25 %-Reserve (39.4 GB)
    # NICHT erfüllt → Auto-Wahl muss local (dir) nehmen (6 GB ≤ 7.9 GB).
    printf 'local             dir     active        71126168        59214540         8252876   83.25%%\n'
    printf 'local-lvm     lvmthin     active       165195776       131049809        34145966   79.33%%\n'
fi
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
TMPL="debian-13-standard_13.6-1_amd64.tar.zst"
TMPL_ARM="debian-13-standard_13.6-1_arm64.tar.zst"
case "${1:-}" in
    list)
        if [[ -f "$HS/template_downloaded" && ! -f "$HS/pveam_empty" ]]; then
            printf 'NAME                                                         SIZE\n'
            echo "local:vztmpl/$TMPL  123.93MB"
            # Decoy (Live-Fund ProxSmartHome CT 210): Cache kann BEIDE Archs halten
            [[ -f "$HS/pveam_both_arch" ]] && echo "local:vztmpl/$TMPL_ARM  123.93MB"
        fi
        exit 0 ;;
    available)
        if [[ ! -f "$HS/pveam_empty" ]]; then
            echo "system          local:vztmpl/$TMPL  123.93MB"
            [[ -f "$HS/pveam_both_arch" ]] && echo "system          local:vztmpl/$TMPL_ARM  123.93MB"
        fi
        exit 0 ;;
    update)   exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        touch "$HS/templates/$3"
        touch "$HS/template_downloaded"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: GitHub-Release-API, get.docker.com-Stub, Health-/HTTP-Checks → 200/302/503/401/000
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
url=""; outfile=""
prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    case "$a" in http://*|https://*) url="$a" ;; esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://api.github.com/repos/kimdre/doco-cd/releases/latest)
        if [[ -f "$HS/gh_api_fail" ]]; then exit 22; fi
        tag="v0.144.0"
        [[ -f "$HS/gh_release_tag" ]] && tag=$(cat "$HS/gh_release_tag")
        printf '{"tag_name":"%s"}\n' "$tag"
        exit 0 ;;
    https://api.github.com/repos/kimdre/doco-cd/releases*)
        if [[ -f "$HS/gh_api_fail" ]]; then exit 22; fi
        tag="v0.144.0"; prev="v0.143.0"
        [[ -f "$HS/gh_release_tag" ]] && tag=$(cat "$HS/gh_release_tag")
        [[ -f "$HS/gh_release_prev" ]] && prev=$(cat "$HS/gh_release_prev")
        printf '[\n  {"tag_name":"%s"},\n  {"tag_name":"%s"},\n  {"tag_name":"v0.142.0"}\n]\n' "$tag" "$prev"
        exit 0 ;;
    https://ghcr.io/token?scope=repository:kimdre/doco-cd:pull)
        if [[ -f "$HS/ghcr_token_fail" ]]; then exit 22; fi
        printf '{"token":"mocktoken"}\n'
        exit 0 ;;
    https://ghcr.io/v2/kimdre/doco-cd/manifests/*)
        mtag="${url##*/}"
        code="404"
        if [[ -f "$HS/ghcr_no_images" ]]; then
            code="404"
        elif [[ -f "$HS/ghcr_all_ok" ]]; then
            code="200"
        elif [[ "$mtag" == "0.144.0" ]]; then
            if [[ -f "$HS/ghcr_has_0144" ]]; then code="200"; fi
        elif [[ "$mtag" == "0.143.0" || "$mtag" == "0.142.0" ]]; then
            code="200"
        fi
        echo "$code"
        exit 0 ;;
    https://get.docker.com)
        # get.docker.com-Stub: "installiert" docker + compose-plugin (Mock)
        [[ -n "$outfile" ]] || { echo "curl mock: get.docker.com ohne -o" >&2; exit 1; }
        cat > "$outfile" <<'STUB'
#!/usr/bin/env bash
# get.docker.com-Mock-Stub: installiert docker-CLI + compose-plugin
INNERBIN_DIR="${MKROOT:?MKROOT fehlt}/bin-inner"
ln -sf "$MKROOT/mock-docker" "$INNERBIN_DIR/docker" 2>/dev/null
exit 0
STUB
        chmod +x "$outfile"
        exit 0 ;;
esac

# Health-/HTTP-Checks (2xx/3xx zählen beide als "antwortet")
code="200"
# Startseite "/" liefert per nginx einen Redirect auf /docs/ (302)
if [[ "$url" =~ ^http://[^/]+:[0-9]+/$ ]]; then code="302"; fi
if [[ -n "${MKROOT:-}" ]]; then
    # Inner-Ebene (Setup-Health-Checks + Verifikation über pct exec)
    if [[ "$url" == *"/v1/health"* ]]; then
        [[ -f "$HS/fail_health" ]] && code="000"
        [[ -f "$HS/health_503" ]] && code="503"
    fi
    if [[ "$url" == *"/v1/api/projects"* && -f "$HS/fail_api" ]]; then
        code="401"
    fi
    [[ "$url" == *"/docs/"* && -f "$HS/fail_docs" ]] && code="000"
    [[ "$url" == *"/metrics"* && -f "$HS/fail_metrics" ]] && code="000"
else
    # Host-Ebene (Erreichbarkeit vom Proxmox-Host auf CT-IP)
    if [[ -f "$HS/host_curl_fail" ]]; then code="000"; fi
    if [[ "$url" == *"/v1/health"* && -f "$HS/host_health_fail" ]]; then code="000"; fi
    if [[ "$url" == *"/docs/"* && -f "$HS/host_docs_fail" ]]; then code="000"; fi
fi
echo "$code"
[[ "$code" == "000" ]] && exit 7 || exit 0
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker_calls.log"
sub="${1:-}"
case "$sub" in
    --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
    info) exit 0 ;;
    compose)
        shift  # "compose"
        # globale Flags mit Werten überspringen (--project-directory DIR, --file F)
        while [[ "${1:-}" == --* ]]; do
            case "$1" in
                --project-directory|--file|-f) shift 2 ;;
                *) shift ;;
            esac
        done
        c="${1:-}"
        case "$c" in
            version) echo "Docker Compose version v2.39.2"; exit 0 ;;
            config)
                [[ -f "$HS/docker_config_fail" ]] && exit 1
                exit 0 ;;
            pull)   exit 0 ;;
            up)     touch "$HS/stack_up"; exit 0 ;;
            stop)   rm -f "$HS/stack_up"; exit 0 ;;
            ps)
                [[ -f "$HS/ps_empty" ]] && exit 0
                if [[ -f "$HS/stack_up" ]]; then
                    if [[ -f "$HS/doco_down" ]]; then
                        printf 'other running\n'
                    else
                        printf 'doco-cd running\n'
                    fi
                fi
                exit 0 ;;
            logs)   echo "mock-compose-log-line"; exit 0 ;;
            *)      exit 0 ;;
        esac ;;
    *) echo "mock-docker: $sub (ignored)"; exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
MKDIR_MOCK="$MK"
unitdir="$MKDIR_MOCK/etc/systemd/system"
sub="${1:-}"
case "$sub" in
    daemon-reload) exit 0 ;;
    enable)
        mkdir -p "$unitdir"; echo "${2:-}" >> "$HS/enabled_units"; exit 0 ;;
    start)
        if [[ "${2:-}" == "doco-cd" ]]; then
            [[ -f "$unitdir/doco-cd.service" ]] || { echo "mock: doco-cd.service fehlt" >&2; exit 1; }
            touch "$HS/doco_active"
        elif [[ "${2:-}" == "docker" ]]; then
            touch "$HS/docker_active"
        elif [[ "${2:-}" == "nginx" ]]; then
            touch "$HS/nginx_active"
        fi
        exit 0 ;;
    restart)
        if [[ "${2:-}" == "nginx" ]]; then touch "$HS/nginx_active"; fi
        exit 0 ;;
    stop)
        case "${2:-}" in
            doco-cd) rm -f "$HS/doco_active" ;;
            nginx)   rm -f "$HS/nginx_active" ;;
            *)       rm -f "$HS/docker_active" ;;
        esac
        exit 0 ;;
    is-active)
        svc="${3:-${2:-}}"
        if [[ "$svc" == "doco-cd" && -f "$HS/doco_active" ]]; then exit 0; fi
        if [[ "$svc" == "docker" && -f "$HS/docker_active" ]]; then exit 0; fi
        if [[ "$svc" == "nginx" && -f "$HS/nginx_active" ]]; then exit 0; fi
        exit 3 ;;
    status) echo "mock: ${2:-} active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP group default qlen 1000\n'
printf '    inet %s/24 scope global eth0\n       valid_lft forever preferred_lft forever\n' "$IP"
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_hostname_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "doco-cd"; exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
# DNS-Mock: ok | fail | flaky (jeder 4. failt) | fail_then_ok (9x fail, dann ok)
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(/bin/sed -n 's/^getent_mode=//p' "$HS/getent_mode")
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    flaky)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        if [[ $((n % 4)) -eq 0 ]]; then exit 2; fi
        exit 0 ;;
    fail_then_ok)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        # 9x fail → Loop bricht bei Try 10 ab → Fallback → Post-Check (Call 10) erfolgreich
        [[ "$n" -le 9 ]] && exit 2
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
# apt-Mock: installiert curl real in der Inner-Fakebin (Bootstrap-Reihenfolge)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        if [[ "$a" == "curl" && ! -e "$INNERBIN_DIR/curl" ]]; then
            ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl"
        fi
        if [[ "$a" == docker* && ! -e "$INNERBIN_DIR/docker" ]]; then
            ln -sf "$MK/mock-docker" "$INNERBIN_DIR/docker"
        fi
        if [[ "$a" == "nginx" && ! -e "$INNERBIN_DIR/nginx" ]]; then
            ln -sf "$MK/mock-nginx" "$INNERBIN_DIR/nginx"
        fi
    done
fi
exit 0
EOF

cat > "$MK/mock-nginx" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "nginx $*" >> "$HS/calls.log"
case "${1:-}" in
    -t)
        [[ -f "$MK/etc/nginx/sites-available/doco-cd" ]] || exit 1
        exit 0 ;;
    *) exit 0 ;;
esac
EOF

chmod +x "$MK"/mock-* "$MK"/bin-host/* "$MK"/bin-inner/* 2>/dev/null || true
# chmod auf Symlinks folgt dem Ziel – echte Binaries nicht anfassen; Mocks sind +x:
chmod +x "$MK"/mock-* 2>/dev/null || true

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS" "$MK/opt/doco-cd" "$MK/etc/systemd/system" "$MK/etc/dhcp" \
        "$MK/root/setup-inner.sh" "$MK/var/log/doco-cd-setup.log"
    mkdir -p "$HS" "$HS/templates" "$MK/etc/systemd/system" "$MK/etc/dhcp" \
        "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
    echo "$CT_IP" > "$HS/ct_ip"
    : > "$HS/ct_list"
    : > "$HS/qm_list"
    echo "getent_mode=ok" > "$HS/getent_mode"
    unseed_inner_tools   # Inner-Fakebin wieder auf "nacktes Debian" zurücksetzen
}
run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_env() { # Extra-Env als K=V vor den Script-Args, z. B. GIT_ACCESS_TOKEN=abc --id 210
    local -a envs=()
    while [[ "${1:-}" == *=* ]]; do envs+=("$1"); shift; done
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        ${envs[@]+"${envs[@]}"} \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_stdin() {
    local input="$1"; shift
    ( printf '%s\n' "$input" | unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_devnull() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c() { # ECHTES bash -c-Muster: Option wird als $0 geliefert
    # Wie `bash -c "$(wget -qLO - URL)" --status`: der Script-TEXT ist der -c-String,
    # "--status" belegt $0 (nicht $1!) – genau das muss der $0-Fallback erkennen.
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "--status" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c_dashdash() { # `bash -c "$script" -- --status`: $0 ist "--", Option in $1
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "--" "--status" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
seed_ct() { # laufender CT mit installiertem Stack
    reset_state
    echo "200 running doco-cd" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "doco-cd" > "$HS/ct_200.hostname"
    mkdir -p "$MK/opt/doco-cd/data" "$MK/etc/systemd/system" "$MK/etc" "$MK/var/log"
    seed_inner_tools
    touch "$HS/stack_up" "$HS/doco_active" "$HS/template_downloaded"
    touch "$HS/templates/$TMPL"
    touch "$MK/etc/systemd/system/doco-cd.service"
    cat > "$MK/opt/doco-cd/docker-compose.yaml" <<COMPOSESEED
name: doco-cd

services:
  doco-cd:
    container_name: doco-cd
    image: ghcr.io/kimdre/doco-cd:0.142.0
    restart: unless-stopped
COMPOSESEED
    cat > "$MK/opt/doco-cd/.env" <<ENVSEED
API_KEY=11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff
WEBHOOK_SECRET=ffeeddccbbaa00998877665544332211ffeeddccbbaa00998877665544332211
GIT_ACCESS_TOKEN=ghp_seedtoken123
GIT_AUTH_DOMAINS=- domains: [github.com]
CUSTOM_SETTING=keepme
ENVSEED
    chmod 600 "$MK/opt/doco-cd/.env"
}

ENV_PATH="$MK/opt/doco-cd/.env"
COMPOSE_PATH="$MK/opt/doco-cd/docker-compose.yaml"
POLL_PATH="$MK/opt/doco-cd/poll-config.yaml"
DATA_DIR="$MK/opt/doco-cd/data"
UNIT_PATH="$MK/etc/systemd/system/doco-cd.service"
NGINX_CONF="$MK/etc/nginx/sites-available/doco-cd"

echo "════════════════════════════════════════════════════════════"
echo " 🚀 DockerComposeDeploymentServer Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Grundlagen ════════════════
echo "── A. Argumente & Grundlagen"
t "--help: Optionen und Exit 0"
reset_state
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "doco-cd – Proxmox-Installer"
assert_out "--update"
assert_out "--repo-url"
assert_out "--metrics-port"
assert_out "GIT_ACCESS_TOKEN"

t "Unbekannte Option → die()"
reset_state
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "Ungültiger --port → die()"
reset_state
ec=$(run_installer --port abc); assert_exit 1 "$ec"
assert_out "Ungültiger Port: 'abc'"

t "Ungültiger --metrics-port → die()"
reset_state
ec=$(run_installer --metrics-port abc); assert_exit 1 "$ec"
assert_out "Ungültiger Metriken-Port: 'abc'"

t "--port == --metrics-port → die()"
reset_state
ec=$(run_installer --port 8080 --metrics-port 8080); assert_exit 1 "$ec"
assert_out "dürfen nicht identisch sein"

t "--port 18080 (intern reserviert) → die()"
reset_state
ec=$(run_installer --port 18080); assert_exit 1 "$ec"
assert_out "Port 18080 ist für den internen doco-cd-Proxy reserviert"

t "--metrics-port 18080 (intern reserviert) → die()"
reset_state
ec=$(run_installer --metrics-port 18080); assert_exit 1 "$ec"
assert_out "Port 18080 ist für den internen doco-cd-Proxy reserviert"

t "--version ungültig (Sonderzeichen/Spaces) → die()"
reset_state
ec=$(run_installer --version "0.144.0 rm -rf"); assert_exit 1 "$ec"
assert_out "Ungültige Versions-Pin-Angabe"

t "--repo-url ungültig (Shell-Zeichen) → die()"
reset_state
ec=$(run_installer --repo-url "http://x; rm -rf /"); assert_exit 1 "$ec"
assert_out "Ungültige --repo-url"

t "--repo-url mit Zeilenumbruch/YAML-Injection → die()"
reset_state
ec=$(run_installer --repo-url $'https://github.com/a/b.git\n- evil'); assert_exit 1 "$ec"
assert_out "Ungültige --repo-url"

t "--repo-branch ungültig → die()"
reset_state
ec=$(run_installer --repo-branch 'main;evil'); assert_exit 1 "$ec"
assert_out "Ungültiger --repo-branch"

t "--poll-interval zu klein → die()"
reset_state
ec=$(run_installer --poll-interval 5); assert_exit 1 "$ec"
assert_out "Ungültiges --poll-interval"

t "--rootfs 0 → die()"
reset_state
ec=$(run_installer --rootfs 0); assert_exit 1 "$ec"
assert_out "Ungültiger Wert für --rootfs"

t "bash -c-Muster: Option landet in \$0 (--status)"
reset_state
ec=$(run_installer_bash_c); assert_exit 0 "$ec"
assert_out "Status doco-cd"
assert_out "Kein Container mit Hostname 'doco-cd' gefunden"

t "bash -c mit -- Trenner: Option landet in \$1 (--status)"
reset_state
ec=$(run_installer_bash_c_dashdash); assert_exit 0 "$ec"
assert_out "Status doco-cd"
assert_out "Kein Container mit Hostname 'doco-cd' gefunden"

# ════════════════ B. Install End-to-End ════════════════
echo "── B. Install"
t "Install Default: voller Durchlauf (Auto-Storage local, Debian 13, Docker, doco-cd)"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local (7.9 GB frei)"
assert_out "Host-Architektur: amd64"
assert_out "Template: $TMPL (arch amd64)"
assert_out "Nächste freie CT-ID: 200"
assert_out "Container-IP: $CT_IP"
assert_out "DNS im Container funktioniert (3x bestätigt)"
assert_out "Release 0.144.0 hat (noch) kein ghcr-Image – prüfe ältere Version ..."
assert_out "Neueste verfügbare doco-cd-Version (GitHub-Release + ghcr-Image): 0.143.0"
assert_out "Ziel-Image: ghcr.io/kimdre/doco-cd:0.143.0"
assert_out "Service doco-cd läuft (systemctl is-active)"
assert_out "Compose-Service läuft (doco-cd)"
assert_out "nginx lauscht auf Port 8080 (Startseite → /docs/, Proxy → 127.0.0.1:18080)"
assert_out "Health antwortet (HTTP 200 auf Port 8080 /v1/health)"
assert_out "Startseite leitet auf /docs/ weiter (HTTP 302)"
assert_out "Startseite leitet weiter (HTTP 302 → /docs/)"
assert_out "REST-API-Key funktioniert (GET /v1/api/projects → HTTP 200)"
assert_out "Swagger-UI antwortet (HTTP 200 auf /docs/)"
assert_out "Metriken antworten (HTTP 200 auf Port 9120 /metrics)"
assert_out "Vom Host erreichbar: http://$CT_IP:8080/v1/health (HTTP 200)"
assert_out "🚀  doco-cd ist bereit!"
assert_out "http://$CT_IP:8080  → 302 /docs/ (Swagger-UI)"
assert_out "http://$CT_IP:8080/docs/"
assert_out "http://$CT_IP:9120/metrics"
assert_out "Status:    bash -c"
assert_out "Update:    bash -c"
assert_out "Deinstall: bash -c"
assert_out "Polling:        (nicht konfiguriert"
assert_fcontains "$HS/ct_200.create" "hostname doco-cd"
assert_fcontains "$HS/ct_200.create" "unprivileged 1"
assert_fcontains "$HS/ct_200.create" "features nesting=1,keyctl=1"
assert_fcontains "$HS/ct_200.create" "onboot 1"
assert_fcontains "$HS/ct_200.create" "cores 2"
assert_fcontains "$HS/ct_200.create" "memory 2048"
assert_fcontains "$HS/ct_200.create" "swap 1024"
assert_fcontains "$HS/ct_200.create" "rootfs local:6"
assert_fcontains "$HS/ct_200.create" "ip=dhcp,firewall=0"
assert_fcontains "$HS/ct_200.create" "TEMPLATE=local:vztmpl/$TMPL"
assert_calls 1 "apt-get install"
assert_calls 1 "https://get.docker.com"
assert_calls 1 "pveam"
assert_docker 1 "pull"
assert_docker 1 "up"
assert_file "$COMPOSE_PATH"
assert_fcontains "$COMPOSE_PATH" "name: doco-cd"
assert_fcontains "$COMPOSE_PATH" "container_name: doco-cd"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/kimdre/doco-cd:$VER"
assert_fcontains "$COMPOSE_PATH" "restart: unless-stopped"
assert_fcontains "$COMPOSE_PATH" 'env_file:
      - .env'
assert_fcontains "$COMPOSE_PATH" "HTTP_PORT: 80"
assert_fcontains "$COMPOSE_PATH" "METRICS_PORT: 9120"
assert_fcontains "$COMPOSE_PATH" 'OPENAPI_ENABLED: "true"'
assert_fcontains "$COMPOSE_PATH" 'MCP_ENABLED: "true"'
assert_fcontains "$COMPOSE_PATH" "API_KEYS: |"
# shellcheck disable=SC2016  # Absicht: Literal – ${API_KEY} darf hier NICHT expandieren
assert_fcontains "$COMPOSE_PATH" '- key: ${API_KEY}'
assert_fcontains "$COMPOSE_PATH" "role: full"
assert_fcontains "$COMPOSE_PATH" '"127.0.0.1:18080:80"'
assert_fcontains "$COMPOSE_PATH" '"9120:9120"'
assert_no_fcontains "$COMPOSE_PATH" '"8080:80"'
assert_file "$NGINX_CONF"
assert_fcontains "$NGINX_CONF" "listen 8080;"
assert_fcontains "$NGINX_CONF" "return 302 /docs/;"
assert_fcontains "$NGINX_CONF" "proxy_pass http://127.0.0.1:18080;"
assert_fcontains "$NGINX_CONF" "client_max_body_size 1m;"
assert_fcontains "$NGINX_CONF" 'proxy_set_header Host $host;'
assert_fcontains "$NGINX_CONF" 'proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;'
assert_fcontains "$NGINX_CONF" "proxy_buffering off;"
assert_calls 1 "nginx -t"
assert_fcontains "$HS/enabled_units" "nginx"
assert_fcontains "$COMPOSE_PATH" "/var/run/docker.sock:/var/run/docker.sock"
assert_fcontains "$COMPOSE_PATH" "./data:/data"
assert_fcontains "$COMPOSE_PATH" "cap_drop:
      - ALL"
assert_fcontains "$COMPOSE_PATH" "no-new-privileges:true"
assert_fcontains "$COMPOSE_PATH" "start_period: 15s"
assert_fcontains "$COMPOSE_PATH" "interval: 30s"
assert_no_fcontains "$COMPOSE_PATH" "POLL_CONFIG_FILE"
assert_no_fcontains "$COMPOSE_PATH" "poll-config.yaml"
assert_file "$ENV_PATH"
assert_perm "$ENV_PATH" 600
assert_fregex "$ENV_PATH" '^API_KEY=[0-9a-f]{64}$'
assert_fregex "$ENV_PATH" '^WEBHOOK_SECRET=[0-9a-f]{64}$'
assert_no_fcontains "$ENV_PATH" "GIT_ACCESS_TOKEN"
assert_dir "$DATA_DIR"
api_key=$(/bin/sed -n 's/^API_KEY=//p' "$ENV_PATH")
assert_out "$api_key"
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "Restart=always"
assert_fcontains "$UNIT_PATH" "RestartSec=15"
assert_fcontains "$UNIT_PATH" "ExecStart=/usr/bin/docker compose --project-directory /opt/doco-cd up --pull=missing"
assert_fcontains "$UNIT_PATH" "ExecStop=/usr/bin/docker compose --project-directory /opt/doco-cd stop"
assert_fcontains "$UNIT_PATH" "After=network-online.target docker.service"
assert_fcontains "$UNIT_PATH" "Requires=docker.service"
assert_fcontains "$UNIT_PATH" "WorkingDirectory=/opt/doco-cd"
assert_fcontains "$UNIT_PATH" "WantedBy=multi-user.target"
assert_fcontains "$HS/enabled_units" "doco-cd"
assert_file "$MK/root/setup-inner.sh"
assert_file "$MK/var/log/doco-cd-setup.log"

t "Install: ghcr hat Release-Image 0.144.0 → wählt 0.144.0 ohne Warnung"
reset_state
touch "$HS/ghcr_has_0144"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Neueste verfügbare doco-cd-Version (GitHub-Release + ghcr-Image): 0.144.0"
assert_no_out "hat (noch) kein ghcr-Image"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/kimdre/doco-cd:0.144.0"

t "Install --port 4545 --metrics-port 9200 (nginx lauscht auf 4545, doco-cd intern 18080)"
reset_state
ec=$(run_installer --port 4545 --metrics-port 9200); assert_exit 0 "$ec"
assert_fcontains "$NGINX_CONF" "listen 4545;"
assert_fcontains "$COMPOSE_PATH" '"127.0.0.1:18080:80"'
assert_fcontains "$COMPOSE_PATH" '"9200:9120"'
assert_no_fcontains "$COMPOSE_PATH" "4545"
assert_out "nginx lauscht auf Port 4545 (Startseite → /docs/, Proxy → 127.0.0.1:18080)"
assert_out "http://$CT_IP:4545  → 302 /docs/ (Swagger-UI)"
assert_out "http://$CT_IP:4545/docs/"
assert_out "http://$CT_IP:9200/metrics"

t "Install --version v0.143.0 (führendes v wird abgeschnitten)"
reset_state
ec=$(run_installer --version v0.143.0); assert_exit 0 "$ec"
assert_out "doco-cd-Version (fest vorgegeben): 0.143.0"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/kimdre/doco-cd:0.143.0"
assert_no_out "GitHub-Release"

t "Install --repo-url/--repo-branch/--poll-interval → poll-config + Compose-Mount"
reset_state
ec=$(run_installer --repo-url https://github.com/example/infra.git --repo-branch develop --poll-interval 300); assert_exit 0 "$ec"
assert_file "$POLL_PATH"
assert_fcontains "$POLL_PATH" "- url: 'https://github.com/example/infra.git'"
assert_fcontains "$POLL_PATH" "reference: 'develop'"
assert_fcontains "$POLL_PATH" "interval: 300"
assert_fcontains "$COMPOSE_PATH" "POLL_CONFIG_FILE: /config/poll-config.yaml"
assert_fcontains "$COMPOSE_PATH" "- ./poll-config.yaml:/config/poll-config.yaml:ro"
assert_out "Poll-Konfiguration geschrieben: https://github.com/example/infra.git (develop, 300s)"
assert_out "Polling:        https://github.com/example/infra.git"

t "Install: GIT_ACCESS_TOKEN aus Env → .env, nie in der Ausgabe"
reset_state
ec=$(run_installer_env GIT_ACCESS_TOKEN=ghp_supersecret123 --repo-url git@github.com:example/infra.git); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "GIT_ACCESS_TOKEN=ghp_supersecret123"
assert_fcontains "$ENV_PATH" "GIT_AUTH_DOMAINS=- domains: [github.com]"
assert_no_out "ghp_supersecret123"
assert_fcontains "$POLL_PATH" "- url: 'git@github.com:example/infra.git'"

t "Install: GIT_AUTH_DOMAINS aus Env (mehrere Hosts)"
reset_state
ec=$(run_installer_env GIT_ACCESS_TOKEN=ghp_tok GIT_AUTH_DOMAINS="- domains: [github.com, gitlab.example.com]" --repo-url https://gitlab.example.com/a/b.git); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "GIT_AUTH_DOMAINS=- domains: [github.com, gitlab.example.com]"

t "Install --ip/--gateway statische IP"
reset_state
echo "192.168.178.77" > "$HS/ct_ip"
ec=$(run_installer --ip 192.168.178.77/24 --gateway 192.168.178.1); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_200.create" "ip=192.168.178.77/24,gateway=192.168.178.1"
assert_out "http://192.168.178.77:8080"

t "Install: voller Host (local zu klein, Thin-Reserve knapp) → Thin-Fallback mit mind. 5 GB + Warnung"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
local             dir     active        71126168        64112248         3355168   90.14%
local-lvm     lvmthin     active       165195776       124755850        40439925   75.52%
ROWS
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool, 38.6 GB frei)"
assert_out "25-%-Reserve des Thin-Pools nicht erfüllt"
assert_fcontains "$HS/ct_200.create" "rootfs local-lvm:6"

t "Install: Thin-Pool mit genug Platz+Reserve → wird bevorzugt"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
local             dir     active        71126168        59214540         8252876   83.25%
local-lvm     lvmthin     active       200000000        20000000       180000000   10.00%
ROWS
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool, 171.7 GB frei)"
assert_fcontains "$HS/ct_200.create" "rootfs local-lvm:6"

t "Install: kein Storage hat genug Platz/Reserve → Abbruch VOR pct create"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
local             dir     active        71126168        68000000         5000000   95.00%
local-lvm     lvmthin     active       165195776       155000000        10195776   93.00%
ROWS
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Kein Storage hat genug freien Platz für 6 GB"
assert_out "pvesm status prüfen"
assert_no_calls "pct create"

t "Install --storage local-lvm (explizit) → Warnung, kein Auto-Check"
reset_state
ec=$(run_installer --storage local-lvm); assert_exit 0 "$ec"
assert_out "Storage 'local-lvm' explizit vorgegeben"
assert_fcontains "$HS/ct_200.create" "rootfs local-lvm:6"

t "Install --storage existiert nicht → die()"
reset_state
ec=$(run_installer --storage gibtsnicht); assert_exit 1 "$ec"
assert_out "Storage 'gibtsnicht' existiert nicht"

t "Install: Template nicht im Cache → pveam update + download"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Kein Debian-12/13-amd64-Template vorhanden – lade es herunter"
assert_calls 1 "pveam download local $TMPL"
assert_fcontains "$HS/ct_200.create" "TEMPLATE=local:vztmpl/$TMPL"

t "Install: arm64-Template im Cache (Decoy) → Arch-Filter wählt amd64"
reset_state
touch "$HS/pveam_both_arch" "$HS/template_downloaded"
touch "$HS/templates/$TMPL" "$HS/templates/$TMPL_ARM"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Host-Architektur: amd64"
assert_out "Template: $TMPL (arch amd64)"
assert_fcontains "$HS/ct_200.create" "TEMPLATE=local:vztmpl/$TMPL"
if /bin/grep -q "arm64" "$HS/ct_200.create"; then fail "arm64-Rootfs angelegt (sollte amd64 sein)"
else pass "create nur mit amd64-Template"; fi

t "Install: find_free_id überspringt belegte CT- und VM-IDs"
reset_state
touch "$HS/template_downloaded" "$HS/templates/$TMPL"
printf '200 running other\n202 stopped other2\n' > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
echo "other" > "$HS/ct_200.hostname"
echo "stopped" > "$HS/ct_202.status"
echo "other2" > "$HS/ct_202.hostname"
printf '201 VM  stopped  1024  32\n' > "$HS/qm_list"
touch "$HS/qm_201.status"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Nächste freie CT-ID: 203"
assert_file "$HS/ct_203.create"

t "Install: CT mit gleichem Hostname existiert → die() mit --update/--force"
reset_state
echo "200 running doco-cd" > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
echo "doco-cd" > "$HS/ct_200.hostname"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "existiert bereits"
assert_out "--update"
assert_out "--force"

t "Install --force: bestehender CT wird gelöscht und neu angelegt"
reset_state
echo "200 running doco-cd" > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
echo "doco-cd" > "$HS/ct_200.hostname"
seed_inner_tools
touch "$HS/template_downloaded" "$HS/templates/$TMPL"
ec=$(run_installer --force); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 200 --purge"
assert_out "lösche und lege neu an"
assert_fcontains "$HS/ct_200.create" "hostname doco-cd"

t "Install: pct create schlägt fehl → komplette Fehlerkette + --debug-Hinweis"
reset_state
touch "$HS/create_fail"
ec=$(run_installer); assert_exit 255 "$ec"
assert_out "Installationsfehler – Exit-Code 255"
assert_out "Fehlgeschlagener Befehl"
assert_out "--debug"
assert_out "Neu ausführen mit vollem bash -x-Trace"

t "Install: pct create Exit 0 trotz Spawn-Fail → die() mit --force-Hinweis (CT-210-Grube)"
reset_state
touch "$HS/spawn_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Container 200 startet nicht (pct create --start lief trotzdem Exit 0)"
assert_out "Template-Architektur passt nicht zum Host"
assert_out "Aufräumen: pct destroy 200 --purge"
assert_out "--force"

t "Install: GitHub-API tot → gepinnter Fallback 0.143.0 + Warnung"
reset_state
touch "$HS/gh_api_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Release-/Image-Abfrage fehlgeschlagen – nutze gepinnten Fallback 0.143.0"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/kimdre/doco-cd:0.143.0"

t "Install: kein ghcr-Image verfügbar → Fallback 0.143.0 + Warnung"
reset_state
touch "$HS/ghcr_no_images"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Release 0.144.0 hat (noch) kein ghcr-Image"
assert_out "Release 0.143.0 hat (noch) kein ghcr-Image"
assert_out "Release 0.142.0 hat (noch) kein ghcr-Image"
assert_out "Release-/Image-Abfrage fehlgeschlagen – nutze gepinnten Fallback 0.143.0"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/kimdre/doco-cd:0.143.0"

t "Install: DNS tot ohne Fallback-Erfolg → die() mit Diagnose"
reset_state
echo "getent_mode=fail" > "$HS/getent_mode"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "DNS im Container weiterhin ohne Funktion"
assert_out "Port 53"

t "Install: DNS flaky → Fallback aktiviert, Installation läuft durch"
reset_state
echo "getent_mode=fail_then_ok" > "$HS/getent_mode"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "DNS im Container defekt – schreibe Fallback-Nameserver"
assert_out "DNS-Fallback aktiv"
assert_out "🚀  doco-cd ist bereit!"

t "Install: Health tot (Inner-Die) → komplette Fehlerkette"
reset_state
touch "$HS/fail_health"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Health-Endpoint antwortet nicht"
assert_out "docker compose logs --tail 50 doco-cd"

t "Install: Health antwortet 503 → Fehler mit letztem Code"
reset_state
touch "$HS/health_503"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Health-Endpoint antwortet nicht (letzter HTTP-Code: 503)"

t "Install: REST-API-Key wird abgelehnt (401) → Verifikation schlägt fehl"
reset_state
touch "$HS/fail_api"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "REST-API-Key-Authentifizierung fehlgeschlagen (HTTP 401)"
assert_out "API_KEYS"

t "Install: Swagger-UI tot → nur Warnung, Installation grün"
reset_state
touch "$HS/fail_docs"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Swagger-UI antwortet nicht (HTTP 000 auf /docs/)"
assert_out "🚀  doco-cd ist bereit!"

t "Install: Metriken tot → nur Warnung, Installation grün"
reset_state
touch "$HS/fail_metrics"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Metriken antworten nicht (HTTP 000 auf Port 9120)"
assert_out "🚀  doco-cd ist bereit!"

t "Install: Compose-Service fehlt im Stack → die() mit Debug-Kette"
reset_state
touch "$HS/doco_down"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Compose-Service doco-cd fehlt oder ist nicht hochgekommen"
assert_out "--project-directory /opt/doco-cd ps -a"

t "Install: vom Host nicht erreichbar → Warnung, Installation grün"
reset_state
touch "$HS/host_curl_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP 000"
assert_out "🚀  doco-cd ist bereit!"

# ════════════════ C. Update ════════════════
echo "── C. Update"
t "--update: Secrets bleiben, Image-Pin wird auf neuestes verfügbares Release gezogen"
seed_ct
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_docker 1 "pull"
assert_docker 1 "up"
assert_out "Release 0.144.0 hat (noch) kein ghcr-Image – prüfe ältere Version ..."
assert_out "Neueste verfügbare doco-cd-Version (GitHub-Release + ghcr-Image): 0.143.0"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/kimdre/doco-cd:0.143.0"
assert_fcontains "$ENV_PATH" "API_KEY=11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff"
assert_fcontains "$ENV_PATH" "WEBHOOK_SECRET=ffeeddccbbaa00998877665544332211ffeeddccbbaa00998877665544332211"
assert_fcontains "$ENV_PATH" "GIT_ACCESS_TOKEN=ghp_seedtoken123"
assert_fcontains "$ENV_PATH" "CUSTOM_SETTING=keepme"
assert_perm "$ENV_PATH" 600
assert_out "Update abgeschlossen – .env (Secrets) und Daten unter /data blieben erhalten."
assert_out "🚀  doco-cd ist bereit!"

t "--update auf gestopptem CT → startet ihn selbst (Grube 10)"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_calls 1 "pct start 200"
assert_out "läuft nicht (Status: stopped) – starte ihn"

t "--update --version 0.141.0 → Compose mit neuem Pin"
seed_ct
ec=$(run_installer --update --version 0.141.0); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/kimdre/doco-cd:0.141.0"
assert_out "doco-cd-Version (fest vorgegeben): 0.141.0"

t "--update: ghcr hat 0.144.0 → Update zieht 0.144.0"
seed_ct
touch "$HS/ghcr_has_0144"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_no_out "hat (noch) kein ghcr-Image"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/kimdre/doco-cd:0.144.0"

t "--update: GitHub-API tot → bisheriger Pin bleibt erhalten"
seed_ct
touch "$HS/gh_api_fail"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "behalte bisherigen Image-Pin 0.142.0"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/kimdre/doco-cd:0.142.0"

t "--update --repo-url ersetzt poll-config.yaml + Compose-Mount"
seed_ct
ec=$(run_installer --update --repo-url https://github.com/example/new-infra.git --repo-branch main --poll-interval 120); assert_exit 0 "$ec"
assert_file "$POLL_PATH"
assert_fcontains "$POLL_PATH" "- url: 'https://github.com/example/new-infra.git'"
assert_fcontains "$POLL_PATH" "interval: 120"
assert_fcontains "$COMPOSE_PATH" "POLL_CONFIG_FILE: /config/poll-config.yaml"
assert_fcontains "$COMPOSE_PATH" "- ./poll-config.yaml:/config/poll-config.yaml:ro"

t "--update ohne --repo-url erhält bestehende poll-config.yaml"
seed_ct
ec=$(run_installer --update --repo-url https://github.com/example/keep-me.git); assert_exit 0 "$ec"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_file "$POLL_PATH"
assert_fcontains "$POLL_PATH" "- url: 'https://github.com/example/keep-me.git'"
assert_fcontains "$COMPOSE_PATH" "POLL_CONFIG_FILE: /config/poll-config.yaml"
assert_fcontains "$COMPOSE_PATH" "- ./poll-config.yaml:/config/poll-config.yaml:ro"
assert_out "Polling:        https://github.com/example/keep-me.git"

t "--update ohne CT → die() mit Install-Hinweis"
reset_state
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'doco-cd' gefunden"
assert_out "Erst installieren"

# ════════════════ D. Uninstall ════════════════
echo "── D. Uninstall"
t "--uninstall --yes: CT stoppen + löschen"
seed_ct
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_calls 1 "pct stop 200"
assert_calls 1 "pct destroy 200 --purge"
assert_out "Container 200 entfernt."
if /bin/grep -q "^200 " "$HS/ct_list" 2>/dev/null; then fail "CT noch in ct_list"
else pass "CT aus ct_list entfernt"; fi

t "--uninstall ohne CT → nichts zu tun (exit 0)"
reset_state
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "nichts zu tun"

t "--uninstall ohne --yes, stdin 'nein' → Abbruch, CT bleibt"
seed_ct
ec=$(run_installer_stdin "nein" --uninstall); assert_exit 0 "$ec"
assert_out "Abgebrochen – nichts gelöscht"
assert_no_calls "pct destroy 200"

t "--uninstall ohne --yes, kein stdin → die() mit --yes-Hinweis"
seed_ct
ec=$(run_installer_devnull --uninstall); assert_exit 1 "$ec"
assert_out "Keine Bestätigung erhalten"
assert_out "--uninstall --yes"

# ════════════════ E. Status ════════════════
echo "── E. Status"
t "--status (laufend): Service, Stack, Image, API-Key, Health, Swagger"
seed_ct
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container:  200 (running) – doco-cd"
assert_out "Service:   doco-cd läuft (systemctl is-active)"
assert_out "Stack:     doco-cd running"
assert_out "Image:     ghcr.io/kimdre/doco-cd:0.142.0"
assert_out "API-Key:   gesetzt"
assert_out "Webhook:   Secret gesetzt"
assert_out "Startseite: http://$CT_IP:8080/ → Redirect /docs/ (HTTP 302)"
assert_out "Health:    http://$CT_IP:8080/v1/health  (HTTP 200)"
assert_out "Swagger:   http://$CT_IP:8080/docs/  (HTTP 200)"

t "--status mit Poll-Konfiguration zeigt Repo-URL"
seed_ct
printf -- "- url: 'https://github.com/example/status-check.git'\n  reference: 'main'\n  interval: 180\n" > "$POLL_PATH"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Polling:   https://github.com/example/status-check.git"

t "--status: Host-Curl tot → Warnung mit HTTP 000"
seed_ct
touch "$HS/host_curl_fail"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "HTTP-Code 000 von http://$CT_IP:8080/v1/health"

t "--status: gestoppter CT → Start-Hinweis, keine falschen Fehler"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "nicht gestartet (stopped)"
assert_out "Starten:    pct start 200"

t "--status ohne CT → Hinweis + Install-Befehl (exit 0)"
reset_state
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname 'doco-cd' gefunden"

# ════════════════ Zusammenfassung ════════════════
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: $PASSED bestanden, $FAILED fehlgeschlagen"
echo "════════════════════════════════════════════════════════════"
if [[ "$FAILED" -gt 0 ]]; then
    KEEP=1   # Trap überlebt lassen – Artefakte für Fehlersuche
    echo "(Behalten für Fehlersuche: $MK)"
    exit 1
fi
exit 0
