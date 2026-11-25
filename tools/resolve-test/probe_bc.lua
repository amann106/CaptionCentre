--[[
  CaptionCentre Test - Probe B and C (diagnostic only)

  Do not run this file from the repository: `python -I tools/resolve-test/install.py`
  bakes the project name, the caption tool name and the log path into the
  placeholders below and installs the result in Resolve's Scripts/Utility folder.

  It logs facts for two open questions on Resolve 21.2 free; it fixes nothing.

  B: the caption macro's own scripts (ApplyWordTiming / ApplyAnimationLevel) fail
     with "attempt to call method 'SaveSettings' (a nil value)" on the spline that
     the macro's GetDelaySpline script returns. Part B finds that spline the same
     way GetDelaySpline does and logs which methods the spline has. Its only write
     is SetKeyFrames with the spline's own unchanged keyframes (a no-op), plus one
     pcall(SaveSettings) which only reads.
  C: emptied video tracks are never deleted. Part C adds and deletes a scratch
     track, then deletes the captions on the highest caption track and logs what
     GetItemListInTrack and DeleteTrack report afterwards.

  Precondition: the "CaptionCentre Test" project is open and its current timeline
  holds CaptionCentre captions. Part C deletes one track of those captions; send
  the captions again afterwards. It never switches projects; waits are short.
]]

---@diagnostic disable: undefined-global

local PROJECT_NAME = [[__CC_PROJECT_NAME__]]
local TOOL_NAME = [[__CC_TOOL_NAME__]]
local LOG_PATH = [[__CC_LOG_PATH__]]

local PREFIX = "[Probe B+C] "
local resolve, fu
local lines = {}

local function stamp()
    local ok, text = pcall(os.date, "%H:%M:%S")
    return ok and tostring(text) or "--:--:--"
end

local function log(message)
    message = stamp() .. " " .. tostring(message)
    lines[#lines + 1] = message
    print(PREFIX .. message)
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
        print(PREFIX .. "Log written to " .. LOG_PATH)
    else
        print(PREFIX .. "Could not write the log (" .. tostring(err) .. "); copy the Console text instead")
    end
end

if LOG_PATH == "__CC_LOG_PATH__" then
    print(PREFIX .. "This is the repository copy. Run `python -I tools/resolve-test/install.py` " ..
        "and start the installed script from Workspace > Scripts.")
    return
end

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

-- Calls fn inside pcall and returns a text describing the result.
local function try(fn)
    local ok, a, b = pcall(fn)
    if not ok then return "ERROR " .. tostring(a), false end
    return "returned " .. describe(a) .. (b ~= nil and (", " .. describe(b)) or ""), true, a
end

-- type(obj.field) without letting a strange proxy object raise.
local function field_type(obj, field)
    local ok, value = pcall(function() return obj[field] end)
    if not ok then return "ERROR " .. tostring(value) end
    return type(value)
end

local summary = { B = "B not run", C1 = "C1 not run", C2 = "C2 not run" }

local function is_caption(item)
    local ok, count = pcall(function() return item:GetFusionCompCount() end)
    return ok and (tonumber(count) or 0) > 0
end

local function caption_items(timeline, track)
    local found = {}
    local ok, items = pcall(function() return timeline:GetItemListInTrack("video", track) end)
    if ok and type(items) == "table" then
        for _, item in ipairs(items) do
            if is_caption(item) then found[#found + 1] = item end
        end
    end
    return found
end

local function item_count(timeline, track)
    local ok, items = pcall(function() return timeline:GetItemListInTrack("video", track) end)
    if not ok then return "ERROR " .. tostring(items) end
    if type(items) ~= "table" then return "not a table: " .. describe(items) end
    return #items
end

local function track_count(timeline)
    local ok, n = pcall(function() return timeline:GetTrackCount("video") end)
    return ok and n or ("ERROR " .. tostring(n))
end

-- Part B -------------------------------------------------------------------

local function part_b(item)
    log("--- Part B: caption template spline ---")
    log("type(loadstring) = " .. type(rawget(_G, "loadstring")) .. ", type(load) = " .. type(rawget(_G, "load")))

    local ok, comp = pcall(function() return item:GetFusionCompByIndex(1) end)
    if not ok or not comp then
        log("GetFusionCompByIndex(1): " .. (ok and describe(comp) or ("ERROR " .. tostring(comp))))
        summary.B = "B: no Fusion comp on the first caption"
        return
    end
    log("comp = " .. describe(comp) .. "; type(comp.CopySettings) = " .. field_type(comp, "CopySettings"))

    local okTool, tool = pcall(function() return comp:FindTool(TOOL_NAME) end)
    if not okTool or not tool then
        log("comp:FindTool(" .. TOOL_NAME .. "): " .. (okTool and describe(tool) or ("ERROR " .. tostring(tool))))
        summary.B = "B: caption tool '" .. TOOL_NAME .. "' not found"
        return
    end
    log("tool " .. TOOL_NAME .. " found; type(tool.SaveSettings) = " .. field_type(tool, "SaveSettings") ..
        ", type(tool.LoadSettings) = " .. field_type(tool, "LoadSettings"))

    for _, key in ipairs({ "GetDelaySpline", "ApplyWordTiming", "ApplyAnimationLevel", "DelaySpline" }) do
        local okData, data = pcall(function() return tool:GetData(key) end)
        if okData and type(data) == "string" then
            log("tool:GetData(" .. key .. ") length " .. #data .. (key == "DelaySpline" and (" value " .. data) or ""))
        else
            log("tool:GetData(" .. key .. "): " .. (okData and describe(data) or ("ERROR " .. tostring(data))))
        end
    end

    -- Same lookup as the macro's GetDelaySpline script, done directly here.
    local spline, how
    local okName, splineName = pcall(function() return tool:GetData("DelaySpline") end)
    if okName and type(splineName) == "string" then
        local okFind, found = pcall(function() return comp:FindTool(splineName) end)
        log("comp:FindTool(" .. splineName .. "): " .. (okFind and describe(found) or ("ERROR " .. tostring(found))))
        if okFind and found then spline, how = found, "FindTool(DelaySpline name)" end
    end
    local okFollower, follower = pcall(function() return comp:FindTool("Follower1") end)
    log("comp:FindTool(Follower1): " .. (okFollower and describe(follower) or ("ERROR " .. tostring(follower))))
    if okFollower and follower then
        local okOut, output = pcall(function() return follower.DelayByCharacterPosition:GetConnectedOutput() end)
        log("Follower1.DelayByCharacterPosition:GetConnectedOutput(): " ..
            (okOut and describe(output) or ("ERROR " .. tostring(output))))
        if okOut and output then
            local okT, connected = pcall(function() return output:GetTool() end)
            log("connected output:GetTool(): " .. (okT and describe(connected) or ("ERROR " .. tostring(connected))))
            if okT and connected then
                local okN, cname = pcall(function() return connected.Name end)
                log("connected spline Name = " .. (okN and tostring(cname) or ("ERROR " .. tostring(cname))))
                if not spline then spline, how = connected, "Follower1 connected output" end
            end
        end
    end

    -- If loadstring exists, also run the macro's own GetDelaySpline for comparison.
    if type(rawget(_G, "loadstring")) == "function" then
        log("macro's own GetDelaySpline via loadstring: " .. try(function()
            return loadstring(tool:GetData("GetDelaySpline"))()(comp, tool)
        end))
    end

    if not spline then
        log("spline not found by either lookup")
        summary.B = "B: delay spline not found"
        return
    end
    log("spline found via " .. how .. "; type(spline) = " .. type(spline) .. ", " .. describe(spline))
    local okAttrs, attrs = pcall(function() return spline:GetAttrs() end)
    if okAttrs and type(attrs) == "table" then
        log("spline RegID = " .. tostring(attrs.TOOLS_RegID) .. ", Name = " .. tostring(attrs.TOOLS_Name) ..
            ", ID = " .. tostring(attrs.TOOLS_ID))
    else
        log("spline:GetAttrs(): " .. (okAttrs and describe(attrs) or ("ERROR " .. tostring(attrs))))
    end
    local methods = {}
    for _, m in ipairs({ "SaveSettings", "LoadSettings", "GetKeyFrames", "SetKeyFrames" }) do
        methods[#methods + 1] = "type(spline." .. m .. ") = " .. field_type(spline, m)
    end
    log(table.concat(methods, ", "))

    local saveText = try(function() return spline:SaveSettings() end)
    log("pcall(spline:SaveSettings()): " .. saveText)

    local keyText, keyOk, keys = try(function() return spline:GetKeyFrames() end)
    log("spline:GetKeyFrames(): " .. keyText)
    local setText = "SetKeyFrames not tried"
    if keyOk and type(keys) == "table" then
        local n, full, sample = 0, true, nil
        for k, v in pairs(keys) do
            n = n + 1
            if type(v) ~= "table" then full = false end
            if not sample then sample = tostring(k) .. " = " .. describe(v) end
        end
        log("keyframe count " .. n .. (sample and ("; first " .. sample) or ""))
        if n > 0 and full then
            setText = "SetKeyFrames(same keyframes, true) " .. try(function() return spline:SetKeyFrames(keys, true) end)
        else
            setText = "SetKeyFrames skipped: GetKeyFrames did not return full keyframe tables"
        end
        log(setText)
    end
    summary.B = string.format("B: spline %s SaveSettings=%s LoadSettings=%s GetKeyFrames=%s SetKeyFrames=%s",
        okAttrs and type(attrs) == "table" and tostring(attrs.TOOLS_RegID) or "?",
        field_type(spline, "SaveSettings"), field_type(spline, "LoadSettings"),
        field_type(spline, "GetKeyFrames"), field_type(spline, "SetKeyFrames"))
end

-- Part C -------------------------------------------------------------------

local function part_c1(timeline)
    log("--- Part C1: add and delete a scratch track ---")
    local before = track_count(timeline)
    log("video tracks before AddTrack: " .. tostring(before))
    log("AddTrack(video): " .. try(function() return timeline:AddTrack("video") end))
    local top = track_count(timeline)
    log("video tracks after AddTrack: " .. tostring(top))
    if type(top) ~= "number" or top < 1 then
        summary.C1 = "C1: track count unreadable"
        return
    end
    log("items on new top track " .. top .. ": " .. tostring(item_count(timeline, top)))
    local delText = try(function() return timeline:DeleteTrack("video", top) end)
    log("DeleteTrack(video, " .. top .. "): " .. delText)
    local now = track_count(timeline)
    log("video tracks immediately after DeleteTrack: " .. tostring(now))
    pcall(bmd.wait, 0.5)
    local later = track_count(timeline)
    log("video tracks 0.5 s after DeleteTrack: " .. tostring(later))
    summary.C1 = string.format("C1: tracks %s->%s, DeleteTrack %s, then %s/%s",
        tostring(before), tostring(top), delText, tostring(now), tostring(later))
end

local function part_c2(timeline)
    log("--- Part C2: delete the captions on the highest caption track ---")
    local count = track_count(timeline)
    if type(count) ~= "number" then
        summary.C2 = "C2: track count unreadable"
        return
    end
    local idx, captions
    for track = count, 1, -1 do
        local found = caption_items(timeline, track)
        if #found > 0 then idx, captions = track, found break end
    end
    if not idx then
        log("no caption track left")
        summary.C2 = "C2: no caption track found"
        return
    end
    log("highest caption track " .. idx .. ": " .. tostring(item_count(timeline, idx)) .. " item(s), " ..
        #captions .. " caption(s); video tracks " .. count)
    local delClips = try(function() return timeline:DeleteClips(captions, false) end)
    log("DeleteClips(" .. #captions .. " captions, false): " .. delClips)
    local n0 = item_count(timeline, idx)
    log("#GetItemListInTrack immediately: " .. tostring(n0))
    pcall(bmd.wait, 0.3)
    local n1 = item_count(timeline, idx)
    log("#GetItemListInTrack after 0.3 s: " .. tostring(n1))
    pcall(bmd.wait, 1)
    local n2 = item_count(timeline, idx)
    log("#GetItemListInTrack after 1.3 s: " .. tostring(n2))
    local before = track_count(timeline)
    local delTrack = try(function() return timeline:DeleteTrack("video", idx) end)
    log("DeleteTrack(video, " .. idx .. "): " .. delTrack)
    local after = track_count(timeline)
    log("video tracks before/after DeleteTrack: " .. tostring(before) .. " / " .. tostring(after))
    summary.C2 = string.format("C2: track %d DeleteClips %s, items %s/%s/%s, DeleteTrack %s, tracks %s->%s",
        idx, delClips, tostring(n0), tostring(n1), tostring(n2), delTrack, tostring(before), tostring(after))
end

-- Main ---------------------------------------------------------------------

local function run()
    log("Started " .. tostring(select(2, pcall(os.date, "%Y-%m-%d %H:%M:%S"))))
    if not resolve then return "no Resolve scripting object" end
    local project = resolve:GetProjectManager():GetCurrentProject()
    if not project or project:GetName() ~= PROJECT_NAME then
        return "open the '" .. PROJECT_NAME .. "' project first (this probe only runs there)"
    end
    local timeline = project:GetCurrentTimeline()
    if not timeline then return "no timeline is open" end
    log("project " .. PROJECT_NAME .. ", timeline " .. tostring(timeline:GetName()) ..
        ", video tracks " .. tostring(track_count(timeline)))

    local first
    local count = track_count(timeline)
    if type(count) == "number" then
        for track = 1, count do
            local found = caption_items(timeline, track)
            log("video track " .. track .. ": " .. tostring(item_count(timeline, track)) .. " item(s), " ..
                #found .. " caption(s)")
            if not first and #found > 0 then first = found[1] end
        end
    end
    if not first then
        return "no CaptionCentre captions on this timeline; send captions from CaptionCentre first"
    end

    local okB, errB = pcall(part_b, first)
    if not okB then log("Part B ERROR " .. tostring(errB)); summary.B = "B: ERROR " .. tostring(errB) end
    local okC1, errC1 = pcall(part_c1, timeline)
    if not okC1 then log("Part C1 ERROR " .. tostring(errC1)); summary.C1 = "C1: ERROR " .. tostring(errC1) end
    local okC2, errC2 = pcall(part_c2, timeline)
    if not okC2 then log("Part C2 ERROR " .. tostring(errC2)); summary.C2 = "C2: ERROR " .. tostring(errC2) end
    return nil
end

local ok, err = pcall(run)
if not ok then
    log("ERROR: " .. tostring(err))
elseif err then
    log("Stopped: " .. tostring(err))
end
local line = "SUMMARY: " .. (err and ("stopped: " .. tostring(err)) or
    (summary.B .. " | " .. summary.C1 .. " | " .. summary.C2))
log(line)
write_log()
