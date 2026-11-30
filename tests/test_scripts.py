"""Unit and static validation tests for Frappe on Railway scripts and configs."""

import configparser
import json
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class ConfigValidationTests(unittest.TestCase):
    def test_supervisord_conf_parses_and_interpolates(self) -> None:
        env_defaults = {
            "ENV_SOCKETIO_MAX_OLD_SPACE_SIZE": "128",
            "ENV_WORKER_QUEUES": "short,default,long",
            "ENV_LONG_WORKER_AUTOSTART": "false",
        }
        parser = configparser.ConfigParser(defaults=env_defaults)
        parser.read(ROOT / "frappe/supervisord.conf")

        expected_sections = {
            "supervisord",
            "eventlistener:fatal_exit",
            "program:backend",
            "program:websocket",
            "program:worker",
            "program:worker-long",
            "program:scheduler",
            "program:frontend",
        }
        self.assertTrue(expected_sections.issubset(set(parser.sections())))

        self.assertIn("--max-old-space-size=128", parser.get("program:websocket", "command"))
        self.assertIn("--queue short,default,long", parser.get("program:worker", "command"))
        self.assertEqual(parser.get("program:worker-long", "autostart"), "false")
        self.assertEqual(parser.get("program:frontend", "stopsignal"), "QUIT")

        for section in parser.sections():
            if section.startswith("program:"):
                self.assertEqual(parser.get(section, "stopasgroup"), "true", section)
                self.assertEqual(parser.get(section, "killasgroup"), "true", section)

    def test_mariadb_config_has_required_frappe_settings(self) -> None:
        parser = configparser.ConfigParser()
        parser.read(ROOT / "mariadb/frappe.cnf")

        self.assertEqual(parser.get("mysqld", "character-set-server"), "utf8mb4")
        self.assertEqual(parser.get("mysqld", "collation-server"), "utf8mb4_unicode_ci")
        self.assertEqual(parser.get("mysqld", "innodb_snapshot_isolation"), "OFF")
        self.assertEqual(parser.get("mysqld", "max_allowed_packet"), "256M")
        self.assertEqual(parser.get("mysqld", "performance_schema"), "OFF")
        self.assertEqual(parser.get("mysql", "default-character-set"), "utf8mb4")
        self.assertEqual(parser.get("client", "default-character-set"), "utf8mb4")

    def test_railway_json_files_are_valid(self) -> None:
        for service in ("frappe", "mariadb", "redis"):
            data = json.loads((ROOT / service / "railway.json").read_text())
            self.assertEqual(data["build"]["builder"], "DOCKERFILE", service)
            self.assertGreaterEqual(data["deploy"]["drainingSeconds"], 10, service)
            self.assertEqual(data["deploy"]["restartPolicyType"], "ON_FAILURE", service)

        frappe_cfg = json.loads((ROOT / "frappe/railway.json").read_text())
        self.assertEqual(frappe_cfg["deploy"]["healthcheckPath"], "/api/method/ping")


class BuildAppsTests(unittest.TestCase):
    def test_parse_app_spec_edge_cases(self) -> None:
        script = (ROOT / "frappe/build-apps.sh").read_text()
        match = re.search(r"parse_app_spec\(\)\s*\{.*?\n\}", script, re.DOTALL)
        self.assertIsNotNone(match, "parse_app_spec function not found in frappe/build-apps.sh")
        fn_def = match.group(0)

        cases = [
            ("https://github.com/frappe/hrms", "https://github.com/frappe/hrms", "version-16"),
            ("https://github.com/frappe/hrms/", "https://github.com/frappe/hrms", "version-16"),
            ("https://github.com/frappe/hrms@develop", "https://github.com/frappe/hrms", "develop"),
            ("https://github.com/org/app@feat/ci-test", "https://github.com/org/app", "feat/ci-test"),
            (
                "https://token@github.com/org/private.git",
                "https://token@github.com/org/private.git",
                "version-16",
            ),
            (
                "https://user:token@github.com/org/private.git@v2",
                "https://user:token@github.com/org/private.git",
                "v2",
            ),
        ]

        for spec, expected_url, expected_branch in cases:
            with self.subTest(spec=spec):
                result = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c", f'{fn_def}\nparse_app_spec "$1"\nprintf "%s\\n%s\\n" "$APP_URL" "$APP_BRANCH"', "--", spec],
                    check=True,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.stdout.splitlines(), [expected_url, expected_branch])


class EntrypointConfigTests(unittest.TestCase):
    @staticmethod
    def _extract_write_common_config_python() -> str:
        script = (ROOT / "frappe/entrypoint.sh").read_text()
        match = re.search(
            r"write_common_config\(\)\s*\{.*?python3 - <<'PY'\n(.*?)\nPY",
            script,
            re.DOTALL,
        )
        if not match:
            raise AssertionError("write_common_config python block not found in frappe/entrypoint.sh")
        return match.group(1)

    def _run_common_config(self, env_overrides: dict[str, str], pre_create_currentsite: bool = False) -> tuple[dict, bool]:
        snippet = self._extract_write_common_config_python()
        with tempfile.TemporaryDirectory() as tmp:
            sites = Path(tmp) / "sites"
            sites.mkdir()
            currentsite = sites / "currentsite.txt"
            if pre_create_currentsite:
                currentsite.write_text("frontend\n")

            env = {
                "DB_HOST": "mariadb.railway.internal",
                "DB_PORT": "3306",
                "REDIS_URL": "redis://redis.railway.internal:6379",
                "SITE_NAME": "frontend",
                "CLIENT_CACHE_MAX_BYTES": "33554432",
            }
            env.update(env_overrides)
            subprocess.run([sys.executable, "-c", snippet], cwd=tmp, env=env, check=True)
            data = json.loads((sites / "common_site_config.json").read_text())
            return data, currentsite.exists()

    def test_splits_default_redis_url_into_db0_and_db1(self) -> None:
        cfg, currentsite_exists = self._run_common_config({}, pre_create_currentsite=True)
        self.assertEqual(cfg["redis_cache"], "redis://redis.railway.internal:6379/0")
        self.assertEqual(cfg["redis_queue"], "redis://redis.railway.internal:6379/1")
        self.assertEqual(cfg["redis_socketio"], "redis://redis.railway.internal:6379/1")
        self.assertEqual(cfg["default_site"], "frontend")
        self.assertEqual(cfg["client_cache_max_bytes"], 33554432)
        self.assertFalse(currentsite_exists)

    def test_preserves_auth_and_explicit_db_or_overrides(self) -> None:
        cfg, _ = self._run_common_config({"REDIS_URL": "redis://:secret@redis.railway.internal:6379"})
        self.assertEqual(cfg["redis_cache"], "redis://:secret@redis.railway.internal:6379/0")
        self.assertEqual(cfg["redis_queue"], "redis://:secret@redis.railway.internal:6379/1")

        explicit_db, _ = self._run_common_config({"REDIS_URL": "redis://redis.railway.internal:6379/2"})
        self.assertEqual(explicit_db["redis_cache"], "redis://redis.railway.internal:6379/2")
        self.assertEqual(explicit_db["redis_queue"], "redis://redis.railway.internal:6379/2")

        overridden, _ = self._run_common_config({
            "REDIS_CACHE_URL": "redis://cache.internal:6379/0",
            "REDIS_QUEUE_URL": "redis://queue.internal:6379/1",
        })
        self.assertEqual(overridden["redis_cache"], "redis://cache.internal:6379/0")
        self.assertEqual(overridden["redis_queue"], "redis://queue.internal:6379/1")
        self.assertEqual(overridden["redis_socketio"], "redis://queue.internal:6379/1")


class SupervisorFatalExitTests(unittest.TestCase):
    def test_signals_parent_only_on_fatal_event(self) -> None:
        marker = Path("/tmp/supervisor-fatal")
        marker.unlink(missing_ok=True)
        harness = textwrap.dedent("""
            import json, signal, subprocess, sys
            from pathlib import Path

            got_sigterm = False
            def on_term(_signum, _frame):
                global got_sigterm
                got_sigterm = True

            signal.signal(signal.SIGTERM, on_term)
            proc = subprocess.Popen(
                [sys.executable, sys.argv[1]],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )

            def send_event(eventname, payload):
                ready = proc.stdout.readline()
                assert ready == "READY\\n", f"unexpected ready: {ready!r}"
                header = f"ver:3.0 server:supervisor serial:1 pool:fatal_exit poolserial:1 eventname:{eventname} len:{len(payload)}\\n"
                proc.stdin.write(header + payload)
                proc.stdin.flush()
                res_line = proc.stdout.readline()
                ok = proc.stdout.read(2)
                return res_line + ok

            res_non_fatal = send_event("PROCESS_STATE_RUNNING", "processname:backend")
            non_fatal_state = {"sigterm": got_sigterm, "marker": Path("/tmp/supervisor-fatal").exists()}

            res_fatal = send_event("PROCESS_STATE_FATAL", "processname:backend")
            proc.stdin.close()
            proc.wait(timeout=5)

            marker_path = Path("/tmp/supervisor-fatal")
            fatal_state = {
                "sigterm": got_sigterm,
                "marker_text": marker_path.read_text() if marker_path.exists() else None,
            }
            print(json.dumps({
                "res_non_fatal": res_non_fatal,
                "non_fatal_state": non_fatal_state,
                "res_fatal": res_fatal,
                "fatal_state": fatal_state,
                "returncode": proc.returncode,
            }))
        """)
        try:
            run = subprocess.run(
                [sys.executable, "-c", harness, str(ROOT / "frappe/supervisor-fatal-exit.py")],
                check=True,
                capture_output=True,
                text=True,
                timeout=10,
            )
            report = json.loads(run.stdout)
            self.assertEqual(report["res_non_fatal"], "RESULT 2\nOK")
            self.assertEqual(report["non_fatal_state"], {"sigterm": False, "marker": False})
            self.assertEqual(report["res_fatal"], "RESULT 2\nOK")
            self.assertEqual(
                report["fatal_state"],
                {"sigterm": True, "marker_text": "processname:backend"},
            )
            self.assertEqual(report["returncode"], 0)
        finally:
            marker.unlink(missing_ok=True)


if __name__ == "__main__":
    unittest.main()
