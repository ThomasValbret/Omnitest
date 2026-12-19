## Update only the checkout and executable. Never run setup or open campaign state.
import std/[json, os, strtabs, strutils, tempfiles]
import ./common, ./github, ./projects

const
  OmnitestSource {.strdefine.} = ""
  OmnitestCompiler {.strdefine.} = ""
  OmnitestRevision {.strdefine.} = ""
  NoHooks = @["-c", "core.hooksPath=/dev/null"]

proc currentBranch(source: string): string =
  let branch = git(@["symbolic-ref", "--quiet", "HEAD"], source)
  if branch.code != 0 or not branch.output.startsWith("refs/heads/"):
    raise newException(OmniError, "Sélectionnez une branche Git dans le dépôt Omnitest (HEAD détachée).")
  branch.output.strip["refs/heads/".len .. ^1]

proc fetchTarget(source, branch: string): string =
  # A local branch can track a branch with a different name on a fork.
  let key = "branch." & branch
  let upstream = git(@["config", "--get", key & ".remote"], source)
  let merge = git(@["config", "--get", key & ".merge"], source)
  let remote = if upstream.code == 1: "origin" else: upstream.output.strip
  let branchRef = if merge.code == 1: "refs/heads/" & branch else: merge.output.strip
  if upstream.code notin [0, 1] or merge.code notin [0, 1] or
      remote in ["", "."] or remote.startsWith("-") or not branchRef.startsWith("refs/heads/"):
    raise newException(OmniError, "Configurez une branche distante pour la branche actuelle d’Omnitest.")
  let tracking = "refs/remotes/" & remote & "/" & branchRef["refs/heads/".len .. ^1]
  if git(@["check-ref-format", tracking], source).code != 0:
    raise newException(OmniError, "Référence distante Omnitest non valide.")
  let url = git(@["remote", "get-url", remote], source)
  if url.code != 0:
    raise newException(OmniError, "Dépôt distant introuvable. Vérifiez le suivi de branche ou configurez origin.")
  validateRepositoryUrl(url.output.strip)
  let args = NoHooks & @["fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head",
    "--refmap=", "--", remote, branchRef & ":" & tracking]
  var response = git(args, source, 600)
  if response.code != 0 and authFailure(response.output) and promptGithub(url.output.strip):
    response = git(args, source, 600)
  if response.code != 0:
    let hint = if isGithub(url.output.strip): githubError(url.output.strip)
      else: "Vérifiez la branche distante et les droits d’accès au dépôt."
    raise newException(OmniError, "Récupération de la mise à jour impossible. " & hint)
  result = gitChecked(@["rev-parse", "--verify", tracking & "^{commit}"], source)
  if result.len notin [40, 64] or result.find(AllChars - HexDigits) != -1:
    raise newException(OmniError, "Impossible d’identifier la révision distante d’Omnitest.")

proc requireClean(source, gitDir: string) =
  for marker in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply", "rebase-merge"]:
    if fileExists(gitDir / marker) or dirExists(gitDir / marker):
      raise newException(OmniError, "Terminez l’opération Git en cours dans le dépôt Omnitest.")
  if gitChecked(@["status", "--porcelain", "--untracked-files=no"], source).len > 0:
    raise newException(OmniError, "Modifications locales dans Omnitest. Enregistrez-les ou mettez-les de côté avant la mise à jour.")

proc build(source, target, temp, candidate: string): string =
  let saved = if fileExists(OmnitestCompiler): OmnitestCompiler else: "nim"
  let executable = findExe(getEnv("NIM", saved), followSymlinks = false)
  if executable.len == 0:
    raise newException(OmniError, "Nim introuvable. Indiquez son chemin avec la variable NIM.")
  let compiler = absolutePath(executable)

  # Export the pinned commit using a private index, leaving HEAD and the real
  # Git index alone until both compilation and the executable check succeed.
  let tree = temp / "source"
  createDir(tree)
  let env = gitEnvironment()
  env["GIT_INDEX_FILE"] = temp / "index"
  discard checkedCmd(@["git"] & NoHooks & @["read-tree", target], source, env)
  discard checkedCmd(@["git"] & NoHooks & @["checkout-index", "--all", "--prefix=" & tree & "/"], source, env)
  if not fileExists(tree / "src/omnitest.nim") or not fileExists(tree / "config.nims"):
    raise newException(OmniError, "La branche distante ne contient pas les sources d’Omnitest.")
  var args = @[compiler, "c", "-d:release", "--hints:off", "--path:src",
    "-d:OmnitestRevision=" & target, "-d:OmnitestCompiler=" & compiler]
  if OmnitestSource.len > 0: args.add "-d:OmnitestSource=" & OmnitestSource
  args.add @["--nimcache:" & (temp / "nimcache"), "--out:" & candidate, "src/omnitest.nim"]
  let compiled = runCmd(args, tree, timeoutSec = 600)
  if compiled.code != 0 or not fileExists(candidate) or symlinkExists(candidate):
    raise newException(OmniError, "Compilation Nim échouée (code " & $compiled.code &
      "). Vérifiez Nim et le compilateur C. L’exécutable actuel est conservé.")
  setFilePermissions(candidate, getFilePermissions(getAppFilename()))
  let probe = runCmd(@[candidate, "--version"], tree, timeoutSec = 15)
  if probe.code != 0 or not probe.output.startsWith("omnitest "):
    raise newException(OmniError, "Le nouvel exécutable a échoué au contrôle --version. Version actuelle conservée.")
  probe.output.strip

proc sourceRoot*(): string =
  if OmnitestSource.len > 0: OmnitestSource else: installationRoot()

proc updateOmnitest*(checkOnly, asJson: bool) =
  let source = sourceRoot()
  if not fileExists(source / "src/omnitest.nim") or
      not (fileExists(source / ".git") or dirExists(source / ".git")):
    raise newException(OmniError, "Dépôt Git source d’Omnitest introuvable dans " & source & ". Restaurez le clone d’origine.")
  let gitDir = gitChecked(@["rev-parse", "--absolute-git-dir"], source)
  let lock = acquireLock(gitDir / "omnitest" / "update.lock")
  defer: releaseLock(lock)
  let branch = currentBranch(source)
  let head = gitChecked(@["rev-parse", "--verify", "HEAD"], source)
  if not checkOnly: requireClean(source, gitDir)
  let target = fetchTarget(source, branch)
  if head != target and git(@["merge-base", "--is-ancestor", head, target], source).code != 0:
    raise newException(OmniError, "Avance rapide impossible. Vérifiez les commits locaux et l’historique de la branche Omnitest.")

  var status = "up_to_date"
  var version = "omnitest " & OmnitestVersion
  var message = "Omnitest est déjà à jour."
  if head != target or (OmnitestRevision.len > 0 and OmnitestRevision != target):
    if checkOnly:
      status = "available"
      message = "Mise à jour disponible. Lancez omnitest update."
    else:
      let binary = getAppFilename()
      let temp = createTempDir(".omnitest-update-", "", parentDir(binary))
      defer: removeDir(temp)
      let candidate = temp / "omnitest"
      if not asJson: echo "Compilation d’Omnitest pour " & target[0 .. 11] & "…"
      version = build(source, target, temp, candidate)
      requireClean(source, gitDir)
      if branch != currentBranch(source) or head != gitChecked(@["rev-parse", "--verify", "HEAD"], source):
        raise newException(OmniError, "La branche Omnitest a changé pendant la compilation. Relancez la mise à jour.")
      if head != target and git(NoHooks & @["merge", "--ff-only", "--no-edit",
          "--no-squash", "--no-autostash", "--no-overwrite-ignore", target], source).code != 0:
        raise newException(OmniError, "Avance rapide refusée. Vérifiez les conflits avec les fichiers locaux. Exécutable conservé.")
      try: moveFile(candidate, binary)
      except OSError:
        raise newException(OmniError, "Impossible de remplacer l’exécutable. Vérifiez les droits sur le dossier bin puis relancez omnitest update.")
      status = "updated"
      message = "Mise à jour terminée (" & version & ")."
  if asJson:
    echo $(%*{"status": status, "branch": branch, "previous": head,
      "target": target, "version": version})
  else:
    echo message & " [" & branch & " " & target[0 .. 11] & "]"
