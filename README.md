# n8n-hardened-compose-mcp

A hardened, production-oriented **4-container self-hosted n8n reference architecture** combining isolated external JS/Python task runners (`n8nio/runners`), Caddy TLS/PKI reverse proxying, SQLite WAL + filesystem binary storage, and a network-isolated **Model Context Protocol (`n8n-mcp`)** server.

> **Clean-Room & Anonymization Disclaimer:** This repository is a 100% clean-room reference implementation built exclusively with synthetic domains (`n8n.local.test`, `mcp.local.test`, `acme.internal`) and placeholder environment variables (`CHANGE_ME_*`). It contains no proprietary code, real credentials, internal hostnames, or organization-specific configurations.

---

## Problem Statement

Default single-container Docker deployments of n8n optimize for fast local demos, not sustained operational security or stability. In self-hosted enterprise environments, five predictable failure modes surface quickly:

1. **Blast radius of in-process Code nodes:** Executing user-authored JavaScript/Python inside the main n8n process lets runaway scripts OOM-kill the orchestrator or reach the SQLite database and host environment.
2. **TLS verification anti-patterns (`NODE_TLS_REJECT_UNAUTHORIZED=0`):** When internal APIs use a private/enterprise CA, teams routinely disable TLS verification globally instead of injecting a trusted CA bundle via `NODE_EXTRA_CA_CERTS`.
3. **Silent OOM kills & SQLite lock contention:** Leaving V8 heap sizing unbounded inside a memory-capped container triggers Linux OOM kills before garbage collection runs; storing binary payloads inside SQLite bloats the database and causes `SQLITE_BUSY` stalls.
4. **Exposed AI/MCP control planes:** Publishing `n8n-mcp` directly on `0.0.0.0:3000` exposes full workflow read/write capabilities without TLS or network-layer access controls.
5. **Corrupted backups under WAL mode:** Copying a live `database.sqlite` file with `cp` or `tar` while n8n writes to `-wal`/`-shm` sidecars produces silently corrupted backups—and restoring without clearing stale `-wal`/`-shm` files corrupts the restored database on boot.

This stack solves all five problems in a compact, auditable Docker Compose footprint.

---

## Architecture

```mermaid
flowchart TB
    subgraph Clients["External & Internal Clients"]
        Browser["Operator Browser / Webhooks"]
        MCPClient["AI / MCP Client (Private Network / VPN)"]
    end

    subgraph EdgeNet["Docker Network: edge (Host Ingress 80/443)"]
        Caddy["caddy (TLS 1.2+, HTTP/2, WebSocket, SSE)"]
    end

    subgraph InternalNet["Docker Network: internal (internal: true — ZERO Egress)"]
        N8N["n8n (Orchestrator + Broker :5679 + API :5678)"]
        Runners["n8n-runners (Isolated JS/Python, Read-Only FS, No DB Volume)"]
        MCP["n8n-mcp (MCP HTTP/SSE :3000, Bearer AUTH_TOKEN)"]
    end

    subgraph EgressNet["Docker Network: egress (Controlled Outbound)"]
        Upstream["Internal & External APIs (api.acme.internal, alerts.acme.internal)"]
    end

    subgraph Storage["Volumes & PKI Mounts"]
        N8NVol[("n8n_data: SQLite WAL + binaryData/")]
        Certs[("./certs/local-ca.crt (ro) -> NODE_EXTRA_CA_CERTS")]
    end

    Browser -->|"HTTPS (n8n.local.test)"| Caddy
    MCPClient -->|"HTTPS + Private IP Allowlist (mcp.local.test)"| Caddy
    Caddy -->|"HTTP / WS / SSE (:5678)"| N8N
    Caddy -->|"HTTP / SSE (:3000)"| MCP
    MCP -->|"n8n REST API (http://n8n:5678)"| N8N
    Runners -->|"Task Broker (http://n8n:5679 + Shared Token)"| N8N
    N8N -->|"HTTPS (Verified via Custom CA)"| Upstream
    N8N --- N8NVol
    Certs -.->|"Read-only PKI Trust"| N8N
    Certs -.->|"Read-only PKI Trust"| Runners
    Certs -.->|"Read-only PKI Trust"| MCP
    Certs -.->|"Server TLS Cert + Key"| Caddy
```

---

## Engineering Trade-Offs

| Decision | Chosen Pattern | Alternative Considered | Rationale & When to Revisit |
|---|---|---|---|
| **Code Execution Isolation** | External `n8nio/runners` pinned to exact `N8N_VERSION`, `read_only: true`, zero `n8n_data` mount, `internal: true` network | In-process Code execution inside `n8n` | Contains untrusted/buggy JS & Python memory spikes and blocks direct filesystem access to `database.sqlite` and outbound data exfiltration. Add `egress` to `n8n-runners` only if an approved runner library genuinely needs direct network calls (prefer native HTTP Request nodes in `n8n`). |
| **Database & Binary Storage** | SQLite with WAL pooling (`DB_SQLITE_POOL_SIZE=4`) + `N8N_DEFAULT_BINARY_DATA_MODE=filesystem` + automated execution pruning | PostgreSQL + Redis Queue Mode + S3/DB blobs | Zero-ops single-host simplicity with fast concurrent reads and compact backups via `.backup`. Migrate to PostgreSQL + Queue Mode once horizontal multi-worker scaling or >100 concurrent webhook executions/sec are required. |
| **Private / Corporate PKI** | Explicit CA bundle via `NODE_EXTRA_CA_CERTS=/certs/local-ca.crt` + local dev CA script | `NODE_TLS_REJECT_UNAUTHORIZED=0` | Preserves full TLS hostname and chain validation against internal services (`*.acme.internal`) while preventing MITM exposure across all outbound HTTPS calls. |
| **Memory Limits & V8 Heap** | Container cgroup limit (`2048M`) paired with `NODE_OPTIONS=--max-old-space-size=1536` (~75% ceiling) | Unbounded V8 heap inside a cgroup limit | Forces deterministic V8 garbage collection before the Linux OOM killer `SIGKILL`s the container mid-execution. Leave ~25% headroom for native buffers, SQLite page cache, and OS overhead. |
| **SELinux Mount Labels** | Documented `:Z` (private single-container bind mounts) vs `:z` (shared read-only CA certs) | Disabling SELinux (`setenforce 0`) | Keeps SELinux in `Enforcing` mode on RHEL/Rocky/Alma/Fedora hosts. Using `:Z` on a shared cert file locks out sibling containers—always use `:ro,z` for shared read-only files and `:ro,Z` for private files like `Caddyfile`. |
| **MCP Exposure Model** | `n8n-mcp` on `internal: true` network (no host port), proxied via Caddy with `remote_ip private_ranges` + `AUTH_TOKEN` | Publishing `3000:3000` directly on the host | Enforces TLS transport, private-network allowlisting, and mandatory Bearer auth in layers; internal API calls stay strictly inside Docker DNS (`http://n8n:5678`). |
| **Oracle Thick Mode Extensibility** | Multi-stage `Dockerfile.n8n` with opt-in `INSTALL_ORACLE_CLIENT=false` build arg + `ORACLE_CLIENT_URL` | Hardcoding vendor binaries into the default image | Keeps the default image slim and clean-room while documenting the exact Alpine compatibility layers (`gcompat`, `libaio`, `libnsl`, `TNS_ADMIN`) required for Oracle Native Network Encryption (NNE). |

---

## Repository Layout

```text
n8n-hardened-compose-mcp/
├── .github/workflows/ci.yml            # YAML, Compose, bash -n/shellcheck, Caddy, workflow & secret checks
├── scripts/
│   ├── generate-local-ca.sh            # Portable OpenSSL/LibreSSL Root CA + SAN server cert generator
│   ├── backup.sh                       # WAL-safe online sqlite3 .backup + SHA-256 + retention pruning
│   └── restore.sh                      # Verified rollback with pre-restore snapshot & WAL/SHM cleanup
├── workflows/
│   └── sample-healthcheck-alert.json   # Clean-room scheduled API health monitor with error-output branch
├── Caddyfile                           # TLS/HTTP2/WS/SSE proxy + private-IP restricted MCP route
├── Dockerfile.n8n                      # Multi-stage n8n image with sqlite3 + optional Oracle Thick Mode
├── docker-compose.yml                  # 4-container hardened stack (n8n, n8n-runners, caddy, n8n-mcp)
├── .env.example                        # Documented placeholder environment variables
├── SECURITY.md                         # Security controls & vulnerability reporting policy
└── LICENSE                             # MIT License
```

---

## Quickstart

### Prerequisites

- Docker Engine 24+ and Docker Compose v2 (`docker compose`)
- `openssl` (OpenSSL 1.1/3.x or macOS LibreSSL 3.3+)

### 1. Configure Environment Variables

```bash
cp .env.example .env
```

Generate unique secrets for `N8N_ENCRYPTION_KEY`, `N8N_RUNNERS_AUTH_TOKEN`, and `N8N_MCP_AUTH_TOKEN`:

```bash
openssl rand -hex 32
```

Set those values in `.env`. On initial boot, leave `N8N_API_KEY` as a temporary placeholder until you generate a Personal API Key in the n8n UI (**Settings → n8n API**), then update `.env` and recreate `n8n-mcp` (`docker compose up -d n8n-mcp`).

> **SELinux Hosts (RHEL / Rocky / Alma / Fedora):** Update bind mounts in `docker-compose.yml` to append `:ro,z` on shared `./certs/local-ca.crt` mounts and `:ro,Z` on `./Caddyfile`.

### 2. Generate Local Dev PKI Certificates

```bash
./scripts/generate-local-ca.sh
```

This writes `certs/local-ca.crt`, `certs/local-ca.key`, `certs/server.crt`, and `certs/server.key` (all gitignored) with SANs for `n8n.local.test`, `mcp.local.test`, `*.acme.internal`, and `localhost`.

Add local DNS entries to `/etc/hosts`:

```text
127.0.0.1 n8n.local.test mcp.local.test
```

*(Optional for browser access without certificate warnings: import `certs/local-ca.crt` into your local OS/browser trust store. For production, replace `./certs/` with your enterprise PKI or switch `Caddyfile` to ACME.)*

### 3. Build and Start the 4-Container Stack

```bash
docker compose up -d --build
docker compose ps
```

Verify core health:

```bash
curl --cacert certs/local-ca.crt https://n8n.local.test/healthz
```

### 4. Connect an MCP Client (Over HTTPS + Private Network)

Once `N8N_API_KEY` is generated in **Settings → n8n API** and added to `.env`:

```bash
docker compose up -d n8n-mcp
```

Point your MCP-compatible AI client (e.g., via Streamable HTTP / `mcp-remote`) to:

- **URL:** `https://mcp.local.test/mcp`
- **Authorization Header:** `Authorization: Bearer <N8N_MCP_AUTH_TOKEN>`
- **CA Bundle:** `NODE_EXTRA_CA_CERTS=./certs/local-ca.crt` (when using the local dev CA)

---

## Optional: Enabling Oracle Instant Client (Thick Mode / NNE)

By default, `INSTALL_ORACLE_CLIENT=false` keeps the runtime image minimal. If your enterprise workflows must connect to Oracle databases enforcing **Native Network Encryption (NNE)** or legacy auth protocols unsupported by Thin Mode:

1. Host an approved Oracle Instant Client Basic Linux x64 `.zip` on an internal HTTPS artifact server and record its SHA-256 digest.
2. Set in `.env`:
   ```env
   INSTALL_ORACLE_CLIENT=true
   ORACLE_CLIENT_URL=https://artifacts.acme.internal/oracle/instantclient-basic-linuxx64.zip
   ORACLE_CLIENT_SHA256=<expected_sha256_hex>
   ```
3. Mount your read-only `sqlnet.ora` into `/opt/oracle/network/admin/sqlnet.ora:ro` inside `n8n` in `docker-compose.yml` and rebuild:
   ```bash
   docker compose build --no-cache n8n
   ```

---

## Sample Workflow (`workflows/sample-healthcheck-alert.json`)

The included workflow **"Monitor internal API health and alert on failure"** is ready to import via the n8n UI (**Workflows → Import from File**). It demonstrates official n8n engineering practices:

- **Scheduled UTC probe:** Runs every 5 minutes using explicit workflow-level timezone (`UTC`) and `saveDataSuccessExecution: "none"` + `saveDataErrorExecution: "all"` to keep SQLite compact.
- **Transient retry + wired error output:** `Probe internal API health` configures `retryOnFail: true` (`maxTries: 3`, `waitBetweenTries: 5000`, `timeout: 10000`) and `onError: "continueErrorOutput"`, wiring `main[1]` to `Send endpoint outage alert`.
- **Degraded payload detection:** `Verify healthy status payload` checks `$('Probe internal API health').item.json.status === 'ok'`—terminating quietly when healthy and alerting via `Send degraded status alert` if a 200 OK response carries a non-`ok` status.
- **Zero hardcoded secrets or `$env` usage:** Both HTTP nodes bind n8n encrypted credentials (`httpHeaderAuth` and `httpBearerAuth`). After import, create those two credentials in the UI and select them on the respective nodes, then configure an instance-level **Error Workflow** in Workflow Settings so alert-delivery failures escalate loudly.

---

## Backup & Rollback Guide

### Online Backup (`scripts/backup.sh`)

Run manually or via host `cron` / `systemd` timer while n8n stays online:

```bash
./scripts/backup.sh
```

What it does:
1. Executes `sqlite3 /home/node/.n8n/database.sqlite ".timeout 10000" ".backup '...'"` inside `n8n-core` for a crash-consistent WAL snapshot.
2. Runs `PRAGMA integrity_check;` before packaging.
3. Archives `database.sqlite`, `binaryData/`, and non-secret stack manifests into `./backups/n8n-backup-YYYYMMDD-HHMMSSZ.tar.gz` plus a `.sha256` checksum.
4. Intentionally **excludes `.env`** so `N8N_ENCRYPTION_KEY` is never stored inside the same archive as encrypted credentials (back up `N8N_ENCRYPTION_KEY` separately in your password vault / KMS).
5. Prunes archives older than `BACKUP_RETENTION_DAYS` (default `14`), always retaining the newest archive.

### Verified Restore & Rollback (`scripts/restore.sh`)

Always verify an archive first with `--dry-run`:

```bash
./scripts/restore.sh --archive ./backups/n8n-backup-20260101-020000Z.tar.gz --dry-run
```

Execute the restore:

```bash
./scripts/restore.sh --archive ./backups/n8n-backup-20260101-020000Z.tar.gz
```

Safety guarantees built into `restore.sh`:
- Verifies `.sha256` checksum and SQLite `PRAGMA integrity_check;` before touching live containers.
- Stops `n8n-mcp`, `n8n-runners`, and `n8n` cleanly to guarantee zero open SQLite handles.
- Captures an automatic **pre-restore safety snapshot** inside the `n8n_data` volume (`/home/node/.n8n/pre-restore-snapshots/`).
- Deletes stale `database.sqlite-wal` and `database.sqlite-shm` files before swapping `database.sqlite` (prevents instant WAL corruption on boot).
- Restores `node:node` (`1000:1000`) ownership and `0600` permissions, restarts `n8n`, waits for `/healthz` to report `healthy`, then brings up `n8n-runners` and `n8n-mcp`.

---

## Continuous Integration

`.github/workflows/ci.yml` automatically validates every push and pull request:
- YAML syntax validation (`docker-compose.yml`, CI workflow)
- Docker Compose interpolation & schema validation (`docker compose --env-file .env.example config --quiet`)
- Shell syntax & static analysis (`bash -n` and `shellcheck` across `scripts/*.sh`)
- End-to-end smoke test of `scripts/generate-local-ca.sh` + `openssl verify` + `caddy validate` against `Caddyfile`
- n8n workflow JSON schema, connection graph, `continueErrorOutput` symmetry, `$env` prohibition, and secret-pattern linting
- Repository security hygiene checks (no `.env`, private keys, or `NODE_TLS_REJECT_UNAUTHORIZED` in runtime manifests)

---

## License

MIT License — Copyright (c) 2026 Dawid Nowak. See [LICENSE](LICENSE).
