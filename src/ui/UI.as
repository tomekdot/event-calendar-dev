/*
 * Renders the plugin's menu in the main application menu bar.
 * Provides options to toggle UI windows.
 */
void RenderMenu() {
    // Only show the entry in the Plugins dropdown when it is NOT already shown on the
    // main menu bar (RenderMenuMain). This avoids a duplicate "Event Calendar" entry
    // while always leaving exactly one way to open the window.
    if (S_ShowCalendarInMainMenu) return;

    // Single top-level menu item that toggles the calendar window.
    if (UI::MenuItem(Icons::CalendarO + " " + "Event Calendar", "", g_UIState.ShowCalendarWindow)) {
        g_UIState.ShowCalendarWindow = !g_UIState.ShowCalendarWindow;
        S_ShowCalendarOnStart = g_UIState.ShowCalendarWindow;
    }
}

/*
 * Renders the plugin's entry in Openplanet's main menu bar.
 */
void RenderMenuMain() {
    if (!S_ShowCalendarInMainMenu) return;

    if (UI::MenuItem(Icons::CalendarO + " " + "Event Calendar", "", g_UIState.ShowCalendarWindow)) {
        g_UIState.ShowCalendarWindow = !g_UIState.ShowCalendarWindow;
        S_ShowCalendarOnStart = g_UIState.ShowCalendarWindow;
    }
}

/*
 * Theme helpers. The Obsidian theme uses the same matte carbon shell and light
 * text as the GoalAdvent 2026 dashboard; moon-phase colours stay as they are.
 */
bool GalaxyTheme() {
    return S_Theme == ETheme::Galaxy;
}

bool ClassicTheme() {
    return S_Theme == ETheme::Classic;
}

bool ObsidianTheme() {
    return !ClassicTheme() && !GalaxyTheme();
}

float ButtonAlpha() {
    float a = S_ButtonOpacity;
    if (a < 0.05f) a = 0.05f;
    if (a > 0.60f) a = 0.60f;
    return a;
}

float GlassAlpha() {
    float a = S_GlassOpacity;
    if (a < 0.15f) a = 0.15f;
    if (a > 0.80f) a = 0.80f;
    return a;
}

// Obsidian keeps its matte carbon card palette regardless of the button colour
// setting - that setting is dedicated to the Galaxy glass look.
vec4 ObsidianBase()   { return vec4(0.11, 0.11, 0.14, 1.0); }
vec4 ObsidianHover()  { return vec4(0.17, 0.17, 0.21, 1.0); }
vec4 ObsidianActive() { return vec4(0.21, 0.21, 0.26, 1.0); }

vec4 ButtonBase() {
    if (ObsidianTheme()) return ObsidianBase();
    vec4 c = S_ButtonColour;
    if (GalaxyTheme()) c.w = ButtonAlpha();
    return c;
}

vec4 ButtonHover() {
    if (ObsidianTheme()) return ObsidianHover();
    if (GalaxyTheme()) {
        // Galaxy reuses the configured button colour for hover and active,
        // keeping only the frosted alpha instead of the separate palette.
        vec4 c = S_ButtonColour;
        c.w = ButtonAlpha() + 0.06f;
        return c;
    }
    return S_ButtonHoverColour;
}

vec4 ButtonActive() {
    if (ObsidianTheme()) return ObsidianActive();
    if (GalaxyTheme()) {
        vec4 c = S_ButtonColour;
        c.w = ButtonAlpha() + 0.10f;
        return c;
    }
    return S_ButtonActiveColour;
}

vec4 ButtonText() {
    return S_ButtonTextColour;
}

// Cycling dots make a long fetch visibly alive instead of looking frozen.
string AnimatedStatus(const string &in base) {
    int step = int((Time::Now / 350) % 4);
    string dots;
    for (int i = 0; i < step; i++) dots += ".";
    while (dots.Length < 3) dots += " ";
    return base + dots;
}

// The loading text only earns its place when the fetch is actually slow:
// showing it for a fast request just flashes the window. Five seconds is the
// threshold the user asked for.
bool ShowLoadingText() {
    if (!g_IsLoading || !g_Events.IsEmpty()) return false;
    if (g_IsLoadingSinceMs <= 0) return true;
    return (int64(Time::Now) - g_IsLoadingSinceMs) > 5000;
}

bool ThemedButton(const string &in label, vec2 size) {
    // Classic uses the stock Openplanet colours - push nothing.
    if (ClassicTheme()) return UI::Button(label, size);
    UI::PushStyleColor(UI::Col::Button, ButtonBase());
    UI::PushStyleColor(UI::Col::ButtonHovered, ButtonHover());
    UI::PushStyleColor(UI::Col::ButtonActive, ButtonActive());
    UI::PushStyleColor(UI::Col::Text, ButtonText());
    bool clicked = UI::Button(label, size);
    UI::PopStyleColor(4);
    return clicked;
}

/*
 * Main rendering router, called every frame to draw the plugin's UI.
 * It decides which windows to render based on the current UI state.
 */
void RenderInterface() {
    if (g_UIState.ShowCalendarWindow) {
        RenderCalendarWindow();
    }

    // Combined About & Support window controlled via settings
    if (S_ShowAboutSupport) {
        RenderAboutSupportWindow();
    }

    // This acts as a one-shot trigger. When the setting is changed to true,
    // play the sound once and immediately reset the flag to false.
    if (S_MoonTestSound) {
        S_MoonTestSound = false;
        PlayTestSound();
    }
}

/*
 * Renders the header of the calendar window, including month/year navigation buttons.
 */
void RenderCalendarHeader() {
    bool dateChanged = false;

    auto  fp   = UI::GetStyleVarVec2(UI::StyleVar::FramePadding);
    float btnH = UI::GetTextLineHeight() + fp.y * 2.0f;

    // Use a table with 5 stretchable columns so each button reacts to window shrinking.
    // The center column (date display) is given more weight to prevent month name truncation.
    if (UI::BeginTable("CalendarHeaderTable", 5)) {
        UI::TableSetupColumn("PrevYear", UI::TableColumnFlags::WidthStretch, 0.10f);
        UI::TableSetupColumn("PrevMonth", UI::TableColumnFlags::WidthStretch, 0.10f);
        UI::TableSetupColumn("CenterDate", UI::TableColumnFlags::WidthStretch, 0.60f);
        UI::TableSetupColumn("NextMonth", UI::TableColumnFlags::WidthStretch, 0.10f);
        UI::TableSetupColumn("NextYear", UI::TableColumnFlags::WidthStretch, 0.10f);

        UI::TableNextRow();

        // 1. Year and Month backward
        UI::TableSetColumnIndex(0);
        if (ThemedButton("<<", vec2(-1, btnH))) {
            g_UIState.CalYear--;
            dateChanged = true;
        }

        UI::TableSetColumnIndex(1);
        if (ThemedButton("<", vec2(-1, btnH))) {
            g_UIState.CalMonth--;
            if (g_UIState.CalMonth < 1) {
                g_UIState.CalMonth = 12;
                g_UIState.CalYear--;
            }
            dateChanged = true;
        }

        // 2. Month Year display. Clicking jumps back to today's month.
        UI::TableSetColumnIndex(2);
        if (ThemedButton(UIHelpers::GetMonthName(g_UIState.CalMonth) + " " + tostring(g_UIState.CalYear), vec2(-1, btnH))) {
            Time::Info tm = Time::Parse(Time::Stamp);
            g_UIState.CalYear = tm.Year;
            g_UIState.CalMonth = tm.Month;
            g_UIState.SelectedDay = tm.Day;
            g_UIState.LastDateChangeMs = Time::Now;
            dateChanged = true;
        }
        UI::SetItemTooltip("Jump to today's month.");

        // 3. Month and Year forward
        UI::TableSetColumnIndex(3);
        if (ThemedButton(">", vec2(-1, btnH))) {
            g_UIState.CalMonth++;
            if (g_UIState.CalMonth > 12) {
                g_UIState.CalMonth = 1;
                g_UIState.CalYear++;
            }
            dateChanged = true;
        }

        // 4. Year forward
        UI::TableSetColumnIndex(4);
        if (ThemedButton(">>", vec2(-1, btnH))) {
            g_UIState.CalYear++;
            dateChanged = true;
        }

        UI::EndTable();
    }

    if (dateChanged) {
        g_UIState.LastDateChangeMs = Time::Now;
        Fetch::FetchForCalendarView();
    }
}

/*
 * Renders the main grid of days for the currently selected month.
 */
void RenderCalendarGrid() {
    // No table borders: the default ImGui table border colour is a bright blue stripe in this build. Day buttons carry their own outlines.
    if (!UI::BeginTable("CalendarGrid", 7, UI::TableFlags::None)) return;

    auto  fp      = UI::GetStyleVarVec2(UI::StyleVar::FramePadding);
    float btnH    = UI::GetTextLineHeight() + fp.y * 2.0f;
    float dayBtnH = btnH;

    // Setup table headers with day names
    const string[] days = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"};
    for (uint i = 0; i < days.Length; i++) {
        UI::TableSetupColumn(days[i]);
    }
    UI::TableHeadersRow();

    int daysInMonth    = UIHelpers::GetDaysInMonth(g_UIState.CalYear, g_UIState.CalMonth);
    int firstDayOfWeek = UIHelpers::GetDayOfWeek(g_UIState.CalYear, g_UIState.CalMonth, 1);

    // Keep a live "today" marker even when the user browses other months, so
    // opening the calendar always shows which day is the current one.
    Time::Info today = Time::Parse(Time::Stamp);

    int dayCounter = 1;
    for (int row = 0; row < 6; row++) {
        if (dayCounter > daysInMonth) break; // Stop if we've rendered all days
        
        UI::TableNextRow();
        for (int col = 0; col < 7; col++) {
            UI::TableSetColumnIndex(col);

            // Skip rendering for empty cells before the 1st day or after the last day.
            bool isCellEmpty = (row == 0 && col < firstDayOfWeek) || (dayCounter > daysInMonth);
            if (isCellEmpty) {
                continue;
            }

            string dayKey         = tostring(dayCounter);
            bool   hasEvent       = g_MonthEventCache.Exists(dayKey);
            bool   isSelected     = (dayCounter == g_UIState.SelectedDay);
            bool   isToday        = (today.Year == g_UIState.CalYear &&
                                     today.Month == g_UIState.CalMonth &&
                                     today.Day == dayCounter);
            array<EventItem@>@ dayList = null;
            if (hasEvent) {
                @dayList = cast<array<EventItem@>@>(g_MonthEventCache[dayKey]);
            }
            bool   hasPhase       = (dayList !is null && dayList.Length > 0);
            vec4   labelColour    = isToday ? vec4(1.0, 1.0, 1.0, 1.0) : ButtonText();
            int    colorPushes    = 0;

            // The phase colour always wins for the button background. A dark
            // New Moon tile must stay recognisable even when the day is also
            // selected or is today; selection/today use a border instead.
            if (hasPhase) {
                vec4 phase = Moon::PhaseColorForTitleLower(dayList[0].title);
                UI::PushStyleColor(UI::Col::Button, phase);
                UI::PushStyleColor(UI::Col::ButtonHovered,
                                   vec4(phase.x + 0.10, phase.y + 0.10, phase.z + 0.10, phase.w));
                UI::PushStyleColor(UI::Col::ButtonActive, phase);
                UI::PushStyleColor(UI::Col::Text, labelColour);
                colorPushes = 4;
            } else if (!ClassicTheme()) {
                UI::PushStyleColor(UI::Col::Button, isSelected ? ButtonActive() : ButtonBase());
                UI::PushStyleColor(UI::Col::ButtonHovered, ButtonHover());
                UI::PushStyleColor(UI::Col::ButtonActive, ButtonActive());
                UI::PushStyleColor(UI::Col::Text, labelColour);
                colorPushes = 4;
            } else if (isToday) {
                UI::PushStyleColor(UI::Col::Text, labelColour);
                colorPushes = 1;
            }

            // Today gets a thin white outline; a plain selection stays dim.
            vec4 borderColor = isToday
                ? vec4(1.0, 1.0, 1.0, 1.0)
                : (isSelected ? vec4(0.55, 0.55, 0.60, 0.80) : vec4(0.0, 0.0, 0.0, 0.0));
            UI::PushStyleColor(UI::Col::Border, borderColor);
            UI::PushStyleVar(UI::StyleVar::FrameBorderSize,
                             isToday ? 1.0f : (isSelected ? 1.0f : 0.0f));
            colorPushes++;

            // Render the day button
            if (UI::Button(dayKey, vec2(-1, dayBtnH))) {
                g_UIState.SelectedDay = dayCounter;
            }

            string tip = isToday ? "Today" : "";
            if (hasPhase) {
                if (tip.Length > 0) tip += " - ";
                tip += dayList[0].title;
            }
            if (tip.Length > 0) UI::SetItemTooltip(tip);

            // Pop exactly the style changes pushed above to keep stacks balanced.
            UI::PopStyleVar(1);
            if (colorPushes > 0) {
                UI::PopStyleColor(colorPushes);
            }

            dayCounter++;
        }
    }
    UI::EndTable();
}

/*
 * Renders a small footer at the bottom of the window for status information.
 */
void RenderCalendarFooter() {
    auto spacing = UI::GetStyleVarVec2(UI::StyleVar::ItemSpacing);
    UI::Separator();
    
    // Check if the current view matches actually fetched data
    bool isDataOutdated = (g_UIState.CalYear != g_LastFetchedYear || g_UIState.CalMonth != g_LastFetchedMonth);
    
    if (g_IsLoading) {
        string label = g_Events.IsEmpty() ? "Updating" : "Refreshing";
        UI::Text(Icons::Refresh + " " + AnimatedStatus(label));
    } else if (isDataOutdated) {
        UI::TextDisabled(Icons::ClockO + " " + AnimatedStatus("Pending Sync"));
    } else {
        UI::TextDisabled(Icons::Check + " Up to date");
    }
    if (S_ShowDataSource) {
        UI::SameLine(0, 10);
        UI::TextDisabled("Source: " + g_DataSource);
    }
}

void RenderAboutSupportContent() {
    float fontScale    = 1.0f;   // About text stays a constant size, independent of UI Size
    auto  fp           = UI::GetStyleVarVec2(UI::StyleVar::FramePadding);
    auto  spacing      = UI::GetStyleVarVec2(UI::StyleVar::ItemSpacing);
    auto  winPad       = UI::GetStyleVarVec2(UI::StyleVar::WindowPadding);
    float btnH         = UI::GetTextLineHeight() + fp.y * 2.0f;
    float footerHeight = btnH + spacing.y;

    // --- HEADER ---
    UI::Dummy(vec2(1, 4));
    UI::PushFontSize(16.0f * fontScale);
    UI::Text(Icons::CalendarO + " Event Calendar");
    UI::PopFontSize();
    UI::Separator();

    // --- SCROLLABLE CONTENT ---
    UI::BeginChild("AboutContent", vec2(0, -(footerHeight + 4.0f)), false);
    
    UI::Dummy(vec2(1, 6));
    UI::PushFontSize(16.0f * fontScale);
    UI::TextWrapped("Event Calendar displays moon phases and helps plan in-game events. It can optionally notify you about upcoming phases and supports Pursuit Channel schedule parsing");
    UI::PopFontSize();

    // --- SUPPORT SECTION ---
    UI::Dummy(vec2(1, 6));

    // Use a table with two columns: description and action button
    if (UI::BeginTable("SupportLinks", 2)) {
        UI::TableSetupColumn("Info", UI::TableColumnFlags::WidthStretch, 0.75f);
        UI::TableSetupColumn("Action", UI::TableColumnFlags::WidthFixed, 120.0f);

        // PayPal / Donate row
        UI::TableNextRow();
        UI::TableSetColumnIndex(0);
        UI::BeginGroup();
        UI::Text(Icons::Paypal + " Donate via PayPal");
        UI::TextDisabled("Help development with a small donation. Every bit helps.");
        UI::EndGroup();
        UI::TableSetColumnIndex(1);
        UI::PushStyleColor(UI::Col::Button, vec4(0.0, 0.439, 0.729, 1.0));
        UI::PushStyleColor(UI::Col::ButtonHovered, vec4(0.0, 0.357, 0.608, 1.0));
        if (ThemedButton("Open##Donate", vec2(-1, btnH))) {
            if (S_SupportDonateUrl.Length > 0) OpenBrowserURL(S_SupportDonateUrl);
            else UI::ShowNotification("Event Calendar", "No donation link available!", vec4(0.8, 0.4, 0.4, 1.0), 3000);
        }
        if (UI::IsItemHovered()) {
            string label   = "Open donation link:";
            string url     = S_SupportDonateUrl.Length > 0 ? S_SupportDonateUrl : "(no link configured)";
            float  lw      = UI::MeasureString(label).x;
            float  uw      = UI::MeasureString(url).x;
            float  desired = lw + uw + 40.0f;
            int    w       = int(Math::Max(200.0f, Math::Min(desired, 800.0f)));
            UI::SetNextWindowSize(w, 0, UI::Cond::Always);
            UI::BeginTooltip();
            UI::TextDisabled(label); UI::SameLine();
            UI::TextWrapped(url);
            UI::EndTooltip();
        }
        UI::PopStyleColor(2);
        

        // GitHub row
        UI::TableNextRow();
        UI::TableSetColumnIndex(0);
        UI::BeginGroup();
        UI::Text(Icons::Github + " Project on GitHub");
        UI::TextDisabled("Browse source, report issues or contribute on GitHub.");
        UI::EndGroup();
        UI::TableSetColumnIndex(1);
        UI::PushStyleColor(UI::Col::Button, vec4(0.2, 0.2, 0.2, 1.0));
        UI::PushStyleColor(UI::Col::ButtonHovered, vec4(0.3, 0.3, 0.3, 1.0));
        if (UI::Button("Open##Github", vec2(-1, btnH))) {
            if (S_SupportGithubUrl.Length > 0) OpenBrowserURL(S_SupportGithubUrl);
            else UI::ShowNotification("Event Calendar", "No GitHub link available!", vec4(0.8, 0.4, 0.4, 1.0), 3000);
        }
        if (UI::IsItemHovered()) {
            string label   = "Open GitHub repository:";
            string url     = S_SupportGithubUrl.Length > 0 ? S_SupportGithubUrl : "(no link configured)";
            float  lw      = UI::MeasureString(label).x;
            float  uw      = UI::MeasureString(url).x;
            float  desired = lw + uw + 40.0f;
            int    w       = int(Math::Max(200.0f, Math::Min(desired, 800.0f)));
            UI::SetNextWindowSize(w, 0, UI::Cond::Always);
            UI::BeginTooltip();
            UI::TextDisabled(label); UI::SameLine();
            UI::TextWrapped(url);
            UI::EndTooltip();
        }
        UI::PopStyleColor(2);

        // Discord row
        UI::TableNextRow();
        UI::TableSetColumnIndex(0);
        UI::BeginGroup();
        UI::Text(Icons::DiscordAlt + " Join Discord Community");
        UI::TextDisabled("Chat with other users and get real-time help.");
        UI::EndGroup();
        UI::TableSetColumnIndex(1);
        UI::PushStyleColor(UI::Col::Button, vec4(0.345, 0.396, 0.949, 1.0));
        UI::PushStyleColor(UI::Col::ButtonHovered, vec4(0.267, 0.318, 0.871, 1.0));
        if (ThemedButton("Open##Discord", vec2(-1, btnH))) {
            if (S_SupportDiscordUrl.Length > 0) OpenBrowserURL(S_SupportDiscordUrl);
            else UI::ShowNotification("Event Calendar", "No Discord link available!", vec4(0.8, 0.4, 0.4, 1.0), 3000);
        }
        if (UI::IsItemHovered()) {
            string label   = "Open Discord invite:";
            string url     = S_SupportDiscordUrl.Length > 0 ? S_SupportDiscordUrl : "(no link configured)";
            float  lw      = UI::MeasureString(label).x;
            float  uw      = UI::MeasureString(url).x;
            float  desired = lw + uw + 40.0f;
            int    w       = int(Math::Max(200.0f, Math::Min(desired, 800.0f)));
            UI::SetNextWindowSize(w, 0, UI::Cond::Always);
            UI::BeginTooltip();
            UI::TextDisabled(label); UI::SameLine();
            UI::TextWrapped(url);
            UI::EndTooltip();
        }
        UI::PopStyleColor(2);

        UI::EndTable();
    }

    UI::Dummy(vec2(1, 6));
    UI::TextWrapped("If you'd like more ways to support or have suggestions for making this plugin better, open the GitHub repository or join the Discord community.");

    UI::EndChild();

    // --- FOOTER ---
    UI::Separator();
    // Version comes from info.toml through the plugin metadata - never a
    // hardcoded string that can drift from the real build.
    string version = "v?";
    Meta::Plugin@ self = Meta::ExecutingPlugin();
    if (self !is null) version = "v" + self.Version;
    float  versionW   = UI::MeasureString(version).x + 8.0f;

    if (UI::BeginTable("AboutFooterTable", 2)) {
        UI::TableSetupColumn("Left", UI::TableColumnFlags::WidthStretch, 0.75f);
        UI::TableSetupColumn("Right", UI::TableColumnFlags::WidthFixed, versionW);
        UI::TableNextRow();

        UI::TableSetColumnIndex(0);
        UI::TextDisabled(Icons::User + " Author: tomekdot  |  Team: vitalism-creative");

        UI::TableSetColumnIndex(1);
        float avail = UI::GetContentRegionAvail().x;
        UI::SetCursorPosX(UI::GetCursorPos().x + Math::Max(0.0f, avail - versionW));
        UI::TextDisabled(version);

        UI::EndTable();
    }
}

/*
 * Renders the main calendar window, which contains the header, grid, and event list.
 */
void RenderCalendarWindow() {
    const string calendarPopupId = "Moon Phase Calendar";
    bool customMode = S_UIScale == EUiScale::Custom;

    if (S_BlockOutsideCalendarBg) {
        vec2 winSize; float fontScale; bool applyAlways;
        ComputeWindowSize(580, 450, winSize, fontScale, applyAlways);
        UI::SetNextWindowSize(int(winSize.x), int(winSize.y), customMode ? UI::Cond::Always : UI::Cond::FirstUseEver);
        if (customMode) {
            UI::SetNextWindowPos(int(S_PosX), int(S_PosY), UI::Cond::Always);
        }
        UI::OpenPopup(calendarPopupId);

        if (UI::BeginPopupModal(calendarPopupId, g_UIState.ShowCalendarWindow, UI::WindowFlags::NoSavedSettings)) {
            UI::PushFontSize(16.0f * fontScale);
            auto  fp           = UI::GetStyleVarVec2(UI::StyleVar::FramePadding);
            auto  spacing      = UI::GetStyleVarVec2(UI::StyleVar::ItemSpacing);
            float footerHeight = UI::GetTextLineHeight() + fp.y * 2.0f + spacing.y;

            RenderCalendarHeader();
            UI::Separator();

            if (ShowLoadingText()) {
                UI::Text("Loading events...");
            } else {
                RenderCalendarGrid();
                UI::Separator();

                UI::Text("Events for: " + g_UIState.CalYear + "-" + TimeUtils::Two(g_UIState.CalMonth) + "-" + TimeUtils::Two(g_UIState.SelectedDay));
                UI::BeginChild("EventList", vec2(0, -footerHeight), true);

                bool foundEvent = false;
                string key = tostring(g_UIState.SelectedDay);
                if (g_MonthEventCache.Exists(key)) {
                    array<EventItem@>@ dayList = cast<array<EventItem@>@>(g_MonthEventCache[key]);
                    if (dayList !is null) {
                        Helpers::SortEventsByStart(dayList);
                        for (uint i = 0; i < dayList.Length; i++) {
                            auto@ e = dayList[i];
                            if (e is null) continue;
                            int Y, M, D, h, m, s;
                            TimeUtils::UtcYMDHMSFromMs(e.startMs, Y, M, D, h, m, s);
                            string tag = e.source.Length > 0 ? ("[" + e.source + "] ") : "";
                            string dur = e.durationSec > 0 ? (" (" + tostring(e.durationSec/60) + "m)") : "";
                            UI::Text(Moon::PhaseEmojiForTitleLower(e.title) + " " + TimeUtils::Two(h) + ":" + TimeUtils::Two(m) + " - " + tag + e.title + dur);
                        }
                        foundEvent = dayList.Length > 0;
                    }
                }
                if (!foundEvent) UI::TextDisabled("No events for this day.");
                UI::EndChild();

                RenderCalendarFooter();
            }
            UI::PopFontSize();
            UI::EndPopup();
        }
        return;
    }

    vec2 winSize; float fontScale; bool applyAlways;
    ComputeWindowSize(580, 450, winSize, fontScale, applyAlways);
    if (customMode) {
        UI::SetNextWindowPos(int(S_PosX), int(S_PosY), UI::Cond::Always);
    }
    // Custom -> size follows settings live (Always). Presets -> set once (FirstUseEver)
    // so the user can freely drag / resize preset windows afterwards.
    UI::SetNextWindowSize(int(winSize.x), int(winSize.y), customMode ? UI::Cond::Always : UI::Cond::FirstUseEver);

    int themePushes = 0;
    vec4 titleCol = vec4(0.0, 0.0, 0.0, 0.0);
    if (GalaxyTheme()) {
        titleCol = vec4(0.055, 0.055, 0.067, GlassAlpha());
        UI::PushStyleColor(UI::Col::WindowBg, titleCol);
        UI::PushStyleColor(UI::Col::ChildBg, vec4(0.0, 0.0, 0.0, 0.16));
        UI::PushStyleColor(UI::Col::FrameBg, vec4(1.0, 1.0, 1.0, 0.08));
        UI::PushStyleColor(UI::Col::Border, vec4(1.0, 1.0, 1.0, 0.12));
        UI::PushStyleColor(UI::Col::Text, vec4(1.0, 1.0, 1.0, 0.96));
        UI::PushStyleColor(UI::Col::TextDisabled, vec4(1.0, 1.0, 1.0, 0.65));
        themePushes = 6;
    } else if (ObsidianTheme()) {
        titleCol = vec4(0.055, 0.055, 0.067, 0.98);
        UI::PushStyleColor(UI::Col::WindowBg, titleCol);
        UI::PushStyleColor(UI::Col::ChildBg, vec4(0.082, 0.082, 0.102, 1.0));
        UI::PushStyleColor(UI::Col::Text, vec4(0.92, 0.92, 0.95, 1.0));
        UI::PushStyleColor(UI::Col::TextDisabled, vec4(0.62, 0.62, 0.68, 1.0));
        themePushes = 4;
    }

    // Same flat title bar as Map Search and GoalAdvent 2026: FramePadding (8, 4)
    // gives the identical title height, no outline, no collapse arrow, and
    // the title band is painted in the window colour (no separate strip).
    // The content padding is restored right after Begin, where the title
    // height has already been latched.
    vec2 prevFramePad = UI::GetStyleVarVec2(UI::StyleVar::FramePadding);
    UI::PushStyleVar(UI::StyleVar::FramePadding, vec2(prevFramePad.x, 4.0f));
    UI::PushStyleVar(UI::StyleVar::WindowBorderSize, 0.0f);
    if (themePushes > 0) {
        UI::PushStyleColor(UI::Col::TitleBg, titleCol);
        UI::PushStyleColor(UI::Col::TitleBgActive, titleCol);
        UI::PushStyleColor(UI::Col::TitleBgCollapsed, titleCol);
    }

    if (UI::Begin("Moon Phase Calendar", g_UIState.ShowCalendarWindow,
                  UI::WindowFlags::NoCollapse)) {
        UI::PushStyleVar(UI::StyleVar::FramePadding, prevFramePad);
        UI::PushFontSize(16.0f * fontScale);
        auto  fp           = UI::GetStyleVarVec2(UI::StyleVar::FramePadding);
        auto  spacing      = UI::GetStyleVarVec2(UI::StyleVar::ItemSpacing);
        float footerHeight = UI::GetTextLineHeight() + fp.y * 2.0f + spacing.y;

        RenderCalendarHeader();
        UI::Separator();

        if (ShowLoadingText()) {
            UI::Text("Loading events...");
        } else {
            RenderCalendarGrid();
            UI::Separator();

            UI::Text("Events for: " + g_UIState.CalYear + "-" + TimeUtils::Two(g_UIState.CalMonth) + "-" + TimeUtils::Two(g_UIState.SelectedDay));
            UI::BeginChild("EventList", vec2(0, -footerHeight), true);

            bool foundEvent = false;
            string key = tostring(g_UIState.SelectedDay);
            if (g_MonthEventCache.Exists(key)) {
                array<EventItem@>@ dayList = cast<array<EventItem@>@>(g_MonthEventCache[key]);
                if (dayList !is null) {
                    Helpers::SortEventsByStart(dayList);
                    for (uint i = 0; i < dayList.Length; i++) {
                        auto@ e = dayList[i];
                        if (e is null) continue;
                        int Y, M, D, h, m, s;
                        TimeUtils::UtcYMDHMSFromMs(e.startMs, Y, M, D, h, m, s);
                        string tag = e.source.Length > 0 ? ("[" + e.source + "] ") : "";
                        string dur = e.durationSec > 0 ? (" (" + tostring(e.durationSec/60) + "m)") : "";
                        UI::Text(Moon::PhaseEmojiForTitleLower(e.title) + " " + TimeUtils::Two(h) + ":" + TimeUtils::Two(m) + " - " + tag + e.title + dur);
                    }
                    foundEvent = dayList.Length > 0;
                }
            }
            if (!foundEvent) UI::TextDisabled("No events for this day.");
            UI::EndChild();

            RenderCalendarFooter();
        }
        UI::PopFontSize();
        UI::PopStyleVar();
    }
    UI::End();
    if (themePushes > 0) UI::PopStyleColor(3);
    UI::PopStyleVar(2);
    if (themePushes > 0) UI::PopStyleColor(themePushes);
}

/*
 * Renders the support window, which contains project information and donation/social links.
 */
void RenderAboutSupportWindow() {
    // About window is a fixed size, independent of the UI Size setting.
    const string aboutPopupId = Icons::InfoCircle + " About & Support";

    if (S_BlockOutsideAboutSupportBg) {
        UI::SetNextWindowSize(500, 380, UI::Cond::FirstUseEver);
        UI::OpenPopup(aboutPopupId);

        if (UI::BeginPopupModal(aboutPopupId, S_ShowAboutSupport, UI::WindowFlags::NoSavedSettings)) {
            RenderAboutSupportContent();
            UI::EndPopup();
        }
        return;
    }

    UI::SetNextWindowSize(500, 380, UI::Cond::FirstUseEver);
    if (UI::Begin(Icons::InfoCircle + " About & Support", S_ShowAboutSupport)) {
        RenderAboutSupportContent();
    }
    UI::End();
}