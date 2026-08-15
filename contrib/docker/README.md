# HexStrike-AI MCP (Docker)

A single self-contained Kali image that runs **HexStrike-AI** and exposes its
150+ security tools as a **Streamable HTTP MCP server** (endpoint `/mcp`) that
any native MCP client can connect to directly. Set **`OPENAPI=true`** to instead
front it with **[mcpo](https://github.com/open-webui/mcpo)** and serve an OpenAPI
schema + `/docs` UI (for Open WebUI, `curl`, and OpenAPI-only agents).

> **Authorized use only.** This image bundles offensive security tooling
> (port scanners, exploit frameworks, password crackers, web fuzzers, C2-style
> responders). Run it **only** against systems you own or are explicitly
> authorized to test. You are responsible for how it is used.

---

## Architecture

```
   default: MCP client         OPENAPI=true: OpenAPI client
   (Streamable HTTP, /mcp)      (Open WebUI, curl)
                 │                        │
                 │                   ┌────▼────┐  wraps stdio MCP as OpenAPI
                 │                   │  mcpo   │  (/opt/mcpo-venv)
                 │                   └────┬────┘
                 │  streamable-http       │ stdio
                 └───────────┬────────────┘
                    exposed port :8000
        ┌───────────────────▼─────────────┐
        │ hexstrike_mcp.py │  FastMCP      │  (/opt/hexstrike-venv)
        └───────────────────┬─────────────┘
                 │ HTTP  --server http://127.0.0.1:8888
      ┌──────────▼───────────┐
      │ hexstrike_server.py  │  Flask REST API (:8888)  (/opt/hexstrike-venv)
      └──────────┬───────────┘
                 │ subprocess
        ┌────────▼─────────┐
        │  security tools  │  nmap, nuclei, sqlmap, ghidra, ...
        └──────────────────┘
```

In the **default** mode `hexstrike_mcp.py` binds the exposed port itself and
speaks the MCP Streamable HTTP transport at `/mcp`. With **`OPENAPI=true`** it is
instead spawned over stdio behind `mcpo`, which serves OpenAPI on the same port.

Two **isolated Python venvs** are used because HexStrike pins
`fastmcp>=0.2.0,<1.0.0` (an older `mcp`) while mcpo needs a newer `mcp` — they
cannot coexist in one environment:

| venv | Python | Contents | Runs |
|------|--------|----------|------|
| `/opt/hexstrike-venv` | 3.13 | `requirements.txt` (flask, fastmcp, pwntools, angr, selenium, …) | `hexstrike_server.py` + `hexstrike_mcp.py` |
| `/opt/mcpo-venv` | system 3 | `mcpo` | `mcpo` |

Startup order is enforced by `entrypoint.sh`: Flask API first → health-gate on
`/health` → then the front-end (the MCP server by default, or `mcpo` when
`OPENAPI=true`), which connects back to Flask. The `mcpo` venv is only used in
OpenAPI mode.

---

## Build

Most of the HexStrike repo is **git-cloned inside the image** at build time,
not copied from the host. The build context is the **repo root** so the
Dockerfile can overlay the patched `hexstrike_mcp.py` (which lives at the repo
root) onto that clone.

```bash
# from the repo root
docker build -f contrib/docker/Dockerfile -t hexstrike-ai-mcp:latest .
# builds regardless of transport; the transport is chosen at run time (OPENAPI)
```

Or with Compose (paths in `docker-compose.yml` already point the context at
the repo root, so run it from this directory):

```bash
# from contrib/docker/
docker compose build
```

> First build is large and slow: Kali pulls a lot of security packages
> (`seclists` alone is ~1 GB) plus Go/gem/pip builds. Expect a multi-GB image.
> The build targets **amd64** (several prebuilt binaries — rustscan, x8,
> aquatone, pwninit, pwndbg, helm/opa/kube-bench/terrascan — are x86_64).

---

## Run

**Default — Streamable HTTP MCP server** (endpoint `/mcp`):

```bash
docker compose up -d
```

or plain Docker:

```bash
docker run -d --name hexstrike-ai-mcp \
  -p 8000:8000 -p 127.0.0.1:8888:8888 \
  --shm-size=2g \
  --cap-add=NET_ADMIN --cap-add=NET_RAW \
  hexstrike-ai-mcp:latest
# MCP endpoint -> http://localhost:8000/mcp
```

**OpenAPI mode** — front with `mcpo` (`/docs` UI), optionally API-key gated:

```bash
OPENAPI=true MCPO_API_KEY='choose-a-long-secret' docker compose up -d
# then open http://localhost:8000/docs
```

**Unraid** — an Unraid Community-Applications template is provided at
[`unraid/hexstrike-ai-mcp.xml`](unraid/hexstrike-ai-mcp.xml). Add it via
*Docker → Add Container → Template* (or point CA's "Install from URL" at the raw
file). It publishes only the front-end (8000), maps `/config` to
`/mnt/user/appdata/hexstrike-ai`, includes `/dev/net/tun` + the required
capabilities/sysctl/shm, and exposes the VPN and transport options as fields.

### Ports

| Port | Service | Purpose |
|------|---------|---------|
| **8000** | front-end | **Primary.** `/mcp` (default MCP transport) or `/docs` + `/openapi.json` (when `OPENAPI=true`). Point clients here. |
| 8888 | hexstrike Flask API | Optional/debug, **published to loopback only** (`127.0.0.1:8888`). Unauthenticated command/file endpoints — never publish network-wide. |

### Environment variables

| Var | Default | Meaning |
|-----|---------|---------|
| `OPENAPI` | *(false)* | *(false)* = Streamable HTTP MCP server at `/mcp` (**default**). `true` = OpenAPI via mcpo at `/docs`. See [Transports](#transports-mcp-default-vs-openapi). |
| `MCPO_API_KEY` | *(empty)* | **OPENAPI mode only.** If set, mcpo requires `Authorization: Bearer <key>` on every request. If empty, the endpoint is **unauthenticated**. Ignored in the default MCP mode (which has no built-in auth). |
| `MCP_DISABLE_DNS_REBINDING_PROTECTION` | *(false)* | **Default (MCP) mode only.** FastMCP's streamable-http transport validates the `Host` header (DNS-rebinding protection) and by default only accepts `localhost`, so a client connecting to the published port **from another host is rejected**. Set to `true` (`1`/`yes`/`on`) when the server is intentionally reached from other machines. Ignored in `OPENAPI` mode. Only disable it behind a trusted network/proxy. |
| `PORT` | `8000` | Exposed front-end port (the MCP server or mcpo). `MCPO_PORT` is accepted as a legacy alias. |
| `HEXSTRIKE_PORT` | `8888` | Flask API port. |

### Secrets — `.env`

Private values (`MCPO_API_KEY`, `MULLVAD_ACCOUNT`, `MULLVAD_PRIVATE_KEY`,
`MULLVAD_ADDRESS`) live in a git-ignored **`.env`** file (perms `600`), not on the
command line. `docker compose` loads it automatically; for plain Docker use
`--env-file .env`. It is excluded from the image build context, so secrets never
bake into a layer. Copy `.env.example` → `.env` to start. Non-secret config
(`OPENAPI`, `MULLVAD_LOCATION`, ports) stays in `docker-compose.yml` or on
the command line.

```bash
# compose (auto-loads .env); OPENAPI is non-secret so pass it inline:
OPENAPI=true PUBLISH_PORT=8334 docker compose up -d
# plain docker (default MCP transport on host port 8334):
docker run -d --env-file .env -p 8334:8000 \
  --cap-add=NET_ADMIN --cap-add=NET_RAW --device /dev/net/tun \
  --sysctl net.ipv4.conf.all.src_valid_mark=1 --shm-size=2g \
  -e MULLVAD_LOCATION=ca hexstrike-ai-mcp:latest
```

### Runtime notes

- `--shm-size=2g` / `shm_size: '2gb'` is required for the headless Chromium
  browser agent and `aquatone`; without it headless Chrome crashes.
- `NET_ADMIN` / `NET_RAW` enable raw-socket tools (`nmap -sS`, `masscan`,
  `responder`, `arp-scan`). Drop them if you only run connect-scans.
- The container runs as root, so Chromium is launched with `--no-sandbox`
  `--headless=new` `--disable-dev-shm-usage`. Selenium is pointed at the
  **system** `/usr/bin/chromedriver` (`CHROMEDRIVER` env) so it works offline
  and never downloads a driver via webdriver-manager.

### Scan throughput

High-connection tools (ffuf, feroxbuster, nuclei, masscan, rustscan, nmap) are
throttled far more by container/runtime limits than by the tools themselves. The
compose file and Unraid template ship with:

- **`nofile` ulimit = 1048576** — Docker's default (often 1024) makes high-socket
  tools serialize; this is the single biggest broad win.
- **Namespaced sysctls** — `net.ipv4.ip_local_port_range=1024 65535` (avoid
  ephemeral-port exhaustion), `net.core.somaxconn=1024`, `net.ipv4.tcp_tw_reuse=1`.
- Server defaults tuned at build (`patch-server.py`): nikto runs with
  `-nolookup -maxtime 1500`, multi-tool workflow concurrency raised 5 → 10, and
  gobuster/sqlmap default thread counts raised.

Two things this can't fix from inside the container:

- **VPN egress is a hard ceiling.** With Mullvad/WireGuard on, *all* scan traffic
  funnels through one tunnel (single relay bandwidth + RTT, MTU 1380) and the
  kill switch marks every connection via conntrack. Raw SYN scans (`nmap -sS`,
  masscan) through the userspace tunnel are especially slow. For maximum
  throughput, run those scans without the VPN, or accept the tunnel's cap.
- **conntrack table is host-global.** Docker rejects `net.netfilter.nf_conntrack_max`
  as a per-container sysctl, and the kill switch is conntrack-heavy. If high-rate
  scans stall, raise it on the **Docker host**:
  `sudo sysctl -w net.netfilter.nf_conntrack_max=524288` (persist in
  `/etc/sysctl.d/`).

nikto itself is single-threaded and sequential — it will never be "fast"; for
broad web checks prefer nuclei (parallel). nmap already defaults to `-T4 -Pn`;
add `--min-rate <pps> -n` for more, but aggressive rates through the VPN cause
drops and get *slower*.

### Self-check & provenance

The image ships **`hexstrike-doctor`**, a self-check that prints build
provenance and probes every tool the server expects, reporting `OK` / `MISSING`
/ `BROKEN`. It exits non-zero if anything is missing or broken, so it doubles as
a CI gate.

```bash
docker exec hexstrike-ai-mcp hexstrike-doctor      # against a running container
docker run --rm --entrypoint hexstrike-doctor hexstrike-ai-mcp:latest
```

Build provenance is stamped into OCI labels, the `HEXSTRIKE_VERSION` /
`HEXSTRIKE_GIT_SHA` / `HEXSTRIKE_BUILD_DATE` env vars, and `/etc/hexstrike-build`.
Pass it at build time:

```bash
docker build -f contrib/docker/Dockerfile \
  --build-arg VERSION=$(git describe --tags --always) \
  --build-arg GIT_SHA=$(git rev-parse HEAD) \
  --build-arg BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ) \
  -t hexstrike-ai-mcp:latest .
# inspect later:  docker inspect -f '{{json .Config.Labels}}' hexstrike-ai-mcp:latest
```

---

## Persistent data — one `/config` mount

All state that must survive restarts and image rebuilds is consolidated under a
**single** in-container directory, **`/config`**. On startup `entrypoint.sh`
symlinks each tool's own default location into a subdir of `/config`, so you
mount just one appdata folder and everything persists:

```bash
# compose: the default named volume, or point it at a host appdata folder
#   - /mnt/user/appdata/hexstrike:/config   # Unraid
#   - ./appdata:/config                      # local folder
docker compose up -d

# plain docker
docker run -d --name hexstrike-ai-mcp -p 8000:8000 \
  -v /mnt/user/appdata/hexstrike:/config \
  --shm-size=2g --cap-add=NET_ADMIN --cap-add=NET_RAW \
  hexstrike-ai-mcp:latest
```

What lands under `/config`:

| `/config` subdir | Relocated from | Contents |
|------------------|----------------|----------|
| `mullvad/` | (Mullvad state dir) | Registered WireGuard **private key + address** — reused across restarts (see below) |
| `nuclei-templates/` | `/root/nuclei-templates` | nuclei templates (large, auto-updated) |
| `dot-config/` | `/root/.config` | subfinder / amass / httpx / nuclei / theHarvester config + API keys |
| `cache/` | `/root/.cache` | trivy vuln DB and other tool caches |
| `pdtm/` | `/root/.pdtm` | ProjectDiscovery tool-manager state |
| `msf4/` | `/root/.msf4` | metasploit db / loot / creds / history |
| `recon-ng/` | `/root/.recon-ng` | recon-ng workspaces + keys |
| `hexstrike_files/` | `/tmp/hexstrike_files` | server file-operations workspace |
| `hexstrike_envs/` | `/tmp/hexstrike_envs` | server-built python venvs (expensive to rebuild) |

Existing content at any of those paths is migrated into `/config` once on first
run, then replaced with the symlink. If nothing is mounted at `/config` the
container still runs — writes just land in its ephemeral layer and are lost on
`docker rm`. Override the location with `CONFIG_DIR` (defaults to `/config`).

> **Mullvad key persistence.** Previously the container registered a **new**
> WireGuard key with Mullvad on every start; Mullvad caps keys per account, so
> after a handful of restarts registration failed and the container refused to
> start. Now the key is registered **once** and saved to `/config/mullvad/`,
> then reused on every subsequent start. Delete `/config/mullvad/` to force a
> fresh registration. Supplying `MULLVAD_PRIVATE_KEY`+`MULLVAD_ADDRESS` still
> overrides both and skips registration entirely.

---

## Transports: MCP (default) vs. OpenAPI

The front-end on the exposed port has two modes, selected by `OPENAPI`:

| `OPENAPI` | Exposed port serves | Endpoint | Auth |
|-----------|---------------------|----------|------|
| *(unset / false)* — **default** | **`hexstrike_mcp.py` directly**, as a Streamable HTTP MCP server (no mcpo, no stdio bridge) | `/mcp` | none (front it with a proxy if needed) |
| `true` | **mcpo** OpenAPI proxy over the stdio MCP server | `/docs`, `/openapi.json`, `/<tool>` | `MCPO_API_KEY` (bearer) |

In the default MCP mode the server binds `0.0.0.0:<exposed port>` and speaks the
MCP **Streamable HTTP** transport at `/mcp` — point a native MCP client
(`"type": "streamable-http", "url": "http://<host>:<port>/mcp"`) straight at it.
The Flask tool backend (`:8888`) and VPN egress work identically in both modes.

```bash
# OpenAPI (mcpo) on host port 8334, egress via Mullvad CA:
docker run -d --name hexstrike-ai-mcp -p 8334:8000 \
  --cap-add=NET_ADMIN --cap-add=NET_RAW --device /dev/net/tun \
  --sysctl net.ipv4.conf.all.src_valid_mark=1 --shm-size=2g \
  -e OPENAPI=true -e MCPO_API_KEY='choose-a-long-secret' \
  -e MULLVAD_ACCOUNT=<your-mullvad-account-number> -e MULLVAD_LOCATION=ca \
  hexstrike-ai-mcp:latest
# OpenAPI docs -> http://<host>:8334/docs
```

---

## Routing egress through Mullvad VPN

The image can tunnel **all container-initiated (outbound) traffic** — every
security tool, DNS, updates — through **Mullvad WireGuard**, while the published
front-end port stays reachable from outside. This is opt-in: set `MULLVAD_ACCOUNT`.

```bash
docker run -d --name hexstrike-ai-mcp --restart unless-stopped \
  -p 8334:8000 \
  --cap-add=NET_ADMIN --cap-add=NET_RAW \
  --device /dev/net/tun \
  --sysctl net.ipv4.conf.all.src_valid_mark=1 \
  --shm-size=2g \
  -e MCPO_API_KEY=fake-key \
  -e MULLVAD_ACCOUNT=<your-mullvad-account-number> \
  -e MULLVAD_LOCATION=ca \
  hexstrike-ai-mcp:latest
```

Here the host's port **8334** forwards to the container's front-end (`:8000`), and
every connection the container *initiates* exits through a Canadian Mullvad
relay. Inbound requests to `:8334` are answered directly (not via the VPN) using
policy routing, so the API keeps working.

**How it works** (`vpn-up.sh`, run by the entrypoint before the app starts):
1. Uses a persisted WireGuard key from `MULLVAD_STATE_DIR` (`/config/mullvad`
   when `/config` is mounted) if present; otherwise registers one with the
   Mullvad account and saves it there for reuse. A key you supply via
   `MULLVAD_PRIVATE_KEY`+`MULLVAD_ADDRESS` overrides both. Then selects an
   active relay for `MULLVAD_LOCATION`.
2. Brings up `wg0` and sets the **default route** through it; pins the tunnel's
   own encrypted packets to the real interface so they don't recurse.
3. **Split routing for inbound:** connections arriving on the published port are
   `CONNMARK`-tagged and their replies routed back out the original gateway, so
   the published port answers normally while everything else goes via the VPN.
4. Points DNS at Mullvad (`10.64.0.1`) to avoid DNS leaks.
5. **Kill switch** (`MULLVAD_KILLSWITCH=1`, default): drops any egress that is
   not the tunnel, so tools can never leak your real IP. If the VPN is requested
   but fails to come up, the container refuses to start (fail-closed).

### Rotating the exit IP

Mullvad exit IPs are shared and often rate-limited/blocklisted by scan targets,
so a fresh IP mid-engagement is useful. Request one on demand:

```bash
docker exec hexstrike-ai-mcp vpn-newip
# 🔄 new exit IP: 198.51.100.7 -> 203.0.113.42  (relay ca-mtr-wg-104)
```

It re-establishes the tunnel onto a **different** relay for your `MULLVAD_LOCATION`
(chosen at random, never the current one) and prints the before/after exit IP.
The current relay is persisted under `/config/mullvad`, so rotation also holds
across restarts. Widen `MULLVAD_LOCATION` to a country/city (not a single relay
hostname) so there's more than one relay to rotate between. Re-establishes are
locked, so this is safe to run while the reconnect watchdog is active. (Mullvad
only — a generic WireGuard tunnel has one fixed endpoint.)

Pass a location to rotate into a specific country/city (persists for later
reconnects too):

```bash
docker exec hexstrike-ai-mcp vpn-newip us      # or a city code (nyc) / relay host
```

The AI agent can drive this over MCP: **`vpn_get_status`** reports the current
exit IP / relay / whether traffic is actually tunneled / blocklist status,
**`vpn_get_ip_country_codes`** lists the valid country/city codes, and
**`vpn_get_new_ip(country="us")`** rotates (blocking until the new tunnel is up)
— so an agent can check for leaks/blocks and switch exit IP or country itself.

### VPN environment variables

| Var | Default | Meaning |
|-----|---------|---------|
| `MULLVAD_ACCOUNT` | *(empty)* | Mullvad account number. **Set this to enable the VPN.** Empty = no VPN. |
| `MULLVAD_LOCATION` | `ca` | Exit location: country code (`ca`), city code (e.g. `mtr`), or a full relay hostname (e.g. `ca-tor-wg-001`). |
| `MULLVAD_PRIVATE_KEY` / `MULLVAD_ADDRESS` | *(empty)* | Optional: reuse a pre-registered WireGuard key + tunnel address instead of registering one (Mullvad limits keys per account). Overrides the persisted key. |
| `MULLVAD_STATE_DIR` | `/config/mullvad` | Where the registered key + address are saved and reused across restarts. Defaults under `/config` when the entrypoint relocates it; otherwise `/var/lib/hexstrike/mullvad`. |
| `MULLVAD_DNS` | `10.64.0.1` | In-tunnel DNS resolver. |
| `VPN_KILLSWITCH` | `1` | `1` = block all non-tunnel egress. `0` = allow (not recommended). Applies to whichever provider is active. `MULLVAD_KILLSWITCH` is still honored as a legacy alias. |

### Generic WireGuard (any provider)

Not tied to Mullvad — you can route egress through **any** WireGuard endpoint
(a commercial provider, your own `wg` server, a cloud bastion). This path takes
precedence over Mullvad when configured. **IPv4-only**: IPv6 `Address`/`AllowedIPs`
lines are ignored and IPv6 egress is blocked to prevent leaks.

Three ways to supply it, easiest first:

1. **Drop a config file (zero env).** Put a standard `wg-quick` config at
   `<appdata>/wireguard/wg0.conf` (i.e. `/config/wireguard/wg0.conf` inside the
   container). It's auto-detected at startup — no environment variables needed.
2. **Point at a config explicitly:** `-e WIREGUARD_CONF=/config/wireguard/my.conf`.
3. **Pass the fields directly** (these override a conf file if both are set):

| Var | Meaning |
|-----|---------|
| `WIREGUARD_CONF` | Path to a `wg-quick` `.conf`. Its `[Interface]` (`PrivateKey`, `Address`, `DNS`, `MTU`) and `[Peer]` (`PublicKey`, `Endpoint`, `AllowedIPs`, `PersistentKeepalive`) are read. |
| `WG_PRIVATE_KEY` | Client private key (overrides `Interface.PrivateKey`). |
| `WG_ADDRESS` | Client tunnel address incl. CIDR, e.g. `10.2.0.2/32` (overrides `Interface.Address`). |
| `WG_PEER_PUBLIC_KEY` | Server public key (overrides `Peer.PublicKey`). |
| `WG_ENDPOINT` | Server `host:port`, e.g. `vpn.example.com:51820` (overrides `Peer.Endpoint`). A hostname is resolved once at startup, before the kill switch. |
| `WG_DNS` | In-tunnel DNS server. Optional — if unset, DNS is left as-is (queries still traverse the full tunnel). |
| `WG_MTU` / `WG_KEEPALIVE` / `WG_ALLOWED_IPS` | Overrides for MTU (`1380`), keepalive (`25`), and AllowedIPs (`0.0.0.0/0` = full tunnel). |

The split routing, kill switch, DNS handling, and auto-reconnect watchdog are
identical to the Mullvad path — only credential/peer selection differs. Example:

```bash
docker run -d --name hexstrike-ai-mcp -p 8000:8000 \
  --cap-add=NET_ADMIN --cap-add=NET_RAW --device /dev/net/tun \
  --sysctl net.ipv4.conf.all.src_valid_mark=1 \
  -v /mnt/user/appdata/hexstrike:/config \
  hexstrike-ai-mcp:latest       # with wg0.conf placed at appdata/wireguard/
```

### Requirements

- Run flags: `--cap-add=NET_ADMIN`, `--device /dev/net/tun`, and
  `--sysctl net.ipv4.conf.all.src_valid_mark=1` (all set in `docker-compose.yml`).
- The **host** must have the `wireguard` kernel module available
  (`modprobe wireguard` — standard on modern kernels).
- Verify the exit from inside the container:
  `docker exec hexstrike-ai-mcp curl -s https://am.i.mullvad.net/json`
  → `mullvad_exit_ip: true`, `country: Canada`.

---

## Connecting a client

### Native MCP client (default)

Point any Streamable HTTP MCP client at the `/mcp` endpoint — e.g. in a client's
`mcpServers` config:

```json
{
  "hexstrike": {
    "type": "streamable-http",
    "url": "http://<host>:8000/mcp"
  }
}
```

The default mode has no built-in auth; put it behind the VPN, a reverse proxy,
or loopback if the port is reachable by anything untrusted.

> If the client connects from **another host** and gets its requests rejected
> (FastMCP validates the `Host` header for DNS-rebinding protection and only
> accepts `localhost` by default), start the container with
> `MCP_DISABLE_DNS_REBINDING_PROTECTION=true`. Only do this behind a trusted
> network/proxy. Connecting over `localhost`/loopback needs no such flag.

### Open WebUI / OpenAPI clients (`OPENAPI=true`)

Start with `OPENAPI=true` (see [Transports](#transports-mcp-default-vs-openapi)),
then consume mcpo's OpenAPI. In Open WebUI, **Settings → Tools** (or
**Admin → Tools**) add a tool server:

- **URL:** `http://<host>:8000`
- **API key:** the value of `MCPO_API_KEY` (if set)

For any OpenAPI client/agent:

- Schema: `http://<host>:8000/openapi.json`
- Docs:   `http://<host>:8000/docs`
- Auth (if a key is set): `Authorization: Bearer <MCPO_API_KEY>`

```bash
curl -H "Authorization: Bearer $MCPO_API_KEY" http://localhost:8000/openapi.json
```

---

## Installed tool categories & channels

Every tool is installed through exactly one channel. `apt` names were verified
against the live `kali-rolling` index; Go/pip/gem/binary channels are used only
where apt has no correct package.

| Category | apt | Go (`go install`) | pipx | gem | git / prebuilt binary |
|----------|-----|-------------------|------|-----|-----------------------|
| **Network Recon / DNS / SMB** | nmap, masscan, autorecon, amass, subfinder, fierce, dnsenum, theharvester, arp-scan, nbtscan, smbclient, samba-common-bin, enum4linux, enum4linux-ng, smbmap, responder, netexec, onesixtyone, snmp | — | — | — | rustscan (.deb) |
| **Web Application Security** | gobuster, feroxbuster, dirsearch, ffuf, dirb, httpx-toolkit, hakrawler, nuclei, nikto, sqlmap, wpscan, arjun, paramspider, wafw00f, testssl.sh, sslscan, sslyze, uro, whatweb, wfuzz, commix, zaproxy, python2 | katana, gau, waybackurls, anew, qsreplace, jaeles, dalfox | — | — | x8, jwt_tool, nosqlmap, tplmap |
| **Password / Auth cracking** | hydra, john, john-data, hashcat, medusa, patator, netexec, crackmapexec, smbmap, evil-winrm, hash-identifier, hashid, ophcrack-cli, wordlists, seclists | — | — | — | — |
| **Binary / RE / Forensics** | gdb, gdb-peda, gef, radare2, ghidra, binwalk, python3-ropgadget, ropper, checksec, binutils, xxd*, upx-ucl, foremost, testdisk (+photorec), steghide, libimage-exiftool-perl, scalpel, bulk-extractor, sleuthkit, metasploit-framework, stegseek | — | volatility3 | one_gadget, zsteg | pwndbg (.deb), outguess (src), pwninit (bin), libc-database (git) |
| **Cloud / Container** | pacu, trivy, awscli (v2), azure-cli, kubectl | — | prowler, ScoutSuite, kube-hunter, checkov | — | helm, opa, kube-bench, terrascan, docker-bench-security, cloudmapper |
| **OSINT + toolchain + browser** | sherlock, spiderfoot, recon-ng, trufflehog, subjack, chromium, chromium-driver | — | social-analyzer, shodan, censys | — | aquatone (bin) |

\* `xxd` is installed as its own apt package; `pwntools` and `angr` come from
`requirements.txt` inside `/opt/hexstrike-venv` (not double-installed).

### Notes on notable resolutions

- **httpx** = apt `httpx-toolkit` (ProjectDiscovery Go binary), **not** the
  Python `httpx` library.
- **gau** installed via `go install` (apt `getallurls` names the binary
  `getallurls`, but HexStrike invokes `gau`).
- **netexec** is the maintained successor to crackmapexec; both are installed
  (README references both) — no conflict.
- **nosqlmap / tplmap** are Python 2 tools (not on PyPI) → git-built with
  `python2` wrappers. The PyPI `nosqlmap` name is a reserved placeholder and is
  deliberately **not** installed.
- **terrascan** is the Go tool from `tenable/terrascan` — the PyPI `terrascan`
  is the abandoned v0.2.x and is deliberately **not** installed.
- Three GDB plugins (`gdb-peda`, `gef`, `pwndbg`) are all installed but fight
  over `~/.gdbinit`; enable only one at a time.

### Health-probe coverage & compatibility aliases

HexStrike's `/health` endpoint probes **124** command names with `which <name>`.
This image satisfies **111/124**. Two things make that work:

1. **Extra apt tools** installed specifically to match probe names —
   `aircrack-ng` (airmon-ng/airodump-ng/aireplay-ng), `exploitdb`
   (`searchsploit`), `dotdotpwn`, `xsser`, `httpie`, `hashcat-utils`,
   `tcpdump`, `tshark`, `autopsy`, `kismet`, plus source-built `outguess`.
2. **Compatibility symlinks** (`/usr/local/bin`) where HexStrike's expected
   name differs from the packaged binary:

   | HexStrike probes | Real binary |
   |------------------|-------------|
   | `volatility3` | `vol` (pipx volatility3) |
   | `scout-suite` | `scout` (ScoutSuite) |
   | `shodan-cli` / `censys-cli` | `shodan` / `censys` |
   | `one-gadget` | `one_gadget` (gem) |
   | `ropgadget` | `ROPgadget` |
   | `bulk-extractor` | `bulk_extractor` |
   | `pwntools` | `pwn` |
   | `metasploit` | `msfconsole` |
   | `ophcrack` | `ophcrack-cli` |
   | `exploit-db` | `searchsploit` |
   | `jwt-analyzer` | `jwt_tool` |
   | `sleuthkit` | `fls` |
   | `libc-database` | `/opt/libc-database/find` |

---

## Intentionally NOT included

These are the **13 `/health` probes that remain unsatisfied** — each is a
GUI/commercial app, a server/kernel daemon, an online service, or a name with
no real CLI. None can run as a headless CLI in a container.

| Tool(s) | Why not included | Use instead |
|---------|------------------|-------------|
| **burpsuite, maltego, stegsolve, postman, insomnia, wireshark** | Desktop GUI / commercial apps (Java/Qt); useless headless. | `zaproxy`, `spiderfoot`/`recon-ng`/`theharvester`, `zsteg`/`steghide`, `httpie`/`curl`, `tshark` (CLI). |
| **clair, falco** | Need a separate server backend (Clair) / eBPF-kernel host privileges (Falco); not self-contained CLIs. The `clair_*` / `falco_*` MCP tools report `command not found`. | `trivy` for image CVEs; deploy Falco on the host. |
| **volatility (v2)** | End-of-life Python 2 tool. Only **volatility3** is installed (`vol`, aliased). The legacy v2 endpoint has no backing binary. | `volatility3_analyze`. |
| **have-i-been-pwned** | Online lookup service, not an installable CLI. | — |
| **hashpump** | Upstream repo (`bwall/HashPump`) was removed (404) and it is not in apt. | `hashpumpy` (Python lib) if you need hash-length-extension. |
| **api-schema-analyzer, graphql-scanner** | Placeholder probe names with no corresponding public CLI tool. | `httpx`, `nuclei` GraphQL templates, `jwt_tool`. |

Best-effort installs that may be skipped at build time if upstream breaks
(logged as `WARN`, non-fatal): **kube-hunter** (archived upstream, may fail on
Python 3.13 resolution), **cloudmapper** (archived upstream), and **outguess**
(source build). Everything else is a hard install.

---

## Security model

This image is an offensive-security toolbox; treat it as privileged and
untrusted-facing.

- **Runs as root, by design.** Many bundled tools (raw-socket scanners,
  `responder`, WireGuard) need root and/or specific capabilities. There is no
  drop to an unprivileged user. Run it in an isolated environment, not on a
  shared/multi-tenant host.
- **Capabilities, not `--privileged`.** The compose file grants only what the
  workloads need — `NET_RAW`/`NET_ADMIN` for raw-socket scanning and the VPN
  tunnel, plus `/dev/net/tun` and the `net.ipv4` sysctls. Nothing here requires
  `--privileged`; don't add it. If you never run privileged tooling or the VPN,
  drop the caps (see the comments in `docker-compose.yml`).
- **Network exposure.** Only the front-end port (`:8000`) is published. The Flask
  API (`:8888`) is container-internal — do **not** publish it. The **default MCP
  transport has no built-in auth** — bind it to loopback or keep it behind the
  VPN / a reverse proxy. In `OPENAPI=true` mode, set `MCPO_API_KEY` whenever the
  port is reachable by anything but localhost.
- **Secrets.** `MCPO_API_KEY` and Mullvad credentials live in `.env`
  (git-ignored, excluded from the build context and image). They are read at
  runtime, never baked into a layer.
- **Egress.** Optionally forced through Mullvad WireGuard (see *Routing egress
  through Mullvad VPN*), with a kill-switch so tool traffic can't leak to your
  real IP if the tunnel drops.
- **Authorized use only.** As stated up top — only against systems you own or
  are explicitly authorized to test.

---

## Troubleshooting

- **`docker logs hexstrike-ai-mcp`** — the Flask server output is prefixed
  `[hexstrike-server]`; entrypoint messages are prefixed `[entrypoint]`.
- **`/mcp` or `/docs` connection refused at startup** — the health-gate waits
  up to 60s for Flask; the container HEALTHCHECK has a 90s start-period. Give it
  a moment on first boot.
- **`/docs` returns 404** — you're in the default MCP mode; the OpenAPI UI only
  exists when `OPENAPI=true`. The MCP endpoint is `/mcp`.
- **mcpo `ImportError` / OpenAPI mode won't start** — only relevant with
  `OPENAPI=true`; see the `mcp<2` pin note below.
- **headless Chrome crashes** — ensure `--shm-size=2g` is set.
- **raw-socket scans fail / permission denied** — ensure `NET_RAW`/`NET_ADMIN`
  are granted.
- **arm64 host** — several prebuilt binaries are amd64-only; run under
  emulation or swap the arm64 asset URLs in the Dockerfile.
- **mcpo `ImportError: streamablehttp_client`** — mcpo 0.0.20 targets the
  `mcp` 1.x SDK; `mcp` 2.x removed that symbol. The Dockerfile pins `mcp<2` in
  `/opt/mcpo-venv` to avoid this. If you bump mcpo, revisit the pin.
