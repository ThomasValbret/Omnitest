#!/usr/bin/env python3
"""Exercise automatic project secrets through the real CLI with disposable .yek files.

Usage: python3 tests/yek_integration.py bin/omnitest [unittest arguments]
Every setup explicitly selects a fixture secrets file. The real /home/work/.sec/.yek
is never opened by this test suite. Values below are generated fixture strings.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


BINARY = Path(sys.argv[1] if len(sys.argv) > 1 else "bin/omnitest").resolve()
TEST_ARGUMENTS = sys.argv[2:]


def fingerprint(value):
    return hashlib.sha256(value.encode()).hexdigest()


def fixture_value(label):
    return "yek-fixture-" + label + "-" + uuid.uuid4().hex


def alive(pid):
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
        return stat[stat.rfind(")") + 2:].split()[0] not in ("Z", "X")
    except (FileNotFoundError, ProcessLookupError):
        return False


class YekCLI(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="omnitest-yek-")
        self.base = Path(self.temporary.name)
        self.state = self.base / "state"
        self.work = self.base / "work"
        self.work.mkdir()
        self.secrets = self.base / ".sec" / ".yek"
        self.secrets.parent.mkdir(mode=0o700)
        self.write_yek("# Disposable fixture secrets.\n")
        self.env = dict(os.environ, OMNITEST_HOME=str(self.state),
                        PYTHONDONTWRITEBYTECODE="1")
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"):
            self.env.pop(key, None)
        # Select the fixture before making any command that reads environments.
        configured = self.cli("setup", "--root", self.work, "--secrets-file", self.secrets)
        self.assertIn(str(self.secrets), configured.stdout)

    def tearDown(self):
        if (self.state / "state.sqlite3").exists():
            try:
                for run in self.runs():
                    if not run.get("complete", False):
                        self.cli("stop", run["id"], ok=(0, 1, 2))
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    if all(run.get("complete", False) for run in self.runs()):
                        break
                    time.sleep(0.03)
            except (OSError, sqlite3.Error, AssertionError, subprocess.TimeoutExpired):
                pass
        self.temporary.cleanup()

    def write_yek(self, content):
        temporary = self.secrets.with_name(".yek.next")
        temporary.write_text(content, encoding="utf-8")
        temporary.chmod(0o600)
        temporary.replace(self.secrets)

    def cli(self, *arguments, ok=(0,), timeout=30):
        result = subprocess.run([str(BINARY), *map(str, arguments)], env=self.env,
                                text=True, capture_output=True, timeout=timeout)
        self.assertIn(result.returncode, ok,
                      f"CLI exited {result.returncode}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}")
        return result

    def git(self, repository, *arguments):
        result = subprocess.run(["git", "-C", str(repository), *arguments],
                                env=self.env, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def project(self, name, tests, *, manifest_name="unrelated-manifest-name", environment=None):
        path = self.work / (name + "work") / "repository"
        path.mkdir(parents=True)
        manifest = {"schema_version": 1, "name": manifest_name, "tests": tests,
                    "publication": {"enabled": False}}
        if environment is not None:
            manifest["environment"] = environment
        (path / ".omnitest.json").write_text(json.dumps(manifest), encoding="utf-8")
        self.git(path, "init", "-b", "main")
        self.git(path, "config", "user.name", "Omnitest yek fixture")
        self.git(path, "config", "user.email", "fixture@localhost")
        self.git(path, "add", ".")
        self.git(path, "commit", "-m", "Fixture")
        self.cli("register", path, "--name", name)
        return path

    def unit(self, name, program):
        return {"id": name, "argv": [sys.executable, "-c", program], "timeout_seconds": 15}

    def runs(self, project=None):
        with sqlite3.connect(self.state / "state.sqlite3", timeout=10) as database:
            if project is None:
                rows = database.execute("SELECT document FROM runs ORDER BY created_at,id")
            else:
                rows = database.execute("SELECT document FROM runs WHERE project=? ORDER BY created_at,id", (project,))
            return [json.loads(row[0]) for row in rows]

    def until(self, condition, message, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = condition()
            if value:
                return value
            time.sleep(0.02)
        self.fail(message)

    def assert_no_values(self, text, values):
        for value in values:
            self.assertNotIn(value, text)

    def test_automatic_case_normalization_aliases_and_isolation_without_import(self):
        agent_values = {"OPENAI_API_KEY": fixture_value("agent-openai"),
                        "OLLAMA_API_KEY": fixture_value("agent-ollama"),
                        "AGENT_ONLY": fixture_value("agent-only")}
        beta_values = {"OPENAI_API_KEY": fixture_value("beta-openai"),
                       "OLLAMA_API_KEY": fixture_value("beta-ollama"),
                       "BETA_ONLY": fixture_value("beta-only")}
        decoy = fixture_value("manifest-decoy")
        contents = (
            "[NiMaGeNtLiBrArY]\n" +
            "\n".join(key.lower() + " = " + value for key, value in agent_values.items()) +
            "\n\n[BeTa]\n" +
            "\n".join(key.title() + " = " + value for key, value in beta_values.items()) +
            "\n\n[unrelated-manifest-name]\nDECOY_ONLY=" + decoy + "\n"
        )
        self.write_yek(contents)
        all_values = [*agent_values.values(), *beta_values.values(), decoy]
        for name, selected, excluded in (("nimagent", agent_values, "BETA_ONLY"),
                                         ("beta", beta_values, "AGENT_ONLY"),
                                         ("NIMAGENTLIBRARY", agent_values, "BETA_ONLY")):
            # The last case exercises the reverse alias: project library name,
            # section short name. No duplicate alias sections are introduced.
            if name == "NIMAGENTLIBRARY":
                self.write_yek(contents.replace("[NiMaGeNtLiBrArY]", "[NiMaGeNt]"))
            verified = self.base / (name + ".verified")
            expected = {key: fingerprint(value) for key, value in selected.items()}
            program = (
                "import os,hashlib\nfrom pathlib import Path\n"
                f"expected={expected!r}\n"
                "for key,digest in expected.items():\n"
                "    assert hashlib.sha256(os.environ[key].encode()).hexdigest() == digest\n"
                f"assert {excluded!r} not in os.environ\n"
                "assert 'DECOY_ONLY' not in os.environ\n"
                "assert 'openai_api_key' not in os.environ\n"
                "assert 'Openai_Api_Key' not in os.environ\n"
                "print(os.environ['OPENAI_API_KEY'])\n"
                "print(os.environ['OLLAMA_API_KEY'])\n"
                f"Path({str(verified)!r}).write_text('verified')\n"
            )
            path = self.project(name, [self.unit("environment", program)])
            self.assertFalse((self.state / "profiles" / (name + ".json")).exists())
            checked = self.cli("env", "check", name)
            report = json.loads(checked.stdout)
            available = report["secrets_source"]["available"]
            self.assertEqual(available, sorted(selected))
            self.assertTrue(set(selected).issubset(report["present"]))
            self.assert_no_values(checked.stdout + checked.stderr, all_values)
            completed = self.cli(name, "--offline", "--wait", "--no-publish", "--json")
            self.assertEqual(json.loads(completed.stdout)["status"], "passed")
            self.assertEqual(verified.read_text(), "verified")
            self.assertFalse((self.state / "profiles" / (name + ".json")).exists())
            logs = self.cli("logs", name).stdout
            self.assertGreaterEqual(logs.count("[REDACTED]"), 2)
            self.assert_no_values(logs, all_values)
            report_directory = Path(self.cli("report", name).stdout.strip())
            for filename in ("report.json", "report.md", "junit.xml"):
                self.assert_no_values((report_directory / filename).read_text(), all_values)
            self.assertEqual(self.git(path, "status", "--porcelain"), "")

    def test_alias_matching_is_exact_and_manifest_cannot_select_another_project(self):
        value = fixture_value("alias-only")
        self.write_yek("[nimagentlibrary]\nOPENAI_API_KEY=" + value + "\n")
        marker = self.base / "empty-section-verified"
        program = (
            "import os\nfrom pathlib import Path\n"
            "assert 'OPENAI_API_KEY' not in os.environ\n"
            "assert 'OLLAMA_API_KEY' not in os.environ\n"
            f"Path({str(marker)!r}).write_text('ok')\n"
        )
        self.project("nimagent-extra", [self.unit("no-fuzzy-match", program)], manifest_name="nimagent")
        checked = json.loads(self.cli("env", "check", "nimagent-extra").stdout)
        self.assertEqual(checked["secrets_source"]["available"], [])
        self.cli("nimagent-extra", "--offline", "--wait", "--no-publish")
        self.assertEqual(marker.read_text(), "ok")

    def test_local_section_binding_for_manifest_and_card(self):
        correct = fixture_value("correct")
        wrong = fixture_value("wrong")
        self.write_yek(f"[atlas]\nOLLAMA_API_KEY={correct}\n[other]\nOLLAMA_API_KEY={wrong}\n")
        # A readable file is enough; Omnitest does not impose chmod.
        self.secrets.chmod(0o644)
        program = (
            "import os,hashlib\n"
            f"assert hashlib.sha256(os.environ['OLLAMA_API_KEY'].encode()).hexdigest() == {fingerprint(correct)!r}\n"
        )
        path = self.project("atlas-atlas", [self.unit("bound", program)])
        record = json.loads(self.cli("env", "check", "atlas-atlas").stdout)
        self.assertEqual(record["secrets_source"]["status"], "unmatched")
        config = self.cli("config", "atlas-atlas", "secrets_section", "atlas")
        self.assertEqual(json.loads(config.stdout)["project_id"], "atlas-atlas")
        record = json.loads(self.cli("env", "check", "atlas-atlas").stdout)
        self.assertEqual(record["secrets_source"]["section"], "atlas")
        self.assertEqual(record["secrets_source"]["available"], ["OLLAMA_API_KEY"])
        self.assert_no_values(config.stdout + config.stderr + json.dumps(record), [correct, wrong])
        self.cli("atlas-atlas", "--offline", "--wait", "--no-publish")
        (path / "omnicard-12.json").write_text(json.dumps({
            "number": 12, "providers": ["ollama"],
            "command": [sys.executable, "-c", program],
        }))
        self.cli("run", "atlas-atlas", "--wait", "--offline", "--no-publish")
        self.assertTrue(all(run["status"] == "passed" for run in self.runs("atlas-atlas")))
        self.assertEqual(self.secrets.stat().st_mode & 0o777, 0o644)
        self.cli("config", "atlas-atlas", "secrets_section", "unset")
        record = json.loads(self.cli("env", "check", "atlas-atlas").stdout)
        self.assertEqual(record["secrets_source"]["status"], "unmatched")

    def test_yek_overrides_matching_profile_variables_and_keeps_other_profile_values(self):
        selected = fixture_value("selected")
        ollama = fixture_value("ollama")
        old_profile = fixture_value("profile-old")
        profile_only = fixture_value("profile-only")
        self.write_yek(f"[alpha]\nopenai_api_key={selected}\nollama_api_key={ollama}\n")
        expected = {"OPENAI_API_KEY": fingerprint(selected),
                    "OLLAMA_API_KEY": fingerprint(ollama),
                    "PROFILE_ONLY": fingerprint(profile_only)}
        program = (
            "import os,hashlib\n"
            f"expected={expected!r}\n"
            "for name,digest in expected.items():\n"
            "    assert hashlib.sha256(os.environ[name].encode()).hexdigest() == digest\n"
        )
        self.project("alpha", [self.unit("precedence", program)],
                     environment={"required": ["OPENAI_API_KEY", "PROFILE_ONLY"]})
        profile = self.state / "profiles" / "alpha.json"
        profile.write_text(json.dumps({"version": "legacy-fixture", "variables": {
            "OPENAI_API_KEY": old_profile, "PROFILE_ONLY": profile_only}}))
        profile.chmod(0o600)
        before = profile.read_bytes()
        checked = self.cli("env", "check", "alpha")
        self.assert_no_values(checked.stdout + checked.stderr,
                              [selected, ollama, old_profile, profile_only])
        self.cli("alpha", "--offline", "--wait", "--no-publish")
        self.assertEqual(self.runs("alpha")[-1]["status"], "passed")
        self.assertEqual(profile.read_bytes(), before)

    def recovery_fixture(self):
        selected = fixture_value("selected-before")
        other = fixture_value("other-before")
        self.write_yek(f"[alpha]\nOPENAI_API_KEY={selected}\n\n[other]\nOPENAI_API_KEY={other}\n")
        started = self.base / "started"
        release = self.base / "release"
        first_done = self.base / "first-done"
        second_done = self.base / "second-done"
        expected = fingerprint(selected)
        first = (
            "import os,hashlib,time\nfrom pathlib import Path\n"
            f"expected={expected!r}\n"
            "assert hashlib.sha256(os.environ['OPENAI_API_KEY'].encode()).hexdigest() == expected\n"
            "print(os.environ['OPENAI_API_KEY'], flush=True)\n"
            f"Path({str(started)!r}).write_text('started')\n"
            f"while not Path({str(release)!r}).exists(): time.sleep(0.02)\n"
            "assert hashlib.sha256(os.environ['OPENAI_API_KEY'].encode()).hexdigest() == expected\n"
            f"Path({str(first_done)!r}).write_text(expected)\n"
        )
        second = (
            "import os,hashlib\nfrom pathlib import Path\n"
            f"assert hashlib.sha256(os.environ['OPENAI_API_KEY'].encode()).hexdigest() == {expected!r}\n"
            f"Path({str(second_done)!r}).write_text('done')\n"
        )
        self.project("alpha", [self.unit("first", first), self.unit("second", second)])
        self.cli("alpha", "--offline", "--no-publish")
        self.until(started.exists, "First fixture test did not start")
        run = self.runs("alpha")[-1]
        os.kill(run["controller_pid"], signal.SIGKILL)
        self.until(lambda: not alive(run["controller_pid"]), "Controller did not stop")
        return selected, other, release, first_done, second_done, run

    def test_selected_section_rotation_blocks_resume_and_old_logs_until_restored(self):
        selected, other, release, first_done, second_done, initial = self.recovery_fixture()
        replacement = fixture_value("selected-after")
        self.write_yek(f"[alpha]\nOPENAI_API_KEY={replacement}\n\n[other]\nOPENAI_API_KEY={other}\n")
        release.write_text("continue")
        resumed = self.cli("resume", initial["id"], "--wait", "--json", ok=(1, 2))
        self.assertIn(json.loads(resumed.stdout)["status"], ["blocked", "interrupted"])
        current = self.runs("alpha")[-1]
        self.assertEqual(current["id"], initial["id"])
        self.assertEqual(len(current["units"][0]["attempts"]), 1)
        self.assertEqual(current["units"][0]["status"], "passed")
        self.assertEqual(current["units"][1]["attempts"], [])
        self.assertEqual(first_done.read_text(), fingerprint(selected))
        self.assertFalse(second_done.exists())
        denied = self.cli("logs", "alpha", ok=(2,))
        self.assert_no_values(denied.stdout + denied.stderr, [selected, replacement, other])
        self.write_yek(f"[alpha]\nOPENAI_API_KEY={selected}\n\n[other]\nOPENAI_API_KEY={other}\n")
        restored = self.cli("logs", "alpha")
        self.assertIn("[REDACTED]", restored.stdout)
        self.assert_no_values(restored.stdout + restored.stderr, [selected, replacement, other])

    def test_rotation_of_another_section_keeps_the_campaign_recoverable(self):
        selected, other, release, first_done, second_done, initial = self.recovery_fixture()
        replacement = fixture_value("other-after")
        self.write_yek(f"[alpha]\nOPENAI_API_KEY={selected}\n\n[other]\nOPENAI_API_KEY={replacement}\n")
        release.write_text("continue")
        resumed = self.cli("resume", initial["id"], "--wait", "--json")
        self.assertEqual(json.loads(resumed.stdout)["status"], "passed")
        current = self.runs("alpha")[-1]
        self.assertEqual(current["environment_fingerprint"], initial["environment_fingerprint"])
        self.assertEqual([len(unit["attempts"]) for unit in current["units"]], [1, 1])
        self.assertEqual(first_done.read_text(), fingerprint(selected))
        self.assertEqual(second_done.read_text(), "done")
        logs = self.cli("logs", "alpha")
        self.assertIn("[REDACTED]", logs.stdout)
        self.assert_no_values(logs.stdout + logs.stderr, [selected, other, replacement])

    def test_ambiguous_or_malformed_file_errors_never_echo_values(self):
        first = fixture_value("invalid-one")
        second = fixture_value("invalid-two")
        self.project("alpha", [self.unit("must-not-start", "raise SystemExit(99)")])
        self.project("nimagent", [self.unit("must-not-start", "raise SystemExit(99)")])
        cases = [
            ("alpha", f"[alpha]\nOPENAI_API_KEY={first}\nopenai_api_key={second}\n"),
            ("nimagent", f"[nimagent]\nOPENAI_API_KEY={first}\n[NIMAGENTLIBRARY]\nOPENAI_API_KEY={second}\n"),
            ("alpha", f"[alpha]\nOPENAI_API_KEY={first}\nmalformed line containing {second}\n"),
        ]
        for index, (project, contents) in enumerate(cases):
            with self.subTest(case=index):
                self.write_yek(contents)
                checked = self.cli("env", "check", project, ok=(2,))
                self.assert_no_values(checked.stdout + checked.stderr, [first, second])
                rejected = self.cli(project, "--offline", "--wait", "--no-publish", ok=(2,))
                self.assert_no_values(rejected.stdout + rejected.stderr, [first, second])
                self.assertEqual(self.runs(), [])


if __name__ == "__main__":
    if not BINARY.is_file():
        raise SystemExit(f"Build Omnitest first: missing {BINARY}")
    unittest.main(argv=[sys.argv[0], *TEST_ARGUMENTS], verbosity=2)
