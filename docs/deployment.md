# Deployment

## 1. Database (Supabase)

1. Create a Supabase project (or link an existing one).
2. Apply every SQL migration in `supabase/migrations/` in timestamp order:
   - `20260911200823_c38e871e-65b4-4089-91dc-223e99e9bd09.sql`
   - `20260911200853_cf11ddc0-3f0d-41c5-a631-45eb69bb0624.sql`
   - `20261008_fleetops_hardening.sql`
3. Verify Auth email/password sign-in is enabled. The first account created becomes `admin`; subsequent accounts default to `viewer`.

## 2. Web control plane

The TanStack Start + Nitro app builds for Cloudflare Workers by default (`preset: cloudflare-module`) and also supports Node.js servers (`NITRO_PRESET=node-server`).

### Required environment variables

Build-time (client bundle):

- `VITE_SUPABASE_PROJECT_ID`
- `VITE_SUPABASE_URL`
- `VITE_SUPABASE_PUBLISHABLE_KEY`

Runtime / server secrets:

- `SUPABASE_URL`
- `SUPABASE_PUBLISHABLE_KEY`
- `SUPABASE_SERVICE_ROLE_KEY`
- `LOVABLE_CRON_SECRET` (Bearer secret for `POST /api/public/cron/availability`)
- `PROMETHEUS_SD_TOKEN` (Bearer secret for `GET /api/public/prometheus/targets`)

### Cloudflare Workers (default Nitro preset)

```bash
npm install
npm run build
npx wrangler deploy --config .output/server/wrangler.json
```

Configure the runtime secrets above in Cloudflare (`wrangler secret put ...`) and set up a scheduled trigger (or external cron) calling `POST https://YOUR_HOST/api/public/cron/availability` every minute with `Authorization: Bearer $LOVABLE_CRON_SECRET`.

### Node.js / Docker host

```bash
NITRO_PRESET=node-server npm run build
node .output/server/index.mjs
```

## 3. Prometheus and Grafana

Run `deploy/docker-compose.yml` on a monitoring VM:

1. Copy `deploy/.env.example` to `deploy/.env` and set `FLEETOPS_URL` and a strong `GF_SECURITY_ADMIN_PASSWORD`.
2. Create `deploy/prometheus/secrets/sd_token` containing the exact same secret configured as `PROMETHEUS_SD_TOKEN` on the web server.
3. Run `docker compose up -d` inside `deploy/`.

## 4. Linux nodes

Sign in as an `admin` or `operator`, open **Settings** to generate a one-time enrollment token, and run the printed installer command on each Linux host. Verify the node appears online in **Nodes** and is scraped by Prometheus before onboarding the next host.
