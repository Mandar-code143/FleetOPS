#!/usr/bin/env python3
"""FleetOps Linux node agent.

A zero-third-party-dependency agent for the SETU/Zoho Fleet Management project.
It enrolls with a one-time token, sends heartbeats, polls a controlled command
queue, executes only allow-listed actions, and reports results idempotently.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import logging
import os
import platform
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
import urllib.parse
from dataclasses import dataclass
from pathlib import Path
from typing import Any

AGENT_VERSION = "1.0.1"
PROTOCOL_VERSION = "1"
DEFAULT_HEARTBEAT_INTERVAL = 15
DEFAULT_POLL_INTERVAL = 3
MAX_OUTPUT = 64 * 1024
LOG = logging.getLogger("fleetops-agent")
UNIT_RE = re.compile(r"^[A-Za-z0-9_.@:-]+(?:\.service)?$")

ALLOWED_ACTIONS = {
    "system.uptime",
    "system.disk_usage",
    "system.memory",
    "system.top_processes",
    "service.status",
    "service.restart",
    "agent.collect_facts",
    "node_exporter.restart",
    "system.reboot",
}

DANGEROUS_ACTIONS = {"service.restart", "node_exporter.restart", "system.reboot"}


@dataclass
class AgentConfig:
    server_url: str
    config_path: Path
    node_id: str | None = None
    agent_key: str | None = None
    enrollment_token: str | None = None
    heartbeat_interval: int = DEFAULT_HEARTBEAT_INTERVAL
    poll_interval: int = DEFAULT_POLL_INTERVAL
    exporter_port: int = 9100
    allow_insecure_http: bool = False

    @classmethod
    def load(cls, path: Path) -> "AgentConfig":
        data: dict[str, Any] = {}
        if path.exists():
            data = json.loads(path.read_text(encoding="utf-8"))
        server_url = os.environ.get("FLEETOPS_URL") or str(data.get("server_url") or "")
        if not server_url:
            raise RuntimeError("FLEETOPS_URL or server_url is required")
        parsed_url = urllib.parse.urlparse(server_url)
        if parsed_url.scheme not in {"http", "https"} or not parsed_url.netloc or parsed_url.username or parsed_url.password:
            raise RuntimeError("FLEETOPS_URL must be an absolute http(s) URL without embedded credentials")
        if any(ch.isspace() for ch in server_url):
            raise RuntimeError("FLEETOPS_URL must not contain whitespace")
        allow_insecure_http = os.environ.get("FLEETOPS_ALLOW_INSECURE_HTTP") == "1" or bool(data.get("allow_insecure_http", False))
        if parsed_url.scheme == "http" and parsed_url.hostname not in {"localhost", "127.0.0.1", "::1"} and not allow_insecure_http:
            raise RuntimeError("FleetOps agent requires HTTPS; set FLEETOPS_ALLOW_INSECURE_HTTP=1 only for a trusted local lab")
        exporter_port = int(os.environ.get("FLEETOPS_NODE_EXPORTER_PORT") or data.get("exporter_port") or 9100)
        if exporter_port < 1 or exporter_port > 65535:
            raise RuntimeError("exporter port must be between 1 and 65535")
        return cls(
            server_url=server_url.rstrip("/"),
            config_path=path,
            node_id=data.get("node_id"),
            agent_key=data.get("agent_key"),
            enrollment_token=os.environ.get("FLEETOPS_TOKEN") or data.get("enrollment_token"),
            heartbeat_interval=max(5, int(data.get("heartbeat_interval") or DEFAULT_HEARTBEAT_INTERVAL)),
            poll_interval=max(1, int(data.get("poll_interval") or DEFAULT_POLL_INTERVAL)),
            exporter_port=exporter_port,
            allow_insecure_http=allow_insecure_http,
        )

    def persist(self) -> None:
        self.config_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "server_url": self.server_url,
            "node_id": self.node_id,
            "agent_key": self.agent_key,
            "heartbeat_interval": self.heartbeat_interval,
            "poll_interval": self.poll_interval,
            "exporter_port": self.exporter_port,
            "allow_insecure_http": self.allow_insecure_http,
        }
        tmp = self.config_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        os.chmod(tmp, 0o600)
        tmp.replace(self.config_path)


class FleetApi:
    def __init__(self, cfg: AgentConfig) -> None:
        self.cfg = cfg

    def request(self, method: str, path: str, body: dict[str, Any] | None = None) -> dict[str, Any]:
        url = self.cfg.server_url + path
        headers = {"Accept": "application/json", "User-Agent": f"FleetOps-Agent/{AGENT_VERSION}"}
        data = None
        if body is not None:
            data = json.dumps(body, separators=(",", ":")).encode("utf-8")
            headers["Content-Type"] = "application/json"
        if self.cfg.node_id and self.cfg.agent_key:
            headers["x-node-id"] = self.cfg.node_id
            headers["x-agent-key"] = self.cfg.agent_key
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                raw = resp.read().decode("utf-8")
                return json.loads(raw or "{}")
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode("utf-8", errors="replace")
            try:
                payload = json.loads(raw)
            except json.JSONDecodeError:
                payload = {"error": raw or str(exc)}
            raise ApiError(exc.code, str(payload.get("error") or exc)) from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise ApiError(0, str(exc)) from exc


class ApiError(RuntimeError):
    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status
        self.message = message


def sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def hostname() -> str:
    return socket.gethostname() or platform.node() or "unknown-host"


def read_os_release() -> tuple[str, str]:
    values: dict[str, str] = {}
    try:
        for line in Path("/etc/os-release").read_text(encoding="utf-8").splitlines():
            key, sep, value = line.partition("=")
            if sep:
                values[key] = value.strip().strip('"')
    except OSError:
        pass
    return values.get("NAME", platform.system()), values.get("VERSION_ID", platform.release())


def local_address() -> str | None:
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.connect(("1.1.1.1", 80))
            return sock.getsockname()[0]
        finally:
            sock.close()
    except OSError:
        try:
            output = subprocess.check_output(["hostname", "-I"], text=True, timeout=2).strip()
            return output.split()[0] if output else None
        except Exception:
            return None


def read_machine_id() -> str | None:
    for path in (Path("/etc/machine-id"), Path("/var/lib/dbus/machine-id")):
        try:
            value = path.read_text(encoding="utf-8").strip()
            if value:
                return value
        except OSError:
            pass
    return None


def fingerprint() -> str:
    machine = read_machine_id() or hostname()
    return sha256_hex(f"fleetops:{machine}:{platform.machine()}")


def boot_time_iso() -> str | None:
    try:
        uptime = float(Path("/proc/uptime").read_text(encoding="utf-8").split()[0])
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - uptime))
    except Exception:
        return None


def collect_memory() -> tuple[int | None, int | None, float | None]:
    values: dict[str, int] = {}
    try:
        for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
            key, sep, rest = line.partition(":")
            if not sep:
                continue
            parts = rest.strip().split()
            if parts and parts[0].isdigit():
                multiplier = 1024 if len(parts) > 1 and parts[1].lower() == "kb" else 1
                values[key] = int(parts[0]) * multiplier
        total = values.get("MemTotal")
        available = values.get("MemAvailable")
        used = total - available if total is not None and available is not None else None
        percent = (used / total * 100.0) if total and used is not None else None
        return total, used, percent
    except Exception:
        return None, None, None


def collect_net_bytes() -> tuple[int | None, int | None]:
    rx = tx = 0
    seen = False
    try:
        for line in Path("/proc/net/dev").read_text(encoding="utf-8").splitlines():
            if ":" not in line:
                continue
            iface, rest = line.split(":", 1)
            if iface.strip() == "lo":
                continue
            cols = rest.split()
            if len(cols) < 9:
                continue
            rx += int(cols[0])
            tx += int(cols[8])
            seen = True
        return (rx if seen else None, tx if seen else None)
    except Exception:
        return None, None


def collect_disk() -> tuple[int | None, int | None, float | None]:
    try:
        total, used, _free = shutil.disk_usage("/")
        percent = used / total * 100.0 if total else None
        return total, used, percent
    except OSError:
        return None, None, None


def collect_load() -> tuple[float | None, float | None, float | None]:
    try:
        vals = os.getloadavg()
        return float(vals[0]), float(vals[1]), float(vals[2])
    except (AttributeError, OSError):
        return None, None, None


def collect_uptime() -> int | None:
    try:
        return int(float(Path("/proc/uptime").read_text(encoding="utf-8").split()[0]))
    except Exception:
        return None


def read_cpu_times() -> tuple[int, int] | None:
    try:
        line = Path("/proc/stat").read_text(encoding="utf-8").splitlines()[0]
        parts = line.split()[1:]
        nums = [int(x) for x in parts[:8]]
        idle = nums[3] + (nums[4] if len(nums) > 4 else 0)
        total = sum(nums)
        return total, idle
    except Exception:
        return None


class MetricsCollector:
    def __init__(self) -> None:
        self._previous_cpu = read_cpu_times()
        self._previous_ts = time.monotonic()

    def cpu_percent(self) -> float | None:
        current = read_cpu_times()
        now = time.monotonic()
        previous = self._previous_cpu
        previous_ts = self._previous_ts
        self._previous_cpu = current
        self._previous_ts = now
        if not current or not previous:
            return None
        total_delta = current[0] - previous[0]
        idle_delta = current[1] - previous[1]
        if total_delta <= 0 or now <= previous_ts:
            return None
        return max(0.0, min(100.0, (1.0 - idle_delta / total_delta) * 100.0))

    def snapshot(self) -> dict[str, Any]:
        cpu = self.cpu_percent()
        mem_total, mem_used, mem_percent = collect_memory()
        disk_total, disk_used, disk_percent = collect_disk()
        load1, load5, load15 = collect_load()
        rx, tx = collect_net_bytes()
        uptime = collect_uptime()
        health = "healthy"
        values = [v for v in (cpu, mem_percent, disk_percent) if v is not None]
        if any(v >= 95 for v in values):
            health = "unhealthy"
        elif any(v >= 80 for v in values):
            health = "degraded"
        return {
            "cpu_percent": cpu,
            "memory_percent": mem_percent,
            "memory_total_bytes": mem_total,
            "memory_used_bytes": mem_used,
            "disk_percent": disk_percent,
            "disk_total_bytes": disk_total,
            "disk_used_bytes": disk_used,
            "load1": load1,
            "load5": load5,
            "load15": load15,
            "uptime_seconds": uptime,
            "net_rx_bytes": rx,
            "net_tx_bytes": tx,
            "reported_health": health,
            "agent_version": AGENT_VERSION,
            "address": local_address(),
        }


def trim_output(value: str | bytes | None) -> str | None:
    if value is None:
        return None
    text = value.decode("utf-8", errors="replace") if isinstance(value, bytes) else value
    if len(text) <= MAX_OUTPUT:
        return text
    return text[:MAX_OUTPUT] + "\n...[truncated by FleetOps agent]"


def run_process(args: list[str], timeout: int) -> tuple[int, str, str, int]:
    started = time.monotonic()
    try:
        proc = subprocess.run(args, capture_output=True, text=True, timeout=timeout, check=False)
        return proc.returncode, trim_output(proc.stdout) or "", trim_output(proc.stderr) or "", int((time.monotonic() - started) * 1000)
    except subprocess.TimeoutExpired as exc:
        return 124, trim_output(exc.stdout) or "", trim_output(exc.stderr) or "command timed out", int((time.monotonic() - started) * 1000)
    except FileNotFoundError as exc:
        return 127, "", str(exc), int((time.monotonic() - started) * 1000)
    except OSError as exc:
        return 126, "", str(exc), int((time.monotonic() - started) * 1000)


def safe_unit(value: Any) -> str:
    unit = str(value or "").strip()
    if not UNIT_RE.fullmatch(unit):
        raise ValueError("Invalid systemd unit name")
    return unit


def node_exporter_service_name() -> str | None:
    systemctl = shutil.which("systemctl")
    if not systemctl:
        return None
    try:
        result = subprocess.run(
            [systemctl, "list-unit-files", "--type=service", "--no-legend"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        units = result.stdout.splitlines()
        if any(line.split()[0] == "fleetops-node-exporter.service" for line in units if line.split()):
            return "fleetops-node-exporter.service"
        if any(line.split()[0] == "node_exporter.service" for line in units if line.split()):
            return "node_exporter.service"
        return None
    except (OSError, subprocess.SubprocessError, IndexError):
        return None


def action_command(action: str, args: Any) -> list[str] | None:
    if action == "system.uptime":
        return ["uptime", "-p"] if shutil.which("uptime") else None
    if action == "system.disk_usage":
        return ["df", "-h"] if shutil.which("df") else None
    if action == "system.memory":
        return ["free", "-m"] if shutil.which("free") else None
    if action == "system.top_processes":
        return ["ps", "aux", "--sort=-%cpu"] if shutil.which("ps") else None
    if action in {"service.status", "service.restart"}:
        unit = safe_unit((args or {}).get("unit") if isinstance(args, dict) else None)
        action_name = "status" if action.endswith("status") else "restart"
        return ["systemctl", action_name, unit]
    if action == "node_exporter.restart":
        service = node_exporter_service_name()
        return ["systemctl", "restart", service] if service else None
    if action == "system.reboot":
        return ["systemctl", "reboot"]
    return None


def execute_action(action: str, args: Any, timeout: int, facts: dict[str, Any]) -> tuple[str, int | None, str, str, int]:
    if action not in ALLOWED_ACTIONS:
        return "rejected", None, "", "action is not allow-listed", 0
    if action == "agent.collect_facts":
        return "succeeded", 0, json.dumps(facts, indent=2, sort_keys=True), "", 0
    try:
        command = action_command(action, args)
        if command is None:
            return "failed", 127, "", f"required command unavailable for {action}", 0
        code, stdout, stderr, duration = run_process(command, timeout=max(1, min(timeout, 600)))
        if action == "system.top_processes" and code == 0:
            stdout = "\n".join(stdout.splitlines()[:21])
        if code == 124:
            return "timed_out", code, stdout, stderr, duration
        return ("succeeded" if code == 0 else "failed"), code, stdout, stderr, duration
    except ValueError as exc:
        return "rejected", None, "", str(exc), 0


def build_facts(exporter_port: int) -> dict[str, Any]:
    os_name, os_version = read_os_release()
    return {
        "hostname": hostname(),
        "os": os_name,
        "os_version": os_version,
        "kernel": platform.release(),
        "architecture": platform.machine(),
        "agent_version": AGENT_VERSION,
        "protocol_version": PROTOCOL_VERSION,
        "fingerprint": fingerprint(),
        "boot_time": boot_time_iso(),
        "address": local_address(),
        "node_exporter_port": exporter_port,
        "capabilities": sorted(ALLOWED_ACTIONS),
    }


def enroll(cfg: AgentConfig, api: FleetApi) -> None:
    if cfg.node_id and cfg.agent_key:
        return
    if not cfg.enrollment_token:
        raise RuntimeError("FleetOps node credentials are missing; provide FLEETOPS_TOKEN for first enrollment")
    facts = build_facts(cfg.exporter_port)
    body = {"token": cfg.enrollment_token, **facts}
    LOG.info("enrolling host=%s server=%s", facts["hostname"], cfg.server_url)
    result = api.request("POST", "/api/public/agent/enroll", body)
    cfg.node_id = str(result["node_id"])
    cfg.agent_key = str(result["agent_key"])
    cfg.heartbeat_interval = max(5, int(result.get("heartbeat_interval_seconds", DEFAULT_HEARTBEAT_INTERVAL)))
    # The one-time enrollment token must not survive a successful enrollment.
    cfg.enrollment_token = None
    cfg.persist()
    LOG.info("enrollment successful node_id=%s", cfg.node_id)


def send_heartbeat(cfg: AgentConfig, api: FleetApi, collector: MetricsCollector) -> None:
    payload = collector.snapshot()
    api.request("POST", "/api/public/agent/heartbeat", payload)
    LOG.debug("heartbeat sent node_id=%s cpu=%s mem=%s disk=%s", cfg.node_id, payload.get("cpu_percent"), payload.get("memory_percent"), payload.get("disk_percent"))


def send_result(api: FleetApi, command_id: str, attempt: int, result: tuple[str, int | None, str, str, int]) -> None:
    status, exit_code, stdout, stderr, duration_ms = result
    body: dict[str, Any] = {
        "status": status,
        "attempt": attempt,
        "exit_code": exit_code,
        "stdout": trim_output(stdout),
        "stderr": trim_output(stderr),
        "duration_ms": duration_ms,
    }
    if status in {"failed", "timed_out", "rejected"} and not body.get("stderr"):
        body["error"] = "command did not complete successfully"
    api.request("POST", f"/api/public/agent/commands/{command_id}/result", body)


def poll_and_execute(cfg: AgentConfig, api: FleetApi, facts: dict[str, Any]) -> None:
    response = api.request("GET", "/api/public/agent/commands")
    commands = response.get("commands") or []
    for command in commands:
        command_id = str(command.get("id"))
        action = str(command.get("action"))
        attempt = int(command.get("attempt") or 0)
        timeout = int(command.get("timeout_seconds") or 60)
        args = command.get("args") or {}
        if action not in ALLOWED_ACTIONS:
            result = ("rejected", None, "", f"unknown action: {action}", 0)
            send_result(api, command_id, attempt, result)
            continue
        try:
            api.request("POST", f"/api/public/agent/commands/{command_id}/result", {"status": "running", "attempt": attempt})
        except ApiError as exc:
            LOG.warning("could not mark command running id=%s: %s", command_id, exc)
            continue
        result = execute_action(action, args, timeout, facts)
        try:
            send_result(api, command_id, attempt, result)
            LOG.info("command complete id=%s action=%s status=%s exit=%s", command_id, action, result[0], result[1])
        except ApiError as exc:
            LOG.warning("could not report command result id=%s: %s", command_id, exc)


def redact_message(exc: Exception) -> str:
    text = str(exc)
    if len(text) > 300:
        text = text[:300] + "..."
    return text.replace("FLEETOPS_TOKEN", "TOKEN")


def run(cfg: AgentConfig) -> int:
    api = FleetApi(cfg)
    enroll(cfg, api)
    facts = build_facts(cfg.exporter_port)
    collector = MetricsCollector()
    next_heartbeat = 0.0
    next_poll = 0.0
    heartbeat_backoff = 1.0
    poll_backoff = 1.0

    while True:
        now = time.monotonic()
        if now >= next_heartbeat:
            try:
                send_heartbeat(cfg, api, collector)
                heartbeat_backoff = 1.0
                next_heartbeat = now + cfg.heartbeat_interval
            except ApiError as exc:
                LOG.warning("heartbeat failed status=%s error=%s", exc.status, redact_message(exc))
                next_heartbeat = now + min(30.0, heartbeat_backoff)
                heartbeat_backoff = min(30.0, heartbeat_backoff * 2)
        if now >= next_poll:
            try:
                poll_and_execute(cfg, api, facts)
                poll_backoff = 1.0
                next_poll = now + cfg.poll_interval
            except ApiError as exc:
                LOG.warning("command poll failed status=%s error=%s", exc.status, redact_message(exc))
                next_poll = now + min(30.0, poll_backoff)
                poll_backoff = min(30.0, poll_backoff * 2)
        time.sleep(0.25)


def configure_logging() -> None:
    logging.basicConfig(
        level=os.environ.get("FLEETOPS_LOG_LEVEL", "INFO").upper(),
        format="%(asctime)s %(levelname)s fleetops-agent: %(message)s",
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="FleetOps Linux agent")
    parser.add_argument("--config", default="/etc/fleetops-agent/config.json")
    parser.add_argument("--once", action="store_true", help="enroll and send one heartbeat; useful for installation checks")
    args = parser.parse_args()
    configure_logging()
    cfg = AgentConfig.load(Path(args.config))
    api = FleetApi(cfg)
    try:
        enroll(cfg, api)
        if args.once:
            collector = MetricsCollector()
            time.sleep(1.0)
            send_heartbeat(cfg, api, collector)
            return 0
        return run(cfg)
    except KeyboardInterrupt:
        LOG.info("stopped")
        return 0
    except Exception as exc:
        LOG.exception("fatal: %s", redact_message(exc))
        return 1


if __name__ == "__main__":
    sys.exit(main())
