--[[
  CaptionCentre Test - Paste Probe (diagnostic only)

  Do not run this file from the repository: `python -I tools/paste-probe/install.py`
  bakes the caption macro and the log path into the placeholders below and
  installs the result in Resolve's Scripts/Utility folder.

  Why: the caption template build pastes the CaptionCentre macro into a Fusion
  title. On Resolve 21.2 comp:Paste(macro text) once worked and then started
  returning success while adding nothing, and bmd.readstring(macro) raised
  "attempt to index a string value". This probe tries each way of getting tools
  into the comp separately, inside pcall, and logs what happened.

  What it touches: only the "CaptionCentre Template Build" project. It never
  switches projects (it stops if another project is open). It makes one
  throwaway timeline with one Text+ title, runs the tests on that title, then
  deletes the timeline and returns to the timeline that was open before.
  The clipboard test (if available) overwrites the system clipboard.

  Results: printed to Workspace > Console and written to the log file below.
]]

---@diagnostic disable: undefined-global

local MACRO = [[__CC_MACRO__]]
local LOG_PATH = [[__CC_LOG_PATH__]]
local TOOL_NAME = [[__CC_TOOL_NAME__]]

local PROJECT_NAME = "CaptionCentre Template Build"
local TOKEN_KEY = "CaptionCentre.ProbeToken"
local TINY_TOOL = "{ Tools = ordered() { CCProbeTiny = Background { } } }"
local TINY_MACRO = "{ Tools = ordered() { CCProbeMacro = MacroOperator { " ..
    "Inputs = ordered() { }, Outputs = { }, " ..
    "Tools = ordered() { CCProbeInner = Background { } } } } }"

local resolve, fu

local lines = {}
local function log(message)
    message = tostring(message)
    lines[#lines + 1] = message
    print("[Paste probe] " .. message)
end

local function write_log()
    local ok, err = pcall(function()
        if not fu then error("no Fusion scripting object") end
        local f = fu:OpenFile(LOG_PATH, 2)
        if not f then error("fu:OpenFile returned nothing") end
        for _, line in ipairs(lines) do f:WriteLine(line) end
        f:Close()
    end)
    if ok then
        print("[Paste probe] Log written to " .. LOG_PATH)
    else
        print("[Paste probe] Could not write the log (" .. tostring(err) .. "); copy the Console text instead")
    end
end

if MACRO == "__CC_MACRO__" then
    print("[Paste probe] This is the repository copy. Run `python -I tools/paste-probe/install.py` " ..
        "and start the installed script from Workspace > Scripts.")
    return
end

-- Same lookup order as the build script: injected globals first.
-- (resolve and fu are the locals declared at the top.)
resolve = rawget(_G, "resolve")
if resolve == nil and type(rawget(_G, "Resolve")) == "function" then
    resolve = Resolve()
end
fu = rawget(_G, "fusion") or rawget(_G, "fu")
if fu == nil and resolve ~= nil and type(resolve.Fusion) == "function" then
    fu = resolve:Fusion()
end

-- Short, safe description of any value.
local function describe(value)
    local kind = type(value)
    if kind == "table" then
        local keys, n = {}, 0
        for key in pairs(value) do
            n = n + 1
            if n <= 8 then keys[#keys + 1] = tostring(key) end
        end
        return string.format("table with %d key(s) [%s%s]", n, table.concat(keys, ", "), n > 8 and ", ..." or "")
    elseif kind == "string" then
        local shown = #value > 60 and (value:sub(1, 60) .. "...") or value
        return string.format("string(%d) %q", #value, shown)
    end
    return kind .. " " .. tostring(value)
end

local state = { projectId = nil, project = nil, mediaPool = nil, previousTimeline = nil, scratch = nil }

local function same_project()
    if not state.projectId then return false end
    local ok, same = pcall(function()
        local current = resolve:GetProjectManager():GetCurrentProject()
        return current ~= nil and current:GetUniqueId() == state.projectId
    end)
    return ok and same
end

local function guard()
    if not same_project() then
        error("STOP: the open project changed during the probe; nothing more was done", 0)
    end
end

local function current_page()
    local ok, page = pcall(function() return resolve:GetCurrentPage() end)
    return ok and tostring(page) or "unknown"
end

-- name -> tool, and a sorted name list.
local function snapshot(comp)
    local set, names = {}, {}
    local ok, tools = pcall(function() return comp:GetToolList(false) end)
    if ok and type(tools) == "table" then
        for _, tool in pairs(tools) do
            local name = tostring(tool.Name)
            set[name] = tool
            names[#names + 1] = name
        end
    end
    table.sort(names)
    return set, names
end

local function names_text(comp)
    local _, names = snapshot(comp)
    return #names > 0 and table.concat(names, ", ") or "(none)"
end

-- Runs one test: logs its return value, waits up to about 3 s for new tools,
-- logs them, then deletes them so the next test starts from the same comp.
local results = {}
local function run_test(comp, label, fn)
    guard()
    local before = snapshot(comp)
    local ok, a, b = pcall(fn)
    local outcome
    if ok then
        outcome = "returned " .. describe(a) .. (b ~= nil and (", " .. describe(b)) or "")
    else
        outcome = "ERROR " .. tostring(a)
    end
    log(label .. ": " .. outcome)

    local added = {}
    local deadline = os.time() + 3
    repeat
        local set = snapshot(comp)
        added = {}
        for name in pairs(set) do
            if not before[name] then added[#added + 1] = name end
        end
        if #added > 0 then break end
        bmd.wait(0.25)
    until os.time() > deadline
    table.sort(added)
    log("    new tools: " .. (#added > 0 and table.concat(added, ", ") or "none"))
    results[#results + 1] = string.format("%-44s %s", label, #added > 0 and "ADDED TOOLS" or "added nothing")

    if #added > 0 then
        bmd.wait(0.5)
        local set = snapshot(comp)
        for name, tool in pairs(set) do
            if not before[name] then pcall(function() tool:Delete() end) end
        end
        log("    removed them; comp now has: " .. names_text(comp))
    end
    return #added > 0
end

local function open_comp_in_fusion(item)
    local resolveComp = item:GetFusionCompByIndex(1)
    if not resolveComp then return nil, nil, "the title has no Fusion composition" end
    local token = string.format("probe-%d-%d", os.time(), math.random(1, 1000000))
    resolveComp:SetData(TOKEN_KEY, token)
    local names = item:GetFusionCompNameList() or {}
    if names[1] then item:LoadFusionCompByName(names[1]) end
    resolve:OpenPage("fusion")
    local deadline = os.time() + 5
    repeat
        local ok, comp = pcall(function() return fu.CurrentComp end)
        if ok and comp and comp:GetData(TOKEN_KEY) == token then
            return comp, resolveComp
        end
        bmd.wait(0.2)
    until os.time() > deadline
    local ok, comp = pcall(function() return fu.CurrentComp end)
    return nil, nil, "the Fusion page did not show the title's composition (fu.CurrentComp = " ..
        describe(ok and comp or nil) .. ")"
end

local function probe()
    log("Started " .. os.date("%Y-%m-%d %H:%M:%S"))
    if resolve == nil then error("the Resolve scripting object is not available", 0) end
    if fu == nil then error("the Fusion scripting object is not available", 0) end

    local okVersion, version = pcall(function() return resolve:GetVersionString() end)
    log("Resolve version: " .. (okVersion and tostring(version) or "unknown"))
    log("Page at start: " .. current_page())
    log("Macro text: " .. #MACRO .. " bytes; expected root tool: " .. TOOL_NAME)
    for _, name in ipairs({ "readstring", "writestring", "setclipboard", "getclipboard", "wait" }) do
        log("bmd." .. name .. ": " .. type(bmd[name]))
    end
    for _, name in ipairs({ "SetClipboard", "GetClipboard" }) do
        local ok, value = pcall(function() return fu[name] end)
        log("fu." .. name .. ": " .. (ok and type(value) or "error"))
    end

    -- 1. Project: must already be the build project. Never switch here.
    local project = resolve:GetProjectManager():GetCurrentProject()
    if not project then error("no project is open; open '" .. PROJECT_NAME .. "' and run the probe again", 0) end
    if project:GetName() ~= PROJECT_NAME then
        error("the open project is '" .. tostring(project:GetName()) .. "'. Open '" .. PROJECT_NAME ..
            "' in the Project Manager and run the probe again (the probe never switches projects)", 0)
    end
    state.projectId = project:GetUniqueId()
    state.project = project
    state.mediaPool = project:GetMediaPool()
    state.previousTimeline = project:GetCurrentTimeline()
    log("Project: " .. PROJECT_NAME .. " (open before the probe started)")

    -- 2. Throwaway timeline with one Text+ title.
    guard()
    state.mediaPool:SetCurrentFolder(state.mediaPool:GetRootFolder())
    local timelineName = "CaptionCentre paste probe " .. os.date("%H%M%S")
    state.scratch = state.mediaPool:CreateEmptyTimeline(timelineName)
    if not state.scratch then error("CreateEmptyTimeline failed", 0) end
    if not project:SetCurrentTimeline(state.scratch) then error("SetCurrentTimeline failed", 0) end
    log("Made throwaway timeline '" .. timelineName .. "'")

    guard()
    local okItem, item = pcall(function() return state.scratch:InsertFusionTitleIntoTimeline("Text+") end)
    if not okItem or not item then
        error("InsertFusionTitleIntoTimeline('Text+') " .. (okItem and "returned nothing" or ("raised " .. tostring(item))), 0)
    end
    log("Inserted a Text+ title")

    -- 3. Show its comp in the Fusion page.
    guard()
    local comp, resolveComp, err = open_comp_in_fusion(item)
    if not comp then error(err, 0) end
    log("Fusion page shows the title's comp. Page now: " .. current_page())
    local okAttrs, attrs = pcall(function() return comp:GetAttrs() end)
    if okAttrs and type(attrs) == "table" then
        log("Comp name: " .. tostring(attrs.COMPS_Name) .. "; locked: " .. tostring(attrs.COMPB_Locked))
    end
    log("Same object as GetFusionCompByIndex: " .. tostring(comp == resolveComp))
    log("Comp tools at start: " .. names_text(comp))

    -- 4. Tests on the title as inserted.
    run_test(comp, "A  AddTool('Background')", function() return comp:AddTool("Background") end)
    run_test(comp, "B  Paste(tiny tool text)", function() return comp:Paste(TINY_TOOL) end)
    local okTiny, tinyTable = pcall(bmd.readstring, TINY_TOOL)
    log("bmd.readstring(tiny tool text): " .. (okTiny and describe(tinyTable) or ("ERROR " .. tostring(tinyTable))))
    if okTiny and type(tinyTable) == "table" then
        run_test(comp, "C  Paste(tiny tool table)", function() return comp:Paste(tinyTable) end)
    end
    run_test(comp, "D  Paste(tiny macro text)", function() return comp:Paste(TINY_MACRO) end)

    -- 5. Clear the title's own tools, as the build does, then the real macro.
    guard()
    local set = snapshot(comp)
    for _, tool in pairs(set) do
        local okId, id = pcall(function() return tool:GetAttrs("TOOLS_RegID") end)
        if not (okId and id == "MediaOut") then pcall(function() tool:Delete() end) end
    end
    log("Cleared the title's tools; comp now has: " .. names_text(comp))

    local okParse, parsed = pcall(bmd.readstring, MACRO)
    log("bmd.readstring(macro): " .. (okParse and describe(parsed) or ("ERROR " .. tostring(parsed))))
    if okParse and type(parsed) == "table" and type(parsed.Tools) == "table" then
        log("    its Tools: " .. describe(parsed.Tools))
    end

    run_test(comp, "E  Paste(macro text)", function() return comp:Paste(MACRO) end)
    if okParse and type(parsed) == "table" then
        run_test(comp, "F  Paste(macro table)", function() return comp:Paste(parsed) end)
    end
    run_test(comp, "G  Lock, Paste(macro text), Unlock", function()
        comp:Lock()
        local okPaste, pasted = pcall(function() return comp:Paste(MACRO) end)
        comp:Unlock()
        if not okPaste then error(pasted, 0) end
        return pasted
    end)

    -- 6. Clipboard route, only if Resolve offers one.
    -- Measured 2026-11-25: bmd.setclipboard is nil on 21.2, fu.SetClipboard exists.
    local setClip = nil
    if type(bmd.setclipboard) == "function" then
        setClip = bmd.setclipboard
    else
        local okFn, fn = pcall(function() return fu.SetClipboard end)
        if okFn and type(fn) == "function" then
            setClip = function(text)
                local okSet, result = pcall(function() return fu:SetClipboard(text) end)
                log("    fu:SetClipboard " .. (okSet and ("returned " .. describe(result)) or ("ERROR " .. tostring(result))))
            end
        end
    end
    if setClip then
        run_test(comp, "H  clipboard(tiny tool) + Paste()", function()
            setClip(TINY_TOOL)
            return comp:Paste()
        end)
        run_test(comp, "I  clipboard(macro) + Paste()", function()
            setClip(MACRO)
            return comp:Paste()
        end)
    else
        log("H/I skipped: neither bmd.setclipboard nor fu.SetClipboard is available")
    end

    -- 7. comp:Execute runs code in the comp's own script context.
    guard()
    pcall(function() comp:SetData("CaptionCentre.ProbeExec", nil) end)
    local okExec, execResult = pcall(function()
        return comp:Execute("comp:SetData('CaptionCentre.ProbeExec', 'ran')")
    end)
    bmd.wait(1)
    local execRan = comp:GetData("CaptionCentre.ProbeExec")
    log("J  comp:Execute(simple): " .. (okExec and ("returned " .. describe(execResult)) or ("ERROR " .. tostring(execResult))) ..
        "; ran inside: " .. tostring(execRan))
    if execRan == "ran" then
        comp:SetData("CaptionCentre.ProbeMacro", MACRO)
        run_test(comp, "K  comp:Execute(Paste(macro text))", function()
            return comp:Execute([[
                local ok, r = pcall(function() return comp:Paste(comp:GetData("CaptionCentre.ProbeMacro")) end)
                comp:SetData("CaptionCentre.ProbeExec", tostring(ok) .. " " .. tostring(r))
            ]])
        end)
        log("    inside Execute, Paste gave: " .. tostring(comp:GetData("CaptionCentre.ProbeExec")))
        comp:SetData("CaptionCentre.ProbeMacro", nil)
    end
    pcall(function() comp:SetData("CaptionCentre.ProbeExec", nil) end)

    -- 8. Does a small paste still work after the macro attempts?
    run_test(comp, "L  Paste(tiny tool text) again", function() return comp:Paste(TINY_TOOL) end)
    log("Page at end: " .. current_page())
end

local function cleanup()
    if not same_project() then
        log("Cleanup skipped: the project is not the one the probe started in")
        return
    end
    pcall(function() resolve:OpenPage("edit") end)
    if state.previousTimeline then
        pcall(function() state.project:SetCurrentTimeline(state.previousTimeline) end)
    end
    if state.scratch then
        local ok, deleted = pcall(function() return state.mediaPool:DeleteTimelines({ state.scratch }) end)
        log((ok and deleted) and "Deleted the throwaway timeline" or "Could not delete the throwaway timeline; delete it by hand")
    end
end

local ok, err = pcall(probe)
if not ok then log("STOPPED: " .. tostring(err)) end
cleanup()
if #results > 0 then
    log("Summary:")
    for _, line in ipairs(results) do log("    " .. line) end
end
log("Finished " .. os.date("%Y-%m-%d %H:%M:%S"))
write_log()
