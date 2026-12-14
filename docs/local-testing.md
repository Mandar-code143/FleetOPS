# Local Testing

## Web console

1. Create a Supabase project and copy `.env.example` to `.env`.
2. Apply every SQL migration in `supabase/migrations/` in timestamp order.
3. Install dependencies with `npm install` (or `bun install`) and run `npm run dev`.
4. Open the printed local URL, create the first account, and confirm it becomes the initial admin.

## Real Linux-node test

Use one or more Ubuntu/Debian VMs. The node must have Python 3, systemd, curl, tar, install, sha256sum, and root access.

For an HTTPS FleetOps URL, use the installer exactly as shown in the main README.

For a trusted local lab where the FleetOps server is reachable only over plain HTTP, explicitly opt in:

```bash
curl -fsSL http://YOUR_HOST:3000/install.sh \
  | sudo FLEETOPS_URL=http://YOUR_HOST:3000 \
          FLEETOPS_TOKEN=fo_xxxxxxxxxxxxxxxxxxxx \
          FLEETOPS_ALLOW_INSECURE_HTTP=1 \
          bash
```

Do not use `FLEETOPS_ALLOW_INSECURE_HTTP=1` on an internet-facing deployment.

## Monitoring stack

Start the web app first, then create `deploy/prometheus/secrets/sd_token` with the same server-side `PROMETHEUS_SD_TOKEN`. Copy `deploy/.env.example` to `deploy/.env`, set `FLEETOPS_URL`, and run `docker compose up -d` from `deploy/`.

Prometheus should discover the enrolled node at `/api/public/prometheus/targets`. Grafana should show CPU, memory, disk, network, and up/down panels.

## Failure checks

Stop one node agent and observe degraded/offline state and a `NodeOffline` alert. Restart it and confirm recovery. Queue `system.uptime` and confirm a successful command. Try an arbitrary action through the database/API and confirm the command validation rejects it.
