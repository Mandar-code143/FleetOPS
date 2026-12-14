# FleetOps Architecture

## Control-plane responsibilities

The web application handles authentication, RBAC, node inventory, enrollment-token management, command issuance, alert acknowledgement, audit inspection, and the operator dashboard.

## Agent responsibilities

The Linux agent handles node-local collection, enrollment, heartbeat delivery, command polling, safe command execution, and result delivery. It runs as a systemd service and stores the node credential with root-only permissions.

## Failure model

The control plane does not assume that any single node is healthy. Node availability is derived from heartbeat freshness, while the scheduled availability sweep runs independently of incoming heartbeats. A node may be offline while the rest of the fleet remains fully usable.

## Command lifecycle

```text
queued -> dispatched -> running -> succeeded
                               \-> failed
                               \-> timed_out
```

Commands are claimed atomically. The result endpoint verifies the node ownership and ignores duplicate terminal results.

## Why polling?

The agent polls because it works through outbound-only network access from Linux nodes and does not require inbound connections to every managed host. This is simple to operate behind NAT/firewalls and still provides bounded command latency with a short poll interval.
