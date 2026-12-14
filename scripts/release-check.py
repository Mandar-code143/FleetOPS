#!/usr/bin/env python3
from __future__ import annotations

import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
errors: list[str] = []

if (ROOT / ".env").exists():
    errors.append(".env must not be included in the release tree")

for rel in ["package.json", "deploy/grafana/dashboards/fleetops-overview.json"]:
    try:
        json.loads((ROOT / rel).read_text(encoding="utf-8"))
    except Exception as exc:
        errors.append(f"invalid JSON {rel}: {exc}")

source = ROOT / "agent/fleetops_agent.py"
public = ROOT / "public/agent/fleetops_agent.py"
if source.read_bytes() != public.read_bytes():
    errors.append("agent/fleetops_agent.py and public/agent/fleetops_agent.py differ")
expected = (ROOT / "public/agent/SHA256SUMS").read_text(encoding="utf-8").split()[0]
actual = hashlib.sha256(public.read_bytes()).hexdigest()
if expected != actual:
    errors.append("public/agent/SHA256SUMS does not match the agent source")

for rel in ["agent/fleetops_agent.py", "public/install.sh"]:
    text = (ROOT / rel).read_text(encoding="utf-8")
    if "shell=True" in text or "os.system(" in text:
        errors.append(f"unsafe shell execution pattern found in {rel}")

for rel in ["supabase/migrations/20261008_fleetops_hardening.sql", "public/install.sh"]:
    if not (ROOT / rel).exists():
        errors.append(f"missing required release file: {rel}")

if errors:
    print("Release checks failed:")
    for err in errors:
        print(f"- {err}")
    raise SystemExit(1)
print("Release checks: OK")
