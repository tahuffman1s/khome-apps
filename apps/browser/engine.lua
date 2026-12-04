--[[
The full web view, on a PocketBook.

A PocketBook's firmware has a real web engine in it (Qt WebEngine: pictures, scripts,
styles). web/host.lua starts that engine with a screen of our own (web/Browser.qml), as
a program beside the reader, so none of the firmware's own browser is seen. This file
is the reader's side of it:

  Engine.available()      is the engine on this device?
  Engine.start(o)         write what the web view needs to know, and start it
  Engine.events(dir, seen)  what it did since: pages opened, bookmarks, text size

The two talk through files in one folder: config.json and flags.txt go in, events.txt
(a line of JSON for each thing that happened) comes back.

Nothing a website gives the web view to keep (sign-ins, cookies) is written to storage:
its profile is kept in memory only and is gone when it closes.
--]]

local Engine = {}

local ENGINE_FILES = {
    "/ebrmain/lib/libQt5WebEngine.so.5",
    "/ebrmain/lib/qtplugins/platforms/libqpocketbook2.so",
    "/ebrmain/bin/openbook",
}

local function exists(path)
    local f = io.open(path, "r")
    if f then f:close() end
    return f ~= nil
end

--- Is the web engine here? `dir`: the app's folder.
function Engine.available(dir)
    local ok, Device = pcall(require, "device")
    if not ok or not Device:isPocketBook() then return false end
    for _i, path in ipairs(ENGINE_FILES) do
        if not exists(path) then return false end
    end
    return exists(dir .. "/web/host.lua") and exists("./luajit")
end

-- ----------------------------------------------------------------------------
-- JSON out (what goes in is plain: text, numbers, yes/no, lists and tables of them)

local ESCAPES = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function quote(text)
    return '"' .. text:gsub('[%c"\\]', function(c)
        return ESCAPES[c] or string.format("\\u%04x", c:byte())
    end) .. '"'
end

local function encode(value)
    local kind = type(value)
    if kind == "string" then
        return quote(value)
    elseif kind == "number" then
        if value ~= value or value == math.huge or value == -math.huge then return "0" end
        return value == math.floor(value) and string.format("%d", value) or string.format("%.4f", value)
    elseif kind == "boolean" then
        return value and "true" or "false"
    elseif kind == "table" then
        local parts = {}
        if #value > 0 or value.__list then
            for i, v in ipairs(value) do parts[i] = encode(v) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local keys = {}
        for k in pairs(value) do
            if type(k) == "string" then keys[#keys + 1] = k end
        end
        table.sort(keys)
        for _i, k in ipairs(keys) do parts[#parts + 1] = quote(k) .. ":" .. encode(value[k]) end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end
Engine.encode = encode

--- A list, even when empty (an empty Lua table would be written as {}).
function Engine.list(t)
    t.__list = true
    return t
end

-- ----------------------------------------------------------------------------
-- The keyboard

local function char(entry)
    if type(entry) == "table" then entry = entry[1] end
    return type(entry) == "string" and entry or ""
end

--[[
KOReader's keyboard layout (frontend/ui/data/keyboardlayouts/*) as the web view draws
it: rows of { w = width in keys, role = "", c = { shifted, plain, symbol shifted,
symbol } }, with role "shift", "sym", "back", "space" or "enter" for the keys that
aren't letters. Keys that have no use there (other alphabets, moving the cursor) are
left out. nil when the layout isn't one this can read.
--]]
function Engine.keyboard(layout)
    if type(layout) ~= "table" or type(layout.keys) ~= "table" then return nil end
    local shift, sym = layout.shiftmode_keys or {}, layout.symbolmode_keys or {}
    local other, umlaut = layout.utf8mode_keys or {}, layout.umlautmode_keys or {}
    local rows, letters, has = Engine.list({}), 0, {}
    for _r, keys in ipairs(layout.keys) do
        local row = Engine.list({})
        for _k, key in ipairs(keys) do
            local label = key.label
            local out = { w = tonumber(key.width) or 1, role = "", c = Engine.list({}) }
            local plain = char(key[2])
            if label and shift[label] then
                out.role = "shift"
            elseif label and sym[label] then
                out.role = "sym"
            elseif label and (other[label] or umlaut[label] or label == "←" or label == "→") then
                out = nil
            elseif plain == "\n" then
                out.role = "enter"
            elseif plain == " " then
                out.role = "space"
            elseif label and plain == "" then
                out.role = "back"
            else
                for i = 1, 4 do out.c[i] = char(key[i]) end
                if plain ~= "" then letters = letters + 1 end
            end
            if out then
                if out.role ~= "" then
                    if has[out.role] then out = nil else has[out.role] = true end
                end
            end
            if out then row[#row + 1] = out end
        end
        if #row > 0 then
            -- The space bar takes up the room of the keys that were left out.
            local width, most, space = 0, 0, nil
            for _i, k in ipairs(row) do
                width = width + k.w
                if k.role == "space" then space = k end
            end
            for _i, k in ipairs(keys) do most = most + (tonumber(k.width) or 1) end
            if space and most > width then space.w = space.w + most - width end
            rows[#rows + 1] = row
        end
    end
    -- A keyboard without these can't be typed on: the web view then uses its own.
    if letters < 20 or not (has.back and has.enter and has.space) then return nil end
    return rows
end

--- The reader's own keyboard layout, or nil.
function Engine.readerKeyboard()
    local ok, rows = pcall(function()
        local lang = G_reader_settings:readSetting("keyboard_layout") or "en"
        local VirtualKeyboard = require("ui/widget/virtualkeyboard")
        local name = VirtualKeyboard.lang_to_keyboard_layout[lang] or "en_keyboard"
        return Engine.keyboard(require("ui/data/keyboardlayouts/" .. name))
    end)
    return ok and rows or nil
end

-- ----------------------------------------------------------------------------
-- Starting it

--- The engine's switches, one a line. `hosts`: advertising companies' websites, which
--- are made impossible to find, so nothing of theirs is fetched at all.
function Engine.flags(hosts)
    local lines = { "--disable-smooth-scrolling", "--enable-viewport" }
    local rules = {}
    for _i, host in ipairs(hosts or {}) do
        if host:match("^[%w%.%-]+$") then
            rules[#rules + 1] = "MAP " .. host .. " ~NOTFOUND"
            rules[#rules + 1] = "MAP *." .. host .. " ~NOTFOUND"
        end
    end
    if #rules > 0 then lines[#lines + 1] = "--host-resolver-rules=" .. table.concat(rules, ", ") end
    return table.concat(lines, "\n") .. "\n"
end

local function shellQuote(text)
    return "'" .. text:gsub("'", "'\\''") .. "'"
end

--- The little program the firmware is asked to run.
function Engine.launcher(reader_dir, app_dir, work_dir)
    return table.concat({
        "#!/bin/sh",
        "# Made by khome's Browser app each time it opens a page. Changes here are lost.",
        "export HOME=/tmp/khome-browser",
        'mkdir -p "$HOME"',
        "cd " .. shellQuote(reader_dir) .. " || exit 1",
        "exec ./luajit " .. shellQuote(app_dir .. "/web/host.lua") .. " " .. shellQuote(app_dir .. "/web") .. " "
            .. shellQuote(work_dir .. "/config.json") .. " " .. shellQuote(work_dir .. "/flags.txt")
            .. " > " .. shellQuote(work_dir .. "/log.txt") .. " 2>&1",
        "",
    }, "\n")
end

--- A path from the root. The reader's own paths start at its folder ("./khome-apps/…"
--- on a PocketBook); the firmware, which is asked to start the web view, and the web
--- view, which reads its settings by address, are somewhere else and can't follow those.
function Engine.absolute(path, base)
    if path:sub(1, 1) == "/" then return path end
    path = path:gsub("^%./", "")
    if path == "." or path == "" then return base end
    return (base:gsub("/+$", "")) .. "/" .. path
end

local function write(path, text)
    local f = io.open(path, "w")
    if not f then return false end
    local ok = f:write(text)
    f:close()
    return ok ~= nil
end

--[[
Start the web view. o: app_dir, work_dir, reader_dir, config (see web/Browser.qml),
ad_hosts. Returns true, or nil and what went wrong ("storage", "start").
--]]
function Engine.start(o)
    local lfs = require("libs/libkoreader-lfs")
    o.reader_dir = Engine.absolute(o.reader_dir, lfs.currentdir())
    o.work_dir = Engine.absolute(o.work_dir, o.reader_dir)
    o.app_dir = Engine.absolute(o.app_dir, o.reader_dir)
    if lfs.attributes(o.work_dir, "mode") ~= "directory" then lfs.mkdir(o.work_dir) end
    local app = o.work_dir .. "/view.app"
    o.config.events = o.work_dir .. "/events.txt"
    os.remove(o.config.events)
    if not (write(o.work_dir .. "/config.json", encode(o.config))
            and write(o.work_dir .. "/flags.txt", Engine.flags(o.ad_hosts))
            and write(app, Engine.launcher(o.reader_dir, o.app_dir, o.work_dir))) then
        return nil, "storage"
    end
    -- As the reader itself opens a link in the firmware's browser: the firmware starts
    -- the program as a task of its own, in front.
    local ok = pcall(function()
        local ffi = require("ffi")
        require("ffi/inkview_h")
        ffi.load("inkview").OpenBook(app, "", 0)
    end)
    if not ok then
        ok = os.execute("/ebrmain/bin/openbook " .. shellQuote(app) .. " >/dev/null 2>&1 &") == 0
    end
    if not ok then return nil, "start" end
    return true
end

--[[
What the web view has done that hasn't been seen yet. `seen`: { sid, seq } from the
last call (or nil). Returns the new events, oldest first, and the new `seen`.
`decode`: turns a line of JSON into a table (the reader's own, when left out).
--]]
function Engine.events(work_dir, seen, decode)
    if not decode then
        local ok, json = pcall(require, "rapidjson")
        if not ok then return {}, seen end
        decode = json.decode
    end
    local f = io.open(work_dir .. "/events.txt", "r")
    if not f then return {}, seen end
    local list = {}
    for line in f:lines() do
        if #line > 1 and #line < 8192 then
            local ok, ev = pcall(decode, line)
            if ok and type(ev) == "table" and type(ev.t) == "string" and type(ev.seq) == "number" then
                local sid = tostring(ev.sid or "")
                if not seen or seen.sid ~= sid then seen = { sid = sid, seq = 0 } end
                if ev.seq > seen.seq then
                    seen = { sid = sid, seq = ev.seq }
                    list[#list + 1] = ev
                end
            end
        end
    end
    f:close()
    return list, seen
end

return Engine
