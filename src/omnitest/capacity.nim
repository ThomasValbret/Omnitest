## Generic process capacity for all ordinary test/recipe workers sharing one
## Omnitest state directory. Leases are inherited by the actual command, just
## as the existing project execution lock is; a controller crash is not a
## release. This is a cooperative command-width contract, not a sandbox.
import std/[os, posix, json]
import ./common

const MaxWorkerSlots* = 64

proc releaseSlots*(slots: seq[cint], confirmed = true) =
  for fd in slots:
    if confirmed: releaseLock(fd)
    else: discard posix.close(fd)

proc resourceCapacity*(root, resource: string): int =
  if not validResourceName(resource):
    raise newException(OmniError,"Invalid named resource")
  result = getInt(loadConfig(root)["resource_limits"],resource)
  if result notin 1..MaxWorkerSlots:
    raise newException(OmniError,"Named resource is not configured")

proc tryPool(root: string, width: int, resource = ""): seq[cint] =
  if width notin 1..MaxWorkerSlots:
    raise newException(OmniError, "Invalid requested test parallelism")
  if resource.len > 0 and not validResourceName(resource):
    raise newException(OmniError,"Invalid named resource")
  let prefix = if resource.len == 0: "capacity" else: "resource-" & digest(resource)
  var gate: cint
  try: gate = acquireLock(root / "locks" / (prefix & ".lock"))
  except LockBusyError: return @[]
  defer: releaseLock(gate)
  let cap = if resource.len == 0: getInt(loadConfig(root), "max_parallelism", MaxWorkerSlots)
    else: resourceCapacity(root,resource)
  if width > cap:
    raise newException(OmniError, "Requested test parallelism exceeds max_parallelism")
  # Probe the entire fixed pool, including slots above a newly lowered cap.
  # Allocate atomically under one gate; no partial allocation/deadlock.
  var free: seq[cint]
  try:
    for index in 0..<MaxWorkerSlots:
      try:
        free.add acquireLock(root / "locks" / (prefix & "-slot-" & $index & ".lock"))
      except LockBusyError: discard
    if MaxWorkerSlots - free.len + width <= cap:
      result = free[0..<width]
      free = free[width..^1]
  finally:
    releaseSlots(free)

proc trySlots*(root: string, width: int): seq[cint] =
  tryPool(root,width)

proc tryResourceSlot*(root, resource: string): seq[cint] =
  discard resourceCapacity(root,resource)
  tryPool(root,1,resource)
