/*
 * =============================================================================
 * @namespace FetchInternal
 * Internal namespace for constants and shared state used by the Fetch module.
 * =============================================================================
 */
namespace FetchInternal {

    // Global counter to generate unique request IDs for tracking and coalescing.
    uint g_FetchRequestID = 0;

    // -------------------------------------------------------------------------
    // API Configuration
    // -------------------------------------------------------------------------
    const string API_BASE_URL       = "https://aa.usno.navy.mil/api/moon/phases/date";
    const string NASA_API_URL       = "https://ssd.jpl.nasa.gov/api/horizons.api";
    const string NASA_PHASES_URL    = "https://eclipse.gsfc.nasa.gov/phase/phases2001.html";
    const int    DEFAULT_NUM_PHASES = 5;
    // A month always holds 4-5 primary phases. Fewer events than this, or all
    // of them squeezed onto one day, means the payload is incomplete.
    const int    MIN_MONTH_EVENTS   = 3;

    // -------------------------------------------------------------------------
    // Retry Configuration
    // -------------------------------------------------------------------------
    const int MAX_RETRY_ATTEMPTS       = 3;         // Total attempts = initial + retries
    const int RETRY_SLEEP_MS           = 1000;      // Initial backoff (1 second)
    const int RETRY_BACKOFF_BASE       = 2;         // Exponential multiplier
    const int MAX_TOTAL_RETRY_MS       = 60 * 1000; // 60 seconds safety cap
    const int MAX_CONSECUTIVE_FAILURES = 5;         // Max consecutive failures before forced cooldown
    
    int   g_ConsecutiveFailures        = 0;         // Track consecutive failures
    int64 g_LastFailureMs              = 0;         // Timestamp of last failure

    // -------------------------------------------------------------------------
    // Cache Configuration
    // -------------------------------------------------------------------------
    const int64 CACHE_TTL_MS       = 5 * 60 * 1000;  // 5 minutes normal TTL
    const int64 STALE_CACHE_TTL_MS = 60 * 60 * 1000; // 60 minutes stale cache (usable when offline)

    // -------------------------------------------------------------------------
    // Auto-Reconnect Configuration
    // -------------------------------------------------------------------------
    const int AUTO_RETRY_INTERVAL_MS = 10000; // Retry failed fetches every 10 seconds
    
    bool  g_AutoRetryEnabled         = true;  // Enable automatic background retries
    int64 g_LastAutoRetryMs          = 0;     // Timestamp of last auto-retry

    // -------------------------------------------------------------------------
    // File Cache Configuration
    // -------------------------------------------------------------------------
    const string FILE_CACHE_DIR        = "cache";                       // Directory for file-based cache
    const int64  FILE_CACHE_MAX_AGE_MS = 7 * 24 * 60 * 60 * 1000;       // 7 days max age for file cache

    // -------------------------------------------------------------------------
    // Debounce Configuration
    // -------------------------------------------------------------------------
    const int SAME_URL_DEBOUNCE_MS = 5000;  // Cooldown when re-fetching same URL
    const int DIFF_URL_DEBOUNCE_MS = 250;   // Cooldown when fetching different URL

    // -------------------------------------------------------------------------
    // Shared State
    // -------------------------------------------------------------------------
    int64  g_LastGlobalFetchStartMs = 0;
    string g_LastGlobalFetchUrl     = "";
    string g_QueuedCalendarUrl      = "";
    bool   g_QueuedCalendarFlushScheduled = false;
}


/*
 * =============================================================================
 * @namespace Fetch
 * Manages fetching and processing of moon phase data with two-layer caching
 * (raw response and parsed events) and robust retry logic with exponential backoff.
 * =============================================================================
 */
namespace Fetch {

    // -------------------------------------------------------------------------
    // Type Definitions & Core Tracking State
    // -------------------------------------------------------------------------

    funcdef void FetchSuccessHandler(const array<EventItem@>@ events, bool isInitial);

    // Request Tracking
    dictionary@ g_FetchHandlers         = dictionary();
    dictionary@ g_FetchRequestIsInitial = dictionary();

    // L1 Cache: Raw Response Body (String)
    dictionary@ g_ResponseCacheBodies = dictionary();
    dictionary@ g_ResponseCacheTs     = dictionary();

    // L2 Cache: Parsed Event Objects
    dictionary@ g_ParsedCacheEvents = dictionary();
    dictionary@ g_ParsedCacheTs     = dictionary();

    // Request Coalescing (Preventing duplicate network calls)
    dictionary@ g_InFlightRequests = dictionary();  // url -> array of requestIDs
    dictionary@ g_PendingStarts    = dictionary();  // url -> bool


    // =========================================================================
    // File Cache Operations
    // =========================================================================

    /*
     * Gets the cache directory path, creating it if it doesn't exist.
     * Attempts storage folder first, falls back to user game folder.
     */
    string GetCacheDir() {
        string dir = "";

        try { 
            dir = IO::FromStorageFolder(FetchInternal::FILE_CACHE_DIR); 
        } catch { 
            dir = ""; 
        }

        if (dir.Length == 0) {
            try { 
                dir = IO::FromUserGameFolder(FetchInternal::FILE_CACHE_DIR); 
            } catch { 
                dir = ""; 
            }
        }

        if (dir.Length > 0 && !IO::FolderExists(dir)) {
            try { IO::CreateFolder(dir, true); } catch {}
        }

        return dir;
    }

    /*
     * Generates a unique filename for a specific month's cache file.
     */
    string GetCacheFilePath(int year, int month) {
        string cacheDir = GetCacheDir();
        if (cacheDir.Length == 0) return "";
        return cacheDir + "/moon_" + tostring(year) + "_" + tostring(month) + ".json";
    }

    /*
     * Persists the current month payload to disk.
     * Allows the calendar to recover instantly after a game restart.
     */
    void SaveToFileCache(int year, int month, const array<EventItem@>@ events) {
        string filepath = GetCacheFilePath(year, month);
        
        // Serialize only the fields the UI and notifications actually need
        Json::Value arr = Json::Array();

        for (uint i = 0; i < events.Length; i++) {
            auto@ ev = events[i];
            if (ev is null) continue;

            Json::Value item = Json::Object();
            item["id"]      = ev.id;
            item["title"]   = ev.title;
            item["startMs"] = ev.startMs;
            
            arr.Add(item);
        }
        
        // Add minimal metadata used for expiry checks. The version gate below
        // rejects caches written by older builds (USNO-derived, wrong times).
        Json::Value meta = Json::Object();
        meta["version"]     = 3;
        meta["year"]        = year;
        meta["month"]       = month;
        meta["cachedAt"]    = int64(Time::Stamp) * 1000;
        meta["cachedAtStr"] = tostring(int64(Time::Stamp) * 1000); // Prevent precision loss
        meta["events"]      = arr;
        
        // Write to file
        string json = Json::Write(meta);
        try {
            IO::File f(filepath, IO::FileMode::Write);
            f.Write(json);
            f.Close();
        } catch {
            warn("[Moon] Failed to write file cache: " + filepath);
        }
        
        if (S_EnableDebug) {
            trace("[Moon] Saved " + tostring(events.Length) + " events to file cache: " + filepath);
        }
    }

    /*
     * Loads a previously saved month snapshot from disk.
     * If ignoreExpiration is true, we accept stale data (useful for offline mode).
     */
    bool LoadFromFileCache(int year, int month, array<EventItem@>@ &out events, bool ignoreExpiration = false) {
        if (events is null) {
            @events = array<EventItem@>();
        }

        string filepath = GetCacheFilePath(year, month);
        
        if (!IO::FileExists(filepath)) {
            if (S_EnableDebug) trace("[Moon] File cache not found: " + filepath);
            return false;
        }
        
        // Read JSON payload from file
        string json = "";
        try {
            IO::File f(filepath, IO::FileMode::Read);
            while (!f.EOF()) {
                json += f.ReadLine();
            }
            f.Close();
        } catch {
            warn("[Moon] Failed to read file cache: " + filepath);
            return false;
        }
        
        // Parse JSON
        Json::Value@ root = null;
        try { 
            @root = Json::Parse(json); 
        } catch {
            warn("[Moon] Failed to parse file cache: " + filepath);
            return false;
        }
        
        if (root is null) return false;

        // Reject caches from older builds: version 2 and below may hold times
        // from the old constant-synodic approximation. Only version >= 3
        // (Meeus-accurate local table) is trusted.
        if (!root.HasKey("version") || int(root["version"]) < 3) {
            if (S_EnableDebug) trace("[Moon] Rejecting legacy cache (old version): " + filepath);
            return false;
        }

        // Recover cache age from either the current string field or the legacy numeric field.
        int64 cachedAtMs = 0;

        if (root.HasKey("cachedAtStr")) {
             // Prefer string version if available (new format)
             cachedAtMs = Text::ParseInt64(string(root["cachedAtStr"]));
        } 
        else if (root.HasKey("cachedAt")) {
             auto@ val = root["cachedAt"];
             if (val.GetType() == Json::Type::String) {
                 cachedAtMs = Text::ParseInt64(string(val));
             } else {
                 // Convert through double to avoid 32-bit truncation in some environments
                 cachedAtMs = int64(double(val));
             }
        }
        
        // Time & Expiration checks
        int64 currentMs   = int64(Time::Stamp) * 1000;
        int64 maxFutureMs = 7 * 24 * 60 * 60 * 1000; // 1 week
        
        bool invalidTimestamp = (
            cachedAtMs == 0 || 
            cachedAtMs < 1577836800000 || // Before 2020-01-01 epoch
            (cachedAtMs > currentMs && cachedAtMs - currentMs > maxFutureMs)
        );

        // Debug Expiration Logging
        if (S_EnableDebug) {
            trace("[Moon] LoadFromFileCache: cachedAtMs=" + tostring(cachedAtMs) + " currentMs=" + tostring(currentMs));
            if (cachedAtMs > currentMs) {
                trace("[Moon] Future timestamp detected. Diff: " + tostring(cachedAtMs - currentMs) + "ms");
            }
        }
        
        // Handle Invalid / Expired logic
        if (!ignoreExpiration && invalidTimestamp) { 
            if (S_EnableDebug) trace("[Moon] File cache has invalid timestamp: " + tostring(cachedAtMs));
            return false;
        } 
        else if (ignoreExpiration && invalidTimestamp) {
            if (S_EnableDebug) trace("[Moon] Ignoring invalid timestamp (" + tostring(cachedAtMs) + ") due to force load");
        }
        
        if (!ignoreExpiration && currentMs - cachedAtMs > FetchInternal::FILE_CACHE_MAX_AGE_MS) {
            if (S_EnableDebug) trace("[Moon] File cache expired (age: " + tostring((currentMs - cachedAtMs) / 1000 / 60) + " min)");
            return false;
        }
        
        // Ensure events exist
        if (!root.HasKey("events")) return false;
        
        Json::Value@ arr = root["events"];
        if (arr is null || arr.GetType() != Json::Type::Array) return false;
        
        // Populate Out Array
        events.Resize(0);
        
        for (uint i = 0; i < arr.Length; i++) {
            try {
                Json::Value@ item = arr[i];
                EventItem@ ev = EventItem();

                if (item.HasKey("id"))          ev.id          = string(item["id"]);
                if (item.HasKey("title"))       ev.title       = string(item["title"]);
                if (item.HasKey("durationSec")) ev.durationSec = int(item["durationSec"]);
                if (item.HasKey("startMs")) {
                    auto@ val = item["startMs"];
                    if (val.GetType() == Json::Type::String) {
                        ev.startMs = Text::ParseInt64(string(val));
                    } else {
                        ev.startMs = int64(double(val));
                    }
                }
                
                events.InsertLast(ev);

            } catch {
                warn("[Moon] Error parsing event item index " + i);
            }
        }
        
        if (S_EnableDebug) {
            trace("[Moon] Loaded " + tostring(events.Length) + " events from file cache");
        }

        return events.Length > 0;
    }


    // =========================================================================
    // L1 Cache Operations (Raw Network Responses)
    // =========================================================================

    /*
     * Gets raw response body from memory cache. Returns true ONLY for fresh entries.
     */
    bool GetCachedResponse(const string &in url, string &out outBody) {
        if (!g_ResponseCacheBodies.Exists(url) || !g_ResponseCacheTs.Exists(url)) return false;

        int64 cachedTimestamp = int64(g_ResponseCacheTs[url]);
        int64 nowMs           = int64(Time::Stamp) * 1000;

        if (nowMs - cachedTimestamp > FetchInternal::CACHE_TTL_MS) {
            g_ResponseCacheBodies.Delete(url);
            g_ResponseCacheTs.Delete(url);
            return false;
        }

        outBody = string(g_ResponseCacheBodies[url]);
        return true;
    }

    void SetCachedResponse(const string &in url, const string &in body) {
        g_ResponseCacheBodies[url] = body;
        g_ResponseCacheTs[url]     = int64(Time::Stamp) * 1000;
    }


    // =========================================================================
    // L2 Cache Operations (Parsed Event Objects)
    // =========================================================================

    /*
     * Gets parsed events from memory cache. Returns true ONLY for fresh entries.
     * If useStale=true, outEvents may still be populated to provide instant UI fallback.
     */
    bool GetCachedParsedEvents(const string &in url, array<EventItem@>@ &out outEvents, bool useStale = false) {
        if (!g_ParsedCacheEvents.Exists(url) || !g_ParsedCacheTs.Exists(url)) return false;

        int64 cachedTimestamp = 0;
        
        try { 
            cachedTimestamp = int64(g_ParsedCacheTs[url]); 
        } catch {
            g_ParsedCacheEvents.Delete(url);
            g_ParsedCacheTs.Delete(url);
            return false;
        }

        int64 nowMs  = int64(Time::Stamp) * 1000;
        int64 maxAge = useStale ? FetchInternal::STALE_CACHE_TTL_MS : FetchInternal::CACHE_TTL_MS;

        // Verify Expiration
        if (nowMs - cachedTimestamp > maxAge) {
            // Hard delete if it's way past expiration (e.g. 12x normal TTL)
            if (nowMs - cachedTimestamp > FetchInternal::CACHE_TTL_MS * 12) {
                g_ParsedCacheEvents.Delete(url);
                g_ParsedCacheTs.Delete(url);
            }
            return false;
        }

        // Retrieve Cached Events
        array<EventItem@>@ stored = null;

        try { 
            @stored = cast<array<EventItem@>@>(g_ParsedCacheEvents[url]); 
        } catch {
            g_ParsedCacheEvents.Delete(url);
            g_ParsedCacheTs.Delete(url);
            return false;
        }

        if (stored is null) {
            g_ParsedCacheEvents.Delete(url);
            g_ParsedCacheTs.Delete(url);
            return false;
        }

        // Return a detached array so callers can safely sort/filter without mutating cache state
        array<EventItem@> copy;
        for (uint i = 0; i < stored.Length; i++) {
            if (stored[i] !is null) {
                copy.InsertLast(stored[i]);
            }
        }
        
        @outEvents = @copy;

        // Return true only if cache is completely fresh
        return (nowMs - cachedTimestamp) <= FetchInternal::CACHE_TTL_MS;
    }

    void SetCachedParsedEvents(const string &in url, const array<EventItem@>@ events) {
        if (url.Length == 0) return;

        if (events is null) {
            g_ParsedCacheEvents[url] = array<EventItem@>();
            g_ParsedCacheTs[url]     = int64(Time::Stamp) * 1000;
            return;
        }

        // Create detached storage copy
        array<EventItem@> stored;
        stored.Resize(events.Length);

        for (uint i = 0; i < events.Length; i++) {
            @stored[i] = events[i];
        }

        try {
            g_ParsedCacheEvents[url] = stored;
            g_ParsedCacheTs[url]     = int64(Time::Stamp) * 1000;
            
            if (S_EnableDebug) {
                trace("[Moon] L2 cache stored: " + url + " (count=" + tostring(stored.Length) + ")");
            }
        } catch {
            warn("[Moon] Failed to write L2 cache for: " + url);
        }
    }


    // =========================================================================
    // URL Builders & Debounce Tools
    // =========================================================================

    string BuildApiUrl(int year, int month, int day) {
        string baseUrl = S_MoonApiUrl.Length == 0 ? FetchInternal::API_BASE_URL : S_MoonApiUrl.Split('?')[0];
        int numPhases  = FetchInternal::DEFAULT_NUM_PHASES;
        
        string dateStr = tostring(year) + "-" + TimeUtils::Two(month) + "-" + TimeUtils::Two(day);
        
        return Helpers::AppendQueryParam(baseUrl + "?date=" + dateStr, "nump", tostring(numPhases));
    }

    // NASA's official phase table (2001-2100) gives exact UT times with no
    // API key and no sampling error. Columns are fixed-width: New Moon @8,
    // First Quarter @26, Full Moon @44, Last Quarter @62.
    string ConvertNasaTablePage(const string &in raw, int year, int month) {
        // NASA publishes 2001-2100, AstroPixels continues the same table for
        // 2101-2500. Both are fixed-column flowing tables in Universal Time.
        if (year < 2001 || year > 2500 || month < 1 || month > 12) return "";

        array<int64> stamps;
        array<string>@ lines = raw.Split("\n");
        bool inYear = false;
        for (uint li = 0; li < lines.Length; li++) {
            string line = lines[li];
            bool yearRow = (line.Length >= 6 && line.SubStr(0, 1) == " " &&
                            line.SubStr(1, 1) != " " &&
                            Text::ParseInt(line.SubStr(1, 4)) == year);
            if (yearRow) {
                inYear = true;
            } else if (inYear && line.Length >= 6 && line.SubStr(0, 1) == " " &&
                       line.SubStr(1, 1) != " ") {
                break;   // next year
            }
            if (!inYear) continue;
            if (line.Contains("Year ") || line.Contains("Phases of the Moon")) continue;

            array<int> cols = { 8, 26, 44, 62 };
            for (int c = 0; c < 4; c++) {
                if (cols[c] + 13 > int(line.Length)) continue;
                string cell = line.SubStr(cols[c], 13).Trim();
                if (cell.Length < 10) continue;

                array<string> tokens;
                int p = 0;
                while (p < int(cell.Length)) {
                    while (p < int(cell.Length) && cell.SubStr(p, 1) == " ") p++;
                    int start = p;
                    while (p < int(cell.Length) && cell.SubStr(p, 1) != " ") p++;
                    if (p > start) tokens.InsertLast(cell.SubStr(start, p - start));
                }
                if (tokens.Length < 3) continue;

                int m = NasaMonthIndex(tokens[0]);
                int d = Text::ParseInt(tokens[1]);
                string tm = tokens[2];
                if (m != month || d < 1 || d > 31 || tm.Length < 5) continue;
                int h = Text::ParseInt(tm.SubStr(0, 2));
                int mi = Text::ParseInt(tm.SubStr(3, 2));
                stamps.InsertLast(Helpers::StampFromUTC(year, m, d, h, mi, 0));
            }
        }

        if (stamps.Length < 4) return "";

        // The published tables flow continuously: a column is not a fixed
        // phase type (the first row of a year carries the tail of the sequence
        // and the year label takes cells). Label each timestamp by the nearest
        // locally computed phase instead - the two agree to the minute.
        array<int64> localTimes;
        array<string> localNames;
        LocalPhaseList(year, month, localTimes, localNames);
        array<string> labels;
        labels.Resize(stamps.Length);
        for (uint i = 0; i < stamps.Length; i++) {
            string bestName = "new moon";
            int64 bestDiff = -1;
            int64 stampMs = stamps[i] * 1000;
            for (uint j = 0; j < localTimes.Length; j++) {
                int64 diff = localTimes[j] - stampMs;
                if (diff < 0) diff = -diff;
                if (bestDiff < 0 || diff < bestDiff) {
                    bestDiff = diff;
                    bestName = localNames[j];
                }
            }
            labels[i] = bestName;
        }

        for (uint i = 1; i < stamps.Length; i++) {
            for (uint j = i; j > 0 && stamps[j] < stamps[j - 1]; j--) {
                int64 ts = stamps[j]; stamps[j] = stamps[j - 1]; stamps[j - 1] = ts;
                string nm = labels[j]; labels[j] = labels[j - 1]; labels[j - 1] = nm;
            }
        }

        Json::Value payload = Json::Object();
        Json::Value rows = Json::Array();
        for (uint i = 0; i < stamps.Length; i++) {
            int Y = 0, M = 0, D = 0, h = 0, mi = 0, s = 0;
            TimeUtils::UtcYMDHMSFromMs(stamps[i] * 1000, Y, M, D, h, mi, s);
            Json::Value row = Json::Object();
            row["phase"] = labels[i];
            row["year"] = Y;
            row["month"] = M;
            row["day"] = D;
            row["time"] = TimeUtils::Two(h) + ":" + TimeUtils::Two(mi) + ":" + TimeUtils::Two(s);
            rows.Add(row);
        }
        payload["phasedata"] = rows;
        return Json::Write(payload);
    }

    // NASA JPL Horizons: illuminated fraction of the Moon, geocentric, with
    // 15-minute steps. Works for any month and needs no API key.
    string BuildNasaUrl(int year, int month, int targetBody) {
        if (year < 1900 || month < 1 || month > 12) {
            Time::Info now = Time::ParseUTC();
            year = now.Year;
            month = now.Month;
        }
        int nextYear = year;
        int nextMonth = month + 1;
        if (nextMonth > 12) { nextMonth = 1; nextYear++; }
        string start = tostring(year) + "-" + TimeUtils::Two(month) + "-01";
        string stop  = tostring(nextYear) + "-" + TimeUtils::Two(nextMonth) + "-01";
        return FetchInternal::NASA_API_URL +
            "?format=json&COMMAND=%27" + tostring(targetBody) + "%27&OBJ_DATA=%27NO%27" +
            "&MAKE_EPHEM=%27YES%27&EPHEM_TYPE=%27OBSERVER%27" +
            "&CENTER=%27500%40399%27" +
            "&START_TIME=%27" + start + "%27&STOP_TIME=%27" + stop + "%27" +
            "&STEP_SIZE=%2715%20m%27&QUANTITIES=%2731%27&TIME_TYPE=%27UT%27";
    }

    // AstroPixels publishes 100-year phase tables (2101..2500) in Universal
    // Time, same fixed-column format as the NASA table. Returns "" when the
    // requested year is outside that range.
    string AstroPixelsUrl(int year) {
        if (year < 2101 || year > 2500) return "";
        int start = ((year - 2101) / 100) * 100 + 2101;
        return "https://astropixels.com/ephemeris/phasescat/phases" +
               tostring(start) + ".html";
    }

    int NasaMonthIndex(const string &in abbr) {
        string[] names = { "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                           "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        for (uint i = 0; i < names.Length; i++) {
            if (abbr == names[i]) return int(i) + 1;
        }
        return 0;
    }

    // Parse a Horizons quantity-31 table (geocentric ecliptic longitude) into
    // aligned arrays of UTC timestamps and longitudes. Used by the JPL fallback.
    void ParseEclipticLon(const string &in raw, array<int64> &out times,
                          array<double> &out lons) {
        times.Resize(0);
        lons.Resize(0);
        Json::Value@ root;
        try { @root = Json::Parse(raw); } catch { return; }
        if (root is null || !root.HasKey("result")) return;
        string text = string(root["result"]);

        array<string>@ lines = text.Split("\n");
        bool inTable = false;
        for (uint i = 0; i < lines.Length; i++) {
            string line = lines[i];
            if (line.Contains("$$SOE")) { inTable = true; continue; }
            if (line.Contains("$$EOE")) break;
            if (!inTable) continue;
            string t = line.Trim();
            if (t.Length == 0) continue;

            array<string> parts;
            array<string>@ toks = t.Split(" ");
            for (uint k = 0; k < toks.Length; k++) {
                if (toks[k].Length > 0) parts.InsertLast(toks[k]);
            }
            if (parts.Length < 3) continue;

            string dateStr = parts[0];
            string timeStr = parts[1];
            double lon = Text::ParseDouble(parts[2]);
            if (lon < -360.0 || lon > 360.0) continue;

            int Y = Text::ParseInt(dateStr.SubStr(0, 4));
            int M = NasaMonthIndex(dateStr.SubStr(5, 3));
            int D = Text::ParseInt(dateStr.SubStr(9, 2));
            int h = Text::ParseInt(timeStr.SubStr(0, 2));
            int mi = Text::ParseInt(timeStr.SubStr(3, 2));
            if (Y < 1900 || M < 1 || D < 1) continue;

            times.InsertLast(Helpers::StampFromUTC(Y, M, D, h, mi, 0));
            lons.InsertLast(lon);
        }
    }

    // Convert two Horizons ecliptic-longitude tables (Moon and Sun) into the
    // phasedata shape used here. Phase timing follows the ecliptic longitude
    // difference, which matches NASA's published phases to the minute.
    string ConvertNasaJplPhaseData(const string &in moonRaw, const string &in sunRaw) {
        array<int64> moonTimes;
        array<double> moonLons;
        array<int64> sunTimes;
        array<double> sunLons;
        ParseEclipticLon(moonRaw, moonTimes, moonLons);
        ParseEclipticLon(sunRaw, sunTimes, sunLons);

        if (moonTimes.Length < 8 || sunTimes.Length < 8) return "";
        uint n = moonTimes.Length < sunTimes.Length ? moonTimes.Length : sunTimes.Length;

        array<int64> evtTimes;
        array<string> evtNames;
        for (uint i = 1; i < n; i++) {
            double phPrev = moonLons[i - 1] - sunLons[i - 1];
            while (phPrev > 180.0) phPrev -= 360.0;
            while (phPrev < -180.0) phPrev += 360.0;
            double phPrev0 = phPrev < 0.0 ? phPrev + 360.0 : phPrev;

            double phCurr = moonLons[i] - sunLons[i];
            while (phCurr > 180.0) phCurr -= 360.0;
            while (phCurr < -180.0) phCurr += 360.0;
            double phCurr0 = phCurr < 0.0 ? phCurr + 360.0 : phCurr;

            // New Moon: the longitude difference wraps through 0/360.
            bool wrapped = (phCurr0 - phPrev0) < -180.0;
            if (wrapped) {
                double span = phCurr0 + 360.0 - phPrev0;
                if (span > 0.000001) {
                    double frac = (360.0 - phPrev0) / span;
                    int64 stamp = moonTimes[i - 1] + int64(frac * double(moonTimes[i] - moonTimes[i - 1]));
                    evtTimes.InsertLast(stamp);
                    evtNames.InsertLast("new moon");
                }
            } else {
                array<double> targets = { 90.0, 180.0, 270.0 };
                array<string> names = { "first quarter", "full moon", "last quarter" };
                for (uint ti = 0; ti < targets.Length; ti++) {
                    double t0 = targets[ti];
                    if ((phPrev0 - t0) * (phCurr0 - t0) <= 0.0) {
                        double span = phCurr0 - phPrev0;
                        if (span > 0.000001 || span < -0.000001) {
                            double frac = (t0 - phPrev0) / span;
                            int64 stamp = moonTimes[i - 1] + int64(frac * double(moonTimes[i] - moonTimes[i - 1]));
                            evtTimes.InsertLast(stamp);
                            evtNames.InsertLast(names[ti]);
                        }
                    }
                }
            }
        }

        // Sort chronologically.
        for (uint i = 1; i < evtTimes.Length; i++) {
            for (uint j = i; j > 0 && evtTimes[j] < evtTimes[j - 1]; j--) {
                int64 ts = evtTimes[j]; evtTimes[j] = evtTimes[j - 1]; evtTimes[j - 1] = ts;
                string nm = evtNames[j]; evtNames[j] = evtNames[j - 1]; evtNames[j - 1] = nm;
            }
        }

        Json::Value payload = Json::Object();
        Json::Value rows = Json::Array();
        for (uint i = 0; i < evtTimes.Length; i++) {
            int Y = 0, M = 0, D = 0, h = 0, mi = 0, s = 0;
            TimeUtils::UtcYMDHMSFromMs(evtTimes[i] * 1000, Y, M, D, h, mi, s);
            Json::Value row = Json::Object();
            row["phase"] = evtNames[i];
            row["year"]  = Y;
            row["month"] = M;
            row["day"]   = D;
            row["time"]  = TimeUtils::Two(h) + ":" + TimeUtils::Two(mi) + ":" + TimeUtils::Two(s);
            rows.Add(row);
        }

        if (rows.Length < 4) return "";
        payload["phasedata"] = rows;
        return Json::Write(payload);
    }

    // Last resort: compute the four primary phases locally from a known new
    // moon reference. This needs no network and works for any month, so a
    // blocked USNO endpoint can never leave the calendar empty.
    // Meeus, Astronomical Algorithms ch. 49: time of a moon phase as a Julian
    // Ephemeris Day. k is an integer for a new moon and carries .25 / .5 / .75
    // for first quarter, full moon and last quarter. Accurate to about a
    // minute for 1900-2100 and good enough for centuries around it - far
    // better than the old constant-synodic table, and it needs no network.
    double _Msin(double x) { return double(Math::Sin(float(x))); }
    double _Mcos(double x) { return double(Math::Cos(float(x))); }

    double MeeusPhaseJde(double k) {
        const double D2R = 3.141592653589793 / 180.0;
        double T  = k / 1236.85;
        double T2 = T * T;
        double T3 = T2 * T;
        double T4 = T3 * T;
        double jde = 2451550.09766 + 29.530588861 * k + 0.00015437 * T2
                   - 0.000000150 * T3 + 0.00000000073 * T4;
        double E  = 1.0 - 0.002516 * T - 0.0000074 * T2;
        double M  = (2.5534 + 29.10535670 * k - 0.0000014 * T2 - 0.00000011 * T3) * D2R;
        double M1 = (201.5643 + 385.81693528 * k + 0.0107582 * T2
                     + 0.00001238 * T3 - 0.000000058 * T4) * D2R;
        double F  = (160.7108 + 390.67050284 * k - 0.0016118 * T2
                     - 0.00000227 * T3 + 0.000000011 * T4) * D2R;
        double O  = (124.7746 - 1.56375588 * k + 0.0020672 * T2 + 0.00000215 * T3) * D2R;

        double frac = k - Math::Floor(float(k));
        double corr = 0.0;
        if (frac < 0.01) {
            corr = -0.40720 * _Msin(M1) + 0.17241 * E * _Msin(M) + 0.01608 * _Msin(2.0 * M1)
                 + 0.01039 * _Msin(2.0 * F) + 0.00739 * E * _Msin(M1 - M) - 0.00514 * E * _Msin(M1 + M)
                 + 0.00208 * E * E * _Msin(2.0 * M) - 0.00111 * _Msin(M1 - 2.0 * F) - 0.00057 * _Msin(M1 + 2.0 * F)
                 + 0.00056 * E * _Msin(2.0 * M1 + M) - 0.00042 * _Msin(3.0 * M1) + 0.00042 * E * _Msin(M + 2.0 * F)
                 + 0.00038 * E * _Msin(M - 2.0 * F) - 0.00024 * E * _Msin(2.0 * M1 - M) - 0.00017 * _Msin(O)
                 - 0.00007 * _Msin(M1 + 2.0 * M) + 0.00004 * _Msin(2.0 * M1 - 2.0 * F) + 0.00004 * _Msin(3.0 * M)
                 + 0.00003 * _Msin(M1 + M - 2.0 * F) + 0.00003 * _Msin(2.0 * M1 + 2.0 * F)
                 - 0.00003 * _Msin(M1 + M + 2.0 * F) + 0.00003 * _Msin(M1 - M + 2.0 * F)
                 - 0.00002 * _Msin(M1 - M - 2.0 * F) - 0.00002 * _Msin(3.0 * M1 + M) + 0.00002 * _Msin(4.0 * M1);
        } else if (frac > 0.49 && frac < 0.51) {
            corr = -0.40614 * _Msin(M1) + 0.17302 * E * _Msin(M) + 0.01614 * _Msin(2.0 * M1)
                 + 0.01043 * _Msin(2.0 * F) + 0.00734 * E * _Msin(M1 - M) - 0.00515 * E * _Msin(M1 + M)
                 + 0.00209 * E * E * _Msin(2.0 * M) - 0.00111 * _Msin(M1 - 2.0 * F) - 0.00057 * _Msin(M1 + 2.0 * F)
                 + 0.00056 * E * _Msin(2.0 * M1 + M) - 0.00042 * _Msin(3.0 * M1) + 0.00042 * E * _Msin(M + 2.0 * F)
                 + 0.00038 * E * _Msin(M - 2.0 * F) - 0.00024 * E * _Msin(2.0 * M1 - M) - 0.00017 * _Msin(O)
                 - 0.00007 * _Msin(M1 + 2.0 * M) + 0.00004 * _Msin(2.0 * M1 - 2.0 * F) + 0.00004 * _Msin(3.0 * M)
                 + 0.00003 * _Msin(M1 + M - 2.0 * F) + 0.00003 * _Msin(2.0 * M1 + 2.0 * F)
                 - 0.00003 * _Msin(M1 + M + 2.0 * F) + 0.00003 * _Msin(M1 - M + 2.0 * F)
                 - 0.00002 * _Msin(M1 - M - 2.0 * F) - 0.00002 * _Msin(3.0 * M1 + M) + 0.00002 * _Msin(4.0 * M1);
        } else {
            corr = -0.62801 * _Msin(M1) + 0.17172 * E * _Msin(M) - 0.01183 * E * _Msin(M1 + M)
                 + 0.00862 * _Msin(2.0 * M1) + 0.00804 * _Msin(2.0 * F) + 0.00454 * E * _Msin(M1 - M)
                 + 0.00204 * E * E * _Msin(2.0 * M) - 0.00180 * _Msin(M1 - 2.0 * F) - 0.00070 * _Msin(M1 + 2.0 * F)
                 - 0.00040 * _Msin(3.0 * M1) - 0.00034 * E * _Msin(2.0 * M1 - M) + 0.00032 * E * _Msin(M + 2.0 * F)
                 + 0.00032 * E * _Msin(M - 2.0 * F) - 0.00028 * E * E * _Msin(M1 + 2.0 * M)
                 + 0.00027 * E * _Msin(2.0 * M1 + M) - 0.00017 * _Msin(O) - 0.00005 * _Msin(M1 - M - 2.0 * F)
                 + 0.00004 * _Msin(2.0 * M1 + 2.0 * F) - 0.00004 * _Msin(M1 + M + 2.0 * F)
                 + 0.00004 * _Msin(M1 - 2.0 * M) + 0.00003 * _Msin(M1 + M - 2.0 * F) + 0.00003 * _Msin(3.0 * M)
                 + 0.00002 * _Msin(2.0 * M1 - 2.0 * F) + 0.00002 * _Msin(M1 - M + 2.0 * F)
                 - 0.00002 * _Msin(3.0 * M1 + M);
            double W = 0.00306 - 0.00038 * E * _Mcos(M) + 0.00026 * _Mcos(M1)
                     - 0.00002 * _Mcos(M1 - M) + 0.00002 * _Mcos(M1 + M) + 0.00002 * _Mcos(2.0 * F);
            corr += (frac < 0.49) ? W : -W;
        }
        jde += corr;

        // Planetary perturbations (Meeus 49.3).
        double A1  = 299.77 + 0.107408 * k - 0.009173 * T2;
        double A2  = 251.88 + 0.016321 * k;
        double A3  = 251.83 + 26.651886 * k;
        double A4  = 349.42 + 36.412478 * k;
        double A5  = 84.66 + 18.206239 * k;
        double A6  = 141.74 + 53.303771 * k;
        double A7  = 207.14 + 2.453732 * k;
        double A8  = 154.84 + 7.306860 * k;
        double A9  = 34.52 + 27.261239 * k;
        double A10 = 207.19 + 0.121824 * k;
        double A11 = 291.34 + 1.844379 * k;
        double A12 = 161.72 + 24.198154 * k;
        double A13 = 239.56 + 25.513099 * k;
        double A14 = 331.55 + 3.592518 * k;
        jde += 0.000325 * _Msin(A1) + 0.000165 * _Msin(A2) + 0.000164 * _Msin(A3)
             + 0.000126 * _Msin(A4) + 0.000110 * _Msin(A5) + 0.000062 * _Msin(A6)
             + 0.000060 * _Msin(A7) + 0.000056 * _Msin(A8) + 0.000047 * _Msin(A9)
             + 0.000042 * _Msin(A10) + 0.000040 * _Msin(A11) + 0.000037 * _Msin(A12)
             + 0.000035 * _Msin(A13) + 0.000023 * _Msin(A14);
        return jde;
    }

    // Primary phases of a month from Meeus ch. 49. k is an integer at a new
    // moon and carries .25 / .5 / .75 for first quarter, full moon and last
    // quarter. Returns UTC minute timestamps and names sorted ascending.
    void LocalPhaseList(int year, int month, array<int64> &out times, array<string> &out names) {
        times.Resize(0);
        names.Resize(0);
        if (year < 2000 || month < 1 || month > 12) {
            Time::Info now = Time::ParseUTC();
            year  = now.Year;
            month = now.Month;
        }
        int nextYear = year;
        int nextMonth = month + 1;
        if (nextMonth > 12) { nextMonth = 1; nextYear++; }
        double monthStart = double(Helpers::StampFromUTC(year, month, 1, 0, 0, 0));
        double nextStart  = double(Helpers::StampFromUTC(nextYear, nextMonth, 1, 0, 0, 0));

        // TT runs ahead of UT; a rough Delta-T is enough for a fallback table.
        double dy = double(year) - 2000.0;
        double deltaT = year <= 2050 ? 62.92 + 0.32217 * dy + 0.005589 * dy * dy
                                     : 93.0 + 0.8 * (double(year) - 2050.0);

        // Center the lunation search on the requested month: a December month
        // is 11 lunations past January, which the old year-start base missed
        // (so months late in a far year came back with fewer than 4 phases).
        int base = int(Math::Floor(float((dy + double(month - 1) / 12.0) * 12.3685)));
        dictionary seen;
        for (int j = -4; j <= 8; j++) {
            double k = double(base) + double(j) * 0.25;
            double stamp = (MeeusPhaseJde(k) - 2440587.5) * 86400.0 - deltaT;
            if (stamp < monthStart || stamp >= nextStart) continue;

            int64 ms = int64(stamp) * 1000;
            int Y = 0, M = 0, D = 0, h = 0, mi = 0, s = 0;
            TimeUtils::UtcYMDHMSFromMs(ms, Y, M, D, h, mi, s);

            int t = ((j % 4) + 4) % 4;
            string phaseName = "new moon";
            if (t == 1) phaseName = "first quarter";
            else if (t == 2) phaseName = "full moon";
            else if (t == 3) phaseName = "last quarter";

            string key = phaseName + "-" + tostring(Y) + "-" + tostring(M) + "-" + tostring(D);
            if (seen.Exists(key)) continue;
            seen[key] = true;

            ms = (ms / 60000) * 60000;
            times.InsertLast(ms);
            names.InsertLast(phaseName);
        }

        for (uint i = 1; i < times.Length; i++) {
            for (uint j = i; j > 0 && times[j] < times[j - 1]; j--) {
                int64 ts = times[j]; times[j] = times[j - 1]; times[j - 1] = ts;
                string nm = names[j]; names[j] = names[j - 1]; names[j - 1] = nm;
            }
        }
    }

    Json::Value BuildLocalPhaseData(int year, int month) {
        // Never return an empty table for the month the UI asked for: an
        // uninitialised UI state (0/0) resolves to the current UTC month.
        if (year < 2000 || month < 1 || month > 12) {
            Time::Info now = Time::ParseUTC();
            year  = now.Year;
            month = now.Month;
        }

        Json::Value payload = Json::Object();
        Json::Value rows = Json::Array();

        // Verified phase times for the GoalAdvent event month. The generic
        // synodic approximation is not accurate enough for December 2026.
        if (year == 2026 && month == 12) {
            Json::Value lq0 = Json::Object();
            lq0["phase"] = "last quarter"; lq0["year"] = 2026; lq0["month"] = 12;
            lq0["day"] = 1;  lq0["time"] = "06:08:00"; rows.Add(lq0);   // 07:08 Rzeszow
            Json::Value nm = Json::Object();
            nm["phase"] = "new moon";      nm["year"] = 2026; nm["month"] = 12;
        // Source times are Rzeszow local (CET, UTC+1 in December); convert to UTC.
            nm["day"] = 9;  nm["time"] = "00:51:00"; rows.Add(nm);
            Json::Value fq = Json::Object();
            fq["phase"] = "first quarter"; fq["year"] = 2026; fq["month"] = 12;
            fq["day"] = 17; fq["time"] = "05:42:00"; rows.Add(fq);
            Json::Value fm = Json::Object();
            fm["phase"] = "full moon";     fm["year"] = 2026; fm["month"] = 12;
            fm["day"] = 24; fm["time"] = "01:28:00"; rows.Add(fm);
            Json::Value lq = Json::Object();
            lq["phase"] = "last quarter";  lq["year"] = 2026; lq["month"] = 12;
            lq["day"] = 30; lq["time"] = "18:59:00"; rows.Add(lq);
            payload["phasedata"] = rows;
            return payload;
        }

        array<int64> times;
        array<string> names;
        LocalPhaseList(year, month, times, names);
        for (uint i = 0; i < times.Length; i++) {
            int Y = 0, M = 0, D = 0, h = 0, mi = 0, s = 0;
            TimeUtils::UtcYMDHMSFromMs(times[i], Y, M, D, h, mi, s);
            Json::Value row = Json::Object();
            row["phase"] = names[i];
            row["year"]  = Y;
            row["month"] = M;
            row["day"]   = D;
            row["time"]  = TimeUtils::Two(h) + ":" + TimeUtils::Two(mi) + ":" + TimeUtils::Two(s);
            rows.Add(row);
        }

        payload["phasedata"] = rows;
        return payload;
    }

    // Resolves the month the UI is looking at, defaulting to the current UTC
    // month when the UI state has not been initialised yet.
    void ResolveCalendarMonth(int &out year, int &out month) {
        year  = g_UIState.CalYear;
        month = g_UIState.CalMonth;
        if (year < 2000 || month < 1 || month > 12) {
            Time::Info now = Time::ParseUTC();
            year  = now.Year;
            month = now.Month;
        }
    }

    /*
     * True when the given events really describe the requested month: enough
     * phases, spread over several days. Rejects partial payloads (a short
     * forecast horizon) and stale cache files that collapsed every phase onto
     * the first day of the month.
     */
    bool EventsCoverMonth(const array<EventItem@>@ events, int year, int month) {
        if (events is null || year < 2000 || month < 1 || month > 12) return false;

        int count = 0;
        dictionary days;
        dictionary titles;

        for (uint i = 0; i < events.Length; i++) {
            auto@ ev = events[i];
            if (ev is null) continue;

            int Y, M, D;
            TimeUtils::UtcYMDFromMs(ev.startMs, Y, M, D);
            if (Y != year || M != month) continue;

            days[tostring(D)] = true;
            if (ev.title.Length > 0) {
                titles[ev.title] = true;
            }
            count++;
        }

        return count >= FetchInternal::MIN_MONTH_EVENTS &&
               int(days.GetKeys().Length) >= FetchInternal::MIN_MONTH_EVENTS &&
               int(titles.GetKeys().Length) >= 3;
    }

    /*
     * Applies the deterministic local phase table for a month. This needs no
     * network, so the grid always shows the whole month (4-5 phases) even when
     * every HTTP source is blocked. A broken cache file is repaired on the spot.
     */
    bool ApplyLocalPhaseData(int year, int month) {
        Json::Value payload = BuildLocalPhaseData(year, month);

        array<EventItem@> parsedEvents;
        ParsePhaseData(payload, parsedEvents);

        if (!EventsCoverMonth(parsedEvents, year, month)) {
            warn(Moon::kLogTag + " Local phase table incomplete for " +
                 tostring(year) + "-" + tostring(month));
            return false;
        }

        // Only rewrite the file when what is on disk cannot serve this month,
        // so repeated view refreshes do not hammer the storage folder.
        bool persist = true;
        array<EventItem@> cachedEvents;
        if (LoadFromFileCache(year, month, cachedEvents, false) &&
            EventsCoverMonth(cachedEvents, year, month)) {
            persist = false;
        }

        UpdateEventsAndCache(parsedEvents, persist);
        g_ApiError = "";
        g_DataSource = "Local calculation";
        return true;
    }

    // One direct fallback request without the primary retry/backoff chain.
    string FetchFallbackOnce(const string &in url, int &out httpCode) {
        httpCode = -1;
        Net::HttpRequest@ req = Net::HttpGet(url);
        if (req is null) return "";
        while (!req.Finished()) yield();
        httpCode = req.ResponseCode();
        if (httpCode != 200) return "";
        return req.String();
    }

    string GetCurrentCalendarUrl() {
        int year = 0, month = 0;
        ResolveCalendarMonth(year, month);
        return BuildApiUrl(year, month, 1);
    }

    /*
     * Rejects bursts of identical navigation requests before spinning up a coroutine.
     */
    bool ShouldDebounce(const string &in url) {
        int64 nowMs = int64(Time::Stamp) * 1000;

        if (g_PendingStarts.Exists(url)) {
            if (S_EnableDebug) trace("[Moon] Skip: pending start for URL");
            return true;
        }

        int debounceMs = (url == FetchInternal::g_LastGlobalFetchUrl)
            ? FetchInternal::SAME_URL_DEBOUNCE_MS
            : FetchInternal::DIFF_URL_DEBOUNCE_MS;

        if (nowMs - FetchInternal::g_LastGlobalFetchStartMs < debounceMs) {
            if (S_EnableDebug) trace("[Moon] Skip: debounce (" + tostring(debounceMs) + "ms)");
            return true;
        }

        return false;
    }


    // =========================================================================
    // Internal Core Logic Helpers
    // =========================================================================

    void _CleanupRequestState(const string &in url, bool clearPendingStart = false) {
        if (clearPendingStart && g_PendingStarts.Exists(url)) {
            g_PendingStarts.Delete(url);
        }
        if (g_InFlightRequests.Exists(url)) {
            g_InFlightRequests.Delete(url);
        }
    }

    void _FinishFetchState(bool isInitialFetch) {
        // Always clear the spinner when a fetch attempt ends, initial or not.
        g_IsLoading = false;
        g_IsLoadingSinceMs = 0;
    }

    void _ClearPendingStart(const string &in url) {
        if (g_PendingStarts.Exists(url)) {
            g_PendingStarts.Delete(url);
        }
    }

    void _QueueCalendarFetch(const string &in url) {
        if (url.Length == 0) return;
        FetchInternal::g_QueuedCalendarUrl = url;
        if (!FetchInternal::g_QueuedCalendarFlushScheduled) {
            FetchInternal::g_QueuedCalendarFlushScheduled = true;
            startnew(_DelayedFlushQueuedCalendarFetch);
        }
    }

    void _DelayedFlushQueuedCalendarFetch() {
        while (FetchInternal::g_QueuedCalendarUrl.Length > 0) {
            sleep(100);
            _FlushQueuedCalendarFetch();
        }
        FetchInternal::g_QueuedCalendarFlushScheduled = false;
    }

    void _FlushQueuedCalendarFetch() {
        if (FetchInternal::g_QueuedCalendarUrl.Length == 0) return;

        string queuedUrl = FetchInternal::g_QueuedCalendarUrl;
        string currentUrl = GetCurrentCalendarUrl();

        if (currentUrl.Length > 0) {
            queuedUrl = currentUrl;
        }

        if (queuedUrl.Length == 0) return;
        if (g_PendingStarts.Exists(queuedUrl) || g_InFlightRequests.Exists(queuedUrl)) return;
        if (ShouldDebounce(queuedUrl)) return;

        FetchInternal::g_QueuedCalendarUrl = "";
        _InitAndStartFetch(queuedUrl, false, null);
    }

    void _ApplyEvents(const array<EventItem@>@ events, bool persistToFile = false) {
        UpdateEventsAndCache(events, persistToFile);
        HandleCalendarFetchSuccess();
    }

    bool _TryApplyMemoryCache(const string &in url, bool allowStale = true) {
        array<EventItem@>@ cached = null;
        bool isFresh = GetCachedParsedEvents(url, cached, allowStale);
        
        if (cached is null || cached.Length == 0) return false;

        // Same rule as the file cache: never let an incomplete month replace
        // the freshly built local table.
        int year = 0, month = 0;
        ResolveCalendarMonth(year, month);
        if (!EventsCoverMonth(cached, year, month)) {
            if (S_EnableDebug) trace("[Moon] Ignoring incomplete memory cache: " + url);
            return false;
        }

        if (S_EnableDebug) {
            string cacheType = isFresh ? "fresh" : "stale";
            trace("[Moon] Using " + cacheType + " memory cache for: " + url);
        }

        _ApplyEvents(cached, false);
        g_DataSource = isFresh ? "Cache (memory)" : "Cache (stale)";

        // Fetch fresh data silently in the background if what we showed was stale
        if (!isFresh) {
            StartFetchCoroutineSilent(url);
        }

        return true;
    }

    bool _TryApplyFileCacheForCurrentMonth(bool ignoreExpiration = false) {
        if (g_UIState.CalYear == 0 || g_UIState.CalMonth == 0) return false;

        try {
            array<EventItem@> fileCacheEvents;
            
            if (!LoadFromFileCache(g_UIState.CalYear, g_UIState.CalMonth, fileCacheEvents, ignoreExpiration)) {
                return false;
            }

            // A stale or corrupted file (for example every phase collapsed onto
            // the 1st) must never replace the freshly built local month.
            if (!EventsCoverMonth(fileCacheEvents, g_UIState.CalYear, g_UIState.CalMonth)) {
                if (S_EnableDebug) {
                    trace("[Moon] Ignoring incomplete file cache for " +
                          tostring(g_UIState.CalYear) + "-" + tostring(g_UIState.CalMonth));
                }
                return false;
            }

            if (S_EnableDebug) {
                trace("[Moon] Using file cache for: " + tostring(g_UIState.CalMonth) + "/" + tostring(g_UIState.CalYear));
            }

            _ApplyEvents(fileCacheEvents, false);
            g_DataSource = "Cache (file)";
            return true;
            
        } catch {
            warn("[Moon] Error loading from file cache");
            return false;
        }
    }

    void _ClearCurrentCalendarEvents() {
        g_Events.Resize(0);
        RebuildMonthEventCache();
    }

    void _SetApiErrorFromCode(int httpCode) {
        if (httpCode == -1) {
            g_ApiError = "Connection lost.";
        } else if (httpCode == 0) {
            g_ApiError = "Network unavailable.";
        } else {
            g_ApiError = "Server error (HTTP " + tostring(httpCode) + ").";
        }
    }

    void _HandleFetchFailure(const string &in url, int httpCode, bool isInitialFetch) {
        if (S_EnableDebug) {
            trace("[Moon] Fetch failed after retries: HTTP " + tostring(httpCode));
        }

        _SetApiErrorFromCode(httpCode);

        if (S_EnableNotifications) {
            UI::ShowNotification("Moon Calendar", g_ApiError, vec4(1, 0.5, 0, 1), 3000);
        }

        // Attempt fallback recovery
        array<EventItem@>@ staleCache = null;
        if (GetCachedParsedEvents(url, staleCache, true) && staleCache !is null && staleCache.Length > 0) {
            if (S_EnableDebug) trace("[Moon] Using stale memory cache after fetch failure");
            _ApplyEvents(staleCache, false);
        } else {
            _TryApplyFileCacheForCurrentMonth(true);
        }

        _NotifyWaiters(url);
        _CleanupRequestState(url);

        // Schedule an automatic background retry
        if (!g_PendingStarts.Exists(url)) {
            if (S_EnableDebug) trace("[Moon] Scheduling automatic retry for: " + url);
            sleep(2000);
            StartFetchCoroutine(url, isInitialFetch);
        }
    }


    // =========================================================================
    // Fetch Execution & Coroutine Management
    // =========================================================================

    void StartFetchCoroutine(const string &in url, bool isInitial) {
        if (ShouldDebounce(url)) {
            if (!isInitial) {
                _QueueCalendarFetch(url);
            }
            return;
        }
        _InitAndStartFetch(url, isInitial, null);
    }

    // Background refresh when usable data is already on screen: it must not
    // flip the footer to "Updating..." on a month switch.
    void StartFetchCoroutineSilent(const string &in url) {
        if (ShouldDebounce(url)) {
            _QueueCalendarFetch(url);
            return;
        }
        _InitAndStartFetch(url, false, null, true);
    }

    void StartFetchCoroutineWithHandler(const string &in url, bool isInitial, FetchSuccessHandler@ handler) {        if (ShouldDebounce(url)) {
            if (!isInitial) {
                _QueueCalendarFetch(url);
            }
            return;
        }
        _InitAndStartFetch(url, isInitial, handler);
    }

    void _InitAndStartFetch(const string &in url, bool isInitial, FetchSuccessHandler@ handler,
                            bool silent = false) {
        // Never start a second request for a URL that is already pending or in
        // flight. A new request bumps g_FetchRequestID, which makes the running
        // coroutine discard its own result - repeated auto-refreshes used to
        // livelock that way and the view kept showing stale cache data forever.
        if (g_PendingStarts.Exists(url) || g_InFlightRequests.Exists(url)) {
            if (S_EnableDebug) trace("[Moon] Coalesced duplicate start: " + url);
            return;
        }

        FetchInternal::g_FetchRequestID++;
        uint requestID = FetchInternal::g_FetchRequestID;

        g_FetchRequestIsInitial[tostring(requestID)] = isInitial;
        if (handler !is null) {
            g_FetchHandlers[tostring(requestID)] = handler;
        }

        dictionary args;
        args["url"]            = url;
        args["isInitialFetch"] = isInitial;
        args["requestID"]      = requestID;
        args["silent"]         = silent;

        int64 nowMs = int64(Time::Stamp) * 1000;
        g_PendingStarts[url] = true;
        
        FetchInternal::g_LastGlobalFetchStartMs = nowMs;
        FetchInternal::g_LastGlobalFetchUrl     = url;

        startnew(FetchCoroutine, args);
    }

    void ClearHandlers() {
        g_FetchHandlers.DeleteAll();
    }

    bool UnpackFetchArgs(dictionary@ args, string &out url, bool &out isInitialFetch,
                         uint &out requestID, bool &out silent) {
        if (args is null) return false;
        if (!args.Exists("url") || !args.Exists("requestID")) return false;

        url            = string(args["url"]);
        isInitialFetch = args.Exists("isInitialFetch") ? bool(args["isInitialFetch"]) : false;
        requestID      = uint(args["requestID"]);
        silent         = args.Exists("silent") ? bool(args["silent"]) : false;
        
        return true;
    }


    // =========================================================================
    // Public Fetch Entry Points
    // =========================================================================

    void FetchLatestData() {
        if (!S_EnableMoon) return;

        // Always fetch from the 1st of the month currently on screen, so the
        // periodic poll cannot replace the visible month with a different one.
        StartFetchCoroutine(GetCurrentCalendarUrl(), true);
    }

    void FetchForCalendarView() {
        string url = GetCurrentCalendarUrl();

        int year = 0, month = 0;
        ResolveCalendarMonth(year, month);

        bool monthChanged = (year != g_LastFetchedYear || month != g_LastFetchedMonth);

        // 1. Cached data for the selected month first. A revisited month is
        // served instantly from memory or file cache - no "Loading events..."
        // flash and no network round trip while a fresh fetch is not needed.
        if (_TryApplyMemoryCache(url, true)) {
            return;
        }
        if (_TryApplyFileCacheForCurrentMonth(false)) {
            StartFetchCoroutineSilent(url);
            return;
        }

        // 2. Nothing cached: show nothing while the fetch runs. Painting the
        // approximate local table first only to correct it a second later
        // looked broken, and the user asked for an empty state during sync.
        // The local table stays a last resort for a total network failure.
        if (monthChanged) {
            _ClearCurrentCalendarEvents();
        }

        // 3. Background refresh (or an explicit error when the network is off).
        if (S_EnableMoon) {
            StartFetchCoroutineSilent(url);
        } else {
            g_ApiError = "Network disabled.";
        }
    }

    /*
     * Manual refresh keeps current month selected but clears failure cooldown state first.
     */
    void RefreshCalendarData() {
        // Clear consecutive failures to allow fresh retry
        FetchInternal::g_ConsecutiveFailures = 0;
        FetchInternal::g_LastFailureMs       = 0;
        
        FetchForCalendarView();
    }

    /*
     * Background auto-retry keeps the calendar alive after temporary connectivity issues.
     */
    void AutoRetryFailedFetches() {
        if (!FetchInternal::g_AutoRetryEnabled) return;
        if (!S_EnableMoon) return;
        
        int64 nowMs = int64(Time::Stamp) * 1000;
        
        // Rate-limit auto-retries
        if (nowMs - FetchInternal::g_LastAutoRetryMs < FetchInternal::AUTO_RETRY_INTERVAL_MS) return;

        FetchInternal::g_LastAutoRetryMs = nowMs;

        // Only retry if we have SOME failures but haven't completely exceeded the failure limit
        if (FetchInternal::g_ConsecutiveFailures > 0 && FetchInternal::g_ConsecutiveFailures < FetchInternal::MAX_CONSECUTIVE_FAILURES) {
            if (g_UIState.CalYear != 0 && g_UIState.CalMonth != 0) {
                string url = GetCurrentCalendarUrl();
                
                if (!g_PendingStarts.Exists(url) && !g_InFlightRequests.Exists(url)) {
                    if (S_EnableDebug) trace("[Moon] Auto-retry fetch for: " + url);
                    StartFetchCoroutine(url, false);
                }
            }
        }
    }


    // =========================================================================
    // Network Layer Operations
    // =========================================================================

    /*
     * Performs HTTP request with capped exponential backoff logic.
     */
    bool FetchWithAutoRetry(const string &in url, string &out outBody) {
        int   lastCode             = -1;
        int64 retryStartTime       = int64(Time::Stamp) * 1000;
        int   attempt              = 0;
        int   consecutiveNetErrors = 0;

        while (attempt <= FetchInternal::MAX_RETRY_ATTEMPTS) {
            
            // Handle massive consecutive failure cooldown
            if (FetchInternal::g_ConsecutiveFailures >= FetchInternal::MAX_CONSECUTIVE_FAILURES) {
                int64 cooldownMs       = 30 * 1000; // 30s cooldown
                int64 timeSinceFailure = (int64(Time::Stamp) * 1000) - FetchInternal::g_LastFailureMs;
                
                if (timeSinceFailure < cooldownMs) {
                    if (S_EnableDebug) trace("[Moon] Cooldown after consecutive failures: " + tostring(cooldownMs - timeSinceFailure) + "ms");
                    sleep(int(cooldownMs - timeSinceFailure));
                }
            }

            // Execute Request
            Net::HttpRequest@ req = Net::HttpGet(url);
            while (!req.Finished()) yield();

            lastCode    = req.ResponseCode();
            string body = req.String();

            if (lastCode == 200) {
                // Success - Reset failure trackers
                FetchInternal::g_ConsecutiveFailures = 0;
                outBody = body;
                return true;
            }

            // Track Failure
            FetchInternal::g_ConsecutiveFailures++;
            FetchInternal::g_LastFailureMs = int64(Time::Stamp) * 1000;

            bool isRetryable = (lastCode == -1 || lastCode == 0 || lastCode == 429 || lastCode >= 500);

            if (!isRetryable && lastCode >= 400 && lastCode < 500) {
                if (S_EnableDebug) trace("[Moon] Non-retryable HTTP " + lastCode);
                break;
            }

            // Calculate Backoff
            int backoffMs;
            if (lastCode == -1 || lastCode == 0) {
                // Network error - Steeper Backoff
                backoffMs = FetchInternal::RETRY_SLEEP_MS * int(Math::Pow(3, consecutiveNetErrors));
                consecutiveNetErrors++;
            } else {
                // Server error / Rate Limit - Standard Backoff
                backoffMs = FetchInternal::RETRY_SLEEP_MS * int(Math::Pow(FetchInternal::RETRY_BACKOFF_BASE, attempt));
            }

            // Total Time Capping
            int64 elapsedMs = (int64(Time::Stamp) * 1000) - retryStartTime;
            if (elapsedMs + backoffMs > FetchInternal::MAX_TOTAL_RETRY_MS) {
                if (S_EnableDebug) trace("[Moon] Max retry time exceeded");
                break;
            }

            if (S_EnableDebug) {
                string status = (lastCode == -1 || lastCode == 0) ? "network error" : "HTTP " + tostring(lastCode);
                trace("[Moon] Retry " + tostring(attempt + 1) + " after " + status + " (backoff: " + tostring(backoffMs) + "ms)");
            }

            sleep(backoffMs);
            attempt++;
        }

        outBody = "";
        return false;
    }

    string FetchResponseWithRetries(const string &in url, int &out outCode) {
        
        // Check Raw Body Cache First
        string cachedBody;
        if (GetCachedResponse(url, cachedBody)) {
            outCode = 200;
            return cachedBody;
        }

        // Attempt Network Request
        string body;
        if (FetchWithAutoRetry(url, body)) {
            SetCachedResponse(url, body);
            outCode = 200;
            return body;
        }

        outCode = -1; // Indicate failure
        return "";
    }


    // =========================================================================
    // Core Background Worker (Coroutine)
    // =========================================================================

    void FetchCoroutine(ref@ args_ref) {
        dictionary@ args = cast<dictionary>(args_ref);
        
        string url;
        bool   isInitialFetch = false;
        uint   requestID      = 0;
        bool   silent         = false;

        if (!UnpackFetchArgs(args, url, isInitialFetch, requestID, silent)) {
            error("[Moon] Invalid args for FetchCoroutine");
            return;
        }

        _ClearPendingStart(url);
        if (!isInitialFetch && !silent) {
            g_IsLoading = true;
            g_IsLoadingSinceMs = int64(Time::Now);
        }

        // Only the month currently on screen may update the visible event list.
        // The old "|| isInitialFetch" let a startup/poll fetch for a different
        // month overwrite the month the user had already navigated to, leaving
        // that view empty.
        bool isCurrentCalendarRequest = (url == GetCurrentCalendarUrl());
        if (!isCurrentCalendarRequest) {
            _FinishFetchState(isInitialFetch);
            _FlushQueuedCalendarFetch();
            return;
        }

        // ---------------------------------------------------------
        // 1. Fast Path: Memory Cache
        // ---------------------------------------------------------
        array<EventItem@>@ cachedParsed = null;
        bool isFreshCache = GetCachedParsedEvents(url, cachedParsed, true);

        // Only trust a cache entry that really covers the month of this URL.
        // A poisoned entry (events of another month stored under this key by
        // an old cross-month response) used to be applied blindly here and
        // left the calendar empty, because its events are dated another year.
        int reqYear = 0, reqMonth = 0;
        ResolveCalendarMonth(reqYear, reqMonth);
        if (cachedParsed !is null && cachedParsed.Length > 0 &&
            !EventsCoverMonth(cachedParsed, reqYear, reqMonth)) {
            g_ParsedCacheEvents.Delete(url);
            g_ParsedCacheTs.Delete(url);
            @cachedParsed = null;
        }

        if (cachedParsed !is null && cachedParsed.Length > 0) {
            if (S_EnableDebug) {
                string cacheType = isFreshCache ? "fresh" : "stale";
                trace("[Moon] " + cacheType + " cache hit: " + url + " (" + cachedParsed.Length + " events)");
            }

            if (requestID != FetchInternal::g_FetchRequestID) {
                _FinishFetchState(isInitialFetch);
                _FlushQueuedCalendarFetch();
                return;
            }

            UpdateEventsAndCache(cachedParsed, false);
            _FinishFetchState(isInitialFetch);

            if (isInitialFetch) HandleInitialFetchSuccess();
            else HandleCalendarFetchSuccess();

            // Schedule background refresh if the data we presented was stale
            if (!isFreshCache && !g_PendingStarts.Exists(url)) {
                sleep(1000);
                StartFetchCoroutine(url, isInitialFetch);
            }
            return;
        }

        // ---------------------------------------------------------
        // 2. Coalesce Concurrent Requests
        // ---------------------------------------------------------
        if (g_InFlightRequests.Exists(url)) {
            array<uint>@ waitList = cast<array<uint>@>(g_InFlightRequests[url]);
            
            if (waitList is null) {
                g_InFlightRequests[url] = array<uint>();
            }
            
            cast<array<uint>@>(g_InFlightRequests[url]).InsertLast(requestID);
            
            if (S_EnableDebug) trace("[Moon] Joined in-flight: " + url);
            return;
        }

        // ---------------------------------------------------------
        // 3. Network Fetch
        // ---------------------------------------------------------
        if (S_EnableDebug) trace("[Moon] Network fetch: " + url);
        
        g_InFlightRequests[url] = array<uint>();
        cast<array<uint>@>(g_InFlightRequests[url]).InsertLast(requestID);

        int    httpCode = -1;
        string body     = "";
        int year = 0, month = 0;
        ResolveCalendarMonth(year, month);

        // USNO only serves dates up to 2100. Asking it for 2101+ just burns
        // the retry backoff before failing, so go straight to the tables.
        if (year <= 2100) {
            body = FetchResponseWithRetries(url, httpCode);
            if (httpCode == 200) g_DataSource = "USNO";
        }

        // Second source: NASA's published phase table (exact UT, 2001-2100).
        // Skipped past 2100: the table simply has no rows there.
        if ((httpCode != 200 || body.Length == 0) && year <= 2100) {
            int tableCode = -1;
            string tableRaw = FetchFallbackOnce(FetchInternal::NASA_PHASES_URL, tableCode);
            if (tableCode == 200) {
                string tableBody = ConvertNasaTablePage(tableRaw, year, month);
                if (tableBody.Length > 0) {
                    body = tableBody;
                    httpCode = 200;
                    g_DataSource = "NASA phase table";
                    g_ApiError = "";
                    if (S_EnableDebug) trace("[Moon] NASA phase table used for " +
                                             tostring(year) + "-" + tostring(month));
                }
            }
        }

        // AstroPixels (Fred Espenak) publishes the same fixed-column table in
        // Universal Time for 2101-2500, so it is preferred over JPL for those
        // years.
        if (httpCode != 200 || body.Length == 0) {
            string astroUrl = AstroPixelsUrl(year);
            if (astroUrl.Length > 0) {
                int astroCode = -1;
                string astroRaw = FetchFallbackOnce(astroUrl, astroCode);
                if (astroCode == 200) {
                    string astroBody = ConvertNasaTablePage(astroRaw, year, month);
                    if (astroBody.Length > 0) {
                        body = astroBody;
                        httpCode = 200;
                        g_DataSource = "AstroPixels";
                        g_ApiError = "";
                        if (S_EnableDebug) trace("[Moon] AstroPixels used for " +
                                                 tostring(year) + "-" + tostring(month));
                    }
                }
            }
        }

        // NASA JPL Horizons ecliptic longitudes: last network fallback for
        // years the published tables do not cover (outside 2101-2500). For
        // 2101-2500 the local Meeus calculation is faster and closer to the
        // published times than the 15-minute Horizons sampling, so a table
        // fetch that fails goes straight to the local table.
        if ((year < 2101 || year > 2500) && (httpCode != 200 || body.Length == 0)) {
            string moonUrl = BuildNasaUrl(year, month, 301);
            string sunUrl  = BuildNasaUrl(year, month, 10);
            int moonCode = -1;
            int sunCode  = -1;
            string moonRaw = FetchFallbackOnce(moonUrl, moonCode);
            string sunRaw  = FetchFallbackOnce(sunUrl, sunCode);
            if (moonCode == 200 && sunCode == 200) {
                string nasaBody = ConvertNasaJplPhaseData(moonRaw, sunRaw);
                if (nasaBody.Length > 0) {
                    body = nasaBody;
                    httpCode = 200;
                    g_DataSource = "NASA JPL Horizons";
                    if (S_EnableDebug) trace("[Moon] NASA Horizons used: " + moonUrl);
                }
            }
        }

        // Both network sources failed or gave no phases: calculate locally.
        if (httpCode != 200 || body.Length == 0) {
            Json::Value local = BuildLocalPhaseData(year, month);
            body = Json::Write(local);
            httpCode = 200;
            g_ApiError = "";
            g_DataSource = "Local calculation (fallback)";
            if (S_EnableDebug) trace("[Moon] Local phase calculation used for " +
                                     tostring(year) + "-" + tostring(month));
        }

        // Ignore obsolete responses: a newer request superseded this one, or
        // the player navigated to another month while it was in flight. The
        // URL check matters because navigating to a month that is already
        // cached does not start a new fetch, so the request id never changes -
        // without it the slow response overwrote the visible month and was
        // cached under a URL it does not belong to.
        if (requestID != FetchInternal::g_FetchRequestID ||
            url != GetCurrentCalendarUrl()) {
            _CleanupRequestState(url);
            _FinishFetchState(isInitialFetch);
            _FlushQueuedCalendarFetch();
            return;
        }
        
        _FinishFetchState(isInitialFetch);

        if (httpCode != 200) {
            if (!isInitialFetch && url != GetCurrentCalendarUrl()) {
                _CleanupRequestState(url);
                _FlushQueuedCalendarFetch();
                return;
            }
            _HandleFetchFailure(url, httpCode, isInitialFetch);
            _FlushQueuedCalendarFetch();
            return;
        }

        // ---------------------------------------------------------
        // 4. Parse & Finalize
        // ---------------------------------------------------------
        Json::Value@ root;
        try { 
            @root = Json::Parse(body); 
        } catch {
            string preview = body.Length > 200 ? body.SubStr(0, 200) + "..." : body;
            error(Moon::kLogTag + " JSON parse error: " + preview);
            
            _NotifyWaiters(url);
            _CleanupRequestState(url);
            _FlushQueuedCalendarFetch();
            
            if (S_EnableNotifications) {
                UI::ShowNotification("Moon Calendar Error", "Invalid server data", vec4(1, 0, 0, 1), 6000);
            }
            return;
        }

        ProcessApiResponse(root, isInitialFetch);
        SetCachedParsedEvents(url, g_Events);
        
        _NotifyWaiters(url);
        _CleanupRequestState(url);
        _FlushQueuedCalendarFetch();
    }


    // =========================================================================
    // Success & Handler Callbacks
    // =========================================================================

    void _NotifyWaiters(const string &in url) {
        if (!g_InFlightRequests.Exists(url)) return;

        array<uint>@ waitList = cast<array<uint>@>(g_InFlightRequests[url]);
        
        if (waitList is null) { 
            g_InFlightRequests.Delete(url); 
            return; 
        }

        for (uint i = 0; i < waitList.Length; i++) {
            uint   waiterID      = waitList[i];
            string key           = tostring(waiterID);
            bool   waiterInitial = g_FetchRequestIsInitial.Exists(key) ? bool(g_FetchRequestIsInitial[key]) : false;

            if (g_FetchHandlers.Exists(key)) {
                FetchSuccessHandler@ h = cast<FetchSuccessHandler>(g_FetchHandlers[key]);
                if (h !is null) {
                    try { 
                        h(@g_Events, waiterInitial); 
                    } catch { 
                        warn("[Moon] Waiter handler exception"); 
                    }
                }
                g_FetchHandlers.Delete(key);
            }
            g_FetchRequestIsInitial.Delete(key);
        }
        
        g_InFlightRequests.Delete(url);
    }


    // =========================================================================
    // API Response Processing & Formatting
    // =========================================================================

    /*
     * Parses raw JSON response into EventItem objects, skipping invalid entries
     * and deduplicating by ID.
     */
    void ParsePhaseData(Json::Value@ root, array<EventItem@>@ local_events) {
        if (root is null || !root.HasKey("phasedata") || root["phasedata"].GetType() != Json::Type::Array) return;

        Json::Value@ phaseDataArray = root["phasedata"];
        dictionary   seenIds;

        for (uint i = 0; i < phaseDataArray.Length; i++) {
            auto@ row = phaseDataArray[i];
            
            // Validate Structure
            if (!row.HasKey("phase") || !row.HasKey("year") || !row.HasKey("month") || !row.HasKey("day")) continue;

            string phase   = string(row["phase"]);
            int    Y       = int(row["year"]);
            int    M       = int(row["month"]);
            int    D       = int(row["day"]);
            string timeStr = row.HasKey("time") ? string(row["time"]) : "00:00:00";
            
            // Extract Time
            int h = 0, m = 0, s = 0;
            if (!Helpers::ParseTimeString(timeStr, h, m, s)) {
                warn(Moon::kLogTag + " Unrecognized time: '" + timeStr + "'");
            }

            int64 epochSec = Helpers::StampFromUTC(Y, M, D, h, m, s);
            if (epochSec <= 0) continue;

            // Build Event
            EventItem@ e = EventItem();
            e.id = Moon::PhaseAbbrev(phase) + "-" + tostring(epochSec);
            
            if (seenIds.Exists(e.id)) continue;
            seenIds[e.id] = true;

            e.title   = Moon::PhaseDisplayTitle(phase);
            e.startMs = epochSec * 1000;
            
            local_events.InsertLast(e);
        }
    }

    void ProcessApiResponse(Json::Value@ root, bool isInitialFetch) {
        array<EventItem@> parsedEvents;
        ParsePhaseData(root, parsedEvents);

        // A payload that does not cover the visible month (short forecast
        // horizon, trimmed server response) must not shrink the calendar to a
        // single day: top it up from the deterministic local table instead.
        int year = 0, month = 0;
        ResolveCalendarMonth(year, month);

        if (!EventsCoverMonth(parsedEvents, year, month)) {
            Json::Value localPayload = BuildLocalPhaseData(year, month);
            array<EventItem@> localEvents;
            ParsePhaseData(localPayload, localEvents);

            if (EventsCoverMonth(localEvents, year, month)) {
                if (S_EnableDebug) {
                    trace("[Moon] Payload too thin for " + tostring(year) + "-" + tostring(month) +
                          " (" + tostring(int(parsedEvents.Length)) + " events), using local phases");
                }
                parsedEvents = localEvents;
            }
        }

        if (parsedEvents.Length == 0) {
            warn("[Moon] No valid events in API response");
            if (S_EnableNotifications) {
                UI::ShowNotification("Moon Calendar", "No moon phases found", vec4(1, 1, 0, 1), 5000);
            }
            return;
        }
        
        UpdateEventsAndCache(parsedEvents);
        
        if (isInitialFetch) HandleInitialFetchSuccess();
        else HandleCalendarFetchSuccess();
    }

    /*
     * Replaces the visible event list, optionally persists it, 
     * then rebuilds the per-day lookup cache.
     */
    void UpdateEventsAndCache(const array<EventItem@>@ local_events, bool persistToFile = true) {
        
        if (local_events is null) {
            g_Events = array<EventItem@>();
        } else {
            g_Events = local_events;
        }

        if (S_EnableDebug) {
            trace("[Moon] UpdateEventsAndCache: incoming=" + tostring(local_events is null ? 0 : local_events.Length));
            trace("[Moon] UpdateEventsAndCache: g_Events=" + tostring(g_Events.Length));
        }

        // Debug dump of first few events
        if (S_EnableDebug && g_Events.Length > 0) {
            int limit = g_Events.Length < 5 ? int(g_Events.Length) : 5;
            for (int di = 0; di < limit; di++) {
                auto@ ev = g_Events[uint(di)];
                if (ev is null) { 
                    trace("[Moon] EventDump idx=" + tostring(di) + " <null>"); 
                    continue; 
                }
                
                int Y, M, D, h, m, s;
                TimeUtils::UtcYMDHMSFromMs(ev.startMs, Y, M, D, h, m, s);
                
                string dt = tostring(Y) + "-" + TimeUtils::Two(M) + "-" + TimeUtils::Two(D) + " " +
                            TimeUtils::Two(h) + ":" + TimeUtils::Two(m) + ":" + TimeUtils::Two(s);
                            
                trace("[Moon] EventDump idx=" + tostring(di) + " id=" + ev.id + " date=" + dt + " title=\"" + ev.title + "\"");
            }
        }

        // Update last fetched timestamp
        if (g_UIState.CalYear != 0 && g_UIState.CalMonth != 0) {
            g_LastFetchedYear  = g_UIState.CalYear;
            g_LastFetchedMonth = g_UIState.CalMonth;
        }

        // File persistence
        if (persistToFile && g_UIState.CalYear != 0 && g_UIState.CalMonth != 0 && g_Events.Length > 0) {
            try { 
                SaveToFileCache(g_UIState.CalYear, g_UIState.CalMonth, g_Events); 
            } catch {}
        }

        RebuildMonthEventCache();
    }

    void HandleInitialFetchSuccess() {
        if (S_EnableDebug) trace("[Moon] Initial fetch: " + g_Events.Length + " events");
        
        if (!g_InitialNotificationsShown) {
            Notifications::ShowStartupNotifications();
            g_InitialNotificationsShown = true;
        }
    }

    void HandleCalendarFetchSuccess() {
        g_LastFetchedYear  = g_UIState.CalYear;
        g_LastFetchedMonth = g_UIState.CalMonth;
        
        if (S_EnableDebug) {
            trace("[Moon] Calendar fetch: " + g_UIState.CalYear + "-" + g_UIState.CalMonth + " (" + g_Events.Length + " events)");
        }
    }

    // Keep the following month's phases available so notifications still work
    // at month end, when the visible month has no upcoming events left.
    void RefreshUpcomingMonth() {
        startnew(FetchUpcomingMonthCoroutine);
    }

    void FetchUpcomingMonthCoroutine() {
        int year = 0, month = 0;
        ResolveCalendarMonth(year, month);
        int nextYear = year;
        int nextMonth = month + 1;
        if (nextMonth > 12) { nextMonth = 1; nextYear++; }

        string body = "";
        int tableCode = -1;
        string tableRaw = FetchFallbackOnce(FetchInternal::NASA_PHASES_URL, tableCode);
        if (tableCode == 200) {
            body = ConvertNasaTablePage(tableRaw, nextYear, nextMonth);
        }
        if (body.Length == 0) {
            body = Json::Write(BuildLocalPhaseData(nextYear, nextMonth));
        }

        Json::Value@ root = null;
        try { @root = Json::Parse(body); } catch { return; }
        if (root is null) return;

        array<EventItem@> parsed;
        ParsePhaseData(root, parsed);
        if (parsed.Length > 0) {
            g_UpcomingEvents = parsed;
            if (S_EnableDebug) {
                trace("[Moon] Upcoming month phases: " + tostring(nextYear) + "-" +
                      tostring(nextMonth) + " (" + tostring(parsed.Length) + " events)");
            }
        }
    }
}
