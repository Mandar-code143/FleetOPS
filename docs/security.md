# FleetOps Security Model

## User authentication

Supabase Auth provides the user session. Database RLS and role functions enforce admin/operator/viewer access.

## Agent authentication

Enrollment uses a short-lived one-time token. The server stores only its hash. After enrollment, the server stores only the hash of a per-node agent key. The agent key is sent in HTTPS headers on authenticated node requests.

## Command safety

Both the control plane and Linux agent use a fixed action catalogue. Service unit names are validated. Commands are executed through argument arrays, never through a shell command string.

## Secrets

The Supabase service-role key, cron secret, Prometheus SD token, and agent keys must be deployment secrets. `.env` is intentionally ignored by Git.

## Audit integrity

Authenticated browser clients cannot insert, update, or delete audit rows directly. Privileged control-plane mutations record their own audit entries through security-definer functions/triggers; agent-originated events are written server-side with the service role.
