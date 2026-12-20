import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import managed_watch as watch


class WatchTests(unittest.TestCase):
    def setUp(self):
        self.status = {}
        self.worker = "401"
        self.db_health = "healthy"
        self.calls = []
        self.origin = "https://managed.example:8443"

    def run_fake(self, *args, **kwargs):
        self.calls.append(args)
        if "inspect" in args:
            service = args[-1][len(watch.PREFIX):-2]
            value = self.status.get(service, "running")
            if value == "missing":
                return None
            health = self.db_health if service == "db" else "none"
            return f"roamorrow-candidate {service} {value} {health}"
        if "exec" in args:
            return self.worker
        return "ok"

    def tick(self, state=None, local=True, public=True, now=10000):
        with patch.object(watch, "run", self.run_fake), patch.object(
            watch, "ready", lambda base: local if base == watch.LOCAL else public
        ):
            return watch.check(self.origin, state or {}, now)

    def test_missing_db_is_never_recreated(self):
        self.status["db"] = "missing"
        result = self.tick({"api_failures": 10}, local=False)
        self.assertEqual(result["api"], "waiting-for-db")
        self.assertEqual(result["actions"], [])

    def test_existing_stopped_stack_is_started_in_order(self):
        self.status.update(dict.fromkeys(["api", "db", "agent-worker"], "exited"))
        self.assertEqual(self.tick()["actions"], ["start-db", "start-agent-worker", "start-api"])
        started = [args[-1] for args in self.calls if "start" in args]
        self.assertEqual(started, [watch.PREFIX + s + "-1" for s in ("db", "agent-worker", "api")])

    def test_only_unresponsive_service_restarts_after_repeated_failure(self):
        self.worker = None
        state = self.tick()
        state = self.tick(state)
        self.assertEqual(state["actions"], [])
        state = self.tick(state)
        self.assertEqual(state["actions"], ["restart-agent-worker"])
        self.assertEqual(self.tick(state, now=10060)["actions"], [])
        self.worker = "401"
        self.assertEqual(self.tick(state)["agent-worker_failures"], 0)

    def test_no_database_restart_or_cascade(self):
        self.db_health = "unhealthy"
        self.assertEqual(self.tick({"api_failures": 4}, local=False)["actions"], [])

    def test_tunnel_failure_is_separate(self):
        state = self.tick({"api_failures": 2}, public=False)
        self.assertEqual(state["https"], "failed")
        self.assertEqual(state["api_failures"], 0)
        self.assertEqual(state["actions"], [])
        self.assertEqual(self.tick({"api_failures": 2}, local=False)["actions"], ["restart-api"])

    def test_pause_bypasses_all_actions(self):
        with tempfile.TemporaryDirectory() as d, patch.object(watch, "ROOT", Path(d)), patch.object(watch, "run") as command:
            (Path(d) / "paused").touch()
            watch.main()
            command.assert_not_called()

    def test_reject_wrong_server(self):
        with patch.object(watch, "run", side_effect=['{"status":"ready"}',
                '{"account_provider":"roamorrow","private_server":true}']):
            self.assertFalse(watch.ready(self.origin))


if __name__ == "__main__":
    unittest.main()
