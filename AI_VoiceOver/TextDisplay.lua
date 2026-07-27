-- ============================================================================
--  TextDisplay.lua - VoiceOver dialogue text panel
-- ============================================================================
--  Displays the exact text being read aloud, in a minimal panel anchored to
--  the existing VoiceOver "Talking Head" frame (SoundQueueUI.frame).
--
--  Design notes:
--    * No 3D models, no animations. Backdrop + FontStrings only.
--    * Parented to SoundQueueUI.frame, so it inherits FrameScale and
--      FrameStrata, moves when the user drags the frame, and hides
--      automatically whenever the Talking Head hides (queue empty, audio
--      finished, cancelled, skipped, or "Hide Entirely" enabled).
--    * Height is recalculated from the wrapped string height on every render.
--    * Optional paragraph paging, timed against soundData.length.
--
--  Load order: this file MUST be listed in addon.xml AFTER SoundQueueUI.lua.
--
--  Core file changes required (both minimal):
--    VoiceOver.lua - added defaults.profile.TextDisplay
--    Options.lua   - added the "Dialogue Text" group to GeneralTab
-- ============================================================================

setfenv(1, VoiceOver) -- Join the addon's private environment (required by every file in this addon)

TextDisplay = {}

-- ============================================================================
--  SETTINGS ACCESS
-- ============================================================================
--  Behaviour flags live in the AceDB profile so they persist and can be driven
--  from the options panel. Purely cosmetic values stay in CONFIG below.
--
--  This accessor is defensive on purpose: TextDisplay:Update() can fire from
--  SoundQueueUI:RefreshConfig() during Addon:OnInitialize(), which runs before
--  Addon.db is fully populated.
-- ============================================================================
local FALLBACK = { Enabled = true, Paging = true, ShowTitle = false }

local function Setting(key)
    local db = Addon and Addon.db
    local settings = db and db.profile and db.profile.TextDisplay
    if settings and settings[key] ~= nil then
        return settings[key]
    end
    return FALLBACK[key]
end

-- ============================================================================
--  CONFIG - cosmetic tuning. Everything here is safe to edit.
-- ============================================================================
local CONFIG = {
    -- ---- Anchoring -------------------------------------------------------
    -- Where the text panel attaches to the Talking Head frame.
    -- Default: hangs directly below it, left edges aligned.
    ANCHOR_POINT            = "TOPLEFT",    -- Point ON the text panel
    ANCHOR_RELATIVE         = "BOTTOMLEFT", -- Point ON the Talking Head frame
    ANCHOR_OFFSET_X         = 0,
    ANCHOR_OFFSET_Y         = -6,           -- Negative = gap below the parent

    -- ---- Sizing ----------------------------------------------------------
    -- WIDTH = nil  -> panel matches the Talking Head frame's current width
    -- WIDTH = 400  -> fixed pixel width (before FrameScale is applied)
    WIDTH                   = nil,
    PADDING_X               = 14,           -- Horizontal inset of text from panel edge
    PADDING_Y               = 14,           -- Vertical inset of text from panel edge
    MIN_HEIGHT              = 0,            -- Floor on panel height (0 = no floor)
    MAX_HEIGHT              = 0,            -- Ceiling on panel height (0 = unlimited, see caveats)

    -- ---- Text ------------------------------------------------------------
    -- NOTE: the panel inherits the parent's FrameScale (0.7 by default), so
    -- a FONT_SIZE of 15 renders at roughly 10.5 effective pixels. Raise these
    -- to about 19-21 if you run the default scale and want larger text.
    FONT_SIZE               = 15,           -- Body text
    FONT_SIZE_TITLE         = 17,           -- Quest title / gossip option header
    FONT_SIZE_COUNTER       = 12,           -- "2 / 4" corner label
    FONT_FLAGS              = "",           -- "", "OUTLINE", "THICKOUTLINE"
    LINE_SPACING            = 3,
    TEXT_COLOR              = { r = 1.00, g = 0.98, b = 0.90 }, -- Warm parchment white
    TITLE_COLOR             = { r = 1.00, g = 0.82, b = 0.00 }, -- Quest gold
    PAGE_COUNTER_COLOR      = { r = 0.55, g = 0.55, b = 0.55 },
    JUSTIFY_H               = "LEFT",

    -- ---- Backdrop --------------------------------------------------------
    -- Set BACKDROP = nil for a completely frameless, text-only look.
    BACKDROP = {
        bgFile   = [[Interface\DialogFrame\UI-DialogBox-Background-Dark]],
        edgeFile = [[Interface\Tooltips\UI-Tooltip-Border]],
        tile     = true,
        tileSize = 16,
        edgeSize = 14,
        insets   = { left = 4, right = 4, top = 4, bottom = 4 },
    },
    BACKDROP_COLOR          = { r = 0, g = 0, b = 0, a = 0.85 },
    BACKDROP_BORDER         = { r = 0.5, g = 0.45, b = 0.35, a = 1 },

    -- ---- Paragraph paging ------------------------------------------------
    -- The on/off switch is in the options panel. These control HOW it splits.
    PAGE_WEIGHT_MODE        = "chars",  -- "chars" (recommended) or "words"
    PAGE_MIN_SECONDS        = 1.2,      -- Floor per page, stops one-liners flashing past
    PAGE_MERGE_UNDER_CHARS  = 90,       -- Paragraphs shorter than this merge into the next
    PAGE_SPLIT_TARGET_CHARS = 320,      -- Force-split paragraphs longer than this on
                                        -- sentence boundaries. 0 = never force-split.
    PAGE_FADE               = 0.12,     -- Cross-page fade in seconds. 0 = instant.
    SHOW_PAGE_COUNTER       = true,     -- "2 / 4" in the bottom-right corner

    -- ---- Behaviour -------------------------------------------------------
    DIM_WHEN_PAUSED         = true,     -- Fade the panel while playback is paused
    PAUSED_ALPHA            = 0.55,
    STRIP_ESCAPES           = true,     -- Convert $B / $b to line breaks, trim whitespace
}

-- ============================================================================
--  Internal state
-- ============================================================================
local panel                 -- The created frame (nil until Create() runs)
local lastRenderedSound     -- SoundData currently displayed, avoids pointless re-layout
local lastRenderedWidth     -- Width used for the last layout pass

-- ============================================================================
--  Generic helpers
-- ============================================================================

-- Creates a frame that supports SetBackdrop on both 3.3.5a (native) and
-- modern clients (which require the "BackdropTemplate" mixin template).
local function CreateBackdropFrame(name, parent)
    local frame = CreateFrame("Frame", name, parent)
    if not frame.SetBackdrop then
        frame = CreateFrame("Frame", name, parent, "BackdropTemplate")
    end
    return frame
end

local function Trim(s)
    s = gsub(s, "^%s+", "")
    s = gsub(s, "%s+$", "")
    return s
end

-- Normalizes raw quest/gossip text for display.
-- WoW returns $B (and sometimes $b) as paragraph breaks in some strings.
local function SanitizeText(text)
    if not text or text == "" then
        return nil
    end
    if not CONFIG.STRIP_ESCAPES then
        return text
    end
    text = gsub(text, "%$[Bb]", "\n")   -- Paragraph break token -> real newline
    text = gsub(text, "\r\n", "\n")     -- Normalize line endings
    return Trim(text)
end

-- Returns the width the panel should occupy this frame.
local function ResolveWidth()
    if CONFIG.WIDTH then
        return CONFIG.WIDTH
    end
    local parent = SoundQueueUI and SoundQueueUI.frame
    if not parent then
        return 300
    end
    -- 1.12 quirk mirrored from SoundQueueUI.lua: GetWidth() can be unreliable
    -- before the frame has been laid out, so fall back to edge arithmetic.
    local width = parent:GetWidth()
    if (not width or width == 0) and parent:GetRight() and parent:GetLeft() then
        width = parent:GetRight() - parent:GetLeft()
    end
    return width or 300
end

-- Counts whitespace-delimited words. Probes for gmatch (5.1) and gfind (5.0)
-- because this addon also supports the 1.12 client.
local function CountWords(text)
    local iterator = string.gmatch or string.gfind
    if not iterator then
        return string.len(text) -- Degrade to character weighting
    end
    local count = 0
    for _ in iterator(text, "%S+") do
        count = count + 1
    end
    return count
end

-- ============================================================================
--  PAGER - splits text into pages and schedules them across the audio length
-- ============================================================================
--  IMPORTANT: WoW 3.3.5a exposes no way to ask "how far into this sound file
--  are we". The only timing data available is soundData.length, filled in by
--  DataModules:PrepareSound(). Page timings are therefore proportional
--  estimates based on text volume. Speech rate is near-constant within a
--  single narrated file, so this holds up well, but it IS an estimate and
--  will drift slightly on very long texts or files with long silences.
--
--  If your sound packs ever ship per-paragraph timing metadata, BuildTimeline
--  is the single function you would swap out.
-- ============================================================================

local pager = {
    pages    = {},   -- Array of strings, one per displayed page
    timeline = {},   -- Array of cumulative end-times in seconds, parallel to pages
    index    = 0,    -- Currently displayed page. 0 means "needs initial render"
    clock    = 0,    -- Seconds of ACTUAL playback elapsed (frozen while stopped)
    fade     = 0,    -- Remaining fade time for the current page transition
}

-- Splits a string on a Lua pattern. Written with string.find rather than
-- gmatch because of the Lua 5.0 client.
local function SplitOnPattern(text, pattern)
    local out, pos = {}, 1
    while true do
        local s, e = string.find(text, pattern, pos)
        if not s then
            table.insert(out, string.sub(text, pos))
            break
        end
        table.insert(out, string.sub(text, pos, s - 1))
        pos = e + 1
    end
    return out
end

-- Breaks an over-long paragraph into sentence-sized chunks so a single wall of
-- text does not sit on screen for thirty seconds.
local function SplitLongParagraph(text, target)
    if target <= 0 or string.len(text) <= target then
        return { text }
    end

    local chunks, current, pos = {}, "", 1
    while pos <= string.len(text) do
        -- Next sentence terminator followed by whitespace or a quote mark
        local s, e = string.find(text, "[%.%?!][%s\"']", pos)
        local piece
        if s then
            piece = string.sub(text, pos, s)
            pos = e -- Keep the trailing whitespace out of the next chunk's head
        else
            piece = string.sub(text, pos)
            pos = string.len(text) + 1
        end
        current = current .. piece
        if string.len(current) >= target then
            table.insert(chunks, Trim(current))
            current = ""
        end
    end
    if Trim(current) ~= "" then
        table.insert(chunks, Trim(current))
    end
    return chunks
end

-- Turns sanitized body text into the final array of pages.
local function BuildPages(body)
    if not Setting("Paging") then
        return { body } -- Single page = show everything at once
    end

    -- Collapse runs of 3+ newlines, then split on blank lines (a real
    -- paragraph break). Quest text arrives as $B$B, which SanitizeText has
    -- already turned into \n\n.
    local normalized = gsub(body, "\n%s*\n[%s\n]*", "\n\n")
    local raw = SplitOnPattern(normalized, "\n%s*\n")

    -- Fallback: no blank lines at all, so treat single newlines as breaks
    if getn(raw) <= 1 and string.find(normalized, "\n") then
        raw = SplitOnPattern(normalized, "\n")
    end

    -- Clean, drop empties, force-split anything oversized
    local pages = {}
    for _, paragraph in ipairs(raw) do
        paragraph = Trim(paragraph)
        if paragraph ~= "" then
            for _, chunk in ipairs(SplitLongParagraph(paragraph, CONFIG.PAGE_SPLIT_TARGET_CHARS)) do
                table.insert(pages, chunk)
            end
        end
    end

    -- Merge runty pages forward so single-sentence stubs do not get their own
    -- screen (very common with "Hello, $N." style openers).
    if CONFIG.PAGE_MERGE_UNDER_CHARS > 0 then
        local merged, carry = {}, nil
        for i, page in ipairs(pages) do
            local combined = carry and (carry .. "\n\n" .. page) or page
            if string.len(combined) < CONFIG.PAGE_MERGE_UNDER_CHARS and i < getn(pages) then
                carry = combined -- Too short, roll it into the next page
            else
                table.insert(merged, combined)
                carry = nil
            end
        end
        if carry then
            -- Trailing stub: append to the last page rather than orphan it
            if getn(merged) > 0 then
                merged[getn(merged)] = merged[getn(merged)] .. "\n\n" .. carry
            else
                table.insert(merged, carry)
            end
        end
        pages = merged
    end

    if getn(pages) == 0 then
        pages = { body }
    end
    return pages
end

-- Distributes the audio duration across the pages and returns cumulative
-- end-times. timeline[i] = the clock value at which page i gives way to i+1.
local function BuildTimeline(pages, soundData)
    local count = getn(pages)
    local timeline = {}

    local length = soundData and soundData.length or 0
    local offset = (soundData and soundData.delay) or 0 -- Silence before playback starts

    -- No usable duration, or only one page: hold indefinitely rather than guess.
    if not length or length <= 0 or count <= 1 then
        for i = 1, count do
            timeline[i] = 999999
        end
        return timeline
    end

    -- ---- Weight each page ------------------------------------------------
    local weights, total = {}, 0
    for i, page in ipairs(pages) do
        local w
        if CONFIG.PAGE_WEIGHT_MODE == "words" then
            w = CountWords(page)
        else
            w = string.len(page)
        end
        if w < 1 then w = 1 end
        weights[i] = w
        total = total + w
    end

    -- ---- Raw durations, then apply the per-page floor --------------------
    local durations, sum = {}, 0
    for i = 1, count do
        local d = length * (weights[i] / total)
        if d < CONFIG.PAGE_MIN_SECONDS then
            d = CONFIG.PAGE_MIN_SECONDS
        end
        durations[i] = d
        sum = sum + d
    end

    -- Floors may have pushed the total past the audio length. Scale back down
    -- proportionally so the last page still lands near the final word.
    if sum > length and sum > 0 then
        local scale = length / sum
        for i = 1, count do
            durations[i] = durations[i] * scale
        end
    end

    -- ---- Cumulative end-times, shifted by the start delay ----------------
    local cumulative = offset
    for i = 1, count do
        cumulative = cumulative + durations[i]
        timeline[i] = cumulative
    end
    timeline[count] = 999999 -- Last page holds until the sound leaves the queue
    return timeline
end

-- ============================================================================
--  Frame construction (runs once, lazily)
-- ============================================================================
function TextDisplay:Create()
    if panel then
        return panel
    end
    -- SoundQueueUI:Initialize() must have run so that SoundQueueUI.frame exists.
    if not SoundQueueUI or not SoundQueueUI.frame then
        return nil
    end

    -- Parented to the Talking Head frame: inherits scale, strata, movement,
    -- and visibility. This is what makes hide-on-finish free.
    panel = CreateBackdropFrame("VoiceOverTextDisplayFrame", SoundQueueUI.frame)
    panel:SetFrameLevel(SoundQueueUI.frame:GetFrameLevel() + 1)
    panel:SetPoint(CONFIG.ANCHOR_POINT, SoundQueueUI.frame, CONFIG.ANCHOR_RELATIVE,
                   CONFIG.ANCHOR_OFFSET_X, CONFIG.ANCHOR_OFFSET_Y)
    panel:SetWidth(ResolveWidth())
    panel:SetHeight(1) -- Real height is computed in Layout()

    if CONFIG.BACKDROP then
        panel:SetBackdrop(CONFIG.BACKDROP)
        panel:SetBackdropColor(CONFIG.BACKDROP_COLOR.r, CONFIG.BACKDROP_COLOR.g,
                               CONFIG.BACKDROP_COLOR.b, CONFIG.BACKDROP_COLOR.a)
        panel:SetBackdropBorderColor(CONFIG.BACKDROP_BORDER.r, CONFIG.BACKDROP_BORDER.g,
                                     CONFIG.BACKDROP_BORDER.b, CONFIG.BACKDROP_BORDER.a)
    end

    -- ---- Optional title line (quest title / selected gossip option) -------
    panel.title = panel:CreateFontString(nil, "OVERLAY")
    panel.title:SetFont(GameFontNormal:GetFont(), CONFIG.FONT_SIZE_TITLE, CONFIG.FONT_FLAGS)
    panel.title:SetPoint("TOPLEFT", CONFIG.PADDING_X, -CONFIG.PADDING_Y)
    panel.title:SetJustifyH(CONFIG.JUSTIFY_H)
    panel.title:SetJustifyV("TOP")
    panel.title:SetTextColor(CONFIG.TITLE_COLOR.r, CONFIG.TITLE_COLOR.g, CONFIG.TITLE_COLOR.b)
    panel.title:SetShadowColor(0, 0, 0, 1)
    panel.title:SetShadowOffset(1, -1)
    panel.title:Hide()

    -- ---- Body text --------------------------------------------------------
    panel.text = panel:CreateFontString(nil, "OVERLAY")
    panel.text:SetFont(GameFontNormal:GetFont(), CONFIG.FONT_SIZE, CONFIG.FONT_FLAGS)
    panel.text:SetJustifyH(CONFIG.JUSTIFY_H)
    panel.text:SetJustifyV("TOP")
    panel.text:SetTextColor(CONFIG.TEXT_COLOR.r, CONFIG.TEXT_COLOR.g, CONFIG.TEXT_COLOR.b)
    panel.text:SetShadowColor(0, 0, 0, 1)
    panel.text:SetShadowOffset(1, -1)
    if panel.text.SetSpacing then
        panel.text:SetSpacing(CONFIG.LINE_SPACING)
    end
    -- Word wrap is implicit once an explicit width is set, but state it for
    -- clarity and to allow wrapping of long unbroken strings.
    if panel.text.SetWordWrap then panel.text:SetWordWrap(true) end
    if panel.text.SetNonSpaceWrap then panel.text:SetNonSpaceWrap(true) end

    -- ---- Page counter ("2 / 4") ------------------------------------------
    panel.counter = panel:CreateFontString(nil, "OVERLAY")
    panel.counter:SetFont(GameFontNormal:GetFont(), CONFIG.FONT_SIZE_COUNTER, CONFIG.FONT_FLAGS)
    panel.counter:SetPoint("BOTTOMRIGHT", -CONFIG.PADDING_X, CONFIG.PADDING_Y - 8)
    panel.counter:SetTextColor(CONFIG.PAGE_COUNTER_COLOR.r, CONFIG.PAGE_COUNTER_COLOR.g,
                               CONFIG.PAGE_COUNTER_COLOR.b)
    panel.counter:Hide()

    -- ---- Timing driver ----------------------------------------------------
    -- OnUpdate only fires while the frame is visible, so this costs nothing
    -- when no voiceover is active.
    panel:SetScript("OnUpdate", function(self, elapsed)
        TextDisplay:OnUpdate(elapsed or arg1) -- arg1 fallback for the 1.12 client
    end)

    -- Keep the panel width in sync when the user drags the Talking Head resizer.
    SoundQueueUI.frame:HookScript("OnSizeChanged", function()
        TextDisplay:Layout()
    end)

    panel:Hide()
    return panel
end

-- ============================================================================
--  Layout - measures wrapped text and resizes the panel height
-- ============================================================================
function TextDisplay:Layout()
    if not panel or not panel:IsShown() then
        return
    end

    local width = ResolveWidth()
    panel:SetWidth(width)
    lastRenderedWidth = width

    local innerWidth = width - CONFIG.PADDING_X * 2
    if innerWidth < 40 then innerWidth = 40 end -- Guard against absurd resizes

    local usedHeight = CONFIG.PADDING_Y

    -- Title block
    if panel.title:IsShown() then
        panel.title:SetWidth(innerWidth)
        usedHeight = usedHeight + panel.title:GetStringHeight() + 4
        panel.text:ClearAllPoints()
        panel.text:SetPoint("TOPLEFT", panel.title, "BOTTOMLEFT", 0, -4)
    else
        panel.text:ClearAllPoints()
        panel.text:SetPoint("TOPLEFT", CONFIG.PADDING_X, -CONFIG.PADDING_Y)
    end

    -- Body block. GetStringHeight() returns the WRAPPED height once the
    -- FontString has an explicit width, which is what drives dynamic sizing.
    panel.text:SetWidth(innerWidth)
    usedHeight = usedHeight + panel.text:GetStringHeight() + CONFIG.PADDING_Y

    -- Reserve a line for the page counter so it never overlaps the text
    if panel.counter:IsShown() then
        usedHeight = usedHeight + CONFIG.FONT_SIZE_COUNTER
    end

    if CONFIG.MIN_HEIGHT > 0 and usedHeight < CONFIG.MIN_HEIGHT then
        usedHeight = CONFIG.MIN_HEIGHT
    end
    if CONFIG.MAX_HEIGHT > 0 and usedHeight > CONFIG.MAX_HEIGHT then
        usedHeight = CONFIG.MAX_HEIGHT
    end

    panel:SetHeight(usedHeight)
end

-- ============================================================================
--  Per-frame tick: advances the page timeline
-- ============================================================================
function TextDisplay:OnUpdate(elapsed)
    if not elapsed or not panel then
        return
    end

    -- Cross-page fade (cheap alpha lerp, no animation system involved)
    if pager.fade > 0 then
        pager.fade = pager.fade - elapsed
        if pager.fade <= 0 then
            pager.fade = 0
            panel.text:SetAlpha(1)
        else
            panel.text:SetAlpha(1 - (pager.fade / CONFIG.PAGE_FADE))
        end
    end

    if not Setting("Paging") or pager.index < 1 then
        return
    end

    -- Freeze the clock whenever audio is not genuinely running. Using
    -- IsPlaying() rather than db.char.IsPaused correctly covers the case where
    -- the sound has no handle and therefore could not actually be stopped.
    if not SoundQueue:IsPlaying() then
        return
    end

    pager.clock = pager.clock + elapsed

    -- Advance past any page whose slot has expired (a loop, not an if, so a
    -- frame-rate hitch cannot leave us a page behind).
    local advanced = false
    while pager.index < getn(pager.pages)
      and pager.clock >= (pager.timeline[pager.index] or 999999) do
        pager.index = pager.index + 1
        advanced = true
    end

    if advanced then
        self:RenderPage()
    end
end

-- ============================================================================
--  Writes the current page into the frame and resizes it
-- ============================================================================
function TextDisplay:RenderPage()
    if not panel then
        return
    end

    if pager.index < 1 then
        pager.index = 1
    end

    local page = pager.pages[pager.index] or pager.pages[1] or ""
    panel.text:SetText(page)

    if CONFIG.SHOW_PAGE_COUNTER and getn(pager.pages) > 1 then
        panel.counter:SetText(format("%d / %d", pager.index, getn(pager.pages)))
        panel.counter:Show()
    else
        panel.counter:SetText("")
        panel.counter:Hide()
    end

    if CONFIG.PAGE_FADE > 0 then
        pager.fade = CONFIG.PAGE_FADE
        panel.text:SetAlpha(0)
    else
        panel.text:SetAlpha(1)
    end

    self:Layout()
end

-- ============================================================================
--  Update - called after every SoundQueueUI refresh
-- ============================================================================
function TextDisplay:Update()
    if not Setting("Enabled") then
        if panel then
            panel:Hide()
        end
        lastRenderedSound = nil
        pager.index = 0
        return
    end

    if not self:Create() then
        return -- SoundQueueUI not initialized yet
    end

    local soundData = SoundQueue:GetCurrentSound()
    local body = soundData and SanitizeText(soundData.text)

    -- Nothing playing, or this voiceover carries no text: hide.
    -- The parent frame also hides itself when the queue empties, so this is
    -- belt-and-braces for text-less entries.
    if not soundData or not body then
        lastRenderedSound = nil
        pager.index = 0
        panel:Hide()
        return
    end

    local width = ResolveWidth()
    local soundChanged = (soundData ~= lastRenderedSound)
    local widthChanged = (width ~= lastRenderedWidth)

    if soundChanged or widthChanged then
        lastRenderedSound = soundData

        -- Title is constant across all pages of one voiceover
        if Setting("ShowTitle") and soundData.title and soundData.title ~= "" then
            panel.title:SetText(soundData.title)
            panel.title:Show()
        else
            panel.title:SetText("")
            panel.title:Hide()
        end

        if soundChanged then
            pager.pages    = BuildPages(body)
            pager.timeline = BuildTimeline(pager.pages, soundData)
            pager.index    = 1
            -- pager.clock is normally zeroed by OnSoundStarted, which fires
            -- just before this on every play and replay. Reset defensively for
            -- the case where the sound was added while the queue was paused.
            if not SoundQueue:IsPlaying() then
                pager.clock = 0
            end
        end

        panel:Show()
        self:RenderPage()

        -- Re-measure on the next frame. A FontString's wrapped height can read
        -- short before the layout pass settles, which is the same reason
        -- SoundQueueUI defers its own button refresh.
        Addon:ScheduleTimer(function() TextDisplay:Layout() end, 0)
    else
        -- Same sound, but PlaySound restarted it (resume, or queue advance)
        if pager.index < 1 then
            pager.index = 1
            panel:Show()
            self:RenderPage()
        end
        panel:Show()
    end

    self:UpdatePauseVisual()
end

-- Dim the panel while the queue is paused, matching the portrait behaviour.
function TextDisplay:UpdatePauseVisual()
    if not panel or not CONFIG.DIM_WHEN_PAUSED then
        return
    end
    local paused = Addon.db and Addon.db.char and Addon.db.char.IsPaused
    panel:SetAlpha(paused and CONFIG.PAUSED_ALPHA or 1)
end

-- Forces the next Update() to rebuild pages and re-layout, even if the
-- currently playing sound has not changed. Called from the options setters,
-- since toggling Paging or ShowTitle mid-playback needs a rebuild.
function TextDisplay:ForceRefresh()
    lastRenderedSound = nil
    lastRenderedWidth = nil
    self:Update()
end

-- Public toggle. Writes to the profile so it persists across reloads.
function TextDisplay:SetEnabled(enabled)
    if Addon.db and Addon.db.profile and Addon.db.profile.TextDisplay then
        Addon.db.profile.TextDisplay.Enabled = enabled and true or false
    end
    self:ForceRefresh()
end

function TextDisplay:Toggle()
    self:SetEnabled(not Setting("Enabled"))
end

-- ============================================================================
--  HOOKS into SoundQueue / SoundQueueUI
-- ============================================================================
--  No core file is modified. We save each original method and replace it with
--  a wrapper that calls through, then notifies us.
--
--  Explicit parameter lists rather than varargs: the 1.12 client runs Lua 5.0,
--  where the "..." forwarding idiom behaves differently. All three methods
--  have fixed signatures, so nothing is lost.
-- ============================================================================

-- Fires the instant audio begins, including every replay after a pause.
-- This is our clock zero.
local Original_PlaySound = SoundQueue.PlaySound
function SoundQueue:PlaySound(soundData)
    Original_PlaySound(self, soundData)
    TextDisplay:OnSoundStarted(soundData)
end

function TextDisplay:OnSoundStarted(soundData)
    -- Resetting to 0 is correct, not a shortcut: ResumeQueue calls PlaySound
    -- again, which replays the file from the beginning with a fresh
    -- full-length timer. The audio restarts, so the pages must restart too.
    pager.clock = 0
    pager.fade  = 0
    pager.index = 0 -- 0 = "needs render", picked up by the Update() that follows
end

-- The single funnel for every queue state change: AddSoundToQueue,
-- RemoveSoundFromQueue (natural finish AND manual cancel/skip), ResumeQueue,
-- and RefreshConfig all call this last.
local Original_UpdateSoundQueueDisplay = SoundQueueUI.UpdateSoundQueueDisplay
function SoundQueueUI:UpdateSoundQueueDisplay()
    Original_UpdateSoundQueueDisplay(self)
    TextDisplay:Update()
end

local Original_UpdatePauseDisplay = SoundQueueUI.UpdatePauseDisplay
function SoundQueueUI:UpdatePauseDisplay()
    Original_UpdatePauseDisplay(self)
    TextDisplay:UpdatePauseVisual()
end
