#!/usr/bin/env bash
# Exact stable compiler from the official Nim release build.
set -euo pipefail
test -n "$RUNNER_TEMP"
test -n "$GITHUB_PATH"
case "$1" in
  x64) expected="amd64"; digest="0ee5b16e81852a956d4fddb4aa44b5958c645c992132fa43be45f489573ee325"; test "$(uname -m)" = x86_64 ;;
  arm64) expected="arm64"; digest="58e86d84e679d003ec04320b2411cd10aefd942132f9eaf6c583012b22be3595"; test "$(uname -m)" = aarch64 ;;
  *) exit 2 ;;
esac
release="2026-11-13-version-2-4-b27dcb4f70883978e984e427cc24b64eeb7c875f"
asset="nim-2.4.2-linux_$1.tar.xz"
dest="$(mktemp -d "$RUNNER_TEMP/nim-toolchain.XXXXXXXX")"
cd "$dest"
curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 120 \
  "https://github.com/nim-lang/nightlies/releases/download/$release/$asset" -o "$asset"
echo "$digest  $asset" | sha256sum --check --strict -
tar -xJf "$asset" --strip-components=1 nim-2.4.2
"$dest/bin/nim" --version | tee version.txt
grep -Fq "Nim Compiler Version 2.4.2 [Linux: $expected]" version.txt
grep -Fq 'git hash: b27dcb4f70883978e984e427cc24b64eeb7c875f' version.txt
echo "$dest/bin" >> "$GITHUB_PATH"
