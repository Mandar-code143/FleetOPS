# FleetOps Monitoring Stack

This directory runs Prometheus and Grafana for the FleetOps Linux fleet.

## Local development

1. Start the FleetOps web application on the host.
2. Copy `.env.example` to `.env`.
3. Set `FLEETOPS_URL` to a URL reachable from the monitoring container. With Docker Desktop, `http://host.docker.internal:3000` is a convenient default when the app runs on the host.
4. Create `prometheus/secrets/sd_token` containing the same secret configured as the server-side `PROMETHEUS_SD_TOKEN`.
5. Run `docker compose up -d`.

Prometheus is exposed on port 9090 and Grafana on port 3001. The Prometheus configuration is rendered at container startup because Docker Compose does not substitute shell variables inside bind-mounted files.

## Production

Use a real HTTPS FleetOps URL, store the service-discovery token in your secret manager, change the Grafana admin password, and restrict access to ports 9090 and 3001.
