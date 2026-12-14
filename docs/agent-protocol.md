# Agent Protocol

## Enrollment

`POST /api/public/agent/enroll`

The body includes the one-time token plus host facts. The response returns a node ID and per-node agent key. The token is never persisted after successful enrollment.

## Heartbeat

`POST /api/public/agent/heartbeat`

Headers: `x-node-id`, `x-agent-key`.

The body contains CPU, memory, disk, load, uptime, network and optional health data.

## Command polling

`GET /api/public/agent/commands`

Headers: `x-node-id`, `x-agent-key`.

The response contains a small batch of atomically claimed commands.

## Command results

`POST /api/public/agent/commands/{commandId}/result`

Headers: `x-node-id`, `x-agent-key`.

The request includes status and attempt. The server validates node ownership and legal lifecycle transitions.

### Address security

The control plane accepts only IPv4 node addresses for Prometheus targets. This prevents a forged enrollment payload from turning the Prometheus server into a general-purpose HTTP scraper.

### Disabled nodes

A disabled node is excluded from command claiming and Prometheus service discovery. Queued commands are cancelled when an operator disables the node, while already-running commands are allowed to finish and report their result.
