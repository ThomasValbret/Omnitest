version = "0.1.3"
author = "Omnitest contributors"
description = "Persistent, agent-free test campaigns for Nim and Python projects"
license = "Unlicensed"
srcDir = "src"
bin = @["omnitest"]
requires "nim >= 2.0.0"

task test, "Build and run integration tests":
  exec "nim c --path:src -o:bin/omnitest src/omnitest.nim"
  exec "python3 tests/run_all.py bin/omnitest"
