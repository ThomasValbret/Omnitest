## Rely on normal Git/SSH configuration first. The fallback helper is scoped
## to github.com, and its command line never contains the credential.
import std/[os, strutils, strtabs, terminal, uri]

proc githubHttps*(url: string): bool =
  if not url.startsWith("https://"): return false
  let parsed = parseUri(url)
  parsed.hostname.toLowerAscii == "github.com" and parsed.port in ["", "443"]

proc isGithub*(url: string): bool =
  githubHttps(url) or url.startsWith("git@github.com:") or
    url.startsWith("ssh://git@github.com/")

proc localRemote*(url: string): bool =
  url.isAbsolute or url.startsWith("file:///") or url.startsWith("./") or url.startsWith("../")

proc addGithubHelper*(env: StringTableRef) =
  # Append to (do not overwrite) any helpers supplied by the caller.
  let hasToken = getEnv("GH_TOKEN").len > 0 or getEnv("GITHUB_TOKEN").len > 0
  if not hasToken and findExe("gh").len == 0: return
  var count = 0
  try: count = parseInt(env.getOrDefault("GIT_CONFIG_COUNT", "0"))
  except ValueError: return
  env["GIT_CONFIG_KEY_" & $count] = "credential.https://github.com.helper"
  env["GIT_CONFIG_VALUE_" & $count] = if hasToken:
      """!f() { if test "$1" = get; then printf 'username=x-access-token\npassword=%s\n' "${GH_TOKEN:-$GITHUB_TOKEN}"; fi; }; f"""
    else: "!gh auth git-credential"
  env["GIT_CONFIG_COUNT"] = $(count + 1)

proc authFailure*(output: string): bool =
  let lower = output.toLowerAscii
  for term in ["authentication failed", "could not read username", "could not read password",
      "repository not found", "invalid username", "403", "401", "permission to "]:
    if term in lower: return true

proc promptGithub*(url: string): bool =
  if not githubHttps(url) or not stdin.isatty: return false
  var token: string
  if readPasswordFromStdin("Accès GitHub refusé. Jeton HTTPS (Entrée pour annuler) : ", token) and
      token.strip.len > 0:
    putEnv("GH_TOKEN", token.strip)
    return true

proc githubError*(url: string): string =
  if githubHttps(url):
    "Vérifier l’adresse et les droits GitHub. Utiliser gh auth login, GH_TOKEN ou GITHUB_TOKEN."
  elif isGithub(url):
    "Vérifier la clé SSH GitHub et ssh-agent. Un jeton nécessite une URL HTTPS."
  else: "Vérifier le chemin et les droits du dépôt local."
