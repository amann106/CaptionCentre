-- Minimal stand-in for Resolve 21.2's sandboxed Workspace > Scripts state, for
-- driving the real bridge loop outside Resolve (see run_bridge_test.py).
-- Mirrors the sandbox: loadfile/dofile/require/io are removed after setup, and
-- file access exists only through fusion:OpenFile(path, mode) line I/O.
local real_open = io.open
io.stdout:setvbuf("no") -- so the harness sees prints even if it kills us

local prefs = {}

local function open_file(_, path, mode)
    local flag = (mode == 1 and "rb") or (mode == 3 and "ab") or "wb"
    local h = real_open(path, flag)
    if not h then
        return nil
    end
    local file = {}
    function file:ReadLine()
        return h:read("*l")
    end
    function file:WriteLine(s)
        h:write(s, "\r\n") -- Fusion on Windows writes CRLF; the app accepts both
    end
    function file:Close()
        h:close()
    end
    return file
end

-- Any Resolve object: every method returns another proxy, ids are fixed.
local function proxy(name)
    return setmetatable({}, {
        __index = function(_, key)
            if key == "GetUniqueId" then
                return function() return name .. "-id" end
            end
            if key == "GetVersionString" then
                return function() return "21.2.0.6 (mock)" end
            end
            return function() return proxy(name .. "." .. key) end
        end,
    })
end

fusion = {
    OpenFile = open_file,
    GetPrefs = function(_, key) return prefs[key] end,
    SetPrefs = function(_, key, value) prefs[key] = value end,
}
fu = fusion
resolve = proxy("resolve")
rawset(resolve, "Fusion", function() return fusion end)

bmd = {
    fileexists = function(path)
        local h = real_open(path, "rb")
        if h then h:close() return true end
        return false
    end,
    direxists = function() return false end,
    wait = function(seconds)
        local deadline = os.clock() + seconds
        while os.clock() < deadline do end
    end,
}

-- Remove what the 21.2 sandbox removed.
loadfile, dofile, require, io, package = nil, nil, nil, nil, nil
