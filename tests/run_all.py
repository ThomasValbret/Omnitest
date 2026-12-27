"""Run the repository's real validation gates with one configured interpreter."""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import sys


def main() -> None:
    repository = Path(__file__).resolve().parents[1]
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else repository / "bin/omnitest").resolve()
    nim = os.environ.get("OMNITEST_TEST_NIM") or shutil.which("nim")
    if not nim:
        raise SystemExit("Nim is required: put it in PATH or set OMNITEST_TEST_NIM")
    environment = os.environ.copy()
    environment["OMNITEST_TEST_NIM"] = str(Path(nim).resolve())
    environment["PYTHONDONTWRITEBYTECODE"] = "1"
    environment["PATH"] = os.pathsep.join(
        [str(Path(sys.executable).parent), str(Path(nim).resolve().parent), environment.get("PATH", "")]
    )
    commands = [
        [nim, "c", "-r", "--path:src", "-o:bin/test_manifest_environment", "tests/test_manifest_environment.nim"],
        [nim, "c", "-r", "--path:src", "-o:bin/test_yek", "tests/test_yek.nim"],
        [nim, "c", "-r", "--path:src", "-o:bin/test_config_resilience", "tests/test_config_resilience.nim"],
        [nim, "c", "-r", "--path:src", "-o:bin/test_campaign_protocol", "tests/test_campaign_protocol.nim"],
        [nim, "c", "-r", "--path:src", "-o:bin/test_native_manifest", "tests/test_native_manifest.nim"],
        [nim, "c", "-r", "--path:src", "-o:bin/test_native_projection", "tests/test_native_projection.nim"],
        [nim, "c", "--path:src", "-o:bin/capacity-probe", "tests/capacity_probe.nim"],
        [sys.executable, "tests/capacity.py", "bin/capacity-probe", str(binary)],
        [sys.executable, "tests/cards.py", str(binary)],
        [sys.executable, "tests/plans.py", str(binary)],
        [sys.executable, "tests/test_legacy_approval_lock.py"],
        [sys.executable, "tests/test_recipe_kit.py"],
        [sys.executable, "tests/integration.py", str(binary)],
        [sys.executable, "tests/yek_integration.py", str(binary)],
        [sys.executable, "tests/cli_resilience.py", str(binary)],
        [sys.executable, "tests/discovery_resilience.py", str(binary)],
        [sys.executable, "tests/installation.py", nim],
        [sys.executable, "tests/runtime_recovery.py", str(binary)],
        [sys.executable, "tests/runtime_resilience.py", str(binary)],
        [sys.executable, "tests/native_recovery.py", str(binary)],
        [sys.executable, "tests/native_bridge_contract.py", str(binary)],
        [sys.executable, "tests/git_projects.py", str(binary)],
        [sys.executable, "tests/git_publication.py", str(binary)],
        [sys.executable, "tests/proof_depth.py", str(binary)],
    ]
    for command in commands:
        print("\nRunning", Path(command[-2] if len(command) == 3 else command[-1]).name, flush=True)
        subprocess.run(command, cwd=repository, env=environment, check=True, timeout=300)
    print("\nAll Omnitest validation gates passed.", flush=True)


if __name__ == "__main__":
    main()
