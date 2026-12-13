#!/usr/bin/env python3
"""Local Git integration: one checkout, immutable central reports, safe cleanup.

No network, hosted service, API key, or additional Python package is required.
Run with: python3 tests/git_publication.py /absolute/path/to/omnitest
"""
from __future__ import annotations

import copy
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile


def command(argv, cwd=None, *, env=None, ok=True):
    result = subprocess.run(
        [str(arg) for arg in argv], cwd=cwd, env=env,
        text=True, capture_output=True, timeout=45,
    )
    if ok and result.returncode:
        raise AssertionError(f"command failed: {argv!r}\n{result.stdout}\n{result.stderr}")
    return result


def git(path, *args):
    return command(["git", *args], path).stdout.strip()


def init_repo(path, branch):
    path.mkdir(parents=True)
    git(path, "init", "-b", branch)
    git(path, "config", "user.name", "Omnitest fixture")
    git(path, "config", "user.email", "fixture@localhost")


def write_run(state, run):
    with sqlite3.connect(state / "state.sqlite3") as connection:
        connection.execute(
            "INSERT OR REPLACE INTO runs(id,project,created_at,updated_at,status,document) "
            "VALUES(?,?,?,?,?,?)",
            (run["id"], run["project"], run["created_at"], run.get("updated_at", run["created_at"]),
             run["status"], json.dumps(run)),
        )


def read_run(state, run_id):
    with sqlite3.connect(state / "state.sqlite3") as connection:
        return json.loads(connection.execute("SELECT document FROM runs WHERE id=?", (run_id,)).fetchone()[0])


def main(binary):
    binary = Path(binary).resolve()
    with tempfile.TemporaryDirectory(prefix="omnitest-git-") as temporary:
        root = Path(temporary)
        state = root / "state"
        work = root / "work"
        source = work / "demowork" / "ArbitraryRepositoryName"
        central = root / "central.git"
        seed = root / "seed"
        secret = "fixture_secret_616e247"
        env = dict(os.environ, OMNITEST_HOME=str(state))
        # Host Git settings must not influence the local fixtures.
        env["GIT_CONFIG_GLOBAL"] = os.devnull
        env["GIT_CONFIG_NOSYSTEM"] = "1"

        def omni(*args, ok=True):
            return command([binary, *args], env=env, ok=ok)

        init_repo(source, "main")
        spec = {
            "schema_version": 1, "name": "demo",
            "environment": {"profile": "demo", "required": ["TEST_SECRET"]},
            "tests": [{"id": "unit", "argv": ["true"]}],
            "cleanup": {"paths": ["./generated"]},
        }
        (source / ".omnitest.json").write_text(json.dumps(spec))
        (source / "source.txt").write_text("source remains untouched\n")
        git(source, "add", ".omnitest.json", "source.txt")
        git(source, "commit", "-m", "source")
        source_sha = git(source, "rev-parse", "HEAD")
        init_repo(seed, "results")
        (seed / "README.md").write_text("central reports\n")
        git(seed, "add", "README.md")
        git(seed, "commit", "-m", "results root")
        command(["git", "init", "--bare", "--initial-branch=results", central])
        git(seed, "push", str(central), "results")
        omni("setup", "--root", work, "--results-repo", central, "--secrets-file", "")
        discovered = omni("discover", "--json").stdout
        assert "demo" in discovered and "ArbitraryRepositoryName" in discovered
        profile = state / "profiles" / "demo.json"
        profile.write_text(json.dumps({"version": "fixture", "variables": {"TEST_SECRET": secret}}))
        profile.chmod(0o600)

        # Start from an actual normalized, completed campaign. The publication
        # fixture changes only fields whose sanitization/sealing it exercises;
        # it must not rely on malformed persisted state being accepted.
        seeded = json.loads(omni("demo", "--offline", "--wait", "--no-publish", "--json").stdout)
        template_run = read_run(state, seeded["id"])

        # Publishing must leave even a staged user change and source hooks alone.
        (source / "user-note.txt").write_text("personal staged work\n")
        git(source, "add", "user-note.txt")
        hook_marker = root / "unexpected-source-hook"
        hook = source / ".git/hooks/pre-push"
        hook.write_text(f"#!/bin/sh\ntouch '{hook_marker}'\nexit 1\n")
        hook.chmod(0o700)
        before_index = (source / ".git/index").read_bytes()
        before_status = git(source, "status", "--porcelain=v1", "--untracked-files=all")
        before_heads = git(source, "for-each-ref", "--format=%(refname)", "refs/heads")
        run = copy.deepcopy(template_run)
        run.update(id="run-fixture-publication", created_at="2026-01-01T00:00:00Z",
                   updated_at="2026-01-01T00:00:01Z", publication={"status": "pending"})
        run["manifest"]["publication"]["enabled"] = True
        run["units"][0].update(id="unit_" + secret, argv=["echo", secret], log=secret)
        run["units"][0]["attempts"][0].update(error=secret, log_path=str(root / secret))
        write_run(state, run)
        omni("publish", run["id"])
        assert read_run(state, run["id"])["publication"]["status"] == "published"
        published_tip = git(central, "rev-parse", "refs/heads/results")
        for filename in ("report.json", "report.md", "junit.xml"):
            report = git(central, "show", f"results:runs/{run['id']}/{filename}")
            assert secret not in report
            assert source_sha in report
        assert "[REDACTED]" in git(central, "show", f"results:runs/{run['id']}/report.json")
        assert git(source, "rev-parse", "HEAD") == source_sha
        assert (source / ".git/index").read_bytes() == before_index
        assert git(source, "status", "--porcelain=v1", "--untracked-files=all") == before_status
        assert git(source, "for-each-ref", "--format=%(refname)", "refs/heads") == before_heads
        assert not hook_marker.exists()

        # Simulate a lost push acknowledgement, updated publication state, and a
        # rotated credential. The sealed report bytes must remain identical.
        retry = read_run(state, run["id"])
        retry["publication"] = {"status": "pending"}
        retry["updated_at"] = "2026-01-02T00:00:00Z"
        write_run(state, retry)
        profile.write_text(json.dumps({"version": "rotated", "variables": {"TEST_SECRET": "new_credential"}}))
        profile.chmod(0o600)
        omni("publish", run["id"])
        assert git(central, "rev-parse", "results") == published_tip

        # Offline publication remains pending; restoring the same remote permits
        # publication without a test execution or modification of source files.
        offline = copy.deepcopy(run)
        offline["id"] = "run-fixture-offline"
        offline["units"][0]["id"] = "plain-unit"
        write_run(state, offline)
        hidden = root / "central-unavailable.git"
        central.rename(hidden)
        assert omni("publish", offline["id"], ok=False).returncode != 0
        assert read_run(state, offline["id"])["publication"]["status"] == "pending"
        hidden.rename(central)
        omni("publish", offline["id"])
        assert read_run(state, offline["id"])["publication"]["status"] == "published"

        # An interrupted but still resumable run must not become an immutable
        # remote report, nor must the publisher create a missing results branch.
        unfinished = copy.deepcopy(run)
        unfinished.update(id="run-fixture-unfinished", status="interrupted", execution_complete=False)
        write_run(state, unfinished)
        omni("publish", unfinished["id"], ok=False)
        assert command(["git", "cat-file", "-e", f"results:runs/{unfinished['id']}"], central, ok=False).returncode != 0
        absent = copy.deepcopy(offline)
        absent["id"] = "run-fixture-no-branch"
        write_run(state, absent)
        omni("setup", "--results-branch", "never-created")
        omni("publish", absent["id"], ok=False)
        assert command(["git", "show-ref", "--verify", "refs/heads/never-created"], central, ok=False).returncode != 0
        omni("setup", "--results-branch", "results")

        # Cleanup resolves './generated' safely, preserves unrelated untracked
        # files, and rejects a declaration that includes any tracked source.
        generated = source / "generated"
        generated.mkdir()
        (generated / "artifact.txt").write_text("disposable\n")
        (source / "personal.txt").write_text("keep\n")
        omni("clean", "demo")
        assert not generated.exists()
        assert (source / "personal.txt").read_text() == "keep\n"
        dangerous = copy.deepcopy(spec)
        dangerous["cleanup"]["paths"] = ["./source.txt"]
        (source / ".omnitest.json").write_text(json.dumps(dangerous))
        assert omni("clean", "demo", ok=False).returncode != 0
        assert (source / "source.txt").read_text() == "source remains untouched\n"
        (source / ".omnitest.json").write_text(json.dumps(spec))

        # URL credentials must not be stored, echoed, or used to invoke Git.
        rejected = omni("add", "https://secret_token@github.com/owner/repository.git", ok=False)
        assert rejected.returncode != 0
        assert "secret_token" not in rejected.stdout + rejected.stderr

    print("Git publication integration passed: integrity, idempotence, offline retry, sealing, cleanup, credential URL rejection")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "bin/omnitest")
