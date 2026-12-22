## Generic process capacity for all ordinary test/recipe workers sharing one
## Omnitest state directory. Leases are inherited by the actual command, just
## as the existing project execution lock is; a controller crash is not a
## release. This is a cooperative command-width contract, not a sandbox.
import std/[os, posix]
import ./common

const MaxWorkerSlots* = 64

proc releaseSlots*(slots: seq[cint], confirmed = true) =
  for fd in slots:
    if confirmed: releaseLock(fd)
    else: discard posix.close(fd)

proc trySlots*(root: string, width: int): seq[cint] =
  if width notin 1..MaxWorkerSlots:
    raise newException(OmniError, "Invalid requested test parallelism")
  var gate: cint
  try: gate = acquireLock(root / "locks" / "capacity.lock")
  except LockBusyError: return @[]
  defer: releaseLock(gate)
  let cap = getInt(loadConfig(root), "max_parallelism", MaxWorkerSlots)
  if width > cap:
    raise newException(OmniError, "Requested test parallelism exceeds max_parallelism")
  # Probe the entire fixed pool, including slots above a newly lowered cap.
  # Allocate atomically under one gate; no partial allocation/deadlock.
  var free: seq[cint]
  try:
    for index in 0..<MaxWorkerSlots:
      try:
        free.add acquireLock(root / "locks" / ("capacity-slot-" & $index & ".lock"))
      except LockBusyError: discard
    if MaxWorkerSlots - free.len + width <= cap:
      result = free[0..<width]
      free = free[width..^1]
  finally:
    releaseSlots(free)
