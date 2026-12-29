# event-calendar-dev - agent instructions

Source of truth for any agent editing this plugin. The workspace rules in
`C:\Users\tomekdot\Openplanet4\AGENTS.md` also apply.

## 1. Project identity

- Folder / plugin id: `event-calendar-dev`. Separate git repo; do not commit,
  push, tag or deploy unless asked. It contains pre-existing local user changes.
- Moon-phase calendar for ManiaPlanet 4 / Openplanet 1.29.14. English only:
  code, comments, UI strings, docs, commit messages. Polish only in chat.
  Source files must stay ASCII; no CJK characters anywhere.
- Loaded plugin line: `Loaded plugin 'event-calendar-dev' (version 1.1.0)`.
- Never kill `ManiaPlanet.exe` during play. Reload via the marker in
  `goaladvent-dev/.agent-reload-calendar`, wait ~12 s, read only the new log tail.

## 2. Moon-phase data sources

Order in `src/fetch/Fetch.as` `FetchCoroutine()`:

1. USNO (`aa.usno.navy.mil`) - preferred source again; reachable now.
2. NASA official phase table `https://eclipse.gsfc.nasa.gov/phase/phases2001.html`
   - preferred exact-UT source for 2001-2100; fixed columns 8/26/44/62
   (New / First Quarter / Full / Last Quarter); no key.
3. AstroPixels (Fred Espenak) `https://astropixels.com/ephemeris/phasescat/phases2101.html`
   - same fixed-column table for 2101-2200, published in Universal Time.
4. NASA JPL Horizons quantity 31 (geocentric ecliptic longitude) for BOTH
   Moon (301) and Sun (10) - any date. Phase timing follows the longitude
   difference, matching NASA's published phases to the minute. Used for
   2201+ and as the last network fallback. The old `QUANTITIES='25'`
   illuminated-fraction column was dropped because its flat extrema drift by
   ~20 minutes.
5. Local synodic approximation - last resort.

- The authoritative December 2026 five-phase cache at
  `PluginStorage/event-calendar-dev/cache/moon_2026_12.json` must not be
  overwritten by a network source. Times are UTC:
  2026-12-01 06:08, 12-09 00:51, 12-17 05:42, 12-24 01:28, 12-30 18:59.
  The same values are hardcoded in `BuildLocalPhaseData()`.
- Validated 2027-01 and 2072-01 against the NASA table and independent
  skyfield/de440 calculations (offline test only - Python cannot run in the
  plugin). Do not treat the 13-25 min Horizons drift as a parser bug.
- `g_DataSource` is shown in the footer as `Source: ...` when
  `S_ShowDataSource` is on. Never show a bare `Updating...` / `Pending Sync...`
  when cached data is already on screen.
- File caches carry a `version` field (current: 2). `LoadFromFileCache` rejects
  any cache without it, so caches written by older builds (USNO-derived, wrong
  times) are ignored automatically. Only persist a cache after the data has
  been validated against the month.
- `FetchForCalendarView()` runs on the UI thread. It must never call
  `FetchFallbackOnce()` (which yields) - keep network sources in the
  background `FetchCoroutine()` chain only.

## 3. Themes and calendar grid (`src/ui/UI.as`)

- Three themes in one dropdown, `Classic` (default), `Obsidian`, `Galaxy`.
  `Obsidian` is the matte carbon shell shared with Map Search and GoalAdvent 2026.
  Galaxy has NO separate on/off toggle: do not reintroduce `S_GalaxyOn` or
  `S_GlassWindow`. Select it only via `S_Theme`.
- Galaxy transparency IS customisable with `S_GlassOpacity` and
  `S_ButtonOpacity`, both `if="S_Theme Galaxy"`. The same `GalaxyTheme()` check
  must gate their use in `UI.as` - `if=` only hides the settings rows.
- Themes share layout; button colours come from `S_Button*Colour` settings.
  `ThemedButton()` pushes nothing in Classic.
- All colour settings use the `color` flag in `[Setting]`, so Openplanet shows
  a named colour picker instead of four raw numbers (pattern from Dashboard.op).
  The five moon-phase tile colours live in `S_NewMoonColour`,
  `S_FirstQuarterColour`, `S_FullMoonColour`, `S_LastQuarterColour`,
  `S_IntermediatePhaseColour` and are read by `Moon::PhaseColorForTitleLower()`.
- Grid rules:
  - Phase background colour always wins; selection/today are shown with a
    border, never by replacing the phase colour. This keeps a dark New Moon
    tile recognisable when it is selected or is today.
  - Today = thin white border + white number + `Today` tooltip.
  - Selection = dim 1 px border. Tooltip combines both, e.g. `Today - Full Moon`.
  - `isToday` is recomputed from `Time::Parse(Time::Stamp)` each frame so a
    reload or midnight rollover cannot leave a stale marker.

## 4. Phase sounds

- `Phase-specific Sounds` selects a WAV per phase. Users drop their own files
  into `assets/sounds/` - no code edit required:
  `new-moon.wav`, `first-quarter.wav`, `full-moon.wav`, `last-quarter.wav`,
  `intermediate.wav`. Missing files fall back to `moon-notification.wav`.
- Paths are five editable `[Setting]` strings in `src/config/Settings.as`
  (`S_MoonSoundNewMoon`, `S_MoonSoundFirstQuarter`, `S_MoonSoundFullMoon`,
  `S_MoonSoundLastQuarter`, `S_MoonSoundIntermediate`), gated by
  `if="S_MoonPhaseSounds"`. Relative and absolute paths both work.
  `src/audio/Sound.as` checks file existence first so missing optional files
  do not spam warnings, then falls back to `moon-notification.wav`.
- `assets/sounds/README.txt` documents both the drop-in filenames and the
  settings path, plus how `.op` packages differ from a live plugin folder.

## 5. AngelScript rules that broke this plugin before

- Assigning to a handle variable requires `@`:
  `@dayList = cast<array<EventItem@>@>(g_MonthEventCache[key]);`
  Writing `dayList = ...` compiles but throws `Script exception: Null pointer
  access` at runtime. Same for `@req = Net::HttpGet(url)`.
- AngelScript 1.29 rejects `&inout` on primitives; use `bool&`.
- No char literals (`'-'` is a string); use byte values (45, 44, 36).
- No fixed-size local array initializer; use `array<int>(3, 0)`.
- `Json::Value` must be coerced to `string` before display.
- `RenderMenu()` must be global; no variable named `out`.
- Verify every native in `OpenplanetCore.json` / `Openplanet4.json` before use.
- Every `PushStyleColor` / `PushStyleVar` needs a matching pop in the same
  function, including early-return branches.

## 6. Verification

1. Static: brace balance, API names, style-stack balance.
2. Reload via the marker, then grep the NEW log tail for both compile errors
   (`ERR :`, `Script compilation failed`) and runtime errors
   (`Script exception`, `Null pointer access`, `Unrolling dangling script UI stack`).
3. A clean load alone is NOT proof - open the calendar window so the grid path
   actually runs. If the window was not opened, say what still needs visual QA.
4. Runtime exceptions are invisible to a compile-only check; this exact plugin
   had 23 null-pointer exceptions while the load log looked clean.

## 7. Git

- Author identity globally configured as `tomekdot` + GitHub noreply email.
  Never override with `-c user.name` / `-c user.email`.
- Commit subjects are a plain, capitalised description in imperative mood,
  matching the existing history. Do NOT use Conventional Commits prefixes
  such as `feat(...):` or `release(...):` - they do not match this repo.
  Good: `Improve event calendar phases, UI and notifications`.
- One clean commit per release. Keep the version number out of the subject,
  in the commit BODY as `Version: X.Y.Z`.
- GitHub release titles DO follow the template `X.Y.Z - Short description`,
  for example `1.2.0 - Accurate Phases, Colour Palette & Notifications`.
- Iterate with `git commit --amend` + `git push --force-with-lease`; move an
  annotated tag with `git tag -f vX.Y.Z` when the commit changes.
## 8. Release post format (Discord / announcements)

Every release gets a short announcement in this exact shape: a `##` title with
the `:rocket:` shortcode, the date in bold, then one `###` section per area
(each with its emoji shortcode) and a bold lead-in on every bullet. Keep the
numbers (times, counts) bold.

```markdown
## :rocket: Release X.Y.Z: Short description
**Released:** Month D, YYYY
### :full_moon: Moon Phase Data
* **Accuracy:** ...
### :art: UI & UX Improvements
* **Short feature name:** one sentence.
### :package: Package
* **Download:** https://github.com/tomekdot/event-calendar-dev/releases/tag/vX.Y.Z
```

Example, 1.3.0:

## :rocket: Release 1.3.0: Instant Month Switching & Accurate Offline Phases
**Released:** December 16, 2026
### :full_moon: Moon Phase Data
* **Accuracy:** the local fallback now uses Jean Meeus' phase algorithm (*Astronomical Algorithms*, ch. 49) with per-phase corrections and planetary perturbations, instead of a constant 29.53-day cycle. Verified against the authoritative December 2026 phases to the minute.
* **Cache:** file caches are version 3 now - old approximate caches are rejected and rebuilt automatically.
### :art: UI & UX Improvements
* **Instant month switching:** a month you already visited opens immediately from cache, no network round trip.
* **No more flash of wrong dates:** while a month has no cache the grid stays empty during sync instead of painting approximate phases that were corrected a second later.
* **"Loading events..."** only appears when a fetch takes longer than 5 seconds.
* **About** shows the real plugin version from the metadata, not a hardcoded dev string.
### :package: Package
* **Download:** https://github.com/tomekdot/event-calendar-dev/releases/tag/v1.3.0
