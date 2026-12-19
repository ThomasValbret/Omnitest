#!/usr/bin/env bash
# Bootstrap only: the installed command and test engine are compiled Nim.
set -euo pipefail

usage() {
  cat <<'USAGE'
Install Omnitest from this source checkout.

Usage: ./install.sh [options]

  --prefix PATH          Installation directory (default: this checkout)
  --work-root PATH       Directory to scan for project checkouts (default: parent of the installation)
  --bin-dir PATH         Command link directory (default: ~/.local/bin)
  --state PATH           State directory (default: OMNITEST_HOME or ~/.local/state/omnitest)
  --nim PATH             Nim compiler (default: NIM or nim from PATH)
  --results-repo URL     Override the configured central results repository
  --results-branch NAME  Override the results branch (fresh installation: results)
  --help                 Show this help

Cards default to the local results branch of this checkout. Manifest campaigns
default to https://github.com/ThomasValbret/Omnitest.git, branch results.
An existing results repository/branch is preserved unless explicitly overridden.
The selected work root replaces the configured scan roots. State, profiles and
registered projects are preserved. No service is installed and no tests are run.
Cards and native campaigns require tmux 3.2 or newer. Classic Nim/pytest/argv suites do not.
USAGE
}

fail() {
  printf 'Omnitest installation: %s\n' "$*" >&2
  exit 1
}

require_value() {
  if (( $# < 2 )) || [[ -z "$2" || "$2" == --* ]]; then
    fail "Option $1 needs a value. Use --help for usage."
  fi
}

initial_directory=$PWD
source_root=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
install_prefix=$source_root
work_root=
command_bin_dir=${HOME:?HOME must be set}/.local/bin
state_path=${OMNITEST_HOME:-"$HOME/.local/state/omnitest"}
state_explicit=false
nim_executable=${NIM:-nim}
results_repository=https://github.com/ThomasValbret/Omnitest.git
results_branch=results
results_repository_explicit=false
results_branch_explicit=false
build_temporary=
link_temporary=

while (( $# )); do
  case "$1" in
    --prefix) require_value "$@"; install_prefix=$2; shift 2 ;;
    --prefix=*) install_prefix=${1#*=}; shift ;;
    --work-root) require_value "$@"; work_root=$2; shift 2 ;;
    --work-root=*) work_root=${1#*=}; shift ;;
    --bin-dir) require_value "$@"; command_bin_dir=$2; shift 2 ;;
    --bin-dir=*) command_bin_dir=${1#*=}; shift ;;
    --state) require_value "$@"; state_path=$2; state_explicit=true; shift 2 ;;
    --state=*) state_path=${1#*=}; state_explicit=true; shift ;;
    --nim) require_value "$@"; nim_executable=$2; shift 2 ;;
    --nim=*) nim_executable=${1#*=}; shift ;;
    --results-repo) require_value "$@"; results_repository=$2; results_repository_explicit=true; shift 2 ;;
    --results-repo=*) results_repository=${1#*=}; results_repository_explicit=true; shift ;;
    --results-branch) require_value "$@"; results_branch=$2; results_branch_explicit=true; shift 2 ;;
    --results-branch=*) results_branch=${1#*=}; results_branch_explicit=true; shift ;;
    --help|-h) usage; exit 0 ;;
    *) fail "Unknown argument: $1. Use --help for usage." ;;
  esac
done

absolute_path() {
  local value=$1
  [[ -n "$value" ]] || fail 'Paths must not be empty.'
  case "$value" in
    '~') value=$HOME ;;
    '~/'*) value=$HOME/${value:2} ;;
  esac
  case "$value" in
    /*) printf '%s\n' "$value" ;;
    *) printf '%s/%s\n' "$initial_directory" "$value" ;;
  esac
}

install_prefix=$(absolute_path "$install_prefix")
work_root=$(absolute_path "${work_root:-$(dirname -- "$install_prefix")}")
command_bin_dir=$(absolute_path "$command_bin_dir")
state_path=$(absolute_path "$state_path")
[[ -n "$nim_executable" ]] || fail 'The Nim compiler must not be empty.'
[[ -n "$results_repository" ]] || fail 'The results repository must not be empty.'
[[ -n "$results_branch" ]] || fail 'The results branch must not be empty.'

[[ -f "$source_root/src/omnitest.nim" && -f "$source_root/config.nims" ]] ||
  fail 'Run the install.sh supplied with the Omnitest source checkout.'
if [[ "$nim_executable" == */* ]]; then
  nim_executable=$(absolute_path "$nim_executable")
else
  nim_executable=$(command -v -- "$nim_executable") ||
    fail 'Nim was not found. Install Nim or pass --nim /path/to/nim.'
  nim_executable=$(absolute_path "$nim_executable")
fi
[[ -f "$nim_executable" && -x "$nim_executable" ]] ||
  fail 'The selected Nim compiler is not an executable file.'
command -v git >/dev/null 2>&1 || fail 'Git is required.'

installed_binary=$install_prefix/bin/omnitest
command_path=$command_bin_dir/omnitest
for destination in "$installed_binary" "$command_path"; do
  [[ ! -d "$destination" ]] || fail "Refusing to replace a directory: $destination"
done

cleanup() {
  local exit_status=$?
  if [[ -n "$link_temporary" && -d "$link_temporary" ]]; then
    rm -rf -- "$link_temporary" || true
  fi
  if [[ -n "$build_temporary" && -d "$build_temporary" ]]; then
    rm -rf -- "$build_temporary" || true
  fi
  return "$exit_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p -- "$install_prefix/bin" "$command_bin_dir" "$work_root"
installed_bin_dir=$(cd -P -- "$install_prefix/bin" && pwd)
command_bin_dir=$(cd -P -- "$command_bin_dir" && pwd)
work_root=$(cd -P -- "$work_root" && pwd)
installed_binary=$installed_bin_dir/omnitest
command_path=$command_bin_dir/omnitest
build_temporary=$(mktemp -d -- "$installed_bin_dir/.omnitest-build.XXXXXXXX")

# In-place installations can move with their checkout. A separate prefix
# needs the original source path, even when update runs from another repo.
update_flags=("-d:OmnitestCompiler=$nim_executable")
if [[ "$installed_bin_dir" != "$source_root/bin" ]]; then
  update_flags+=("-d:OmnitestSource=$source_root")
fi
if [[ -e "$source_root/.git" ]] && revision=$(git -C "$source_root" rev-parse --verify HEAD 2>/dev/null); then
  git -C "$source_root" diff --quiet HEAD -- src config.nims || revision+=-dirty
  update_flags+=("-d:OmnitestRevision=$revision")
fi

printf 'Building Omnitest from %s\n' "$source_root"
(
  cd -- "$source_root"
  "$nim_executable" c -d:release --hints:off --path:src \
    "${update_flags[@]}" \
    "--nimcache:$build_temporary/nimcache" \
    "--out:$build_temporary/omnitest" src/omnitest.nim
)
chmod 755 -- "$build_temporary/omnitest"
"$build_temporary/omnitest" --version

# The replacement is on the destination filesystem. A running controller or
# worker retains its old executable inode while future commands use this build.
[[ ! -d "$installed_binary" ]] || fail "Refusing to replace a directory: $installed_binary"
mv -fT -- "$build_temporary/omnitest" "$installed_binary"

if [[ "$command_path" != "$installed_binary" ]]; then
  [[ ! -d "$command_path" ]] || fail "Refusing to replace a directory: $command_path"
  link_temporary=$(mktemp -d -- "$command_bin_dir/.omnitest-link.XXXXXXXX")
  ln -s -- "$installed_binary" "$link_temporary/omnitest"
  mv -fT -- "$link_temporary/omnitest" "$command_path"
fi

setup_arguments=(--state "$state_path" setup --root "$work_root" --installation "$(dirname -- "$installed_bin_dir")")
if [[ "$results_repository_explicit" == true || ! -f "$state_path/config.json" ]]; then
  setup_arguments+=(--results-repo "$results_repository")
  if [[ "$results_repository_explicit" == false ]]; then
    setup_arguments+=(--card-results "$source_root")
  fi
fi
if [[ "$results_branch_explicit" == true || ! -f "$state_path/config.json" ]]; then
  setup_arguments+=(--results-branch "$results_branch")
fi
"$installed_binary" "${setup_arguments[@]}"
printf '\nDiscovering projects in %s\n' "$work_root"
"$installed_binary" --state "$state_path" discover --offline

printf '\nInstalled executable: %s\nCommand: %s\nState: %s\n' \
  "$installed_binary" "$command_path" "$state_path"
case ":${PATH-}:" in
  *":$command_bin_dir:"*) ;;
  *) printf 'For this shell, add the command directory with:\n  export PATH=%q:"$PATH"\n' "$command_bin_dir" ;;
esac
if [[ "$state_explicit" == true ]]; then
  printf 'To use this selected state in later commands:\n  export OMNITEST_HOME=%q\n' "$state_path"
fi
printf 'Installation complete. Run cards with: omnitest run\n'
if ! command -v tmux >/dev/null 2>&1; then
  printf 'Card and native campaign prerequisite: install tmux 3.2 or newer before using a tmux campaign.\n'
fi
