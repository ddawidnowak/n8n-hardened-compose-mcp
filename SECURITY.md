# Security Policy

## Scope & Clean-Room Reference Notice

This repository is a clean-room reference architecture for hardened self-hosted
n8n deployments using Docker Compose, isolated external task runners, Caddy TLS,
and `n8n-mcp`. It contains synthetic configuration defaults (`n8n.local.test`,
`mcp.local.test`, `acme.internal`) and placeholder environment variables only.

## Security Design Controls Built Into This Stack

- **Zero hardcoded secrets**: All credentials, API keys, and tokens are injected
  through `.env` (gitignored) or n8n's encrypted credential store.
- **No TLS bypass**: Custom/internal PKI certificates are trusted explicitly via
  `NODE_EXTRA_CA_CERTS`. Never use `NODE_TLS_REJECT_UNAUTHORIZED=0`.
- **Blocked environment access in nodes**: `N8N_BLOCK_ENV_ACCESS_IN_NODE=true`
  prevents workflow expressions or Code nodes from reading container secrets such
  as `N8N_ENCRYPTION_KEY`.
- **Isolated external task runners**: JavaScript/Python Code node execution runs
  in `n8n-runners` with a read-only root filesystem, zero access to the `n8n_data`
  volume, and zero outbound internet egress (`internal: true` Docker network).
- **Network-isolated MCP server**: `n8n-mcp` publishes no host ports and is
  reachable only via Caddy HTTPS restricted to private IP ranges plus mandatory
  Bearer `AUTH_TOKEN` authentication.
- **Least-privilege containers**: Non-root runtime (`node` UID 1000),
  `cap_drop: [ALL]`, `no-new-privileges:true`, and pinned memory/CPU limits.

## Reporting a Vulnerability

If you discover a security weakness in the Dockerfiles, Compose configuration,
shell scripts, or sample workflow in this repository:

1. **Do not open a public GitHub issue** with exploit details or sensitive
   deployment information.
2. Report it privately using **GitHub Security Advisories** ("Report a
   vulnerability" under the repository's **Security** tab).
3. Include reproduction steps, affected file(s), and any suggested mitigation.

For vulnerabilities inside upstream images (`n8nio/n8n`, `n8nio/runners`,
`caddy`, or `ghcr.io/czlonkowski/n8n-mcp`), please report directly to the
respective upstream security teams.

## Operational Hardening Reminders Before Production

- Replace every `CHANGE_ME_*` value in `.env` with `openssl rand -hex 32`.
- Pin `N8N_MCP_VERSION` to an immutable semver tag or SHA-256 image digest.
- Back up `N8N_ENCRYPTION_KEY` in an offline vault (separate from SQLite backups).
- On SELinux-enforcing Linux hosts (RHEL/Rocky/Alma/Fedora), apply `:Z` (private)
  and `:z` (shared) bind-mount labels as documented in `docker-compose.yml`.
- Replace the dev CA created by `scripts/generate-local-ca.sh` with your
  organization's managed PKI or public ACME certificates.
