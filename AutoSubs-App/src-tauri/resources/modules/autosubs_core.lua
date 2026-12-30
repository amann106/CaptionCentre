---These are global variables given to us by the Resolve embedded LuaJIT environment
---I disable the undefined global warnings for them to stop my editor from complaining
---@diagnostic disable: undefined-global, deprecated
--
-- Resolve 21.1 sandboxes the Lua state that runs Workspace > Scripts scripts:
-- io, ffi, package, require, loadfile, os.execute, os.remove, os.rename and
-- bmd.readdir/createdir are all nil here. Modules are loaded via
-- CaptionCentre_require (see bootstrap.lua) and the bridge to the desktop app
-- is a line-based file mailbox (request.txt / ack.txt / response.txt) read and
-- written with fusion:OpenFile through CaptionCentre_io.

-- Shared access to the Resolve / Fusion scripting environment (see resolve_env.lua).
local resolve_env = CaptionCentre_require("resolve_env")

-- resolve is provided implicitly by the Resolve environment - no need to call Resolve() unless running in terminal
local resolve = resolve_env.get_resolve()
local fusion = resolve_env.get_fusion()

local DEV_MODE = false

-- App version reported by the GetVersion endpoint; used to detect stale servers.
local VERSION = CaptionCentre_require("version")

local function join_path(dir, filename)
    local sep = CC_SEP or "/"
    -- Remove trailing separator from dir, if any
    if dir:sub(-1) == sep then
        return dir .. filename
    else
        return dir .. sep .. filename
    end
end

-- Load external libraries. These are required lazily in Init(), so the language
-- server would otherwise infer them as `nil` here and flag every later use.
---@type any
local json = nil
---@type any
local timecode = nil
---@type any
local font_fallback = nil

-- OS SPECIFIC CONFIGURATION
local resources_path
local main_app
-- Full path to the mailbox request file the desktop app writes (set in Init).
local REQUEST_FILE

-- Load Resolve objects
local projectManager = resolve:GetProjectManager()
local project = projectManager:GetCurrentProject()
local mediaPool = project:GetMediaPool()

local CAPTION_TEMPLATE_VERSION = CaptionCentre_require("caption_template_version")
local caption_style = CaptionCentre_require("caption_style")
local ANIMATED_CAPTION_DISPLAY_NAME = caption_style.DISPLAY_NAME
local ANIMATED_CAPTION = caption_style.versioned_name(CAPTION_TEMPLATE_VERSION)
local CC_BIN = caption_style.BIN_NAME
local MEDIA_POOL_UNAVAILABLE = "Resolve media pool is not available"
-- Every render job we queue is named with this prefix, and leftover jobs are
-- only ever cleaned up by it, so it must stay unique to this app.
local EXPORT_JOB_PREFIX = "captioncentre-exported-audio-"
-- Default caption template import, tracked per project (refresh_project
-- resets it on a project switch). While the template is still missing the
-- import is retried on later requests, but at most
-- TEMPLATE_IMPORT_MAX_ATTEMPTS times per project and never twice within
-- TEMPLATE_IMPORT_RETRY_SECONDS, so a project where it keeps failing is not
-- hammered with imports by every template list refresh. A forced template
-- refresh (the user asking for one) earns a fresh set of attempts. The last
-- failure reason travels back in error messages so the app can show it.
local TEMPLATE_IMPORT_MAX_ATTEMPTS = 3
local TEMPLATE_IMPORT_RETRY_SECONDS = 10
local templateImport = { attempts = 0, lastAttempt = nil, lastError = nil }
local lastProjectId = project:GetUniqueId()
-- Result of the last full media pool template scan (see get_templates):
-- valid only while the pool fingerprint below still matches.
local templatesCache = { fingerprint = nil, list = nil }

-- Refresh the cached project / mediaPool references and detect project
-- switches. When the user opens a different Resolve project the old
-- mediaPool no longer contains the caption template, so the import
-- bookkeeping starts over and get_templates() will try the import again.
-- The template list cache is per project too.
local function refresh_project()
    local current = projectManager:GetCurrentProject()
    if not current then
        return
    end
    project = current
    mediaPool = project:GetMediaPool()
    local currentId = project:GetUniqueId()
    if currentId ~= lastProjectId then
        templateImport = { attempts = 0, lastAttempt = nil, lastError = nil }
        templatesCache.fingerprint = nil
        templatesCache.list = nil
        lastProjectId = currentId
    end
end


-- Global state for an active caption-preset edit session.
-- Populated by OpenPresetEdit, consumed/cleared by SavePresetEdit or
-- CancelPresetEdit. Holds just enough Resolve handles to read the tool's input
-- values and tear the temporary clip down again.
local presetEditSession = nil

-- Global state for export operations
local currentExportJob = {
    active = false,
    pid = nil,
    progress = 0,
    cancelled = false,
    startTime = nil,
    audioInfo = {
        path = "",
        markIn = 0,  -- mark in (frames) - may display in UI as timecode
        markOut = 0, -- mark out (frames) - may display in UI as timecode
        offset = 0   -- offset on timeline in seconds (regardless of timeline start)
    },
    -- Everything below the restore fields is captured by ExportAudio before it
    -- changes anything, and put back by restore_export_state() as soon as the
    -- export ends, however it ends.
    trackStates = nil, -- audio track enabled states
    clipBoundaries = nil,
    savedMarks = nil, -- raw GetMarkInOut() dict (relative frame values)
    -- Render config captured before ExportAudio pushes audio-only settings.
    renderSnapshot = nil,
    pageToRestore = nil, -- the Resolve page the user was on
    -- The project and timeline (GetUniqueId) the export changed: the restore
    -- touches nothing else.
    projectId = nil,
    timelineId = nil,
    restorePending = false,
    -- How the export ended, kept for a progress poll that comes after the
    -- bridge watchdog already settled it.
    finalResult = nil,
    -- One-shot flag: a job that never left the queue gets a single restart.
    restartAttempted = false,
    restartedAt = nil
}

-- Helper that wraps a Resolve-facing operation in pcall and returns a
-- structured `{ error = <short reason>, detail = <underlying error> }` on
-- failure, or the function's result on success. Used so the frontend error
-- dialog can surface the actual error from Resolve instead of a generic
-- "something went wrong".
local function make_error(short, detail, code)
    -- `code` lets the frontend localize this failure (it maps the code to a
    -- translation key); `error`/`detail` stay as the raw technical fallback.
    return { error = short, detail = tostring(detail or ""), code = code }
end

-- Convert seconds to frames based on the timeline frame rate
local function to_frames(seconds, frameRate)
    return seconds * frameRate
end

-- One timeline setting. Timeline.GetSetting(name) is a deprecated calling
-- convention in the 21.2 scripting README ("Use GetSettings() instead, which
-- returns a dict of all settings, and index into the result"), so read the
-- dict; GetSetting is only a fallback for builds without GetSettings.
local function timeline_setting(timeline, key)
    if timeline == nil then return nil end
    local okFn, getSettings = pcall(function() return timeline.GetSettings end)
    if okFn and type(getSettings) == "function" then
        local ok, settings = pcall(getSettings, timeline)
        if ok and type(settings) == "table" and settings[key] ~= nil then
            return settings[key]
        end
    end
    local okOld, getSetting = pcall(function() return timeline.GetSetting end)
    if okOld and type(getSetting) == "function" then
        local ok, value = pcall(getSetting, timeline, key)
        if ok then return value end
    end
    return nil
end

-- Resolve reports a clip's or timeline's end as the frame *after* its last
-- one (TimelineItem:GetEnd() = GetStart() + GetDuration(), and likewise
-- Timeline:GetEndFrame()), while render MarkIn/MarkOut and GetMarkInOut()
-- are inclusive frames. Everything in the export path works on inclusive
-- [first, last] ranges and converts with this helper. Issue #1061: passing an
-- exclusive end as MarkOut put the render range one frame past the timeline,
-- and the job never rendered.
local function last_frame_of(exclusiveEnd)
    return exclusiveEnd - 1
end

-- input of time in seconds
function JumpToTime(seconds)
    local timeline = project:GetCurrentTimeline()
    local frameRate = tonumber(timeline_setting(timeline, "timelineFrameRate"))
    local frames = to_frames(seconds, frameRate) + timeline:GetStartFrame() + 1
    local tc = timecode.timecode_from_frame_auto(frames, frameRate,
        timeline_setting(timeline, "timelineDropFrameTimecode"))
    timeline:SetCurrentTimecode(tc)
end

-- List of title strings to search for
local titleStrings = {
    "Título – Fusion", -- Spanish
    "Título Fusion", -- Portuguese
    "Generator", -- English (older versions)
    "Fusion Title", -- English
    "Titre Fusion", -- French
    "Титры на стр. Fusion", -- Russian
    "Fusion Titel", -- German
    "Titolo Fusion", -- Italian
    "Fusionタイトル", -- Japanese
    "Fusion标题", -- Chinese
    "퓨전 타이틀", -- Korean (some Resolve versions)
    "Fusion 타이틀", -- Korean (Resolve 21)
    "Tiêu đề Fusion", -- Vietnamese
    "Fusion Titles" -- Thai
}

-- Helper function to check if a string is in the titleStrings list
-- Build quick lookup set for titleStrings for O(1) membership checks
local titleSet = {}
for _, t in ipairs(titleStrings) do
    titleSet[t] = true
end

local function is_matching_title(title)
    return titleSet[title] == true
end

-- Resolve exposes media pool folders / clips as either tables or userdata
-- depending on the host version, so never test for "table" alone.
local function is_api_object(obj)
    local t = type(obj)
    return t == "table" or t == "userdata"
end

-- Resolve can return nil instead of an empty list from GetSubFolderList /
-- GetClipList (e.g. while a project is still loading), which crashes ipairs().
local function safe_list(list)
    if type(list) == "table" then
        return list
    end
    return {}
end

local function call_api(obj, method, ...)
    if not is_api_object(obj) then
        return nil
    end
    local ok, fn = pcall(function() return obj[method] end)
    if not ok or type(fn) ~= "function" then
        return nil
    end
    local callOk, result = pcall(fn, obj, ...)
    if not callOk then
        return nil
    end
    return result
end

-- MediaPoolItem.GetClipProperty(name) is a deprecated calling convention in
-- the 21.2 scripting README ("Use GetClipProperty() instead, which returns a
-- dict of all clip properties, and index into the result"). Building that
-- dict costs more than one key did, so name lookups, which are most of them,
-- use MediaPoolItem.GetName() ("Returns the clip name") instead, and only
-- the other keys read the dict. Both calls can fail on clips Resolve has not
-- fully resolved yet, hence call_api.
local function clip_properties(clip)
    local props = call_api(clip, "GetClipProperty")
    if type(props) == "table" then
        return props
    end
    return nil
end

local function clip_name(clip)
    local name = call_api(clip, "GetName")
    if type(name) == "string" then
        return name
    end
    local props = clip_properties(clip)
    return props and props["Clip Name"]
end

local function clip_property(clip, key)
    if key == "Clip Name" then
        return clip_name(clip)
    end
    local props = clip_properties(clip)
    return props and props[key]
end

local function walk_media_pool(folder, onClip)
    if not is_api_object(folder) then
        return
    end

    -- Recurse into subfolders first
    for _, subfolder in ipairs(safe_list(call_api(folder, "GetSubFolderList"))) do
        local stop = walk_media_pool(subfolder, onClip)
        if stop then return true end
    end

    -- Visit all clips in this folder
    for _, clip in ipairs(safe_list(call_api(folder, "GetClipList"))) do
        local stop = onClip(clip, folder)
        if stop then return true end
    end
end

local get_templates
local find_caption_template
local get_video_tracks
local get_audio_tracks

-- Any name of the bundled animated template (the display name, this build's
-- versioned name, or an older version's name saved by an earlier build) means
-- this build's version: an older copy left in the media pool must never stand
-- in for it while the current one can be imported.
local function resolve_template_name(templateName)
    if caption_style.is_autosubs_template(templateName) then
        return ANIMATED_CAPTION
    end
    return templateName
end

local function get_root_subfolder(rootFolder, folderName)
    for _, subfolder in ipairs(safe_list(call_api(rootFolder, "GetSubFolderList"))) do
        if call_api(subfolder, "GetName") == folderName then
            return subfolder
        end
    end
    return nil
end

-- Exact-name lookup. Animated-template names resolve to this build's
-- versioned name, so an older version never matches here; see
-- find_older_caption_template for the explicit fallback.
local function find_template_item(folder, templateName)
    local template, sourceBin
    templateName = resolve_template_name(templateName)
    walk_media_pool(folder, function(clip, clipFolder)
        if clip_property(clip, "Clip Name") == templateName then
            template = clip
            sourceBin = clipFolder
            return true
        end
    end)
    return template, sourceBin
end

-- Any version of the bundled animated template other than this build's, for
-- when the current version cannot be imported. Returns the clip and its name.
local function find_older_caption_template(folder)
    local template, templateName
    walk_media_pool(folder, function(clip)
        local clipName = clip_property(clip, "Clip Name")
        if clipName ~= ANIMATED_CAPTION and caption_style.is_autosubs_template(clipName) then
            template, templateName = clip, clipName
            return true
        end
    end)
    return template, templateName
end

-- Unique ids of the root folder's direct subfolders, or nil when any of them
-- can't report one (then newly imported folders can't be told apart).
local function subfolder_ids(rootFolder)
    local ids = {}
    for _, folder in ipairs(safe_list(call_api(rootFolder, "GetSubFolderList"))) do
        local id = call_api(folder, "GetUniqueId")
        if id == nil then return nil end
        ids[id] = true
    end
    return ids
end

-- Root subfolders that were not there before (by unique id), or nil when
-- that can't be determined.
local function subfolders_added(rootFolder, beforeIds)
    if beforeIds == nil then return nil end
    local added = {}
    for _, folder in ipairs(safe_list(call_api(rootFolder, "GetSubFolderList"))) do
        local id = call_api(folder, "GetUniqueId")
        if id == nil then return nil end
        if not beforeIds[id] then
            added[#added + 1] = folder
        end
    end
    return added
end

-- A few clip names from the given folders, for error messages.
local function describe_folder_contents(folders)
    local names = {}
    for _, folder in ipairs(folders) do
        walk_media_pool(folder, function(clip)
            names[#names + 1] = "'" .. tostring(clip_name(clip)) .. "'"
            if #names >= 5 then return true end
        end)
        if #names >= 5 then break end
    end
    if #names == 0 then return "no clips" end
    return table.concat(names, ", ")
end

-- Import caption-bin.drb from the app's resources and return the template
-- clip, or nil plus the reason it failed.
local function import_default_template(rootFolder)
    if resources_path == nil or resources_path == "" then
        return nil, "the CaptionCentre resources folder is not known (the Resolve script did not finish starting)"
    end
    local drbPath = join_path(resources_path, "caption-bin.drb")
    local okExists, exists = pcall(function() return bmd.fileexists(drbPath) end)
    if okExists and exists == false then
        return nil, "caption-bin.drb was not found at " .. drbPath
    end

    -- The bin our template is moved into, looked up before the import adds a
    -- second one of the same name.
    local targetBin = get_root_subfolder(rootFolder, CC_BIN)
    local beforeIds = subfolder_ids(rootFolder)

    print("Default template not found. Importing default template...")
    local previousFolder = nil
    pcall(function()
        previousFolder = mediaPool:GetCurrentFolder()
        mediaPool:SetCurrentFolder(rootFolder)
    end)
    local imported, importResult = pcall(function()
        return mediaPool:ImportFolderFromFile(drbPath)
    end)
    if previousFolder then
        pcall(function()
            mediaPool:SetCurrentFolder(previousFolder)
        end)
    end
    if not imported then
        return nil, "ImportFolderFromFile raised an error for " .. drbPath .. ": " .. tostring(importResult)
    end
    if not importResult then
        return nil, "ImportFolderFromFile returned " .. tostring(importResult) .. " for " .. drbPath
    end

    -- Look for the template only in what the import added, so a stale copy
    -- elsewhere in the pool is never mistaken for the fresh one.
    local newFolders = subfolders_added(rootFolder, beforeIds)
    local template, sourceBin
    if newFolders ~= nil then
        for _, folder in ipairs(newFolders) do
            template, sourceBin = find_template_item(folder, ANIMATED_CAPTION)
            if template then break end
        end
    else
        template, sourceBin = find_template_item(rootFolder, ANIMATED_CAPTION)
    end

    if not template or not sourceBin then
        local reason = "caption-bin.drb was imported from " .. drbPath ..
            " but contains no '" .. ANIMATED_CAPTION_DISPLAY_NAME .. "' clip"
        if newFolders ~= nil then
            reason = reason .. " (it holds " .. describe_folder_contents(newFolders) .. ")"
            -- Those bins were created by this import a moment ago: remove
            -- them rather than leave a foreign bin in the user's media pool.
            if #newFolders > 0 then
                pcall(function() mediaPool:DeleteFolders(newFolders) end)
            end
        end
        return nil, reason
    end
    if not targetBin then
        return template
    end

    local moved, moveResult = pcall(function()
        return mediaPool:MoveClips({ template }, targetBin)
    end)
    if not moved or not moveResult then
        -- The template is in the pool and usable from the imported bin.
        print("Failed to move imported caption template into the '" .. CC_BIN .. "' media pool folder")
        return template
    end

    -- Older template versions in the bin are left alone: captions already on
    -- timelines came from them, and they are the fallback if a later import fails.
    local remainingClips = safe_list(call_api(sourceBin, "GetClipList"))
    if #remainingClips > 0 then
        mediaPool:DeleteClips(remainingClips)
    end
    mediaPool:DeleteFolders({ sourceBin })
    return template
end

-- Find the bundled caption template, importing it when it is missing.
-- Returns the template clip, or nil plus the reason it is not available.
local function ensure_default_template(rootFolder)
    local template = find_template_item(rootFolder, ANIMATED_CAPTION)
    if template then
        return template
    end

    local state = templateImport
    if state.attempts >= TEMPLATE_IMPORT_MAX_ATTEMPTS then
        return nil, string.format(
            "the default caption template import failed %d times in this project and will not be retried " ..
            "until the template list is refreshed or the project is reopened; last error: %s",
            state.attempts, tostring(state.lastError))
    end
    local now = os.time()
    if state.lastAttempt ~= nil and now - state.lastAttempt < TEMPLATE_IMPORT_RETRY_SECONDS then
        return nil, state.lastError or "the default caption template import was attempted moments ago"
    end

    state.attempts = state.attempts + 1
    state.lastAttempt = now
    local importErr
    template, importErr = import_default_template(rootFolder)
    if template then
        state.lastError = nil
        return template
    end
    state.lastError = string.format("%s (import attempt %d of %d)",
        tostring(importErr or "unknown error"), state.attempts, TEMPLATE_IMPORT_MAX_ATTEMPTS)
    print("[CaptionCentre] Default caption template import failed: " .. state.lastError)
    return nil, state.lastError
end

-- Cheap structural fingerprint of the media pool: one API call per folder
-- (subfolder list + clip list) rather than one per clip. Used to skip the
-- expensive template scan when nothing moved. It can't see same-count
-- edits (a renamed or swapped title), which is why callers may force a
-- rescan.
local function media_pool_fingerprint(rootFolder)
    local parts = {}
    local function visit(folder)
        for _, subfolder in ipairs(safe_list(call_api(folder, "GetSubFolderList"))) do
            visit(subfolder)
        end
        parts[#parts + 1] = tostring(call_api(folder, "GetName"))
            .. "#" .. tostring(#safe_list(call_api(folder, "GetClipList")))
    end
    if is_api_object(rootFolder) then
        visit(rootFolder)
    end
    return table.concat(parts, "|")
end

-- Get a list of all Text+ templates in the media pool. The scan costs one
-- marshaled Resolve API call per media pool clip, which stalls the mailbox
-- loop for a long time on large pools (the app's template dropdown used to
-- time out waiting for it), so the result is cached per project and only
-- re-scanned when the fingerprint above changes or `force` is set.
get_templates = function(force)
    local rootFolder = call_api(mediaPool, "GetRootFolder")
    if not force and templatesCache.list ~= nil
        and media_pool_fingerprint(rootFolder) == templatesCache.fingerprint then
        return templatesCache.list
    end

    -- A forced refresh is the user asking again: give a template import that
    -- gave up a fresh set of attempts (still rate limited).
    if force then
        templateImport.attempts = 0
    end

    local t = {}
    local hasAnimated = ensure_default_template(rootFolder) ~= nil

    walk_media_pool(rootFolder, function(clip)
        -- One property dict per clip gives both the Type filter and the name
        -- (the keyed GetClipProperty(name) form is deprecated).
        local props = clip_properties(clip)
        if not props or not is_matching_title(props["Type"]) then
            return
        end
        local clipName = props["Clip Name"] or clip_name(clip)
        if clipName == nil then
            return
        end
        -- Any versioned "CaptionCentre Caption <version>" clip (and legacy
        -- unversioned copies) collapse into a single user-facing entry.
        if caption_style.is_autosubs_template(clipName) then
            hasAnimated = true
        else
            table.insert(t, { label = clipName, value = clipName })
        end
    end)

    if hasAnimated then
        table.insert(t, 1, { label = ANIMATED_CAPTION_DISPLAY_NAME, value = ANIMATED_CAPTION_DISPLAY_NAME })
    end

    -- Fingerprint after the scan: ensure_default_template may have imported,
    -- moved or deleted clips, so the stored value reflects the final state.
    templatesCache.fingerprint = media_pool_fingerprint(rootFolder)
    templatesCache.list = t
    return t
end

-- Find a template clip by name. For the bundled animated template (any of
-- its names) this is this build's version, imported when the media pool
-- lacks it; only when that import fails does an older version stand in (and
-- that is logged). Returns the clip (or nil), the name of the clip used, and
-- the import error if there was one.
find_caption_template = function(rootFolder, templateName)
    templateName = resolve_template_name(templateName)
    local template = find_template_item(rootFolder, templateName)
    if template or templateName ~= ANIMATED_CAPTION then
        return template, templateName
    end
    local imported, importErr = ensure_default_template(rootFolder)
    if imported then
        return imported, ANIMATED_CAPTION
    end
    local older, olderName = find_older_caption_template(rootFolder)
    if older then
        print("[CaptionCentre] Using older caption template '" .. tostring(olderName) ..
            "' because '" .. ANIMATED_CAPTION .. "' could not be imported: " .. tostring(importErr))
        return older, olderName, importErr
    end
    return nil, ANIMATED_CAPTION, importErr
end

function GetTimelineInfo()
    -- Get project and media pool (resets template-import flag on project switch)
    refresh_project()

    -- Get timeline info
    local timelineInfo = {}
    local success, err = pcall(function()
        local timeline = project:GetCurrentTimeline()
        timelineInfo = {
            name = timeline:GetName(),
            timelineId = timeline:GetUniqueId(),
            timelineStart = timeline:GetStartFrame() / timeline_setting(timeline, "timelineFrameRate"),
            projectName = project:GetName(),
            -- Two projects can share a name, so anything caching per project
            -- needs the id. Older Resolve builds have no GetUniqueId on
            -- Project, hence the pcall and the empty-string fallback.
            projectId = (function()
                local ok, id = pcall(project.GetUniqueId, project)
                return (ok and type(id) == "string") and id or ""
            end)(),
        }
    end)
    if not success then
        print("Error retrieving timeline info:", err)
        timelineInfo = {
            timelineId = "",
            name = "No timeline selected"
        }
    else
        timelineInfo["outputTracks"] = get_video_tracks()
        timelineInfo["inputTracks"] = get_audio_tracks()
    end
    return timelineInfo
end

function GetTemplates(force)
    refresh_project()
    return get_templates(force)
end

function GetVersion()
    return { version = VERSION, captionTemplateVersion = CAPTION_TEMPLATE_VERSION }
end

-- Get a list of possible output tracks for subtitles
get_video_tracks = function()
    local tracks = {}
    local createNewTrack = {
        value = "0",
        label = "Add to New Track"
    }
    table.insert(tracks, createNewTrack)

    local success, err = pcall(function()
        local timeline = project:GetCurrentTimeline()
        local trackCount = timeline:GetTrackCount("video")
        for i = 1, trackCount do
            local track = {
                value = tostring(i),
                label = timeline:GetTrackName("video", i)
            }
            table.insert(tracks, track)
        end
    end)
    return tracks
end

get_audio_tracks = function()
    local tracks = {}
    local success, err = pcall(function()
        local timeline = project:GetCurrentTimeline()
        local trackCount = timeline:GetTrackCount("audio")
        for i = 1, trackCount do
            local track = {
                value = tostring(i),
                label = timeline:GetTrackName("audio", i)
            }
            table.insert(tracks, track)
        end
    end)
    return tracks
end

-- Snapshot the user's render configuration before ExportAudio overwrites it.
-- A temporary preset captures the whole deliver state (format, codec, target
-- dir, export flags); the format/codec + render-mode reads are a fallback for
-- Resolve versions where SaveAsNewRenderPreset fails.
local function snapshot_render_state()
    local snap = { presetName = nil, formatCodec = nil, renderMode = nil }
    pcall(function()
        local name = "CaptionCentre-Backup-" .. os.date("!%Y%m%d-%H%M%S") .. "-" .. tostring(math.random(1000, 9999))
        if project:SaveAsNewRenderPreset(name) then
            snap.presetName = name
        end
    end)
    pcall(function() snap.formatCodec = project:GetCurrentRenderFormatAndCodec() end)
    pcall(function() snap.renderMode = project:GetCurrentRenderMode() end)
    return snap
end

-- Remove our render job from the Deliver queue of `proj` and restore the
-- user's pre-export render configuration. Only restore_export_state() calls
-- this, with the project the export ran in (checked by id).
local function cleanup_render_job(proj, job)
    local pid = job.pid
    if pid ~= nil then
        pcall(function() proj:DeleteRenderJob(pid) end)
        job.pid = nil
    end

    local snap = job.renderSnapshot
    job.renderSnapshot = nil
    if snap == nil then return end
    if snap.presetName ~= nil then
        pcall(function() proj:LoadRenderPreset(snap.presetName) end)
        pcall(function() proj:DeleteRenderPreset(snap.presetName) end)
    else
        if type(snap.formatCodec) == "table" and snap.formatCodec["format"] and snap.formatCodec["codec"] then
            pcall(function()
                proj:SetCurrentRenderFormatAndCodec(snap.formatCodec["format"], snap.formatCodec["codec"])
            end)
        end
        if snap.renderMode ~= nil then
            pcall(function() proj:SetCurrentRenderMode(snap.renderMode) end)
        end
        -- No preset snapshot to reload, and the API can't read render settings
        -- back — the best possible restore is resetting the export flags and
        -- frame range we pushed to conventional defaults rather than leaving
        -- the user on audio-only settings. Keys per RenderSettings in the
        -- 21.2 scripting reference.
        pcall(function()
            proj:SetRenderSettings({
                ExportVideo = true,
                ExportAudio = true,
                SelectAllFrames = true
            })
        end)
    end
    -- A render preset may or may not carry the render mode, so put it back
    -- either way (SetCurrentRenderMode: 0 individual clips, 1 single clip).
    if snap.presetName ~= nil and snap.renderMode ~= nil then
        pcall(function() proj:SetCurrentRenderMode(snap.renderMode) end)
    end
end

-- ---------------------------------------------------------------------------
-- Putting the project back after an audio export
--
-- ExportAudio changes the user's project in four ways: it mutes the audio
-- tracks they did not pick, moves Resolve to the Deliver page, rewrites the
-- render settings (and queues a render job), and the render's MarkIn/MarkOut
-- move the timeline's In/Out marks. restore_export_state() puts all four
-- back as soon as the export no longer needs them, on every way an export
-- ends: finished or failed (seen by a progress poll, or by the bridge loop's
-- own watchdog when the app is gone and nobody polls), failed to start,
-- cancelled (the app also sends CancelExport when it closes), and the bridge
-- loop stopping (Exit, a takeover by a new launch, a reload). Each part is
-- cleared once it has been put back, so calling it again does nothing.
--
-- It only ever touches the project and timeline the export changed. The
-- project is fetched fresh and compared by GetUniqueId(): using a handle
-- from a project that is no longer open crashes Resolve (measured). The
-- timeline is looked up by id inside that project. While another project is
-- open nothing is touched and the restore stays pending; the watchdog
-- finishes it once the user opens that project again.
-- ---------------------------------------------------------------------------

local function unique_id(obj)
    local id = call_api(obj, "GetUniqueId")
    if type(id) == "string" and id ~= "" then return id end
    return nil
end

-- The project `job` ran in, fetched fresh, or nil when another project (or
-- none) is open now.
local function export_project(job)
    if job.projectId == nil then return nil end
    local ok, current = pcall(function() return projectManager:GetCurrentProject() end)
    if not ok or not current then return nil end
    if unique_id(current) ~= job.projectId then return nil end
    return current
end

-- The timeline `job` changed, looked up by id in `proj`, or nil when it no
-- longer exists there.
local function export_timeline(proj, job)
    if job.timelineId == nil then return nil end
    local current = call_api(proj, "GetCurrentTimeline")
    if current and unique_id(current) == job.timelineId then return current end
    local count = call_api(proj, "GetTimelineCount")
    if type(count) ~= "number" then return nil end
    for index = 1, count do
        local candidate = call_api(proj, "GetTimelineByIndex", index)
        if candidate and unique_id(candidate) == job.timelineId then return candidate end
    end
    return nil
end

local function restore_tracks(timeline, job)
    local states = job.trackStates
    if states == nil then return end
    job.trackStates = nil
    local count = tonumber(call_api(timeline, "GetTrackCount", "audio")) or 0
    for i = 1, count do
        if states[i] ~= nil then
            local set = call_api(timeline, "SetTrackEnable", "audio", i, states[i])
            if not set then
                print("[CaptionCentre] Could not restore audio track " .. i .. " to " ..
                    (states[i] and "enabled" or "disabled"))
            end
        end
    end
end

-- Put back the user's In/Out marks as GetMarkInOut() returned them (relative
-- frames): a saved pair is set again, a missing one is cleared.
local function restore_marks(timeline, job)
    local saved = job.savedMarks
    if saved == nil then return end
    job.savedMarks = nil
    for _, markType in ipairs({ "audio", "video" }) do
        local m = saved[markType]
        local ok
        if type(m) == "table" and m["in"] ~= nil and m["out"] ~= nil then
            ok = call_api(timeline, "SetMarkInOut", m["in"], m["out"], markType)
        else
            ok = call_api(timeline, "ClearMarkInOut", markType)
        end
        if not ok then
            print("[CaptionCentre] Could not restore the timeline's " .. markType .. " In/Out marks")
        end
    end
end

-- Leave the Deliver page for the page the user was on, unless they have
-- already moved somewhere else themselves.
local function restore_page(job)
    local page = job.pageToRestore
    if page == nil then return end
    job.pageToRestore = nil
    local current = call_api(resolve, "GetCurrentPage")
    if current ~= nil and current ~= "deliver" then return end
    if page ~= "deliver" then
        call_api(resolve, "OpenPage", page)
    end
end

-- Returns true when nothing is left to restore.
local function restore_export_state(job)
    if not job.restorePending then return true end
    local proj = export_project(job)
    if not proj then
        if not job.restoreDeferredLogged then
            job.restoreDeferredLogged = true
            print("[CaptionCentre] The project the audio export changed is not open; " ..
                "its tracks, marks and render settings will be restored when it is open again")
        end
        return false
    end
    -- Render settings first, while Resolve is still on the Deliver page; the
    -- marks after them, since the render range shares the timeline marks.
    cleanup_render_job(proj, job)
    local timeline = export_timeline(proj, job)
    if timeline then
        restore_tracks(timeline, job)
        restore_marks(timeline, job)
    elseif job.trackStates ~= nil or job.savedMarks ~= nil then
        print("[CaptionCentre] The timeline the audio export changed is gone; " ..
            "its audio tracks and In/Out marks cannot be restored")
        job.trackStates, job.savedMarks = nil, nil
    end
    restore_page(job)
    job.clipBoundaries = nil
    job.restorePending = false
    return true
end

-- AddRenderJob() hands back "" (or nothing) when Resolve could not queue the
-- job, e.g. for a mark range outside the timeline. Treat that as no job.
local function valid_job_id(jobId)
    return type(jobId) == "string" and jobId ~= ""
end

-- StartRendering takes a list of job ids (Project.StartRendering(jobIds) in
-- the 21.2 reference); the old bare-id form is listed as unsupported.
local function start_render_job(jobId)
    return project:StartRendering({ jobId })
end

-- SetRenderSettings returns False when Resolve refused the dict. Returns
-- ok, error text (when the call itself raised).
local function apply_render_settings(settings)
    local ok, result = pcall(function() return project:SetRenderSettings(settings) end)
    if not ok then
        return false, tostring(result)
    end
    return result ~= false, nil
end

-- Configure WAV / linear PCM output without the 'Audio Only' preset. The
-- names come from Resolve itself (Project.GetAudioRenderFormats: format ->
-- file extension; GetAudioRenderCodecs(extension): description -> codec
-- name), so nothing depends on a hard-coded string that a Resolve build may
-- not have. RenderSettings.AudioFormat ("e.g. 'mp3', only if ExportVideo is
-- False") is tried with the extension first, then with the format name. The
-- older SetCurrentRenderFormatAndCodec('wav', 'LinearPCM') stays as the last
-- resort for builds without the audio render calls.
local function configure_wav_output()
    local formats = call_api(project, "GetAudioRenderFormats")
    local wavFormat, wavExt = nil, nil
    if type(formats) == "table" then
        for format, ext in pairs(formats) do
            local normalized = (tostring(ext):lower():gsub("^%.", ""))
            if normalized == "wav" then
                wavFormat, wavExt = format, normalized
                break
            end
        end
    end

    if wavFormat then
        local codec = nil
        local codecs = call_api(project, "GetAudioRenderCodecs", wavExt)
        if type(codecs) == "table" then
            for description, name in pairs(codecs) do
                local d, n = tostring(description):lower(), tostring(name):lower()
                if n:find("pcm", 1, true) or d:find("pcm", 1, true) then
                    codec = name
                    break
                end
            end
            if codec == nil then
                for _, name in pairs(codecs) do
                    codec = name
                    break
                end
            end
        end

        local candidates = { wavExt }
        if tostring(wavFormat) ~= wavExt then
            candidates[#candidates + 1] = wavFormat
        end
        for _, audioFormat in ipairs(candidates) do
            local settings = { AudioFormat = audioFormat }
            if codec ~= nil then settings.AudioCodec = codec end
            if apply_render_settings(settings) then
                print("[CaptionCentre] Audio export format: " .. tostring(audioFormat) ..
                    (codec and (" / " .. tostring(codec)) or ""))
                return true
            end
        end
        print("[CaptionCentre] Resolve rejected AudioFormat '" .. tostring(wavExt) .. "' / '" ..
            tostring(wavFormat) .. "'")
    else
        print("[CaptionCentre] Resolve did not list a WAV audio render format")
    end

    local ok, fmtErr = pcall(function()
        return project:SetCurrentRenderFormatAndCodec('wav', 'LinearPCM')
    end)
    if not ok or fmtErr == false then
        print("[CaptionCentre] Failed to set WAV render format: " .. tostring(fmtErr))
        return false
    end
    return true
end

local function render_job_progress(jobId)
    local pct = nil
    pcall(function()
        local status = project:GetRenderJobStatus(jobId)
        if type(status) == "table" then
            pct = status["CompletionPercentage"]
        end
    end)
    return pct
end

-- A queued-but-dead render job (e.g. a leftover CaptionCentre job stuck in 'Ready')
-- can leave IsRenderingInProgress() reporting true forever, blocking every
-- later export. Delete leftover CaptionCentre jobs — identified by their unique
-- export name prefix — so a genuine external render still blocks but a zombie
-- of ours does not. Never touches the job tracked by the active export.
--
-- only_stalled: when Resolve reports a render in progress, only drop jobs
-- whose completion percentage is provably not advancing — a CaptionCentre render
-- still running after its bridge state was lost must not be deleted mid-flight.
local function remove_stale_export_jobs(only_stalled)
    local jobs = nil
    pcall(function() jobs = project:GetRenderJobList() end)
    if type(jobs) ~= "table" then return end
    for _, job in ipairs(jobs) do
        if type(job) == "table" then
            local name = tostring(job["OutputFilename"] or job["CustomName"] or "")
            local id = job["JobId"] or job["Id"]
            if id ~= nil and id ~= currentExportJob.pid
                and name:sub(1, #EXPORT_JOB_PREFIX) == EXPORT_JOB_PREFIX then
                local removable = true
                if only_stalled then
                    -- A live render's percentage ticks between two samples; a
                    -- stalled or never-started job's does not. When the status
                    -- can't be read, err on keeping the job.
                    local first = render_job_progress(id)
                    bmd.wait(0.3)
                    local second = render_job_progress(id)
                    removable = first ~= nil and first == second
                end
                if removable then
                    print("[CaptionCentre] Removing stale render job " .. tostring(id) .. " (" .. name .. ")")
                    pcall(function() project:DeleteRenderJob(id) end)
                end
            end
        end
    end
end

local function check_track_empty(trackIndex, markIn, markOut)
    trackIndex = tonumber(trackIndex)
    local timeline = project:GetCurrentTimeline()
    local trackItems = timeline:GetItemListInTrack("video", trackIndex)
    for i, item in ipairs(trackItems) do
        local itemStart = item:GetStart()
        local itemEnd = item:GetEnd()
        if (itemStart <= markIn and itemEnd >= markIn) or (itemStart <= markOut and itemEnd >= markOut) then
            return false
        end
        if itemStart > markOut then
            break
        end
    end
    return #trackItems == 0
end

-- Seconds a restarted render job gets to leave the queue before it counts as
-- failed. Both the app's progress poll and the bridge watchdog look at the
-- job, so the grace is time-based, not "the next look".
local RESTART_GRACE_SECONDS = 2

-- The render of the active export has stopped: work out how it ended, keep
-- that answer for the app's next progress poll (the app may be gone, or the
-- watchdog may get here first), and put the user's project back. Returns the
-- progress response. `proj` is the export's own project (export_project).
local function settle_export(proj)
    local job = currentExportJob
    -- IsRenderingInProgress() going false only means Resolve stopped
    -- rendering — it does NOT mean the job actually succeeded. Check
    -- the job's real status so a silently failed render (e.g. bad
    -- output path, disk full, no encoder) is reported as an error
    -- instead of a fabricated success with a non-existent file.
    -- The check runs before cleanup_render_job() deletes the job.
    --
    -- Resolve localizes JobStatus (e.g. "Finalizado", "Concluído",
    -- "Завершено"), so we cannot compare only to the English word
    -- "Complete". A real failure is indicated by a non-empty Error
    -- field or an unfinished CompletionPercentage.
    local jobStatus, jobError, completionPercentage
    if job.pid then
        local ok, status = pcall(function()
            return proj:GetRenderJobStatus(job.pid)
        end)
        if ok and type(status) == "table" then
            jobStatus = status["JobStatus"]
            jobError = status["Error"]
            completionPercentage = status["CompletionPercentage"]
        end
    end

    local detail
    if jobError and tostring(jobError) ~= "" then
        detail = tostring(jobError)
    elseif type(completionPercentage) == "number" and completionPercentage < 100 then
        detail = "Render job incomplete (" .. tostring(completionPercentage) .. "%)"
        if jobStatus then
            detail = detail .. ": " .. tostring(jobStatus)
        end
    end

    local neverStarted = detail and not job.cancelled
        and (jobError == nil or tostring(jobError) == "")
        and (completionPercentage == nil or completionPercentage == 0)

    -- A job Resolve queued but never started (still 'Ready' at 0%, no
    -- error) gets one restart before being reported as failed, and a
    -- short grace to get going. A job with a real error is never restarted.
    if neverStarted and job.restartedAt ~= nil
        and os.time() - job.restartedAt < RESTART_GRACE_SECONDS then
        return {
            active = true,
            progress = job.progress,
            message = "Export in progress...",
            pid = job.pid
        }
    end
    if neverStarted and not job.restartAttempted then
        job.restartAttempted = true
        print("[CaptionCentre] Render job never started; attempting one restart")
        local restartOk, restarted = pcall(function() return proj:StartRendering({ job.pid }) end)
        if restartOk and restarted ~= false then
            job.restartedAt = os.time()
            return {
                active = true,
                progress = job.progress,
                message = "Export in progress...",
                pid = job.pid
            }
        end
    end

    job.active = false
    local result
    if job.cancelled then
        result = {
            active = false,
            progress = job.progress,
            cancelled = true,
            message = "Export was cancelled"
        }
    elseif detail then
        print("[CaptionCentre] Export did not complete successfully: " .. detail)
        result = {
            active = false,
            progress = job.progress,
            error = true,
            message = "Audio export failed in Resolve",
            detail = detail
        }
    else
        -- Normal completion (Resolve may report a localized JobStatus here).
        job.progress = 100
        result = {
            active = false,
            progress = 100,
            completed = true,
            message = "Export completed successfully",
            audioInfo = job.audioInfo
        }
    end
    job.finalResult = result

    -- Drop our render job, restore the render settings, tracks, marks and page.
    restore_export_state(job)
    return result
end

-- Get the current export progress
function GetExportProgress()
    local job = currentExportJob
    if not job.active then
        -- The export may have ended without this poll (the watchdog settled
        -- it): report how it ended, and finish a restore that was waiting
        -- for its project to be open again.
        restore_export_state(job)
        if job.finalResult then
            return job.finalResult
        end
        return {
            active = false,
            progress = 0,
            message = "No export in progress"
        }
    end

    if job.cancelled then
        return {
            active = false,
            progress = job.progress,
            cancelled = true,
            message = "Export was cancelled"
        }
    end

    if not job.pid then
        -- No PID available - something went wrong
        job.active = false
        restore_export_state(job)
        job.finalResult = {
            active = false,
            progress = 0,
            error = true,
            message = "Export job lost - no process ID available"
        }
        return job.finalResult
    end

    -- Every call below goes to the export's own project. If the user has
    -- opened another one, the old project's handles must not be used.
    local proj = export_project(job)
    if not proj then
        job.active = false
        job.finalResult = {
            active = false,
            progress = job.progress,
            error = true,
            message = "The Resolve project changed during the audio export",
            detail = "Another project was opened while CaptionCentre was exporting audio. Open the original " ..
                "project again; CaptionCentre restores its audio tracks, In/Out marks and render settings then."
        }
        return job.finalResult
    end

    -- Check if render is still in progress
    local renderInProgress = false
    local success, result = pcall(function()
        return proj:IsRenderingInProgress()
    end)
    if success then
        renderInProgress = result
    end

    if not renderInProgress then
        return settle_export(proj)
    end

    -- Progress comes from our own job's status (GetRenderJobStatus with the
    -- job id). If Resolve can't report it, fall back to the playhead
    -- position between 'mark in' and 'mark out'.
    local pct = nil
    pcall(function()
        local status = proj:GetRenderJobStatus(job.pid)
        if type(status) == "table" then
            pct = status["CompletionPercentage"]
        end
    end)
    if type(pct) == "number" then
        job.progress = math.max(0, math.min(100, math.floor(pct + 0.5)))
    else
        pcall(function()
            local timeline = export_timeline(proj, job)
            local currentTimecode = timeline:GetCurrentTimecode()
            local frameRate = timeline_setting(timeline, "timelineFrameRate")

            -- Playhead position in frames
            local playheadPosition = timecode.frame_from_timecode(currentTimecode, tonumber(frameRate))

            -- Mark in and out from audioInfo (inclusive frames)
            local markIn = job.audioInfo.markIn
            local markOut = job.audioInfo.markOut
            local span = math.max(1, markOut - markIn)

            job.progress = math.max(0, math.min(100,
                math.floor(((playheadPosition - markIn) / span) * 100 + 0.5)))
        end)
    end

    return {
        active = true,
        progress = job.progress,
        message = "Export in progress...",
        pid = job.pid
    }
end

-- Cancel the current export operation. The app also sends this when it is
-- closed, so an export never outlives the app with the user's project changed.
function CancelExport()
    local job = currentExportJob
    if not job.active then
        -- Nothing running; still finish a restore that was left pending.
        restore_export_state(job)
        return {
            success = false,
            message = "No export in progress to cancel"
        }
    end

    local proj = export_project(job)
    if not proj then
        -- The render belongs to a project that is not open; its handles must
        -- not be used. The watchdog restores it once it is open again.
        return {
            success = false,
            message = "The project that was exporting audio is not open in Resolve"
        }
    end

    if job.pid then
        local success, err = pcall(function()
            proj:StopRendering()
        end)
        if not success then
            -- Still rendering: the watchdog reports it cancelled and restores
            -- the project as soon as the render stops.
            job.cancelled = true
            return {
                success = false,
                message = "Failed to cancel export: " .. tostring(err or "unknown error")
            }
        end
    end

    job.cancelled = true
    job.active = false
    job.finalResult = {
        active = false,
        progress = job.progress,
        cancelled = true,
        message = "Export was cancelled"
    }
    restore_export_state(job)
    return {
        success = true,
        message = "Export cancelled successfully"
    }
end

-- Called from the bridge loop about twice a second. Settles an export whose
-- render has stopped even when nobody polls (the app was closed or crashed),
-- and finishes a restore that waited for its project to be open again. Cheap
-- when there is nothing to do: no Resolve call at all.
local function export_watchdog()
    local job = currentExportJob
    if job.active then
        if job.pid == nil then return end
        local proj = export_project(job)
        if not proj then return end
        local ok, rendering = pcall(function() return proj:IsRenderingInProgress() end)
        if ok and not rendering then
            local settled, err = pcall(settle_export, proj)
            if not settled then
                print("[CaptionCentre] Export watchdog: " .. tostring(err))
            end
        end
    elseif job.restorePending then
        local restored, err = pcall(restore_export_state, job)
        if not restored then
            print("[CaptionCentre] Export watchdog restore: " .. tostring(err))
        end
    end
end

-- The bridge is stopping (Exit, a takeover by a new launch, a reload): nobody
-- will collect the export any more, so stop its render and put the project
-- back now.
local function abandon_export()
    local job = currentExportJob
    if job.active then
        local proj = export_project(job)
        if not proj then
            print("[CaptionCentre] Bridge stopping during an audio export in a project that is not open; " ..
                "its render could not be stopped")
            return
        end
        if job.pid then
            pcall(function() proj:StopRendering() end)
        end
        job.cancelled = true
        job.active = false
        job.finalResult = {
            active = false,
            progress = job.progress,
            cancelled = true,
            message = "Export was cancelled"
        }
    end
    restore_export_state(job)
end

-- Helper function to get individual clips with their boundaries (for segment-based transcription)
-- Returns a sorted array of clip segments: { { start, end, name }, ... }
-- rangeStart/rangeEnd are inclusive timeline frames. startFrame/endFrame of
-- each segment are inclusive too; start/end are seconds from the timeline
-- start, with end at the *end* of the last frame (exclusive), as a time range.
local function get_individual_clips(timeline, selectedTracks, rangeStart, rangeEnd)
    local allClips = {}
    local timelineStart = timeline:GetStartFrame()
    local frameRate = tonumber(timeline_setting(timeline, "timelineFrameRate"))

    for trackIndex, _ in pairs(selectedTracks) do
        local clips = timeline:GetItemListInTrack("audio", trackIndex)
        if clips then
            for _, clip in ipairs(clips) do
                local clipFirst = clip:GetStart()
                local clipLast = last_frame_of(clip:GetEnd())
                local clipName = clip:GetName() or "Unnamed"

                -- Skip clips entirely outside the marker region; clamp those that overlap
                if clipLast >= clipFirst and clipLast >= rangeStart and clipFirst <= rangeEnd then
                    local cs = math.max(clipFirst, rangeStart)
                    local ce = math.min(clipLast, rangeEnd)

                    table.insert(allClips, {
                        startFrame = cs,
                        endFrame = ce,
                        -- Convert to seconds relative to timeline start
                        start = (cs - timelineStart) / frameRate,
                        ["end"] = (ce + 1 - timelineStart) / frameRate,
                        name = clipName
                    })
                end
            end
        end
    end

    -- Sort by start time
    table.sort(allClips, function(a, b) return a.startFrame < b.startFrame end)

    -- Merge overlapping clips (in case clips from different tracks overlap)
    local mergedClips = {}
    for _, clip in ipairs(allClips) do
        if #mergedClips == 0 then
            table.insert(mergedClips, clip)
        else
            local lastClip = mergedClips[#mergedClips]
            -- If this clip overlaps or is adjacent to the last one, merge them
            -- (inclusive frames: adjacent means it starts on the frame after).
            if clip.startFrame <= lastClip.endFrame + 1 then
                lastClip.endFrame = math.max(lastClip.endFrame, clip.endFrame)
                lastClip["end"] = math.max(lastClip["end"], clip["end"])
                lastClip.name = lastClip.name .. " + " .. clip.name
            else
                table.insert(mergedClips, clip)
            end
        end
    end

    return mergedClips
end

-- Helper function to resolve in/out markers to absolute timeline frame positions.
-- timeline:GetMarkInOut() returns a dict like {audio={in=0,out=134}, video={...}}
-- where values are RELATIVE to the timeline start (0-based) and inclusive.
-- Clip positions (clip:GetStart()/GetEnd()) however are ABSOLUTE timeline
-- frames, so we must offset markers by timeline:GetStartFrame() before
-- comparing.
-- If only one of in/out is set, the missing side defaults to the timeline's
-- first/last frame respectively. Returns an inclusive [in, out] range clamped
-- to the timeline.
local function get_marker_range(timeline)
    local startFrame = timeline:GetStartFrame()
    local lastFrame = last_frame_of(timeline:GetEndFrame())

    local marks = {}
    if timeline.GetMarkInOut then
        marks = timeline:GetMarkInOut() or {}
    end
    -- Prefer audio markers; fall back to video if audio not present
    local m = marks["audio"] or marks["video"] or {}

    local inAbs = m["in"] and (m["in"] + startFrame) or startFrame
    local outAbs = m["out"] and (m["out"] + startFrame) or lastFrame

    inAbs = math.max(startFrame, math.min(inAbs, lastFrame))
    outAbs = math.max(inAbs, math.min(outAbs, lastFrame))
    return inAbs, outAbs
end

-- Helper function to find clip boundaries on selected audio tracks within in/out markers.
-- Clips entirely outside the marker region are ignored. Clips that overlap the
-- region are clamped to the marker boundaries.
-- rangeStart/rangeEnd and the returned first/last frames are all inclusive,
-- ready to be used as render MarkIn/MarkOut. A clip's GetEnd() is the frame
-- after its last one, which is what put MarkOut one frame past the end of the
-- timeline in #1061.
local function get_clip_boundaries(timeline, selectedTracks, rangeStart, rangeEnd)
    local earliestStart = nil
    local latestEnd = nil

    for trackIndex, _ in pairs(selectedTracks) do
        local clips = timeline:GetItemListInTrack("audio", trackIndex)
        if clips then
            for _, clip in ipairs(clips) do
                local clipFirst = clip:GetStart()
                local clipLast = last_frame_of(clip:GetEnd())

                -- Skip empty clips and clips completely outside the marker region
                if clipLast >= clipFirst and clipLast >= rangeStart and clipFirst <= rangeEnd then
                    local first = math.max(clipFirst, rangeStart)
                    local last = math.min(clipLast, rangeEnd)

                    if earliestStart == nil or first < earliestStart then
                        earliestStart = first
                    end
                    if latestEnd == nil or last > latestEnd then
                        latestEnd = last
                    end
                end
            end
        end
    end

    return earliestStart, latestEnd
end


-- Export audio from selected tracks
-- inputTracks is a table of track indices to export
-- Request handlers below take the decoded request table, so a field renamed on
-- the TypeScript side is a nil value here rather than a silently shifted
-- positional argument.
function ExportAudio(req)
    local outputDir, inputTracks, exportRange = req.outputDir, req.inputTracks, req.exportRange
    -- Settle and restore an earlier export first if its render has ended.
    pcall(export_watchdog)
    -- Drop leftover CaptionCentre render jobs from earlier exports so the Deliver
    -- queue stays clean. With nothing rendering this is unconditionally safe;
    -- a queued-but-dead one can also leave IsRenderingInProgress() stuck true.
    if not project:IsRenderingInProgress() then
        remove_stale_export_jobs(false)
    end
    if project:IsRenderingInProgress() then
        -- Busy: only drop jobs provably stalled (a live render must not be
        -- deleted mid-flight), then give Resolve a beat and re-check.
        remove_stale_export_jobs(true)
        bmd.wait(0.2)
    end
    if project:IsRenderingInProgress() then
        return {
            error = true,
            message = "Another export is already in progress",
            detail = "Resolve is rendering another job. Wait for it to finish or stop it on the Deliver page, then try again."
        }
    end

    local timeline = project:GetCurrentTimeline()
    if not timeline then
        return {
            error = true,
            message = "Failed to start audio export",
            detail = "No timeline is open in Resolve."
        }
    end
    -- The restore after the export is matched to this project and timeline
    -- by id (see restore_export_state); without an id it could not be done
    -- safely, so the export does not start.
    local projectId = unique_id(project)
    if projectId == nil then
        return {
            error = true,
            message = "Failed to start audio export",
            detail = "Resolve did not report an id for the current project."
        }
    end
    if currentExportJob.restorePending then
        print("[CaptionCentre] An earlier export's restore was still waiting for its project; " ..
            "a new export replaces it")
    end

    -- Initialize export job state. restorePending stays true until
    -- restore_export_state() has put everything below back.
    currentExportJob = {
        active = true,
        pid = nil,
        progress = 0,
        cancelled = false,
        startTime = os.time(),
        audioInfo = nil,
        trackStates = nil,
        savedMarks = nil,
        renderSnapshot = nil,
        restartAttempted = false,
        restartedAt = nil,
        projectId = projectId,
        timelineId = unique_id(timeline),
        pageToRestore = nil,
        restorePending = true,
        finalResult = nil,
    }
    local job = currentExportJob

    -- Every change to the user's project lives inside this pcall so a throw
    -- anywhere still runs the start-failure path (restore_export_state)
    -- instead of leaving tracks muted or Deliver settings half-overwritten.
    local success, err = pcall(function()
        local audioTracks = timeline:GetTrackCount("audio")

        -- Save track states and In/Out marks before anything changes them.
        local trackStates = {}
        for i = 1, audioTracks do
            local state = timeline:GetIsTrackEnabled("audio", i)
            trackStates[i] = state
        end
        job.trackStates = trackStates
        local marksOk, savedMarks = pcall(function() return timeline:GetMarkInOut() end)
        if marksOk and type(savedMarks) == "table" then
            job.savedMarks = savedMarks
        end

        -- Create Set of selected track indices for quick lookup
        local selected = {}
        for _, v in ipairs(inputTracks) do
            local n = tonumber(v)
            if n then selected[n] = true end
        end

        -- Enable selected tracks (disable / mute others)
        for i = 1, audioTracks do
            local isEnabled = selected[i] == true
            timeline:SetTrackEnable("audio", i, isEnabled)
        end

        local exportName = EXPORT_JOB_PREFIX ..
            os.date("!%Y%m%d-%H%M%S") .. "-" .. tostring(math.random(100000, 999999))

        -- Determine the broad region to export (in/out markers or entire
        -- timeline) as an inclusive [first, last] frame range.
        local rangeStart, rangeEnd
        if exportRange == "inout" then
            local ok, inPt, outPt = pcall(get_marker_range, timeline)
            if ok then
                rangeStart, rangeEnd = inPt, outPt
            else
                -- GetMarkInOut() requires Resolve 20+, fall back to current In/Out points
                print("[CaptionCentre] No markers found — using current In/Out points")
            end
        else
            rangeStart = timeline:GetStartFrame()
            rangeEnd = last_frame_of(timeline:GetEndFrame())
        end

        -- The section being transcribed, before it is trimmed to the clips
        -- below. The app saves it with the transcript so that Send to Timeline
        -- only ever replaces captions in here (see caption_section).
        local section = nil
        if rangeStart then
            local firstFrame = timeline:GetStartFrame()
            local rate = tonumber(timeline_setting(timeline, "timelineFrameRate")) or 24
            section = {
                start = (rangeStart - firstFrame) / rate,
                ["end"] = (rangeEnd + 1 - firstFrame) / rate,
                wholeTimeline = rangeStart <= firstFrame
                    and rangeEnd >= last_frame_of(timeline:GetEndFrame()),
            }
        end

        -- Render range: inclusive MarkIn/MarkOut frames, or nil to keep the
        -- Deliver page's own In/Out.
        local marks = nil

        -- Trim to actual clip boundaries (skip leading/trailing silence). Fall back
        -- to the full region if no clips are found (nil would crash the print below).
        if rangeStart then
            local exportStart, exportEnd = get_clip_boundaries(timeline, selected, rangeStart, rangeEnd)
            if exportStart == nil or exportEnd == nil then
                print("[CaptionCentre] No clips found in export range — falling back to full region " ..
                    tostring(rangeStart) .. " - " .. tostring(rangeEnd))
                exportStart = rangeStart
                exportEnd = rangeEnd
            end
            marks = { MarkIn = exportStart, MarkOut = math.max(exportStart, exportEnd) }
            print("[CaptionCentre] Export range: " .. tostring(marks.MarkIn) .. " - " .. tostring(marks.MarkOut))
        end

        -- Must switch to Deliver page to start render and customise settings
        -- (a quirk of the Resolve API). Remember the page to come back to.
        job.pageToRestore = call_api(resolve, "GetCurrentPage") or "edit"
        resolve:OpenPage("deliver")

        -- Capture the user's render configuration before we overwrite it, so
        -- cleanup_render_job() can put the Deliver page back afterwards.
        job.renderSnapshot = snapshot_render_state()

        -- 'Audio Only' is a stock preset, but its name is localized on non-English
        -- Resolve installs, so the load can silently fail. Without it the job renders
        -- with whatever preset was last selected and the app waits for a WAV that
        -- never appears. Check the return and configure audio-only output directly.
        local presetLoaded = project:LoadRenderPreset('Audio Only')

        -- One output file for the whole range. RenderMode is not a render
        -- setting; the mode has its own call (Project.SetCurrentRenderMode:
        -- 0 individual clips, 1 single clip).
        local modeOk, modeSet = pcall(function() return project:SetCurrentRenderMode(1) end)
        if not modeOk or modeSet == false then
            print("[CaptionCentre] Could not switch the Deliver page to single clip render mode")
        end

        -- Output location, audio-only export and range: without these the job
        -- renders somewhere else (or something else) and the app would wait
        -- for a file that never appears, so a refusal is fatal. Keys per
        -- RenderSettings in the 21.2 reference (ExportVideo/ExportAudio, not
        -- the IsExport* names RenderJobInfo reports back). SelectAllFrames
        -- has to be off, or Resolve ignores MarkIn/MarkOut and renders the
        -- whole timeline, which would shift every subtitle by the offset.
        local core = {
            TargetDir = outputDir,
            CustomName = exportName,
            ExportVideo = false,
            ExportAudio = true,
        }
        if marks then
            core.SelectAllFrames = false
            core.MarkIn = marks.MarkIn
            core.MarkOut = marks.MarkOut
        end
        local coreOk, coreErr = apply_render_settings(core)
        if not coreOk then
            error("Resolve rejected the export settings (SetRenderSettings with TargetDir, CustomName, " ..
                "ExportVideo, ExportAudio" ..
                (marks and (", MarkIn " .. marks.MarkIn .. ", MarkOut " .. marks.MarkOut) or "") ..
                ")" .. (coreErr and (": " .. coreErr) or ""))
        end

        if not presetLoaded then
            print("[CaptionCentre] 'Audio Only' render preset not found; configuring WAV output directly")
            configure_wav_output()
        end

        -- Quality: best effort, the codec may fix its own bit depth.
        local qualityOk = apply_render_settings({ AudioBitDepth = 24, AudioSampleRate = 44100 })
        if not qualityOk then
            print("[CaptionCentre] Resolve kept its own audio bit depth / sample rate for the export")
        end

        -- AddRenderJob() returns the new job's id, or "" when Resolve could
        -- not queue it (an out-of-range MarkOut did this in #1061). Waiting on
        -- an empty id is what hung the export, so fail with a reason instead.
        local pid = project:AddRenderJob()
        if not valid_job_id(pid) then
            error("Resolve could not queue the audio render job (AddRenderJob returned " ..
                (pid == nil and "nothing" or ('"' .. tostring(pid) .. '"')) .. ")" ..
                (marks and (" for frames " .. marks.MarkIn .. " - " .. marks.MarkOut) or "") ..
                ". Check the Deliver page for a warning about the render range or output folder.")
        end
        job.pid = pid
        local started = start_render_job(pid)
        if not started then
            -- Resolve occasionally refuses the start while the Deliver page is
            -- still settling after the preset switch; try once more.
            print("[CaptionCentre] StartRendering returned false; retrying once")
            bmd.wait(0.5)
            started = start_render_job(pid)
        end
        if not started then
            error("Resolve refused to start the render job (StartRendering returned false)")
        end

        -- Resolve may not immediately populate the job list. Prefer the job
        -- whose ID matches the PID we just added; if it isn't visible yet, fall
        -- back to the render settings we configured ourselves instead of picking
        -- an unrelated job from the list.
        local jobInfo
        local renderJobList = project:GetRenderJobList()
        if type(renderJobList) == "table" and #renderJobList > 0 then
            for i = #renderJobList, 1, -1 do
                local j = renderJobList[i]
                if type(j) == "table" and (j["JobId"] == pid or j["Id"] == pid) then
                    jobInfo = j
                    break
                end
            end
            if not jobInfo then
                print("[CaptionCentre] Render job PID is not visible in the job list yet: " .. tostring(pid))
            end
        end

        -- Fallback so a missing or empty job list doesn't crash the server.
        if not jobInfo then
            print("[CaptionCentre] GetRenderJobList did not return job info for PID " ..
            tostring(pid) .. ", using configured render settings")
            jobInfo = {
                TargetDir = outputDir,
                OutputFilename = exportName .. ".wav",
                MarkIn = marks and marks.MarkIn,
                MarkOut = marks and marks.MarkOut
            }
        end

        -- Use timeline bounds when neither the job record nor our render settings
        -- provide marks, so the offset and progress calculations never divide by zero.
        local timelineStart = timeline:GetStartFrame()
        local timelineLast = last_frame_of(timeline:GetEndFrame())
        local markIn = jobInfo["MarkIn"] or (marks and marks.MarkIn) or timelineStart
        local markOut = jobInfo["MarkOut"] or (marks and marks.MarkOut) or timelineLast

        -- Calculate offset to align subtitles back to timeline (exported audio starts at mark in, not timeline 0)
        local framesFromTimelineStart = markIn - timeline:GetStartFrame()
        local frameRate = tonumber(timeline_setting(timeline, "timelineFrameRate")) or 24
        local timeOffsetInSeconds = framesFromTimelineStart / frameRate

        local targetDir = jobInfo["TargetDir"] or outputDir
        local outputFilename = jobInfo["OutputFilename"] or (exportName .. ".wav")

        local audioInfo = {
            path = join_path(targetDir, outputFilename),
            markIn = markIn,
            markOut = markOut,
            offset = timeOffsetInSeconds,
            section = section
        }
        job.audioInfo = audioInfo

        print("Export started with PID: " .. tostring(pid) .. ", path: " .. audioInfo.path)
    end)

    -- Handle export start result
    if not success then
        job.active = false
        restore_export_state(job)
        local detail = tostring(err or "unknown error")
        print("[CaptionCentre] ExportAudio failed to start: " .. detail)
        return {
            error = true,
            message = "Failed to start audio export",
            detail = detail
        }
    else
        -- Export started successfully - return immediately
        return {
            started = true,
            message = "Export started successfully. Use GetExportProgress to monitor progress.",
            pid = job.pid
        }
    end
end

-- True only for a caption clip: a Fusion title that holds the caption macro
-- (CaptionCentre's, or the original AutoSubs one) or a Text+ carrying the
-- hidden transcript tag every sent caption gets (tag_subtitle_tool), and no
-- MediaIn (a MediaIn means the comp sits on a footage clip the user added
-- Fusion work to). An untagged Text+ is the user's own title. Anything the
-- API cannot answer for counts as NOT a caption, so "remove" can only ever
-- delete clips it positively recognised.
local CAPTION_MACROS = { caption_style.TOOL_NAME, "AutoSubs" }
local TRANSCRIPT_TAGS = { "CaptionCentreTranscriptId", "AutoSubsTranscriptId" }
local function has_caption_mark(comp)
    for _, name in ipairs(CAPTION_MACROS) do
        if comp:FindTool(name) then return true end
    end
    local text = comp:FindTool("Template") or comp:FindToolByID("TextPlus")
    if not text then return false end
    for _, key in ipairs(TRANSCRIPT_TAGS) do
        local tag = text:GetData(key)
        if tag ~= nil and tag ~= "" then return true end
    end
    return false
end

local function is_caption_clip(item)
    local ok, result = pcall(function()
        local count = item:GetFusionCompCount()
        if not count or count < 1 then return false end
        local comp = item:GetFusionCompByIndex(1)
        if not comp then return false end
        if not has_caption_mark(comp) then return false end
        local media = comp:GetToolList(false, "MediaIn")
        if type(media) ~= "table" then return false end
        return next(media) == nil
    end)
    return ok and result == true
end

local function sanitize_track_index(timeline, trackIndex, markIn, markOut)
    -- Only create a new track if trackIndex is explicitly "0" (new track), empty/nil, or invalid
    -- Respect user's track selection regardless of whether the track is empty
    local numeric = tonumber(trackIndex)
    if trackIndex == "0" or trackIndex == "" or trackIndex == nil or numeric == nil or
        numeric < 1 or numeric > timeline:GetTrackCount("video") then
        trackIndex = timeline:GetTrackCount("video") + 1
        timeline:AddTrack("video")
        return trackIndex
    end

    -- A fractional index would make Resolve reject the clipInfo; snap it.
    return math.floor(numeric)
end

-- The section a transcript covers, as timeline frames [first, last):
--   1. metadata.captionSection: the In/Out range (or whole timeline) that was
--      transcribed, saved by the app from ExportAudio. Moving or clearing the
--      In/Out points afterwards does not change it.
--   2. Without it (older or imported transcripts): first to last caption.
-- `mustAsk` is true when removing could reach the whole timeline or the
-- section is only a guess; the app then asks even on "Always replace".
-- Returns nil when there is nothing to go by.
local function caption_section(timeline, data)
    if type(data) ~= "table" then return nil end
    local frameRate = tonumber(timeline_setting(timeline, "timelineFrameRate"))
    if not frameRate then return nil end
    local timelineStart = timeline:GetStartFrame()

    local saved = type(data["metadata"]) == "table" and data["metadata"]["captionSection"]
    local from = type(saved) == "table" and tonumber(saved["start"])
    local to = type(saved) == "table" and tonumber(saved["end"])
    local known = from and to and to > from
    if not known then
        from, to = nil, nil
        local segments = data["segments"]
        for _, segment in ipairs(type(segments) == "table" and segments or {}) do
            local s, e = tonumber(segment["start"]), tonumber(segment["end"])
            if s and e then
                from = math.min(from or s, s)
                to = math.max(to or e, e)
            end
        end
        if not from then return nil end
    end

    local first = to_frames(from, frameRate) + timelineStart
    local last = to_frames(to, frameRate) + timelineStart
    local wholeTimeline = (known and saved["wholeTimeline"] == true)
        or (first <= timelineStart and last >= timeline:GetEndFrame())
    return {
        first = first,
        last = last,
        wholeTimeline = wholeTimeline,
        mustAsk = wholeTimeline or not known,
    }
end

-- True when any part of the clip is inside the section, so a caption that
-- crosses its edge counts as inside.
local function in_section(item, section)
    local ok, inside = pcall(function()
        return item:GetStart() < section.last and item:GetEnd() > section.first
    end)
    return ok and inside == true
end

-- The caption clips inside `section`, per video track: { { index, clips } }
-- in track order. A caption is what is_caption_clip recognises, so the
-- user's video, own titles and every other clip are never counted or touched.
local function caption_clips_by_track(timeline, section)
    local byTrack = {}
    local trackCount = tonumber(timeline:GetTrackCount("video")) or 0
    for idx = 1, trackCount do
        local items = timeline:GetItemListInTrack("video", idx)
        local captions = {}
        if type(items) == "table" then
            for _, item in ipairs(items) do
                -- Position first: it is much cheaper than opening the comp.
                if in_section(item, section) and is_caption_clip(item) then
                    captions[#captions + 1] = item
                end
            end
        end
        if #captions > 0 then
            byTrack[#byTrack + 1] = { index = idx, clips = captions }
        end
    end
    return byTrack
end

-- Asked by Send to Timeline before every send: does the section this
-- transcript covers (caption_section) already hold captions, and on which
-- video tracks? When it does, the app asks (or follows the user's setting)
-- and sends AddSubtitles with captionMode "remove" or "keep".
-- Returns { hasCaptions, total, tracks = { { index, name, count } },
-- wholeTimeline, mustAsk }.
function FindTimelineCaptions(req)
    refresh_project()
    local timeline = project and project:GetCurrentTimeline()
    if not timeline then
        return { hasCaptions = false, total = 0, tracks = {}, error = "No active timeline" }
    end
    local section = caption_section(timeline, req and req.subtitleData)
    if not section then
        return { hasCaptions = false, total = 0, tracks = {} }
    end
    local tracks, total = {}, 0
    for _, entry in ipairs(caption_clips_by_track(timeline, section)) do
        local okName, name = pcall(function() return timeline:GetTrackName("video", entry.index) end)
        if not okName or type(name) ~= "string" or name == "" then
            name = "Video " .. entry.index
        end
        tracks[#tracks + 1] = { index = entry.index, name = name, count = #entry.clips }
        total = total + #entry.clips
    end
    return {
        hasCaptions = total > 0,
        total = total,
        tracks = tracks,
        wholeTimeline = section.wholeTimeline,
        mustAsk = section.mustAsk,
    }
end

local function load_subtitle_data(req)
    local data = req.subtitleData
    if type(data) ~= "table" then
        return nil, "request did not include subtitleData"
    end
    return data
end

local function get_transcript_id(data, filePath)
    return data["transcriptId"]
        or (data["metadata"] and data["metadata"]["transcriptId"])
        or data["filename"]
        or filePath
end

local function get_mark_in_out(timeline, data)
    local timelineStart = timeline:GetStartFrame()
    -- Inclusive, like GetMarkInOut()'s out point (see last_frame_of).
    local timelineEnd = last_frame_of(timeline:GetEndFrame())
    local markIn = data["mark_in"]
    local markOut = data["mark_out"]

    if not markIn or not markOut then
        local success, err = pcall(function()
            if timeline.GetMarkInOut then
                local markInOut = timeline:GetMarkInOut()
                markIn = (markInOut.audio["in"] and markInOut.audio["in"] + timelineStart) or timelineStart
                markOut = (markInOut.audio["out"] and markInOut.audio["out"] + timelineStart) or timelineEnd
            else
                markIn = timelineStart
                markOut = timelineEnd
            end
        end)

        if not success then
            markIn = timelineStart
            markOut = timelineEnd
        end
    end

    return markIn, markOut
end

local function sanitize_speaker_tracks(timeline, speakers, trackIndex, markIn, markOut)
    if not speakers or #speakers == 0 then
        return speakers
    end

    for _, speaker in ipairs(speakers) do
        if speaker.track == nil or speaker.track == "" then
            speaker.track = trackIndex
        else
            speaker.track = sanitize_track_index(timeline, speaker.track, markIn, markOut)
        end
    end

    return speakers
end

-- Frame rate of the template clip, falling back to the timeline (and finally
-- 24 fps) when Resolve cannot report the clip's FPS property.
local function template_frame_rate_of(templateItem, timeline)
    local fps = tonumber(clip_property(templateItem, "FPS"))
    if not fps then
        fps = tonumber(timeline_setting(timeline, "timelineFrameRate"))
    end
    return fps or 24
end

local function get_template(rootFolder, templateName, timeline)
    if not is_api_object(rootFolder) then
        return nil, nil, MEDIA_POOL_UNAVAILABLE
    end
    if templateName == "" then
        templateName = ANIMATED_CAPTION
    end

    templateName = resolve_template_name(templateName)
    -- resolvedName tracks which template was actually found.
    local templateItem, resolvedName, importErr = nil, templateName, nil
    if templateName ~= nil and templateName ~= "" then
        templateItem, resolvedName, importErr = find_caption_template(rootFolder, templateName)
    end
    if not templateItem then
        templateItem = find_template_item(rootFolder, "Default Template")
        resolvedName = "Default Template"
    end
    -- Final fallback: the bundled animated caption template (imported if
    -- missing, an older version only if that import fails).
    if not templateItem and templateName ~= ANIMATED_CAPTION then
        local fallbackErr
        templateItem, resolvedName, fallbackErr = find_caption_template(rootFolder, ANIMATED_CAPTION)
        importErr = importErr or fallbackErr
    end
    if not templateItem then
        return nil, nil, "Could not find subtitle template '" .. tostring(templateName) ..
            "' in media pool (also tried 'Default Template' and '" .. ANIMATED_CAPTION .. "')" ..
            (importErr and ("; default template import: " .. importErr) or "")
    end

    local template_frame_rate = template_frame_rate_of(templateItem, timeline)
    -- Return resolvedName so callers detect the animated caption template even
    -- after a fallback (the isAnimated flag depends on it).
    return templateItem, template_frame_rate, nil, resolvedName
end

local function track_item_list(timeline, idx)
    local list = {}
    local ok, items = pcall(function() return timeline:GetItemListInTrack("video", idx) end)
    if ok and type(items) == "table" then
        for _, item in pairs(items) do list[#list + 1] = item end
    end
    return list
end

local function timeline_item_key(item)
    local ok, id = pcall(function() return item:GetUniqueId() end)
    if ok and id ~= nil then return tostring(id) end
    local okStart, start = pcall(function() return item:GetStart() end)
    return "start:" .. tostring(okStart and start or "?")
end

-- What is left on a caption track after the batch DeleteClips. Seen on 21.2:
-- the track reported one item left although a listing right after showed
-- none, so a lagging item list and a caption clip the batch missed are both
-- possible. Re-read for up to ~1 s; if what remains is all caption clips
-- inside the section, delete them one at a time. Returns at once when the
-- track still holds a caption outside the section: it is staying. Each leftover from the first read goes into
-- entry.leftovers ({ name, start, duration, isCaption, clearedByRecheck,
-- deletedSingly }). Returns how many items the track holds at the end.
local LEFTOVER_RECHECK_WAIT = 0.2
local LEFTOVER_RECHECK_TOTAL = 1.0
local function settle_caption_track(timeline, idx, entry, section)
    local items = track_item_list(timeline, idx)
    if #items == 0 then return 0 end
    local function removable(item)
        return in_section(item, section) and is_caption_clip(item)
    end
    local pending, staying = false, false
    for _, item in ipairs(items) do
        if in_section(item, section) then
            pending = pending or is_caption_clip(item)
        else
            staying = staying or is_caption_clip(item)
        end
    end
    if staying and not pending then return #items end

    local leftovers, byKey = {}, {}
    for _, item in ipairs(items) do
        local info = { isCaption = is_caption_clip(item), clearedByRecheck = false }
        pcall(function() info.name = item:GetName() end)
        pcall(function() info.start = item:GetStart() end)
        pcall(function() info.duration = item:GetDuration() end)
        leftovers[#leftovers + 1] = info
        byKey[timeline_item_key(item)] = info
    end
    entry.leftovers = leftovers

    local waited = 0
    while #items > 0 and waited < LEFTOVER_RECHECK_TOTAL do
        bmd.wait(LEFTOVER_RECHECK_WAIT)
        waited = waited + LEFTOVER_RECHECK_WAIT
        items = track_item_list(timeline, idx)
    end
    local still = {}
    for _, item in ipairs(items) do still[timeline_item_key(item)] = true end
    for key, info in pairs(byKey) do
        info.clearedByRecheck = not still[key]
    end
    if #items == 0 then return 0 end

    -- Without captions that are staying, any other clip means hands off, as
    -- before; with them, only the missed captions in the section go.
    local missed = {}
    for _, item in ipairs(items) do
        if removable(item) then
            missed[#missed + 1] = item
        elseif not staying then
            return #items
        end
    end
    for _, item in ipairs(missed) do
        local ok, res = pcall(function() return timeline:DeleteClips({ item }, false) end)
        local info = byKey[timeline_item_key(item)]
        if info then info.deletedSingly = ok and res ~= false end
        if not (ok and res ~= false) then
            print("[CaptionCentre] Could not delete leftover caption clip: " .. tostring(res))
        end
    end
    return #track_item_list(timeline, idx)
end

-- "Remove and send": deletes the caption clips inside `section` (captions
-- only, see is_caption_clip and caption_section), then deletes each of those tracks that is now
-- completely empty. Video 1 and any track that still holds another clip are
-- never deleted. Returns the number of clips removed, the deleted track
-- indices (as numbered before the deletion) in ascending order, and a report
-- for the app log: { tracksBefore, tracksAfter, tracks = { { index,
-- clipsDeleted, itemsLeft, deleteTrackResult } } }, one entry per caption
-- track in track order. deleteTrackResult is what DeleteTrack returned
-- ("true", "false", "nil", "error: ...") or why it was not called
-- ("not called: video 1", "not called: track not empty"). A track that
-- still held items after the batch delete also gets `leftovers` (see
-- settle_caption_track).
local function remove_timeline_captions(timeline, section)
    local removed, deletedTracks = 0, {}
    local byTrack = section and caption_clips_by_track(timeline, section) or {}
    local report = { tracksBefore = tonumber(timeline:GetTrackCount("video")), tracks = {} }
    for n, entry in ipairs(byTrack) do
        local before = removed
        report.tracks[n] = { index = entry.index, clipsDeleted = 0, itemsLeft = -1, deleteTrackResult = "not checked" }
        local okBatch, res = pcall(function() return timeline:DeleteClips(entry.clips, false) end)
        if okBatch and res ~= false then
            removed = removed + #entry.clips
        else
            -- One bad handle can make Resolve refuse the whole list; retry
            -- one clip at a time so the rest still go.
            for _, clip in ipairs(entry.clips) do
                local ok, one = pcall(function() return timeline:DeleteClips({ clip }, false) end)
                if ok and one ~= false then
                    removed = removed + 1
                else
                    print("[CaptionCentre] Could not delete caption clip: " .. tostring(one))
                end
            end
        end
        report.tracks[n].clipsDeleted = removed - before
    end
    -- Highest index first so lower indices stay valid while deleting.
    for i = #byTrack, 1, -1 do
        local idx = byTrack[i].index
        local entry = report.tracks[i]
        local left = settle_caption_track(timeline, idx, entry, section)
        entry.itemsLeft = left
        if idx <= 1 then
            entry.deleteTrackResult = "not called: video 1"
        elseif left > 0 then
            entry.deleteTrackResult = "not called: track not empty"
        else
            local ok, res = pcall(function() return timeline:DeleteTrack("video", idx) end)
            entry.deleteTrackResult = ok and tostring(res) or ("error: " .. tostring(res))
            if ok and res ~= false then
                table.insert(deletedTracks, 1, idx)
            end
        end
    end
    report.tracksAfter = tonumber(timeline:GetTrackCount("video"))
    print("[CaptionCentre] Removed " .. removed .. " previous caption clips and " .. #deletedTracks ..
        " empty tracks")
    return removed, deletedTracks, report
end

-- Where a track index lands after the tracks in `deletedTracks` were
-- deleted: shifted down by each deleted track below it, or nil when that
-- track itself was deleted.
local function remap_track_index(index, deletedTracks)
    local shift = 0
    for _, d in ipairs(deletedTracks) do
        if d == index then return nil end
        if d < index then shift = shift + 1 end
    end
    return index - shift
end

-- True when video track `idx` has any clip overlapping [firstFrame, lastFrame).
local function track_busy(timeline, idx, firstFrame, lastFrame)
    local items = timeline:GetItemListInTrack("video", idx)
    if type(items) ~= "table" then return false end
    for _, clip in ipairs(items) do
        local ok, s, e = pcall(function() return clip:GetStart(), clip:GetEnd() end)
        if ok and s and e and s < lastFrame and e > firstFrame then return true end
    end
    return false
end

local function add_top_track(timeline)
    timeline:AddTrack("video")
    local idx = timeline:GetTrackCount("video")
    print("[CaptionCentre] Created new track: " .. idx)
    return idx
end

-- The lowest-numbered video track with no clip in [firstFrame, lastFrame);
-- a new track at the top only when every existing track is busy. Empty
-- tracks left behind (e.g. emptied caption tracks Resolve did not delete)
-- are reused this way instead of piling up new tracks.
local function first_free_track(timeline, firstFrame, lastFrame)
    local count = tonumber(timeline:GetTrackCount("video")) or 0
    for idx = 1, count do
        if not track_busy(timeline, idx, firstFrame, lastFrame) then
            return idx
        end
    end
    return add_top_track(timeline)
end

-- Picks the video track the new captions go on. captionMode is the answer to
-- "Remove the previous captions?" ("remove" / "keep"), or nil when the
-- section had no captions. "First free track" below means the lowest-numbered
-- video track with no clip in the caption range, or a new track at the top
-- only when none is free (first_free_track). The rule, in order:
--   1. "keep": the first free track; old captions stay as is (their tracks
--      are busy, so the new captions land above or beside them).
--   2. "remove": the section's old captions (and the tracks that leaves empty) are deleted
--      first (remove_timeline_captions). If the selected track was one of
--      the deleted tracks, use the first free track.
--   3. Otherwise the selected track ("0" or an invalid index means a new
--      track, see sanitize_track_index), unless that track has a clip in the
--      caption range (e.g. the user's video on Video 1): then the first free
--      track. Captions are never written over other clips.
-- Speakers pinned to the selected track follow the captions to the chosen one.
-- Returns trackIndex, speakers, captionsRemoved, removalReport (nil unless
-- captionMode is "remove"; see remove_timeline_captions).
local function choose_caption_track(timeline, subtitles, speakers, trackIndex, captionMode, frame_rate,
                                    timelineStart, markIn, markOut, section)
    local firstFrame = to_frames(subtitles[1]["start"], frame_rate) + timelineStart
    local lastFrame = to_frames(subtitles[#subtitles]["end"], frame_rate) + timelineStart
    -- The selected track's index as the timeline numbers it now; nil when it
    -- was deleted or is not a real track number.
    local selected = tonumber(trackIndex)
    selected = selected and selected >= 1 and math.floor(selected) or nil
    local removed = 0
    local removalReport

    local chosen
    if captionMode == "keep" then
        chosen = first_free_track(timeline, firstFrame, lastFrame)
    else
        local selectedDeleted = false
        if captionMode == "remove" then
            local deletedTracks
            removed, deletedTracks, removalReport = remove_timeline_captions(timeline, section)
            if selected then
                selected = remap_track_index(selected, deletedTracks)
                selectedDeleted = selected == nil
                if selected then trackIndex = tostring(selected) end
            end
            -- Speakers pinned to a track follow the shift; one whose track was
            -- deleted falls back to the caption track (empty = trackIndex).
            if speakers then
                for _, speaker in ipairs(speakers) do
                    local st = tonumber(speaker.track)
                    if st and st >= 1 then
                        local r = remap_track_index(math.floor(st), deletedTracks)
                        speaker.track = r and tostring(r) or ""
                    end
                end
            end
        end
        if selectedDeleted then
            chosen = first_free_track(timeline, firstFrame, lastFrame)
        else
            chosen = sanitize_track_index(timeline, trackIndex, markIn, markOut)
            if track_busy(timeline, chosen, firstFrame, lastFrame) then
                print("[CaptionCentre] Track " .. chosen .. " has other clips in the caption range")
                chosen = first_free_track(timeline, firstFrame, lastFrame)
            end
        end
    end

    if speakers and selected and chosen ~= selected then
        for _, speaker in ipairs(speakers) do
            if tonumber(speaker.track) == selected then
                speaker.track = tostring(chosen)
            end
        end
    end
    return chosen, speakers, removed, removalReport
end

local function normalize_speaker_id(id)
    if id == nil then return nil end
    local normalized = tostring(id):match("^%s*(.-)%s*$")
    if normalized == "" or normalized == "?" then return nil end

    local withoutPrefix = normalized:match("^Speaker%s+(.+)$")
    if withoutPrefix then
        normalized = withoutPrefix:match("^%s*(.-)%s*$")
    end
    return normalized
end

local function build_speaker_index_by_id(subtitles)
    local speakerIndexById = {}
    local nextIndex = 1
    for _, subtitle in ipairs(subtitles or {}) do
        local speakerId = normalize_speaker_id(subtitle.speaker_id)
        if speakerId and speakerIndexById[speakerId] == nil then
            speakerIndexById[speakerId] = nextIndex
            nextIndex = nextIndex + 1
        end
    end
    return speakerIndexById
end

local function get_speaker_from_id(speakers, id, speakerIndexById)
    local normalizedId = normalize_speaker_id(id)
    if normalizedId == nil then return nil end

    -- Rust builds the speakers array in first-appearance order while preserving
    -- the engine's raw IDs on segments. Mirror that ordering instead of treating
    -- numeric IDs as array positions.
    local speakerIndex = speakerIndexById and speakerIndexById[normalizedId]
    if speakerIndex and speakers[speakerIndex] ~= nil then
        return speakers[speakerIndex]
    end

    -- Preserve compatibility with legacy documents that predate aggregation.
    local numericId = tonumber(normalizedId)
    if numericId == nil then return nil end
    return speakers[numericId + 1] or speakers[numericId]
end

local function tag_subtitle_tool(tool, transcriptId, segmentIndex, speakerId)
    tool:SetData("CaptionCentreTranscriptId", tostring(transcriptId))
    tool:SetData("CaptionCentreSegmentIndex", segmentIndex)
    tool:SetData("CaptionCentreSpeakerId", speakerId ~= nil and tostring(speakerId) or "")
end

local function find_subtitle_clips(timeline, transcriptId, subtitles, targetSpeakerId)
    local matches = {}
    local stats = { scanned = 0, failed = 0, migrated = 0 }
    local expectedByFrame = {}
    local timelineStart = timeline:GetStartFrame()
    local frameRate = tonumber(timeline_setting(timeline, "timelineFrameRate"))

    -- Legacy animated captions do not have hidden tags. Index the current
    -- transcript by start frame so matching clips can be tagged on first use.
    if frameRate then
        for index, subtitle in ipairs(subtitles or {}) do
            if subtitle.start ~= nil then
                local frame = math.floor(timelineStart + to_frames(subtitle.start, frameRate) + 0.5)
                expectedByFrame[frame] = { index = index, subtitle = subtitle }
            end
        end
    end

    local wantedTranscript = tostring(transcriptId)
    local wantedSpeaker = targetSpeakerId ~= nil and tostring(targetSpeakerId) or nil
    local trackCount = timeline:GetTrackCount("video")

    for trackIndex = 1, trackCount do
        local items = timeline:GetItemListInTrack("video", trackIndex) or {}
        for _, timelineItem in ipairs(items) do
            stats.scanned = stats.scanned + 1
            local ok, err = pcall(function()
                local compCount = timelineItem:GetFusionCompCount()
                if not compCount or compCount < 1 then return end

                local comp = timelineItem:GetFusionCompByIndex(1)
                if not comp then return end

                local autosubsTool = comp:FindTool(caption_style.TOOL_NAME)
                local template = comp:FindTool("Template") or comp:FindToolByID("TextPlus")
                local styleTool = autosubsTool or template
                if not styleTool then return end

                local taggedTranscript = styleTool:GetData("CaptionCentreTranscriptId")
                local segmentIndex = tonumber(styleTool:GetData("CaptionCentreSegmentIndex"))
                local speakerId = styleTool:GetData("CaptionCentreSpeakerId")

                -- Migrate untagged CaptionCentre Caption clips conservatively: require
                -- the named macro, matching start frame, and matching text.
                if (taggedTranscript == nil or taggedTranscript == "") and autosubsTool and template then
                    local itemFrame = math.floor(tonumber(timelineItem:GetStart()) + 0.5)
                    local expected = expectedByFrame[itemFrame]
                        or expectedByFrame[itemFrame - 1]
                        or expectedByFrame[itemFrame + 1]
                    if expected then
                        local currentText = template:GetInput("Text")
                        if tostring(currentText) == tostring(expected.subtitle.text) then
                            segmentIndex = expected.index
                            speakerId = expected.subtitle.speaker_id
                            tag_subtitle_tool(styleTool, transcriptId, segmentIndex, speakerId)
                            taggedTranscript = wantedTranscript
                            stats.migrated = stats.migrated + 1
                        end
                    end
                end

                if tostring(taggedTranscript) ~= wantedTranscript then return end
                if wantedSpeaker and tostring(speakerId) ~= wantedSpeaker then return end

                table.insert(matches, {
                    timelineItem = timelineItem,
                    comp = comp,
                    styleTool = styleTool,
                    template = template,
                    isAnimated = autosubsTool ~= nil,
                    segmentIndex = segmentIndex,
                    speakerId = speakerId,
                    trackIndex = trackIndex
                })
            end)
            if not ok then
                stats.failed = stats.failed + 1
                print("[CaptionCentre] Failed to inspect timeline clip for batch styling: " .. tostring(err))
            end
        end
    end

    stats.matched = #matches
    return matches, stats
end

-- AppendToTimeline does not report a blocked append: it returns truthy "dead"
-- item handles whose methods all return nothing (so they later surface as
-- GetFusionCompCount() == nil and look like a version-incompatible template).
-- Probing a cheap getter tells a placed clip from a dead handle.
local function is_live_item(item)
    if item == nil then return false end
    local probeOk, probeVal = pcall(function() return item:GetStart() end)
    return probeOk and probeVal ~= nil
end

-- Builds the clipInfo list for AppendToTimeline. Returns:
--   clipList           -- clipInfo dicts in subtitle order
--   clipSubtitleIndex  -- clipList[k] belongs to subtitles[clipSubtitleIndex[k]]
--   skippedBounds      -- count of segments dropped for falling outside the
--                         timeline (whisper can emit slightly negative starts,
--                         and transcripts can be longer than the timeline).
-- A clipInfo outside the timeline bounds (or with a non-integer frame) can make
-- Resolve reject or dead-handle the whole batch, so out-of-bounds segments are
-- dropped here rather than left to fail inside the append.
local function build_clip_list(subtitles, speakers, speakersExist, trackIndex, templateItem, frame_rate,
                               template_frame_rate, timelineStart, timelineEnd, speakerIndexById)
    local joinThreshold = frame_rate
    local clipList = {}
    local clipSubtitleIndex = {}
    local skippedBounds = 0
    local prevClip, prevClipEnd = nil, nil -- last emitted clip + its exclusive end frame
    for i, subtitle in ipairs(subtitles) do
        -- Skip malformed segments (nil start/end) instead of crashing in to_frames().
        if subtitle["start"] == nil or subtitle["end"] == nil then
            print(string.format("[CaptionCentre] Skipping subtitle #%d with missing start/end time (start=%s, end=%s)",
                i, tostring(subtitle["start"]), tostring(subtitle["end"])))
            goto continue
        end
        -- Resolve 21 AppendToTimeline rejects non-integer frame values and
        -- returns nil for the whole batch. Snap to nearest timeline frame.
        local start_frame = math.floor(to_frames(subtitle["start"], frame_rate) + 0.5)
        local end_frame = math.floor(to_frames(subtitle["end"], frame_rate) + 0.5)
        if end_frame <= start_frame then
            end_frame = start_frame + 1
        end

        local itemTrack = trackIndex
        if speakersExist then
            local speaker = get_speaker_from_id(speakers, subtitle.speaker_id, speakerIndexById)
            if speaker and speaker.track ~= nil and speaker.track ~= "" then
                itemTrack = speaker.track
            end
        end

        local timeline_pos = timelineStart + start_frame
        local clip_timeline_duration = end_frame - start_frame

        -- Clips cannot start before the timeline's first frame.
        if timelineEnd and timeline_pos >= timelineEnd or timeline_pos + clip_timeline_duration <= timelineStart then
            skippedBounds = skippedBounds + 1
            goto continue
        end
        if timeline_pos < timelineStart then
            clip_timeline_duration = clip_timeline_duration - (timelineStart - timeline_pos)
            timeline_pos = timelineStart
        end
        if timelineEnd and timeline_pos + clip_timeline_duration > timelineEnd then
            clip_timeline_duration = timelineEnd - timeline_pos
        end

        -- If the gap to the previous clip on the same track is under ~1 s, join
        -- them by extending the previous clip to end at this clip's start (the
        -- old +1 overshot into this clip's first frame, a 1-frame overlap that
        -- Resolve can refuse as a blocked append).
        if prevClip and prevClip.trackIndex == itemTrack then
            local frames_between = timeline_pos - prevClipEnd
            if frames_between < joinThreshold then
                prevClip.endFrame = math.max(1, math.floor(
                    prevClip.endFrame + (frames_between / frame_rate) * template_frame_rate + 0.5))
            end
        end

        -- endFrame is template-relative source frames, not timeline frames.
        local duration = math.max(1, math.floor((clip_timeline_duration / frame_rate) * template_frame_rate + 0.5))

        local newClip = {
            mediaPoolItem = templateItem,
            mediaType = 1,
            startFrame = 0,
            endFrame = duration,
            recordFrame = math.floor(timeline_pos + 0.5),
            trackIndex = itemTrack
        }

        table.insert(clipList, newClip)
        table.insert(clipSubtitleIndex, i)
        prevClip, prevClipEnd = newClip, timeline_pos + clip_timeline_duration
        ::continue::
    end

    if skippedBounds > 0 then
        print(string.format("[CaptionCentre] Skipped %d subtitle(s) that fall outside the timeline's range",
            skippedBounds))
    end

    return clipList, clipSubtitleIndex, skippedBounds
end

-- Applies subtitle text + styling to each appended timeline item. Instead of
-- spamming one print per failed clip, we aggregate failures and return a
-- summary so the caller can surface a single clean error.
-- Returns: { failed = N, total = M, firstError = "..." }
-- templateName names the media pool clip these items were appended from:
-- caption_style.apply needs it to tell the bundled macro from a user's own
-- title before running any helper the comp carries.
local function apply_subtitle_text(timelineItems, clipCount, subtitles, clipSubtitleIndex, speakers,
                                   speakersExist, presetSettings, speakerIndexById, transcriptId, templateName)
    local startTime = os.clock()
    local failed = 0
    local noFusionComp = 0
    local firstError = nil
    -- timelineItems aligns with clipSubtitleIndex and may have holes (clips
    -- Resolve never placed), so iterate to clipCount rather than ipairs.
    for i = 1, clipCount do
        local timelineItem = timelineItems[i]
        if timelineItem == nil then
            failed = failed + 1
            if firstError == nil then
                firstError = "clip was not placed on the timeline (AppendToTimeline returned no item)"
            end
        else
            local success, err = pcall(function()
                -- clipSubtitleIndex maps the appended clip back to its segment;
                -- build_clip_list can skip malformed/out-of-range segments, so a
                -- bare [i] would pair text to the wrong subtitle after a skip.
                local subtitle = subtitles[clipSubtitleIndex[i]]
                local subtitleText = subtitle["text"]

                local fusionCompCount = timelineItem:GetFusionCompCount()
                if not fusionCompCount then
                    noFusionComp = noFusionComp + 1
                    error(
                    "clip has no Fusion composition (GetFusionCompCount returned nil): Resolve either refused to place the clip (blocked append) or the template is incompatible with this Resolve version")
                end
                if fusionCompCount > 0 then
                    local comp = timelineItem:GetFusionCompByIndex(1)
                    local speaker = nil
                    if speakersExist then
                        speaker = get_speaker_from_id(speakers, subtitle.speaker_id, speakerIndexById)
                    end

                    local styleTool = caption_style.apply(comp, {
                        templateName = templateName,
                        text = subtitleText,
                        words = subtitle.words,
                        start = subtitle.start,
                        settings = presetSettings,
                        speaker = speaker,
                    })

                    -- Hidden Fusion tool data lets later batch operations identify
                    -- the transcript segment without changing visible clip names.
                    tag_subtitle_tool(styleTool, transcriptId, clipSubtitleIndex[i], subtitle.speaker_id)

                    timelineItem:SetClipColor("Green") -- Visualise updated clips
                end
            end)

            if not success then
                failed = failed + 1
                if firstError == nil then firstError = tostring(err) end
            end
        end
    end

    if noFusionComp > 0 then
        print(string.format(
            "[CaptionCentre] %d of %d subtitle clips had no Fusion composition (GetFusionCompCount returned nil). Resolve either refused to place those clips or the template is incompatible with this Resolve version.",
            noFusionComp, clipCount))
    end
    if failed > 0 then
        print(string.format("[CaptionCentre] Failed to place %d of %d subtitles. First error: %s",
            failed, clipCount, tostring(firstError)))
    end

    print(string.format("[CaptionCentre] Applied subtitle text to %d clips in %.3f seconds.", clipCount - failed,
        os.clock() - startTime))

    return { failed = failed, total = clipCount, firstError = firstError, noFusionComp = noFusionComp }
end

-- Add subtitles to the timeline using the specified template
-- captionMode: the answer to "Remove the previous captions?" ("remove" or
-- "keep"), nil when the section had none. See choose_caption_track.
-- presetSettings: optional opaque table of CaptionCentre Caption macro input values
-- (captured via OpenPresetEdit/SavePresetEdit). Ignored for non-animated templates.
function AddSubtitles(req)
    local filePath, trackIndex, templateName = req.filePath, req.trackIndex, req.templateName
    local captionMode, presetSettings = req.captionMode, req.presetSettings
    refresh_project()
    resolve:OpenPage("edit")

    -- Wrap placement so the export restore below runs on every exit path.
    local result
    -- What "Remove and send" did per caption track; attached to the result
    -- (success or error) as `captionRemoval` so the app can log it.
    local removalReport
    local ok, err = pcall(function()
        result = (function()
            local data, loadErr = load_subtitle_data(req)
            if not data then
                return make_error("Failed to load subtitle file", loadErr)
            end

            ---@type { mark_in: integer, mark_out: integer, segments: table, speakers: table }
            data = data

            local timeline = project:GetCurrentTimeline()
            if not timeline then
                return make_error("Failed to add subtitles", "No active timeline in Resolve")
            end
            local timelineStart = timeline:GetStartFrame()
            local markIn, markOut = get_mark_in_out(timeline, data)
            local subtitles = data["segments"]
            local speakers = data["speakers"]

            if not subtitles or #subtitles == 0 then
                return make_error("Failed to add subtitles", "Transcript has no segments")
            end
            local speakerIndexById = build_speaker_index_by_id(subtitles)
            local transcriptId = get_transcript_id(data, filePath)

            local speakersExist = false
            if speakers and #speakers > 0 then
                speakersExist = true
            end

            local frame_rate = tonumber(timeline_setting(timeline, "timelineFrameRate"))
            if not frame_rate then
                return make_error("Failed to add subtitles", "Could not read the timeline frame rate")
            end

            local rootFolder = call_api(mediaPool, "GetRootFolder")
            local templateItem, template_frame_rate, templateErr, resolvedTemplateName = get_template(rootFolder,
                templateName, timeline)
            if not templateItem then
                return make_error("Template not found", templateErr)
            end

            -- Only now, with the template found, may old captions be removed.
            local captionsRemoved
            trackIndex, speakers, captionsRemoved, removalReport = choose_caption_track(timeline, subtitles,
                speakers, trackIndex, captionMode, frame_rate, timelineStart, markIn, markOut,
                caption_section(timeline, data))

            speakers = sanitize_speaker_tracks(timeline, speakers, trackIndex, markIn, markOut)

            local clipList, clipSubtitleIndex, skippedBounds = build_clip_list(subtitles, speakers, speakersExist,
                trackIndex, templateItem, frame_rate, template_frame_rate, timelineStart, timeline:GetEndFrame(),
                speakerIndexById)

            if #clipList == 0 then
                local reason = skippedBounds > 0 and
                    "all " .. skippedBounds .. " subtitle(s) fall outside the timeline's range" or
                    "no valid segments to place"
                return make_error("Failed to add subtitles to timeline", reason)
            end

            -- Temporarily unlock locked target tracks so AppendToTimeline doesn't
            -- silently return an empty table. Re-lock them afterwards.
            local lockedTracks = {}
            if timeline.GetIsTrackLocked and timeline.SetTrackLock then
                local trackSet = {}
                for _, clip in ipairs(clipList) do
                    trackSet[clip.trackIndex] = true
                end
                for ti in pairs(trackSet) do
                    local isLocked = false
                    pcall(function()
                        isLocked = timeline:GetIsTrackLocked("video", ti) or false
                    end)
                    if isLocked then
                        pcall(timeline.SetTrackLock, timeline, "video", ti, false)
                        lockedTracks[ti] = true
                        print("[CaptionCentre] Temporarily unlocked video track " .. ti .. " for placement")
                    end
                end
            end

            local appendOk, timelineItems = pcall(function()
                return mediaPool:AppendToTimeline(clipList)
            end)

            -- A single bad clipInfo can make Resolve reject or return nil for
            -- the whole batch on Resolve 21. Fall back to one append per clip so
            -- the good ones still land; dead handles are retried below.
            if not appendOk or type(timelineItems) ~= "table" or #timelineItems == 0 then
                if not appendOk then
                    print("[CaptionCentre] Batch AppendToTimeline failed: " .. tostring(timelineItems))
                else
                    print("[CaptionCentre] Batch AppendToTimeline returned no items; retrying per clip")
                end
                timelineItems = {}
                for i, clip in ipairs(clipList) do
                    local oneOk, oneItems = pcall(function()
                        return mediaPool:AppendToTimeline({ clip })
                    end)
                    if oneOk and type(oneItems) == "table" and oneItems[1] ~= nil then
                        timelineItems[i] = oneItems[1]
                    end
                end
            end

            for ti in pairs(lockedTracks) do
                pcall(timeline.SetTrackLock, timeline, "video", ti, true)
                print("[CaptionCentre] Re-locked video track " .. ti)
            end

            local anyPlaced = false
            for i = 1, #clipList do
                if timelineItems[i] ~= nil then
                    anyPlaced = true
                    break
                end
            end
            if not anyPlaced then
                return make_error("Failed to add subtitles to timeline",
                    "Resolve did not place any caption clips. This can happen if the template " ..
                    "clip is invalid/corrupt or the target track index is out of range. " ..
                    "Try re-importing the template or choosing a different track.")
            end

            -- AppendToTimeline does not report a blocked append: it returns
            -- truthy "dead" item handles whose methods all return nothing (so
            -- they later surface as GetFusionCompCount() == nil and look like
            -- a version-incompatible template). Detect them by probing a cheap
            -- getter, then retry each blocked clip individually on freshly
            -- added video tracks. Per-clip retries matter: clip frame ranges
            -- can overlap each other (build_clip_list extends durations into
            -- small gaps), so clips that were blocked may still conflict with
            -- each other on a shared fresh track. When the current fresh track
            -- also returns a dead handle for a clip, that clip spills onto
            -- another fresh track.
            local createdTracks = {}
            local function add_fresh_track()
                local addOk, added = pcall(function() return timeline:AddTrack("video") end)
                if addOk and added then
                    local idx = timeline:GetTrackCount("video")
                    table.insert(createdTracks, idx)
                    return idx
                end
                return nil
            end

            -- timelineItems is aligned with clipList, not necessarily dense: a
            -- clip the batch never placed leaves a hole, which counts as dead.
            local deadIndices = {}
            for i = 1, #clipList do
                if not is_live_item(timelineItems[i]) then
                    table.insert(deadIndices, i)
                end
            end
            if #deadIndices > 0 then
                print(string.format(
                    "[CaptionCentre] %d of %d appended clips are dead handles (blocked append), retrying on fresh video tracks",
                    #deadIndices, #clipList))
                -- Each source track gets its own fresh retry track so retries
                -- preserve speaker-track separation instead of folding every
                -- speaker onto one track.
                local retryTrackBySource = {}
                local retryTrackUsed = {}
                local recovered = 0
                for _, i in ipairs(deadIndices) do
                    local clip = clipList[i]
                    if clip then
                        local sourceTrack = clip.trackIndex
                        -- First-choice retry track for this source track:
                        -- remembered even while it is empty so sibling clips of
                        -- the same speaker track still land together.
                        local retryTrack = retryTrackBySource[sourceTrack]
                        if retryTrack == nil then
                            retryTrack = add_fresh_track()
                            retryTrackBySource[sourceTrack] = retryTrack
                        end
                        local placed = false
                        for attempt = 1, 2 do
                            if retryTrack == nil then break end
                            clip.trackIndex = retryTrack
                            local retryOk, retryItems = pcall(function()
                                return mediaPool:AppendToTimeline({ clip })
                            end)
                            if retryOk and type(retryItems) == "table" and retryItems[1] and is_live_item(retryItems[1]) then
                                timelineItems[i] = retryItems[1]
                                retryTrackUsed[retryTrack] = true
                                placed = true
                                recovered = recovered + 1
                                break
                            end
                            -- Overlapping sibling clips can collide on the same
                            -- retry track, so the next attempt uses another
                            -- fresh track; the map keeps pointing at the first
                            -- choice for later siblings.
                            retryTrack = nil
                        end
                        if not placed then
                            print("[CaptionCentre] Clip " .. i .. " could not be placed even on fresh tracks")
                        end
                    end
                end
                -- Remove retry tracks where nothing landed (failed appends leave
                -- empty tracks behind). Delete highest index first so earlier
                -- indices stay valid.
                for t = #createdTracks, 1, -1 do
                    local idx = createdTracks[t]
                    if not retryTrackUsed[idx] then
                        local items = timeline:GetItemListInTrack("video", idx)
                        if items == nil or next(items) == nil then
                            timeline:DeleteTrack("video", idx)
                        end
                    end
                end
                if recovered > 0 then
                    print(string.format("[CaptionCentre] Recovered %d of %d blocked clips onto fresh video tracks",
                        recovered, #deadIndices))
                end
            end

            -- Use the resolved template name so a fallback to ANIMATED_CAPTION still
            -- enables the animated-text path.
            local isAnimated = caption_style.is_autosubs_template(resolvedTemplateName)

            -- Auto-swap the caption Font for non-Latin transcript languages when the
            -- user is still on the macro's default font. Uses the transcript JSON's
            -- `language` field so older transcripts in a different language still get
            -- the right font even if the app's current language setting has moved on.
            local fontSwap = nil
            if isAnimated and font_fallback then
                presetSettings, fontSwap = font_fallback.maybe_override(presetSettings, data["language"])
            end

            local applyStats = apply_subtitle_text(timelineItems, #clipList, subtitles, clipSubtitleIndex, speakers,
                speakersExist, presetSettings, speakerIndexById, transcriptId, resolvedTemplateName)
            if skippedBounds > 0 then
                applyStats.failed = applyStats.failed + skippedBounds
                applyStats.total = applyStats.total + skippedBounds
                if applyStats.firstError == nil then
                    applyStats.firstError =
                        skippedBounds .. " subtitle(s) fell outside the timeline's range and were skipped"
                end
            end

            -- Force timeline refresh by jumping to the first subtitle
            if subtitles and #subtitles > 0 then
                JumpToTime(subtitles[1].start)
            end

            -- If some (but not all) clips failed to receive text/styling, still
            -- report success plus the counts so the UI can localize a warning.
            if applyStats and applyStats.failed > 0 and applyStats.failed < applyStats.total then
                return {
                    ok = true,
                    fontSwap = fontSwap,
                    failed = applyStats.failed,
                    total = applyStats.total,
                    noFusionComp = applyStats.noFusionComp,
                    skipped = skippedBounds,
                    captionsRemoved = captionsRemoved,
                    detail = applyStats.firstError
                }
            elseif applyStats and applyStats.failed == applyStats.total and applyStats.total > 0 then
                local short = string.format("Failed to place all %d subtitles", applyStats.total)
                local errCode = nil
                if applyStats.noFusionComp and applyStats.noFusionComp == #clipList and #clipList > 0 then
                    -- Every clip was a dead handle / comp-less: the frontend
                    -- renders the occupied-or-locked-track guidance localized.
                    errCode = "clips_blocked"
                end
                return make_error(short, applyStats.firstError, errCode)
            end

            return { ok = true, fontSwap = fontSwap, captionsRemoved = captionsRemoved }
        end)() -- end of inner placement function
    end)

    -- Normally a no-op: an export restores its marks as soon as it ends.
    -- This finishes one still waiting (its project was not open then).
    if not currentExportJob.active then
        restore_export_state(currentExportJob)
    end

    if not ok then
        result = make_error("Failed to add subtitles", err)
    end
    if removalReport and type(result) == "table" then
        result.captionRemoval = removalReport
    end
    return result
end

function BatchApplyStyle(req)
    local filePath, targetSpeakerId, presetSettings = req.filePath, req.targetSpeakerId, req.presetSettings
    refresh_project()

    local data, loadErr = load_subtitle_data(req)
    if not data then
        return make_error("Failed to load subtitle file", loadErr)
    end

    local timeline = project:GetCurrentTimeline()
    if not timeline then
        return make_error("Failed to apply caption styles", "No active timeline in Resolve")
    end

    local subtitles = data["segments"] or {}
    if #subtitles == 0 then
        return make_error("Failed to apply caption styles", "Transcript has no segments")
    end

    local speakers = data["speakers"] or {}
    local speakerIndexById = build_speaker_index_by_id(subtitles)
    local transcriptId = get_transcript_id(data, filePath)
    local matches, discovery = find_subtitle_clips(
        timeline,
        transcriptId,
        subtitles,
        targetSpeakerId
    )

    local fontSwap = nil
    if presetSettings ~= nil and next(presetSettings) ~= nil and font_fallback then
        presetSettings, fontSwap = font_fallback.maybe_override(presetSettings, data["language"])
    end

    local updated = 0
    local skipped = 0
    local failed = 0
    local firstError = nil

    for _, match in ipairs(matches) do
        local ok, err = pcall(function()
            local didUpdate = false

            local speaker = get_speaker_from_id(speakers, match.speakerId, speakerIndexById)

            if match.isAnimated then
                local clipSettings = caption_style.with_speaker(presetSettings, speaker)
                if next(clipSettings) ~= nil then
                    caption_style.write(match.comp, match.styleTool, clipSettings)
                    didUpdate = true
                end
            else
                didUpdate = caption_style.apply_speaker_to_textplus(match.styleTool, speaker)
            end

            if didUpdate then
                updated = updated + 1
            else
                skipped = skipped + 1
            end
        end)

        if not ok then
            failed = failed + 1
            if firstError == nil then firstError = tostring(err) end
        end
    end

    if #matches > 0 and failed == #matches then
        return {
            error = "Failed to apply caption styles",
            detail = firstError,
            matched = #matches,
            failed = failed
        }
    end

    return {
        ok = true,
        matched = #matches,
        updated = updated,
        skipped = skipped,
        failed = failed,
        scanned = discovery.scanned,
        inspectionFailed = discovery.failed,
        migrated = discovery.migrated,
        warning = failed > 0 and ("Failed to update " .. failed .. " caption clips") or nil,
        detail = firstError,
        fontSwap = fontSwap
    }
end

-- Which video track holds this item. Resolve hands back a fresh proxy on each
-- call, so fall back to the unique id when identity comparison comes up empty.
local function track_index_of_item(timeline, target)
    if not (timeline and target) then return nil end
    local okId, targetId = pcall(target.GetUniqueId, target)
    local ok, count = pcall(timeline.GetTrackCount, timeline, "video")
    if not ok or type(count) ~= "number" then return nil end
    for index = count, 1, -1 do
        local listed, items = pcall(timeline.GetItemListInTrack, timeline, "video", index)
        if listed and type(items) == "table" then
            for _, item in ipairs(items) do
                if item == target then return index end
                if okId and targetId then
                    local gotId, id = pcall(item.GetUniqueId, item)
                    if gotId and id == targetId then return index end
                end
            end
        end
    end
    return nil
end

-- Wait up to `seconds` for Resolve to finish writing `path`.
local function wait_for_file(path, seconds)
    local deadline = os.time() + seconds
    while not bmd.fileexists(path) and os.time() < deadline do
        bmd.wait(0.1)
    end
    return bmd.fileexists(path) == true
end

-- Render one timeline frame straight to `outputPath` with Timeline.ExportFrame
-- (added in Resolve 21.1.2: frameOffset is 0-based from the timeline start;
-- ExportFrameOptions outputType 'file' writes filePath, format inferred from
-- the extension; the result dict carries success / error). The preview
-- response is a file path the app copies, and this Lua state cannot write a
-- file itself, so the 'file' output is used rather than 'encodedString'.
-- Returns true, or false plus the reason it is unavailable or failed.
local function export_frame_to_file(timeline, frameOffset, outputPath)
    local okFn, exportFrame = pcall(function() return timeline.ExportFrame end)
    if not okFn or type(exportFrame) ~= "function" then
        return false, "Timeline.ExportFrame is not available in this Resolve version"
    end
    local called, result = pcall(exportFrame, timeline, frameOffset, {
        outputType = "file",
        filePath = outputPath,
    })
    if not called then
        return false, "Timeline.ExportFrame raised: " .. tostring(result)
    end
    if type(result) ~= "table" or result.success ~= true then
        local reason = type(result) == "table" and result.error or result
        return false, "Timeline.ExportFrame failed: " .. tostring(reason)
    end
    if not wait_for_file(outputPath, 5) then
        return false, "Timeline.ExportFrame reported success but wrote no image at " .. outputPath
    end
    return true
end

-- Export the preview clip's middle frame to a PNG in `exportDir` and return
-- its path, or "" plus an error message. Every other video track is disabled
-- first so the still is the caption on black. Timeline.ExportFrame is tried
-- first; when it is missing (before 21.1.2) or fails, the playhead is parked
-- on the frame and Project.ExportCurrentFrameAsStill exports it from the
-- viewer. This deliberately stays on the Resolve API: on Resolve 21.1 every
-- route that renders through the Fusion comp from a script state
-- (Composition:Render, RunScript, Execute) either does nothing or crashes
-- Resolve.
local function extract_frame(timeline, timelineItem, exportDir)
    local function debug_log(message)
        print("[CaptionCentre] " .. os.date("%H:%M:%S") .. " " .. tostring(message))
    end

    debug_log("enter")
    local clipStart, clipEnd = timelineItem:GetStart(), timelineItem:GetEnd()
    if not (clipStart and clipEnd and clipEnd > clipStart) then
        return "", "preview clip has no duration"
    end
    local frame = math.floor((clipStart + clipEnd) / 2)
    local outputPath = join_path(exportDir, "subtitle-preview-" .. frame .. ".png")

    -- Video tracks we disable, to re-enable afterwards.
    local trackStates = {}
    local ok, err = pcall(function()
        -- Hide every other video track so the still is the caption on black.
        local count = timeline:GetTrackCount("video")
        local previewTrack = track_index_of_item(timeline, timelineItem)
        if not previewTrack then
            error("could not locate the preview clip's track")
        end
        for i = 1, count do
            if i ~= previewTrack then
                local enabled = timeline:GetIsTrackEnabled("video", i)
                if enabled then
                    -- Record first so a throw still gets the track restored.
                    trackStates[i] = true
                    if not timeline:SetTrackEnable("video", i, false) then
                        error("could not disable video track " .. i)
                    end
                end
            end
        end

        debug_log("exporting frame " .. frame .. " with Timeline.ExportFrame")
        local exportedDirect, directErr = export_frame_to_file(timeline, frame - timeline:GetStartFrame(), outputPath)
        if exportedDirect then
            return
        end
        debug_log(tostring(directErr) .. "; falling back to ExportCurrentFrameAsStill")

        -- Park the playhead mid clip so the viewer shows the settled caption.
        local frameRate = tonumber(timeline_setting(timeline, "timelineFrameRate"))
        local tc = timecode.timecode_from_frame_auto(frame, frameRate,
            timeline_setting(timeline, "timelineDropFrameTimecode"))
        if not timeline:SetCurrentTimecode(tc) then
            error("could not move the playhead to the preview clip")
        end

        -- Give the viewer a moment to draw the frame, then export it.
        bmd.wait(0.5)
        debug_log("exporting still for frame " .. frame)
        local exported = project:ExportCurrentFrameAsStill(outputPath)
        debug_log("ExportCurrentFrameAsStill returned " .. tostring(exported))
        if exported ~= true then
            error("ExportCurrentFrameAsStill returned " .. tostring(exported))
        end
        if not wait_for_file(outputPath, 10) then
            error("still export produced no image at " .. outputPath)
        end
    end)

    -- Always restore the tracks we disabled, and say which ones would not come
    -- back: a preview that quietly leaves the user's footage hidden is worse
    -- than no preview.
    local stuck = {}
    for i, _ in pairs(trackStates) do
        local called, restored = pcall(timeline.SetTrackEnable, timeline, "video", i, true)
        if not (called and restored) then
            stuck[#stuck + 1] = i
        end
    end
    if #stuck > 0 then
        table.sort(stuck)
        local message = "could not re-enable video track(s) " .. table.concat(stuck, ", ")
            .. "; turn them back on in the timeline"
        if not ok then message = tostring(err) .. "; " .. message end
        print("[CaptionCentre] extract_frame: " .. message)
        return "", message
    end
    if not ok then
        print("[CaptionCentre] extract_frame failed: " .. tostring(err))
        return "", tostring(err)
    end
    return outputPath
end

-- place example subtitle on timeline with theme and export frame
-- `language` (optional): ISO code of the transcript this preview represents,
-- used for language-aware font fallback on the CaptionCentre Caption macro.
function GeneratePreview(req)
    local speaker, templateName = req.speaker, req.templateName
    local presetSettings, exportDir, language = req.presetSettings, req.exportDir, req.language
    refresh_project()
    local timeline = project:GetCurrentTimeline()
    if not timeline then
        return make_error("Failed to generate preview", "No active timeline in Resolve")
    end
    local rootFolder = call_api(mediaPool, "GetRootFolder")
    if not rootFolder then
        return make_error("Failed to generate preview", MEDIA_POOL_UNAVAILABLE)
    end

    -- Resolve the template item
    -- The animated template is imported when missing (see find_caption_template).
    local templateItem, _, importErr = find_caption_template(rootFolder, templateName)
    if not templateItem then
        return make_error("Failed to generate preview",
            "Could not find subtitle template '" .. tostring(templateName) .. "' in media pool" ..
            (importErr and ("; default template import: " .. importErr) or ""))
    end

    -- Add new track and place item at start of timeline (avoids overwriting existing clips)
    local setupOk, setupErr = pcall(function()
        timeline:AddTrack("video")
    end)
    if not setupOk then
        return make_error("Failed to generate preview", setupErr)
    end

    local trackIndex = timeline:GetTrackCount("video")
    local fps = template_frame_rate_of(templateItem, timeline)

    local appendOk, appended = pcall(function()
        return mediaPool:AppendToTimeline({ {
            mediaPoolItem = templateItem,
            startFrame = 0,
            endFrame = math.floor(fps * 5), -- 5-second preview clip
            recordFrame = timeline:GetStartFrame(),
            trackIndex = trackIndex
        } })
    end)
    -- A blocked append returns a truthy dead handle, so validate the item.
    if not appendOk or type(appended) ~= "table" or not is_live_item(appended[1]) then
        pcall(function() timeline:DeleteTrack("video", trackIndex) end)
        return make_error("Failed to generate preview",
            (not appendOk) and tostring(appended) or "AppendToTimeline did not place the clip")
    end
    local timelineItem = appended[1]

    local isAnimated = caption_style.is_autosubs_template(templateName)
    local fontSwap = nil
    if isAnimated and font_fallback then
        presetSettings, fontSwap = font_fallback.maybe_override(presetSettings, language)
    end

    local savedTimecode = nil
    pcall(function() savedTimecode = timeline:GetCurrentTimecode() end)

    local outputPath, outputErr = nil, nil
    local success, err = pcall(function()
        if timelineItem:GetFusionCompCount() > 0 then
            local comp = timelineItem:GetFusionCompByIndex(1)

            -- A still frame cannot show the animation, so the preview text is
            -- given word timings that put it mid-reveal rather than blank.
            local previewWords = {
                { word = "Subtitle", start = 0.0, ["end"] = 0.7 },
                { word = " Example", start = 0.8, ["end"] = 1.5 },
                { word = " Text",    start = 1.6, ["end"] = 2.3 },
            }

            local styleTool = caption_style.apply(comp, {
                templateName = templateName,
                text = "Subtitle Example Text",
                words = previewWords,
                start = 0,
                settings = presetSettings,
                speaker = speaker,
            })

            if fontSwap and fontSwap.to then
                pcall(function() styleTool:SetInput("Font", fontSwap.to) end)
            end

            outputPath, outputErr = extract_frame(timeline, timelineItem, exportDir)
        end
    end)

    -- Always clean up, even on failure, so the user isn't left with a stray track.
    pcall(function() timeline:DeleteClips({ timelineItem }) end)
    pcall(function() timeline:DeleteTrack("video", trackIndex) end)
    if savedTimecode then
        pcall(function() timeline:SetCurrentTimecode(savedTimecode) end)
    end

    if not success then
        return make_error("Failed to generate preview", err)
    end
    if not outputPath or outputPath == "" then
        return make_error("Failed to generate preview",
            outputErr or "Template has no Fusion composition to render from")
    end

    return { path = outputPath, fontSwap = fontSwap }
end

-- ---------------------------------------------------------------------------
-- Caption-preset editing
--
-- The CaptionCentre animated caption macro exposes two helper scripts via
-- `tool:GetData("GetInputValues")` and `tool:GetData("SetInputValues")`. We
-- use these to let the user tweak preset parameters in Resolve's Fusion
-- inspector and round-trip those values back into a JSON preset we store in
-- the app.
--
-- The three endpoints below are one per user action:
--   OpenPresetEdit   -> drops a caption clip on a temp track, parks on it.
--   SavePresetEdit   -> reads tool inputs, renders the thumbnail, closes.
--   CancelPresetEdit -> closes without reading.
--
-- The clip stays on the timeline for the whole session so the user can tweak
-- its controls and watch the animation play, and so saving is read-plus-render
-- rather than append-render-delete. The page is left alone: the Inspector
-- exposes the macro's controls on the edit page, so there is no need to drag
-- the user over to Fusion. The session remembers the user's playhead position
-- and restores it when the clip comes off the timeline.
-- ---------------------------------------------------------------------------

-- Name given to the temporary track, so teardown can find it again by identity.
local PRESET_EDIT_TRACK_NAME = "CaptionCentre Preview"

-- Stamped on the preview clip as a marker. The track name on its own is not
-- proof of ownership -- a user is free to have a track called "CaptionCentre
-- Preview" -- and cleanup deletes whole tracks, so every clip has to say it is
-- ours before anything is removed.
local PRESET_EDIT_MARKER = "CaptionCentrePresetEdit"

local function mark_preset_edit_item(timelineItem)
    pcall(function()
        timelineItem:AddMarker(0, "Blue", PRESET_EDIT_TRACK_NAME,
            "Temporary CaptionCentre preset preview clip", 1, PRESET_EDIT_MARKER)
    end)
end

local function is_preset_edit_item(item)
    if not item then return false end
    local ok, marker = pcall(item.GetMarkerByCustomData, item, PRESET_EDIT_MARKER)
    return ok and type(marker) == "table" and next(marker) ~= nil
end

-- A track is ours only if everything on it is a clip we stamped. An empty
-- track cannot prove anything, so it counts as the user's.
local function preset_edit_track_is_ours(timeline, index)
    local ok, items = pcall(timeline.GetItemListInTrack, timeline, "video", index)
    if not ok or type(items) ~= "table" or #items == 0 then return false end
    for _, item in ipairs(items) do
        if not is_preset_edit_item(item) then return false end
    end
    return true
end

-- Find the preview track by name and ownership. A stored index goes stale the
-- moment the user adds or removes a video track mid session, and deleting by a
-- stale index would delete one of their tracks. A same-named track of theirs is
-- left alone, as is an empty one: a stray empty track beats deleting their work.
local function find_preset_edit_track(timeline)
    if not timeline then return nil end
    local ok, count = pcall(timeline.GetTrackCount, timeline, "video")
    if not ok or type(count) ~= "number" then return nil end
    for index = count, 1, -1 do
        local named, name = pcall(timeline.GetTrackName, timeline, "video", index)
        if named and name == PRESET_EDIT_TRACK_NAME and preset_edit_track_is_ours(timeline, index) then
            return index
        end
    end
    return nil
end

-- Look up one of the project's timelines by unique id, for when the user has
-- switched timelines mid session: cleanup still has to reach the timeline the
-- preview clip actually sits on.
local function find_timeline_by_id(timelineId)
    if not (project and timelineId) then return nil end
    local ok, count = pcall(project.GetTimelineCount, project)
    if not ok or type(count) ~= "number" then return nil end
    for index = 1, count do
        local got, candidate = pcall(project.GetTimelineByIndex, project, index)
        if got and candidate then
            local hasId, id = pcall(candidate.GetUniqueId, candidate)
            if hasId and id == timelineId then return candidate end
        end
    end
    return nil
end

-- Remove the temp clip + track, if any, and return to the edit page in case
-- the user wandered off to Fusion mid session. Safe to call without an active
-- session.
local function teardown_preset_edit_session()
    local session = presetEditSession
    presetEditSession = nil

    local timeline = project and project:GetCurrentTimeline()

    -- Only ever touch the timeline the clip was added to: after a timeline
    -- switch the current one is somewhere else entirely. Go and fetch the
    -- session's own timeline rather than giving up, which used to strand the
    -- preview clip and its track until the user came back and edited a preset
    -- there again.
    -- Closing the timeline leaves no current one at all, which is just as much
    -- a reason to go looking for the session's own as having switched to
    -- another. Only an unreadable id on a timeline we do have is taken as a
    -- match, so a Resolve build without GetUniqueId still cleans up in place.
    if session then
        local sameTimeline = timeline ~= nil
        if timeline then
            pcall(function()
                sameTimeline = timeline:GetUniqueId() == session.timelineId
            end)
        end
        if not sameTimeline then
            timeline = find_timeline_by_id(session.timelineId)
        end
    end

    -- The track has to be identified before the clip goes: once it is empty
    -- nothing on it can show it was ours.
    local trackIndex = nil
    if timeline and session and session.timelineItem then
        local candidate = track_index_of_item(timeline, session.timelineItem)
        -- Only the track our preview clip has to itself. The user may have
        -- dropped clips of their own on it mid session.
        if candidate and preset_edit_track_is_ours(timeline, candidate) then
            trackIndex = candidate
        end
        pcall(function() timeline:DeleteClips({ session.timelineItem }) end)
    elseif timeline then
        trackIndex = find_preset_edit_track(timeline)
    end

    if timeline and trackIndex then
        pcall(function() timeline:DeleteTrack("video", trackIndex) end)
    end

    if timeline and session and session.timecode then
        pcall(function() timeline:SetCurrentTimecode(session.timecode) end)
    end

    pcall(function() resolve:OpenPage("edit") end)
end

-- Remove a preview track left behind by a crash, a server restart or a hot
-- reload: the session only ever lived in memory, so nothing else would. Only
-- a track carrying nothing but our own stamped clips is touched.
local function sweep_orphan_preset_edit_track(timeline)
    if presetEditSession ~= nil then return end
    local trackIndex = find_preset_edit_track(timeline)
    if not trackIndex then return end
    print("[CaptionCentre] Removing stranded '" .. PRESET_EDIT_TRACK_NAME .. "' track")
    pcall(function()
        local items = timeline:GetItemListInTrack("video", trackIndex)
        if items and #items > 0 then
            timeline:DeleteClips(items)
        end
    end)
    pcall(function() timeline:DeleteTrack("video", trackIndex) end)
end

function OpenPresetEdit(req)
    local initialSettings = req and req.initialSettings

    -- Never stack sessions. Callers finalise or cancel first.
    if presetEditSession ~= nil then
        return { error = "A caption is already open for editing" }
    end

    refresh_project()
    local timeline = project:GetCurrentTimeline()
    if not timeline then
        return { error = "No active timeline" }
    end

    sweep_orphan_preset_edit_track(timeline)

    local rootFolder = mediaPool and mediaPool:GetRootFolder()
    if not rootFolder then
        return { error = "Could not read the media pool" }
    end
    -- Imported when missing (see find_caption_template).
    local templateItem, _, importErr = find_caption_template(rootFolder, ANIMATED_CAPTION)
    if not templateItem then
        return { error = "Could not find '" .. ANIMATED_CAPTION .. "' template in media pool" ..
            (importErr and ("; default template import: " .. importErr) or "") }
    end

    -- Read before the protected block so the failure path below can restore
    -- it even when setup throws before the session exists.
    local originalTimecode = nil
    pcall(function() originalTimecode = timeline:GetCurrentTimecode() end)

    local ok, err = pcall(function()
        timeline:AddTrack("video")
        local trackIndex = timeline:GetTrackCount("video")
        pcall(timeline.SetTrackName, timeline, "video", trackIndex, PRESET_EDIT_TRACK_NAME)

        local fps = tonumber(templateItem:GetClipProperty()["FPS"]) or 24
        local position = timeline:GetStartFrame()

        local appended = mediaPool:AppendToTimeline({ {
            mediaPoolItem = templateItem,
            startFrame = 0,
            endFrame = math.floor(fps * 5), -- 5-second preview clip
            recordFrame = position,
            trackIndex = trackIndex,
        } })
        -- A blocked append returns a truthy dead handle, so validate the item.
        local timelineItem = appended and appended[1]
        if not is_live_item(timelineItem) then
            error("Failed to append preview clip to timeline")
        end

        -- Stamp it before anything else can go wrong: cleanup will not remove a
        -- track it cannot see an owned clip on.
        mark_preset_edit_item(timelineItem)

        -- Park the playhead at the middle of the preview clip: the animation
        -- has settled by then, so the caption reads as it will on export, and
        -- the clip's controls are what the Inspector shows.
        local parked = false
        local clipStart = timelineItem:GetStart()
        local clipEnd = timelineItem:GetEnd()
        local frameRate = tonumber(timeline_setting(timeline, "timelineFrameRate")) or fps
        if clipStart and clipEnd and clipEnd > clipStart then
            local centreFrame = math.floor((clipStart + clipEnd) / 2)
            local tc = timecode.timecode_from_frame_auto(centreFrame, frameRate,
                timeline_setting(timeline, "timelineDropFrameTimecode"))
            parked = timeline:SetCurrentTimecode(tc) and true or false
        end
        if not parked then
            timeline:SetCurrentTimecode(timeline:GetStartTimecode())
        end

        local comp = timelineItem:GetFusionCompByIndex(1)
        local tool = comp and comp:FindTool(caption_style.TOOL_NAME)

        -- Seed with the preset's current look so editing starts from it
        -- rather than from the macro defaults. caption_style owns reading and
        -- writing the macro's inputs, here as everywhere else.
        if tool and initialSettings ~= nil and next(initialSettings) ~= nil then
            pcall(caption_style.write, comp, tool, initialSettings)
        end

        presetEditSession = {
            timelineId = timeline:GetUniqueId(),
            timelineItem = timelineItem,
            comp = comp,
            tool = tool,
            timecode = originalTimecode,
        }
    end)

    if not ok then
        -- Best-effort cleanup so we do not leave an orphan track. Without a
        -- session teardown does not know where the playhead was, so put it back
        -- here.
        teardown_preset_edit_session()
        if originalTimecode then
            pcall(function() timeline:SetCurrentTimecode(originalTimecode) end)
        end
        return { error = "Failed to open the caption for editing: " .. tostring(err) }
    end

    return { ok = true }
end

function SavePresetEdit(req)
    local exportDir = req and req.exportDir

    if presetEditSession == nil then
        return { error = "No caption is open for editing" }
    end

    local tool = presetEditSession.tool
    if not tool then
        teardown_preset_edit_session()
        return { error = "CaptionCentre tool not found in the preview composition" }
    end

    local settings = nil
    local ok, err = pcall(function()
        settings = caption_style.read(tool)
    end)

    -- Always close, even on failure, so the user is never left with a stray
    -- preview clip. The thumbnail is rendered afterwards from a fresh clip so
    -- the still shows the saved settings on their own, with the session clip
    -- and the user's other tracks out of the picture.
    teardown_preset_edit_session()

    if not ok then
        return { error = "Failed to read the caption settings: " .. tostring(err) }
    end

    -- Render the thumbnail from the captured settings, the same path the
    -- gallery's re-render uses. Once per save, not once per tweak.
    local previewPath, previewError
    if type(exportDir) == "string" and exportDir ~= "" then
        local previewOk, result = pcall(GeneratePreview, {
            templateName = ANIMATED_CAPTION,
            presetSettings = settings,
            exportDir = exportDir,
        })
        if previewOk and type(result) == "table" and result.path then
            previewPath = result.path
        elseif previewOk and type(result) == "table" then
            previewError = (result.detail and result.detail ~= "" and result.detail)
                or result.error
                or "Preset preview render produced no image"
        else
            previewError = tostring(result)
        end
        if previewError then
            print("[CaptionCentre] Preset preview render failed: " .. tostring(previewError))
        end
    end

    return { settings = settings or {}, previewPath = previewPath, previewError = previewError }
end

function CancelPresetEdit()
    teardown_preset_edit_session()
    return { ok = true }
end

-- Minimal JSON helper to avoid crashes if `json` is unavailable
local function safe_json(obj)
    if json and json.encode then
        return json.encode(obj)
    end
    if obj and obj.message ~= nil then
        local msg = tostring(obj.message):gsub('"', '\\"')
        return '{"message":"' .. msg .. '"}'
    end
    return "{}"
end


-- ---------------------------------------------------------------------------
-- Request handlers
--
-- One entry per exposed function. Each takes the decoded request table and
-- returns the response value; a handler that stops or reloads the server
-- returns a control table as its second result. Adding a function means adding
-- an entry here and a wrapper in `src/api/resolve-api.ts`, and nothing else.
-- ---------------------------------------------------------------------------
local handlers = {
    GetTimelineInfo = function() return GetTimelineInfo() end,
    GetTemplates = function(req) return GetTemplates(req and req.force) end,
    GetVersion = function() return GetVersion() end,
    GetExportProgress = function() return GetExportProgress() end,
    CancelExport = function() return CancelExport() end,
    ExportAudio = function(req) return ExportAudio(req) end,
    FindTimelineCaptions = function(req) return FindTimelineCaptions(req) end,
    BatchApplyStyle = function(req) return BatchApplyStyle(req) end,
    GeneratePreview = function(req) return GeneratePreview(req) end,
    OpenPresetEdit = function(req) return OpenPresetEdit(req) end,
    SavePresetEdit = function(req) return SavePresetEdit(req) end,
    CancelPresetEdit = function() return CancelPresetEdit() end,

    JumpToTime = function(req)
        JumpToTime(req.seconds)
        return { message = "Jumped to time" }
    end,

    AddSubtitles = function(req)
        -- Kept nested under `result` for backwards compatibility with the
        -- frontend wrapper, which unwraps both levels when checking for errors.
        return { message = "Job completed", result = AddSubtitles(req) }
    end,

    Ping = function() return { message = "Pong" } end,

    ReloadServer = function()
        return { message = "Reloading server" }, { quit = true, reload = true }
    end,

    Exit = function()
        return { message = "Server shutting down" }, { quit = true }
    end,
}

-- ---------------------------------------------------------------------------
-- Mailbox bridge (see resolve_bridge.rs for the app side and message format).
-- Every file goes through CaptionCentre_io (fusion:OpenFile line I/O): the
-- only file access the 21.1.2+ scripting sandbox still allows.
-- ---------------------------------------------------------------------------
local BRIDGE_PREFS = "Global.CaptionCentreBridge."
local RESPONSE_CHUNK_BYTES = 32 * 1024
local ACK_FILE, RESPONSE_FILE

-- Write a complete message: header, chunk lines, then "CCEND <id>". The app
-- ignores the file until the end line is present, so a reader that catches us
-- mid-write simply polls again. Retries cover a reader holding the file open.
local function write_message(path, header, chunks, id)
    local lines = { header }
    for i = 1, #chunks do
        lines[#lines + 1] = chunks[i]
    end
    lines[#lines + 1] = "CCEND " .. id
    local last_err
    for _ = 1, 5 do
        local ok, err = CaptionCentre_io.write_lines(path, lines)
        if ok then
            return true
        end
        last_err = err
        bmd.wait(0.05)
    end
    print("[CaptionCentre Server] Could not write " .. tostring(path) .. ": " .. tostring(last_err))
    return false
end

local function bridge_ack(id)
    write_message(ACK_FILE, "CCACK 1 " .. id, {}, id)
end

local function bridge_respond(id, body_json)
    -- Response strings can hold bytes >= 0x80 in two encodings at once: ANSI
    -- code-page bytes from Resolve's API (names, paths) and UTF-8 from values
    -- the app sent that we echo back. Each such byte is escaped as a \uE0xx
    -- private-use marker so the payload is pure ASCII; the app maps the
    -- markers back and decodes each string as UTF-8-or-ANSI.
    local safe = body_json:gsub("[\128-\255]", function(c)
        return string.format("\\u%04x", 0xE000 + c:byte())
    end)
    local chunks = {}
    for i = 1, #safe, RESPONSE_CHUNK_BYTES do
        chunks[#chunks + 1] = safe:sub(i, i + RESPONSE_CHUNK_BYTES - 1)
    end
    write_message(RESPONSE_FILE, "CCRESP 1 " .. id .. " " .. #chunks, chunks, id)
end

-- Read request.txt. The app publishes it with a rename, so it is complete when
-- it exists; the end-line check still guards against anything unexpected.
-- The body is JSON text — it is decoded, never executed.
local function read_request(path)
    local lines = CaptionCentre_io.read_lines(path)
    if not lines or not lines[1] then
        return nil
    end
    local id, count = lines[1]:match("^CCREQ 1 (%d+) (%d+)$")
    if not id then
        return nil
    end
    count = tonumber(count)
    if lines[count + 2] ~= "CCEND " .. id then
        return nil
    end
    return { id = id, body = table.concat(lines, "", 2, count + 1) }
end

-- Claim a mailbox request so only one loop handles it. A raced takeover or
-- double launch can briefly leave two loops polling the same mailbox; the
-- claim lives in shared (in-memory) prefs and is decided last-writer-wins
-- after a settle window, so a request is never handled twice.
local function bridge_claim(req_id, instance_id)
    if not fusion then
        return true
    end
    local key = BRIDGE_PREFS .. "Claim"
    local mine = instance_id .. ":" .. req_id
    local ok, claim = pcall(fusion.GetPrefs, fusion, key)
    if ok and type(claim) == "string" and claim ~= mine
        and claim:sub(-(#req_id + 1)) == ":" .. req_id then
        return false -- another loop already claimed this request
    end
    pcall(fusion.SetPrefs, fusion, key, mine)
    bmd.wait(0.15)
    local ok2, final = pcall(fusion.GetPrefs, fusion, key)
    return ok2 and final == mine
end

-- Requests that never touch the project skip the per-request refresh.
local NO_PROJECT_HANDLERS = { Ping = true, GetVersion = true, Exit = true, ReloadServer = true }

local function handle_request(req, instance_id)
    local quit, reload = false, false
    local data, _, jerr = json.decode(req.body, 1, nil)
    local body = nil
    local success, err = pcall(function()
        if type(data) == "table" then
            local handler = handlers[data.func]
            if handler then
                print("[CaptionCentre Server] " .. tostring(data.func))
                -- The user may have switched projects since the last request;
                -- a handle from a closed project can crash Resolve when used.
                if not NO_PROJECT_HANDLERS[data.func] then
                    refresh_project()
                end
                local result, control = handler(data)
                body = safe_json(result == nil and { message = "OK" } or result)
                if control then
                    quit = control.quit or false
                    reload = control.reload or false
                    -- Wind down a raced duplicate too: it would otherwise
                    -- outlive an Exit.
                    if control.quit and fusion then
                        pcall(fusion.SetPrefs, fusion, BRIDGE_PREFS .. "Stop",
                            tostring(os.time()) .. " " .. tostring({}))
                    end
                end
            else
                print("[CaptionCentre Server] Invalid function name: " .. tostring(data.func))
                body = safe_json({ error = true, message = "Invalid function name", func = data.func })
            end
        else
            body = safe_json({ error = true, message = "Invalid JSON data" })
            print("[CaptionCentre Server] Invalid JSON data: " .. tostring(jerr))
        end
    end)

    if body == nil then
        body = safe_json({ message = "OK" })
    end
    if not success then
        local errMsg = tostring(err)
        body = safe_json({
            error = true,
            message = "Server handler failed",
            detail = errMsg,
            func = type(data) == "table" and data.func or nil,
        })
        print("[CaptionCentre Server] handler error (" ..
            tostring(type(data) == "table" and data.func or "<unknown>") .. "): " .. errMsg)
    end
    bridge_respond(req.id, body)
    return quit, reload
end

-- Swap in the module bundle the app installed with its current version and
-- restart the bridge on it. Returns false (old code keeps running) if the new
-- bundle can't be read or compiled.
local function reload_from_installed_bundle()
    local path = join_path(resources_path, "CaptionCentre.modules.lua")
    local lines, read_err = CaptionCentre_io.read_lines(path)
    if not lines then
        print("[CaptionCentre Server] Reload: could not read " .. path .. ": " .. tostring(read_err))
        return false
    end
    local chunk, load_err = load(table.concat(lines, "\n"), "=CaptionCentre/modules")
    if not chunk then
        print("[CaptionCentre Server] Reload: could not compile the new modules: " .. tostring(load_err))
        return false
    end
    local ok, bundle = pcall(chunk)
    if not ok or type(bundle) ~= "table" or type(bundle.autosubs_core) ~= "string" then
        print("[CaptionCentre Server] Reload: the new module bundle is invalid")
        return false
    end
    local previous_bundle, previous_loaded = CaptionCentre_bundle, CaptionCentre_loaded
    CaptionCentre_bundle = bundle
    CaptionCentre_loaded = {}
    local load_ok, new_core = pcall(CaptionCentre_require, "autosubs_core")
    if not load_ok or type(new_core) ~= "table" or type(new_core.Init) ~= "function" then
        print("[CaptionCentre Server] Reload: the new core failed to load: " .. tostring(new_core))
        CaptionCentre_bundle, CaptionCentre_loaded = previous_bundle, previous_loaded
        return false
    end
    print("[CaptionCentre Server] Reloaded with the newly installed modules.")
    -- Init tail-calls StartServer on the new code; returns when that loop ends.
    local init_ok, init_err = pcall(new_core.Init, new_core, main_app, resources_path, DEV_MODE)
    if not init_ok then
        print("[CaptionCentre Server] Reloaded bridge stopped: " .. tostring(init_err))
    end
    return true
end

function StartServer()
    -- File-mailbox loop: the app drops request.txt in the mailbox directory;
    -- we ack it, run the handler, and write response.txt.
    local quitServer = false
    local shouldReload = false
    -- Handshake identity (see bootstrap.lua): a loop exits when the Stop pref
    -- changes from the value it saw at startup, so a Stop aimed at a previous
    -- loop never kills a fresh one. Request claims name this incarnation so a
    -- duplicate can't re-run them. The last handled request id lives in the
    -- CC_LAST_REQUEST_ID global so it survives reloads.
    local stop_snapshot = ""
    local last_probe = ""
    if fusion then
        local ok, s = pcall(fusion.GetPrefs, fusion, BRIDGE_PREFS .. "Stop")
        if ok and type(s) == "string" then
            stop_snapshot = s
        end
        local pok, p = pcall(fusion.GetPrefs, fusion, BRIDGE_PREFS .. "Probe")
        if pok and type(p) == "string" then
            last_probe = p
        end
    end
    local instance_id = rawget(_G, "CC_OWNER") or tostring({})
    local pref_tick = 0

    -- If a launch claimed the bridge while we were offline (e.g. during a
    -- reload), it owns it now — bow out instead of running a second loop.
    if fusion then
        local ok, owner = pcall(fusion.GetPrefs, fusion, BRIDGE_PREFS .. "Owner")
        if ok and type(owner) == "string" and owner ~= "" and owner ~= instance_id then
            return
        end
    end

    print("[CaptionCentre Server] Ready. Leave this running while you use CaptionCentre.")

    while not quitServer do
        -- Handshake checks ~2x/sec (10 ticks of the 50 ms wait); every bound
        -- fusion: call is marshalled through Resolve's UI event queue, so the
        -- idle loop does as little as possible and writes nothing unless probed.
        pref_tick = pref_tick + 1
        if fusion and pref_tick >= 10 then
            pref_tick = 0
            local stop_ok, stop = pcall(fusion.GetPrefs, fusion, BRIDGE_PREFS .. "Stop")
            if stop_ok and type(stop) == "string" and stop ~= "" and stop ~= stop_snapshot then
                quitServer = true
            end
            local probe_ok, probe = pcall(fusion.GetPrefs, fusion, BRIDGE_PREFS .. "Probe")
            if probe_ok and type(probe) == "string" and probe ~= "" and probe ~= last_probe then
                last_probe = probe
                pcall(fusion.SetPrefs, fusion, BRIDGE_PREFS .. "ProbeAck", probe)
            end
            local own_ok, owner = pcall(fusion.GetPrefs, fusion, BRIDGE_PREFS .. "Owner")
            if own_ok and type(owner) == "string" and owner ~= "" and owner ~= instance_id then
                quitServer = true
            end
        end
        -- Same ~2x/sec: finish an export nobody is polling (app closed).
        if pref_tick % 10 == 0 then
            local watched, watch_err = pcall(export_watchdog)
            if not watched then
                print("[CaptionCentre Server] export watchdog: " .. tostring(watch_err))
            end
        end

        if not quitServer and bmd.fileexists(REQUEST_FILE) then
            local req = read_request(REQUEST_FILE)
            if req and req.id ~= CC_LAST_REQUEST_ID then
                CC_LAST_REQUEST_ID = req.id
                -- Request ids are unix_millis * 1000 + counter. A request
                -- older than 120 s is a leftover (e.g. an Exit from a previous
                -- app run): mark it handled without acking or responding.
                local req_millis = tonumber(req.id)
                local stale = req_millis ~= nil
                    and (os.time() * 1000 - math.floor(req_millis / 1000) > 120000)
                if stale then
                    print("[CaptionCentre Server] Ignoring stale request id " .. req.id)
                else
                    -- Ack before claiming: the ack is the app's only liveness
                    -- signal on a short deadline.
                    bridge_ack(req.id)
                    if bridge_claim(req.id, instance_id) then
                        local quit, reload = handle_request(req, instance_id)
                        quitServer = quitServer or quit
                        shouldReload = shouldReload or reload
                    end
                end
            end
        end
        if not quitServer then
            bmd.wait(0.05)
        end
    end

    -- Nobody will collect a running export once this loop is gone (and a
    -- reload starts with fresh state): stop it and put the project back.
    local abandoned, abandon_err = pcall(abandon_export)
    if not abandoned then
        print("[CaptionCentre Server] Could not restore after the audio export: " .. tostring(abandon_err))
    end

    -- Leaving the loop (Stop takeover or Exit): clear the handshake keys so a
    -- waiting manual launch can proceed — but only while we still own the
    -- bridge, or a busy loop that lost a takeover would erase the winner's
    -- state on its way out. A reload keeps ownership.
    if fusion then
        local owner_ok, owner = pcall(fusion.GetPrefs, fusion, BRIDGE_PREFS .. "Owner")
        if not owner_ok or type(owner) ~= "string" or owner == "" or owner == instance_id then
            pcall(fusion.SetPrefs, fusion, BRIDGE_PREFS .. "Stop", "")
            pcall(fusion.SetPrefs, fusion, BRIDGE_PREFS .. "Probe", "")
            pcall(fusion.SetPrefs, fusion, BRIDGE_PREFS .. "ProbeAck", "")
            if not shouldReload then
                pcall(fusion.SetPrefs, fusion, BRIDGE_PREFS .. "Owner", "")
            end
        end
    end

    if shouldReload then
        print("[CaptionCentre Server] Reloading with the newly installed version...")
        if reload_from_installed_bundle() then
            return
        end
        print("[CaptionCentre Server] Reload failed; continuing with the current version.")
        return StartServer()
    end

    print("[CaptionCentre Server] Bridge stopped.")
end

local AutoSubs = {
    Init = function(self, executable_path, resources_folder, dev_mode)
        DEV_MODE = dev_mode
        main_app = executable_path
        resources_path = resources_folder
        REQUEST_FILE = join_path(CC_MAILBOX, "request.txt")
        ACK_FILE = join_path(CC_MAILBOX, "ack.txt")
        RESPONSE_FILE = join_path(CC_MAILBOX, "response.txt")

        json = CaptionCentre_require("dkjson")
        timecode = CaptionCentre_require("timecode")
        font_fallback = CaptionCentre_require("font_fallback")
        return StartServer()
    end
}

return AutoSubs
