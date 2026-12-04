#!/usr/bin/env bash
# Model-check the TLA+ specs under docs/formal with TLC.
#
# Each .cfg states its expected result in a comment line:
#   \* Expected: no error.
#   \* Expected: NoStableLockout is VIOLATED ...
# The script fails when TLC's result differs from that line, so a fix that
# removes a known violation must also update the .cfg.
#
# Usage: scripts/tlc.sh [cfg ...]   (default: every docs/formal/**/*.cfg)
set -euo pipefail

TLA_VERSION=1.8.0
TLA_SHA256=05d7411488abe0abaa2a9f6c8cbb2a1cfa5003e25775b3b8e4c80999bb32f63e
cache="${TLA_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ikesu-tla}"
jar="$cache/tla2tools-$TLA_VERSION.jar"
root="$(cd "$(dirname "$0")/.." && pwd)"

if [ ! -f "$jar" ]; then
  mkdir -p "$cache"
  curl -fsSL -o "$jar.tmp" "https://github.com/tlaplus/tlaplus/releases/download/v$TLA_VERSION/tla2tools.jar"
  mv "$jar.tmp" "$jar"
fi
echo "$TLA_SHA256  $jar" | sha256sum -c --quiet -

if [ "$#" -eq 0 ]; then
  mapfile -t configs < <(find "$root/docs/formal" -name '*.cfg' | sort)
else
  configs=("$@")
fi

status=0
for cfg in "${configs[@]}"; do
  dir="$(dirname "$cfg")"
  spec="$(find "$dir" -maxdepth 1 -name '*.tla' | head -1)"
  expect="$(grep -m1 'Expected:' "$cfg" || true)"
  work="$(mktemp -d)"
  cp "$spec" "$cfg" "$work/"
  start=$(date +%s)
  set +e
  out="$(cd "$work" && java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -noGenerateSpecTE \
    -metadir "$work/states" -config "$(basename "$cfg")" "$(basename "$spec")" 2>&1)"
  set -e
  rm -rf "$work"
  secs=$(( $(date +%s) - start ))
  states="$(printf '%s\n' "$out" | grep -o '[0-9,]* distinct states found' | tail -1 || true)"
  if printf '%s\n' "$out" | grep -q 'Model checking completed. No error has been found.'; then
    got="no error"
  elif printf '%s\n' "$out" | grep -q 'is violated'; then
    got="VIOLATED"
  else
    got="TLC failed"
  fi
  name="${cfg#"$root"/}"
  if [ "$got" = "no error" ] && [[ "$expect" == *"no error"* ]] || { [ "$got" = "VIOLATED" ] && [[ "$expect" == *VIOLATED* ]]; }; then
    echo "ok   $name: $got as expected (${states:-?}, ${secs}s)"
  else
    echo "FAIL $name: got '$got', cfg says '${expect:-nothing}'"
    printf '%s\n' "$out" | tail -40
    status=1
  fi
done
exit $status
