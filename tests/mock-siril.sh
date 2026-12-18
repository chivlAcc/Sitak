#!/usr/bin/env bash
set -Eeuo pipefail
work=''
script=''
while (($#)); do
  case "$1" in
    --directory) work="$2"; shift 2 ;;
    --script) script="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[[ -d "$work" && -f "$script" ]] || exit 64
printf '%s\n' "$script" >> "${SITAK_TEST_ENGINE_CALLS:?Set SITAK_TEST_ENGINE_CALLS}"
cat -- "$script" >> "${SITAK_TEST_SCRIPT_LOG:?Set SITAK_TEST_SCRIPT_LOG}"
printf '\n--- invocation boundary ---\n' >> "$SITAK_TEST_SCRIPT_LOG"
if [[ "${SITAK_TEST_FAIL:-0}" == 1 ]]; then
  echo 'mock Siril failure for diagnostics-retention test' >&2
  exit 9
fi
if grep -q 'register pp_light' "$script"; then
  mkdir -p "$work/process"
  printf 'registered test frame\n' > "$work/process/r_pp_light_00001.fit"
  printf 'mock registered sequence\n' > "$work/process/r_pp_light.seq"
fi
if grep -q 'stack r_pp_light' "$script"; then
  mkdir -p "$work/process"
  if grep -q '^setcompress 1' "$script"; then
    printf 'mock stacked data\n' > "$work/process/Sitak_master.fit.fz"
  else
    printf 'mock stacked data\n' > "$work/process/Sitak_master.fit"
  fi
fi
if grep -q 'savetif' "$script"; then
  printf 'mock TIFF data\n' > "$work/process/Sitak_export.tif"
fi
exit 0
