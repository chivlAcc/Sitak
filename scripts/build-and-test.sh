#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

case "${1:-}" in
  ""|--tests-only) ;;
  *) echo "Usage: $0 [--tests-only]" >&2; exit 2 ;;
esac

cd "$ROOT"
echo "[1/3] Checking Bash syntax..."
bash -n src/sitak.sh tests/mock-siril.sh tests/run-regression.sh packaging/build-appimage.sh

echo "[2/3] Running regression tests..."
bash tests/run-regression.sh

if [[ "${1:-}" == "--tests-only" ]]; then
  echo "Tests passed. AppImage build skipped because --tests-only was selected."
  exit 0
fi

echo "[3/3] Building the Linux x86_64 AppImage..."
bash packaging/build-appimage.sh
[[ -s "$ROOT/Sitak-x86_64.AppImage" ]] || { echo "AppImage build did not produce Sitak-x86_64.AppImage" >&2; exit 1; }
(cd "$ROOT" && sha256sum Sitak-x86_64.AppImage > SHA256SUMS.txt)
echo "Build and tests passed. SHA-256 checksum saved in SHA256SUMS.txt."
