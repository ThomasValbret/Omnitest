"""Opt-in proof transport, tested with real failed executions and a local Git remote."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import sys
import subprocess
import tempfile

from git_publication import command, git, init_repo, read_run, write_run


def main(binary):
    binary = Path(binary).resolve()
    with tempfile.TemporaryDirectory(prefix="omnitest-proof-") as tmp:
        root = Path(tmp)
        state, source, seed, central = (
            root / "state", root / "work" / "fixture", root / "seed", root / "central.git"
        )
        env = dict(os.environ, OMNITEST_HOME=str(state),
                   GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        def omni(*args, ok=True):
            return command([binary, *args], env=env, ok=ok)
        init_repo(source, "main")
        init_repo(seed, "results")
        (seed / "README.md").write_text("Proof results\n")
        git(seed, "add", "README.md")
        git(seed, "commit", "-m", "root")
        command(["git", "init", "--bare", "--initial-branch=results", central])
        git(seed, "push", str(central), "results")

        (source / "private.txt").write_text("private workspace data must never be published")
        (source / "producer.py").write_text("""import os, sys
from pathlib import Path
path = os.environ.get("OMNITEST_PROOF_DIR")
depth = os.environ.get("OMNITEST_PROOF_DEPTH")
mode = sys.argv[1]
if mode == "default":
    assert path is None and depth is None
    sys.exit(0)
assert path and depth in ("2", "3")
base = Path(path)
(base / "2" / "summary.json").write_text('{"failure":"fixture"}')
(base / "3").mkdir(exist_ok=True)
(base / "3" / "details").mkdir()
(base / "3" / "details" / "trace.bin").write_bytes(b"fixture\\0trace\\xff")
if mode == "empty":
    (base / "2" / "summary.json").unlink()
    (base / "3" / "details" / "trace.bin").unlink()
elif mode == "symlink":
    (base / "2" / "escape").symlink_to(Path.cwd() / "private.txt")
elif mode == "hardlink":
    os.link(Path.cwd() / "private.txt", base / "2" / "escape")
elif mode == "secret":
    (base / "2" / "unsafe.txt").write_text(os.environ["TEST_SECRET"])
elif mode == "unexpected_scope":
    (base.parent / "unexpected").mkdir()
elif mode == "symlink_directory":
    (base / "2" / "escape").symlink_to(Path.cwd(), target_is_directory=True)
elif mode == "oversize":
    with open(base / "2" / "large", "wb") as stream:
        stream.truncate(32 * 1024 * 1024 + 1)
sys.exit(1)
""")
        spec = {
            "schema_version": 1, "name": "fixture",
            "environment": {"profile": "fixture", "required": ["TEST_SECRET"]},
            "tests": [{"id": "test", "argv": [sys.executable, "producer.py", "default"]}],
        }
        def set_mode(mode):
            spec["tests"][0]["argv"][-1] = mode
            (source / ".omnitest.json").write_text(json.dumps(spec))
            git(source, "add", ".")
            git(source, "commit", "--allow-empty", "-m", mode)
        set_mode("default")
        omni("setup", "--root", root / "work", "--results-repo", central, "--secrets-file", "")
        omni("register", source, "--name", "fixture")
        profile = state / "profiles" / "fixture.json"
        profile.write_text(json.dumps({"version": "fixture", "variables": {"TEST_SECRET": "fake-secret-proof-123"}}))
        profile.chmod(0o600)
        assert json.loads(omni("config", "fixture").stdout)["proof_depth"] == 1

        def run(mode, depth):
            if mode != "default":
                set_mode(mode)
            if depth is not None:
                assert json.loads(omni("config", "fixture", "proof_depth", str(depth)).stdout)["proof_depth"] == depth
            result = omni("fixture", "--offline", "--wait", "--json", ok=False)
            expected = 0 if mode == "default" else 1
            assert result.returncode == expected, (result.returncode, result.stdout, result.stderr)
            return json.loads(result.stdout)["id"]

        default = run("default", None)
        assert not (state / "runs" / default / "proof-input").exists()
        assert not (state / "runs" / default / "reports" / "evidence").exists()
        default_report = json.loads((state / "runs" / default / "reports" / "report.json").read_text())
        assert default_report["performance"]["measurements"]["duration_ms"]["samples"] >= 1
        assert omni("config", "fixture", "proof_depth", "4", ok=False).returncode != 0

        def inspect(run_id, depth, status):
            reports = state / "runs" / run_id / "reports"
            report = json.loads((reports / "report.json").read_text())
            assert report["performance"]["measurements"]["execution_wall_ms"]["samples"] >= 1
            assert report["proof_depth"] == depth
            assert report["proof_manifest"] == "evidence/manifest.json"
            manifest_path = reports / report["proof_manifest"]
            manifest = json.loads(manifest_path.read_text())
            assert manifest["depth"] == depth and manifest["status"] == status, manifest
            assert manifest["total_bytes"] == sum(entry["bytes"] for entry in manifest["files"])
            for entry in manifest["files"]:
                data = (manifest_path.parent / entry["path"]).read_bytes()
                assert len(data) == entry["bytes"]
                assert hashlib.sha256(data).hexdigest() == entry["sha256"]
            return manifest

        depth2 = run("safe", 2)
        assert len(inspect(depth2, 2, "collected")["files"]) == 1
        depth3 = run("safe", 3)
        manifest = inspect(depth3, 3, "collected")
        assert len(manifest["files"]) == 2
        omni("publish", depth3)
        tip = git(central, "rev-parse", "results")
        files = git(central, "ls-tree", "-r", "--name-only", f"results:runs/{depth3}").splitlines()
        assert "evidence/manifest.json" in files
        assert set(files) == {"report.json", "report.md", "junit.xml", "evidence/manifest.json",
                              *("evidence/" + entry["path"] for entry in manifest["files"])}
        for entry in manifest["files"]:
            content = subprocess.check_output(["git", "show", f"results:runs/{depth3}/evidence/{entry['path']}"], cwd=central)
            assert hashlib.sha256(content).hexdigest() == entry["sha256"]
        retry = read_run(state, depth3)
        retry["publication"] = {"status": "pending"}
        write_run(state, retry)
        omni("publish", depth3)
        assert git(central, "rev-parse", "results") == tip
        tampered = state / "runs" / depth3 / "reports" / "evidence" / manifest["files"][0]["path"]
        tampered.write_bytes(b"corrupted")
        assert omni("report", depth3, ok=False).returncode != 0
        write_run(state, retry)
        assert omni("publish", depth3, ok=False).returncode != 0
        assert git(central, "rev-parse", "results") == tip
        for mode, reason in [("symlink", "unsafe_or_unreadable_entry"), ("hardlink", "unsafe_hardlink"),
                             ("secret", "known_secret"), ("oversize", "size_limit"),
                             ("unexpected_scope", "undeclared_scope"),
                             ("symlink_directory", "unsafe_or_unreadable_entry")]:
            run_id = run(mode, 3)
            refused = inspect(run_id, 3, "refused")
            assert refused["reason_code"] == reason and refused["files"] == [], refused
            omni("publish", run_id)
            tree = git(central, "ls-tree", "-r", "--name-only", f"results:runs/{run_id}").splitlines()
            assert [name for name in tree if name.startswith("evidence/")] == ["evidence/manifest.json"]
        empty = run("empty", 3)
        assert inspect(empty, 3, "not_provided")["files"] == []
        assert json.loads(omni("config", "fixture", "proof_depth", "unset").stdout)["proof_depth"] == 1

    print("Proof depth integration passed (default, failure, max, Git, replay, refusal)")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "bin/omnitest")
