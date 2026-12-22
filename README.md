# 🚀 doco-cd – Proxmox-Installer

Ein-Klick-Installer für [doco-cd](https://github.com/kimdre/doco-cd) (Apache-2.0) auf
Proxmox VE – im Stil der [Proxmox VE Community Scripts](https://community-scripts.org/).

**doco-cd** ist ein leichter, deklarativer **GitOps-Continuous-Deployment-Dienst für
Docker Compose** („einfache Portainer- bzw. ArgoCD-Alternative für Docker"): Er beobachtet
Git-Repositories per Polling und/oder Webhook und wendet die dort beschriebenen
Compose-Stacks automatisch auf einen Docker-Daemon an – inklusive REST-API, MCP-Server,
Swagger-UI, Prometheus-Metriken, SOPS-/Secret-Providern, Sync-Windows und Notifications.

## Installation (Einzeiler, auf dem Proxmox-Host als root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockerComposeDeploymentServer/main/install/doco-cd.sh)"
```

Das Script:

- erstellt einen **unprivilegierten LXC** (Default: 2 vCPU, 2 GB RAM, 6 GB Disk,
  Debian 13 bevorzugt, `nesting=1 keyctl=1`, `onboot=1`, Hostname `doco-cd`,
  nächste freie CT-ID ab 200 – **CT- und VM-IDs** werden beachtet). Template wird
  **arch-bewusst** gewählt (amd64/arm64 passend zum Host) und der Container-Start
  aktiv verifiziert (`pct create --start` meldet einen gescheiterten Spawn nicht
  über den Exit-Code).
- wählt den Storage automatisch: **Thin-Pool zuerst, aber nur mit Reserve**
  (mind. 25 % bzw. 5 GB bleiben frei), sonst `dir`/`lvm` mit genug freiem Platz.
  Ist beides knapp (z. B. voller Host), greift der Fallback auf einen Thin-Pool,
  solange nach der Disk mind. 5 GB frei bleiben (mit Warnung); reicht nirgends
  genug, bricht es **vor** `pct create` ab (`--storage`/`--rootfs` überschreiben).
- installiert **Docker CE + Compose v2** und **nginx** als Startseiten-/API-Proxy
  im CT: `http://<IP>:8080/` leitet auf die **Swagger-UI `/docs/`** weiter (doco-cd
  hat kein Dashboard unter `/`), doco-cd lauscht nur auf `127.0.0.1:18080`.
  doco-cd läuft als eigener, gehärteter Compose-Stack in `/opt/doco-cd`
  (offizielles distroless-Image
  `ghcr.io/kimdre/doco-cd:<pin>`, **kein `:latest`** – Image-Pin = neueste
  GitHub-Release, für die auch ein **ghcr-Image-Manifest existiert**
  (Verfügbarkeitsprüfung; Live-Fund: Release `v0.144.0` war veröffentlicht,
  Image `0.144.0` fehlte noch → nimmt automatisch `0.143.0`), Fallback `0.143.0`).
  Kein Build im CT.
- generiert `.env` (chmod 600) mit **`API_KEY`** (64 Hex, Rolle `full` für REST-API
  und MCP; Header `x-api-key`) und **`WEBHOOK_SECRET`** (64 Hex, Webhook-Signatur);
  idempotent – bestehende Secrets bleiben bei `--update` erhalten.
- aktiviert **Swagger-UI** (`/docs/`, `OPENAPI_ENABLED=true`) und **MCP-Server**
  (`/mcp`, `MCP_ENABLED=true`); REST-API unter `/v1/api`.
- **optionales Polling**: `--repo-url` schreibt `/opt/doco-cd/poll-config.yaml`
  (Bind-Mount → `/config/poll-config.yaml`); ohne `--repo-url` bleibt Polling aus,
  Webhook/API sind trotzdem sofort nutzbar.
- optional **private Repos**: `GIT_ACCESS_TOKEN` + `GIT_AUTH_DOMAINS` per
  Umgebungsvariable (landet in `.env`, erscheint nie in der Ausgabe) – Token wird
  nur an die angegebenen Hosts gesendet.
- härter den Container: `cap_drop: ALL`, `no-new-privileges`, Distroless-Image;
  Docker-Socket `/var/run/docker.sock` ist gemountet, damit doco-cd die Container
  **im selben LXC** verwaltet. Daten liegen sichtbar in `/opt/doco-cd/data` (→ `/data`).
- richtet **systemd** ein (`doco-cd.service`, `Restart=always`,
  `After=docker.service`) → reboot-sicher.
- verifiziert: Service aktiv, Compose-Service läuft, Health-Endpoint 200, **API-Key
  funktioniert** (`GET /v1/api/projects` → 200), Swagger-UI & Metriken, Erreichbarkeit
  vom Proxmox-Host.

Am Ende bekommst du (und im Summary auch die secrets):

- **Startseite/Web-UI:** `http://<LXC-IP>:8080/` → **302 auf `/docs/`** (Swagger-UI)
- **Health/API:** `http://<LXC-IP>:8080/v1/health`, REST `/v1/api/…` (mit `x-api-key`)
- **Webhook:** `http://<LXC-IP>:8080/v1/webhook` (Secret = `WEBHOOK_SECRET` in `.env`)
- **MCP:** `http://<LXC-IP>:8080/mcp` (Header `x-api-key`)
- **Metriken:** `http://<LXC-IP>:9120/metrics`

### Optionen (hinter dem schließenden Anführungszeichen anhängen)

```bash
... " --id 210 --memory 2048 --port 8080 --metrics-port 9120
... " --ip 192.168.1.50/24 --gateway 192.168.1.1     # statische IP
... " --repo-url https://github.com/USER/INFRA.git --repo-branch main --poll-interval 180
... " --version 0.144.0                              # Image-Pin überschreiben
... " --rootfs 12 --storage local-lvm                # größere Disk/anderer Storage
... " --force                                        # bestehenden CT neu aufsetzen
```

| Option | Default | Bedeutung |
|---|---|---|
| `--id ID` | nächste freie ab 200 | CT-ID (belegt in pct + qm wird übersprungen) |
| `--hostname NAME` | `doco-cd` | Container-Hostname |
| `--storage NAME` | automatisch | Thin-Pool nur mit Reserve, sonst dir/lvm |
| `--rootfs GB` | `6` | Disk (Docker CE + doco-cd ≈ 1,7 GB real + Platz für Deployments) |
| `--cores N` / `--memory MB` / `--swap MB` | `2` / `2048` / `1024` | vCPU/RAM/Swap |
| `--bridge BR` | `vmbr0` | Netzwerk-Bridge |
| `--ip CIDR` / `--gateway GW` | DHCP | statische IP statt DHCP |
| `--password PW` / `--sshkey PFAD\|URL` | generiert / – | Root-Passwort / SSH-Public-Key |
| `--port PORT` | `8080` | nginx-Einstieg (Startseite/Redirect `/docs/` + Proxy; 18080 intern reserviert) |
| `--metrics-port PORT` | `9120` | Prometheus-Metriken (direkt aus dem Container) |
| `--repo-url URL` | – | Deployment-Repo für Polling (`https://`, `ssh://`, `git@host:repo.git`) |
| `--repo-branch REF` | `main` | Branch/Tag fürs Polling |
| `--poll-interval S` | `180` | Poll-Intervall in Sekunden (min. 10) |
| `--version V` | neueste Release mit ghcr-Image | Image-Pin ohne führendes `v` |
| `--non-interactive` | – | keine Rückfragen (Skript läuft ohnehin ohne Prompts) |
| `--force` / `--yes` | – | CT neu aufsetzen / Rückfragen überspringen |
| `--update` / `--uninstall` / `--status` / `--debug` | – | Verwaltungsmodi |

**Secrets per Umgebung** (sicherer als CLI-Argumente):

```bash
GIT_ACCESS_TOKEN=ghp_xxx \
  bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockerComposeDeploymentServer/main/install/doco-cd.sh)" \
  -- --repo-url https://github.com/USER/PRIVAT.git
```

`GIT_AUTH_DOMAINS` (YAML-Liste, Default `- domains: [github.com]`) legt fest, an welche
Hosts der Token gehen darf (z. B. `- domains: [github.com, gitlab.example.com]`).

## Schnellstart: erstes Deployment

1. **Deployment-Repo** anlegen (public reicht für den Start):

   ```yaml
   # .doco-cd.yml
   name: hello
   ```

   ```yaml
   # compose.yaml
   services:
     hello:
       image: traefik/whoami:v1.10.1
       ports:
         - "18080:80"
   ```

   Beides committen und pushen. doco-cd sucht `compose.yaml`/`docker-compose.yaml`
   im Repo-Root (Unterordner: `working_dir: <dir>`).

2. **Polling aktivieren** (intervallbasiert, kein Inbound nötig):

   ```bash
   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockerComposeDeploymentServer/main/install/doco-cd.sh)" \
     -- --update --repo-url https://github.com/USER/REPO.git
   ```

   Oder Webhook im Git-Provider auf `http://<CT-IP>:8080/v1/webhook` richten
   (Secret aus `/opt/doco-cd/.env`, für öffentliche Provider nur über HTTPS-Reverse-Proxy
   wie Traefik/Caddy und niemals über Klartext-HTTP). Der erste Poll läuft sofort beim
   Start; danach innerhalb des Intervalls. Ergebnis:

   ```bash
   curl -H "x-api-key: <API_KEY>" http://<CT-IP>:8080/v1/api/projects
   curl http://<CT-IP>:18080      # Beispiel: whoami-Container im selben CT
   ```

## Update / Status / Deinstallation / Debug

```bash
... " --update      # neueste Release-Version ziehen; .env, poll-config.yaml und /data bleiben
... " --status      # Service, Stack, Image-Pin, Polling-Repo, API-Key, Health & Swagger
... " --uninstall   # CT stoppen + löschen (ALLE Daten weg!); --yes überspringt Rückfrage
... " --debug       # voller bash -x-Trace
```

- `--update` zieht die **neueste Release-Version mit verfügbarem ghcr-Image**
  (oder `--version V`), lädt neu, recreatet den Stack und verifiziert alles erneut.
  Ist die Release-/Image-Abfrage nicht erreichbar, bleibt der bisherige Pin erhalten –
  kein stilles Downgrade; eine Neuinstallation nutzt dann den gepinnten Fallback `0.143.0`.
- `--update --repo-url …` **ersetzt** `poll-config.yaml`; ohne `--repo-url` bleibt die
  bestehende Datei (auch manuell mit mehreren Repos) unangetastet.
- Bei GitHub-API-/ghcr-Ausfall behält `--update` den bisherigen Pin (kein stilles
  Downgrade).

## Architektur im LXC

```
┌─ LXC „doco-cd“ (unprivileged, Docker-in-LXC, nesting=1,keyctl=1) ──────────┐
│  nginx (systemd, Port 8080): / → 302 /docs/, sonst Proxy → 127.0.0.1:18080  │
│                                                                             │
│  systemd: doco-cd.service (Type=simple, Restart=always, After=docker)      │
│    ExecStart: docker compose up --pull=missing  (Prozess = Stack-Supervisor)│
│                                                                             │
│  docker compose (name: doco-cd, /opt/doco-cd/docker-compose.yaml):          │
│   doco-cd  ghcr.io/kimdre/doco-cd:<pin>   (distroless, cap_drop ALL,        │
│            127.0.0.1:18080→80  API/Webhooks/Health/Swagger/MCP (nur lokal) │
│            0.0.0.0:9120→9120   Prometheus-Metriken)                         │
│            Volumes: /var/run/docker.sock, ./data:/data,                    │
│                     ./poll-config.yaml:/config/poll-config.yaml:ro (opt.)   │
│                                                                             │
│  /opt/doco-cd/.env (600): API_KEY, WEBHOOK_SECRET, [GIT_ACCESS_TOKEN,       │
│                           GIT_AUTH_DOMAINS]                                 │
│  /opt/doco-cd/data: Git-Mirrors, Artefakte, SOPS-/Secret-Arbeitsdaten       │
│  /opt/doco-cd/poll-config.yaml: Polling-Repos (optional)                    │
│                                                                             │
│  Von doco-cd deployte Stacks: eigene Docker-Container im selben CT          │
│  (Ports aus deren compose.yaml → über <CT-IP>:<Port> erreichbar)            │
└─────────────────────────────────────────────────────────────────────────────┘
```

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| doco-cd solo + kleine Stacks | 1–2 | 1024–2048 MB | 6–8 GB |
| Default hier (Docker + erste Deployments) | 2 | 2048 MB | 6 GB |
| viele/große Images, Builds in Deployments | 2–4 | 4096 MB+ | 16 GB+ (`--rootfs`, ggf. `--storage local-lvm`) |

doco-cd selbst ist ein winziges Go-Binary (~40–80 MB Image); Docker CE, Compose und die
von dir deployten Images bestimmen den Platzbedarf. Die CT-Disk lässt sich später mit
`pct resize <CTID> rootfs 16G` vergrößern.

## Sicherheitshinweise & Stolpersteine

- **Docker-Socket = Host-Rechte im CT:** doco-cd steuert den Docker-Daemon im LXC. Nur
  vertrauenswürdige Deployment-Repos pollen lassen, die API nicht ins Internet stellen;
  `API_KEY` und `WEBHOOK_SECRET` sind Zugangsdaten (`/opt/doco-cd/.env`, chmod 600).
  Ein Socket-Proxy zur Rechteeingrenzung ist optional in der Upstream-Doku beschrieben.
- **Kein Dashboard unter `/`:** doco-cd hat keine eigene Web-UI; der nginx davor
  leitet `/` auf die Swagger-UI `/docs/` um. Webhook (`/v1/webhook`) und MCP (`/mcp`)
  sind POST-Endpunkte, die REST-API braucht den Header `x-api-key`.
- **Webhooks** brauchen einen von außen erreichbaren HTTPS-Endpunkt (Reverse-Proxy mit
  TLS); das Webhook-Secret niemals über Klartext transportieren.
- **LXC statt VM:** unprivilegiert + `nesting=1,keyctl=1` reicht für Docker CE/Compose
  und doco-cd (auf Proxmox VE 9 live verifiziert). Keine Kernel-Module/GPU nötig.
- **Storage:** Auto-Wahl lässt Thin-Pools nur mit 25 %/min. 5 GB Reserve zu; auf vollen
  Hosts wird automatisch `dir`/`lvm` genommen oder mit klarer Meldung abgebrochen.
- **DHCP:** Bei IP-Wechsel ändert sich die API-/Webhook-URL; DHCP-Reservierung im Router
  oder `--ip` empfehlenswert.
- **Backup:** `pct backup`/vzdump; ein `--update` erhält alle Daten, `--uninstall`
  bzw. `pct destroy` löscht `.env`, `/opt/doco-cd/data` und alle deployten Container.
- **Erster Poll:** doco-cd pollt sofort nach dem Start – ein leeres Deployment-Repo
  führt zu einem fehlgeschlagenen Poll (in den Logs sichtbar, kein Beinbruch).
- **SSRF/Netz:** doco-cd läuft im CT-Netz; es erreicht nur, was der CT erreicht.

## Lizenz

Installer: MIT (siehe [LICENSE](LICENSE)). doco-cd selbst ist Apache-2.0 durch
[kimdre/doco-cd](https://github.com/kimdre/doco-cd).

## Live-Test auf Proxmox VE

**Real auf Proxmox VE 9.1.1 getestet (2026-12-22, ProxSmartHome `10.120.1.11`, GUI `https://10.120.1.11:8006/`):**

- Installer-Stand: **v1.0.3**, Commit `96c70f0`, Script-SHA256
  `c337fe8846e447589abce5d615d6405aaef9c24c712320b47cdb173677092667` – über den
  **veröffentlichten One-Liner** geladen
  (`bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/DockerComposeDeploymentServer/main/install/doco-cd.sh)" -- --non-interactive --id 215`):
  Inner-Setup bis „Setup abgeschlossen“ grün, anschließender `--update`-Lauf über
  denselben veröffentlichten One-Liner → **Exit 0** inkl. kompletter Verifikation
- Frischer CT **215** `doco-cd`, unprivileged, `onboot: 1`, `features: nesting=1,keyctl=1`,
  `rootfs: local:6G` (Auto-Storage-Wahl bei 24,4 GB freiem `local`), IP **`10.120.1.241`**
- **nginx-Startseite:** `GET http://10.120.1.241:8080/` → **302** auf `/docs/`;
  Chromium (Playwright) folgt dem Redirect und lädt die **Swagger-UI** (Titel
  „Doco-CD REST API - Swagger UI“, 0 Konsolenfehler); `GET /docs/` = `200`
- doco-cd **`0.143.0`** (Verfügbarkeitsprüfung übersprang `0.144.0`, da noch kein
  ghcr-Image existierte); `systemctl is-active doco-cd` = `active`, `nginx` = `active`,
  Compose `doco-cd running healthy`; Ports: nginx `0.0.0.0:8080`, doco-cd nur
  `127.0.0.1:18080`, Metriken `0.0.0.0:9120`
- HTTP vom Host: `GET /v1/health` = `200`, `GET :9120/metrics` = `200`,
  `GET /v1/api/projects` mit `x-api-key` = `200`, `POST /mcp` (mit `x-api-key`) = `200`
- **Reboot-Test** (`pct reboot 215`): doco-cd + nginx wieder `active` nach ~4 s,
  IP unverändert `10.120.1.241`, Startseite `302 → /docs/`, Health/API/Metriken `200`,
  `onboot: 1`
- **Update-Test** (derselbe veröffentlichte One-Liner mit `-- --update`): Exit 0,
  `.env`-SHA256 vorher = nachher `eb13b858…`, Daten-Marker in `/opt/doco-cd/data`
  SHA256 unverändert `60d8b5ad…`, Startseite/Health/API/Swagger/Metriken grün
- **Polling-Pfad** (v1.0.2-Lauf auf ProxSmartHome): `--update --repo-url …` schrieb
  `poll-config.yaml`, mountete sie in den Container; doco-cd-Log
  `poll configuration found, scheduling polling jobs`, Clone erfolgreich
- **Funktionsnachweis Deployment** (v1.0.2-Lauf auf demselben Host): lokales Git-Repo
  per Polling → doco-cd deployte `demo-whoami-1` (`:18080`), Log
  `job completed successfully`; `curl http://<CT-IP>:18080` lieferte die whoami-Antwort
- `--status` über den veröffentlichten One-Liner: Startseite/Service/Stack/Image/API-Key/
  Health/Swagger grün
- Hinweis: `v0.143.0` meldet im Log `new application version available`, weil GitHub
  `v0.144.0` schon veröffentlicht hat, das ghcr-Image aber noch fehlt – sobald es
  erscheint, zieht `--update` automatisch nach.
