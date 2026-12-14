#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
sha256sum -c public/agent/SHA256SUMS --status
cmp -s agent/fleetops_agent.py public/agent/fleetops_agent.py
echo "FleetOps agent source and public copy are identical."
