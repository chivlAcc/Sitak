# Sitak 2.0.2 — Safe Work Reuse and Optional Smart Cleanup

Sitak 2.0.2 helps users with limited disk space while preserving the familiar behavior: **Sitak keeps its work files by default**. When the same input is processed again, Sitak checks the input contents and can reuse matching registered frames rather than repeating the time-consuming preprocessing stages.

## What's new

- **Optional staged smart cleanup:** `--smart-cleanup` removes disposable staged copies as soon as calibration and registration no longer need them, while retaining registered frames and the stack that Sitak needs for reuse. It is off by default. If a later stage fails, the remaining workspace and logs are kept; the original frames and archive are never removed.
- **Safe cache matching:** Sitak identifies work by the canonical input path and a fingerprint of the supported image contents (or the `.7z` archive checksum), not by project name alone. Changing input files invalidates the old cache.
- **Sigma-only restacking:** When a matching cache exists, changing `--sigma` restacks the registered frames without repeating conversion, calibration, and registration.
- **Missing-output recovery:** If a final FITS or TIFF output is missing, Sitak can recreate it from retained work when the necessary stack data is present.
- **Clear cache without processing:** `--clear-cache INPUT` removes Sitak-managed saved work for that input and exits. It does not process the input or remove originals or final outputs.
- **Build and regression-test script:** `scripts/build-and-test.sh` checks shell syntax and runs repeatable cache and cleanup regression tests before building the AppImage. Use `--tests-only` when the AppImage build tools are not installed.

## Examples

```bash
# Default: retain the work directory and cache
./Sitak-x86_64.AppImage my-session

# Opt in to smart cleanup; preserve the reusable aligned frames and stack
./Sitak-x86_64.AppImage my-session --smart-cleanup

# Smart cleanup plus a mobile-friendly TIFF
./Sitak-x86_64.AppImage my-session --smart-cleanup --mobile-tiff

# Reuse registered frames and change only the final stack sigma
./Sitak-x86_64.AppImage my-session --sigma 7 -o finalstacked_sigma7.fit.fz

# Delete saved Sitak work for the input without starting processing
./Sitak-x86_64.AppImage --clear-cache my-session
```

`--clean-temp` continues to remove the entire run workspace after success. It therefore leaves no cache for a later reuse. Original image files, source archives, and final outputs are not removed by either cleanup option.

## Testing and build

Run Bash syntax checks and the regression suite with:

```bash
bash scripts/build-and-test.sh --tests-only
```

Run the same checks and build the Linux x86_64 AppImage with:

```bash
bash scripts/build-and-test.sh
```

The regression suite uses a mock Siril engine and does not replace testing with real astrophotography frames. The AppImage build requires the packages listed in the README and an internet connection when the pinned Siril build dependencies are not already available.

## Downloads

- **Linux x86_64 AppImage:** `Sitak-x86_64.AppImage`
- **Source code:** `Sitak-2.0.2-Source.zip`
- **SHA-256 checksums:** `SHA256SUMS.txt`

Sitak is an independent project and is not an official Siril release or endorsed by the Siril project. Sitak's own source is declared under GPL-3.0-only. Siril and bundled components retain their own copyright notices and license terms. See the included license, README, corresponding-source archive, and dependency notice before redistributing the AppImage.

**Sitak author:** chivl.
**Siril credit:** originally written by Francois Meyer; current maintainers listed by Siril are Vincent Hourdin, Cyril Richard, and Cecile Melis. Siril's other contributors are credited in the upstream `AUTHORS` file.
