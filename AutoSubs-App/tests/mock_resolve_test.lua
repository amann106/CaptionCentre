-- Mock-Resolve harness for autosubs_core.lua AddSubtitles.
--
-- Run from the AutoSubs-App directory with stock Lua:
--   lua5.3 tests/mock_resolve_test.lua
--
-- Exercises the real module (build_clip_list, dead-handle retry, per-clip
-- fallback, apply accounting) against a fake timeline/mediaPool that
-- reproduces Resolve's "dead handle" behaviour: a blocked AppendToTimeline
-- returns a truthy handle whose methods all return nil.

local MODULES = (arg and arg[0] and arg[0]:match("(.*/)") or "./") .. "../src-tauri/resources/modules"

loadstring = load -- Lua 5.3 compat for caption_style.write

-- Versioned media pool name of the bundled caption template.
local TEMPLATE_CLIP = "CaptionCentre Caption " .. dofile(MODULES .. "/caption_template_version.lua")
-- Media pool bin the template lives in.
local TEMPLATE_BIN = "CaptionCentre"

-- ---------------------------------------------------------------------------
-- Fusion comp / tool mocks (enough for caption_style.apply)
-- ---------------------------------------------------------------------------
local SETTER_SNIPPET =
    "return function(comp, tool, settings) tool.__applied = settings; return true end"

local function make_tool()
    local tool = { _inputs = {}, _data = { SetInputValues = SETTER_SNIPPET } }
    function tool:SetInput(k, v) self._inputs[k] = v end
    function tool:SetData(k, v) self._data[k] = v end
    function tool:GetData(k) return self._data[k] end
    return tool
end

local function make_comp()
    local comp = { tools = { CaptionCentre = make_tool(), Template = make_tool() } }
    function comp:FindTool(name) return self.tools[name] end
    function comp:FindToolByID(id)
        if id == "TextPlus" then return self.tools.Template end
    end
    function comp:GetPrefs(k)
        if k == "Comp.FrameFormat.Rate" then return "24" end
    end
    -- A caption title has no MediaIn; a footage clip with Fusion work does.
    function comp:GetToolList(_, regId)
        if regId == "MediaIn" then return self.mediaIn and { self.mediaIn } or {} end
        return {}
    end
    return comp
end

-- A footage clip that has a Fusion comp with a Text+ in it (the user's own
-- title work over video): it still has a MediaIn, so it is not a caption.
local function make_footage_fusion_comp()
    local comp = make_comp()
    comp.tools.CaptionCentre = nil
    comp.mediaIn = make_tool()
    return comp
end

-- ---------------------------------------------------------------------------
-- Timeline / media pool mocks
-- ---------------------------------------------------------------------------
-- Calls to API forms the 21.2 README lists as deprecated. Every mock below
-- records them here; the "no deprecated calls" scenario checks it stays empty.
local deprecatedCalls = {}
local function note_deprecated(name)
    deprecatedCalls[#deprecatedCalls + 1] = name
end

local function dead_handle()
    return setmetatable({}, { __index = function() return function() return nil end end })
end

local function make_item(s, e, comp)
    local item = { _start = s, _end = e, _comp = comp, _color = nil }
    function item:GetStart() return self._start end
    function item:GetEnd() return self._end end
    function item:GetFusionCompCount() return self._comp and 1 or 0 end
    function item:GetFusionCompByIndex(i) return i == 1 and self._comp or nil end
    function item:SetClipColor(c) self._color = c end
    function item:GetUniqueId() return "item-" .. tostring(s) end
    return item
end

local function make_timeline(opts)
    opts = opts or {}
    local tl = {
        frameRate = opts.frameRate or 24,
        startFrame = opts.startFrame or 0,
        endFrame = opts.endFrame or 24 * 120,
        tracks = {},
        addTrackWorks = opts.addTrack ~= false,
        timecodes = {},
    }
    for _ = 1, (opts.trackCount or 1) do
        tl.tracks[#tl.tracks + 1] = { locked = false, items = {} }
    end

    function tl:GetStartFrame() return self.startFrame end
    function tl:GetEndFrame() return self.endFrame end
    function tl:GetSetting(k)
        note_deprecated("Timeline.GetSetting")
        if k == "timelineFrameRate" then return tostring(self.frameRate) end
        if k == "timelineDropFrameTimecode" then return "0" end
    end
    function tl:GetSettings()
        return { timelineFrameRate = self.frameRate, timelineDropFrameTimecode = "0" }
    end
    function tl:GetTrackCount() return #self.tracks end
    function tl:AddTrack()
        if not self.addTrackWorks then return false end
        self.tracks[#self.tracks + 1] = { locked = false, items = {} }
        return true
    end
    function tl:DeleteTrack(_, idx) table.remove(self.tracks, idx) end
    function tl:GetIsTrackLocked(_, idx)
        return self.tracks[idx] and self.tracks[idx].locked or false
    end
    function tl:SetTrackLock(_, idx, locked)
        if self.tracks[idx] then self.tracks[idx].locked = locked end
    end
    function tl:GetItemListInTrack(_, idx)
        local track = self.tracks[idx]
        if not track then return {} end
        local list = {}
        for _, it in ipairs(track.items) do list[#list + 1] = it.handle end
        return list
    end
    function tl:GetItemsInTrack(_, idx)
        note_deprecated("Timeline.GetItemsInTrack")
        local track = self.tracks[idx]
        if not track then return nil end
        if #track.items == 0 then return nil end
        local out = {}
        for i, it in ipairs(track.items) do out[i] = it.handle end
        return out
    end
    function tl:DeleteClips(items)
        for _, dead in ipairs(items) do
            for _, track in ipairs(self.tracks) do
                for i = #track.items, 1, -1 do
                    if track.items[i].handle == dead then table.remove(track.items, i) end
                end
            end
        end
        return true
    end
    function tl:SetCurrentTimecode(tc) self.timecodes[#self.timecodes + 1] = tc; return true end
    function tl:GetCurrentTimecode() return self.currentTimecode or "00:00:00:00" end
    function tl:GetIsTrackEnabled(_, idx)
        return self.tracks[idx] ~= nil and self.tracks[idx].enabled ~= false
    end
    function tl:SetTrackEnable(_, idx, en)
        if self.tracks[idx] then self.tracks[idx].enabled = en end
        return true
    end
    function tl:GetMarkInOut() return self.markInOut end
    return tl
end

local function make_media_pool(timeline, opts)
    opts = opts or {}
    local mp = { tl = timeline, templateFPS = opts.templateFPS or 24 }
    for k, v in pairs(opts) do mp[k] = v end

    -- Simple pool: root folder holds one template clip.
    local templateClipName = opts.templateName or TEMPLATE_CLIP
    local templateClip = {
        GetClipProperty = function(_, k)
            local props = {
                ["Clip Name"] = templateClipName,
                FPS = tostring(mp.templateFPS),
                Type = "Generator",
            }
            if k == nil then return props end
            note_deprecated("MediaPoolItem.GetClipProperty(key)")
            return props[k]
        end,
        GetName = function() return templateClipName end,
        GetUniqueId = function() return "tpl-1" end,
    }
    mp.templateClip = templateClip
    local rootFolder = {
        GetSubFolderList = function() return {} end,
        GetClipList = function() return { templateClip } end,
        GetName = function() return "Master" end,
    }
    function mp:GetRootFolder() return rootFolder end
    function mp:GetCurrentFolder() return rootFolder end
    function mp:SetCurrentFolder() end
    function mp:ImportFolderFromFile() return nil end -- mock: no auto-import needed

    -- The behavioural core: a clipInfo that overlaps an occupied slot or
    -- targets a missing/locked track returns a dead handle (truthy, all
    -- methods return nil) exactly like real Resolve.
    function mp:AppendToTimeline(clipInfos)
        if self.batchThrows and #clipInfos > 1 then error("simulated batch failure") end
        local results = {}
        local dropped = {} -- indices this batch silently dropped (sparse table sim)
        for i, ci in ipairs(clipInfos) do
            local track = self.tl.tracks[ci.trackIndex]
            local s = ci.recordFrame
            local durTL = math.max(1, math.floor(
                ((ci.endFrame - ci.startFrame) / self.templateFPS) * self.tl.frameRate + 0.5))
            local e = s + durTL
            local blocked = track == nil or track.locked
            if not blocked then
                for _, it in ipairs(track.items) do
                    if s < it.handle:GetEnd() and e > it.handle:GetStart() then
                        blocked = true
                        break
                    end
                end
            end
            local sparseDrop = self.sparseDrops and self.sparseDrops[i]
            if sparseDrop then
                -- Resolve never placed this clip and returned no handle for it:
                -- the result table has a hole at i.
                results[i] = nil
            elseif blocked then
                results[i] = dead_handle()
            else
                local item = make_item(s, e, self.noComps and nil or make_comp())
                item._sourceTrack = ci.trackIndex
                table.insert(track.items, item and { handle = item } or nil)
                results[i] = item
            end
        end
        return results
    end
    return mp
end

-- ---------------------------------------------------------------------------
-- Global stubs the module expects from Resolve
-- ---------------------------------------------------------------------------
local tl, mp
local project = {}
local projectManager = { GetCurrentProject = function() return project end }
resolve = {
    GetProjectManager = function() return projectManager end,
    Fusion = function() return fusion end,
    OpenPage = function() end,
}
fusion = { SetPrefs = function() end, GetPrefs = function() return nil end, SavePrefs = function() end }
bmd = { wait = function() end, fileexists = function() return false end }

CC_SEP = "/"
CC_MAILBOX = "/tmp/luatest/mailbox"

function CaptionCentre_require(name)
    local chunk = assert(loadfile(MODULES .. "/" .. name .. ".lua"))
    return chunk()
end

-- Resolve objects that survive refresh_project()
local function wire_project(timeline, pool)
    tl, mp = timeline, pool
    project.GetMediaPool = function() return mp end
    project.GetCurrentTimeline = function() return tl end
    project.GetUniqueId = function() return "proj-1" end
end

-- placeholder so module load works before wire_project is called
wire_project(make_timeline {}, nil)
mp = make_media_pool(tl, {})
project.GetMediaPool = function() return mp end

-- ---------------------------------------------------------------------------
-- Load the real module
-- ---------------------------------------------------------------------------
local core = assert(loadfile(MODULES .. "/autosubs_core.lua"))()

-- Inject lazy locals that Init() would populate: `timecode` for JumpToTime.
local fake_timecode = {
    timecode_from_frame_auto = function(f, _, _)
        return string.format("00:00:%02d:%02d", math.floor(f / 24), f % 24)
    end,
    frame_from_timecode = function() return 0 end,
}
for _, fname in ipairs({ "JumpToTime", "AddSubtitles", "GetExportProgress" }) do
    local fn = _G[fname]
    local i = 1
    while true do
        local name = debug.getupvalue(fn, i)
        if not name then break end
        if name == "timecode" then debug.setupvalue(fn, i, fake_timecode) end
        i = i + 1
    end
end

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
local function transcript(list)
    local segs = {}
    for _, p in ipairs(list) do
        segs[#segs + 1] = { start = p[1], ["end"] = p[2], text = p[3] or ("sub-" .. #segs + 1) }
    end
    return { transcriptId = "tx-1", segments = segs }
end

local function req(segs, track, extra)
    local r = {
        func = "AddSubtitles",
        filePath = "/tmp/luatest/tx.json",
        trackIndex = track or "1",
        templateName = TEMPLATE_CLIP,
        subtitleData = transcript(segs),
    }
    if extra then for k, v in pairs(extra) do r[k] = v end end
    -- Transcribed section in seconds; { from, to, wholeTimeline }.
    local sec = extra and extra.section
    if sec then
        r.subtitleData.metadata = {
            captionSection = { start = sec[1], ["end"] = sec[2], wholeTimeline = sec[3] == true },
        }
    end
    return r
end

local function track_items(tl_, idx)
    local out = {}
    for _, it in ipairs(tl_.tracks[idx] and tl_.tracks[idx].items or {}) do
        out[#out + 1] = { it.handle:GetStart(), it.handle:GetEnd() }
    end
    return out
end

local function fmt_items(items)
    local parts = {}
    for _, p in ipairs(items) do parts[#parts + 1] = "[" .. p[1] .. "," .. p[2] .. ")" end
    return table.concat(parts, " ")
end

local PASS, FAIL = 0, 0
local function check(cond, label, extra)
    if cond then PASS = PASS + 1; print("  PASS " .. label)
    else FAIL = FAIL + 1; print("  FAIL " .. label .. (extra and (" -> " .. extra) or "")) end
end

local function run(name, opts)
    tl = make_timeline(opts)
    mp = make_media_pool(tl, opts.pool or {})
    wire_project(tl, mp)
    if opts.occupants then
        for _, occ in ipairs(opts.occupants) do
            local track = tl.tracks[occ.track]
            local item = make_item(occ[1], occ[2], occ.comp)
            track.items[#track.items + 1] = { handle = item }
        end
    end
    print("\n=== " .. name .. " ===")
    local res = AddSubtitles(req(opts.subs, opts.track or "1", opts.reqExtra))
    return res
end

-- ---------------------------------------------------------------------------
-- Scenarios
-- ---------------------------------------------------------------------------

-- S1: empty track, dense captions -> all land on V1, no warning.
do
    local r = run("happy path", { subs = { { 0, 1 }, { 1.2, 2 }, { 2.1, 3 } } })
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#tl.tracks == 1, "no extra tracks", #tl.tracks)
    check(#track_items(tl, 1) == 3, "3 clips on V1", fmt_items(track_items(tl, 1)))
    -- joined clips abut but never overlap
    local items = track_items(tl, 1)
    local clean = true
    for i = 2, #items do if items[i - 1][2] > items[i][1] then clean = false end end
    check(clean, "joined clips don't overlap", fmt_items(items))
end

-- S2: THE BUG — V1 occupied by user footage. Old code: dead handles ->
-- "no Fusion composition" for every clip. New code: retry onto fresh V2.
do
    local r = run("occupied V1 -> retry on fresh track", {
        subs = { { 0, 1 }, { 2, 3 }, { 4, 5 } },
        occupants = { { track = 1, 0, 24 * 60 } }, -- V1 covered for 60s
    })
    check(r and r.ok == true, "ok despite occupied track", tostring(r and r.error))
    check(#tl.tracks == 2, "one fresh track added", #tl.tracks)
    check(#track_items(tl, 1) == 1, "V1 keeps only the occupant", fmt_items(track_items(tl, 1)))
    check(#track_items(tl, 2) == 3, "all 3 captions landed on V2", fmt_items(track_items(tl, 2)))
end

-- S3: a clip in the middle of the caption range (not a caption) -> every
-- caption goes to a new top track; nothing is written around the clip.
do
    local r = run("other clip in range -> new track", {
        subs = { { 0, 1 }, { 2, 3 }, { 4, 5 } },
        occupants = { { track = 1, 2 * 24 - 2, 2 * 24 + 24 } }, -- covers caption 2
    })
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#track_items(tl, 1) == 1, "V1 keeps only the occupant", fmt_items(track_items(tl, 1)))
    check(#tl.tracks == 2 and #track_items(tl, 2) == 3, "all 3 captions on new V2",
        "tracks=" .. #tl.tracks)
end

-- S4: everything blocked and AddTrack fails -> honest error message.
do
    local r = run("all blocked, AddTrack fails", {
        subs = { { 0, 1 }, { 2, 3 } },
        occupants = { { track = 1, 0, 24 * 60 } },
        addTrack = false,
    })
    check(r and r.error ~= nil, "returns error", "got ok=true")
    check(r and r.code == "clips_blocked", "error code tells the UI this was a blocked append",
        tostring(r and r.code))
end

-- S5: subtitles beyond the timeline end are skipped and reported in the
-- structured stats the frontend localizes.
do
    local r = run("bounds skip", {
        subs = { { 0, 1 }, { 2, 3 }, { 500, 501 } },
    }) -- timeline is 120s
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#track_items(tl, 1) == 2, "2 in-range captions placed")
    check(r and r.failed == 1 and r.total == 3 and r.skipped == 1,
        "stats report the skip",
        tostring(r and r.failed) .. "/" .. tostring(r and r.total) ..
            " skipped=" .. tostring(r and r.skipped))
end

-- S6: whole batch call throws -> per-clip fallback still places them.
do
    local r = run("batch throws -> per-clip fallback", {
        subs = { { 0, 1 }, { 2, 3 } },
        pool = { batchThrows = true },
    })
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#track_items(tl, 1) == 2, "per-clip append placed both")
end

-- S7: sparse batch return (index 2 missing from the result table) ->
-- hole detected as dead and retried on a fresh track.
do
    local r = run("sparse batch return", {
        subs = { { 0, 1 }, { 2, 3 }, { 4, 5 } },
        pool = { sparseDrops = { [2] = true } },
    })
    check(r and r.ok == true, "ok", tostring(r and r.error))
    local total = #track_items(tl, 1) + (tl.tracks[2] and #track_items(tl, 2) or 0)
    check(total == 3, "all 3 placed somewhere", fmt_items(track_items(tl, 1)))
end

-- S8: explicit "Add to New Track" (trackIndex "0") -> V2 even though V1 empty.
do
    local r = run("trackIndex 0 = new track", { subs = { { 0, 1 } }, track = "0" })
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#tl.tracks == 2, "new track added", #tl.tracks)
    check(#track_items(tl, 2) == 1, "caption on the new track")
end

-- S9: overlapping same-track captions (clip i ends inside clip i+1) must not
-- deadlock each other on the retry track.
do
    local r = run("overlapping subs on blocked track", {
        subs = { { 0, 3 }, { 1, 4 } }, -- caption 1 overlaps caption 2's range
        occupants = { { track = 1, 0, 24 * 60 } },
    })
    check(r and r.ok == true, "ok", tostring(r and r.error))
    local placed = 0
    for ti = 1, #tl.tracks do placed = placed + #track_items(tl, ti) end
    check(placed - 1 == 2, "both captions landed (one on a spill track)",
        "placed=" .. placed)
end

-- P1-P6: "Remove the previous captions?" (FindTimelineCaptions, then
-- AddSubtitles with captionMode "remove" / "keep").
local function has_item(idx, s, e)
    for _, p in ipairs(track_items(tl, idx)) do
        if p[1] == s and p[2] == e then return true end
    end
    return false
end

-- Builds a timeline: V1 = the user's video (0-60 s), plus `extra` occupants.
local function scene(trackCount, extra)
    tl = make_timeline { trackCount = trackCount }
    mp = make_media_pool(tl, {})
    wire_project(tl, mp)
    local occ = { { track = 1, 0, 24 * 60 } }
    for _, o in ipairs(extra or {}) do occ[#occ + 1] = o end
    for _, o in ipairs(occ) do
        local track = tl.tracks[o.track]
        track.items[#track.items + 1] = { handle = make_item(o[1], o[2], o.comp) }
    end
end

local function old_captions(track)
    return {
        { track = track, 0, 24, comp = make_comp() },
        { track = track, 48, 72, comp = make_comp() },
        { track = track, 96, 120, comp = make_comp() },
    }
end

local WHOLE = { 0, 120, true } -- the mock timeline is 120 s

-- P1: only the user's video (and a footage clip with a Fusion Text+ on it)
-- -> no captions, so the app sends without asking.
do
    print("\n=== FindTimelineCaptions: none ===")
    scene(2, { { track = 2, 0, 48, comp = make_footage_fusion_comp() } })
    local info = FindTimelineCaptions(req({ { 0, 1 } }, "2", { section = WHOLE }))
    check(info.hasCaptions == false and info.total == 0 and #info.tracks == 0, "no captions found",
        tostring(info.total))
end

-- P2: captions on V2 are found with their count and track name.
do
    print("\n=== FindTimelineCaptions: V2 ===")
    scene(2, old_captions(2))
    local info = FindTimelineCaptions(req({ { 0, 1 } }, "2", { section = WHOLE }))
    check(info.hasCaptions == true and info.total == 3, "3 captions found", tostring(info.total))
    check(#info.tracks == 1 and info.tracks[1].index == 2 and info.tracks[1].count == 3
        and info.tracks[1].name == "Video 2", "listed on Video 2",
        info.tracks[1] and (tostring(info.tracks[1].index) .. "/" .. tostring(info.tracks[1].name)))
end

-- P3: "Remove and send" with V2 selected. V2 held only captions, so it is
-- deleted; V3 (now V2) keeps its other clip (outside the caption range) and,
-- as the lowest free track, takes the new captions. The video is untouched.
do
    print("\n=== remove: captions deleted, empty track removed ===")
    local extra = old_captions(2)
    extra[#extra + 1] = { track = 3, 24 * 30, 24 * 31, comp = make_comp() } -- caption on V3
    extra[#extra + 1] = { track = 3, 24 * 40, 24 * 50 }                     -- other clip on V3
    scene(3, extra)
    local r = AddSubtitles(req({ { 0, 1 }, { 2, 3 } }, "2", { captionMode = "remove", section = WHOLE }))
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(r and r.captionsRemoved == 4, "4 caption clips removed", tostring(r and r.captionsRemoved))
    check(#tl.tracks == 2, "emptied V2 deleted, V3 kept (has another clip)", "tracks=" .. #tl.tracks)
    check(#track_items(tl, 1) == 1 and has_item(1, 0, 24 * 60), "video on V1 untouched",
        fmt_items(track_items(tl, 1)))
    check(has_item(2, 24 * 40, 24 * 50) and #track_items(tl, 2) == 3,
        "other clip kept, 2 new captions beside it", fmt_items(track_items(tl, 2)))
    -- The per-track removal report the app logs.
    local rep = r and r.captionRemoval
    local t2, t3 = rep and rep.tracks[1], rep and rep.tracks[2]
    check(rep and rep.tracksBefore == 3 and rep.tracksAfter == 2 and #rep.tracks == 2,
        "removal report: 3 -> 2 tracks, 2 caption tracks", rep and (tostring(rep.tracksBefore) .. "->" ..
        tostring(rep.tracksAfter)) or "no report")
    check(t2 and t2.index == 2 and t2.clipsDeleted == 3 and t2.itemsLeft == 0
        and not tostring(t2.deleteTrackResult):find("^not"), "V2: 3 deleted, 0 left, DeleteTrack called",
        t2 and tostring(t2.deleteTrackResult))
    check(t3 and t3.index == 3 and t3.clipsDeleted == 1 and t3.itemsLeft == 1
        and t3.deleteTrackResult == "not called: track not empty", "V3: 1 deleted, 1 left, not deleted",
        t3 and tostring(t3.deleteTrackResult))
    check(t3 and t3.leftovers and #t3.leftovers == 1 and t3.leftovers[1].isCaption == false
        and t3.leftovers[1].clearedByRecheck == false, "V3: the other clip is reported as a leftover")
end

-- P3b: the batch DeleteClips misses one caption clip: the recheck still sees
-- it, deletes it on its own, and the emptied track is deleted.
do
    print("\n=== remove: batch delete leaves a caption behind ===")
    scene(2, old_captions(2))
    local baseDelete = tl.DeleteClips
    local missed = false
    function tl:DeleteClips(items, ripple)
        if not missed and #items > 1 then
            missed = true
            local some = {}
            for i = 1, #items - 1 do some[i] = items[i] end
            return baseDelete(self, some, ripple)
        end
        return baseDelete(self, items, ripple)
    end
    local r = AddSubtitles(req({ { 0, 1 } }, "2", { captionMode = "remove", section = WHOLE }))
    check(r and r.ok == true, "ok", tostring(r and r.error))
    local t2 = r and r.captionRemoval and r.captionRemoval.tracks[1]
    check(t2 and t2.itemsLeft == 0 and not tostring(t2.deleteTrackResult):find("^not"),
        "leftover caption deleted, track deleted", t2 and tostring(t2.deleteTrackResult))
    local lo = t2 and t2.leftovers and t2.leftovers[1]
    check(lo and #t2.leftovers == 1 and lo.isCaption == true and lo.clearedByRecheck == false
        and lo.deletedSingly == true and lo.start == 96, "leftover reported: caption at 96, deleted singly",
        lo and (tostring(lo.isCaption) .. "/" .. tostring(lo.start) .. "/" .. tostring(lo.deletedSingly)))
    check(#tl.tracks == 2 and #track_items(tl, 2) == 1, "only the new caption on V2", fmt_items(track_items(tl, 2)))
end

-- P3c: the item list lags once (shows a deleted caption): the recheck clears it.
do
    print("\n=== remove: item list lags after the delete ===")
    scene(2, old_captions(2))
    local stale = tl.tracks[2].items[1].handle
    local baseList = tl.GetItemListInTrack
    local lagged = false
    function tl:GetItemListInTrack(kind, idx)
        local list = baseList(self, kind, idx)
        if idx == 2 and not lagged and #list == 0 then
            lagged = true
            return { stale }
        end
        return list
    end
    local r = AddSubtitles(req({ { 0, 1 } }, "2", { captionMode = "remove", section = WHOLE }))
    check(r and r.ok == true, "ok", tostring(r and r.error))
    local t2 = r and r.captionRemoval and r.captionRemoval.tracks[1]
    local lo = t2 and t2.leftovers and t2.leftovers[1]
    check(t2 and t2.itemsLeft == 0 and lo and lo.clearedByRecheck == true and lo.deletedSingly == nil,
        "stale item cleared by the recheck, nothing deleted singly", lo and tostring(lo.clearedByRecheck))
    check(t2 and not tostring(t2.deleteTrackResult):find("^not"), "track deleted",
        t2 and tostring(t2.deleteTrackResult))
end

-- P4: "Remove and send" with V1 (the video) selected: old captions go and
-- the emptied V2 is deleted; V1 holds the video, no track is free, so the
-- new ones land on a new top track (V2 again).
do
    print("\n=== remove: selected track has video ===")
    scene(2, old_captions(2))
    local r = AddSubtitles(req({ { 0, 1 }, { 2, 3 } }, "1", { captionMode = "remove", section = WHOLE }))
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#tl.tracks == 2, "V2 deleted, one new track", "tracks=" .. #tl.tracks)
    check(#track_items(tl, 1) == 1 and has_item(1, 0, 24 * 60), "video on V1 untouched")
    check(#track_items(tl, 2) == 2 and r.captionsRemoved == 3, "3 old removed, only the 2 new on V2",
        fmt_items(track_items(tl, 2)))
end

-- P5: "Keep them and send": the old captions stay, V1 and V2 are busy and
-- there is no V3, so the new ones go on a new top track even though V2 was
-- selected.
do
    print("\n=== keep: new top track ===")
    scene(2, old_captions(2))
    local r = AddSubtitles(req({ { 0, 1 }, { 2, 3 } }, "2", { captionMode = "keep" }))
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(r and r.captionRemoval == nil, "keep: no removal report")
    check(#tl.tracks == 3 and #track_items(tl, 3) == 2, "new captions on new V3", "tracks=" .. #tl.tracks)
    check(#track_items(tl, 2) == 3 and has_item(2, 48, 72), "old captions on V2 untouched",
        fmt_items(track_items(tl, 2)))
    check(#track_items(tl, 1) == 1, "video on V1 untouched")
end

-- P6: no captions, empty V2 selected -> captions go straight onto V2.
do
    print("\n=== no captions: selected free track ===")
    scene(2)
    local r = AddSubtitles(req({ { 0, 1 }, { 2, 3 } }, "2"))
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#tl.tracks == 2 and #track_items(tl, 2) == 2, "both on V2, no new track", "tracks=" .. #tl.tracks)
end

-- P7: "Remove and send", V1 (video) selected, and DeleteTrack reports success
-- but does nothing (as seen in Resolve 21.2): the emptied V2 is left behind
-- and is reused for the new captions; no new track.
do
    print("\n=== remove: DeleteTrack does nothing, emptied V2 reused ===")
    scene(2, old_captions(2))
    function tl:DeleteTrack() return true end
    local r = AddSubtitles(req({ { 0, 1 }, { 2, 3 } }, "1", { captionMode = "remove", section = WHOLE }))
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(r and r.captionsRemoved == 3, "3 old captions removed", tostring(r and r.captionsRemoved))
    local rep = r and r.captionRemoval
    local t2 = rep and rep.tracks[1]
    check(rep and rep.tracksBefore == 2 and rep.tracksAfter == 2 and t2 and t2.index == 2
        and t2.itemsLeft == 0 and t2.deleteTrackResult == "true",
        "removal report shows DeleteTrack true but the track count unchanged",
        rep and t2 and (tostring(rep.tracksAfter) .. " " .. tostring(t2.deleteTrackResult)) or "no report")
    check(#tl.tracks == 2, "no new track added", "tracks=" .. #tl.tracks)
    check(#track_items(tl, 2) == 2 and not has_item(2, 96, 120), "only the 2 new captions on V2",
        fmt_items(track_items(tl, 2)))
    check(#track_items(tl, 1) == 1 and has_item(1, 0, 24 * 60), "video on V1 untouched")
end

-- P8: "Keep them and send" with an empty V3 already there: V1 (video) and V2
-- (old captions) are busy, so the new captions go on the existing V3.
do
    print("\n=== keep: existing empty V3 reused ===")
    scene(3, old_captions(2))
    local r = AddSubtitles(req({ { 0, 1 }, { 2, 3 } }, "1", { captionMode = "keep" }))
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#tl.tracks == 3 and #track_items(tl, 3) == 2, "new captions on existing V3, no new track",
        "tracks=" .. #tl.tracks)
    check(#track_items(tl, 2) == 3, "old captions on V2 untouched", fmt_items(track_items(tl, 2)))
end

-- P9: no captions, empty leftover V2 and V3, V1 (video) selected -> the
-- lowest free track, V2; no new track.
do
    print("\n=== no captions: video track selected, leftover empty V2/V3 ===")
    scene(3)
    local r = AddSubtitles(req({ { 0, 1 }, { 2, 3 } }, "1"))
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#tl.tracks == 3 and #track_items(tl, 2) == 2 and #track_items(tl, 3) == 0,
        "both on V2, V3 still empty, no new track", "tracks=" .. #tl.tracks)
end

-- S1-S9: only captions inside the transcribed section are found / removed.
-- Captions on V2 (24 fps): 0-1 s, 9-11 s (crosses the 10 s edge), 12-13 s,
-- 19.5-20.5 s (crosses the 20 s edge), 20.5-21.5 s, 50-51 s.
local function long_captions()
    local list = {}
    for _, p in ipairs({ { 0, 24 }, { 216, 264 }, { 288, 312 }, { 468, 492 }, { 492, 516 }, { 1200, 1224 } }) do
        list[#list + 1] = { track = 2, p[1], p[2], comp = make_comp() }
    end
    return list
end
local function own_title(tag)
    local comp = make_comp()
    comp.tools.CaptionCentre = nil
    if tag then comp.tools.Template:SetData(tag, "tx-old") end
    return comp
end
local SEC = { 10, 20 }

do
    print("\n=== section: only captions inside or crossing the edge are counted ===")
    scene(2, long_captions())
    local info = FindTimelineCaptions(req({ { 12, 13 } }, "2", { section = SEC }))
    check(info.total == 3 and info.tracks[1].count == 3, "3 of 6 captions counted", tostring(info.total))
    check(info.wholeTimeline == false and info.mustAsk == false, "saved section: may skip the question")
    local none = FindTimelineCaptions(req({ { 32, 33 } }, "2", { section = { 30, 40 } }))
    check(none.hasCaptions == false, "section without captions: nothing to ask", tostring(none.total))
end

do
    print("\n=== section: remove leaves captions outside untouched ===")
    scene(2, long_captions())
    local r = AddSubtitles(req({ { 10, 14 }, { 15, 19 } }, "2", { captionMode = "remove", section = SEC }))
    check(r and r.ok == true and r.captionsRemoved == 3, "3 removed", tostring(r and r.captionsRemoved))
    check(has_item(2, 0, 24) and has_item(2, 492, 516) and has_item(2, 1200, 1224),
        "captions outside kept", fmt_items(track_items(tl, 2)))
    check(#tl.tracks == 2 and #track_items(tl, 2) == 5, "new captions fill the gap on V2, track kept",
        fmt_items(track_items(tl, 2)))
    check(#track_items(tl, 1) == 1, "video untouched")
end

do
    print("\n=== section: batch delete misses one, captions outside still kept ===")
    scene(2, long_captions())
    local baseDelete, missed = tl.DeleteClips, false
    function tl:DeleteClips(items, ripple)
        if not missed and #items > 1 then
            missed = true
            local some = {}
            for i = 1, #items - 1 do some[i] = items[i] end
            return baseDelete(self, some, ripple)
        end
        return baseDelete(self, items, ripple)
    end
    AddSubtitles(req({ { 10, 14 }, { 15, 19 } }, "2", { captionMode = "remove", section = SEC }))
    check(not has_item(2, 468, 492), "missed caption deleted on the recheck", fmt_items(track_items(tl, 2)))
    check(has_item(2, 0, 24) and has_item(2, 492, 516) and has_item(2, 1200, 1224) and #tl.tracks == 2,
        "captions outside kept", fmt_items(track_items(tl, 2)))
end

do
    print("\n=== section: moving the In/Out points later changes nothing ===")
    scene(2, long_captions())
    tl.markInOut = { audio = { ["in"] = 0, out = 2879 } }
    local info = FindTimelineCaptions(req({ { 12, 13 } }, "2", { section = SEC }))
    check(info.total == 3, "still the transcribed section", tostring(info.total))
end

do
    print("\n=== section: timeline that starts at 01:00:00:00 ===")
    scene(2)
    tl.startFrame, tl.endFrame = 86400, 86400 + 2880
    for _, p in ipairs({ { 0, 24 }, { 288, 312 } }) do
        table.insert(tl.tracks[2].items, { handle = make_item(86400 + p[1], 86400 + p[2], make_comp()) })
    end
    local info = FindTimelineCaptions(req({ { 12, 13 } }, "2", { section = SEC }))
    check(info.total == 1, "offset by the start frame", tostring(info.total))
end

do
    print("\n=== section: older transcript without one uses its captions' span ===")
    scene(2, long_captions())
    local info = FindTimelineCaptions(req({ { 12, 13 }, { 14, 16 } }, "2"))
    check(info.total == 1 and info.wholeTimeline == false, "only the captions it overlaps", tostring(info.total))
    check(info.mustAsk == true, "always asks, the section is a guess")
end

do
    print("\n=== section: whole timeline always asks ===")
    scene(2, long_captions())
    local info = FindTimelineCaptions(req({ { 12, 13 } }, "2", { section = WHOLE }))
    check(info.total == 6 and info.wholeTimeline and info.mustAsk, "6 captions, must ask", tostring(info.total))
    local marked = FindTimelineCaptions(req({ { 12, 13 } }, "2", { section = { 0, 120 } }))
    check(marked.wholeTimeline and marked.mustAsk, "In/Out points around everything count as whole")
end

do
    print("\n=== own Text+ titles are never captions ===")
    scene(3, {
        { track = 2, 288, 312, comp = own_title() },
        { track = 2, 336, 360, comp = own_title("CaptionCentreTranscriptId") },
        { track = 2, 384, 408, comp = own_title("AutoSubsTranscriptId") },
    })
    local r = AddSubtitles(req({ { 12, 13 } }, "3", { captionMode = "remove", section = SEC }))
    check(r and r.captionsRemoved == 2, "2 tagged Text+ captions removed", tostring(r and r.captionsRemoved))
    check(has_item(2, 288, 312) and #track_items(tl, 2) == 1, "untagged title kept", fmt_items(track_items(tl, 2)))
    local macro = own_title()
    macro.tools.AutoSubs = make_tool()
    scene(2, { { track = 2, 288, 312, comp = macro } })
    check(FindTimelineCaptions(req({ { 12, 13 } }, "2", { section = SEC })).total == 1, "AutoSubs macro caption found")
end

-- ---------------------------------------------------------------------------
-- Export lifecycle (render job queue, snapshot/restore, start failures)
-- ---------------------------------------------------------------------------

-- Render-side project methods. `r` holds the fake Deliver state; each job is
-- { JobId, rendering, pct, status, err, live }. A `live` job's Completion-
-- Percentage ticks on every status read — how remove_stale_export_jobs(true)
-- tells a running render apart from a stalled one.
local function wire_render(opts)
    opts = opts or {}
    local r = {
        jobs = {},
        presets = {},
        rendering = false,
        nextId = 0,
        deletedJobs = {},
        loadedPresets = {},
        deletedPresets = {},
        savedPresets = {},
        startCalls = 0,
        renderSettings = nil,
        audioOnly = opts.audioOnly ~= false,
        savePreset = opts.savePreset ~= false,
        failStarts = opts.failStarts or 0,
        silentStarts = opts.silentStarts or 0,
        settingsCalls = {},
        startArgs = {},
    }
    function r:add_job(fields)
        self.nextId = self.nextId + 1
        local j = { JobId = "job-" .. self.nextId, rendering = false, pct = 0 }
        for k, v in pairs(fields or {}) do j[k] = v end
        self.jobs[#self.jobs + 1] = j
        return j
    end
    function r:find_job(id)
        for _, j in ipairs(self.jobs) do
            if (j.JobId or j.Id) == id then return j end
        end
    end
    function r:finish_job(id, err)
        local j = self:find_job(id)
        if j then
            j.rendering = false
            j.pct = err and 0 or 100
            j.status = err and "Failed" or "Complete"
            j.err = err
        end
        self.rendering = false
    end
    project.IsRenderingInProgress = function() return r.rendering end
    project.GetRenderJobList = function() return r.jobs end
    project.AddRenderJob = function()
        r.addCalls = (r.addCalls or 0) + 1
        if opts.addJobReturns ~= nil or opts.addJobReturnsNil then
            return opts.addJobReturns -- "" or nil: Resolve could not queue it
        end
        local name = (r.renderSettings and r.renderSettings.CustomName or "unnamed") .. ".wav"
        return r:add_job({ OutputFilename = name }).JobId
    end
    project.DeleteRenderJob = function(_, id)
        r.deletedJobs[#r.deletedJobs + 1] = id
        for i, j in ipairs(r.jobs) do
            if (j.JobId or j.Id) == id then table.remove(r.jobs, i) return true end
        end
        return true
    end
    -- Project.StartRendering(jobIds): a list of job ids, never a bare id.
    project.StartRendering = function(_, ids)
        r.startCalls = r.startCalls + 1
        r.startArgs[#r.startArgs + 1] = ids
        if type(ids) ~= "table" then return false end
        local id = ids[1]
        if r.failStarts > 0 then
            r.failStarts = r.failStarts - 1
            return false
        end
        -- Silent start: Resolve claims success but the job never leaves Ready.
        if r.silentStarts > 0 then
            r.silentStarts = r.silentStarts - 1
            return true
        end
        local j = r:find_job(id)
        if j then j.rendering = true end
        r.rendering = true
        return true
    end
    project.StopRendering = function()
        r.rendering = false
        return true
    end
    project.GetRenderJobStatus = function(_, id)
        local j = r:find_job(id)
        if not j then return nil end
        if j.live then j.pct = (j.pct or 0) + 1 end -- progress ticks each read
        return {
            JobStatus = j.rendering and "Rendering" or (j.status or "Ready"),
            CompletionPercentage = j.pct or 0,
            Error = j.err,
        }
    end
    project.SaveAsNewRenderPreset = function(_, name)
        if not r.savePreset then return false end
        r.presets[name] = true
        r.savedPresets[#r.savedPresets + 1] = name
        return true
    end
    project.LoadRenderPreset = function(_, name)
        if name == "Audio Only" then return r.audioOnly end
        r.loadedPresets[#r.loadedPresets + 1] = name
        return r.presets[name] == true
    end
    project.DeleteRenderPreset = function(_, name)
        r.deletedPresets[#r.deletedPresets + 1] = name
        r.presets[name] = nil
        return true
    end
    -- Settings accumulate across calls like the Deliver page does.
    project.SetRenderSettings = function(_, s)
        r.settingsCalls[#r.settingsCalls + 1] = s
        if opts.rejectSettings and opts.rejectSettings(s) then return false end
        r.renderSettings = r.renderSettings or {}
        for k, v in pairs(s) do r.renderSettings[k] = v end
        return true
    end
    if opts.audioFormats then
        project.GetAudioRenderFormats = function() return opts.audioFormats end
        project.GetAudioRenderCodecs = function(_, ext) return (opts.audioCodecs or {})[ext] end
    else
        project.GetAudioRenderFormats = nil
        project.GetAudioRenderCodecs = nil
    end
    project.GetCurrentRenderFormatAndCodec = function()
        return { format = "quicktime", codec = "h264" }
    end
    project.SetCurrentRenderFormatAndCodec = function(_, f, c)
        r.fmt = tostring(f) .. ":" .. tostring(c)
        return true
    end
    project.GetCurrentRenderMode = function() return 0 end
    project.SetCurrentRenderMode = function(_, m) r.mode = m; return true end
    return r
end

-- opts.timeline: make_timeline options; opts.clips: { {start, endExclusive} }
-- audio clips on A1 (default: one clip over the first minute);
-- opts.range: "entire" (default) or "inout"; opts.markInOut: GetMarkInOut().
-- Each export scenario runs in its own project and timeline (GetUniqueId), so
-- an export a previous scenario left running is never restored into this one.
local exportRunCount = 0
local function run_export(name, r, opts)
    opts = opts or {}
    exportRunCount = exportRunCount + 1
    local runId = exportRunCount
    tl = make_timeline(opts.timeline or { trackCount = 1 })
    tl.GetUniqueId = function() return "export-tl-" .. runId end
    -- an audio clip covering the range so get_clip_boundaries finds content
    local clips = opts.clips or { { 0, 24 * 60 } }
    for i, c in ipairs(clips) do
        tl.tracks[1].items[i] = { handle = make_item(c[1], c[2], nil) }
    end
    tl.markInOut = opts.markInOut
    mp = make_media_pool(tl, {})
    wire_project(tl, mp)
    project.GetUniqueId = function() return "export-proj-" .. runId end
    if opts.setup then opts.setup(tl) end
    print("\n=== " .. name .. " ===")
    return ExportAudio({
        func = "ExportAudio",
        outputDir = "/tmp/luatest/out",
        inputTracks = opts.inputTracks or { 1 },
        exportRange = opts.range or "entire",
    }), r
end

local function has_value(list, v)
    for _, x in ipairs(list) do if x == v then return true end end
    return false
end

-- E1: happy path — job starts, completes, job + backup preset are cleaned up.
do
    local r = wire_render()
    local res = run_export("export completes and restores render state", r)
    check(res and res.started == true, "export started", tostring(res and res.error))
    local pid = res and res.pid
    check(pid ~= nil, "job id reported", tostring(pid))
    r:finish_job(pid)
    local prog = GetExportProgress()
    check(prog and prog.completed == true, "progress reports completion", tostring(prog and prog.error))
    check(has_value(r.deletedJobs, pid), "render job deleted after completion")
    check(#r.savedPresets == 1, "user settings backed up to a temp preset")
    check(has_value(r.loadedPresets, r.savedPresets[1]), "backup preset restored")
    check(has_value(r.deletedPresets, r.savedPresets[1]), "backup preset deleted")
end

-- E2: idle queue — a leftover AutoSubs job is swept before the new export.
do
    local r = wire_render()
    r:add_job({ JobId = "stale-1", OutputFilename = "captioncentre-exported-audio-old.wav" })
    local res = run_export("stale queue entry swept when idle", r)
    check(res and res.started == true, "export started", tostring(res and res.error))
    check(has_value(r.deletedJobs, "stale-1"), "stale job deleted")
end

-- E2b: jobs of the official AutoSubs app (same Deliver queue, its own
-- "autosubs-exported-audio-" prefix) and the user's own jobs are never ours
-- to delete.
do
    local r = wire_render()
    r:add_job({ JobId = "upstream-1", OutputFilename = "autosubs-exported-audio-old.wav" })
    r:add_job({ JobId = "user-1", OutputFilename = "My Edit.mov" })
    local res = run_export("other apps' jobs are left alone", r)
    check(res and res.started == true, "export started", tostring(res and res.error))
    check(not has_value(r.deletedJobs, "upstream-1"), "official AutoSubs job kept")
    check(not has_value(r.deletedJobs, "user-1"), "user's job kept")
end

-- E3: busy queue — an AutoSubs render still making progress must survive the
-- sweep, and the new export reports busy instead of stealing the renderer.
do
    local r = wire_render()
    r:add_job({ JobId = "live-1", OutputFilename = "captioncentre-exported-audio-live.wav", live = true })
    r.rendering = true -- Resolve is mid-render
    local res = run_export("live render is not deleted; export reports busy", r)
    check(res and res.error == true, "busy error returned", tostring(res and res.started))
    check(not has_value(r.deletedJobs, "live-1"), "live job kept")
    check(r:find_job("live-1") ~= nil, "live job still queued")
end

-- E3b: busy queue — a stalled leftover AutoSubs job IS swept, then the export
-- can start once Resolve notices the queue is empty.
do
    local r = wire_render()
    r:add_job({ JobId = "zombie-1", OutputFilename = "captioncentre-exported-audio-zombie.wav" })
    r.rendering = true -- Resolve still reports busy because of the zombie
    -- deleting the zombie clears IsRenderingInProgress on the next check
    local orig_delete = project.DeleteRenderJob
    project.DeleteRenderJob = function(p, id)
        local out = orig_delete(p, id)
        r.rendering = false
        return out
    end
    local res = run_export("stalled job swept while busy; export proceeds", r)
    check(res and res.started == true, "export started after sweep", tostring(res and res.error))
    check(has_value(r.deletedJobs, "zombie-1"), "stalled job deleted")
end

-- E4: job stays 'Ready' after start — one restart attempt, then completes.
do
    local r = wire_render({ silentStarts = 1 })
    local res = run_export("stuck Ready job gets one restart", r)
    check(res and res.started == true, "export started", tostring(res and res.error))
    local pid = res and res.pid
    -- First poll: job never left Ready at 0% -> restart fires.
    local prog = GetExportProgress()
    check(prog and prog.active == true, "still active after restart", tostring(prog and prog.error))
    check(r.startCalls == 2, "StartRendering retried once", "calls=" .. r.startCalls)
    r:finish_job(pid)
    prog = GetExportProgress()
    check(prog and prog.completed == true, "completes after restart")
end

-- E4b: a job that failed with a real error at 0% is NOT restarted.
do
    local r = wire_render()
    local res = run_export("failed job is not restarted", r)
    local pid = res and res.pid
    r:finish_job(pid, "disk full")
    local prog = GetExportProgress()
    check(prog and prog.error == true, "error surfaced", tostring(prog and prog.completed))
    check(r.startCalls == 1, "no restart for a real failure", "calls=" .. r.startCalls)
end

-- E5: StartRendering refuses twice — the start-failure path must still clean
-- the job and restore the user's render settings.
do
    local r = wire_render({ failStarts = 2 })
    local res = run_export("double start failure cleans up", r)
    check(res and res.error == true, "error returned", tostring(res and res.started))
    check(r.startCalls == 2, "StartRendering tried twice", "calls=" .. r.startCalls)
    check(#r.deletedJobs >= 1, "abandoned job deleted")
    check(has_value(r.loadedPresets, r.savedPresets[1] or ""), "user settings restored")
    check(has_value(r.deletedPresets, r.savedPresets[1] or ""), "backup preset deleted")
end

-- E6: cancel mid-export deletes the job and restores settings.
do
    local r = wire_render()
    local res = run_export("cancel cleans up", r)
    check(res and res.started == true, "export started", tostring(res and res.error))
    local pid = res and res.pid
    local cancel = CancelExport()
    check(cancel and cancel.success == true, "cancel succeeded", tostring(cancel and cancel.message))
    check(has_value(r.deletedJobs, pid), "job deleted on cancel")
    check(has_value(r.deletedPresets, r.savedPresets[1] or ""), "backup preset deleted")
end

-- E7: no 'Audio Only' preset and no temp-preset support — falls back to
-- format/codec restore plus a render-settings reset, still completes.
do
    local r = wire_render({ audioOnly = false, savePreset = false })
    local res = run_export("fallback restore without presets", r)
    check(res and res.started == true, "export started", tostring(res and res.error))
    r:finish_job(res and res.pid)
    local prog = GetExportProgress()
    check(prog and prog.completed == true, "completes", tostring(prog and prog.error))
    check(r.fmt == "quicktime:h264", "format/codec restored", tostring(r.fmt))
    check(r.mode == 0, "render mode restored", tostring(r.mode))
end

-- E8: render settings use the documented keys, the mode goes through
-- SetCurrentRenderMode, and StartRendering gets a list of job ids.
do
    local r = wire_render()
    local res = run_export("documented render keys and single clip mode", r)
    check(res and res.started == true, "export started", tostring(res and res.error))
    check(r.mode == 1, "SetCurrentRenderMode(1) for a single clip", tostring(r.mode))
    local s = r.renderSettings or {}
    check(s.ExportVideo == false and s.ExportAudio == true, "ExportVideo=false, ExportAudio=true")
    check(s.SelectAllFrames == false, "SelectAllFrames off so MarkIn/MarkOut apply", tostring(s.SelectAllFrames))
    check(s.TargetDir == "/tmp/luatest/out", "TargetDir set", tostring(s.TargetDir))
    check(type(s.CustomName) == "string" and s.CustomName:sub(1, #"captioncentre-exported-audio-") == "captioncentre-exported-audio-",
        "CustomName carries the export prefix", tostring(s.CustomName))
    local badKey = nil
    for _, call in ipairs(r.settingsCalls) do
        for _, k in ipairs({ "IsExportVideo", "IsExportAudio", "RenderMode" }) do
            if call[k] ~= nil then badKey = k end
        end
    end
    check(badKey == nil, "no undocumented render setting keys", tostring(badKey))
    local arg = r.startArgs[1]
    check(type(arg) == "table" and arg[1] == res.pid and #arg == 1, "StartRendering({ jobId })",
        type(arg) .. " " .. tostring(type(arg) == "table" and arg[1]))
    r:finish_job(res.pid)
    GetExportProgress()
end

-- E9 (#1061): a clip that runs to the very end of the timeline. GetEnd() and
-- GetEndFrame() are exclusive, MarkOut is inclusive: MarkOut must be the last
-- frame, not one past it.
do
    local r = wire_render()
    local res = run_export("#1061 clip to the timeline end, whole timeline", r, {
        timeline = { trackCount = 1, startFrame = 86400, endFrame = 86400 + 240 },
        clips = { { 86400, 86400 + 240 } },
    })
    check(res and res.started == true, "export started", tostring(res and res.error))
    local s = r.renderSettings or {}
    check(s.MarkIn == 86400, "MarkIn is the first frame", tostring(s.MarkIn))
    check(s.MarkOut == 86400 + 239, "MarkOut is the last frame, not GetEnd()", tostring(s.MarkOut))
end

do
    local r = wire_render()
    run_export("#1061 clip ending mid-timeline", r, {
        clips = { { 100, 200 } },
    })
    local s = r.renderSettings or {}
    check(s.MarkIn == 100 and s.MarkOut == 199, "clip [100,200) exports frames 100-199",
        tostring(s.MarkIn) .. "-" .. tostring(s.MarkOut))
end

do
    local r = wire_render()
    run_export("#1061 empty tracks fall back to the whole timeline", r, {
        timeline = { trackCount = 1, startFrame = 0, endFrame = 480 },
        clips = {},
    })
    local s = r.renderSettings or {}
    check(s.MarkIn == 0 and s.MarkOut == 479, "whole timeline is frames 0-479",
        tostring(s.MarkIn) .. "-" .. tostring(s.MarkOut))
end

do
    local r = wire_render()
    run_export("#1061 in/out range (relative marks, inclusive out)", r, {
        timeline = { trackCount = 1, startFrame = 86400, endFrame = 86400 + 2880 },
        clips = { { 86400, 86400 + 2880 } },
        range = "inout",
        markInOut = { audio = { ["in"] = 10, out = 100 } },
    })
    local s = r.renderSettings or {}
    check(s.MarkIn == 86410 and s.MarkOut == 86500, "marks 10..100 render 86410-86500",
        tostring(s.MarkIn) .. "-" .. tostring(s.MarkOut))
end

-- The transcribed section goes back to the app untrimmed: In/Out 24..239 is
-- 1-10 s even though the only audio clip covers 2-4 s.
for _, case in ipairs({
    { "inout", { audio = { ["in"] = 24, out = 239 } }, 1, 10, false },
    { "inout", {}, 0, 100, true },
    { "entire", { audio = { ["in"] = 24, out = 239 } }, 0, 100, true },
}) do
    local r = wire_render()
    local res = run_export("section reported with the audio (" .. case[1] .. ")", r, {
        timeline = { trackCount = 1, startFrame = 86400, endFrame = 86400 + 2400 },
        clips = { { 86448, 86496 } },
        range = case[1],
        markInOut = case[2],
    })
    r:finish_job(res.pid)
    local prog = GetExportProgress()
    local sec = prog and prog.audioInfo and prog.audioInfo.section
    check(sec and sec.start == case[3] and sec["end"] == case[4] and sec.wholeTimeline == case[5],
        "section " .. case[3] .. "-" .. case[4] .. " s",
        sec and (sec.start .. "-" .. sec["end"] .. " " .. tostring(sec.wholeTimeline)) or "none")
end

do
    local r = wire_render()
    run_export("#1061 out mark past the end is clamped", r, {
        timeline = { trackCount = 1, startFrame = 0, endFrame = 240 },
        clips = { { 0, 240 } },
        range = "inout",
        markInOut = { audio = { ["in"] = 0, out = 400 } },
    })
    local s = r.renderSettings or {}
    check(s.MarkOut == 239, "MarkOut clamped to the last frame", tostring(s.MarkOut))
end

-- E10: AddRenderJob() returning "" (job not queued) fails fast with a reason
-- instead of waiting forever on an empty job id.
do
    local r = wire_render({ addJobReturns = "" })
    local res = run_export("AddRenderJob returns an empty id", r)
    check(res and res.error == true, "error returned", tostring(res and res.started))
    check(res and tostring(res.detail):find("AddRenderJob", 1, true) ~= nil, "detail names AddRenderJob",
        tostring(res and res.detail))
    check(r.startCalls == 0, "StartRendering never called", "calls=" .. r.startCalls)
    check(not has_value(r.deletedJobs, ""), "no attempt to delete a job with an empty id")
    check(has_value(r.loadedPresets, r.savedPresets[1] or ""), "user settings restored")
    local prog = GetExportProgress()
    check(prog and prog.active == false, "no export left running", tostring(prog and prog.active))
end

do
    local r = wire_render({ addJobReturnsNil = true })
    local res = run_export("AddRenderJob returns nothing", r)
    check(res and res.error == true, "error returned for a nil job id", tostring(res and res.started))
end

-- E11: no 'Audio Only' preset: WAV + PCM picked from Resolve's own lists.
do
    local r = wire_render({
        audioOnly = false,
        audioFormats = { ["Wave"] = "wav", ["MP3"] = "mp3" },
        audioCodecs = { wav = { ["Linear PCM"] = "LinearPCM" } },
    })
    local res = run_export("WAV codec found by lookup", r)
    check(res and res.started == true, "export started", tostring(res and res.error))
    local s = r.renderSettings or {}
    check(s.AudioFormat == "wav" and s.AudioCodec == "LinearPCM", "AudioFormat/AudioCodec from the lookups",
        tostring(s.AudioFormat) .. "/" .. tostring(s.AudioCodec))
    check(r.fmt == nil, "legacy SetCurrentRenderFormatAndCodec not needed", tostring(r.fmt))
end

do
    local r = wire_render({
        audioOnly = false,
        audioFormats = { ["Wave"] = "wav" },
        audioCodecs = { wav = { ["Linear PCM"] = "LinearPCM" } },
        rejectSettings = function(s) return s.AudioFormat == "wav" end,
    })
    run_export("AudioFormat retried with the format name", r)
    local s = r.renderSettings or {}
    check(s.AudioFormat == "Wave", "format name used when the extension is rejected", tostring(s.AudioFormat))
end

-- E12: a refused core settings call aborts with a reason and cleans up.
do
    local r = wire_render({ rejectSettings = function(s) return s.TargetDir ~= nil end })
    local res = run_export("rejected export settings", r)
    check(res and res.error == true, "error returned", tostring(res and res.started))
    check((r.addCalls or 0) == 0, "no job queued with the wrong settings")
end

-- E13: progress comes from GetRenderJobStatus for our job id.
do
    local r = wire_render()
    local res = run_export("progress from job status", r)
    local job = r:find_job(res.pid)
    job.pct = 40
    local prog = GetExportProgress()
    check(prog and prog.active == true and prog.progress == 40, "progress 40% from the job status",
        tostring(prog and prog.progress))
    r:finish_job(res.pid)
    GetExportProgress()
end

-- ---------------------------------------------------------------------------
-- Restoring the user's project after an audio export: tracks, In/Out marks,
-- page and render settings, on every way an export ends, only ever in the
-- project and timeline the export changed.
-- ---------------------------------------------------------------------------

local function find_upvalue(fn, name)
    local i = 1
    while true do
        local n, v = debug.getupvalue(fn, i)
        if not n then return nil end
        if n == name then return v end
        i = i + 1
    end
end
local export_watchdog = assert(find_upvalue(StartServer, "export_watchdog"), "export_watchdog upvalue")
local abandon_export = assert(find_upvalue(StartServer, "abandon_export"), "abandon_export upvalue")

-- Records page switches and timeline mark / track calls. `tl_` gets 3 audio
-- tracks: A1 and A2 enabled, A3 disabled by the user; marks audio 10..100,
-- no video marks. The export picks A1 only.
local function wire_restore_watch()
    local w = { pages = {}, page = "cut", markCalls = {}, trackSets = 0 }
    resolve.GetCurrentPage = function() return w.page end
    resolve.OpenPage = function(_, p) w.pages[#w.pages + 1] = p; w.page = p; return true end
    w.setup = function(tl_)
        tl_.tracks[3].enabled = false
        tl_.markInOut = { audio = { ["in"] = 10, out = 100 } }
        local origSet = tl_.SetTrackEnable
        tl_.SetTrackEnable = function(self, kind, idx, en)
            w.trackSets = w.trackSets + 1
            return origSet(self, kind, idx, en)
        end
        tl_.SetMarkInOut = function(_, i, o, t)
            w.markCalls[#w.markCalls + 1] = "set " .. t .. " " .. i .. "-" .. o
            return true
        end
        tl_.ClearMarkInOut = function(_, t)
            w.markCalls[#w.markCalls + 1] = "clear " .. t
            return true
        end
    end
    return w
end

local function unwire_restore_watch()
    resolve.GetCurrentPage = nil
    resolve.OpenPage = function() end
    project.GetTimelineCount = nil
    project.GetTimelineByIndex = nil
end

local function tracks_enabled(tl_)
    local out = {}
    for i = 1, #tl_.tracks do out[i] = tl_:GetIsTrackEnabled("audio", i) and "on" or "off" end
    return table.concat(out, ",")
end

local function check_restored(w, tl_, r, label)
    check(tracks_enabled(tl_) == "on,on,off", label .. ": audio tracks back as the user had them",
        tracks_enabled(tl_))
    check(has_value(w.markCalls, "set audio 10-100") and has_value(w.markCalls, "clear video"),
        label .. ": In/Out marks restored", table.concat(w.markCalls, "; "))
    check(w.pages[#w.pages] == "cut", label .. ": back on the user's page", table.concat(w.pages, ","))
    check(has_value(r.loadedPresets, r.savedPresets[1] or "?"), label .. ": render settings restored")
    check(has_value(r.deletedPresets, r.savedPresets[1] or "?"), label .. ": backup preset deleted")
end

-- R1: the export finishes while nobody polls (app closed): the bridge
-- watchdog restores everything, the late poll still gets the result, and a
-- second restore changes nothing.
do
    local r = wire_render()
    local w = wire_restore_watch()
    local res = run_export("finished export restored by the watchdog", r, {
        timeline = { trackCount = 3 }, setup = w.setup,
    })
    check(res and res.started == true, "export started", tostring(res and res.error))
    check(tracks_enabled(tl) == "on,off,off", "unpicked tracks muted during the export", tracks_enabled(tl))
    check(w.page == "deliver", "on the Deliver page during the export", w.page)
    export_watchdog()
    check(#w.markCalls == 0 and tracks_enabled(tl) == "on,off,off", "nothing restored while rendering")
    r:finish_job(res.pid)
    export_watchdog()
    check(has_value(r.deletedJobs, res.pid), "render job deleted without a poll")
    check_restored(w, tl, r, "watchdog")
    local calls, sets, pages = #w.markCalls, w.trackSets, #w.pages
    local prog = GetExportProgress()
    check(prog and prog.completed == true and prog.audioInfo ~= nil, "late poll still reports completion",
        tostring(prog and prog.message))
    export_watchdog()
    CancelExport()
    check(#w.markCalls == calls and w.trackSets == sets and #w.pages == pages, "restore is idempotent")
    unwire_restore_watch()
end

-- R2: a render that fails is restored as soon as the poll sees it.
do
    local r = wire_render()
    local w = wire_restore_watch()
    local res = run_export("failed export restores the project", r, {
        timeline = { trackCount = 3 }, setup = w.setup,
    })
    r:finish_job(res.pid, "disk full")
    local prog = GetExportProgress()
    check(prog and prog.error == true, "failure reported", tostring(prog and prog.message))
    check_restored(w, tl, r, "failed render")
    unwire_restore_watch()
end

-- R3: cancel (also what the app sends when it closes) restores at once.
do
    local r = wire_render()
    local w = wire_restore_watch()
    local res = run_export("cancel restores the project", r, {
        timeline = { trackCount = 3 }, setup = w.setup,
    })
    local cancel = CancelExport()
    check(cancel and cancel.success == true, "cancel succeeded", tostring(cancel and cancel.message))
    check(not r.rendering, "render stopped")
    check_restored(w, tl, r, "cancel")
    local prog = GetExportProgress()
    check(prog and prog.cancelled == true, "poll after cancel reports cancelled", tostring(prog and prog.message))
    unwire_restore_watch()
end

-- R4: start failure restores marks and tracks too, not only render settings.
do
    local r = wire_render({ failStarts = 2 })
    local w = wire_restore_watch()
    local res = run_export("start failure restores the project", r, {
        timeline = { trackCount = 3 }, setup = w.setup,
    })
    check(res and res.error == true, "error returned", tostring(res and res.started))
    check_restored(w, tl, r, "start failure")
    unwire_restore_watch()
end

-- R5: the bridge stops (Exit / takeover / reload) mid export: the render is
-- stopped and the project restored.
do
    local r = wire_render()
    local w = wire_restore_watch()
    local res = run_export("bridge stop restores the project", r, {
        timeline = { trackCount = 3 }, setup = w.setup,
    })
    check(res and res.started == true, "export started", tostring(res and res.error))
    abandon_export()
    check(not r.rendering, "render stopped when the bridge stops")
    check_restored(w, tl, r, "bridge stop")
    unwire_restore_watch()
end

-- R6: the user opens another project mid export. Nothing is touched while
-- it is open (its handles would be the wrong project's); the restore happens
-- once the original project is current again.
do
    local r = wire_render()
    local w = wire_restore_watch()
    local res = run_export("other project open: restore waits", r, {
        timeline = { trackCount = 3 }, setup = w.setup,
    })
    local ownId = project:GetUniqueId()
    local otherCalls = 0
    local saved = {
        IsRenderingInProgress = project.IsRenderingInProgress,
        DeleteRenderJob = project.DeleteRenderJob,
        LoadRenderPreset = project.LoadRenderPreset,
    }
    local current = "other"
    project.GetUniqueId = function() return current == "other" and "someone-else" or ownId end
    for k, fn in pairs(saved) do
        project[k] = function(...)
            if current == "other" then otherCalls = otherCalls + 1 end
            return fn(...)
        end
    end
    r:finish_job(res.pid)
    local sets = w.trackSets
    export_watchdog()
    local prog = GetExportProgress()
    check(prog and prog.error == true, "poll reports the project switch", tostring(prog and prog.message))
    CancelExport()
    export_watchdog()
    check(otherCalls == 0, "no render calls while another project is open", "calls=" .. otherCalls)
    check(w.trackSets == sets and #w.markCalls == 0, "no track or mark changes in the other project")
    current = "own"
    export_watchdog()
    check_restored(w, tl, r, "project reopened")
    for k, fn in pairs(saved) do project[k] = fn end
    unwire_restore_watch()
end

-- R7: the user switched to another timeline of the same project: the restore
-- goes to the export's own timeline, the current one is left alone.
do
    local r = wire_render()
    local w = wire_restore_watch()
    local res = run_export("other timeline current: restore goes to the export's timeline", r, {
        timeline = { trackCount = 3 }, setup = w.setup,
    })
    local exportTl = tl
    local otherTl = make_timeline({ trackCount = 3 })
    otherTl.GetUniqueId = function() return "someone-elses-timeline" end
    otherTl.tracks[1].enabled = false
    otherTl.SetMarkInOut = function() w.markCalls[#w.markCalls + 1] = "WRONG timeline"; return true end
    otherTl.ClearMarkInOut = otherTl.SetMarkInOut
    project.GetCurrentTimeline = function() return otherTl end
    project.GetTimelineCount = function() return 2 end
    project.GetTimelineByIndex = function(_, i) return i == 1 and otherTl or exportTl end
    r:finish_job(res.pid)
    export_watchdog()
    check_restored(w, exportTl, r, "other timeline")
    check(not has_value(w.markCalls, "WRONG timeline"), "current timeline's marks untouched")
    check(tracks_enabled(otherTl) == "off,on,on", "current timeline's tracks untouched", tracks_enabled(otherTl))
    unwire_restore_watch()
end

-- ---------------------------------------------------------------------------
-- Default template import: retried while missing, rate limited, with reasons
-- ---------------------------------------------------------------------------

-- Set a local captured somewhere below fn (e.g. resources_path, which Init()
-- would set) by walking nested upvalues.
local function set_upvalue_deep(fn, name, value, seen)
    seen = seen or {}
    if seen[fn] then return false end
    seen[fn] = true
    local i = 1
    while true do
        local upName, upValue = debug.getupvalue(fn, i)
        if not upName then break end
        if upName == name then
            debug.setupvalue(fn, i, value)
            return true
        end
        if type(upValue) == "function" and set_upvalue_deep(upValue, name, value, seen) then
            return true
        end
        i = i + 1
    end
    return false
end
check(set_upvalue_deep(AddSubtitles, "resources_path", "/tmp/luatest/resources"),
    "test harness can set resources_path")

local DRB_PATH = "/tmp/luatest/resources/caption-bin.drb"
local fakeNow = 1000
local realTime = os.time
local projectSerial = 0

local function make_clip(name, extra)
    local props = { ["Clip Name"] = name, FPS = "24", Type = "Generator" }
    for k, v in pairs(extra or {}) do props[k] = v end
    return {
        GetClipProperty = function(_, k)
            if k == nil then return props end
            note_deprecated("MediaPoolItem.GetClipProperty(key)")
            return props[k]
        end,
        GetName = function() return name end,
        GetUniqueId = function() return "clip-" .. name end,
    }
end

-- A pool without the template; each ImportFolderFromFile call plays the
-- next entry of `results`: "ok" adds our bin, "foreign" adds a bin without
-- the template, anything else returns false.
-- `existing` lists clip names already in a CaptionCentre bin (older template
-- versions from an earlier build).
local function make_import_pool(timeline, results, existing)
    local pool = make_media_pool(timeline, {})
    local nextId = 0
    local function make_folder(name, clips)
        nextId = nextId + 1
        local f = { name = name, clips = clips or {}, subs = {}, id = "folder-" .. nextId }
        function f:GetSubFolderList() return self.subs end
        function f:GetClipList() return self.clips end
        function f:GetName() return self.name end
        function f:GetUniqueId() return self.id end
        return f
    end
    local root = make_folder("Master", { make_clip("Some footage", { Type = "Video" }) })
    if existing then
        local clips = {}
        for _, clipName in ipairs(existing) do clips[#clips + 1] = make_clip(clipName) end
        root.subs[1] = make_folder(TEMPLATE_BIN, clips)
    end
    pool.root = root
    pool.deletedClips = {}
    pool.appendedTemplates = {}
    local baseAppend = pool.AppendToTimeline
    function pool:AppendToTimeline(clipInfos)
        for _, ci in ipairs(clipInfos) do
            self.appendedTemplates[#self.appendedTemplates + 1] = ci.mediaPoolItem:GetName()
        end
        return baseAppend(self, clipInfos)
    end
    pool.importCalls = 0
    pool.deletedFolders = {}
    function pool:GetRootFolder() return root end
    function pool:GetCurrentFolder() return root end
    function pool:ImportFolderFromFile(path)
        self.importCalls = self.importCalls + 1
        self.lastImportPath = path
        local result = results[self.importCalls] or results[#results]
        if result == "ok" then
            root.subs[#root.subs + 1] = make_folder(TEMPLATE_BIN, { make_clip(TEMPLATE_CLIP) })
            return true
        elseif result == "foreign" then
            root.subs[#root.subs + 1] = make_folder("AutoSubs", { make_clip("Basic Template") })
            return true
        end
        return false
    end
    function pool:DeleteFolders(list)
        for _, dead in ipairs(list) do
            self.deletedFolders[#self.deletedFolders + 1] = dead.name
            for i = #root.subs, 1, -1 do
                if root.subs[i] == dead then table.remove(root.subs, i) end
            end
        end
        return true
    end
    function pool:MoveClips(clips, target)
        for _, clip in ipairs(clips) do
            local function remove_from(folder)
                for i = #folder.clips, 1, -1 do
                    if folder.clips[i] == clip then table.remove(folder.clips, i) end
                end
                for _, sub in ipairs(folder.subs) do remove_from(sub) end
            end
            remove_from(root)
            target.clips[#target.clips + 1] = clip
        end
        return true
    end
    function pool:DeleteClips(clips)
        for _, clip in ipairs(clips) do
            self.deletedClips[#self.deletedClips + 1] = clip:GetName()
        end
        return true
    end
    return pool
end

-- A fresh project (the import bookkeeping is per project) with a pool that
-- lacks the template.
local function import_scenario(name, results, drbExists, existing)
    projectSerial = projectSerial + 1
    local id = "import-proj-" .. projectSerial
    tl = make_timeline({})
    mp = make_import_pool(tl, results, existing)
    wire_project(tl, mp)
    project.GetUniqueId = function() return id end
    bmd.fileexists = function(path) return drbExists ~= false and path == DRB_PATH end
    print("\n=== " .. name .. " ===")
    return mp
end

local function send_at(time)
    fakeNow = time
    return AddSubtitles(req({ { 0, 1 } }, "1"))
end

os.time = function(t)
    if t then return realTime(t) end
    return fakeNow
end

-- T1: the .drb is missing -> no import call, and the reason reaches the app.
do
    local pool = import_scenario("template missing, caption-bin.drb missing", { "ok" }, false)
    local r = send_at(1000)
    check(r and r.error == "Template not found", "Template not found error", tostring(r and r.error))
    check(r and tostring(r.detail):find("caption-bin.drb was not found at " .. DRB_PATH, 1, true) ~= nil,
        "detail says the .drb is missing", tostring(r and r.detail))
    check(pool.importCalls == 0, "ImportFolderFromFile not called", tostring(pool.importCalls))
end

-- T2: a failed import is retried on a later request, but not immediately.
do
    local pool = import_scenario("failed import retried later", { "fail", "ok" })
    local r = send_at(1000)
    check(r and r.error == "Template not found", "first request fails", tostring(r and r.error))
    check(r and tostring(r.detail):find("ImportFolderFromFile returned false", 1, true) ~= nil,
        "detail names the failing call", tostring(r and r.detail))
    check(r and tostring(r.detail):find("attempt 1 of 3", 1, true) ~= nil, "detail counts the attempt",
        tostring(r and r.detail))
    check(pool.lastImportPath == DRB_PATH, "imports the bundled .drb", tostring(pool.lastImportPath))

    r = send_at(1005)
    check(pool.importCalls == 1, "no second import within the retry interval", tostring(pool.importCalls))
    check(r and tostring(r.detail):find("ImportFolderFromFile returned false", 1, true) ~= nil,
        "rate-limited request still reports the reason", tostring(r and r.detail))

    r = send_at(1011)
    check(pool.importCalls == 2, "retried after the interval", tostring(pool.importCalls))
    check(r and r.ok == true, "captions placed once the import worked", tostring(r and r.error) .. " " ..
        tostring(r and r.detail))
end

-- T3: gives up after the attempt limit; a forced template refresh re-arms it;
-- a project switch starts over.
do
    local pool = import_scenario("import gives up after the limit", { "fail" })
    send_at(2000)
    send_at(2011)
    send_at(2022)
    local r = send_at(2033)
    check(pool.importCalls == 3, "three attempts, no more", tostring(pool.importCalls))
    check(r and tostring(r.detail):find("will not be retried", 1, true) ~= nil,
        "detail says it gave up", tostring(r and r.detail))

    fakeNow = 2044
    GetTemplates(true)
    check(pool.importCalls == 4, "forced template refresh retries", tostring(pool.importCalls))

    local id = "import-proj-switched"
    project.GetUniqueId = function() return id end
    send_at(2045)
    check(pool.importCalls == 5, "project switch resets the attempts", tostring(pool.importCalls))
end

-- T4: a .drb without our template (e.g. an upstream AutoSubs bin): the bin it
-- created is removed again and the error says what it held.
do
    local pool = import_scenario("imported bin without the template", { "foreign" })
    local r = send_at(3000)
    check(r and tostring(r.detail):find("contains no", 1, true) ~= nil, "detail says the clip is missing",
        tostring(r and r.detail))
    check(r and tostring(r.detail):find("'Basic Template'", 1, true) ~= nil, "detail lists what it held",
        tostring(r and r.detail))
    check(#pool.deletedFolders == 1 and #pool.root.subs == 0, "foreign imported bin removed",
        tostring(#pool.deletedFolders))
end

-- T5-T7: an older template version already in the project's media pool must
-- not stand in for this build's version.
local OLD_TEMPLATE = "CaptionCentre Caption cc-2000-01-01"
check(OLD_TEMPLATE ~= TEMPLATE_CLIP, "old template name differs from the current one")

local function only_used(pool, name)
    if #pool.appendedTemplates == 0 then return false end
    for _, used in ipairs(pool.appendedTemplates) do
        if used ~= name then return false end
    end
    return true
end

local function capture_print(fn)
    local lines, realPrint = {}, print
    print = function(...)
        local parts = {}
        for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
        lines[#lines + 1] = table.concat(parts, " ")
    end
    local ok, result = pcall(fn)
    print = realPrint
    assert(ok, result)
    return result, table.concat(lines, "\n")
end

-- T5: only the old version is in the pool -> the current one is imported and used.
do
    local pool = import_scenario("old template only: current version imported", { "ok" }, nil, { OLD_TEMPLATE })
    local r = send_at(4000)
    check(r and r.ok == true, "captions placed", tostring(r and r.error) .. " " .. tostring(r and r.detail))
    check(pool.importCalls == 1, "current template imported once", tostring(pool.importCalls))
    check(only_used(pool, TEMPLATE_CLIP), "placed clips use the current template",
        table.concat(pool.appendedTemplates, ","))
    check(#pool.deletedClips == 0, "old template clip not deleted", table.concat(pool.deletedClips, ","))
    local names = {}
    for _, clip in ipairs(pool.root.subs[1].clips) do names[#names + 1] = clip:GetName() end
    check(#names == 2 and has_value(names, OLD_TEMPLATE) and has_value(names, TEMPLATE_CLIP),
        "both versions sit in the CaptionCentre bin", table.concat(names, ","))
    -- A saved old-version name also maps to the current version.
    pool.appendedTemplates = {}
    fakeNow = 4001
    r = AddSubtitles(req({ { 2, 3 } }, "1", { templateName = OLD_TEMPLATE }))
    check(r and r.ok == true and only_used(pool, TEMPLATE_CLIP), "saved old name sends the current version",
        table.concat(pool.appendedTemplates, ","))
    local list = GetTemplates(true)
    local animatedEntries = 0
    for _, entry in ipairs(list) do
        if entry.value:find("CaptionCentre Caption", 1, true) then animatedEntries = animatedEntries + 1 end
    end
    check(animatedEntries == 1 and list[1].value == "CaptionCentre Caption",
        "template list shows one CaptionCentre entry", tostring(animatedEntries))
end

-- T6: both versions in the pool -> the current one is used, no import.
do
    local pool = import_scenario("old and current template: no import", { "ok" }, nil,
        { OLD_TEMPLATE, TEMPLATE_CLIP })
    local r = send_at(5000)
    check(r and r.ok == true, "captions placed", tostring(r and r.error) .. " " .. tostring(r and r.detail))
    check(pool.importCalls == 0, "no import", tostring(pool.importCalls))
    check(only_used(pool, TEMPLATE_CLIP), "placed clips use the current template",
        table.concat(pool.appendedTemplates, ","))
end

-- T7: the import fails -> the old version is used, and that is logged.
do
    local pool = import_scenario("import fails: old template used", { "fail" }, nil, { OLD_TEMPLATE })
    local r, log = capture_print(function() return send_at(6000) end)
    check(r and r.ok == true, "captions placed", tostring(r and r.error) .. " " .. tostring(r and r.detail))
    check(pool.importCalls == 1, "import attempted", tostring(pool.importCalls))
    check(only_used(pool, OLD_TEMPLATE), "placed clips use the old template",
        table.concat(pool.appendedTemplates, ","))
    check(log:find("Using older caption template '" .. OLD_TEMPLATE .. "'", 1, true) ~= nil,
        "fallback to the old template is logged", log)
    check(#pool.deletedClips == 0, "old template clip not deleted", table.concat(pool.deletedClips, ","))
end

os.time = realTime
bmd.fileexists = function() return false end

-- ---------------------------------------------------------------------------
-- Preview thumbnails: Timeline.ExportFrame first, ExportCurrentFrameAsStill
-- as the fallback; the response stays { path = <png> }.
-- ---------------------------------------------------------------------------
local function preview_scenario(name, exportFrame)
    tl = make_timeline({ trackCount = 2, startFrame = 86400, endFrame = 86400 + 2400 })
    mp = make_media_pool(tl, {})
    wire_project(tl, mp)
    project.GetUniqueId = function() return "proj-1" end
    local files = {}
    bmd.fileexists = function(path) return files[path] == true end
    local log = { stills = 0, exportFrames = {} }
    tl.ExportFrame = exportFrame and function(self, offset, opts)
        local enabled = {}
        for i = 1, 2 do enabled[i] = self:GetIsTrackEnabled("video", i) end
        log.exportFrames[#log.exportFrames + 1] = { offset = offset, opts = opts, enabled = enabled }
        local result = exportFrame(offset, opts)
        if result.success and opts.filePath then files[opts.filePath] = true end
        return result
    end or nil
    project.ExportCurrentFrameAsStill = function(_, path)
        log.stills = log.stills + 1
        files[path] = true
        return true
    end
    print("\n=== " .. name .. " ===")
    local res = GeneratePreview({ templateName = TEMPLATE_CLIP, exportDir = "/tmp/luatest/previews" })
    bmd.fileexists = function() return false end
    return res, log
end

do
    local res, log = preview_scenario("preview via Timeline.ExportFrame", function()
        return { success = true, width = 1920, height = 1080 }
    end)
    check(res and type(res.path) == "string" and res.path:match("%.png$") ~= nil, "response is { path = png }",
        tostring(res and (res.path or res.detail)))
    local call = log.exportFrames[1]
    check(call ~= nil and call.opts.outputType == "file" and call.opts.filePath == res.path,
        "ExportFrame writes the returned path", tostring(call and call.opts.filePath))
    check(call ~= nil and call.offset == 60, "frame offset is relative to the timeline start (5 s clip, middle)",
        tostring(call and call.offset))
    check(call ~= nil and call.enabled[1] == false and call.enabled[2] == false,
        "other video tracks hidden during the export")
    check(log.stills == 0, "no ExportCurrentFrameAsStill needed", tostring(log.stills))
    check(tl:GetIsTrackEnabled("video", 1) and tl:GetIsTrackEnabled("video", 2), "tracks re-enabled afterwards")
    check(#tl.tracks == 2, "preview track removed", tostring(#tl.tracks))
end

do
    local res, log = preview_scenario("preview falls back without ExportFrame", nil)
    check(res and type(res.path) == "string", "fallback still returns a path", tostring(res and res.detail))
    check(log.stills == 1, "ExportCurrentFrameAsStill used", tostring(log.stills))
end

do
    local res, log = preview_scenario("preview falls back when ExportFrame fails", function()
        return { success = false, error = "simulated" }
    end)
    check(#log.exportFrames == 1 and log.stills == 1, "failed ExportFrame falls back to the still export",
        #log.exportFrames .. "/" .. log.stills)
    check(res and type(res.path) == "string", "path returned", tostring(res and res.detail))
end

-- D1: no deprecated calling conventions anywhere in the scenarios above
-- (Timeline.GetSetting(name), GetItemsInTrack, GetClipProperty(name)).
do
    GetTemplates(true)
    local seen = {}
    for _, name in ipairs(deprecatedCalls) do seen[name] = (seen[name] or 0) + 1 end
    local list = {}
    for name, n in pairs(seen) do list[#list + 1] = name .. " x" .. n end
    check(#deprecatedCalls == 0, "no deprecated Resolve API calls", table.concat(list, ", "))
end

-- W1: Moving a word marker before the preceding word's stored end survives
-- marker application and timing normalization, with and without lead-in.
do
    local macro_file = assert(io.open("../Resolve-Integration/autosubs-macro.setting", "r"))
    local macro_source = macro_file:read("*a")
    macro_file:close()

    local function macro_script(name)
        local key = name .. " = [["
        local start = assert(macro_source:find(key, 1, true), name) + #key
        local finish = assert(macro_source:find("]],", start, true), name)
        return macro_source:sub(start, finish - 1)
    end

    local apply_word_markers = assert(loadstring(macro_script("ApplyWordMarkers")))()
    local scale_word_timing = macro_script("ScaleWordTiming")

    local function check_marker_move(animation_mode, stored_end, expected_start, label)
        local markers = {
            [110] = { customData = "CaptionCentre", note = tostring(stored_end) },
            [126] = { customData = "CaptionCentre" },
        }
        local item = {}
        function item:GetMarkers() return markers end
        function item:DeleteMarkerByCustomData(custom_data)
            for frame, marker in pairs(markers) do
                if marker.customData == custom_data then
                    markers[frame] = nil
                    return true
                end
            end
            return false
        end

        local comp = { __timelineItem = item }
        function comp:GetAttrs(name)
            if name == "COMPN_RenderStart" then return 100 end
            if name == "COMPN_RenderEnd" then return 500 end
        end
        function comp:GetPrefs(name)
            if name == "Comp.FrameFormat.Rate" then return "24" end
        end

        local tool = {
            _inputs = { Text = "one two", AnimationLength = 1, AnimationMode = animation_mode },
            _data = {
                GetTimelineItem = "return function(comp) return comp.__timelineItem end",
                GetDelaySpline = "return function() return {} end",
                ScaleWordTiming = scale_word_timing,
                ApplyWordTiming = "return function(comp, tool, timing) tool._wordTiming = timing end",
            },
        }
        function tool:GetInput(name) return self._inputs[name] end
        function tool:GetData(name) return self._data[name] end

        apply_word_markers(comp, tool)
        check(tool._wordTiming and tool._wordTiming[2].startFrame == expected_start,
            label .. " keeps the moved start",
            tostring(tool._wordTiming and tool._wordTiming[2].startFrame))
        check(tool._wordTiming and tool._wordTiming[1].endFrame == expected_start,
            label .. " caps the preceding end",
            tostring(tool._wordTiming and tool._wordTiming[1].endFrame))
    end

    check_marker_move(1, 38, 26, "marker move without lead-in")
    check_marker_move(2, 50, 38, "marker move with lead-in")
end

-- N1: the names the server looks for match the shipped macro, and none of
-- them is the official AutoSubs app's.
do
    local caption_style = CaptionCentre_require("caption_style")
    local macro_file = assert(io.open("../Resolve-Integration/autosubs-macro.setting", "r"))
    local macro_source = macro_file:read("*a")
    macro_file:close()
    check(macro_source:find("\t\t" .. caption_style.TOOL_NAME .. " = MacroOperator {", 1, true) ~= nil,
        "macro root tool is named " .. caption_style.TOOL_NAME)
    check(not macro_source:find("AutoSubs", 1, true), "macro no longer mentions AutoSubs")
    check(caption_style.TOOL_NAME ~= "AutoSubs" and caption_style.BIN_NAME ~= "AutoSubs"
        and caption_style.DISPLAY_NAME ~= "AutoSubs Caption", "names differ from upstream AutoSubs")
    check(caption_style.is_autosubs_template(TEMPLATE_CLIP), "versioned clip name is recognised")
    check(not caption_style.is_autosubs_template("AutoSubs Caption 2026-09-16"),
        "upstream AutoSubs template is not treated as ours")
end

print(string.format("\n%d passed, %d failed", PASS, FAIL))
os.exit(FAIL == 0 and 0 or 1)
