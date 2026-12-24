## Two independent cooperative capacity pools in the same local state.
## Keep the old test slot filenames: old ordinary leases remain visible.
## Both grants are acquired atomically, never holding one while queued for
## the other. The actual command/owned child may inherit both sets of locks.
import std/[os, posix, json]
import ./common

const MaxWorkerSlots* = 64

type CapacityGrant* = object
  tests*, models*: seq[cint]

proc releaseSlots*(slots: seq[cint], confirmed = true) =
  for fd in slots:
    if confirmed: releaseLock(fd)
    else: discard posix.close(fd)

proc descriptors*(grant: CapacityGrant): seq[cint] =
  grant.tests & grant.models

proc releaseGrant*(grant: CapacityGrant; confirmed = true) =
  releaseSlots(grant.tests, confirmed)
  releaseSlots(grant.models, confirmed)

proc tryPool(root, prefix: string; width, cap: int): seq[cint] =
  if width == 0: return
  var free: seq[cint]
  try:
    # Count leases above a lowered cap, not just the first cap slot files.
    for index in 0..<MaxWorkerSlots:
      try: free.add acquireLock(root / "locks" / (prefix & $index & ".lock"))
      except LockBusyError: discard
    if MaxWorkerSlots - free.len + width <= cap:
      result = free[0..<width]
      free = free[width..^1]
  finally:
    releaseSlots(free)

proc resourceCapacity*(root, resource: string): int =
  if not validResourceName(resource):
    raise newException(OmniError,"Invalid named resource")
  result = getInt(loadConfig(root)["resource_limits"],resource)
  if result notin 1..MaxWorkerSlots:
    raise newException(OmniError,"Named resource is not configured")

proc tryResourceSlot*(root, resource: string): seq[cint] =
  if not validResourceName(resource):
    raise newException(OmniError,"Invalid named resource")
  let prefix = "resource-" & digest(resource)
  var gate: cint
  try: gate = acquireLock(root / "locks" / (prefix & ".lock"))
  except LockBusyError: return @[]
  defer: releaseLock(gate)
  tryPool(root,prefix & "-slot-",1,resourceCapacity(root,resource))

proc tryCapacity*(root: string; testWidth, modelWidth: int): CapacityGrant =
  if testWidth notin 1..MaxWorkerSlots or modelWidth notin 0..MaxWorkerSlots:
    raise newException(OmniError,"Invalid requested test/model parallelism")
  var gate: cint
  try: gate = acquireLock(root / "locks" / "capacity.lock")
  except LockBusyError: return
  defer: releaseLock(gate)
  let config = loadConfig(root)
  let testCap = getInt(config,"max_parallelism",MaxWorkerSlots)
  let modelCap = getInt(config,"max_model_parallelism",10)
  if testWidth > testCap:
    raise newException(OmniError,"Requested test parallelism exceeds max_parallelism")
  if modelWidth > modelCap:
    raise newException(OmniError,"Requested model parallelism exceeds max_model_parallelism")
  result.tests = tryPool(root,"capacity-slot-",testWidth,testCap)
  if result.tests.len == 0: return
  if modelWidth > 0:
    try:
      result.models = tryPool(root,"model-capacity-slot-",modelWidth,modelCap)
    except:
      releaseSlots(result.tests)
      raise
    if result.models.len == 0:
      releaseSlots(result.tests)
      result.tests.setLen(0)

proc trySlots*(root: string, width: int): seq[cint] =
  ## Compatibility for ordinary workers and the original lock probe.
  tryCapacity(root,width,0).tests

proc modelRecipe*(recipe: JsonNode): bool =
  ## New explicit declaration also supports a local model (no provider).
  ## Legacy recipes with a nonempty provider list used required_parallelism
  ## for model workers. No guessing from opaque parameters or project names.
  recipe.hasKey("required_model_parallelism") or
    (recipe.hasKey("providers") and recipe["providers"].kind == JArray and recipe["providers"].len > 0)

proc configuredModelWidth*(project: JsonNode): int =
  # Migration of existing operator configurations; new operators use the
  # separate model_parallelism key. Ordinary parallelism is unchanged.
  getInt(project,"model_parallelism",getInt(project,"parallelism",1))

proc recipeModelWidth*(project, recipe: JsonNode): int =
  if not modelRecipe(recipe): return 0
  if recipe.hasKey("required_model_parallelism"):
    return getInt(recipe,"required_model_parallelism")
  if recipe.hasKey("required_parallelism"):
    return getInt(recipe,"required_parallelism")
  configuredModelWidth(project)

proc frozenModelWidth*(project: JsonNode): int =
  # Only an approved plan can carry this frozen field. Older persisted runs
  # lack it and retain their original ordinary-worker contract on resume.
  let value = project{"card_inputs","approval","model_parallelism"}
  if value == nil: return 0
  if value.kind != JInt or value.getBiggestInt notin 1..MaxWorkerSlots:
    raise newException(OmniError,"Invalid frozen model parallelism")
  value.getInt

proc frozenTestWidth*(project: JsonNode): int =
  if frozenModelWidth(project)>0: 1
  else: getInt(project,"parallelism",1)
