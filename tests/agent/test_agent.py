import importlib.util
import json
import tempfile
import unittest
import sys
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parents[2] / "agent" / "fleetops_agent.py"
spec = importlib.util.spec_from_file_location("fleetops_agent", MODULE_PATH)
mod = importlib.util.module_from_spec(spec)
assert spec.loader is not None
sys.modules[spec.name] = mod
spec.loader.exec_module(mod)


class AgentTests(unittest.TestCase):
    def test_allowed_actions_are_known(self):
        expected = {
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
        self.assertEqual(mod.ALLOWED_ACTIONS, expected)

    def test_safe_unit_accepts_normal_service(self):
        self.assertEqual(mod.safe_unit("nginx.service"), "nginx.service")

    def test_safe_unit_rejects_shell_metacharacters(self):
        with self.assertRaises(ValueError):
            mod.safe_unit("nginx.service; rm -rf /")

    def test_allows_explicit_local_lab_http_override(self):
        import os
        previous_url = os.environ.get("FLEETOPS_URL")
        previous_flag = os.environ.get("FLEETOPS_ALLOW_INSECURE_HTTP")
        os.environ["FLEETOPS_URL"] = "http://192.168.56.10:3000"
        os.environ["FLEETOPS_ALLOW_INSECURE_HTTP"] = "1"
        try:
            with tempfile.TemporaryDirectory() as tmp:
                cfg = mod.AgentConfig.load(Path(tmp) / "config.json")
                self.assertTrue(cfg.allow_insecure_http)
        finally:
            if previous_url is None:
                os.environ.pop("FLEETOPS_URL", None)
            else:
                os.environ["FLEETOPS_URL"] = previous_url
            if previous_flag is None:
                os.environ.pop("FLEETOPS_ALLOW_INSECURE_HTTP", None)
            else:
                os.environ["FLEETOPS_ALLOW_INSECURE_HTTP"] = previous_flag

    def test_rejects_insecure_non_local_server(self):
        import os
        previous = os.environ.get("FLEETOPS_URL")
        os.environ["FLEETOPS_URL"] = "http://10.0.0.10:3000"
        try:
            with tempfile.TemporaryDirectory() as tmp:
                with self.assertRaises(RuntimeError):
                    mod.AgentConfig.load(Path(tmp) / "config.json")
        finally:
            if previous is None:
                os.environ.pop("FLEETOPS_URL", None)
            else:
                os.environ["FLEETOPS_URL"] = previous

    def test_rejects_embedded_credentials_in_server_url(self):
        import os
        previous = os.environ.get("FLEETOPS_URL")
        os.environ["FLEETOPS_URL"] = "https://user:pass@example.test"
        try:
            with tempfile.TemporaryDirectory() as tmp:
                with self.assertRaises(RuntimeError):
                    mod.AgentConfig.load(Path(tmp) / "config.json")
        finally:
            if previous is None:
                os.environ.pop("FLEETOPS_URL", None)
            else:
                os.environ["FLEETOPS_URL"] = previous

    def test_allows_localhost_http_for_development(self):
        import os
        previous = os.environ.get("FLEETOPS_URL")
        os.environ["FLEETOPS_URL"] = "http://127.0.0.1:3000"
        try:
            with tempfile.TemporaryDirectory() as tmp:
                cfg = mod.AgentConfig.load(Path(tmp) / "config.json")
                self.assertEqual(cfg.server_url, "http://127.0.0.1:3000")
        finally:
            if previous is None:
                os.environ.pop("FLEETOPS_URL", None)
            else:
                os.environ["FLEETOPS_URL"] = previous

    def test_executes_uptime_without_shell(self):
        result = mod.execute_action("system.uptime", {}, 5, {})
        self.assertIn(result[0], {"succeeded", "failed"})
        self.assertNotEqual(result[0], "rejected")

    def test_mock_command_poll_and_result_flow(self):
        class FakeApi:
            def __init__(self):
                self.calls = []

            def request(self, method, path, body=None):
                self.calls.append((method, path, body))
                if method == "GET" and path == "/api/public/agent/commands":
                    return {"commands": [{"id": "cmd-1", "action": "system.uptime", "args": {}, "timeout_seconds": 5, "attempt": 1}]}
                return {"ok": True}

        api = FakeApi()
        mod.poll_and_execute(mod.AgentConfig("http://127.0.0.1:3000", Path("/tmp/fleetops-test.json")), api, mod.build_facts(9100))
        result_calls = [c for c in api.calls if c[0] == "POST" and c[1].endswith("/result")]
        self.assertGreaterEqual(len(result_calls), 2)
        self.assertEqual(result_calls[0][2]["status"], "running")
        self.assertIn(result_calls[-1][2]["status"], {"succeeded", "failed"})

    def test_action_execution_rejects_unknown_action(self):
        result = mod.execute_action("shell.exec", {}, 5, {})
        self.assertEqual(result[0], "rejected")

    def test_action_execution_rejects_bad_unit(self):
        result = mod.execute_action("service.restart", {"unit": "nginx.service;rm"}, 5, {})
        self.assertEqual(result[0], "rejected")

    def test_timeout_is_reported(self):
        from unittest.mock import patch
        import subprocess

        with patch.object(
            mod.subprocess,
            "run",
            side_effect=subprocess.TimeoutExpired(["sleep", "10"], timeout=1),
        ):
            code, stdout, stderr, duration = mod.run_process(["sleep", "10"], 1)
        self.assertEqual(code, 124)
        self.assertIn("timed out", stderr)
        self.assertGreaterEqual(duration, 0)

    def test_node_exporter_service_detection_prefers_managed_unit(self):
        from unittest.mock import patch
        result = type("R", (), {"stdout": "fleetops-node-exporter.service enabled\nnode_exporter.service enabled\n"})()
        with patch.object(mod.shutil, "which", return_value="/usr/bin/systemctl"), patch.object(
            mod.subprocess, "run", return_value=result
        ):
            self.assertEqual(mod.node_exporter_service_name(), "fleetops-node-exporter.service")

    def test_snapshot_shape(self):
        collector = mod.MetricsCollector()
        snapshot = collector.snapshot()
        for key in [
            "cpu_percent", "memory_percent", "memory_total_bytes", "memory_used_bytes",
            "disk_percent", "disk_total_bytes", "disk_used_bytes", "load1", "load5",
            "load15", "uptime_seconds", "net_rx_bytes", "net_tx_bytes", "reported_health"
        ]:
            self.assertIn(key, snapshot)
        self.assertIn(snapshot["reported_health"], {"healthy", "degraded", "unhealthy"})

    def test_config_round_trip_without_credentials_in_env(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "config.json"
            cfg = mod.AgentConfig(
                server_url="https://example.test",
                config_path=path,
                node_id="node-1",
                agent_key="secret",
                heartbeat_interval=15,
                poll_interval=3,
                exporter_port=9100,
            )
            cfg.persist()
            loaded = mod.AgentConfig.load(path)
            self.assertEqual(loaded.server_url, "https://example.test")
            self.assertEqual(loaded.node_id, "node-1")
            self.assertEqual(loaded.agent_key, "secret")
            self.assertNotIn("enrollment_token", json.loads(path.read_text()))


if __name__ == "__main__":
    unittest.main()
