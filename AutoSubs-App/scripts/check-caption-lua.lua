-- Run by caption-drb.mjs (checkCaptionLua) under LuaJIT:
--   luajit check-caption-lua.lua <tools.txt>
-- <tools.txt> holds a Fusion tools table, "{ Name = Type { ... }, ... }", as
-- a comp stores it. The file is parsed as real Lua (what Fusion does when it
-- loads the comp), then every script string is compiled. Output, one per line:
--   PARSE <error>          the tools text is not valid Lua
--   TOOL <name> <type>     a top-level tool (<macro>/<name> inside a macro)
--   SCRIPT <path>          a script string that compiles
--   BAD <path> <error>     a script string that does not compile

local path = arg[1]
local f = assert(io.open(path, "rb"))
local text = f:read("*a")
f:close()
text = text:gsub("%z+%s*$", "")

local chunk, err = loadstring("return " .. text, "=tools")
if not chunk then
	print("PARSE " .. tostring(err):gsub("\n", " "))
	return
end

-- Any global called with a table (Fusion's `Type { ... }` constructors) tags
-- the table with its type; `ordered()` returns such a constructor.
local function constructor(name)
	return function(t)
		if t == nil then return constructor(name) end
		if type(t) == "table" then rawset(t, "__type", name) end
		return t
	end
end
setfenv(chunk, setmetatable({}, { __index = function(_, name) return constructor(name) end }))
local ok, tools = pcall(chunk)
if not ok or type(tools) ~= "table" then
	print("PARSE " .. tostring(ok and "tools text is not a table" or tools):gsub("\n", " "))
	return
end

local names = {}
for name in pairs(tools) do if name ~= "__type" then names[#names + 1] = tostring(name) end end
table.sort(names)
-- Top-level tools, and the tools inside a macro or group as <group>/<name>.
local function listTools(list, prefix)
	local keys = {}
	for name in pairs(list) do if name ~= "__type" then keys[#keys + 1] = tostring(name) end end
	table.sort(keys)
	for _, name in ipairs(keys) do
		local t = list[name]
		print("TOOL " .. prefix .. name .. " " .. tostring(type(t) == "table" and t.__type or "?"))
		if type(t) == "table" and type(t.Tools) == "table" then listTools(t.Tools, prefix .. name .. "/") end
	end
end
listTools(tools, "")

-- Script strings: every multi-line string under a CustomData table, and every
-- string under a key that names an execute hook (INPS_ExecuteOnChange,
-- BTNCS_Execute, ...).
local function visit(value, where, inCustomData, key)
	if type(value) == "table" then
		local keys = {}
		for k in pairs(value) do keys[#keys + 1] = k end
		table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
		for _, k in ipairs(keys) do
			visit(value[k], where .. "." .. tostring(k), inCustomData or k == "CustomData", tostring(k))
		end
	elseif type(value) == "string" then
		local isScript = (inCustomData and value:find("\n", 1, true)) or key:find("Execute", 1, true)
		if isScript then
			local fn, e = loadstring(value, "=" .. where)
			if fn then print("SCRIPT " .. where)
			else print("BAD " .. where .. " " .. tostring(e):gsub("\n", " ")) end
		end
	end
end
for _, name in ipairs(names) do visit(tools[name], name, false, name) end
