# FleetOps - Distributed Linux Fleet Management

FleetOps is a production-inspired control plane for the SETU 5th-semester **SWFW_5S_12 Distributed Linux Fleet Management** project. The PS asks for a web-based manager that can onboard multiple Linux nodes, detect node availability/failure with graceful degradation, perform controlled remote commands, and collect/visualise system metrics with Prometheus and Grafana.

## Architecture

```text
Browser
   |
   v
FleetOps Web Console (TanStack Start)
   |
   +--> Supabase/Postgres (nodes, heartbeats, commands, alerts, audit)
   |
   +--> Agent HTTP API <---- Linux FleetOps Agent <---- Linux node
   |                              |
   |                              +--> controlled commands
   |                              +--> heartbeats
   |
   +--> Prometheus service discovery --> node_exporter
                                      |
                                      v
                                   Grafana
```

The database is the control/state plane. Prometheus is the time-series observability plane. The Python agent is the execution/telemetry plane.

## What is implemented

- Supabase authentication with admin/operator/viewer RBAC.
- One-time enrollment tokens stored as hashes.
- Stable node fingerprints and per-node agent keys stored as hashes.
- Linux agent enrollment and continuous heartbeat collection.
- CPU, memory, disk, load, uptime and network telemetry.
- Controlled command catalogue with server-side database validation and agent-side validation.
- Atomic command claiming with `FOR UPDATE SKIP LOCKED` to prevent duplicate dispatch.
- Command timeout/retry lifecycle and idempotent results.
- Availability state derivation and independent cron sweep.
- Availability, CPU, memory and disk alerting with deduplication and hysteresis.
- Audit trail for enrollment, queued commands and completed commands.
- Prometheus HTTP service discovery.
- Pre-provisioned Prometheus + Grafana deployment stack.
- Automated Python agent tests and CI gates.

## Local web development

1. Install Node.js 22+ and npm or Bun.
2. Copy `.env.example` to `.env` and fill the Supabase values.
3. Apply all migrations in `supabase/migrations/` to your Supabase project.
4. Install dependencies and start the app.

```bash
npm install
npm run dev
```

The app uses Supabase for authentication/data. A hosted Supabase project is the simplest local-development option.

## Linux node onboarding

First sign in as an admin/operator and open **Settings**. Create an enrollment token. On an Ubuntu/Debian or compatible Linux VM:

```bash
curl -fsSL https://YOUR_FLEETOPS_HOST/install.sh \
  | sudo FLEETOPS_URL=https://YOUR_FLEETOPS_HOST \
          FLEETOPS_TOKEN=fo_xxxxxxxxxxxxxxxxxxxx \
          bash
```

The installer:

1. downloads and verifies the FleetOps agent;
2. stores root-only configuration;
3. enrolls the host;
4. installs/promotes the managed Prometheus node_exporter when needed;
5. installs systemd services;
6. performs an immediate heartbeat check;
7. starts the persistent agent.

For restricted environments where you already manage node_exporter, set `FLEETOPS_NODE_EXPORTER_PORT` and adapt the installer before installation. The bundled installer manages node_exporter automatically for x86_64 and arm64 Linux hosts.

For local VM testing over plain HTTP, see `docs/local-testing.md`; HTTPS remains the default requirement.

## Command safety

FleetOps never accepts arbitrary shell strings from the browser. The control plane restricts actions to the predefined catalogue, validates arguments in PostgreSQL, and the agent maps actions to argument-array based `subprocess` invocations. No `shell=True` or `os.system()` is used.

Dangerous actions require operator privileges plus an explicit hostname confirmation in the UI.

## Prometheus and Grafana

Configure the Prometheus deployment with `FLEETOPS_URL` and create `deploy/prometheus/secrets/sd_token` containing the same secret configured on the server as `PROMETHEUS_SD_TOKEN`.

Then start:

```bash
cd deploy
docker compose up -d
```

Prometheus is available on `:9090` and Grafana on `:3001` in the example compose file. Change the example Grafana password before using it outside a lab.

The current pinned versions in this repository are Prometheus 3.14.0, Grafana 13.2.3 and node_exporter 1.12.1. The repository pins these versions for reproducible demonstrations rather than tracking mutable `latest` tags. Before internet-facing deployment, verify these pins against the upstream security/release channels.

## Availability and failure demonstration

A recommended end-to-end demo uses three Ubuntu VMs:

```text
Ubuntu-01  online
Ubuntu-02  online
Ubuntu-03  online
```

Stop the FleetOps agent on Ubuntu-02 or shut down the VM. Within the configured heartbeat thresholds, the control plane marks it degraded/offline and raises an incident. Other nodes remain manageable. Restart the agent and observe recovery back to online and alert resolution.

## Test suite

```bash
npm run test:agent
npm run check:agent
./scripts/verify-agent-copy.sh
python3 scripts/release-check.py
```

The web CI additionally runs lint, TypeScript checking and production build.

## Security checklist before deployment

- Never commit `.env` or a Supabase service-role key.
- Use HTTPS for the FleetOps server and agent traffic.
- Replace the sample Grafana admin password.
- Store `LOVABLE_CRON_SECRET` and `PROMETHEUS_SD_TOKEN` as deployment secrets.
- Restrict Prometheus service-discovery access to the Prometheus server.
- Review firewall rules around port 9100 and the FleetOps web/API port.

## Project requirement mapping

| PS requirement                          | FleetOps implementation                                |
| --------------------------------------- | ------------------------------------------------------ |
| Multiple Linux nodes                    | Linux agent + node inventory                           |
| Node onboarding                         | One-time token + installer                             |
| Availability detection                  | heartbeat freshness + scheduled sweep                  |
| Failure handling / graceful degradation | offline transitions + isolated node failure + alerting |
| Controlled remote command execution     | allow-listed command queue + agent executor            |
| Metrics                                 | agent heartbeat + Prometheus node_exporter             |
| Visualisation                           | FleetOps console + Grafana                             |

## Engineering notes

The project deliberately separates **control state**, **metrics**, and **execution**. This makes failure modes easier to reason about and gives us a clean story for interviews: Postgres/Supabase decides what the fleet believes, Prometheus stores time-series telemetry, and the Linux agent is the only component permitted to execute predefined operating-system actions.
