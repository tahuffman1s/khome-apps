--[[
Tests for the Browser app's full web view on a Kindle, the part that is plain Lua
(apps/browser/kindle.lua): the messages to and from the engine, how it is started,
sizes, and where "Back" goes. The screen itself is tried on a Kindle.

    luajit tools/tests/browser_kindle.lua
--]]

local here = arg[0]:match("^(.*)/tools/tests/[^/]+$") or "."
local Kindle = dofile(here .. "/apps/browser/kindle.lua")

local count = 0
local function eq(got, want, what)
    count = count + 1
    if got ~= want then
        error(string.format("%s:\n  got:  %s\n  want: %s", what or "values differ", tostring(got), tostring(want)), 2)
    end
end

-- A server's frame: no mask.
local function served(payload, opcode, fin)
    local n = #payload
    local first = string.char((fin == false and 0 or 0x80) + (opcode or 1))
    if n < 126 then return first .. string.char(n) .. payload end
    if n < 65536 then return first .. string.char(126, math.floor(n / 256), n % 256) .. payload end
    return first .. string.char(127, 0, 0, 0, 0, math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
        math.floor(n / 256) % 256, n % 256) .. payload
end

-- What we send
local f = Kindle.frame("hello")
eq(f:byte(1), 0x81, "a whole text message")
eq(f:byte(2), 0x80 + 5, "masked, five long")
eq(f:sub(3, 6), "\0\0\0\0", "a mask of zeros")
eq(f:sub(7), "hello", "which leaves the text as it is")
local long = string.rep("x", 300)
f = Kindle.frame(long)
eq(f:byte(2), 0x80 + 126, "a longer one says so")
eq(f:byte(3) * 256 + f:byte(4), 300, "and how long")
eq(#f, 2 + 2 + 4 + 300, "all of it is there")
local huge = string.rep("y", 70000)
f = Kindle.frame(huge)
eq(f:byte(2), 0x80 + 127, "a very long one")
eq(#f, 2 + 8 + 4 + 70000, "all of it too")
eq(Kindle.frame("", 10):byte(1), 0x8A, "an answer to a ping")

-- What comes back
local op, payload, next_pos, fin = Kindle.unframe(served("hi"))
eq(op, 1, "text") eq(payload, "hi", "what it says") eq(next_pos, 5, "where the next one starts") eq(fin, true, "whole")
eq(Kindle.unframe(served("hello"):sub(1, 4)), nil, "half a frame: wait for the rest")
eq(Kindle.unframe(""), nil, "nothing yet")
eq(Kindle.unframe("\129"), nil, "one byte")
local two = served(long) .. served("b")
op, payload, next_pos = Kindle.unframe(two)
eq(payload, long, "a longer frame")
op, payload, next_pos = Kindle.unframe(two, next_pos)
eq(payload, "b", "and the one after it")
eq(next_pos, #two + 1, "to the end")
op, payload = Kindle.unframe(served(huge))
eq(#payload, 70000, "a very long frame")
op, payload, next_pos, fin = Kindle.unframe(served("par", 1, false))
eq(fin, false, "a piece of a message")
eq(Kindle.unframe(Kindle.frame("x")), false, "a masked frame isn't a server's")
eq(select(1, Kindle.unframe(served("", 9))), 9, "a ping")

-- Starting the engine
local flags = table.concat(Kindle.flags{ scale = 2.4375, user_agent = "UA 1", ad_hosts = { "ads.example", "bad host", "t.co" } }, "\n")
eq(flags:find("--force-device-scale-factor=2.44", 1, true) ~= nil, true, "the scale, to two places")
eq(flags:find("--user-agent=UA 1", 1, true) ~= nil, true, "who it says it is")
eq(flags:find("MAP ads.example ~NOTFOUND, MAP *.ads.example ~NOTFOUND, MAP t.co ~NOTFOUND", 1, true) ~= nil, true,
    "advertisers can't be found")
eq(flags:find("bad host", 1, true), nil, "a name that isn't one is left out")
eq(flags:find("--remote-debugging-address=127.0.0.1", 1, true) ~= nil, true, "the door is for this device only")
eq(flags:find("--remote-debugging-port=" .. Kindle.PORT, 1, true) ~= nil, true, "the door")
eq(table.concat(Kindle.flags{}, "\n"):find("host-resolver-rules", 1, true), nil, "no rules without advertisers")
local command = Kindle.command{ scale = 2, user_agent = "it's" }
eq(command:find("'--user-agent=it'\\''s'", 1, true) ~= nil, true, "quoted for the shell")
eq(command:find("chroot /chroot /usr/bin/chromium/bin/kindle_browser", 1, true) ~= nil, true, "inside the closed-off folder")
eq(command:find("/lib/ld-linux-armhf.so.3 --library-path /lib:/usr/lib /bin/busybox", 1, true) ~= nil, true,
    "busybox with the system's own libraries")
eq(command:find("echo $! > /var/run/khome-browser.pid", 1, true) ~= nil, true, "its process number is noted")
local script = Kindle.chrootScript()
eq(script:find("mount -o bind /$d /chroot/$d", 1, true) ~= nil, true, "folders are shown inside the closed-off one")
eq(script:find(" mnt/us", 1, true), nil, "but not the reader's storage")
eq(script:find(" var/local", 1, true), nil, "nor khome's private folder")

-- Sizes
eq(Kindle.scale(300, 1.25, 1236), 2.34, "300 dots an inch, text a quarter bigger")
eq(Kindle.scale(300, 3, 1236), 3.86, "never narrower than a phone")
eq(Kindle.scale(100, 0.5, 600), 1, "never smaller than life")
local x, y = Kindle.toPage(618, 111 + 244, 0, 111, 2.44)
eq(x, 253, "across the page") eq(y, 100, "down the page, under khome's bar")

-- Where we are
local place = Kindle.place{ currentIndex = 2, entries = {
    { id = 1, url = "about:blank", title = "" },
    { id = 2, url = "https://a.example/", title = "A" },
    { id = 3, url = "https://b.example/", title = "B" },
    { id = 4, url = "https://c.example/", title = "C" },
} }
eq(place.url, "https://b.example/", "the page") eq(place.title, "B", "its name")
eq(place.back, 2, "Back goes to A") eq(place.forward, 4, "Forward to C")
place = Kindle.place{ currentIndex = 1, entries = {
    { id = 1, url = "about:blank", title = "" }, { id = 2, url = "https://a.example/", title = "A" },
} }
eq(place.back, nil, "the empty page the engine starts on isn't somewhere to go back to")
eq(place.forward, nil, "nothing ahead")
eq(Kindle.place(nil), nil, "no answer") eq(Kindle.place{ currentIndex = 5, entries = {} }, nil, "an answer that makes no sense")

-- What goes into pages
local page = Kindle.pageScript(true)
eq(page:find("khomeSay", 1, true) ~= nil, true, "pages talk back")
eq(page:find("adsbygoogle", 1, true) ~= nil, true, "what is left of adverts is hidden")
eq(Kindle.pageScript(false):find("adsbygoogle", 1, true), nil, "unless ads aren't blocked")
local put = Kindle.putScript('"a\\"b"', true)
eq(put:sub(-13), '("a\\"b",true)', "the text and Enter are handed over")
eq(Kindle.putScript('""', false):sub(-10), '("",false)', "or only the text")

print(string.format("browser_kindle: %d checks passed", count))
