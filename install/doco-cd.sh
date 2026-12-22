#!/usr/bin/env bash
# =============================================================================
#  🚀 doco-cd – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/DockerComposeDeploymentServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  doco-cd (https://github.com/kimdre/doco-cd): den leichten deklarativen
#  GitOps-Continuous-Deployment-Dienst für Docker Compose (Portainer-/ArgoCD-
#  Alternative). doco-cd pollt Git-Repos oder empfängt Webhooks und wendet
#  die dort beschriebenen Compose-Stacks automatisch auf den Docker-Daemon
#  im Container an.
#
#  Architektur im Container: Docker CE + doco-cd als eigener Compose-Stack
#  (/opt/doco-cd) mit dem offiziellen distroless-Image (ghcr.io/kimdre/
#  doco-cd, gepinnte Release-Version statt :latest). Docker-Socket wird in
#  den doco-cd-Container gemountet – doco-cd verwaltet damit die Container
#  im selben LXC. nginx lauscht auf Port 8080: / → 302 /docs/ (Swagger-UI),
#  alles andere wird an doco-cd (nur 127.0.0.1:18080) durchgereicht (API,
#  Webhooks, Health, MCP). Prometheus-Metriken auf Port 9120. Daten liegen
#  persistent in /opt/doco-cd/data (Bind-Mount →/data).
#
#  Secrets (.env, chmod 600): API_KEY (REST-API + MCP, Header x-api-key),
#  WEBHOOK_SECRET (Webhook-Signatur), optional GIT_ACCESS_TOKEN für private
#  Repos (per Umgebungsvariable beim Install, nie als CLI-Argument).
#  Swagger-UI (/docs/) und MCP-Server (/mcp) sind aktiviert.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockerComposeDeploymentServer/main/install/doco-cd.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --memory 2048 --port 8080 --repo-url https://github.com/USER/INFRA.git
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.3"   # wird in --status/-Logs ausgegeben – hilft bei Fehlersuche
APP_NAME="doco-cd"
UPSTREAM_OWNER="kimdre"
UPSTREAM_REPO="doco-cd"
FALLBACK_VERSION="0.143.0"  # Image-Pin-Fallback, falls GitHub-Release-/ghcr-Abfrage scheitert
                            # (ghcr-Tag OHNE führendes v: ghcr.io/kimdre/doco-cd:0.143.0;
                            #  Live-Fund 2026-12-21: Release v0.144.0 existierte, aber das
                            #  ghcr-Image 0.144.0 noch nicht → Verfügbarkeitsprüfung nötig)
DOCO_CD_VERSION=""          # leer = neueste Release von GitHub; --version überschreibt
APP_DIR="/opt/doco-cd"      # Projektverzeichnis im Container
CT_ID=""                    # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="doco-cd"
CT_STORAGE=""               # leer = automatische Wahl (Thin-Pool nur mit Reserve, siehe select_storage)
CT_ROOTFS=6                 # GB – Docker CE + doco-cd-Image (~1,7 GB real) + Platz für erste Deployments
CT_CORES=2                  # doco-cd selbst ist winzig; Docker/Compose + Deployments brauchen etwas Luft
CT_MEMORY=2048              # MB – Docker-Daemon + doco-cd + erste Container
CT_SWAP=1024                # MB Puffer für Pull/Entpacken-Spitzen
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""               # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""              # leer = automatisch generieren
CT_SSHKEY=""                # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""             # aufgelöste Key-Datei für pct create
HTTP_PORT=8080              # nginx-Einstieg (→ Startseite/Redirect /docs/ + Proxy → 127.0.0.1:18080; 18080 intern reserviert)
METRICS_PORT=9120           # Prometheus-Metriken (→ Container 9120)
REPO_URL=""                 # optionales Deployment-Repo für Polling (--repo-url)
REPO_BRANCH="main"          # Branch/Ref für Polling
POLL_INTERVAL=180           # Poll-Intervall in Sekunden (min. 10)
GIT_ACCESS_TOKEN="${GIT_ACCESS_TOKEN:-}"   # optional, nur per Env (nicht als CLI-Argument)
GIT_AUTH_DOMAINS="${GIT_AUTH_DOMAINS:-- domains: [github.com]}"  # Hosts, die den Token bekommen (YAML)
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
TEMPLATE_VOLID=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockerComposeDeploymentServer/main/install/doco-cd.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

# Gibt bei Fehlern die KOMPLETTE Fehlerkette aus: Zeile, Befehl, Exit-Code,
# letzte Logzeilen sowie Container-Logs (Setup + Docker-Compose), falls schon
# ein Container existiert.
on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Docker):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/doco-cd-setup.log 2>/dev/null
            echo "--- docker compose ps -a ---"
            docker compose --project-directory /opt/doco-cd ps -a 2>/dev/null || true
            echo "--- docker compose logs (letzte 25 Zeilen) ---"
            docker compose --project-directory /opt/doco-cd logs --tail 25 2>/dev/null || true
            echo "--- journalctl -u doco-cd -u docker ---"
            journalctl -u doco-cd --no-pager 2>/dev/null | tail -n 10 || true
            journalctl -u docker --no-pager 2>/dev/null | tail -n 10 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
# (Vor parse_args, damit --debug selbst noch mitgetraced wird.)
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
ct_exists() {
    # if statt [[ ]] && … – Rückgabewert sauber halten.
    # Name ist in `pct list` IMMER die letzte Spalte (Lock kann leer sein).
    if pct list 2>/dev/null | awk 'NR>1 {print $NF}' | grep -qx "${1:-}"; then
        return 0
    fi
    return 1
}

find_free_id() {
    # CT- UND VM-IDs berücksichtigen: eine freie pct-ID kann von einer VM
    # belegt sein (qemu) – pct create würde dann mit ID-Konflikt scheitern.
    local id="$ID_SCAN_START" used=""
    used=$(
        {
            pct list 2>/dev/null | awk 'NR>1 {print $1}' || true
            qm list 2>/dev/null | awk 'NR>1 {print $1}' || true
        } | grep -E '^[0-9]+$' || true
    )
    while printf '%s\n' "$used" | grep -qx "$id"; do
        id=$((id + 1))
    done
    echo "$id"
}

find_ct_id_by_hostname() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" 'NR>1 && $NF==h {print $1; exit}'
}

get_ct_ip() {
    # Grube (pipefail): bei pct-exec-Fehlschlag stirbt die Substitution –
    # deshalb || true INNERHALB von $(). Bei statischer IP direkt nutzen.
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    # Nach pct create --start nicht blind sleep 3 (DHCP/DNS-Race) – aktiv pollen.
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – Docker-Images + get.docker.com brauchen Namensauflösung.
    # Live-Fund (Elmo-CT 200, 2026-11-10): DHCP-DNS ist FLAKY – ein einzelner
    # getent-Erfolg reichte, Stunden später war wieder alles tot. Deshalb:
    # 3 Erfolge in Folge verlangen; eine einzige Störung in diesem Fenster
    # → Fallback + Freeze.
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    # Fallback: DNS des Hosts (falls nicht loopback) + öffentliche Resolver eintragen
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    # Dauerhaft: dhclient-Hook (verhindert das Überschreiben durch Lease-Renewals —
    # chattr +i funktioniert in unprivilegierten LXCs nicht) + nochmal prüfen.
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    # Update-/Verwaltungspfade müssen einen GESTOPPTEN CT selbst starten –
    # pct exec auf gestopptem CT scheitert kryptisch (Exit 255).
    local ct_id="$1"
    local state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    # pct status liefert "status: <wert>" – Prefix abschneiden für saubere Meldungen
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

# ── Storage-Wahl: Thin-Pools zuerst, aber nur mit Reserve ──────────────────
# Regeln (Skill-Konvention):
#  - lvmthin/zfspool/btrfs: nach der Disk müssen mind. 25 % (min. 5 GB) frei bleiben
#  - dir/lvm: mindestens die Disk-Größe muss frei sein
#  - reicht nirgends genug: Abbruch VOR pct create
select_storage() {
    if [[ -n "$CT_STORAGE" ]]; then
        if ! pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' \
            | grep -qx "$CT_STORAGE"; then
            die "Storage '$CT_STORAGE' existiert nicht oder unterstützt kein rootdir."
        fi
        warn "Storage '${CT_STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
        return 0
    fi

    # pvesm status: Name Type Status Total Used Available %; PVE 9 druckt KiB
    # (Header enthält "KiB"), ältere Versionen Bytes – der Header verrät die Einheit.
    local -a rows=()
    mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
        NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
        $3 != "active" { next }
        {
            total = $4
            avail = $(NF-1)
            div = kib ? 1048576 : 1073741824
            printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
        }')

    local thin_pick="" thin_pick_avail="" thin_loose="" thin_loose_avail=""
    local other_pick="" other_pick_avail=""
    local row name type total_gb avail_gb reserve_gb fits
    for row in "${rows[@]}"; do
        read -r name type total_gb avail_gb <<< "$row"
        case "$type" in
            lvmthin|zfspool|btrfs)
                reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
                fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" -v r="$reserve_gb" \
                    'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
                if ((fits)); then
                    [[ -z "$thin_pick" ]] && { thin_pick="$name"; thin_pick_avail="$avail_gb"; }
                else
                    # Relaxte Mindest-Reserve (Fallback, wenn weder Thin-Pool mit
                    # voller 25-%-Reserve noch dir/lvm genug Platz hat): nach der
                    # Disk müssen mind. 5 GB im Pool frei bleiben.
                    fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" \
                        'BEGIN { a += 0; d += 0; print (a - d >= 5) ? "1" : "0" }')
                    if ((fits)); then
                        [[ -z "$thin_loose" ]] && { thin_loose="$name"; thin_loose_avail="$avail_gb"; }
                    fi
                fi
                ;;
            dir|lvm)
                fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
                if ((fits)); then
                    [[ -z "$other_pick" ]] && { other_pick="$name"; other_pick_avail="$avail_gb"; }
                fi
                ;;
        esac
    done

    if [[ -n "$thin_pick" ]]; then
        CT_STORAGE="$thin_pick"
        info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
    elif [[ -n "$other_pick" ]]; then
        CT_STORAGE="$other_pick"
        info "Storage automatisch gewählt: ${CT_STORAGE} (${other_pick_avail} GB frei)"
        info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${CT_STORAGE}."
    elif [[ -n "$thin_loose" ]]; then
        CT_STORAGE="$thin_loose"
        warn "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_loose_avail} GB frei)"
        warn "Hinweis: 25-%-Reserve des Thin-Pools nicht erfüllt – nach der Disk bleiben mind. 5 GB frei. Bitte Platz beobachten/aufräumen."
    else
        err "Kein Storage hat genug freien Platz für ${CT_ROOTFS} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
        info "pvesm status prüfen, aufräumen, kleinere Disk wählen oder --storage explizit setzen."
        exit 1
    fi
}

# ── Template (arch-bewusst) ────────────────────────────────────────────────
select_template() {
    header "🧱 Container-Template"
    local host_arch=""
    host_arch=$(dpkg --print-architecture 2>/dev/null || uname -m || true)
    case "$host_arch" in
        x86_64|amd64)   host_arch="amd64" ;;
        aarch64|arm64)  host_arch="arm64" ;;
        *) die "Nicht unterstützte Host-Architektur: '${host_arch}' (amd64/arm64 erwartet)" ;;
    esac
    info "Host-Architektur: ${host_arch}"
    local template=""
    template=$(pveam list local 2>/dev/null | awk '{print $1}' | grep -o "debian-1[23]-standard[^ ]*_${host_arch}\.tar\.zst" | sort -rV | head -1 || true)
    if [[ -z "$template" ]]; then
        info "Kein Debian-12/13-${host_arch}-Template vorhanden – lade es herunter ..."
        pveam update
        template=$(pveam available --section system 2>/dev/null | grep -o "debian-1[23]-standard[^ ]*_${host_arch}\.tar\.zst" | sort -rV | head -1 || true)
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard_${host_arch}-Template gefunden (pveam available leer oder ohne diese Architektur?)."
        fi
        pveam download local "$template"
    fi
    TEMPLATE_VOLID="local:vztmpl/${template}"
    ok "Template: $template (arch ${host_arch})"
}

# ── Version von der offiziellen Upstream-Quelle (GitHub Releases + ghcr) ────
# Live-Fund 2026-12-21: Release v0.144.0 war auf GitHub veröffentlicht, aber
# das ghcr-Image 0.144.0 existierte noch nicht (docker pull → 404). Deshalb
# prüft der Installer vor der Wahl, ob das Image-Manifest auf ghcr.io wirklich
# abrufbar ist (anonymes Pull-Token + Manifest-GET), und nimmt das neueste
# Release MIT verfügbarem Image. Liefert 0 und setzt DOCO_CD_VERSION bei
# Erfolg (oder wenn --version gesetzt war). Bei API-/Image-Fehlern UND ohne
# --version: Rückgabe 1, DOCO_CD_VERSION bleibt leer – der Aufrufer
# entscheidet (Install: Fallback-Pin; Update: alten Pin aus der Compose-Datei
# behalten statt still downzugraden).
ghcr_tag_exists() {
    local tag="$1" token code
    token=$(curl -fsSL --max-time 10 \
        "https://ghcr.io/token?scope=repository:kimdre/doco-cd:pull" 2>/dev/null \
        | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1 || true)
    [[ -n "$token" ]] || return 1
    code=$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' \
        -H "Authorization: Bearer ${token}" \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
        "https://ghcr.io/v2/kimdre/doco-cd/manifests/${tag}" || true)
    [[ "$code" == "200" ]]
}

resolve_version() {
    local v="${DOCO_CD_VERSION:-}" tag="" tags=""
    if [[ -n "$v" ]]; then
        v="${v#v}"
        DOCO_CD_VERSION="$v"
        ok "doco-cd-Version (fest vorgegeben): ${v}"
        return 0
    fi
    tags=$(curl -fsSL --max-time 20 \
        "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases?per_page=10" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' || true)
    if [[ -z "$tags" ]]; then
        tags=$(curl -fsSL --max-time 15 \
            "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
            | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' || true)
    fi
    while IFS= read -r tag; do
        [[ -n "$tag" ]] || continue
        tag="${tag#v}"
        [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue   # Pre-Releases überspringen
        if ghcr_tag_exists "$tag"; then
            DOCO_CD_VERSION="$tag"
            ok "Neueste verfügbare doco-cd-Version (GitHub-Release + ghcr-Image): ${tag}"
            return 0
        fi
        warn "Release ${tag} hat (noch) kein ghcr-Image – prüfe ältere Version ..."
    done <<< "$tags"
    return 1
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    # `bash -c "$(wget …)" -- --update`: $0 ist hier "--" (kein Flag!) – die
    # Optionen stehen bereits in $@. Ohne Trenner belegt "--update" $0 → $0-Fallback.
    if [[ "$0" == -* && "$0" != "--" ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --)                i=$((i+1)) ;;   # expliziter Options-Trenner (bash -c … -- --update)
            --id)              CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)        CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)         CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)          CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)           CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)          CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)            CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)          CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)              CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)         CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)        CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)          CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)            HTTP_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --metrics-port)    METRICS_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --repo-url)        REPO_URL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --repo-branch)     REPO_BRANCH="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --poll-interval)   POLL_INTERVAL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version)         DOCO_CD_VERSION="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --non-interactive) i=$((i+1)) ;;   # Skript ist ohnehin non-interaktiv (nur --uninstall fragt)
            --force)           FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)          ASSUME_YES=true; i=$((i+1)) ;;
            --update)          UPDATE=true; i=$((i+1)) ;;
            --uninstall)       UNINSTALL=true; i=$((i+1)) ;;
            --status)          STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)           set -x; i=$((i+1)) ;;
            --help|-h)         print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    # Ports hart validieren – sie landen direkt in der Compose-Config im Container.
    if ! [[ "$HTTP_PORT" =~ ^[0-9]+$ ]] || (( 10#$HTTP_PORT < 1 || 10#$HTTP_PORT > 65535 )); then
        die "Ungültiger Port: '$HTTP_PORT' (1–65535 erwartet, z. B. --port 8080)"
    fi
    if ! [[ "$METRICS_PORT" =~ ^[0-9]+$ ]] || (( 10#$METRICS_PORT < 1 || 10#$METRICS_PORT > 65535 )); then
        die "Ungültiger Metriken-Port: '$METRICS_PORT' (1–65535 erwartet, z. B. --metrics-port 9120)"
    fi
    if [[ "$METRICS_PORT" == "$HTTP_PORT" ]]; then
        die "HTTP-Port und Metriken-Port dürfen nicht identisch sein ($HTTP_PORT).\n  doco-cd braucht zwei getrennte Ports: HTTP/API (8080) + Metriken (9120)."
    fi
    if [[ "$HTTP_PORT" == "18080" ]]; then
        die "Port 18080 ist für den internen doco-cd-Proxy reserviert – bitte anderen --port wählen (z. B. 8080)."
    fi
    if [[ "$METRICS_PORT" == "18080" ]]; then
        die "Port 18080 ist für den internen doco-cd-Proxy reserviert – bitte anderen --metrics-port wählen (z. B. 9120)."
    fi
    # Image-Pin: Docker-Tag OHNE führendes v (z. B. 0.144.0) – nur sichere Zeichen,
    # er landet direkt im Image-Reference in der Compose-Datei.
    if [[ -n "$DOCO_CD_VERSION" ]]; then
        DOCO_CD_VERSION="${DOCO_CD_VERSION#v}"
        if ! [[ "$DOCO_CD_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
            die "Ungültige Versions-Pin-Angabe: '$DOCO_CD_VERSION' (erwartet z. B. 0.144.0)"
        fi
    fi
    # Polling-Konfiguration: URL/Branch/Intervall landen in poll-config.yaml im Container.
    if [[ -n "$REPO_URL" ]]; then
        local url_re='^(https?://|ssh://|git@)[A-Za-z0-9._~:/@%+?=&-]+$'
        if ! [[ "$REPO_URL" =~ $url_re ]]; then
            die "Ungültige --repo-url: '$REPO_URL'\n  Erwartet: https://…, http://…, ssh://… oder git@host:repo.git (ohne Leerzeichen/Anführungszeichen)."
        fi
    fi
    if ! [[ "$REPO_BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]]; then
        die "Ungültiger --repo-branch: '$REPO_BRANCH' (erlaubt: A–Z, a–z, 0–9, . _ / -)"
    fi
    if ! [[ "$POLL_INTERVAL" =~ ^[0-9]+$ ]] || (( 10#$POLL_INTERVAL < 10 || 10#$POLL_INTERVAL > 86400 )); then
        die "Ungültiges --poll-interval: '$POLL_INTERVAL' (Sekunden, 10–86400 erwartet)"
    fi
    # Größen/IDs validieren, bevor sie in pct create landen.
    for pair in "CT_ROOTFS:--rootfs" "CT_CORES:--cores" "CT_MEMORY:--memory" "CT_SWAP:--swap"; do
        local var opt val
        var="${pair%%:*}"
        opt="${pair##*:}"
        val="${!var}"
        if ! [[ "$val" =~ ^[0-9]+$ ]] || (( 10#$val < 1 )); then
            die "Ungültiger Wert für ${opt}: '${val}' (positive Zahl erwartet)"
        fi
    done
    if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
        die "Ungültige Container-ID: '$CT_ID' (numerisch erwartet)"
    fi
    # Secrets nur aus Env: keine Zeilenumbrüche erlaubt (.env-Injection verhindern).
    if [[ "$GIT_ACCESS_TOKEN" == *$'\n'* || "$GIT_AUTH_DOMAINS" == *$'\n'* ]]; then
        die "GIT_ACCESS_TOKEN/GIT_AUTH_DOMAINS dürfen keine Zeilenumbrüche enthalten."
    fi
}

print_help() {
    cat <<'EOF'
🚀 doco-cd – Proxmox-Installer (GitOps Continuous Deployment für Docker Compose, kimdre/doco-cd)

Installation:   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockerComposeDeploymentServer/main/install/doco-cd.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID            Container-ID (Default: nächste freie ab 200, CT- und VM-IDs beachtet)
  --hostname NAME    Container-Hostname (Default: doco-cd)
  --storage NAME     Storage für rootfs (Default: automatisch – Thin-Pool nur mit
                     25 %/min. 5 GB Reserve, sonst dir/lvm mit genug Platz)
  --rootfs GB        Disk-Größe (Default: 6 – Docker CE + doco-cd + erste Deployments)
  --cores N          vCPUs (Default: 2)
  --memory MB        RAM (Default: 2048 – Docker-Daemon + doco-cd + erste Container)
  --swap MB          Swap (Default: 1024)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD      Public-Key-Datei oder URL – ssh-key-Login als root im CT
  --port PORT        Einstiegs-Port für nginx/Web/Swagger/API (Default: 8080;
                     18080 ist für den internen doco-cd-Proxy reserviert)
  --metrics-port P   Prometheus-Metriken-Port (Default: 9120 → Container 9120)
  --repo-url URL     Deployment-Repo für Polling (https://, ssh:// oder git@host:repo.git).
                     Schreibt /opt/doco-cd/poll-config.yaml (Override bei --update).
  --repo-branch REF  Branch/Tag fürs Polling (Default: main)
  --poll-interval S  Poll-Intervall in Sekunden (Default: 180, min. 10)
  --version V        Image-Pin überschreiben (Default: neueste GitHub-Release MIT
                     verfügbarem ghcr-Image, Fallback 0.143.0; Tag ohne führendes v)
  --non-interactive  Keine Rückfragen (Skript läuft ohnehin ohne Prompts; nur --uninstall fragt)
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen überspringen
  --update           doco-cd im bestehenden Container aktualisieren (.env/Daten/Polling bleiben)
  --uninstall        Container stoppen und löschen (ALLE Daten gehen verloren!)
  --status           Status anzeigen
  --debug            Vollständiges bash -x-Trace

Umgebungsvariablen (optional, sicherer als CLI-Argumente für Secrets):
  GIT_ACCESS_TOKEN   Read-Token für private Git-Repos (landet in .env, chmod 600)
  GIT_AUTH_DOMAINS   YAML-Liste der Hosts, die den Token bekommen
                     (Default: "- domains: [github.com]")

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte (Version, Ports, Repo, Token, DNS) kommen als Umgebungsvariablen via
# `pct exec -- env …` in den Container. Das vermeidet die Escaping-Grube bei
# Compose-/Shell-Sonderzeichen komplett.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# doco-cd In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, DOCO_VERSION, HTTP_PORT, METRICS_PORT,
#                    REPO_URL, REPO_BRANCH, POLL_INTERVAL,
#                    GIT_ACCESS_TOKEN, GIT_AUTH_DOMAINS, HOST_DNS
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${DOCO_VERSION:?DOCO_VERSION fehlt (env)}"
: "${HTTP_PORT:?HTTP_PORT fehlt (env)}"
: "${METRICS_PORT:?METRICS_PORT fehlt (env)}"
REPO_URL="${REPO_URL:-}"
REPO_BRANCH="${REPO_BRANCH:-main}"
POLL_INTERVAL="${POLL_INTERVAL:-180}"
GIT_ACCESS_TOKEN="${GIT_ACCESS_TOKEN:-}"
GIT_AUTH_DOMAINS="${GIT_AUTH_DOMAINS:-}"
HOST_DNS="${HOST_DNS:-1.1.1.1}"
BACKEND_PORT="18080"   # doco-cd lauscht nur auf 127.0.0.1:18080 (davor nginx auf HTTP_PORT)

echo ">>> curl sicherstellen (nacktes Debian-Template hat KEIN curl) ..."
if ! command -v curl >/dev/null 2>&1; then
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates >/dev/null
fi

echo ">>> DNS festschreiben (DHCP-DNS des Netzes ist unzuverlässig) ..."
# dhclient-Hook: verhindert, dass Lease-Renewals /etc/resolv.conf überschreiben.
# (chattr +i funktioniert in unprivilegierten LXCs nicht – fehlende Capability,
#  Live-Fund 2026-11-10: CT-DNS war nach Stunden wieder kaputt.)
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# doco-cd: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
printf 'domain home.arpa\nsearch home.arpa\nnameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' "${HOST_DNS}" > /etc/resolv.conf

echo ">>> Docker installieren / prüfen ..."
if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL --retry 3 "https://get.docker.com" -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh >/dev/null 2>&1 || sh /tmp/get-docker.sh
else
    echo "    Docker bereits vorhanden: $(docker --version 2>/dev/null || echo 'unbekannt')"
fi
if ! docker compose version >/dev/null 2>&1; then
    die "docker compose (v2-Plugin) fehlt – get.docker.com hätte es installieren müssen.\n  Debug: docker --version; ls /usr/libexec/docker/cli-plugins/"
fi
systemctl enable docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
    systemctl start docker
    for _ in $(seq 1 30); do
        if docker info >/dev/null 2>&1; then break; fi
        sleep 1
    done
    docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht.\n  Debug: journalctl -u docker -e"
fi

echo ">>> Compose-Datei + Datenverzeichnis schreiben (offizielles Template, gehärtet) ..."
#  - Image-Pin: ghcr.io/kimdre/doco-cd:<version> (KEIN :latest – Updates laufen
#    gezielt über --update, nicht unbemerkt beim Boot)
#  - API_KEYS: ${API_KEY} interpoliert Compose aus .env (Key mit Rolle full;
#    REST-API + MCP teilen sich den x-api-key-Header)
#  - OPENAPI_ENABLED=true → Swagger-UI unter /docs/; MCP_ENABLED=true → /mcp
#  - cap_drop ALL + no-new-privileges + Distroless-Image (Upstream-Härtung)
#  - Docker-Socket gemountet: doco-cd verwaltet die Container im selben LXC
#  - Daten als Bind-Mount ./data:/data → liegen sichtbar in /opt/doco-cd/data
#  - Polling nur wenn poll-config.yaml existiert (REPO_URL oder bestehende Datei)
mkdir -p "$APP_DIR" "$APP_DIR/data"

if [[ -n "$REPO_URL" ]]; then
    # YAML-safe (URL/Branch sind vom Host validiert, keine Quotes/Leerzeichen)
    printf -- "- url: '%s'\n  reference: '%s'\n  interval: %s\n" \
        "$REPO_URL" "$REPO_BRANCH" "$POLL_INTERVAL" > "$APP_DIR/poll-config.yaml"
    ok "Poll-Konfiguration geschrieben: ${REPO_URL} (${REPO_BRANCH}, ${POLL_INTERVAL}s)"
fi

POLL_ENV=""
POLL_MOUNT=""
if [[ -f "$APP_DIR/poll-config.yaml" ]]; then
    POLL_ENV=$'\n      POLL_CONFIG_FILE: /config/poll-config.yaml'
    POLL_MOUNT=$'\n      - ./poll-config.yaml:/config/poll-config.yaml:ro'
fi

cat > "$APP_DIR/docker-compose.yaml" <<COMPEOF
name: doco-cd

services:
  doco-cd:
    container_name: doco-cd
    image: ghcr.io/kimdre/doco-cd:${DOCO_VERSION}
    restart: unless-stopped
    env_file:
      - .env
    environment:
      TZ: Europe/Berlin
      HTTP_PORT: 80
      METRICS_PORT: 9120
      LOG_LEVEL: info
      OPENAPI_ENABLED: "true"
      MCP_ENABLED: "true"
      API_KEYS: |
        - key: \${API_KEY}
          role: full${POLL_ENV}
    ports:
      - "127.0.0.1:${BACKEND_PORT}:80"
      - "${METRICS_PORT}:9120"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - ./data:/data${POLL_MOUNT}
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    healthcheck:
      start_period: 15s
      interval: 30s
      timeout: 5s
      retries: 3
COMPEOF

cd "$APP_DIR"

# ── .env: Secrets idempotent erzeugen (bestehende bleiben erhalten) ─────────
generate_secret() {
    # 256 Bit Zufall als Hex (API_KEY / WEBHOOK_SECRET)
    if command -v openssl >/dev/null 2>&1; then openssl rand -hex 32; return 0; fi
    od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
}
dotenv_get() {
    # Wert eines Keys aus .env lesen (leer, wenn nicht vorhanden)
    local key=$1 line
    [[ -f .env ]] || { return 0; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$key"=*) printf '%s' "${line#*=}"; return 0 ;;
        esac
    done < .env
    return 0
}
dotenv_set() {
    # Key setzen/ersetzen; fehlende .env wird erzeugt
    local key=$1 value=$2 tmp=".env.tmp.$$" line updated=false
    if [[ -f .env ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                "$key"=*) printf '%s=%s\n' "$key" "$value"; updated=true ;;
                *) printf '%s\n' "$line" ;;
            esac
        done < .env > "$tmp"
        if [[ "$updated" != "true" ]]; then
            printf '%s=%s\n' "$key" "$value" >> "$tmp"
        fi
    else
        printf '%s=%s\n' "$key" "$value" > "$tmp"
    fi
    mv -f "$tmp" .env
}

echo ">>> .env erzeugen/prüfen (Secrets bleiben bei Update erhalten) ..."
if [[ -z "$(dotenv_get API_KEY)" ]]; then
    dotenv_set API_KEY "$(generate_secret)"
    echo "    API_KEY erzeugt (REST-API + MCP, Rolle full)"
fi
if [[ -z "$(dotenv_get WEBHOOK_SECRET)" ]]; then
    dotenv_set WEBHOOK_SECRET "$(generate_secret)"
    echo "    WEBHOOK_SECRET erzeugt (Webhook-Signatur)"
fi
if [[ -n "$GIT_ACCESS_TOKEN" ]]; then
    # Token nur aus Env, wird in .env (600) gespeichert und bei --update ohne
    # erneute Env-Übergabe NICHT überschrieben/gelöscht.
    dotenv_set GIT_ACCESS_TOKEN "$GIT_ACCESS_TOKEN"
    dotenv_set GIT_AUTH_DOMAINS "${GIT_AUTH_DOMAINS:-- domains: [github.com]}"
    echo "    GIT_ACCESS_TOKEN gesetzt (nur an GIT_AUTH_DOMAINS-Hosts gesendet)"
fi
chmod 600 .env

echo ">>> Compose-Konfiguration validieren ..."
docker compose config -q || die "docker compose config meldet Fehler (Compose-Datei/.env prüfen).\n  Debug: cd $APP_DIR && docker compose config"

echo ">>> systemd-Unit 'doco-cd' schreiben (Restart=always) ..."
cat > /etc/systemd/system/doco-cd.service <<'UNITEOF'
[Unit]
Description=doco-cd GitOps Continuous Deployment (Docker Compose)
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
# Attached `docker compose up`: systemd überwacht den Compose-Prozess,
# Restart=always startet den Stack bei Crash/Abbruch neu. Der Container
# trägt zusätzlich restart: unless-stopped (in der Compose-Datei).
Type=simple
WorkingDirectory=/opt/doco-cd
ExecStart=/usr/bin/docker compose --project-directory /opt/doco-cd up --pull=missing
ExecStop=/usr/bin/docker compose --project-directory /opt/doco-cd stop
Restart=always
RestartSec=15
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target
UNITEOF
systemctl daemon-reload
systemctl enable doco-cd >/dev/null 2>&1 || true

echo ">>> Docker-Image ziehen (ghcr.io/kimdre/doco-cd:${DOCO_VERSION}) ..."
systemctl stop doco-cd >/dev/null 2>&1 || true
docker compose pull

echo ">>> doco-cd-Stack starten (docker compose up -d) ..."
docker compose up -d

echo ">>> systemd-Service starten (übernimmt den laufenden Stack) ..."
systemctl start doco-cd

echo ">>> nginx als Startseiten-/API-Proxy einrichten (0.0.0.0:${HTTP_PORT} → 127.0.0.1:${BACKEND_PORT}) ..."
# doco-cd hat KEIN Dashboard unter / (404). nginx liefert / → 302 /docs/
# (Swagger-UI) und reicht API/Webhook/MCP/Health an den nur auf Loopback
# gebundenen doco-cd-Container durch.
if ! command -v nginx >/dev/null 2>&1; then
    apt-get update -qq
    apt-get install -y -qq nginx >/dev/null
fi
mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
rm -f /etc/nginx/sites-enabled/default
cat > /etc/nginx/sites-available/doco-cd <<NGINXEOF
server {
    listen ${HTTP_PORT};
    listen [::]:${HTTP_PORT};
    server_name _;
    client_max_body_size 1m;

    # doco-cd hat kein Dashboard unter / – die Swagger-UI ist die Web-Oberfläche
    location = / {
        return 302 /docs/;
    }

    location / {
        proxy_pass http://127.0.0.1:${BACKEND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_buffering off;
        proxy_read_timeout 300s;
    }
}
NGINXEOF
ln -sf /etc/nginx/sites-available/doco-cd /etc/nginx/sites-enabled/doco-cd
nginx -t || die "nginx-Konfiguration ungültig (nginx -t)"
systemctl enable nginx >/dev/null 2>&1 || true
systemctl restart nginx
ok "nginx lauscht auf Port ${HTTP_PORT} (Startseite → /docs/, Proxy → 127.0.0.1:${BACKEND_PORT})"

echo ">>> Warte auf Health-Endpoint (http://127.0.0.1:${HTTP_PORT}/v1/health) ..."
HEALTH_OK=""
code="000"
for _ in $(seq 1 60); do
    code=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
           "http://127.0.0.1:${HTTP_PORT}/v1/health" || true)
    if [[ "$code" == "200" ]]; then
        HEALTH_OK=1
        break
    fi
    sleep 2
done
if [[ -z "$HEALTH_OK" ]]; then
    die "Health-Endpoint antwortet nicht (letzter HTTP-Code: ${code:-keiner}).\n  Debug: cd $APP_DIR && docker compose ps -a && docker compose logs --tail 50 doco-cd"
fi
ok "Health antwortet (HTTP 200 auf /v1/health)"

echo ">>> Prüfe Startseiten-Redirect und Swagger-UI ..."
rcode="000"
rcode=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
        "http://127.0.0.1:${HTTP_PORT}/" || true)
if [[ "$rcode" =~ ^(301|302|303|307|308)$ ]]; then
    ok "Startseite leitet auf /docs/ weiter (HTTP ${rcode})"
else
    die "Startseite antwortet nicht mit Redirect auf /docs/ (HTTP ${rcode:-keiner}) – nginx-Proxy prüfen.\n  Debug: nginx -t && systemctl status nginx"
fi

echo ">>> Prüfe Swagger-UI (/docs/) und Metriken (Port ${METRICS_PORT}) ..."
dcode="000"
dcode=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
        "http://127.0.0.1:${HTTP_PORT}/docs/" || true)
if [[ "$dcode" =~ ^(200|301|302|307|308)$ ]]; then
    ok "Swagger-UI antwortet (HTTP ${dcode} auf /docs/)"
else
    warn "Swagger-UI antwortet nicht (HTTP ${dcode:-000} auf /docs/) – Kern-API läuft trotzdem."
fi
mcode="000"
mcode=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
        "http://127.0.0.1:${METRICS_PORT}/metrics" || true)
if [[ "$mcode" == "200" ]]; then
    ok "Metriken antworten (HTTP 200 auf Port ${METRICS_PORT} /metrics)"
else
    warn "Metriken antworten nicht (HTTP ${mcode:-000} auf Port ${METRICS_PORT}) – Kern läuft trotzdem."
fi

echo ">>> Aufräumen ..."
rm -f /tmp/get-docker.sh

echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere doco-cd im Container $ct_id"
    # DNS des Hosts in den Container bringen (dort resolvert das Setup garantiert –
    # der DHCP-DNS des Zielnetzes war live unzuverlässig, siehe verify_ct_dns)
    HOST_DNS=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner-Script darf nicht
    # durch `tee` maskiert werden (Grube 14).
    pct exec "$ct_id" -- env APP_DIR="$APP_DIR" DOCO_VERSION="$DOCO_CD_VERSION" \
        HTTP_PORT="$HTTP_PORT" METRICS_PORT="$METRICS_PORT" \
        REPO_URL="$REPO_URL" REPO_BRANCH="$REPO_BRANCH" POLL_INTERVAL="$POLL_INTERVAL" \
        GIT_ACCESS_TOKEN="$GIT_ACCESS_TOKEN" GIT_AUTH_DOMAINS="$GIT_AUTH_DOMAINS" \
        HOST_DNS="${HOST_DNS:-1.1.1.1}" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/doco-cd-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code=""

    header "✅ Verifikation"

    # systemd-Service aktiv?
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet doco-cd 2>/dev/null; then
            ok "Service doco-cd läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service doco-cd läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u doco-cd -e && pct exec $ct_id -- systemctl status doco-cd"
        fi
        sleep 1
    done

    # Compose-Service oben?
    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if ! grep -q '^doco-cd ' <<<"$ps_out"; then
        die "Compose-Service doco-cd fehlt oder ist nicht hochgekommen.\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR ps -a\n  Logs:  pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50"
    fi
    ok "Compose-Service läuft (doco-cd)"

    # Health-Endpoint antwortet? (Grube: curl -w gibt bei Verbindungsfehler bereits
    # 000 aus – NIE zusätzlich || echo 000 anhängen, sonst falsch-positiv.)
    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
               "http://127.0.0.1:${HTTP_PORT}/v1/health" || true)
        if [[ "$code" == "200" ]]; then
            ok "Health antwortet (HTTP 200 auf Port ${HTTP_PORT} /v1/health)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Health-Endpoint antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50 doco-cd"
        fi
        sleep 2
    done

    # nginx-Startseite: / muss auf die Swagger-UI weiterleiten (doco-cd hat kein Dashboard)
    local rcode=""
    rcode=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
            "http://127.0.0.1:${HTTP_PORT}/" || true)
    if [[ "$rcode" =~ ^(301|302|303|307|308)$ ]]; then
        ok "Startseite leitet weiter (HTTP ${rcode} → /docs/)"
    else
        die "Startseite liefert keinen Redirect auf /docs/ (HTTP ${rcode:-unbekannt}).\n  Debug: pct exec $ct_id -- nginx -t && pct exec $ct_id -- systemctl status nginx"
    fi

    # REST-API-Key: gleicher Header wie MCP; 200 beweist, dass API_KEYS korrekt
    # aus .env in die Compose-Interpolation gelangt ist.
    code=$(pct exec "$ct_id" -- env APP_DIR="$APP_DIR" HTTP_PORT="$HTTP_PORT" bash -c '
        set -u
        KEY=$(sed -n "s/^API_KEY=//p" "$APP_DIR/.env" 2>/dev/null | head -1)
        curl -s -o /dev/null --max-time 5 -w "%{http_code}" -H "x-api-key: $KEY" "http://127.0.0.1:${HTTP_PORT}/v1/api/projects" || true
    ' 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
        ok "REST-API-Key funktioniert (GET /v1/api/projects → HTTP 200)"
    else
        die "REST-API-Key-Authentifizierung fehlgeschlagen (HTTP ${code:-unbekannt}).\n  Prüfe API_KEY in ${APP_DIR}/.env und API_KEYS in ${APP_DIR}/docker-compose.yaml.\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50 doco-cd"
    fi

    # Swagger-UI (OPENAPI_ENABLED=true) – non-fatal
    local dcode=""
    dcode=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
            "http://127.0.0.1:${HTTP_PORT}/docs/" || true)
    if [[ "$dcode" =~ ^(200|301|302|307|308)$ ]]; then
        ok "Swagger-UI antwortet (HTTP ${dcode} auf /docs/)"
    else
        warn "Swagger-UI antwortet nicht (HTTP ${dcode:-000} auf /docs/) – Kern-API läuft trotzdem."
    fi

    # Prometheus-Metriken – non-fatal (Secondary-Port)
    local mcode=""
    mcode=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
            "http://127.0.0.1:${METRICS_PORT}/metrics" || true)
    if [[ "$mcode" == "200" ]]; then
        ok "Metriken antworten (HTTP 200 auf Port ${METRICS_PORT} /metrics)"
    else
        warn "Metriken antworten nicht (HTTP ${mcode:-000} auf Port ${METRICS_PORT}) – Kern läuft trotzdem."
    fi

    # Erreichbarkeit vom PROXMOX-HOST aus (die Nutzer-URL läuft über die CT-IP;
    # im CT-Loopback kann alles OK sein, während eine Firewall draußen blockt).
    local ct_ip="" host_code=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                    "http://${ct_ip}:${HTTP_PORT}/v1/health" || true)
        if [[ "$host_code" == "200" ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${HTTP_PORT}/v1/health (HTTP ${host_code})"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${HTTP_PORT}/v1/health)."
            info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
        fi
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🚀  doco-cd ist bereit!"

    local ct_ip="" api_key="" webhook_secret="" ver="" poll_url=""
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi
    api_key=$(pct exec "$CT_ID" -- sed -n 's/^API_KEY=//p' "$APP_DIR/.env" 2>/dev/null | head -1 || true)
    webhook_secret=$(pct exec "$CT_ID" -- sed -n 's/^WEBHOOK_SECRET=//p' "$APP_DIR/.env" 2>/dev/null | head -1 || true)
    ver=$(pct exec "$CT_ID" -- sed -n 's|^[[:space:]]*image: ghcr.io/kimdre/doco-cd:||p' "$APP_DIR/docker-compose.yaml" 2>/dev/null | head -1 | tr -d ' \r\n' || true)
    poll_url=$(pct exec "$CT_ID" -- sed -n "s/^[[:space:]]*- url:[[:space:]]*'\([^']*\)'.*/\1/p" "$APP_DIR/poll-config.yaml" 2>/dev/null | head -1 || true)

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Startseite:     http://${ct_ip}:${HTTP_PORT}  → 302 /docs/ (Swagger-UI)${NC}"
    echo -e "  ${GREEN}  📖 Swagger-UI:     http://${ct_ip}:${HTTP_PORT}/docs/${NC}"
    echo -e "  ${GREEN}  🔗 Webhook:        http://${ct_ip}:${HTTP_PORT}/v1/webhook${NC}"
    echo -e "  ${GREEN}  🤖 MCP:            http://${ct_ip}:${HTTP_PORT}/mcp${NC}"
    echo -e "  ${GREEN}  📊 Metriken:       http://${ct_ip}:${METRICS_PORT}/metrics${NC}"
    echo -e "  ${GREEN}  🔑 API-Key:        ${api_key:-<in .env>}   (Header: x-api-key)${NC}"
    echo -e "  ${GREEN}  🪝 Webhook-Secret: ${webhook_secret:-<in .env>}${NC}"
    if [[ -n "$poll_url" ]]; then
        echo -e "  ${GREEN}  📡 Polling:        ${poll_url}  (${APP_DIR}/poll-config.yaml)${NC}"
    else
        echo -e "  ${GREEN}  📡 Polling:        (nicht konfiguriert – --update --repo-url … oder Webhook)${NC}"
    fi
    echo -e "  ${GREEN}  🐚 Terminal:       pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔐 Root-PW:        ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer:      v${INSTALLER_VERSION} (upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
    echo -e "  ${GREEN}  📦 Image-Pin:      ghcr.io/kimdre/doco-cd:${ver:-${DOCO_CD_VERSION}}${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. Deployment-Repo anlegen: .doco-cd.yml (name: my-app) + compose.yaml"
    echo "     (Beispiel im README). Öffentliches Repo: keine Zugangsdaten nötig."
    echo "  2. Polling aktivieren:"
    echo "     ${ONE_LINER} --update --repo-url https://github.com/USER/REPO.git"
    echo "     – oder Webhook im Git-Provider auf http://${ct_ip}:${HTTP_PORT}/v1/webhook"
    echo "     mit dem Webhook-Secret richten (für GitHub/GitLab öffentliches HTTPS/Reverse-Proxy davor)."
    echo "  3. API testen:"
    echo "     curl -H 'x-api-key: <API-Key>' http://${ct_ip}:${HTTP_PORT}/v1/api/projects"
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Stack-Logs: pct exec ${CT_ID} -- docker compose --project-directory ${APP_DIR} logs -f"
    echo ""
    warn "doco-cd hat kein eigenes Dashboard: / leitet per nginx auf die Swagger-UI /docs/ weiter; Webhook (/v1/webhook) und MCP (/mcp) sind POST-Endpunkte, die API braucht den x-api-key-Header."
    warn "doco-cd steuert den Docker-Daemon IM CT (Docker-Socket gemountet) – nur vertrauenswürdige Deployment-Repos pollen lassen."
    warn "API-Key/Webhook-Secret stehen in ${APP_DIR}/.env (chmod 600); Swagger-UI und API sind im LAN erreichbar – Firewall/Reverse-Proxy beachten."
    warn "Daten (Git-Mirrors/Artefakte) liegen in ${APP_DIR}/data – ein --update erhält sie, pct destroy löscht sie."
    warn "Für Backups: pct backup / vzdump."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – bei IP-Wechsel Webhook-URL/API-Adresse neu ablesen; DHCP-Reservierung im Router empfohlen (oder --ip)."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🚀 Installiere doco-cd (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    # Bereits vorhanden?
    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    select_storage
    select_template

    # ID & Passwort
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if [[ -n "$CT_ID" ]]; then
        if pct status "$CT_ID" >/dev/null 2>&1 || qm status "$CT_ID" >/dev/null 2>&1; then
            die "ID $CT_ID ist bereits belegt (CT oder VM).\n  Andere ID wählen: --id <frei>"
        fi
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="dococd-$(date +%s)"
        fi
    fi

    # Container anlegen
    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"
    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    pct create "$CT_ID" "$TEMPLATE_VOLID" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"

    # STARTVERIFIKATION (Live-Fund ProxSmartHome, CT 210): pct create --start 1
    # meldet gescheiterten Spawn NICHT über den Exit-Code (sync_wait-Fehler nur
    # auf stderr, "✔ Container erstellt und gestartet" wäre gelogen) – Status
    # aktiv verifizieren, bevor es weitergeht.
    local start_ok="" i
    for i in $(seq 1 15); do
        if [[ "$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}')" == "running" ]]; then
            start_ok=1
            break
        fi
        sleep 1
    done
    if [[ -z "$start_ok" ]]; then
        die "Container $CT_ID startet nicht (pct create --start lief trotzdem Exit 0).\n\n  Häufigste Ursache: Template-Architektur passt nicht zum Host.\n  Prüfe: pct config $CT_ID | grep arch && dpkg --print-architecture\n  Aufräumen: pct destroy $CT_ID --purge\n  Neu (löscht den kaputten CT selbst):  ${ONE_LINER} --force"
    fi
    ok "Container $CT_ID erstellt und gestartet"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    if ! resolve_version; then
        DOCO_CD_VERSION="$FALLBACK_VERSION"
        warn "Release-/Image-Abfrage fehlgeschlagen – nutze gepinnten Fallback ${FALLBACK_VERSION}"
    fi
    info "Ziel-Image: ghcr.io/kimdre/doco-cd:${DOCO_CD_VERSION}"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update doco-cd"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"

    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    if ! resolve_version; then
        # API nicht erreichbar und kein --version: alten Pin behalten statt
        # still auf den Fallback zurückzugehen.
        local current=""
        current=$(pct exec "$ct_id" -- sed -n 's|^[[:space:]]*image: ghcr.io/kimdre/doco-cd:||p' "$APP_DIR/docker-compose.yaml" 2>/dev/null | head -1 | tr -d ' \r\n' || true)
        if [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
            DOCO_CD_VERSION="$current"
            warn "Release-/Image-Abfrage fehlgeschlagen – behalte bisherigen Image-Pin ${current}"
        else
            DOCO_CD_VERSION="$FALLBACK_VERSION"
            warn "Release-/Image-Abfrage fehlgeschlagen – nutze gepinnten Fallback ${FALLBACK_VERSION}"
        fi
    fi
    info "Ziel-Image: ghcr.io/kimdre/doco-cd:${DOCO_CD_VERSION}"

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – .env (Secrets) und Daten unter /data blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere doco-cd"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: .env (API-Key/Webhook-Secret), /opt/doco-cd/data"
    warn "(Git-Mirrors/Artefakte) und alle im CT von doco-cd deployten Docker-Container."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status doco-cd"
    info "Installer-Version: v${INSTALLER_VERSION} | Fallback-Image-Pin: ${FALLBACK_VERSION}"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" 'NR>1 && $1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    # Gestoppten CT nicht als "Service läuft nicht" fehldeklarieren
    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Stack/Health ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    if pct exec "$ct_id" -- systemctl is-active --quiet doco-cd 2>/dev/null; then
        ok "Service:   doco-cd läuft (systemctl is-active)"
    else
        err "Service:   doco-cd läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u doco-cd -e"
    fi

    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if [[ -n "$ps_out" ]]; then
        info "Stack:     $(echo "$ps_out" | tr '\n' ' ' | sed 's/ $//')"
    else
        warn "Stack:     docker compose ps lieferte nichts (Stack noch nie gestartet?)"
    fi

    # Konfiguration (ohne Secrets auszugeben)
    local ver="" poll_url=""
    ver=$(pct exec "$ct_id" -- sed -n 's|^[[:space:]]*image: ghcr.io/kimdre/doco-cd:||p' "$APP_DIR/docker-compose.yaml" 2>/dev/null | head -1 | tr -d ' \r\n' || true)
    if [[ -n "$ver" ]]; then
        info "Image:     ghcr.io/kimdre/doco-cd:${ver}"
    fi
    poll_url=$(pct exec "$ct_id" -- sed -n "s/^[[:space:]]*- url:[[:space:]]*'\([^']*\)'.*/\1/p" "$APP_DIR/poll-config.yaml" 2>/dev/null | head -1 || true)
    if [[ -n "$poll_url" ]]; then
        info "Polling:   ${poll_url} (${APP_DIR}/poll-config.yaml)"
    else
        info "Polling:   (nicht konfiguriert)"
    fi
    if pct exec "$ct_id" -- grep -q '^API_KEY=.' "$APP_DIR/.env" 2>/dev/null; then
        ok "API-Key:   gesetzt (in ${APP_DIR}/.env)"
    else
        warn "API-Key:   FEHLT in ${APP_DIR}/.env"
    fi
    if pct exec "$ct_id" -- grep -q '^WEBHOOK_SECRET=.' "$APP_DIR/.env" 2>/dev/null; then
        ok "Webhook:   Secret gesetzt (in ${APP_DIR}/.env)"
    else
        warn "Webhook:   Secret fehlt in ${APP_DIR}/.env"
    fi

    local ip code="" dcode="" rcode=""
    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
        rcode=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${HTTP_PORT}/" || true)
        if [[ "$rcode" =~ ^(301|302|303|307|308)$ ]]; then
            ok "Startseite: http://${ip}:${HTTP_PORT}/ → Redirect /docs/ (HTTP ${rcode})"
        else
            warn "Startseite: HTTP-Code ${rcode:-unbekannt} von http://${ip}:${HTTP_PORT}/"
        fi
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${HTTP_PORT}/v1/health" || true)
        if [[ "$code" == "200" ]]; then
            ok "Health:    http://${ip}:${HTTP_PORT}/v1/health  (HTTP ${code})"
        else
            warn "Health:    HTTP-Code ${code:-unbekannt} von http://${ip}:${HTTP_PORT}/v1/health"
        fi
        dcode=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${HTTP_PORT}/docs/" || true)
        if [[ "$dcode" =~ ^(200|301|302|307|308)$ ]]; then
            ok "Swagger:   http://${ip}:${HTTP_PORT}/docs/  (HTTP ${dcode})"
        else
            warn "Swagger:   HTTP-Code ${dcode:-unbekannt} von http://${ip}:${HTTP_PORT}/docs/"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
