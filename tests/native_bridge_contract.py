#!/usr/bin/env python3
"""Exercise the real Omnitest CLI with the real NimAgent native bridge.

OMNITEST_NIMAGENT_REPO must point to a checkout providing
tests/test_campaign_omnitest_native.py --create-fixture. All campaign evidence, Git
repositories and publication destinations are temporary. The fixture is already
complete: this test must never prepare, start, resume or contact a provider.

Run: OMNITEST_NIMAGENT_REPO=/path/to/NimAgentLibrary \
     python3 tests/native_bridge_contract.py /absolute/path/to/omnitest
Without that explicit checkout the optional cross-repository gate is skipped.
"""
from __future__ import annotations

import copy
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest


REPOSITORY = Path(__file__).resolve().parents[1]
BINARY = REPOSITORY / "bin/omnitest"


def files_snapshot(directory: Path) -> dict[str, tuple[bytes, int]]:
    return {
        str(path.relative_to(directory)): (path.read_bytes(), path.stat().st_mtime_ns)
        for path in directory.rglob("*") if path.is_file()
    }


@unittest.skipUnless(os.environ.get("OMNITEST_NIMAGENT_REPO"),
                     "set OMNITEST_NIMAGENT_REPO to run the real native bridge contract")
class NativeBridgeContract(unittest.TestCase):
    def command(self, *argv, cwd=None, expected=0, timeout=90):
        result = subprocess.run(
            [str(part) for part in argv], cwd=cwd, env=self.environment,
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout,
        )
        if expected is not None:
            self.assertEqual(result.returncode, expected,
                f"command failed: {argv!r}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}")
        for value in self.synthetic_secrets:
            self.assertNotIn(value, result.stdout)
            self.assertNotIn(value, result.stderr)
        return result

    def git(self, directory, *arguments):
        return self.command("git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false",
                            "-c", "core.fsmonitor=false", *arguments, cwd=directory).stdout.strip()

    def omni(self, *arguments, expected=0):
        return self.command(BINARY, *arguments, expected=expected)

    def read_run(self, run_id):
        with sqlite3.connect(f"file:{self.state / 'state.sqlite3'}?mode=ro", uri=True) as db:
            row = db.execute("SELECT document FROM runs WHERE id=?", (run_id,)).fetchone()
        self.assertIsNotNone(row)
        return json.loads(row[0])

    def assert_no_provider_work(self):
        self.assertFalse((self.output / "fixture-calls.jsonl").exists())
        self.assertFalse((self.output / "fixture-loopback").exists())
        self.assertFalse(self.key_file.exists())
        for directory in (self.parent, self.output):
            # The native gateway records every admitted physical POST before
            # transport. Both original ledgers stay byte-for-byte unchanged.
            with sqlite3.connect(f"file:{directory / 'budget.sqlite3'}?mode=ro&immutable=1", uri=True) as db:
                self.assertEqual(db.execute("SELECT count(*) FROM attempts").fetchone()[0], 0)
        current = {
            str(path): (path.read_bytes(), path.stat().st_mtime_ns)
            for directory in (self.parent, self.output)
            for path in directory.glob("budget.sqlite3*")
        }
        self.assertEqual(current, self.ledgers)

    def setUp(self):
        upstream = Path(os.environ["OMNITEST_NIMAGENT_REPO"]).resolve()
        builder = upstream / "tests/test_campaign_omnitest_native.py"
        self.assertTrue(builder.is_file(), f"native fixture builder is missing: {builder}")
        self.assertTrue(BINARY.is_file(), f"Omnitest executable is missing: {BINARY}")
        temporary = tempfile.TemporaryDirectory(prefix="omnitest-real-bridge-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.state = self.root / "state"
        self.synthetic_secrets = (
            "synthetic-native-fixture-openai", "synthetic-native-fixture-ollama",
            "omnitest-contract-unrelated-key", "omnitest-contract-parent-key",
        )
        self.environment = dict(os.environ, OMNITEST_HOME=str(self.state),
            PYTHONDONTWRITEBYTECODE="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
            OPENAI_API_KEY=self.synthetic_secrets[3], OLLAMA_API_KEY=self.synthetic_secrets[2])
        self.environment["PATH"] = str(Path(sys.executable).parent) + os.pathsep + os.environ.get("PATH", "")
        self.fixture = self.root / "native"
        built = self.command(sys.executable, builder, "--create-fixture", self.fixture)
        self.fixture_info = json.loads(built.stdout)
        self.operator = Path(self.fixture_info["repository"])
        self.output = Path(self.fixture_info["output"])
        request = json.loads(Path(self.fixture_info["request"]).read_text())
        self.parent = Path(request["bindings"]["financial_parent"]["path"])
        self.key_file = Path(request["bindings"]["credentials"]["key_file"])
        self.native_remote = self.fixture / "remote.git"
        self.assertFalse(self.key_file.exists())
        # A claimed sibling proves adoption by native lineage, rather than a
        # fabricated replacement run or a matching Git revision alone.
        claim = json.loads((self.parent / "budget-successor.json").read_text())
        self.assertEqual(claim["campaign_id"], self.fixture_info["native_campaign_id"])
        self.assertEqual(claim["plan_sha256"], self.fixture_info["plan_sha256"])
        self.ledgers = {
            str(path): (path.read_bytes(), path.stat().st_mtime_ns)
            for directory in (self.parent, self.output)
            for path in directory.glob("budget.sqlite3*")
        }

        # The discovery checkout has a different commit and only the manifest.
        # All paid execution identities must remain those of the native owner.
        self.work = self.root / "work"
        self.discovery = self.work / "nimagent"
        self.discovery.mkdir(parents=True)
        self.git(self.discovery, "init", "-q", "-b", "main")
        self.git(self.discovery, "config", "user.name", "Omnitest fixture")
        self.git(self.discovery, "config", "user.email", "fixture@invalid")
        manifest = json.loads((REPOSITORY / "examples/nimagent.omnitest.json").read_text())
        manifest["campaigns"][0]["adapter_argv"] = [sys.executable, self.fixture_info["bridge"]]
        (self.discovery / ".omnitest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        self.git(self.discovery, "add", ".omnitest.json")
        self.git(self.discovery, "commit", "-qm", "native discovery manifest")
        self.discovery_sha = self.git(self.discovery, "rev-parse", "HEAD")
        self.assertNotEqual(self.discovery_sha, self.fixture_info["source_sha"])
        self.operator_heads = self.git(self.operator, "for-each-ref", "--format=%(refname)", "refs/heads")

        self.central = self.root / "central.git"
        self.command("git", "init", "--bare", "-q", "--initial-branch=results", self.central)
        seed = self.root / "central-seed"
        seed.mkdir()
        self.git(seed, "init", "-q", "-b", "results")
        self.git(seed, "config", "user.name", "Omnitest fixture")
        self.git(seed, "config", "user.email", "fixture@invalid")
        (seed / "README.md").write_text("temporary central results\n")
        self.git(seed, "add", "README.md")
        self.git(seed, "commit", "-qm", "results root")
        self.git(seed, "push", str(self.central), "results")

        # These deliberately invalid classic sources must never be parsed by a
        # delegated native run. Native credentials themselves remain absent.
        self.classic_keys = self.root / "unrelated.yek"
        self.classic_keys.write_text("AnotherProject:\nOPENAI_API_KEY=" + self.synthetic_secrets[2] + "\n")
        self.classic_keys.chmod(0o640)
        self.keys_before = (self.classic_keys.read_bytes(), self.classic_keys.stat().st_mode,
                            self.classic_keys.stat().st_mtime_ns)
        self.omni("setup", "--root", self.work, "--results-repo", self.central,
                  "--secrets-file", self.classic_keys)
        self.omni("register", self.discovery, "--name", "nimagent")
        profile = self.state / "profiles/nimagent.json"
        profile.write_text("invalid classic profile: native operations must not read it\n")
        profile.chmod(0o600)
        references = manifest["campaigns"][0]["bindings"]
        bindings = {reference: copy.deepcopy(request["bindings"][role])
                    for role, reference in references.items()}
        local = self.root / "bindings.json"
        local.write_text(json.dumps({"schema_version": 1, "project": "nimagent", "bindings": bindings}))
        configured = json.loads(self.omni("native", "configure", "nimagent", "--bindings", local).stdout)
        self.assertEqual(configured["status"], "configured")

    def test_completed_native_adoption_readonly_status_and_independent_local_publication(self):
        evidence = {"parent": files_snapshot(self.parent), "child": files_snapshot(self.output)}
        planned = json.loads(self.omni("plan", "nimagent", "--offline", "--json").stdout)
        run_id = planned["id"]
        self.assertEqual(planned["status"], "passed")
        self.assertEqual(planned["native"]["native_campaign_id"], self.fixture_info["native_campaign_id"])
        self.assertEqual(planned["native"]["source_sha"], self.fixture_info["source_sha"])
        self.assertEqual(planned["native"]["plan_sha256"], self.fixture_info["plan_sha256"])
        counts = planned["native"]["result"]["results"]["counts"]
        self.assertEqual((counts["passed"], counts["failed"]), (31, 1))
        self.assertTrue(planned["native"]["result"]["harness"]["qualified"])
        recorded = self.read_run(run_id)
        self.assertEqual(recorded["native"]["execution"]["repository"], str(self.operator))
        self.assertEqual(recorded["native"]["execution"]["output"], str(self.output))
        self.assertEqual(recorded["native"]["execution"]["python"], sys.executable)
        self.assertTrue(recorded["execution_complete"])
        self.assertFalse(recorded["native"]["submitted"])
        self.assertEqual(recorded["native"]["generation"], 0)
        for _ in range(2):
            observed = json.loads(self.omni("status", run_id, "--json").stdout)
            self.assertEqual(observed["native"], planned["native"])
            self.assertEqual(self.read_run(run_id), recorded)
        self.assertEqual(files_snapshot(self.parent), evidence["parent"])
        self.assertEqual(files_snapshot(self.output), evidence["child"])
        self.assert_no_provider_work()

        # Native publication can succeed while the central remote is offline.
        # Restoring only that destination must not restart any campaign work.
        unavailable = self.root / "central-temporarily-offline.git"
        self.central.rename(unavailable)
        try:
            completed = json.loads(self.omni("nimagent", "--offline", "--json").stdout)
            self.assertEqual(completed["id"], run_id)
            self.assertEqual(completed["status"], "passed")
            self.assertEqual(completed["native"]["publication"]["state"], "published")
            self.assertEqual(completed["publication"]["status"], "pending")
            receipt = completed["native"]["publication"]["receipt"]
            self.assertEqual(receipt["branch"], "qa/live-campaigns")
            self.assertEqual(receipt["path"], "campaigns/child")
        finally:
            unavailable.rename(self.central)
        report_directory = Path(self.omni("report", run_id).stdout.strip())
        immutable_reports = {name: (report_directory / name).read_bytes()
                             for name in ("report.json", "report.md", "junit.xml", "sealed.json")}
        self.omni("publish", run_id)
        final = json.loads(self.omni("status", run_id, "--json").stdout)
        self.assertEqual(final["publication"]["status"], "published")
        self.assertEqual(final["native"]["publication"]["state"], "published")
        self.assertEqual(final["native"]["central_index"]["status"], "published")
        self.assertEqual({name: (report_directory / name).read_bytes() for name in immutable_reports}, immutable_reports)

        remote_report = json.loads(self.git(self.central, "show", f"results:runs/{run_id}/report.json"))
        self.assertEqual(remote_report["source_sha"], self.fixture_info["source_sha"])
        self.assertEqual(remote_report["discovery_source_sha"], self.discovery_sha)
        self.assertTrue(remote_report["native"]["result"]["harness"]["qualified"])
        counts = remote_report["native"]["result"]["results"]["counts"]
        self.assertEqual((counts["passed"], counts["failed"]), (31, 1))
        for name in ("report.json", "report.md", "junit.xml"):
            published = self.git(self.central, "show", f"results:runs/{run_id}/{name}")
            self.assertEqual(published, immutable_reports[name].decode().strip())
            self.assertNotIn(str(self.fixture), published)

        handle = json.loads((self.output / "publication/bundle.json").read_text())
        for name, fingerprint in handle["files"].items():
            published = subprocess.run(["git", "show", f"qa/live-campaigns:campaigns/child/{name}"],
                cwd=self.native_remote, env=self.environment, check=True, capture_output=True, timeout=30).stdout
            self.assertEqual(hashlib.sha256(published).hexdigest(), fingerprint)
            self.assertEqual(published, (self.output / "publication/bundle" / name).read_bytes())
            for value in self.synthetic_secrets:
                self.assertNotIn(value.encode(), published)
        paths = self.git(self.central, "ls-tree", "-r", "--name-only", "results").splitlines()
        receipts = [path for path in paths if path.startswith(f"native-publications/{run_id}/") and path.endswith("/receipt.json")]
        self.assertEqual(len(receipts), 1)
        central_receipt = json.loads(self.git(self.central, "show", "results:" + receipts[0]))
        self.assertEqual(central_receipt["native_campaign_id"], "child")
        self.assertEqual(central_receipt["plan_sha256"], self.fixture_info["plan_sha256"])
        self.assertEqual(central_receipt["publication"]["receipt"]["path"], "campaigns/child")
        self.assertEqual(central_receipt["publication"]["receipt"]["files"], handle["files"])

        heads = (self.git(self.native_remote, "rev-parse", "qa/live-campaigns"),
                 self.git(self.central, "rev-parse", "results"))
        repeated = json.loads(self.omni("nimagent", "--offline", "--json").stdout)
        self.assertEqual(repeated["id"], run_id)
        self.omni("publish", run_id)
        self.assertEqual(heads, (self.git(self.native_remote, "rev-parse", "qa/live-campaigns"),
                                 self.git(self.central, "rev-parse", "results")))
        operations = [json.loads(path.read_text())["operation"]
                      for path in (self.state / "runs" / run_id / "protocol").glob("*/request.json")]
        self.assertTrue({"describe", "plan", "status", "export", "publish"}.issubset(operations))
        self.assertTrue(set(operations).issubset({"describe", "plan", "status", "export", "publish"}))
        persisted = self.read_run(run_id)
        self.assertEqual(persisted["native"]["generation"], 0)
        self.assertFalse(persisted["native"]["submitted"])
        self.assertFalse((self.state / "runs" / run_id / "tmux-launch.json").exists())
        self.assertEqual(self.git(self.operator, "rev-parse", "HEAD"), self.fixture_info["source_sha"])
        self.assertEqual(self.git(self.operator, "for-each-ref", "--format=%(refname)", "refs/heads"), self.operator_heads)
        self.assertEqual(self.git(self.operator, "status", "--porcelain"), "")
        self.assertEqual(self.git(self.discovery, "rev-parse", "HEAD"), self.discovery_sha)
        self.assertEqual(self.git(self.discovery, "for-each-ref", "--format=%(refname)", "refs/heads"), "refs/heads/main")
        self.assertEqual((self.classic_keys.read_bytes(), self.classic_keys.stat().st_mode,
                          self.classic_keys.stat().st_mtime_ns), self.keys_before)
        self.assert_no_provider_work()


if __name__ == "__main__":
    if len(sys.argv) > 1 and not sys.argv[1].startswith("-"):
        BINARY = Path(sys.argv.pop(1)).resolve()
    unittest.main(verbosity=2)
