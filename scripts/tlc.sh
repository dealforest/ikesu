#!/usr/bin/env bash
# Model-check the TLA+ specs under docs/formal with TLC.
#
# Each .cfg states its expected result in a comment line:
#   \* Expected: no error.
#   \* Expected: NoStableLockout is VIOLATED ...
# The script fails when TLC's result differs from that line, so a fix that
# removes a known violation must also update the .cfg. A VIOLATED line must
# name the property, and TLC must report that very property: a different
# invariant (TypeOK, say) breaking is a failure, not the expected bug.
# A passing configuration must explore more than one distinct state.
# A directory holding several specs names its spec with "\* Spec: X.tla".
# Configurations run in parallel (TLC_JOBS at a time, TLC_WORKERS each).
#
# Usage: scripts/tlc.sh [cfg ...]   (default: every docs/formal/**/*.cfg)
set -euo pipefail

# v1.7.4 is a final release. v1.8.0 is a prerelease tag whose jar is rebuilt
# in place (2026-12-13), so a pinned checksum for it breaks every uncached run.
TLA_VERSION=1.7.4
TLA_SHA256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
cache="${TLA_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ikesu-tla}"
jar="$cache/tla2tools-$TLA_VERSION.jar"
root="$(cd "$(dirname "$0")/.." && pwd)"

if [ ! -f "$jar" ]; then
  mkdir -p "$cache"
  curl -fsSL -o "$jar.tmp" "https://github.com/tlaplus/tlaplus/releases/download/v$TLA_VERSION/tla2tools.jar"
  mv "$jar.tmp" "$jar"
fi
if command -v sha256sum >/dev/null; then
  echo "$TLA_SHA256  $jar" | sha256sum -c --quiet -
else
  echo "$TLA_SHA256  $jar" | shasum -a 256 -c --quiet -
fi

if [ "$#" -eq 0 ]; then
  mapfile -t configs < <(find "$root/docs/formal" -name '*.cfg' | sort)
else
  configs=("$@")
fi

check_one() {
  local cfg=$1 dir named spec specs expect work start out secs states count violated got want_prop name matched
  dir="$(dirname "$cfg")"
  named="$(sed -n 's/^\\\* Spec: *\([A-Za-z0-9_]*\.tla\).*/\1/p' "$cfg" | head -1)"
  if [ -n "$named" ]; then
    spec="$dir/$named"
  else
    specs=("$dir"/*.tla)
    if [ "${#specs[@]}" -ne 1 ]; then
      echo "FAIL ${cfg#"$root"/}: ${#specs[@]} specs in $dir and no '\\* Spec:' line"
      return 1
    fi
    spec="${specs[0]}"
  fi
  expect="$(grep -m1 'Expected:' "$cfg" || true)"
  work="$(mktemp -d)"
  cp "$dir"/*.tla "$cfg" "$work/"
  start=$(date +%s)
  set +e
  mkdir "$work/tmp"
  # Each run gets its own java.io.tmpdir: TLC unpacks its standard modules
  # there, and parallel runs sharing one directory can read a half-written one.
  out="$(cd "$work" && java -XX:+UseParallelGC -Djava.io.tmpdir="$work/tmp" -cp "$jar" tlc2.TLC -workers "$workers" \
    -metadir "$work/states" -config "$(basename "$cfg")" "$(basename "$spec")" 2>&1)"
  set -e
  rm -rf "$work"
  secs=$(( $(date +%s) - start ))
  states="$(printf '%s\n' "$out" | grep -o '[0-9,]* distinct states found' | tail -1 || true)"
  count="$(printf '%s\n' "${states:-0}" | tr -dc '0-9')"
  violated="$(printf '%s\n' "$out" | sed -n 's/^\(Error: \)\{0,1\}Invariant \([A-Za-z0-9_]*\) is violated.*/\2/p' | head -1)"
  if printf '%s\n' "$out" | grep -q 'Model checking completed. No error has been found.'; then
    got="no error"
    if [ "${count:-0}" -le 1 ]; then
      got="vacuous (${states:-no states})"
    fi
  elif [ -n "$violated" ]; then
    got="$violated is VIOLATED"
  elif printf '%s\n' "$out" | grep -q 'Temporal properties were violated'; then
    got="temporal VIOLATED"
  else
    got="TLC failed"
  fi
  # Above, grep -q can quit before printf has written everything. With pipefail
  # that hides the match, so look again without a pipe before calling it failed.
  if [ "$got" = "TLC failed" ]; then
    if [[ "$out" == *'Model checking completed. No error has been found.'* ]]; then
      got="no error"
      if [ "${count:-0}" -le 1 ]; then
        got="vacuous (${states:-no states})"
      fi
    elif [[ "$out" == *'Temporal properties were violated'* ]]; then
      got="temporal VIOLATED"
    fi
  fi
  want_prop="$(printf '%s\n' "$expect" | sed -n 's/.*Expected: *\([A-Za-z0-9_]*\) is VIOLATED.*/\1/p')"
  name="${cfg#"$root"/}"
  matched=false
  if [ "$got" = "no error" ] && [[ "$expect" == *"no error"* ]]; then
    matched=true
  elif [ -n "$want_prop" ] && [ "$got" = "$want_prop is VIOLATED" ]; then
    matched=true
  elif [ -n "$want_prop" ] && [ "$got" = "temporal VIOLATED" ] && grep -Eq "^(PROPERTY|PROPERTIES)?[[:space:]]*$want_prop\b" "$cfg"; then
    matched=true
  fi
  if $matched; then
    echo "ok   $name: $got as expected (${states:-?}, ${secs}s)"
  else
    echo "FAIL $name: got '$got', cfg says '${expect:-nothing}'"
    printf '%s\n' "$out" | tail -40
    return 1
  fi
}

# Run the configurations side by side: each TLC gets a few workers, and
# results print in the original order once all finish.
cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
jobs_max="${TLC_JOBS:-$(( cpus > 3 ? cpus / 2 : 1 ))}"
workers="${TLC_WORKERS:-2}"
results="$(mktemp -d)"
trap 'rm -rf "$results"' EXIT
i=0
for cfg in "${configs[@]}"; do
  while [ "$(jobs -rp | wc -l)" -ge "$jobs_max" ]; do
    wait -n || true
  done
  ( if check_one "$cfg" >"$results/$i.log" 2>&1; then :; else echo fail >"$results/$i.failed"; fi ) &
  i=$((i + 1))
done
wait
status=0
for ((j = 0; j < i; j++)); do
  cat "$results/$j.log"
  if [ -f "$results/$j.failed" ]; then
    status=1
  fi
done
exit $status
