## Exercise real OS locks, not a mock scheduler.
import std/[os, strutils, json, posix]
import omnitest/[capacity, common]

let root = paramStr(1)
let width = parseInt(paramStr(2))
let slots = trySlots(root, width)
if slots.len == 0:
  echo "queued"
  quit(75)
echo "admitted"
stdout.flushFile()
if paramCount() > 2 and paramStr(3) == "inherit":
  # Fork an owning child and let parent die, exactly the worker lifetime case.
  let child = posix.fork()
  if child == 0:
    sleep(1200)
    quit(0)
  for fd in slots: discard posix.close(fd)
  quit(0)
discard stdin.readLine()
releaseSlots(slots)
