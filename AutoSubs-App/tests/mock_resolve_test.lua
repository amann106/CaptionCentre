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
local TEMPLATE_CLIP = "CaptionCentre Caption cc-2026-11-24"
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

AUTOSUBS_SEP = "/"
AUTOSUBS_MAILBOX = "/tmp/luatest/mailbox"

function AutoSubs_require(name)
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
            local item = make_item(occ[1], occ[2], nil)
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

-- S3: partial conflict — only the middle caption is blocked.
do
    local r = run("partial block", {
        subs = { { 0, 1 }, { 2, 3 }, { 4, 5 } },
        occupants = { { track = 1, 2 * 24 - 2, 2 * 24 + 24 } }, -- covers caption 2
    })
    check(r and r.ok == true, "ok", tostring(r and r.error))
    check(#track_items(tl, 1) == 3, "V1 has occupant + 2 captions", fmt_items(track_items(tl, 1)))
    check(#tl.tracks == 2, "fresh track for the blocked clip")
    check(#track_items(tl, 2) == 1, "1 caption recovered on V2", fmt_items(track_items(tl, 2)))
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
local function run_export(name, r, opts)
    opts = opts or {}
    tl = make_timeline(opts.timeline or { trackCount = 1 })
    -- an audio clip covering the range so get_clip_boundaries finds content
    local clips = opts.clips or { { 0, 24 * 60 } }
    for i, c in ipairs(clips) do
        tl.tracks[1].items[i] = { handle = make_item(c[1], c[2], nil) }
    end
    tl.markInOut = opts.markInOut
    mp = make_media_pool(tl, {})
    wire_project(tl, mp)
    print("\n=== " .. name .. " ===")
    return ExportAudio({
        func = "ExportAudio",
        outputDir = "/tmp/luatest/out",
        inputTracks = { 1 },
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
local function make_import_pool(timeline, results)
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
    pool.root = root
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
    function pool:MoveClips() return true end
    function pool:DeleteClips() return true end
    return pool
end

-- A fresh project (the import bookkeeping is per project) with a pool that
-- lacks the template.
local function import_scenario(name, results, drbExists)
    projectSerial = projectSerial + 1
    local id = "import-proj-" .. projectSerial
    tl = make_timeline({})
    mp = make_import_pool(tl, results)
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
    local caption_style = AutoSubs_require("caption_style")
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
