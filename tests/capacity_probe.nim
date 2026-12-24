## Exercise real OS locks, not a mock scheduler.
import std/[os, strutils, json, posix]
import omnitest/[capacity, common, manifest, environment, campaign_protocol, projects]

let root = paramStr(1)
if paramStr(2) == "fixture-spec":
  # Local, entirely offline worker fixture. The real worker still checks
  # clean Git and the plan hash. Production approval is tested in plans.py.
  let path = paramStr(3)
  let output = paramStr(4)
  let specPath = paramStr(5)
  let name = paramStr(6)
  let modelWidth = parseInt(paramStr(7))
  let project = %*{"name":name,"path":path,"parallelism":10,
    "card_inputs":{"selected":[],"providers":[],"session":name,
      "approval":{"output":output,"source_sha":"","plan_sha256":canonicalPlanHash(output/"plan.json"),
                  "resumable":false,"model_parallelism":modelWidth}}}
  if paramCount() > 7 and paramStr(8) == "independent":
    project["card_inputs"]["approval"]["independent"] = %true
    project["card_inputs"]["approval"]["isolated_checkout"] = %path
  project["card_inputs"]["approval"]["source_sha"] = %currentSha(project)
  let manifest = loadManifest(path/".omnitest.json")
  let profile = profileName(project,manifest)
  let snapshot = snapshotEnvironment(root,project,manifest)
  let dir = parentDir(specPath)
  let spec = %*{"attempt_id":name,"project":project,"manifest":manifest,
    "unit":initialUnits(manifest)[0],"profile":profile,
    "profile_version":profileVersion(root,profile),
    "environment_fingerprint":environmentFingerprint(snapshot.env),
    "log_path":dir/"output.log","stop_path":dir/"stop.request"}
  writeJson(specPath,spec)
  writeJson(dir/"permit.json",%*{"allowed":true})
  quit(0)
let width = parseInt(paramStr(2))
let modelWidth = if paramCount()>2 and paramStr(3).startsWith("models="):
  parseInt(paramStr(3).split('=')[1]) else: 0
let grant = tryCapacity(root,width,modelWidth)
let slots = descriptors(grant)
if grant.tests.len == 0:
  echo "queued"
  quit(75)
echo "admitted"
stdout.flushFile()
if paramCount() > 2 and paramStr(paramCount()) == "inherit":
  # Fork an owning child and let parent die, exactly the worker lifetime case.
  let child = posix.fork()
  if child == 0:
    sleep(1200)
    quit(0)
  for fd in slots: discard posix.close(fd)
  quit(0)
discard stdin.readLine()
releaseGrant(grant)
