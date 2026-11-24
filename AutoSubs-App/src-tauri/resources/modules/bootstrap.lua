-- CaptionCentre bootstrap: runs inside Resolve's sandboxed Lua state.
--
-- Resolve 21.1.2+ removed io, ffi, package, require, loadfile, dofile,
-- os.execute, fusion:SavePrefs/LoadPrefs and the bmd file helpers from the
-- state that runs Workspace > Scripts scripts. This file provides everything
-- the modules need without them:
--   * platform detection (no ffi)
--   * a `require` replacement (AutoSubs_require) that compiles modules from
--     the bundle embedded in the launcher, with load()
--   * line-based file I/O on fusion:OpenFile (CaptionCentre_io), used by the
--     mailbox bridge and the "Open from Resolve" request
--   * a base64 encoder kept for modules that still use it
--
-- The chunk returns the boot function; the launcher runs it as:
--   local boot = load(module_bundle.bootstrap, "=CaptionCentre/bootstrap")()
--   boot(module_bundle, resources_folder, app_executable, dev_mode, opts)
--
---@diagnostic disable: undefined-global

local function detect_platform()
    local jit_global = rawget(_G, "jit")
    if jit_global and jit_global.os then
        local os_name = jit_global.os
        if os_name == "Windows" or os_name == "OSX" then
            return os_name
        end
        return "Linux"
    end
    if os.getenv("WINDIR") ~= nil then
        return "Windows"
    end
    if bmd.direxists("/Applications") then
        return "OSX"
    end
    return "Linux"
end

local function fallback_mailbox_dir(platform)
    -- Only used when a launcher has no baked-in path (should not happen for
    -- launchers the app installed). os.getenv answers are ANSI on Windows,
    -- which breaks for profile names outside the system code page.
    if platform == "Windows" then
        return (os.getenv("LOCALAPPDATA") or "") .. "\\com.captioncentre.app\\resolve-bridge"
    elseif platform == "OSX" then
        return os.getenv("HOME") .. "/Library/Application Support/com.captioncentre.app/resolve-bridge"
    else
        return (os.getenv("XDG_DATA_HOME") or (os.getenv("HOME") .. "/.local/share"))
            .. "/com.captioncentre.app/resolve-bridge"
    end
end

local function fusion_object()
    local fu = rawget(_G, "fusion") or rawget(_G, "fu")
    if fu == nil then
        local r = rawget(_G, "resolve")
        if r and type(r.Fusion) == "function" then
            fu = r:Fusion()
        end
    end
    return fu
end

-- ---------------------------------------------------------------------------
-- Line-based file I/O on fusion:OpenFile (mode 1 = read, 2 = write).
-- `file:Write(string)` silently writes nothing on 21.x, so writes always go
-- through WriteLine. Every bound fusion: call is marshalled through Resolve's
-- UI event queue, so callers keep the number of lines small.
-- ---------------------------------------------------------------------------
local function new_io(fu)
    local io_api = {}

    function io_api.read_lines(path)
        local f = fu:OpenFile(path, 1)
        if not f then
            return nil, "could not open " .. tostring(path)
        end
        local lines = {}
        local ok, err = pcall(function()
            while true do
                local line = f:ReadLine()
                if line == nil then
                    break
                end
                -- Strip any line ending ReadLine leaves (LF, CR or CRLF) so
                -- callers see bare lines. No message line ends in CR or LF.
                line = line:gsub("[\r\n]+$", "")
                lines[#lines + 1] = line
            end
        end)
        pcall(function() f:Close() end)
        if not ok then
            return nil, err
        end
        return lines
    end

    function io_api.write_lines(path, lines)
        local f = fu:OpenFile(path, 2)
        if not f then
            return false, "could not open " .. tostring(path) .. " for writing"
        end
        local ok, err = pcall(function()
            for i = 1, #lines do
                f:WriteLine(lines[i])
            end
        end)
        pcall(function() f:Close() end)
        if not ok then
            return false, err
        end
        return true
    end

    return io_api
end

-- Standard-alphabet base64 with '=' padding, pure Lua (no bit ops needed).
local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function base64_encode(data)
    return ((data:gsub(".", function(x)
        local r, b = "", x:byte()
        for i = 8, 1, -1 do
            r = r .. (b % 2 ^ i - b % 2 ^ (i - 1) >= 1 and "1" or "0")
        end
        return r
    end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
        if #x < 6 then
            return ""
        end
        local c = 0
        for i = 1, 6 do
            c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0)
        end
        return B64_CHARS:sub(c + 1, c + 1)
    end) .. ({ "", "==", "=" })[#data % 3 + 1])
end

-- Resident-bridge handshake. Each Scripts-menu run launches a bridge loop, and
-- a loop from an earlier run may still be alive; these in-memory prefs keys
-- (GetPrefs/SetPrefs still exist — only saving prefs to disk was removed)
-- coordinate so only one loop ever runs:
--   Probe/ProbeAck: liveness check. A launch writes a unique token to Probe;
--         the loop echoes it into ProbeAck (~2x/sec). The loop keeps NO
--         continuous prefs writes on purpose: every bound fusion: call is
--         marshalled through Resolve's UI event queue, and a queued prefs
--         event landing during Resolve's shutdown teardown crashes the app.
--   Owner: unique token of the launch that claimed the bridge, decided
--          last-writer-wins after a settle window. A running loop also
--          exits when it sees a foreign Owner.
--   Stop: unique token set by a manual launch to ask running loops to exit.
--         A loop exits only when the value differs from what it read at
--         startup, so a Stop aimed at a predecessor never kills the fresh loop.
local PREFS = "Global.CaptionCentreBridge."

local function bridge_alive(fu)
    if not fu or type(fu.GetPrefs) ~= "function" then
        return false
    end
    -- The loop echoes the token into ProbeAck on its next prefs check
    -- (~0.5 s), so 30 x 50 ms covers it with margin.
    local token = tostring(os.time()) .. " " .. tostring({})
    pcall(fu.SetPrefs, fu, PREFS .. "Probe", token)
    for _ = 1, 30 do
        bmd.wait(0.05)
        local ack_ok, ack = pcall(fu.GetPrefs, fu, PREFS .. "ProbeAck")
        if ack_ok and ack == token then
            return true
        end
    end
    return false
end

-- Last-writer-wins claim: publish a unique owner token, wait out a settle
-- window so a launch racing us can overwrite it, then read back. The loser
-- sees someone else's token and leaves the bridge alone.
local function claim_bridge(fu)
    local token = tostring(os.time()) .. " " .. tostring({})
    pcall(fu.SetPrefs, fu, PREFS .. "Owner", token)
    bmd.wait(0.3)
    local ok, owner = pcall(fu.GetPrefs, fu, PREFS .. "Owner")
    if ok and owner == token then
        _G.AUTOSUBS_OWNER = token
        return true
    end
    return false
end

local function join(dir, name)
    return dir .. _G.AUTOSUBS_SEP .. name
end

local function boot(bundle, resources_folder, app_executable, dev_mode, opts)
    opts = opts or {}
    local platform = detect_platform()
    _G.AUTOSUBS_PLATFORM = platform
    _G.AUTOSUBS_SEP = (platform == "Windows") and "\\" or "/"
    _G.AUTOSUBS_MAILBOX = opts.mailbox_dir or fallback_mailbox_dir(platform)
    _G.AutoSubs_base64 = base64_encode

    local fu = fusion_object()
    if not fu or type(fu.OpenFile) ~= "function" then
        error("this version of DaVinci Resolve does not provide fusion:OpenFile, "
            .. "which CaptionCentre needs to talk to the app")
    end
    _G.CaptionCentre_io = new_io(fu)

    -- Module loader mirroring `require`: compiles modules from the bundle the
    -- launcher carries, caches results in AutoSubs_loaded (`true` for modules
    -- that return nothing). The bundle is global so ReloadServer can swap it.
    _G.CaptionCentre_bundle = bundle
    _G.AutoSubs_loaded = {}
    function _G.AutoSubs_require(name)
        local loaded = _G.AutoSubs_loaded
        if loaded[name] ~= nil then
            return loaded[name]
        end
        local source = _G.CaptionCentre_bundle[name]
        if type(source) ~= "string" then
            error("CaptionCentre module '" .. tostring(name) .. "' is missing from the launcher", 2)
        end
        local chunk, load_err = load(source, "=CaptionCentre/" .. name)
        if not chunk then
            error("CaptionCentre module '" .. name .. "' failed to compile: " .. tostring(load_err), 2)
        end
        local result = chunk()
        if result == nil then
            result = true
        end
        loaded[name] = result
        return result
    end

    if opts.open_app then
        -- Open from Resolve: this state can't launch programs, so ask the
        -- app's login-item watcher (resolve_launcher.rs) to do it by writing
        -- a request file it polls. Done first so the app opens while the
        -- takeover below waits.
        local unique = tostring({}):gsub("^table: ", "")
        local request = "CCLAUNCH 1 " .. tostring(os.time()) .. " " .. unique
        local ok, err = _G.CaptionCentre_io.write_lines(
            join(_G.AUTOSUBS_MAILBOX, "launch-request.txt"), { request, "CCEND" })
        if not ok then
            print("[CaptionCentre] Could not ask the app to open: " .. tostring(err))
        end
    end

    local mode = opts.mode or "manual"
    local can_signal = type(fu.SetPrefs) == "function" and type(fu.GetPrefs) == "function"
    if mode == "manual" and can_signal then
        -- Takeover: ask any running loop to exit, then start fresh. Stop is
        -- set unconditionally — a loop busy inside a Resolve call must still
        -- see the request when it resumes. Our new loop reads Stop as its
        -- startup snapshot and ignores it. The wait only happens when a loop
        -- looks alive.
        pcall(fu.SetPrefs, fu, PREFS .. "Stop", tostring(os.time()) .. " " .. tostring({}))
        if bridge_alive(fu) then
            local deadline = os.time() + 4
            while os.time() < deadline do
                bmd.wait(0.1)
                local stop = fu:GetPrefs(PREFS .. "Stop")
                if stop == "" or stop == nil then
                    break
                end
            end
        end
        if not claim_bridge(fu) then
            return -- a racing launch claimed the bridge first
        end
    end

    print("[CaptionCentre] Bridge starting (mailbox: " .. tostring(_G.AUTOSUBS_MAILBOX) .. ")")
    local core = _G.AutoSubs_require("autosubs_core")
    core:Init(app_executable, resources_folder, dev_mode)
end

return boot
