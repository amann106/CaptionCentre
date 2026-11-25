-- CaptionCentre test helper: removes captions from the current timeline of the
-- test project, so caption styles can be tried again on a clean timeline.
-- Generated into Scripts/Utility by install.py, which bakes in the project name.
--
-- Only runs in PROJECT_NAME (never touches other projects). On the current
-- timeline it deletes every video clip that holds a Fusion composition (the
-- caption titles CaptionCentre adds; the test video clips have none), then
-- deletes the video tracks above track 1 that are left empty. It never waits,
-- so it cannot outlive a project switch.

---@diagnostic disable: undefined-global

local PROJECT_NAME = [[__CC_PROJECT_NAME__]]

local function log(message)
    print("[CaptionCentre test] " .. tostring(message))
end

local function run()
    local project = resolve:GetProjectManager():GetCurrentProject()
    if not project or project:GetName() ~= PROJECT_NAME then
        return "open the '" .. PROJECT_NAME .. "' project first (this script only clears captions there)"
    end
    local timeline = project:GetCurrentTimeline()
    if not timeline then
        return "no timeline is open"
    end

    local deleted = 0
    local trackCount = timeline:GetTrackCount("video")
    for track = 1, trackCount do
        local captions = {}
        for _, item in ipairs(timeline:GetItemListInTrack("video", track) or {}) do
            local ok, count = pcall(function() return item:GetFusionCompCount() end)
            if ok and (count or 0) > 0 then
                captions[#captions + 1] = item
            end
        end
        if #captions > 0 then
            if timeline:DeleteClips(captions, false) then
                deleted = deleted + #captions
            else
                log("Could not delete the captions on video track " .. track)
            end
        end
    end

    local removedTracks = 0
    for track = trackCount, 2, -1 do
        local items = timeline:GetItemListInTrack("video", track) or {}
        if #items == 0 and timeline:DeleteTrack("video", track) then
            removedTracks = removedTracks + 1
        end
    end

    log(string.format("Removed %d caption clip(s) and %d empty video track(s) from '%s'",
        deleted, removedTracks, tostring(timeline:GetName())))
    return nil
end

local ok, err = pcall(run)
if not ok then
    log("ERROR: " .. tostring(err))
elseif err then
    log("Stopped: " .. tostring(err))
end
