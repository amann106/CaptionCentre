--[[
  CaptionCentre - Build Caption Template (maintainers only)

  Do not run this file from the repository. Generate the runnable copy with

      cd AutoSubs-App
      npm run build-caption-template

  which bakes the macro (Resolve-Integration/autosubs-macro.setting), the new
  template version and the output path into the placeholders below and writes
  the result to Resolve's Scripts/Utility folder. Then, in Resolve, open a
  scratch project and run Workspace > Scripts > CaptionCentre - Build Caption
  Template, and finish with `npm run build-caption-template -- finalize`.
  See Resolve-Integration/docs/maintainer-template-release.md.

  Resolve 21's Workspace > Scripts Lua state has no io, ffi, require,
  os.remove/os.rename or bmd.readfile, so this script never touches files
  itself: the macro text arrives as a string, and Resolve writes the .drb
  (Folder:Export). The Node step does every file operation.

  What it does:
    1. Creates a scratch timeline, so no timeline of yours is touched
    2. Puts an empty Text+ Fusion title on it (InsertFusionTitleIntoTimeline;
       falls back to the "Basic Template" clip of the current caption-bin.drb)
    3. Replaces the title's tools with the macro (comp:Paste on the comp
       shown in the Fusion page) and connects it to MediaOut1
    4. Creates a fresh media pool bin for the template and waits for you to
       drag the clip from the scratch timeline into it (Resolve has no
       scripting call that turns a timeline clip into a media pool clip)
    5. Checks the dragged clip carries this build's version stamp, names it
       "<display name> <version>" and exports the bin to the staged .drb
    6. Deletes the scratch timeline (and any bin the fallback imported)
]]

---@diagnostic disable: undefined-global

-- Baked in by AutoSubs-App/scripts/build-caption-template.mjs.
local MACRO = [[__CC_MACRO__]]
local TEMPLATE_VERSION = [[__CC_TEMPLATE_VERSION__]]
local STAGED_DRB = [[__CC_STAGED_DRB__]]
local SOURCE_DRB = [[__CC_SOURCE_DRB__]]
local BIN_NAME = [[__CC_BIN_NAME__]]
local DISPLAY_NAME = [[__CC_DISPLAY_NAME__]]
local TOOL_NAME = [[__CC_TOOL_NAME__]]

-- Comp data keys stamped on the template's composition.
local VERSION_DATA_KEY = "CaptionCentre.TemplateVersion"
local TOKEN_DATA_KEY = "CaptionCentre.BuildToken"
-- How long to wait for the drag into the bin before giving up.
local DRAG_TIMEOUT_SECONDS = 15 * 60

local function log(message)
    print("[CaptionCentre template] " .. tostring(message))
end

if MACRO == "__CC_MACRO__" then
    log("ERROR: this is the template copy. Run `npm run build-caption-template` in AutoSubs-App " ..
        "and start the generated script from Workspace > Scripts instead.")
    return
end

local VERSIONED_NAME = DISPLAY_NAME .. " " .. TEMPLATE_VERSION

-- Same lookup order as modules/resolve_env.lua: the injected globals first,
-- never a bare Fusion() (that can start a headless Fusion).
local resolve = rawget(_G, "resolve")
if resolve == nil and type(rawget(_G, "Resolve")) == "function" then
    resolve = Resolve()
end
local fu = rawget(_G, "fusion") or rawget(_G, "fu")
if fu == nil and resolve ~= nil and type(resolve.Fusion) == "function" then
    fu = resolve:Fusion()
end

-- A handle whose methods return nothing is what a blocked AppendToTimeline
-- hands back; probe a cheap getter to tell a real item from it.
local function is_live_item(item)
    if item == nil then return false end
    local ok, start = pcall(function() return item:GetStart() end)
    return ok and start ~= nil
end

local function root_subfolder_ids(mediaPool)
    local ids = {}
    for _, folder in ipairs(mediaPool:GetRootFolder():GetSubFolderList() or {}) do
        ids[folder:GetUniqueId()] = true
    end
    return ids
end

-- The build always runs in its own project, so it never touches real work.
local BUILD_PROJECT_NAME = "CaptionCentre Template Build"

-- State the cleanup has to undo, filled in as the steps run.
local state = {
    projectId = nil,
    project = nil,
    mediaPool = nil,
    previousTimeline = nil,
    scratchTimeline = nil,
    importedFolders = {},
}

-- Handles from a project that is no longer open are dangling: calling a
-- method on one (e.g. bin:GetClipList after the user switched projects)
-- crashes Resolve. Every step that touches the project checks this first.
local function project_still_open()
    if not state.projectId then return false end
    local ok, same = pcall(function()
        local current = resolve:GetProjectManager():GetCurrentProject()
        return current ~= nil and current:GetUniqueId() == state.projectId
    end)
    return ok and same
end

local function cleanup()
    if not project_still_open() then
        log("The project was switched or closed during the build; nothing was cleaned up")
        return
    end
    local project, mediaPool = state.project, state.mediaPool
    pcall(function() resolve:OpenPage("edit") end)
    if project and state.previousTimeline then
        pcall(function() project:SetCurrentTimeline(state.previousTimeline) end)
    end
    if mediaPool and state.scratchTimeline then
        local ok, deleted = pcall(function() return mediaPool:DeleteTimelines({ state.scratchTimeline }) end)
        if ok and deleted then
            log("Deleted the scratch timeline")
        else
            log("Could not delete the scratch timeline; delete it by hand")
        end
    end
    if mediaPool and #state.importedFolders > 0 then
        pcall(function() mediaPool:DeleteFolders(state.importedFolders) end)
    end
end

-- 1. Scratch timeline ---------------------------------------------------------
local function create_scratch_timeline(project, mediaPool)
    log("[1/6] Creating a scratch timeline")
    -- Created in the root bin, never in the template bin that gets exported.
    mediaPool:SetCurrentFolder(mediaPool:GetRootFolder())
    local name = "CaptionCentre template build " .. TEMPLATE_VERSION .. " " .. os.date("%H%M%S")
    local timeline = mediaPool:CreateEmptyTimeline(name)
    if not timeline then
        return nil, "MediaPool:CreateEmptyTimeline('" .. name .. "') failed"
    end
    state.scratchTimeline = timeline
    if not project:SetCurrentTimeline(timeline) then
        return nil, "Project:SetCurrentTimeline failed for the scratch timeline"
    end
    return timeline
end

-- 2. Base clip ------------------------------------------------------------------
local function insert_base_title(timeline)
    local ok, item = pcall(function() return timeline:InsertFusionTitleIntoTimeline("Text+") end)
    if ok and is_live_item(item) and item:GetFusionCompCount() == 1 then
        return item
    end
    return nil, "InsertFusionTitleIntoTimeline('Text+') " .. (ok and "returned no usable clip" or ("raised " .. tostring(item)))
end

local function append_basic_template_from_drb(timeline, mediaPool)
    if not bmd.fileexists(SOURCE_DRB) then
        return nil, "no fallback: " .. SOURCE_DRB .. " does not exist"
    end
    local before = root_subfolder_ids(mediaPool)
    mediaPool:SetCurrentFolder(mediaPool:GetRootFolder())
    if not mediaPool:ImportFolderFromFile(SOURCE_DRB) then
        return nil, "ImportFolderFromFile failed for " .. SOURCE_DRB
    end
    local basic = nil
    for _, folder in ipairs(mediaPool:GetRootFolder():GetSubFolderList() or {}) do
        if not before[folder:GetUniqueId()] then
            state.importedFolders[#state.importedFolders + 1] = folder
            for _, clip in ipairs(folder:GetClipList() or {}) do
                if clip:GetName() == "Basic Template" then basic = clip end
            end
        end
    end
    if not basic then
        return nil, SOURCE_DRB .. " has no 'Basic Template' clip"
    end
    local appended = mediaPool:AppendToTimeline({ {
        mediaPoolItem = basic,
        mediaType = 1,
        startFrame = 0,
        recordFrame = timeline:GetStartFrame(),
        trackIndex = 1,
    } })
    local item = appended and appended[1]
    if not is_live_item(item) or item:GetFusionCompCount() ~= 1 then
        return nil, "AppendToTimeline did not place 'Basic Template'"
    end
    return item
end

local function create_base_clip(timeline, mediaPool)
    log("[2/6] Adding an empty Text+ Fusion title")
    local item, err = insert_base_title(timeline)
    if item then return item end
    log("  " .. tostring(err) .. "; trying 'Basic Template' from " .. SOURCE_DRB)
    local fallback, fallbackErr = append_basic_template_from_drb(timeline, mediaPool)
    if fallback then return fallback end
    return nil, tostring(err) .. "; " .. tostring(fallbackErr)
end

-- 3. Macro into the comp ----------------------------------------------------------
-- Paste only works on the comp shown in the Fusion page (fu.CurrentComp), and
-- the Resolve-API comp from GetFusionCompByIndex cannot paste. So stamp a token
-- through the Resolve API, show the clip's comp in the Fusion page, and only
-- paste once the Fusion page's current comp reports that token back.
local function current_fusion_comp()
    local ok, comp = pcall(function() return fu.CurrentComp end)
    if ok and comp then return comp end
    ok, comp = pcall(function() return fu:GetCurrentComp() end)
    if ok then return comp end
    return nil
end

local function open_comp_in_fusion(resolve_, item)
    local resolveComp = item:GetFusionCompByIndex(1)
    if not resolveComp then
        return nil, nil, "the clip has no Fusion composition"
    end
    local token = string.format("%s-%d-%d", TEMPLATE_VERSION, os.time(), math.random(1, 1000000))
    resolveComp:SetData(TOKEN_DATA_KEY, token)
    if resolveComp:GetData(TOKEN_DATA_KEY) ~= token then
        return nil, nil, "could not stamp the clip's Fusion composition"
    end

    local names = item:GetFusionCompNameList() or {}
    if names[1] then
        item:LoadFusionCompByName(names[1])
    end
    resolve_:OpenPage("fusion")

    local deadline = os.time() + 5
    repeat
        local comp = current_fusion_comp()
        if comp and comp:GetData(TOKEN_DATA_KEY) == token then
            return comp, resolveComp
        end
        bmd.wait(0.2)
    until os.time() > deadline
    return nil, nil, "the Fusion page did not show the clip's composition; refusing to paste into another comp"
end

local function tool_names(comp)
    local names = {}
    local ok, tools = pcall(function() return comp:GetToolList(false) end)
    if ok and type(tools) == "table" then
        for _, tool in pairs(tools) do
            names[#names + 1] = tostring(tool.Name)
        end
    end
    table.sort(names)
    return names
end

local function clear_comp(comp)
    local ok, tools = pcall(function() return comp:GetToolList(false) end)
    if ok and type(tools) == "table" then
        for _, tool in pairs(tools) do
            local id = tool:GetAttrs("TOOLS_RegID")
            if id ~= "MediaOut" then
                tool:Delete()
            end
        end
        return
    end
    -- Without GetToolList: the tools a Text+ title or an older template holds.
    for _, name in ipairs({ "Template", TOOL_NAME, "AutoSubs" }) do
        local tool = comp:FindTool(name)
        if tool then tool:Delete() end
    end
end

local function install_macro(resolve_, item)
    log("[3/6] Replacing the title's tools with the " .. TOOL_NAME .. " macro")
    local comp, resolveComp, err = open_comp_in_fusion(resolve_, item)
    if not comp then return nil, err end

    clear_comp(comp)
    if comp:FindTool("Template") or comp:FindTool(TOOL_NAME) then
        return nil, "could not remove the title's existing tools"
    end

    -- Paste can report success and add nothing (seen on 21.2 with the raw
    -- text), and tools can show up a moment after it returns. Try the parsed
    -- table (Comp:Paste's documented argument) first, then the raw text, and
    -- give each a few seconds to land. A later attempt only runs when the
    -- earlier one added nothing at all, so two pastes can never clash.
    local function wait_for_macro()
        local deadline = os.time() + 5
        repeat
            local tool = comp:FindTool(TOOL_NAME)
            if tool then return tool end
            bmd.wait(0.25)
        until os.time() > deadline
        return nil
    end

    local parsed = bmd.readstring(MACRO)
    if type(parsed) ~= "table" then
        log("  bmd.readstring could not parse the macro (" .. type(parsed) .. ")")
    end
    local attempts = {
        { label = "parsed table", value = type(parsed) == "table" and parsed or nil },
        { label = "raw text", value = MACRO },
    }
    local macroTool
    for _, attempt in ipairs(attempts) do
        if attempt.value ~= nil then
            local ok, pasted = pcall(function() return comp:Paste(attempt.value) end)
            log(string.format("  Paste (%s) returned %s", attempt.label,
                ok and tostring(pasted) or ("error: " .. tostring(pasted))))
            if ok and pasted then
                macroTool = wait_for_macro()
            end
            if macroTool or #tool_names(comp) > 1 then
                break
            end
        end
    end
    local mediaOut = comp:FindTool("MediaOut1")
    if not macroTool or not mediaOut then
        return nil, string.format("missing tools after the paste (%s=%s, MediaOut1=%s; comp has: %s)",
            TOOL_NAME, tostring(macroTool ~= nil), tostring(mediaOut ~= nil),
            table.concat(tool_names(comp), ", "))
    end
    -- A clash would have renamed the macro's inner Text+ tool, and the
    -- server finds the caption text by the name "Template".
    if comp:FindTool("Template_1") then
        return nil, "the macro's Template tool was renamed on paste (name clash)"
    end
    mediaOut:ConnectInput("Input", macroTool)

    -- Stamp the version and read it back through the Resolve API, which
    -- proves the edit landed on the timeline clip's own composition.
    comp:SetData(VERSION_DATA_KEY, TEMPLATE_VERSION)
    if resolveComp:GetData(VERSION_DATA_KEY) ~= TEMPLATE_VERSION then
        return nil, "the pasted macro did not land on the scratch clip's composition"
    end

    resolve_:OpenPage("edit")
    return true
end

-- 4/5. Bin, drag, verify, name, export ------------------------------------------
local function clip_version(timeline, mediaPool, clip)
    if not timeline:AddTrack("video") then
        return nil, "could not add a track to check the clip"
    end
    local trackIndex = timeline:GetTrackCount("video")
    local version = nil
    local appended = mediaPool:AppendToTimeline({ {
        mediaPoolItem = clip,
        mediaType = 1,
        startFrame = 0,
        recordFrame = timeline:GetStartFrame(),
        trackIndex = trackIndex,
    } })
    local item = appended and appended[1]
    if is_live_item(item) then
        local comp = item:GetFusionCompByIndex(1)
        version = comp and comp:GetData(VERSION_DATA_KEY)
        timeline:DeleteClips({ item })
    end
    timeline:DeleteTrack("video", trackIndex)
    return version
end

local function wait_for_template_clip(timeline, mediaPool, bin)
    log(string.format(
        "[4/6] Drag the clip on video track 1 of timeline '%s' into the media pool bin '%s' (selected now).",
        timeline:GetName(), bin:GetName()))
    log("      Waiting up to " .. math.floor(DRAG_TIMEOUT_SECONDS / 60) .. " minutes...")

    local known = {}
    for _, clip in ipairs(bin:GetClipList() or {}) do
        known[clip:GetUniqueId()] = true
    end
    local deadline = os.time() + DRAG_TIMEOUT_SECONDS
    while os.time() < deadline do
        if not project_still_open() then
            return nil, "the project was switched or closed while waiting for the drag; " ..
                "run the script again and stay in '" .. BUILD_PROJECT_NAME .. "' until it finishes"
        end
        for _, clip in ipairs(bin:GetClipList() or {}) do
            local id = clip:GetUniqueId()
            if not known[id] then
                known[id] = true
                local version = clip_version(timeline, mediaPool, clip)
                if version == TEMPLATE_VERSION then
                    return clip
                end
                log(string.format("  '%s' is not this build's clip (version stamp %s); still waiting",
                    tostring(clip:GetName()), tostring(version)))
            end
        end
        bmd.wait(0.25)
    end
    return nil, "no clip was dragged into the bin within " .. math.floor(DRAG_TIMEOUT_SECONDS / 60) .. " minutes"
end

local function export_bin(bin, clip)
    log("[5/6] Naming the template and exporting the bin")
    if not clip:SetName(VERSIONED_NAME) or clip:GetName() ~= VERSIONED_NAME then
        return nil, "could not rename the template clip to '" .. VERSIONED_NAME .. "'"
    end
    if #(bin:GetClipList() or {}) ~= 1 then
        return nil, "the bin '" .. bin:GetName() .. "' must hold only the template clip"
    end
    if bmd.fileexists(STAGED_DRB) then
        return nil, STAGED_DRB .. " already exists; run `npm run build-caption-template` again to clear it"
    end
    if not bin:Export(STAGED_DRB) then
        return nil, "Folder:Export failed for " .. STAGED_DRB
    end
    local deadline = os.time() + 10
    while not bmd.fileexists(STAGED_DRB) and os.time() < deadline do
        bmd.wait(0.2)
    end
    if not bmd.fileexists(STAGED_DRB) then
        return nil, "Folder:Export reported success but " .. STAGED_DRB .. " does not exist"
    end
    return true
end

-- Run -------------------------------------------------------------------------------
local function run()
    if resolve == nil then return nil, "the Resolve scripting object is not available" end
    if fu == nil then return nil, "the Fusion scripting object is not available" end
    -- Switch to (or create) the dedicated build project, saving whatever was open.
    local pm = resolve:GetProjectManager()
    local project = pm:GetCurrentProject()
    if not project or project:GetName() ~= BUILD_PROJECT_NAME then
        if project then
            log("Saving '" .. tostring(project:GetName()) .. "' and switching to '" .. BUILD_PROJECT_NAME .. "'")
            pm:SaveProject()
        end
        project = pm:LoadProject(BUILD_PROJECT_NAME) or pm:CreateProject(BUILD_PROJECT_NAME)
        if not project then
            return nil, "could not open or create the project '" .. BUILD_PROJECT_NAME .. "'"
        end
    end
    local mediaPool = project:GetMediaPool()
    state.projectId = project:GetUniqueId()
    state.project, state.mediaPool = project, mediaPool
    state.previousTimeline = project:GetCurrentTimeline()

    log("Building '" .. VERSIONED_NAME .. "' into " .. STAGED_DRB)

    local timeline, err = create_scratch_timeline(project, mediaPool)
    if not timeline then return nil, err end

    local item
    item, err = create_base_clip(timeline, mediaPool)
    if not item then return nil, err end

    local installed
    installed, err = install_macro(resolve, item)
    if not installed then return nil, err end

    -- A fresh bin even when the project already has one of this name: only
    -- this bin is exported, so nothing else can end up in the .drb.
    local bin = mediaPool:AddSubFolder(mediaPool:GetRootFolder(), BIN_NAME)
    if not bin then return nil, "could not create the '" .. BIN_NAME .. "' bin" end
    mediaPool:SetCurrentFolder(bin)

    local clip
    clip, err = wait_for_template_clip(timeline, mediaPool, bin)
    if not clip then return nil, err end
    log("  Received '" .. tostring(clip:GetName()) .. "' with version stamp " .. TEMPLATE_VERSION)

    local exported
    exported, err = export_bin(bin, clip)
    if not exported then return nil, err end
    return true
end

local ok, result, err = pcall(run)
cleanup()
log("[6/6] Cleaned up")
if not ok then
    log("ERROR: " .. tostring(result))
elseif not result then
    log("ERROR: " .. tostring(err))
else
    log("Exported " .. STAGED_DRB)
    log("Next: in AutoSubs-App run `npm run build-caption-template -- finalize` to install it as")
    log("      src-tauri/resources/caption-bin.drb and set caption_template_version.lua to " .. TEMPLATE_VERSION .. ".")
    log("The '" .. BIN_NAME .. "' bin stays in this project; delete it once you are done.")
end
