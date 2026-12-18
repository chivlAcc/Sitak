#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SITAK="$ROOT/src/sitak.sh"; MOCK="$ROOT/tests/mock-siril.sh"
chmod +x "$MOCK"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sitak-test.XXXXXX")"; trap 'rm -rf -- "$TMP"' EXIT
export SITAK_SIRIL_CLI="$MOCK" SITAK_TEST_ENGINE_CALLS="$TMP/calls" SITAK_TEST_SCRIPT_LOG="$TMP/scripts"
: > "$SITAK_TEST_ENGINE_CALLS"; : > "$SITAK_TEST_SCRIPT_LOG"
run() (cd "$TMP"; bash "$SITAK" "$@")
count() { wc -l < "$SITAK_TEST_ENGINE_CALLS"; }
has() { grep -Fq -- "$1" "$SITAK_TEST_SCRIPT_LOG"; }
ok() { "$@" || { echo "FAIL: $*" >&2; exit 1; }; }
mkdir -p "$TMP/frames/lights"; echo original > "$TMP/frames/lights/light.fit"
run "$TMP/frames" -o first.fit.fz >/dev/null; ok test -s "$TMP/first.fit.fz"; ok test "$(count)" -eq 1; ok has 'convert light'
rm "$TMP/first.fit.fz"; run "$TMP/frames" -o first.fit.fz >/dev/null; ok test -s "$TMP/first.fit.fz"; ok test "$(count)" -eq 1
run "$TMP/frames" --sigma 7 -o sigma.fit.fz >/dev/null; ok test -s "$TMP/sigma.fit.fz"; ok test "$(count)" -eq 2; ok has 'stack r_pp_light rej winsorized 7 7'
echo changed >> "$TMP/frames/lights/light.fit"; run "$TMP/frames" -o changed.fit.fz >/dev/null; ok test -s "$TMP/changed.fit.fz"; ok test "$(count)" -eq 3; ok has 'convert light'
run "$TMP/frames" --tiff-deflate -o out.tif >/dev/null; ok test -s "$TMP/out.tif"; ok test "$(count)" -eq 4
rm "$TMP/out.tif"; run "$TMP/frames" --tiff-deflate -o out.tif >/dev/null; ok test -s "$TMP/out.tif"; ok test "$(count)" -eq 5
key="$(printf %s "$TMP/frames" | sha256sum | cut -d' ' -f1)"; run --clear-cache "$TMP/frames" >/dev/null; ok test ! -e "$TMP/.sitak_work/cache/$key"; ok test -f "$TMP/frames/lights/light.fit"; ok test -s "$TMP/out.tif"
mkdir -p "$TMP/smart/lights"; echo source > "$TMP/smart/lights/light.fit"
run "$TMP/smart" --smart-cleanup -o smart.fit.fz >/dev/null; ok test -s "$TMP/smart.fit.fz"; ok test "$(count)" -eq 8
key="$(printf %s "$TMP/smart" | sha256sum | cut -d' ' -f1)"; link="$TMP/.sitak_work/cache/$key"; ok test -L "$link"; work="$(readlink -f "$link")"
ok test -s "$work/process/r_pp_light_00001.fit"; ok test -s "$work/process/r_pp_light.seq"; ok test -s "$work/process/Sitak_master.fit.fz"; ok test ! -e "$work/input_lights"
run "$TMP/smart" --smart-cleanup --sigma 4 -o smart-sigma.fit.fz >/dev/null; ok test -s "$TMP/smart-sigma.fit.fz"; ok test "$(count)" -eq 9; ok has 'stack r_pp_light rej winsorized 4 4'
json="$(run "$TMP/smart" --smart-cleanup --sigma 4 --json -o smart-json.fit.fz)"; printf %s "$json" | python3 -c 'import json,sys; x=json.load(sys.stdin); assert x["stage"]=="complete" and x["cache"]=="reused"'
before="$(count)"; json="$(run --clear-cache --json "$TMP/smart")"; printf %s "$json" | python3 -c 'import json,sys; x=json.load(sys.stdin); assert x["stage"]=="cache_cleared" and x["originals_changed"] is False'
ok test "$(count)" -eq "$before"; ok test -f "$TMP/smart/lights/light.fit"; ok test -s "$TMP/smart.fit.fz"; ok test ! -e "$work"; ok test ! -e "$link"
mkdir -p "$TMP/fail/lights"; echo source > "$TMP/fail/lights/light.fit"; set +e
SITAK_TEST_FAIL=1 run "$TMP/fail" --smart-cleanup -o fail.fit.fz >"$TMP/failure" 2>&1; rc=$?; set -e
ok test "$rc" -ne 0; failed="$(find "$TMP/.sitak_work" -mindepth 1 -maxdepth 1 -type d -name 'run-*' | head -n1)"; ok test -n "$failed"; ok test -d "$failed/input_lights"; ok test -f "$failed/siril.log"
run --clear-cache "$TMP/fail" >/dev/null; ok test ! -e "$failed"; ok test -f "$TMP/fail/lights/light.fit"
if command -v 7za >/dev/null; then mkdir -p "$TMP/archive/lights"; echo data > "$TMP/archive/lights/light.fit"; (cd "$TMP/archive" && 7za a -t7z "$TMP/input.7z" ./lights >/dev/null); run "$TMP/input.7z" --smart-cleanup -o archive.fit.fz >/dev/null; before="$(count)"; rm "$TMP/archive.fit.fz"; run "$TMP/input.7z" -o archive.fit.fz >/dev/null; ok test -s "$TMP/archive.fit.fz"; ok test "$(count)" -eq "$before"; ok test -s "$TMP/input.7z"; fi
echo 'PASS: Sitak regression tests.'
