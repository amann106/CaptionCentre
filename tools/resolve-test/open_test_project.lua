-- CaptionCentre test helper: switches Resolve to a dedicated project so tests
-- never touch real work. Generated into Scripts/Utility by install.py, which
-- bakes in the project name and the clips to put on timelines.
--
-- Saves the current project, then loads PROJECT_NAME (creating it at 30 fps
-- if it does not exist). For each entry in TIMELINES that the project does not
-- have yet, imports the clip and makes a timeline from it. Prints progress to
-- Workspace > Console.
---@diagnostic disable: undefined-global

local PROJECT_NAME = [[__CC_PROJECT_NAME__]]
local TIMELINES = __CC_TIMELINES__ -- { { name = "...", path = [[...]] }, ... }

local function log(message)
    print("[CaptionCentre test] " .. tostring(message))
end

local function run()
    local pm = resolve:GetProjectManager()
    local current = pm:GetCurrentProject()
    if current and current:GetName() == PROJECT_NAME then
        log("'" .. PROJECT_NAME .. "' is already open")
    else
        if current then
            log("Saving '" .. tostring(current:GetName()) .. "' before switching")
            pm:SaveProject()
        end
        local project = pm:LoadProject(PROJECT_NAME)
        if project then
            log("Opened '" .. PROJECT_NAME .. "'")
        else
            project = pm:CreateProject(PROJECT_NAME)
            if not project then
                return "could not create or open the project '" .. PROJECT_NAME .. "'"
            end
            -- The test clips are 30 fps; set before any timeline exists.
            project:SetSetting("timelineFrameRate", "30")
            log("Created '" .. PROJECT_NAME .. "'")
        end
    end

    local project = pm:GetCurrentProject()
    local mediaPool = project:GetMediaPool()
    local existing = {}
    for i = 1, project:GetTimelineCount() do
        local timeline = project:GetTimelineByIndex(i)
        existing[timeline:GetName()] = timeline
    end

    local first
    for _, spec in ipairs(TIMELINES) do
        local timeline = existing[spec.name]
        if not timeline then
            if not bmd.fileexists(spec.path) then
                return "test clip not found: " .. spec.path
            end
            mediaPool:SetCurrentFolder(mediaPool:GetRootFolder())
            local items = mediaPool:ImportMedia({ spec.path })
            if not items or not items[1] then
                return "could not import " .. spec.path
            end
            timeline = mediaPool:CreateTimelineFromClips(spec.name, { items[1] })
            if not timeline then
                return "could not create the timeline '" .. spec.name .. "'"
            end
            log("Made timeline '" .. spec.name .. "'")
        end
        first = first or timeline
    end

    if first then
        project:SetCurrentTimeline(first)
    end
    pm:SaveProject()
    resolve:OpenPage("edit")
    log("Ready.")
end

local ok, err = pcall(run)
if not ok then
    log("ERROR: " .. tostring(err))
elseif err then
    log("ERROR: " .. tostring(err))
end
