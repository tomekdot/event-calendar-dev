# Changelog

All notable changes to this project are documented in this file.

## 1.3.1 - 2026-12-29

Fixes the packaged plugin: the 1.3.0 `.op` from the release page failed to compile and its sound file lost its folder, even though the same sources loaded fine from a local plugin folder.

### Fixed

- Removed the debug-only "Run Helpers Tests" setting and its one-shot trigger from the release sources. They called `RunHelpersTests()`, which exists only in `tests/TestHelpers.as`, so a packaged plugin failed with `No matching symbol 'RunHelpersTests'` while a local folder that also contained `tests/` loaded fine.
- `tools/build-op.ps1` now preserves the repository layout inside the `.op`: `info.toml` stays at the archive root, scripts stay under `src/`, and the notification sound stays at `assets/sounds/moon-notification.wav`. The previous `Compress-Archive` call flattened every script to the root and dropped the `assets/sounds/` path the plugin asks for.
- `tools/verify-release.ps1` now rejects flattened archives, backslash entry names, test files and missing source or sound entries.

### Build

- CI packages release artifacts without `tests/`.

## 1.3.0 - 2026-12-16

Switching months is now instant for anything already seen, the grid never shows phases that are corrected a second later, and the offline fallback is computed with a real astronomical algorithm instead of a constant lunar cycle. Old approximate caches are discarded automatically.

### Changed

- Month and year switching serves cached data first, so revisiting a month is instant and never flashes an empty grid.
- While a month has no cache, the grid stays empty during sync instead of painting approximate phases that were corrected a second later.
- `Loading events...` only appears when a fetch takes longer than 5 seconds.
- The About window reads the version from the plugin metadata instead of a hardcoded string.

### Fixed

- The local fallback phase table used a constant 29.53-day cycle and could be off by hours, sometimes a whole day. It now uses Jean Meeus' phase algorithm (Astronomical Algorithms, chapter 49) with the per-phase corrections and planetary perturbations; verified against the authoritative December 2026 phases to the minute.
- File caches are version 3 now: caches written by the old approximation are rejected and rebuilt.

## 1.0.0 - 2025-09-11

First public release of the moon-phase calendar for ManiaPlanet 4 / Openplanet.

### Added

- Initial public release.

---

## 1.1.0 - 2026-02-22

Interface polish and more resilient moon-phase data fetching.

### Changed

- Standardised button sizing and unified navigation/day button heights for consistent scaling.
- Enforced a minimum window width so date controls cannot be collapsed.
- Added a footer for status updates and improved notification styling/indentation.
- Improved data fetching with fewer errors and better efficiency.
- Added auto-refresh and tracking of the last date change timestamp.
- Reduced fetch debounce to 2s and made responsiveness and dynamic button sizing more reliable.

### Fixed

- Removed ManiaCalendar integration and related settings for stability and compatibility.
- Minor notification indentation/style fixes and other small refactors.

### Build

- `tools/build-op.ps1` now creates `.op` in the plugin root (parent of `tools`) and writes a timestamped fallback if the versioned file is locked.

---

## 1.2.0 - 2026-11-30

Moon phases now come from NASA's official phase table (2001-2100) as the preferred exact-UT source, with NASA JPL Horizons for far-future months and a deterministic local calculation as the last resort. The verified December 2026 phase cache remains authoritative.

### Changed

- Added a named colour palette with colour pickers for buttons and all five moon phases.
- Three themes in one dropdown: Classic (default), GoalAdvent and Galaxy. Galaxy transparency is configurable with two Galaxy-only settings and has no separate toggle.
- Calendar tiles keep their phase colour in every state. Today gets a thin white outline and number; a plain selection gets a dim outline. The footer status animates during long fetches.
- Notifications now include the next month's phases, so startup and month-end notifications work.
- Per-phase sounds are editable settings and can also be dropped into `assets/sounds/` as WAV files with a generic fallback.
- `Show data source` now defaults to off.
- Galaxy uses the configured button colour (#898989FF) for base, hover and active states with frosted alpha; GoalAdvent keeps its original dark palette.

### Fixed

- AngelScript handle rebinding now uses `@`, removing repeated runtime null-pointer exceptions that a clean compile had hidden.
- The `.op` build script now produces a valid archive on current PowerShell and excludes large screenshot assets.
- Removed the default blue table borders from the calendar grid; day buttons carry their own outlines.

### Docs

- Added `AGENTS.md` and `assets/sounds/README.txt`.
- Updated the README with a 1.2.0 screenshot.

---
