#!/usr/bin/env python3
"""Local Git update fixtures, using the real public CLI and one project checkout."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def command(argv, cwd=None, *, env=None, ok=True):
    result = subprocess.run([str(x) for x in argv], cwd=cwd, env=env,
                            capture_output=True, text=True, timeout=60)
    if ok and result.returncode:
        raise AssertionError(f"command failed: {argv!r}\n{result.stdout}\n{result.stderr}")
    return result


def git(path, *args):
    return command(["git", *args], path).stdout.strip()


def main(binary):
    binary = Path(binary).resolve()
    with tempfile.TemporaryDirectory(prefix="omnitest-projects-") as temporary:
        base = Path(temporary)
        source = base / "upstream"
        source.mkdir()
        git(source, "init", "-b", "main")
        git(source, "config", "user.name", "Omnitest fixture")
        git(source, "config", "user.email", "fixture@localhost")
        spec = {"schema_version": 1, "name": "demo",
                "tests": [{"id": "python", "argv": [sys.executable, "check.py"]}],
                "cleanup": {"paths": ["generated"]}}
        (source / ".omnitest.json").write_text(json.dumps(spec))
        (source / "check.py").write_text(
            "from pathlib import Path\n"
            "assert Path('version.txt').read_text() == 'one'\n"
            "Path('generated').mkdir(exist_ok=True)\n"
            "Path('generated/result').write_text('pass')\n"
        )
        (source / "version.txt").write_text("one")
        git(source, "add", ".")
        git(source, "commit", "-m", "initial")
        remote = base / "upstream.git"
        command(["git", "init", "--bare", "--initial-branch=main", remote])
        git(source, "push", str(remote), "main")
        work = base / "work"
        state = base / "state"
        env = dict(os.environ, OMNITEST_HOME=str(state))

        def omni(*args, ok=True):
            return command([binary, *args], env=env, ok=ok)

        omni("setup", "--root", work, "--secrets-file", "")
        omni("add", remote, "--name", "demo")
        checkout = work / "demowork" / "upstream"
        assert checkout.is_dir()
        omni("demo", "--wait", "--no-publish")
        assert not (checkout / "generated").exists()
        assert git(checkout, "rev-parse", "HEAD") == git(source, "rev-parse", "HEAD")

        (source / "version.txt").write_text("two")
        (source / "check.py").write_text((source / "check.py").read_text().replace("'one'", "'two'"))
        git(source, "add", "version.txt", "check.py")
        git(source, "commit", "-m", "second revision")
        git(source, "push", str(remote), "main")
        omni("demo", "--new", "--wait", "--no-publish")
        second = git(source, "rev-parse", "HEAD")
        assert git(checkout, "rev-parse", "HEAD") == second
        assert (checkout / "version.txt").read_text() == "two"
        assert git(checkout, "for-each-ref", "--format=%(refname)", "refs/heads") == "refs/heads/main"
        assert not (checkout / ".git/worktrees").exists()

        (checkout / "version.txt").write_text("personal edit")
        rejected = omni("demo", "--new", "--wait", "--no-publish", ok=False)
        assert rejected.returncode != 0
        assert (checkout / "version.txt").read_text() == "personal edit"
        git(checkout, "restore", "version.txt")

        # A newly tracked remote file must not overwrite an existing untracked
        # local file. Fast-forward merge refuses this before changing HEAD.
        (source / "collision.txt").write_text("remote addition")
        git(source, "add", "collision.txt")
        git(source, "commit", "-m", "remote collision")
        git(source, "push", str(remote), "main")
        (checkout / "collision.txt").write_text("personal untracked")
        assert omni("demo", "--new", "--wait", "--no-publish", ok=False).returncode != 0
        assert git(checkout, "rev-parse", "HEAD") == second
        assert (checkout / "collision.txt").read_text() == "personal untracked"

        # Explicit offline mode is distinct from a silent network fallback.
        hidden = base / "hidden.git"
        remote.rename(hidden)
        assert omni("demo", "--new", "--wait", "--no-publish", ok=False).returncode != 0
        omni("demo", "--new", "--offline", "--wait", "--no-publish")
        hidden.rename(remote)

        # A gitlink is tracked as a directory in the superproject. Cleanup must
        # protect descendants tracked by the submodule's own index as well.
        module = base / "module"
        module.mkdir()
        git(module, "init", "-b", "main")
        git(module, "config", "user.name", "Omnitest fixture")
        git(module, "config", "user.email", "fixture@localhost")
        (module / "tracked.txt").write_text("submodule source\n")
        git(module, "add", "tracked.txt")
        git(module, "commit", "-m", "module source")
        git(checkout, "-c", "protocol.file.allow=always", "submodule", "add", str(module), "vendor/lib")
        spec["cleanup"]["paths"] = ["vendor/lib/tracked.txt"]
        (checkout / ".omnitest.json").write_text(json.dumps(spec))
        assert omni("clean", "demo", ok=False).returncode != 0
        assert (checkout / "vendor/lib/tracked.txt").read_text() == "submodule source\n"

        # A pre-existing untracked file in a submodule has the same porcelain
        # status before and after a content change. The campaign still must
        # detect the changed source input rather than reporting a false pass.
        spec["cleanup"]["paths"] = []
        spec["tests"] = [{"id": "submodule-drift", "argv": [sys.executable, "-c",
            "from pathlib import Path; Path('vendor/lib/local.txt').write_text('changed')"]}]
        (checkout / ".omnitest.json").write_text(json.dumps(spec))
        git(checkout, "config", "user.name", "Omnitest fixture")
        git(checkout, "config", "user.email", "fixture@localhost")
        git(checkout, "add", ".omnitest.json", ".gitmodules", "vendor/lib")
        git(checkout, "commit", "-m", "submodule snapshot fixture")
        (checkout / "vendor/lib/local.txt").write_text("original")
        assert git(checkout, "status", "--porcelain", "--untracked-files=no") == ""
        assert omni("demo", "--new", "--offline", "--wait", "--no-publish", ok=False).returncode != 0
        assert (checkout / "vendor/lib/local.txt").read_text() == "changed"
        assert json.loads(omni("status", "demo", "--json").stdout)["status"] == "interrupted"

    print("Git project integration passed: add, ff-only update, preserved local edits, collision refusal, explicit offline mode, submodule protection and source fingerprint")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "bin/omnitest")
