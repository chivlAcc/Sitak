#!/usr/bin/env bash
set -Eeuo pipefail

# Sitak — astrophotography preprocessing using the Siril command-line engine.
# Copyright (C) 2026 chivl
# SPDX-License-Identifier: GPL-3.0-only
# This program comes with ABSOLUTELY NO WARRANTY. See LICENSE for details.
SITAK_VERSION="2.0.2"
EXIT_OK=0
EXIT_INPUT=1
EXIT_REGISTRATION=2
EXIT_IO=3
JSON=0
CLEAN_TEMP=0
SMART_CLEANUP=0
CLEAR_CACHE=0
NO_COMPRESS=0
TIFF_MODE=0
TIFF_DEFLATE=0
MOBILE_TIFF=0
BATCH=0
RECURSIVE=0
SIGMA="3.0"
SESSION_ARG=""
OUTPUT_ARG=""
OUTPUT_EXPLICIT=0

usage() {
  cat <<'EOF'
Sitak 2.0.2 — astrophotography preprocessing using Siril 1.4.5

Usage:
  sitak [session-folder|frames.7z] [-o output-file] [OPTIONS]
  sitak --batch [parent-folder] [-o output-file] [OPTIONS]

If no input is given, Sitak uses the current folder. If -o is omitted,
Sitak writes finalstacked.fit.fz in the current folder (or finalstacked.tif with
--tiff/--tiff-deflate, or finalstacked_mobile.tif with --mobile-tiff).
A session may contain lights/light, darks/dark, flats/flat, biases/bias,
or offsets folders. An unclassified collection of images is treated as lights.
A .7z archive may contain those folders or one unclassified lights collection.

Options:
  -o, --output FILE  Output path: .fit.fz, .fit/.fits, or .tif/.tiff
  --tiff             Use standard uncompressed 32-bit TIFF (default: ./finalstacked.tif)
  --tiff-deflate     Use 32-bit TIFF with lossless Deflate compression
  --mobile-tiff      Apply linked SDR auto-stretch; save 16-bit Deflate TIFF
  --batch            Process projects below the input folder, or current folder
  --recursive        With --batch, search nested folders for projects
  --sigma FLOAT      Final stack sigma threshold (default 3.0)
  --no-compress      Write uncompressed FITS; default name becomes .fits
  --clean-temp       Remove run intermediates after success
  --smart-cleanup    Remove disposable data as stages finish; keep reusable cache
  --clear-cache      Remove saved Sitak work for the given input; does not process it
  --json             Emit newline-delimited JSON status and stage events
  --version          Show Sitak version
  -h, --help         Show this help

In batch mode outputs go in the output folder, with each project name prefixed
(e.g. Orion_finalstacked.fit.fz). Original frames and archives are not changed.
EOF
}

json_quote() {
  local value="$1"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//$'\n'/\\n}
  value=${value//$'\r'/\\r}
  value=${value//$'\t'/\\t}
  printf '"%s"' "$value"
}
json_error() {
  local stage="$1" message="$2" code="$3"
  if (( JSON )); then
    printf '{"stage":'; json_quote "$stage"
    printf ',"message":'; json_quote "$message"
    printf ',"progress":1.0,"code":%d}\n' "$code"
  else
    printf 'Sitak: %s: %s\n' "$stage" "$message" >&2
  fi
}
fail() { json_error "$1" "$2" "$3"; exit "$3"; }

valid_sigma() {
  [[ "$1" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)([eE][+-]?[0-9]+)?$ ]] || return 1
  awk -v x="$1" 'BEGIN { exit !(x > 0 && x <= 20) }'
}

canonical_input_path() {
  if [[ -d "$1" ]]; then (cd "$1" && pwd -P)
  else realpath -m -- "$1"
  fi
}

input_fingerprint() {
  local input="$1" file rel hash temp_list temp_hashes final_hash failed=0
  if [[ -f "$input" && "${input,,}" == *.7z ]]; then
    sha256sum -- "$input" | awk '{print $1}'
    return
  fi
  temp_list="$(mktemp "$WORK_ROOT/fingerprint-list.XXXXXX")" || return 1
  temp_hashes="$(mktemp "$WORK_ROOT/fingerprint-hashes.XXXXXX")" || { rm -f -- "$temp_list"; return 1; }
  if ! LC_ALL=C find "$input" -path "$WORK_ROOT" -prune -o -type f \
    \( -iname '*.fit' -o -iname '*.fits' -o -iname '*.fts' \
    -o -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' \
    -o -iname '*.arw' -o -iname '*.raf' -o -iname '*.rw2' -o -iname '*.orf' \
    -o -iname '*.pef' -o -iname '*.srw' -o -iname '*.3fr' -o -iname '*.iiq' \
    -o -iname '*.kdc' -o -iname '*.dcr' -o -iname '*.mos' -o -iname '*.raw' \) \
    -print0 | sort -z > "$temp_list"; then
    rm -f -- "$temp_list" "$temp_hashes"
    return 1
  fi
  while IFS= read -r -d '' file; do
    is_sitak_output "$file" && continue
    rel="${file#"$input"/}"
    if ! hash="$(sha256sum -- "$file" | awk '{print $1}')"; then failed=1; break; fi
    if ! printf '%s\0%s\0' "$rel" "$hash" >> "$temp_hashes"; then failed=1; break; fi
  done < "$temp_list"
  if (( failed )); then rm -f -- "$temp_list" "$temp_hashes"; return 1; fi
  final_hash="$(sha256sum -- "$temp_hashes" | awk '{print $1}')" || { rm -f -- "$temp_list" "$temp_hashes"; return 1; }
  rm -f -- "$temp_list" "$temp_hashes"
  printf '%s' "$final_hash"
}

cache_value() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 1
  awk -F= -v key="$key" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$file"
}

write_cache_metadata() {
  local dir="$1" input_path="$2" fingerprint="$3" sigma="$4" compressed="$5"
  local temp="$dir/cache.meta.tmp.$$" path_b64
  path_b64="$(printf '%s' "$input_path" | base64 -w0)"
  {
    printf 'schema=1\nversion=%s\ninput_path_b64=%s\ninput_fingerprint=%s\n' \
      "$SITAK_VERSION" "$path_b64" "$fingerprint"
    printf 'sigma=%s\nstack_compressed=%s\nlights=%s\ndarks=%s\nflats=%s\nbiases=%s\n' \
      "$sigma" "$compressed" "$LIGHT_COUNT" "$DARK_COUNT" "$FLAT_COUNT" "$BIAS_COUNT"
  } > "$temp" || return 1
  mv -f -- "$temp" "$dir/cache.meta"
}

cache_path_for_input() {
  printf '%s' "$1" | sha256sum | awk '{print $1}'
}

has_registered_frames() {
  [[ -d "$1/process" ]] && find "$1/process" -maxdepth 1 -type f \
    \( -iname 'r_pp_light_*.fit' -o -iname 'r_pp_light_*.fits' -o -iname 'r_pp_light_*.fts' \) \
    -print -quit | grep -q .
}

cache_matches_input() {
  local dir="$1" input_path="$2" fingerprint="$3" path_b64
  path_b64="$(printf '%s' "$input_path" | base64 -w0)"
  [[ "$(cache_value "$dir/cache.meta" schema 2>/dev/null || true)" == 1 &&
     "$(cache_value "$dir/cache.meta" version 2>/dev/null || true)" == "$SITAK_VERSION" &&
     "$(cache_value "$dir/cache.meta" input_path_b64 2>/dev/null || true)" == "$path_b64" &&
     "$(cache_value "$dir/cache.meta" input_fingerprint 2>/dev/null || true)" == "$fingerprint" ]] || return 1
  has_registered_frames "$dir"
}

discard_older_workspaces() {
  local input_path="$1" keep_dir="$2" path_b64 dir
  path_b64="$(printf '%s' "$input_path" | base64 -w0)"
  shopt -s nullglob
  for dir in "$WORK_ROOT"/run-*; do
    [[ -d "$dir" && ! -L "$dir" && "$dir" != "$keep_dir" ]] || continue
    if [[ "$(cache_value "$dir/cache.meta" input_path_b64 2>/dev/null || true)" == "$path_b64" ]]; then
      rm -rf -- "$dir" || { shopt -u nullglob; return 1; }
    fi
  done
  shopt -u nullglob
}

clear_cache_for_input() {
  local input_path="$1" path_b64 key cache_link target dir
  path_b64="$(printf '%s' "$input_path" | base64 -w0)"
  key="$(cache_path_for_input "$input_path")"
  cache_link="$WORK_ROOT/cache/$key"
  mkdir -p "$WORK_ROOT/cache" || fail io "Cannot open Sitak's work folder: $WORK_ROOT" "$EXIT_IO"
  if [[ -L "$cache_link" ]]; then
    target="$(readlink -f -- "$cache_link" 2>/dev/null || true)"
    if [[ "$target" == "$WORK_ROOT"/run-* && "$(cache_value "$target/cache.meta" input_path_b64 2>/dev/null || true)" == "$path_b64" ]]; then
      rm -rf -- "$target" || fail io "Could not remove Sitak's saved work: $target" "$EXIT_IO"
    fi
    rm -f -- "$cache_link" || fail io "Could not remove Sitak's cache index" "$EXIT_IO"
  fi
  shopt -s nullglob
  for dir in "$WORK_ROOT"/run-*; do
    [[ -d "$dir" && ! -L "$dir" ]] || continue
    if [[ "$(cache_value "$dir/cache.meta" input_path_b64 2>/dev/null || true)" == "$path_b64" ]]; then
      rm -rf -- "$dir" || fail io "Could not remove Sitak's saved work: $dir" "$EXIT_IO"
    fi
  done
  shopt -u nullglob
  if (( JSON )); then
    printf '{"stage":"cache_cleared","input":'; json_quote "$input_path"
    printf ',"originals_changed":false,"code":0}\n'
  else
    printf 'Sitak: saved work cleared for %s. Original input and final outputs were not changed.\n' "$input_path"
  fi
}

is_image_name() {
  case "${1,,}" in
    *.fit|*.fits|*.fts|*.dng|*.cr2|*.cr3|*.nef|*.arw|*.raf|*.rw2|*.orf|*.pef|*.srw|*.3fr|*.iiq|*.kdc|*.dcr|*.mos|*.raw) return 0 ;;
    *) return 1 ;;
  esac
}

is_sitak_output() {
  local path="$1" base="${1##*/}" manifest
  manifest="$(dirname -- "$path")/.sitak_outputs"
  [[ -f "$manifest" ]] && grep -Fqx -- "$base" "$manifest"
}

folder_category() {
  local name="${1,,}"
  name="${name//[^a-z0-9]/}"
  case "$name" in
    light|lights|lightframe|lightframes|science|target) printf lights ;;
    dark|darks|darkframe|darkframes) printf darks ;;
    flat|flats|flatframe|flatframes) printf flats ;;
    bias|biases|biasframe|biasframes|offset|offsets) printf biases ;;
    *) return 1 ;;
  esac
}

# A path is a project if it directly contains image files or exposure folders.
is_project_dir() {
  local root="$1" child base
  [[ -d "$root" ]] || return 1
  while IFS= read -r -d '' child; do
    base="$(basename -- "$child")"
    if folder_category "$base" >/dev/null 2>&1; then return 0; fi
  done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
  while IFS= read -r -d '' child; do
    if is_image_name "$child" && ! is_sitak_output "$child"; then return 0; fi
  done < <(find "$root" -mindepth 1 -maxdepth 1 -type f -print0 2>/dev/null)
  return 1
}

valid_sigma_or_fail() {
  valid_sigma "$1" || fail input "--sigma must be a number greater than 0 and no more than 20" "$EXIT_INPUT"
}

process_one() (
  set -Eeuo pipefail
  local INPUT="$1" OUTPUT_REQUEST="$2" OUTPUT_COMPRESS=1 SESSION="" WORK_ROOT WORK EXTRACT_DIR LOG
  local INPUT_CANON INPUT_FINGERPRINT PROJECT_KEY CACHE_LINK CACHE_WORK CACHE_HIT=0
  local OUT_DIR_ARG OUT_BASE OUT_DIR OUTPUT OUTPUT_FORMAT SIRIL_CLI SCRIPT SIRIL_CONFIG
  local LIGHT_COUNT=0 DARK_COUNT=0 FLAT_COUNT=0 BIAS_COUNT=0 CFA=0
  local FRAME_COUNT=0 CALIBRATE ENGINE_RC RESULT STAGED CACHE_SIGMA CACHE_COMPRESS STAGE_SCRIPT

  OUT_DIR_ARG="$(dirname -- "$OUTPUT_REQUEST")"
  OUT_BASE="$(basename -- "$OUTPUT_REQUEST")"
  case "${OUT_BASE,,}" in
    *.fit.fz|*.fits.fz) OUTPUT_FORMAT=fits; OUTPUT_COMPRESS=1 ;;
    *.fit|*.fits) OUTPUT_FORMAT=fits; OUTPUT_COMPRESS=0 ;;
    *.tif|*.tiff) OUTPUT_FORMAT=tiff; OUTPUT_COMPRESS=1 ;;
    *) fail input "Output filename must end in .fit.fz, .fits.fz, .fit, .fits, .tif, or .tiff" "$EXIT_INPUT" ;;
  esac
  if (( TIFF_MODE )) && [[ "$OUTPUT_FORMAT" != tiff ]]; then
    fail input "--tiff/--tiff-deflate requires a .tif or .tiff output filename" "$EXIT_INPUT"
  fi
  if (( TIFF_DEFLATE )) && [[ "$OUTPUT_FORMAT" != tiff ]]; then
    fail input "--tiff-deflate can only be used with a .tif or .tiff output" "$EXIT_INPUT"
  fi
  if (( MOBILE_TIFF )) && [[ "$OUTPUT_FORMAT" != tiff ]]; then
    fail input "--mobile-tiff requires a .tif or .tiff output filename" "$EXIT_INPUT"
  fi
  if (( NO_COMPRESS )) && [[ "$OUTPUT_FORMAT" == tiff ]]; then
    fail input "TIFF is uncompressed by default; omit --no-compress or use --tiff-deflate" "$EXIT_INPUT"
  fi
  if (( NO_COMPRESS && OUTPUT_COMPRESS )); then
    fail input "--no-compress requires an output name ending in .fit or .fits" "$EXIT_INPUT"
  fi
  mkdir -p -- "$OUT_DIR_ARG" 2>/dev/null || fail io "Cannot create output directory: $OUT_DIR_ARG" "$EXIT_IO"
  OUT_DIR="$(cd "$OUT_DIR_ARG" && pwd -P)"
  OUTPUT="$OUT_DIR/$OUT_BASE"
  [[ ! -e "$OUTPUT" ]] || fail io "Output already exists; choose another name or move it first: $OUTPUT" "$EXIT_IO"

  WORK_ROOT="$(pwd -P)/.sitak_work"
  mkdir -p -- "$WORK_ROOT/cache" 2>/dev/null || fail io "Cannot create workspace in the current directory: $WORK_ROOT" "$EXIT_IO"
  [[ -d "$INPUT" || ( -f "$INPUT" && "${INPUT,,}" == *.7z ) ]] || fail input "Input must be a readable session folder or a .7z archive: $INPUT" "$EXIT_INPUT"
  INPUT_CANON="$(canonical_input_path "$INPUT")" || fail input "Cannot resolve input path: $INPUT" "$EXIT_INPUT"
  INPUT_FINGERPRINT="$(input_fingerprint "$INPUT_CANON")" || fail io "Could not fingerprint all supported input frames" "$EXIT_IO"
  PROJECT_KEY="$(cache_path_for_input "$INPUT_CANON")"
  CACHE_LINK="$WORK_ROOT/cache/$PROJECT_KEY"
  if [[ -L "$CACHE_LINK" ]]; then
    CACHE_WORK="$(readlink -f -- "$CACHE_LINK" 2>/dev/null || true)"
    if [[ "$CACHE_WORK" == "$WORK_ROOT"/run-* ]] && cache_matches_input "$CACHE_WORK" "$INPUT_CANON" "$INPUT_FINGERPRINT"; then
      WORK="$CACHE_WORK"
      CACHE_HIT=1
    fi
  fi
  if (( ! CACHE_HIT )); then
    WORK="$(mktemp -d "$WORK_ROOT/run-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")" || fail io "Cannot create a private Sitak workspace" "$EXIT_IO"
    chmod 700 "$WORK" || fail io "Cannot secure the Sitak workspace" "$EXIT_IO"
    mkdir -p "$WORK"/{input_lights,input_darks,input_flats,input_biases,process,masters}
    write_cache_metadata "$WORK" "$INPUT_CANON" "$INPUT_FINGERPRINT" "" "$OUTPUT_COMPRESS" || fail io "Could not record ownership of the Sitak workspace" "$EXIT_IO"
  fi
  LOG="$WORK/siril.log"
  trap 'printf "Sitak stopped. Work files were kept at: %s\\n" "$WORK" >&2; exit 130' INT TERM HUP

  if (( CACHE_HIT )); then
    SESSION="$INPUT_CANON"
  elif [[ -d "$INPUT" ]]; then
    SESSION="$INPUT_CANON"
  elif [[ -f "$INPUT" && "${INPUT,,}" == *.7z ]]; then
    command -v 7za >/dev/null 2>&1 || fail setup "The 7z extractor is missing from this Sitak package" "$EXIT_IO"
    EXTRACT_DIR="$WORK/archive-input"
    mkdir -p "$EXTRACT_DIR" || fail io "Cannot create archive extraction folder" "$EXIT_IO"
    local ARCHIVE_LIST="$WORK/archive-list.txt" ARCHIVE_BYTES AVAILABLE_BYTES
    if ! LC_ALL=C 7za l -slt -- "$INPUT" >"$ARCHIVE_LIST" 2>&1; then
      fail input "Could not read this .7z archive. Check that it is intact; password-protected archives are not supported." "$EXIT_INPUT"
    fi
    if grep -Eq '^Encrypted = \+' "$ARCHIVE_LIST"; then
      fail input "This .7z archive is encrypted. Password-protected archives are not supported." "$EXIT_INPUT"
    fi
    if awk '
      /^----------$/ { entries=1; next }
      entries && /^Path = / {
        path=substr($0,8)
        if (path ~ /^\// || path ~ /^[A-Za-z]:/) bad=1
        n=split(path,p,"/"); for(i=1;i<=n;i++) if(p[i]=="..") bad=1
      }
      END { exit !bad }
    ' "$ARCHIVE_LIST"; then
      fail input "This .7z archive contains an unsafe absolute or parent-traversal path; extraction was stopped." "$EXIT_INPUT"
    fi
    ARCHIVE_BYTES="$(awk -F' = ' '/^Size = [0-9]+$/ { total += $2 } END { printf "%.0f", total }' "$ARCHIVE_LIST")"
    AVAILABLE_BYTES="$(df -Pk "$EXTRACT_DIR" | awk 'NR==2 { printf "%.0f", $4 * 1024 }')"
    [[ "$ARCHIVE_BYTES" =~ ^[0-9]+$ && "$AVAILABLE_BYTES" =~ ^[0-9]+$ ]] || fail io "Could not check available disk space before extracting the archive" "$EXIT_IO"
    (( ARCHIVE_BYTES + 104857600 <= AVAILABLE_BYTES )) || fail io "Not enough free disk space to safely extract this archive. It needs about $(( (ARCHIVE_BYTES + 1073741823) / 1073741824 )) GiB; free up space or choose a disk with more room." "$EXIT_IO"
    if ! LC_ALL=C 7za t -bd -- "$INPUT" >"$WORK/archive-test.log" 2>&1; then
      fail input "The .7z archive failed its integrity test. Check the file or download it again." "$EXIT_INPUT"
    fi
    if ! LC_ALL=C 7za x -y -bd "-o$EXTRACT_DIR" -- "$INPUT" </dev/null >"$LOG" 2>&1; then
      if (( ! JSON )); then tail -n 15 "$LOG" >&2 || true; fi
      fail input "Could not extract this .7z archive. Check that it is intact and not password-protected; details are in $LOG" "$EXIT_INPUT"
    fi
    SESSION="$EXTRACT_DIR"
  else
    fail input "Input must be a readable session folder or a .7z archive: $INPUT" "$EXIT_INPUT"
  fi

  if [[ -n "${SITAK_SIRIL_CLI:-}" ]]; then
    SIRIL_CLI="$SITAK_SIRIL_CLI"
  else
    local SCRIPT_DIR PREFIX
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    PREFIX="$(cd "$SCRIPT_DIR/.." && pwd -P)"
    if [[ -x "$PREFIX/lib/sitak/siril-cli" ]]; then
      SIRIL_CLI="$PREFIX/lib/sitak/siril-cli"
    elif [[ -x "$PREFIX/.cache/siril-build/src/siril-cli" ]]; then
      SIRIL_CLI="$PREFIX/.cache/siril-build/src/siril-cli"
    elif command -v siril-cli >/dev/null 2>&1; then
      SIRIL_CLI="$(command -v siril-cli)"
    else
      fail setup "Siril 1.4.5 CLI engine not found. Use the Sitak AppImage or set SITAK_SIRIL_CLI to its location." "$EXIT_IO"
    fi
  fi
  [[ -x "$SIRIL_CLI" ]] || fail setup "Siril CLI is not executable: $SIRIL_CLI" "$EXIT_IO"

  if (( CACHE_HIT )); then
    LIGHT_COUNT="$(cache_value "$WORK/cache.meta" lights 2>/dev/null || printf 0)"
    DARK_COUNT="$(cache_value "$WORK/cache.meta" darks 2>/dev/null || printf 0)"
    FLAT_COUNT="$(cache_value "$WORK/cache.meta" flats 2>/dev/null || printf 0)"
    BIAS_COUNT="$(cache_value "$WORK/cache.meta" biases 2>/dev/null || printf 0)"
    CACHE_SIGMA="$(cache_value "$WORK/cache.meta" sigma 2>/dev/null || printf '')"
    CACHE_COMPRESS="$(cache_value "$WORK/cache.meta" stack_compressed 2>/dev/null || printf 0)"
    [[ "$LIGHT_COUNT" =~ ^[0-9]+$ && "$DARK_COUNT" =~ ^[0-9]+$ && "$FLAT_COUNT" =~ ^[0-9]+$ && "$BIAS_COUNT" =~ ^[0-9]+$ ]] || fail processing "Saved Sitak cache metadata is invalid; remove it with --clear-cache and retry" "$EXIT_IO"
    local same_sigma=0 same_compress=0 MASTER_NAME MASTER_PATH CACHE_SCRIPT CACHE_RC
    if [[ -n "$CACHE_SIGMA" ]] && awk -v a="$CACHE_SIGMA" -v b="$SIGMA" 'BEGIN { exit !(a+0 == b+0) }'; then same_sigma=1; fi
    [[ "$CACHE_COMPRESS" == "$OUTPUT_COMPRESS" ]] && same_compress=1
    SIRIL_CONFIG="$WORK/siril.ini"
    cat > "$SIRIL_CONFIG" <<'SIRIL_CONFIG'
[core]
extension=.fit
check_updates=false
[debayer]
use_bayer_header=true
interpolation=8
[gui_registration]
interpolation=4
clamping=true
SIRIL_CONFIG
    MASTER_NAME=Sitak_master.fit
    (( OUTPUT_COMPRESS )) && MASTER_NAME=Sitak_master.fit.fz
    MASTER_PATH="$WORK/process/$MASTER_NAME"
    if (( ! same_sigma || ! same_compress )) || [[ ! -s "$MASTER_PATH" ]]; then
      CACHE_SCRIPT="$WORK/cache-restack.ssf"
      rm -f -- "$WORK"/process/Sitak_master.fit "$WORK"/process/Sitak_master.fit.fz "$WORK"/process/Sitak_master.fits "$WORK"/process/Sitak_master.fits.fz
      {
        printf 'requires 1.4.5\nsetmem 0.75\n'
        if (( OUTPUT_COMPRESS )); then printf 'setcompress 1 -type=rice 16\n'; else printf 'setcompress 0\n'; fi
        printf 'cd process\nstack r_pp_light rej winsorized %s %s -norm=addscale -output_norm -rgb_equal -32b -out=Sitak_master\n' "$SIGMA" "$SIGMA"
        if [[ "$OUTPUT_FORMAT" == tiff ]]; then
          printf 'load %s\n' "$MASTER_NAME"
          if (( MOBILE_TIFF )); then printf 'autostretch -linked\nsavetif Sitak_export -deflate\n'
          elif (( TIFF_DEFLATE )); then printf 'savetif32 Sitak_export -deflate\n'
          else printf 'savetif32 Sitak_export\n'; fi
        fi
        printf 'close\n'
      } > "$CACHE_SCRIPT"
      set +e
      LC_ALL=C "$SIRIL_CLI" --directory "$WORK" --initfile "$SIRIL_CONFIG" --script "$CACHE_SCRIPT" 2>&1 | tee -a "$LOG" >&2
      CACHE_RC=${PIPESTATUS[0]}
      set -e
      (( CACHE_RC == 0 )) || fail processing "Siril could not reuse the aligned-frame cache to create the requested stack. Diagnostic log: $LOG" "$EXIT_IO"
      CACHE_SIGMA="$SIGMA"; CACHE_COMPRESS="$OUTPUT_COMPRESS"
      write_cache_metadata "$WORK" "$INPUT_CANON" "$INPUT_FINGERPRINT" "$CACHE_SIGMA" "$CACHE_COMPRESS" || fail io "Could not update saved cache metadata" "$EXIT_IO"
    elif [[ "$OUTPUT_FORMAT" == tiff ]]; then
      CACHE_SCRIPT="$WORK/cache-export.ssf"
      {
        printf 'requires 1.4.5\nsetmem 0.75\ncd process\nload %s\n' "$MASTER_NAME"
        if (( MOBILE_TIFF )); then printf 'autostretch -linked\nsavetif Sitak_export -deflate\n'
        elif (( TIFF_DEFLATE )); then printf 'savetif32 Sitak_export -deflate\n'
        else printf 'savetif32 Sitak_export\n'; fi
        printf 'close\n'
      } > "$CACHE_SCRIPT"
      set +e
      LC_ALL=C "$SIRIL_CLI" --directory "$WORK" --initfile "$SIRIL_CONFIG" --script "$CACHE_SCRIPT" 2>&1 | tee -a "$LOG" >&2
      CACHE_RC=${PIPESTATUS[0]}
      set -e
      (( CACHE_RC == 0 )) || fail processing "Siril could not regenerate the requested TIFF from the saved stack. Diagnostic log: $LOG" "$EXIT_IO"
    fi
    if [[ "$OUTPUT_FORMAT" == tiff ]]; then RESULT="$WORK/process/Sitak_export.tif"; else RESULT="$MASTER_PATH"; fi
    [[ -s "$RESULT" ]] || fail processing "The saved work could not produce the requested output. Diagnostic log: $LOG" "$EXIT_IO"
    STAGED="$OUT_DIR/.${OUT_BASE}.sitak-tmp-$$"
    cp -- "$RESULT" "$STAGED" || fail io "Could not copy the final image to $OUT_DIR" "$EXIT_IO"
    if ! mv --no-clobber -- "$STAGED" "$OUTPUT"; then rm -f -- "$STAGED"; fail io "Could not safely move the output into place: $OUTPUT" "$EXIT_IO"; fi
    [[ ! -e "$STAGED" ]] || { rm -f -- "$STAGED"; fail io "Output path already existed and was not overwritten" "$EXIT_IO"; }
    printf '%s\n' "$OUT_BASE" >> "$OUT_DIR/.sitak_outputs" 2>/dev/null || true
    if (( SMART_CLEANUP )); then
      rm -f -- "$WORK"/cache-restack.ssf "$WORK"/cache-export.ssf "$WORK"/siril.ini "$WORK/process/Sitak_export.tif"
      find "$WORK/process" -maxdepth 1 -type f \
        ! -name 'r_pp_light*' ! -iname 'Sitak_master.fit' ! -iname 'Sitak_master.fit.fz' \
        ! -iname 'Sitak_master.fits' ! -iname 'Sitak_master.fits.fz' -delete
    fi
    if (( CLEAN_TEMP )); then rm -f -- "$CACHE_LINK"; rm -rf -- "$WORK"; fi
    trap - INT TERM HUP
    if (( JSON )); then printf '{"stage":"complete","progress":1.0,"cache":"reused","output":'; json_quote "$OUTPUT"; printf ',"code":0}\n'
    else printf 'Sitak complete (reused saved work): %s\n' "$OUTPUT"; fi
    exit "$EXIT_OK"
  fi

  # Sort all supported frames, find their nearest named exposure folder, and
  # treat otherwise-unclassified images as lights (useful for lights-only sets).
  collect_frames() {
    local desired="$1" destination="$2" prefix="$3" required="$4"
    local -a files=()
    local file relative component category i=0 ext link
    while IFS= read -r -d '' file; do
      relative="${file#"$SESSION"/}"
      category=""
      IFS='/' read -r -a components <<< "$relative"
      for component in "${components[@]::${#components[@]}-1}"; do
        if category="$(folder_category "$component" 2>/dev/null)"; then :; else category=""; fi
      done
      [[ -n "$category" ]] || category=lights
      [[ "$category" == "$desired" ]] && ! is_sitak_output "$file" && files+=("$file")
    done < <(find "$SESSION" -path "$WORK_ROOT" -prune -o -type f \
      \( -iname '*.fit' -o -iname '*.fits' -o -iname '*.fts' \
      -o -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' \
      -o -iname '*.arw' -o -iname '*.raf' -o -iname '*.rw2' -o -iname '*.orf' \
      -o -iname '*.pef' -o -iname '*.srw' -o -iname '*.3fr' -o -iname '*.iiq' \
      -o -iname '*.kdc' -o -iname '*.dcr' -o -iname '*.mos' -o -iname '*.raw' \) \
      -print0 | sort -z)
    if (( ${#files[@]} == 0 )); then
      if (( required )); then fail input "No supported light images were found. Add lights/ or light/ folders, or put lights-only images in the session root." "$EXIT_INPUT"; fi
      FRAME_COUNT=0
      return 0
    fi
    for file in "${files[@]}"; do
      ((i+=1))
      ext="${file##*.}"
      printf -v link '%s/%s%05d.%s' "$destination" "$prefix" "$i" "$ext"
      ln -s -- "$file" "$link" || fail io "Cannot stage input image: $file" "$EXIT_IO"
    done
    FRAME_COUNT="${#files[@]}"
  }
  collect_frames lights "$WORK/input_lights" light 1; LIGHT_COUNT="$FRAME_COUNT"
  collect_frames darks "$WORK/input_darks" dark 0; DARK_COUNT="$FRAME_COUNT"
  collect_frames flats "$WORK/input_flats" flat 0; FLAT_COUNT="$FRAME_COUNT"
  collect_frames biases "$WORK/input_biases" bias 0; BIAS_COUNT="$FRAME_COUNT"
  (( LIGHT_COUNT > 0 )) || fail input "No usable light frames found" "$EXIT_INPUT"

  if find "$WORK/input_lights" -maxdepth 1 -type l \
    \( -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' \
    -o -iname '*.arw' -o -iname '*.raf' -o -iname '*.rw2' -o -iname '*.orf' \
    -o -iname '*.pef' -o -iname '*.srw' -o -iname '*.3fr' -o -iname '*.iiq' \
    -o -iname '*.kdc' -o -iname '*.dcr' -o -iname '*.mos' -o -iname '*.raw' \) \
    -print -quit | grep -q .; then CFA=1; fi
  if (( ! CFA )); then
    while IFS= read -r -d '' fits_path; do
      if head -c 65536 -- "$fits_path" | LC_ALL=C grep -aEiq '^BAYERPAT[[:space:]]*='; then CFA=1; break; fi
    done < <(find "$WORK/input_lights" -maxdepth 1 -type l \
      \( -iname '*.fit' -o -iname '*.fits' -o -iname '*.fts' \) -print0 | sort -z)
  fi

  SCRIPT="$WORK/sitak_pipeline.ssf"
  SIRIL_CONFIG="$WORK/siril.ini"
  cat > "$SIRIL_CONFIG" <<'SIRIL_CONFIG'
[core]
extension=.fit
check_updates=false
[debayer]
use_bayer_header=true
interpolation=8
[gui_registration]
interpolation=4
clamping=true
SIRIL_CONFIG
  {
    printf 'requires 1.4.5\nsetmem 0.75\n'
    if (( OUTPUT_COMPRESS )); then printf 'setcompress 1 -type=rice 16\n'; else printf 'setcompress 0\n'; fi
    if (( BIAS_COUNT > 0 )); then
      cat <<'SIRIL_BIAS'
cd input_biases
convert bias -out=../process
cd ../process
stack bias rej winsorized 3 3 -nonorm -out=../masters/master_bias
cd ..
SIRIL_BIAS
    fi
    if (( DARK_COUNT > 0 )); then
      cat <<'SIRIL_DARK'
cd input_darks
convert dark -out=../process
cd ../process
stack dark rej winsorized 3 3 -nonorm -out=../masters/master_dark
cd ..
SIRIL_DARK
    fi
    if (( FLAT_COUNT > 0 )); then
      cat <<'SIRIL_FLAT_CONVERT'
cd input_flats
convert flat -out=../process
cd ../process
SIRIL_FLAT_CONVERT
      if (( DARK_COUNT > 0 )); then
        printf 'calibrate flat -dark=../masters/master_dark -cc=dark\n'
      elif (( BIAS_COUNT > 0 )); then
        printf 'calibrate flat -bias=../masters/master_bias\n'
      fi
      cat <<'SIRIL_FLAT_STACK'
stack pp_flat rej winsorized 3 3 -norm=mul -out=../masters/master_flat
cd ..
SIRIL_FLAT_STACK
    fi
    cat <<'SIRIL_LIGHTS'
cd input_lights
convert light -out=../process
cd ../process
SIRIL_LIGHTS
    CALIBRATE='calibrate light'
    if (( DARK_COUNT > 0 )); then CALIBRATE+=" -dark=../masters/master_dark -cc=dark"; fi
    if (( BIAS_COUNT > 0 && DARK_COUNT == 0 )); then CALIBRATE+=" -bias=../masters/master_bias"; fi
    if (( FLAT_COUNT > 0 )); then CALIBRATE+=" -flat=../masters/master_flat"; fi
    if (( CFA )); then CALIBRATE+=" -cfa -equalize_cfa -debayer"; fi
    printf '%s\n' "$CALIBRATE"
    printf 'register pp_light\n'
    printf 'stack r_pp_light rej winsorized %s %s -norm=addscale -output_norm -rgb_equal -32b -out=Sitak_master\n' "$SIGMA" "$SIGMA"
    if [[ "$OUTPUT_FORMAT" == tiff ]]; then
      if (( OUTPUT_COMPRESS )); then printf 'load Sitak_master.fit.fz\n'; else printf 'load Sitak_master.fit\n'; fi
      if (( MOBILE_TIFF )); then
        # Linked Siril auto-stretch preserves channel balance. Save 16-bit,
        # losslessly Deflate-compressed TIFF for SDR phone editing/sharing.
        printf 'autostretch -linked\nsavetif Sitak_export -deflate\n'
      elif (( TIFF_DEFLATE )); then printf 'savetif32 Sitak_export -deflate\n'; else printf 'savetif32 Sitak_export\n'; fi
    fi
    printf 'close\n'
  } > "$SCRIPT"

  if (( JSON )); then
    printf '{"stage":"pipeline","progress":0.02,"lights":%s,"darks":%s,"flats":%s,"biases":%s,"output":' "$LIGHT_COUNT" "$DARK_COUNT" "$FLAT_COUNT" "$BIAS_COUNT"
    json_quote "$OUTPUT"
    printf '}\n'
    printf '{"stage":"siril","progress":0.05}\n'
  fi
  run_siril_script() {
    local script_path="$1"
    if (( JSON )); then
      set +e
      LC_ALL=C "$SIRIL_CLI" --directory "$WORK" --initfile "$SIRIL_CONFIG" --script "$script_path" 2>&1 | tee -a "$LOG" >/dev/null
      ENGINE_RC=${PIPESTATUS[0]}
      set -e
    else
      set +e
      LC_ALL=C "$SIRIL_CLI" --directory "$WORK" --initfile "$SIRIL_CONFIG" --script "$script_path" 2>&1 | tee -a "$LOG" >&2
      ENGINE_RC=${PIPESTATUS[0]}
      set -e
    fi
  }
  report_engine_failure() {
    (( ENGINE_RC == 0 )) && return 0
    if grep -Eiq 'registration.*(fail|error)|not enough stars|no stars|asterism' "$LOG"; then
      fail registration "Siril could not register the light frames. Check that they contain enough matching stars and have compatible fields of view. See $LOG" "$EXIT_REGISTRATION"
    elif grep -Eiq 'convert.*(fail|error)|unsupported.*format|could not open|no images|not found' "$LOG"; then
      fail input "Siril could not read or convert one or more input frames. Check formats and folder contents. See $LOG" "$EXIT_INPUT"
    else
      fail processing "Siril processing failed (engine exit code $ENGINE_RC). See $LOG" "$EXIT_IO"
    fi
  }

  if (( SMART_CLEANUP )); then
    # Stage 1 builds any calibration masters, converts and calibrates the lights.
    # The originals and extracted archive remain intact until this stage succeeds.
    STAGE_SCRIPT="$WORK/smart-stage1.ssf"
    {
      printf 'requires 1.4.5\nsetmem 0.75\n'
      if (( OUTPUT_COMPRESS )); then printf 'setcompress 1 -type=rice 16\n'; else printf 'setcompress 0\n'; fi
      if (( BIAS_COUNT > 0 )); then
        printf 'cd input_biases\nconvert bias -out=../process\ncd ../process\nstack bias rej winsorized 3 3 -nonorm -out=../masters/master_bias\ncd ..\n'
      fi
      if (( DARK_COUNT > 0 )); then
        printf 'cd input_darks\nconvert dark -out=../process\ncd ../process\nstack dark rej winsorized 3 3 -nonorm -out=../masters/master_dark\ncd ..\n'
      fi
      if (( FLAT_COUNT > 0 )); then
        printf 'cd input_flats\nconvert flat -out=../process\ncd ../process\n'
        if (( DARK_COUNT > 0 )); then printf 'calibrate flat -dark=../masters/master_dark -cc=dark\n'
        elif (( BIAS_COUNT > 0 )); then printf 'calibrate flat -bias=../masters/master_bias\n'; fi
        printf 'stack pp_flat rej winsorized 3 3 -norm=mul -out=../masters/master_flat\ncd ..\n'
      fi
      printf 'cd input_lights\nconvert light -out=../process\ncd ../process\n%s\nclose\n' "$CALIBRATE"
    } > "$STAGE_SCRIPT"
    if (( JSON )); then printf '{"stage":"smart_cleanup_calibrate","event":"started","progress":0.10}\n'; fi
    run_siril_script "$STAGE_SCRIPT"
    report_engine_failure

    # The calibrated light sequence and calibration work are now sufficient for
    # registration. The original folder/archive is never changed or deleted.
    rm -rf -- "$WORK/input_lights" "$WORK/input_darks" "$WORK/input_flats" "$WORK/input_biases" "$WORK/archive-input" "$WORK/masters"
    find "$WORK/process" -maxdepth 1 -type f ! -name 'pp_light*' -delete

    # Stage 2 registers the calibrated sequence. Keep it if this stage fails.
    STAGE_SCRIPT="$WORK/smart-stage2.ssf"
    printf 'requires 1.4.5\nsetmem 0.75\ncd process\nregister pp_light\nclose\n' > "$STAGE_SCRIPT"
    if (( JSON )); then printf '{"stage":"smart_cleanup_register","event":"started","progress":0.60}\n'; fi
    run_siril_script "$STAGE_SCRIPT"
    report_engine_failure
    has_registered_frames "$WORK" || fail processing "Siril did not create registered light frames; the workspace was kept for diagnosis: $WORK" "$EXIT_IO"

    # After successful registration, the unaligned calibrated copies are no
    # longer needed. Preserve registered frames and Siril sequence descriptors.
    find "$WORK/process" -maxdepth 1 -type f ! -name 'r_pp_light*' -delete
    write_cache_metadata "$WORK" "$INPUT_CANON" "$INPUT_FINGERPRINT" "" "$OUTPUT_COMPRESS" || fail io "Could not save the registered-frame cache metadata" "$EXIT_IO"
    discard_older_workspaces "$INPUT_CANON" "$WORK" || fail io "Could not safely remove an older Sitak cache for this input" "$EXIT_IO"
    ln -sfn -- "$WORK" "$CACHE_LINK" || fail io "Could not index the registered-frame cache" "$EXIT_IO"

    # Stage 3 integrates the registered frames and creates the requested export.
    STAGE_SCRIPT="$WORK/smart-stage3.ssf"
    {
      printf 'requires 1.4.5\nsetmem 0.75\n'
      if (( OUTPUT_COMPRESS )); then printf 'setcompress 1 -type=rice 16\n'; else printf 'setcompress 0\n'; fi
      printf 'cd process\nstack r_pp_light rej winsorized %s %s -norm=addscale -output_norm -rgb_equal -32b -out=Sitak_master\n' "$SIGMA" "$SIGMA"
      if [[ "$OUTPUT_FORMAT" == tiff ]]; then
        if (( OUTPUT_COMPRESS )); then printf 'load Sitak_master.fit.fz\n'; else printf 'load Sitak_master.fit\n'; fi
        if (( MOBILE_TIFF )); then printf 'autostretch -linked\nsavetif Sitak_export -deflate\n'
        elif (( TIFF_DEFLATE )); then printf 'savetif32 Sitak_export -deflate\n'
        else printf 'savetif32 Sitak_export\n'; fi
      fi
      printf 'close\n'
    } > "$STAGE_SCRIPT"
    if (( JSON )); then printf '{"stage":"smart_cleanup_stack","event":"started","progress":0.85}\n'; fi
    run_siril_script "$STAGE_SCRIPT"
  else
    if (( JSON )); then
      set +e
      LC_ALL=C "$SIRIL_CLI" --directory "$WORK" --initfile "$SIRIL_CONFIG" --script "$SCRIPT" 2>&1 | tee "$LOG" | awk -v master_stacks="$(( (BIAS_COUNT > 0) + (DARK_COUNT > 0) + (FLAT_COUNT > 0) ))" '
        function emit(stage, progress) { if (!seen[stage]++) { printf "{\"stage\":\"%s\",\"event\":\"started\",\"progress\":%.2f}\n", stage, progress; fflush() } }
        { line=tolower($0); if (line ~ /running command: convert/) emit("convert",0.10); if (line ~ /running command: calibrate/) emit("calibrate",0.30); if (line ~ /running command: register/) emit("register",0.60); if (line ~ /running command: stack/) { stack_commands++; if (stack_commands > master_stacks) emit("integrate",0.85) } }
      '
      ENGINE_RC=${PIPESTATUS[0]}
      set -e
    else
      set +e
      LC_ALL=C "$SIRIL_CLI" --directory "$WORK" --initfile "$SIRIL_CONFIG" --script "$SCRIPT" 2>&1 | tee "$LOG" >&2
      ENGINE_RC=${PIPESTATUS[0]}
      set -e
    fi
  fi
  report_engine_failure

  if (( ENGINE_RC != 0 )); then
    if grep -Eiq 'registration.*(fail|error)|not enough stars|no stars|asterism' "$LOG"; then
      fail registration "Siril could not register the light frames. Check that they contain enough matching stars and have compatible fields of view. See $LOG" "$EXIT_REGISTRATION"
    elif grep -Eiq 'convert.*(fail|error)|unsupported.*format|could not open|no images|not found' "$LOG"; then
      fail input "Siril could not read or convert one or more input frames. Check formats and folder contents. See $LOG" "$EXIT_INPUT"
    else
      fail processing "Siril processing failed (engine exit code $ENGINE_RC). See $LOG" "$EXIT_IO"
    fi
  fi

  if [[ "$OUTPUT_FORMAT" == tiff ]]; then
    RESULT="$WORK/process/Sitak_export.tif"
  elif (( OUTPUT_COMPRESS )); then RESULT="$WORK/process/Sitak_master.fit.fz"
  else RESULT="$WORK/process/Sitak_master.fit"; fi
  [[ -s "$RESULT" ]] || { if [[ "$OUTPUT_FORMAT" != tiff ]]; then if (( OUTPUT_COMPRESS )); then RESULT="$WORK/process/Sitak_master.fits.fz"; else RESULT="$WORK/process/Sitak_master.fits"; fi; fi; }
  [[ -s "$RESULT" ]] || fail processing "Siril finished without creating the expected final image. Keep the workspace for diagnosis: $WORK" "$EXIT_IO"
  STAGED="$OUT_DIR/.${OUT_BASE}.sitak-tmp-$$"
  cp -- "$RESULT" "$STAGED" || fail io "Could not copy the final image to $OUT_DIR" "$EXIT_IO"
  if ! mv --no-clobber -- "$STAGED" "$OUTPUT"; then rm -f -- "$STAGED"; fail io "Could not safely move the output into place: $OUTPUT" "$EXIT_IO"; fi
  [[ ! -e "$STAGED" ]] || { rm -f -- "$STAGED"; fail io "Output path already existed and was not overwritten" "$EXIT_IO"; }
  printf '%s\n' "$OUT_BASE" >> "$OUT_DIR/.sitak_outputs" 2>/dev/null || true
  write_cache_metadata "$WORK" "$INPUT_CANON" "$INPUT_FINGERPRINT" "$SIGMA" "$OUTPUT_COMPRESS" || fail io "Could not save cache metadata; the completed output is safe, but this run cannot be reused" "$EXIT_IO"
  if (( SMART_CLEANUP )); then
    discard_older_workspaces "$INPUT_CANON" "$WORK" || fail io "Could not safely remove older Sitak work for this input" "$EXIT_IO"
  fi
  ln -sfn -- "$WORK" "$CACHE_LINK" || fail io "Could not index saved work for reuse: $CACHE_LINK" "$EXIT_IO"
  if (( SMART_CLEANUP )); then
    rm -rf -- "$WORK/input_lights" "$WORK/input_darks" "$WORK/input_flats" "$WORK/input_biases" "$WORK/archive-input"
    find "$WORK/process" -maxdepth 1 -type f \
      ! -name 'r_pp_light*' \
      ! -iname 'Sitak_master.fit' ! -iname 'Sitak_master.fit.fz' ! -iname 'Sitak_master.fits' ! -iname 'Sitak_master.fits.fz' \
      -delete
    rm -f -- "$WORK"/sitak_pipeline.ssf "$WORK"/cache-restack.ssf "$WORK"/cache-export.ssf "$WORK"/smart-stage1.ssf "$WORK"/smart-stage2.ssf "$WORK"/smart-stage3.ssf "$WORK"/siril.ini "$WORK"/archive-list.txt "$WORK"/archive-test.log
  fi
  if (( CLEAN_TEMP )); then rm -f -- "$CACHE_LINK"; rm -rf -- "$WORK"; fi
  trap - INT TERM HUP
  if (( JSON )); then
    printf '{"stage":"complete","progress":1.0,"output":'; json_quote "$OUTPUT"
    printf ',"code":0}\n'
  else
    printf 'Sitak complete: %s\n' "$OUTPUT"
    printf 'Processed %s light(s), %s dark(s), %s flat(s), and %s bias frame(s).\n' "$LIGHT_COUNT" "$DARK_COUNT" "$FLAT_COUNT" "$BIAS_COUNT"
    if (( ! CLEAN_TEMP )); then
      printf 'Saved work for reuse: %s\n' "$WORK"
      if (( SMART_CLEANUP )); then printf 'Smart cleanup: disposable input and processing intermediates removed; aligned frames and the reusable final stack were kept.\n'; fi
    fi
  fi
  exit "$EXIT_OK"
)

is_archive() { [[ -f "$1" && "${1,,}" == *.7z ]]; }

run_batch() {
  local root="$1" output="$2" output_dir output_base input name safe candidate rc final_rc=0 count=0
  local -a candidates=()
  output_dir="$(dirname -- "$output")"
  output_base="$(basename -- "$output")"
  mkdir -p -- "$output_dir" || fail io "Cannot create batch output folder: $output_dir" "$EXIT_IO"

  discover() {
    local dir="$1" child base
    local -a nested_projects=()
    while IFS= read -r -d '' child; do
      base="$(basename -- "$child")"
      if folder_category "$base" >/dev/null 2>&1; then candidates+=("$dir"); return; fi
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
    while IFS= read -r -d '' child; do
      base="$(basename -- "$child")"
      [[ "$base" == .* || "$base" == .sitak_work ]] && continue
      if [[ -d "$child" ]]; then
        if is_project_dir "$child"; then nested_projects+=("$child")
        elif (( RECURSIVE )); then nested_projects+=("$child")
        fi
      elif is_archive "$child"; then candidates+=("$child")
      fi
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0 | sort -z)
    if (( ${#nested_projects[@]} > 0 )); then
      for child in "${nested_projects[@]}"; do
        if is_project_dir "$child"; then candidates+=("$child"); else discover "$child"; fi
      done
      return
    fi
    if is_project_dir "$dir"; then candidates+=("$dir"); return; fi
  }

  if is_archive "$root"; then candidates+=("$root")
  elif [[ -d "$root" ]]; then discover "$(cd "$root" && pwd -P)"
  else fail input "Batch input must be a folder or a .7z archive: $root" "$EXIT_INPUT"
  fi
  (( ${#candidates[@]} > 0 )) || fail input "No projects found. Put each project in its own folder (with lights/ and optional calibration folders), or use --recursive for nested folders." "$EXIT_INPUT"

  for candidate in "${candidates[@]}"; do
    name="$(basename -- "$candidate")"
    name="${name%.7z}"
    safe="${name//[^A-Za-z0-9._-]/_}"
    [[ -n "$safe" ]] || safe="project"
    final_output="$output_dir/${safe}_${output_base}"
    if (( JSON )); then printf '{"stage":"batch_project","event":"started","project":'; json_quote "$name"; printf '}\n'; fi
    set +e
    process_one "$candidate" "$final_output"
    rc=$?
    set -e
    ((count+=1))
    if (( rc != 0 )); then final_rc=$rc; fi
  done
  if (( JSON )); then printf '{"stage":"batch_complete","progress":1.0,"projects":%d,"code":%d}\n' "$count" "$final_rc"
  else printf 'Batch finished: %d project(s) processed; results are in %s\n' "$count" "$(cd "$output_dir" && pwd -P)"
  fi
  return "$final_rc"
}

while (($#)); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -V|--version) printf 'Sitak %s\n' "$SITAK_VERSION"; exit 0 ;;
    --json) JSON=1 ;;
    --clean-temp) CLEAN_TEMP=1 ;;
    --smart-cleanup) SMART_CLEANUP=1 ;;
    --clear-cache) CLEAR_CACHE=1 ;;
    --no-compress) NO_COMPRESS=1 ;;
    --tiff) TIFF_MODE=1 ;;
    --tiff-deflate) TIFF_MODE=1; TIFF_DEFLATE=1 ;;
    --mobile-tiff) MOBILE_TIFF=1 ;;
    --batch) BATCH=1 ;;
    --recursive) RECURSIVE=1 ;;
    --sigma)
      shift; (($#)) || fail input "--sigma needs a number between 0 and 20" "$EXIT_INPUT"
      valid_sigma "$1" || fail input "--sigma must be a number greater than 0 and no more than 20" "$EXIT_INPUT"
      SIGMA="$1" ;;
    -o|--output)
      shift; (($#)) || fail input "-o/--output requires a filename" "$EXIT_INPUT"
      [[ -z "$OUTPUT_ARG" ]] || fail input "Specify output only once" "$EXIT_INPUT"
      OUTPUT_ARG="$1"; OUTPUT_EXPLICIT=1 ;;
    --*) fail input "Unknown option: $1" "$EXIT_INPUT" ;;
    -*) fail input "Unknown option: $1" "$EXIT_INPUT" ;;
    *) [[ -z "$SESSION_ARG" ]] || fail input "Specify only one input folder or archive" "$EXIT_INPUT"; SESSION_ARG="$1" ;;
  esac
  shift
done
(( ! RECURSIVE || BATCH )) || fail input "--recursive must be used with --batch" "$EXIT_INPUT"
(( ! MOBILE_TIFF || (! TIFF_MODE && ! TIFF_DEFLATE) )) || fail input "--mobile-tiff cannot be combined with --tiff or --tiff-deflate; choose one TIFF output mode" "$EXIT_INPUT"
[[ -n "$SESSION_ARG" ]] || SESSION_ARG="$(pwd -P)"
if (( CLEAR_CACHE )); then
  if (( BATCH || OUTPUT_EXPLICIT || CLEAN_TEMP || SMART_CLEANUP || TIFF_MODE || TIFF_DEFLATE || MOBILE_TIFF || NO_COMPRESS )) || [[ "$SIGMA" != 3.0 ]]; then
    fail input "--clear-cache is a standalone no-processing command; use it with only an input path (and optionally --json)" "$EXIT_INPUT"
  fi
  WORK_ROOT="$(pwd -P)/.sitak_work"
  INPUT_CANON="$(canonical_input_path "$SESSION_ARG")" || fail input "Cannot resolve input path: $SESSION_ARG" "$EXIT_INPUT"
  clear_cache_for_input "$INPUT_CANON"
  exit "$EXIT_OK"
fi
if [[ -z "$OUTPUT_ARG" ]]; then
  if (( MOBILE_TIFF )); then OUTPUT_ARG="finalstacked_mobile.tif"
  elif (( TIFF_MODE )); then OUTPUT_ARG="finalstacked.tif"
  elif (( NO_COMPRESS )); then OUTPUT_ARG="finalstacked.fits"
  else OUTPUT_ARG="finalstacked.fit.fz"; fi
fi
case "${OUTPUT_ARG,,}" in *.tif|*.tiff) : ;; *) (( ! TIFF_MODE && ! MOBILE_TIFF )) || fail input "TIFF output options require a .tif or .tiff output filename" "$EXIT_INPUT" ;; esac
if (( NO_COMPRESS )) && [[ "${OUTPUT_ARG,,}" == *.fz ]]; then
  fail input "--no-compress requires an output name ending in .fit or .fits" "$EXIT_INPUT"
fi
if (( BATCH )); then
  run_batch "$SESSION_ARG" "$OUTPUT_ARG"
else
  process_one "$SESSION_ARG" "$OUTPUT_ARG"
fi
