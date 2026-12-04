--[[
Tests for the Browser app's full web view, the part that is plain Lua
(apps/browser/engine.lua): the keyboard, the engine's switches, what it reports back.

    luajit tools/tests/browser_engine.lua
--]]

local here = arg[0]:match("^(.*)/tools/tests/[^/]+$") or "."
local Engine = dofile(here .. "/apps/browser/engine.lua")

local count = 0
local function eq(got, want, what)
    count = count + 1
    if got ~= want then
        error(string.format("%s:\n  got:  %s\n  want: %s", what or "values differ", tostring(got), tostring(want)), 2)
    end
end

-- JSON
eq(Engine.encode({ b = 1, a = "x\"y\n", c = true, d = 1.5 }), '{"a":"x\\"y\\n","b":1,"c":true,"d":1.5000}', "a table")
eq(Engine.encode({ "a", { w = 1 } }), '["a",{"w":1}]', "a list")
eq(Engine.encode(Engine.list({})), "[]", "an empty list stays a list")
eq(Engine.encode({ t = "\1" }), '{"t":"\\u0001"}', "control characters")

-- A keyboard in the shape of KOReader's (shift, plain, symbol shift, symbol; popups
-- are tables whose first entry is the character).
local function letters(text)
    local row = {}
    for ch in text:gmatch(".") do row[#row + 1] = { ch:upper(), ch, "#", { "@", north = "x" } } end
    return row
end
local third = letters("zxcvbnm")
table.insert(third, 1, { label = "SH", width = 1.5 })
table.insert(third, { label = "BS", width = 1.5 })
local layout = {
    shiftmode_keys = { SH = true }, symbolmode_keys = { SY = true }, utf8mode_keys = { GL = true },
    keys = {
        letters("qwertyuiop"), letters("asdfghjkl"), third,
        { { label = "SY", width = 1.5 }, { label = "GL" }, { label = "_", " ", " ", " ", " ", width = 3.0 },
          { label = "←" }, { label = "→" }, { label = "EN", "\n", "\n", "\n", "\n", width = 1.5 } },
    },
}
local rows = assert(Engine.keyboard(layout), "the keyboard should be read")
eq(#rows, 4, "four rows")
eq(#rows[1], 10, "ten keys in the first")
eq(rows[1][1].c[1] .. rows[1][1].c[2] .. rows[1][1].c[3] .. rows[1][1].c[4], "Qq#@", "a key's four faces")
eq(rows[3][1].role, "shift", "shift")
eq(rows[3][1].w, 1.5, "its width")
eq(rows[3][#rows[3]].role, "back", "rubbing out")
eq(#rows[4], 3, "the globe and the arrows are left out")
eq(rows[4][1].role, "sym", "symbols")
eq(rows[4][2].role, "space", "space")
eq(rows[4][2].w, 6, "the space bar takes the room of the keys left out")
eq(rows[4][3].role, "enter", "enter")
eq(Engine.keyboard({ keys = { letters("abc") } }), nil, "a keyboard with no enter key isn't used")
eq(Engine.keyboard(nil), nil, "nothing in, nothing out")
assert(Engine.encode(rows):find('"role":"space"', 1, true), "and it can be written out")

-- The engine's switches
local flags = Engine.flags({ "ads.example", "bad host", "x.net" })
assert(flags:find("\n--host-resolver-rules=MAP ads.example ~NOTFOUND, MAP *.ads.example ~NOTFOUND, MAP x.net ~NOTFOUND, MAP *.x.net ~NOTFOUND\n", 1, true),
    "ad hosts can't be found: " .. flags)
count = count + 1
assert(not Engine.flags(nil):find("resolver", 1, true), "no rules when ads aren't blocked")
count = count + 1
local launcher = Engine.launcher("/r", "/apps/it's", "/w")
assert(launcher:find("'/apps/it'\\''s/web/host.lua'", 1, true), "paths are quoted: " .. launcher)
count = count + 1

-- The firmware and the web view can't follow a path that starts at the reader's folder
-- (on a PocketBook the web view never opened: "./khome-browser/view.app" wasn't found,
-- and "file://./khome-browser/config.json" isn't an address).
eq(Engine.absolute("./khome-browser", "/mnt/ext1/applications/koreader"), "/mnt/ext1/applications/koreader/khome-browser", "from the reader's folder")
eq(Engine.absolute("khome-apps/browser", "/r/"), "/r/khome-apps/browser", "without the dot")
eq(Engine.absolute(".", "/r"), "/r", "the folder itself")
eq(Engine.absolute("/tmp/w", "/r"), "/tmp/w", "a whole path is left alone")

-- What the web view reports
local dir = os.tmpname()
os.remove(dir)
os.execute("mkdir -p '" .. dir .. "'")
local function put(text)
    local f = assert(io.open(dir .. "/events.txt", "w"))
    f:write(text)
    f:close()
end
-- A stand-in for the reader's JSON reader: enough for these lines.
local function decode(line)
    local ev = {}
    for k, v in line:gmatch('"(%w+)":("?[^,}"]*"?)') do
        ev[k] = v:match('^"(.*)"$') or tonumber(v)
    end
    return ev
end
put('{"t":"visit","url":"https://a.example/","seq":1,"sid":"s1"}\n{"t":"zoom","zoom":1.5,"seq":2,"sid":"s1"}\n')
local list, seen = Engine.events(dir, nil, decode)
eq(#list, 2, "two things happened")
eq(list[1].url, "https://a.example/", "the first")
eq(seen.seq, 2, "how far it was read")
put('{"t":"visit","url":"https://a.example/","seq":1,"sid":"s1"}\n{"t":"zoom","zoom":1.5,"seq":2,"sid":"s1"}\n'
    .. '{"t":"closed","seq":3,"sid":"s1"}\nrubbish\n')
list, seen = Engine.events(dir, seen, decode)
eq(#list, 1, "only what is new")
eq(list[1].t, "closed", "the new one")
list = Engine.events(dir, seen, decode)
eq(#list, 0, "nothing twice")
put('{"t":"visit","url":"https://b.example/","seq":1,"sid":"s2"}\n')
list, seen = Engine.events(dir, seen, decode)
eq(#list, 1, "another time the browser was opened starts again from one")
eq(seen.sid, "s2", "and is remembered")
os.remove(dir .. "/events.txt")
eq(#Engine.events(dir, seen, decode), 0, "no file, nothing happened")
os.remove(dir)

print(string.format("browser_engine: %d checks passed", count))
