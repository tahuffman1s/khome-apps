--[[
The full web view, on a Kindle.

Newer Kindles (firmware 5.16.4 and later) have a real web engine in them: Chromium,
which Amazon's own browser is built on. It can be started by itself, without the
Kindle's interface, and it does what it is told over a local connection (Chrome's
"DevTools protocol", on 127.0.0.1 only). So khome stays on screen and keeps the
interface: the same bars as on a PocketBook (Back, the page's name, More; Previous and
Next underneath), drawn by khome, with the engine's window between them.

  Kindle.available(dir)   is the engine on this device?
  Kindle.open(o)          show a page (see the function for what `o` holds)

How the parts fit:

  * The engine is the firmware's /usr/bin/chromium/bin/kindle_browser, started inside
    the same closed-off folder (/chroot) Amazon's browser runs it in. Its profile is in
    memory (/var/run) and is deleted when the browser closes: nothing a website gives
    it to keep (sign-ins, cookies) outlives that.
  * web/kindle_x.lua puts the engine's window between the bars, and takes it off the
    screen whenever something of khome's is in front (a menu, the keyboard).
  * Touches don't reach the engine by themselves while khome runs, and that suits us:
    khome passes on a tap as a tap, and turns a swipe into "the next screenful", which
    is how an e-ink screen wants to be scrolled.
  * Typing happens in khome's own keyboard: a tap on a box of the page opens it, and
    what was typed is put into the box.

The top half of this file is plain Lua (tools/tests/browser_kindle.lua tests it); the
screen itself is made in Kindle.open, where KOReader's modules are at hand.
--]]

local Kindle = {}

local BROWSER = "/usr/bin/chromium/bin/kindle_browser"
local CHROOT = "/chroot"
local LOADER = "/lib/ld-linux-armhf.so.3"
local BUSYBOX = "/bin/busybox"
local PROFILE = "/var/run/khome-browser"      -- tmpfs, and the same folder inside /chroot
local PID_FILE = "/var/run/khome-browser.pid"
local LOG_FILE = "/var/tmp/khome-browser.log"
local PORT = 9247

Kindle.PORT = PORT

local floor = math.floor

local function exists(path)
    local f = io.open(path, "r")
    if f then f:close() end
    return f ~= nil
end

local function shellQuote(text)
    return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

-- Did a shell command work? (os.execute answers differently from one Lua to the next.)
local function run(command)
    local result = os.execute(command)
    return result == 0 or result == true
end

-- ----------------------------------------------------------------------------
-- WebSocket frames (the protocol's messages travel in these)

--- One message from us, as it goes over the wire. A client must "mask" what it sends;
--- a mask of zeros is allowed and leaves the text as it is.
function Kindle.frame(payload, opcode)
    local n = #payload
    local first = string.char(0x80 + (opcode or 1))
    local length
    if n < 126 then
        length = string.char(0x80 + n)
    elseif n < 65536 then
        length = string.char(0x80 + 126, floor(n / 256), n % 256)
    else
        length = string.char(0x80 + 127, 0, 0, 0, 0,
            floor(n / 16777216) % 256, floor(n / 65536) % 256, floor(n / 256) % 256, n % 256)
    end
    return first .. length .. "\0\0\0\0" .. payload
end

--- The frame that starts at `pos` in `buf`: its kind, what it holds, where the next
--- one starts, and whether it ends a message. nil while it hasn't all arrived;
--- false for something this can't read (a masked frame: a server never sends one).
function Kindle.unframe(buf, pos)
    pos = pos or 1
    if #buf < pos + 1 then return nil end
    local b1, b2 = buf:byte(pos, pos + 1)
    if b2 >= 128 then return false end
    local n = b2
    local at = pos + 2
    if n == 126 then
        if #buf < at + 1 then return nil end
        local h, l = buf:byte(at, at + 1)
        n = h * 256 + l
        at = at + 2
    elseif n == 127 then
        if #buf < at + 7 then return nil end
        n = 0
        for i = 0, 7 do n = n * 256 + buf:byte(at + i) end
        at = at + 8
    end
    if #buf < at + n - 1 then return nil end
    return b1 % 16, buf:sub(at, at + n - 1), at + n, b1 >= 128
end

-- ----------------------------------------------------------------------------
-- Starting the engine

--- The engine's switches. o: scale (dots of the screen to one of the page's),
--- user_agent, ad_hosts (their websites are made impossible to find, so nothing of
--- theirs is fetched), port.
function Kindle.flags(o)
    local flags = {
        -- As Amazon's own browser starts it: one process, no graphics chip, small caches.
        "--no-zygote", "--no-sandbox", "--single-process", "--skia-resource-cache-limit-mb=64",
        "--disable-gpu", "--in-process-gpu", "--disable-gpu-sandbox", "--disable-gpu-compositing",
        "--force-device-scale-factor=" .. string.format("%.2f", o.scale or 2), "--js-flags=jitless",
        "--force-gpu-mem-available-mb=40", "--enable-low-end-device-mode", "--enable-low-res-tiling",
        "--disable-site-isolation-trials", "--enable-grayscale-mode",
        -- Ours: no bar of its own, nothing gliding, and a door for khome only.
        "--content-shell-hide-toolbar", "--disable-smooth-scrolling",
        "--remote-debugging-address=127.0.0.1",
        "--remote-debugging-port=" .. tostring(o.port or PORT),
    }
    if o.user_agent and o.user_agent ~= "" then
        flags[#flags + 1] = "--user-agent=" .. o.user_agent
    end
    local rules = {}
    for _i, host in ipairs(o.ad_hosts or {}) do
        if host:match("^[%w%.%-]+$") then
            rules[#rules + 1] = "MAP " .. host .. " ~NOTFOUND"
            rules[#rules + 1] = "MAP *." .. host .. " ~NOTFOUND"
        end
    end
    if #rules > 0 then flags[#flags + 1] = "--host-resolver-rules=" .. table.concat(rules, ", ") end
    return flags
end

--[[
The shell command that starts the engine and notes its process number.

The engine brings its own C library, which the Kindle's own programs can't load: so
the path to it is only in the air for the engine itself. busybox (which does the
chroot) is started through the system's loader with the system's libraries named
outright, and passes the path on untouched.
--]]
function Kindle.command(o)
    local parts = {}
    for _i, flag in ipairs(Kindle.flags(o)) do parts[#parts + 1] = shellQuote(flag) end
    return table.concat({
        "rm -rf " .. PROFILE .. "; mkdir -p " .. PROFILE .. "; cd /;",
        "DISPLAY=:0 HOME=" .. PROFILE .. " XDG_CONFIG_HOME=" .. PROFILE,
        "LD_LIBRARY_PATH=/usr/bin/chromium/lib:/usr/bin/chromium/usr/lib:/usr/lib/",
        LOADER .. " --library-path /lib:/usr/lib " .. BUSYBOX .. " chroot " .. CHROOT,
        BROWSER, table.concat(parts, " "), "about:blank",
        "> " .. LOG_FILE .. " 2>&1 < /dev/null &",
        "echo $! > " .. PID_FILE,
    }, " ")
end

--- How many dots of the screen make one of the page's, for a screen of `dpi` dots an
--- inch and `width` dots across, with the text at `zoom` times its usual size: never
--- so many that the page is narrower than a phone's (its layout would break). The
--- engine only takes this when it starts.
function Kindle.scale(dpi, zoom, width)
    local scale = math.max(1, math.min(dpi / 160 * zoom, width / 320))
    return floor(scale * 100 + 0.5) / 100
end

--- What to tell the engine a touch at (x, y) on the screen is, for a window at
--- (wx, wy) shown at `scale`.
function Kindle.toPage(x, y, wx, wy, scale)
    return floor((x - wx) / scale + 0.5), floor((y - wy) / scale + 0.5)
end

--- Where in the list of pages gone through we are, from the engine's answer
--- (Page.getNavigationHistory). The empty page the engine starts on doesn't count.
function Kindle.place(history)
    local entries = type(history) == "table" and history.entries or nil
    local index = type(history) == "table" and tonumber(history.currentIndex) or nil
    if type(entries) ~= "table" or not index then return nil end
    local function real(e)
        return type(e) == "table" and type(e.url) == "string" and e.url ~= "" and e.url ~= "about:blank"
    end
    local now = entries[index + 1]
    if type(now) ~= "table" then return nil end
    local back, forward = entries[index], entries[index + 2]
    return {
        url = type(now.url) == "string" and now.url or "",
        title = type(now.title) == "string" and now.title or "",
        back = real(back) and back.id or nil,
        forward = real(forward) and forward.id or nil,
    }
end

-- ----------------------------------------------------------------------------
-- What is put into every page

-- Catches a tap on a box (so khome's keyboard can be shown for it), links that want a
-- window of their own (they get this one) and links to files; stops things moving,
-- which smears on e-ink; and hides what is left of adverts whose servers can't be
-- reached. It talks back through khomeSay, a function the engine hands the page.
function Kindle.pageScript(block_ads)
    return [[(function(){if(window.__khome)return;window.__khome=true;
function say(o){try{if(window.khomeSay)window.khomeSay(JSON.stringify(o))}catch(x){}}
function ok(e){if(!e||!e.tagName||e.disabled||e.readOnly)return false;
if(e.tagName==='TEXTAREA')return true;
return e.tagName==='INPUT'&&/^(text|search|email|url|tel|password|number)$/.test((e.getAttribute('type')||'text').toLowerCase())}
function open(e){window.__khEl=e;say({open:true,value:e.value,secret:e.type==='password',
lines:e.tagName==='TEXTAREA',hint:e.getAttribute('placeholder')||e.getAttribute('aria-label')||''})}
function down(ev){var e=ev.target;if(ok(e)){ev.preventDefault();ev.stopPropagation();if(window.__khEl!==e)open(e)}
else if(window.__khEl){window.__khEl=null}}
['touchstart','mousedown'].forEach(function(n){window.addEventListener(n,down,{capture:true,passive:false})});
window.addEventListener('focusin',function(ev){var e=ev.target;if(ok(e)){e.blur();if(window.__khEl!==e)open(e)}},true);
var FILES=/\.(epub|kepub|mobi|azw3?|kfx|fb2|fb2\.zip|pdf|djvu|cbz|cbr|cb7|zip|rar|7z|gz|tgz|rtf|docx?|odt|txt\.zip|apk|bin|exe|iso|mp3|m4a|m4b|ogg|flac|mp4|mkv|avi)$/i;
window.addEventListener('click',function(ev){var a=ev.target&&ev.target.closest?ev.target.closest('a[href]'):null;if(!a)return;
if(a.target&&a.target!=='_self'&&a.target!=='_top'&&a.target!=='_parent')a.removeAttribute('target');
var h=a.href||'';if(!/^https?:/i.test(h))return;
var p=h.split('#')[0].split('?')[0];
if(a.hasAttribute('download')||FILES.test(p)){ev.preventDefault();ev.stopPropagation();say({file:h})}},true);
try{window.open=function(u){if(u)location.href=u;return window}}catch(x){}
function style(){var s=document.createElement('style');
s.textContent='*,*::before,*::after{animation:none!important;transition:none!important;scroll-behavior:auto!important}'+
']] .. (block_ads and ([[ins.adsbygoogle,iframe[src*="doubleclick"],iframe[src*="googlesyndication"],iframe[id^="google_ads"],]]
        .. [[[id^="div-gpt-ad"],[id^="taboola-"],[class*="taboola"],[class*="outbrain"],[data-ad-slot],[data-ad-unit],]]
        .. [[.ad-container,.ad-slot,.ad-banner,.ad-unit,.ad-wrapper,.adsbox,.advertisement,.sponsored-content]]
        .. [[{display:none!important}]]) or "") .. [[';
(document.head||document.documentElement).appendChild(s)}
if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',style);else style();
})()]]
end

--- JavaScript that puts `text` (already written as a JavaScript string) into the box
--- that was tapped, and presses Enter there when `enter` is set.
function Kindle.putScript(text_js, enter)
    return [[(function(text,enter){var e=window.__khEl;window.__khEl=null;if(!e)return false;
var p=e.tagName==='TEXTAREA'?HTMLTextAreaElement.prototype:HTMLInputElement.prototype;
Object.getOwnPropertyDescriptor(p,'value').set.call(e,text);
e.dispatchEvent(new Event('input',{bubbles:true}));
e.dispatchEvent(new Event('change',{bubbles:true}));
if(!enter||e.tagName==='TEXTAREA')return true;
var o={key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true,cancelable:true};
var go=e.dispatchEvent(new KeyboardEvent('keydown',o));e.dispatchEvent(new KeyboardEvent('keypress',o));
e.dispatchEvent(new KeyboardEvent('keyup',o));
if(go&&e.form){var b=e.form.querySelector('button[type=submit],input[type=submit],button:not([type])');
if(b)b.click();else e.form.submit()}return true})(]] .. text_js .. "," .. (enter and "true" or "false") .. ")"
end

-- ----------------------------------------------------------------------------
-- Is it here?

--- Is the engine on this device, with what is needed to drive it? `dir`: the app's folder.
function Kindle.available(dir)
    local ok, Device = pcall(require, "device")
    if not ok or not Device:isKindle() then return false end
    if not (exists(BROWSER) and exists(LOADER) and exists(BUSYBOX)) then return false end
    if not exists("/usr/lib/libX11.so.6") then return false end
    -- The Kindle's own screen server must be running: the engine draws through it.
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes("/tmp/.X11-unix/X0", "mode") == nil then return false end
    if lfs.attributes(CHROOT, "mode") ~= "directory" then return false end
    return exists(dir .. "/web/kindle_x.lua") and exists("./luajit")
end

local function readFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return text
end

local function enginePid()
    local pid = tonumber((readFile(PID_FILE) or ""):match("%d+"))
    if not pid then return nil end
    local name = readFile("/proc/" .. pid .. "/cmdline")
    if name and name:find("kindle_browser", 1, true) then return pid end
    return nil
end

--- Stop an engine of ours that is still running (also one left behind by a khome
--- that stopped without closing it), and delete what it kept.
function Kindle.stop()
    local pid = enginePid()
    if pid then
        -- Wait for it to be gone (its door must be free before another one opens it).
        os.execute("kill " .. pid .. " 2>/dev/null; n=0; while [ -d /proc/" .. pid .. " ] && [ $n -lt 30 ]; do "
            .. "usleep 100000; n=$((n + 1)); done; kill -9 " .. pid .. " 2>/dev/null")
    end
    os.remove(PID_FILE)
    os.execute("rm -rf " .. PROFILE)
end

--[[
The closed-off folder the engine runs in is the system's own folders, shown again
inside /chroot. The firmware puts it together once the Kindle's interface is up; when
khome started first, that hasn't happened. (Its job can't be borrowed: it asks the
storage service a question, and khome keeps that service on hold.) So whatever is
missing is put in place here, the same way: each folder is shown at its place under
/chroot, which changes nothing on the Kindle's storage and is gone at the next restart.

Left out on purpose: the reader's own storage and /var/local, which Amazon's browser
can see and ours has no need for.
--]]
local BINDS = {
    "lib", "usr/lib", "proc", "dev", "sys", "var/cache", "var/lock", "var/run",
    "etc/kdb.src", "etc/fonts", "etc/gtk-2.0", "etc/pango", "etc/resolv.d",
    "usr/share", "usr/ssl", "usr/java/lib/fonts", "usr/bin/chromium",
}

--- The shell command that completes the closed-off folder.
function Kindle.chrootScript()
    return "for d in " .. table.concat(BINDS, " ") .. "; do "
        .. "[ -d /$d ] && [ -d " .. CHROOT .. "/$d ] || continue; "
        .. "grep -q \" " .. CHROOT .. "/$d \" /proc/mounts || mount -o bind /$d " .. CHROOT .. "/$d; "
        .. "done"
end

local function chrootReady()
    os.execute(Kindle.chrootScript() .. " >/dev/null 2>&1")
    return exists(CHROOT .. BROWSER) and exists(CHROOT .. "/etc/fonts/fonts.conf")
end

-- ----------------------------------------------------------------------------
-- The connection to the engine

local Link = {}
Link.__index = Link

-- A plain web request to the engine: the list of its pages.
local function fetchPages(port)
    local socket = require("socket")
    local s = socket.tcp()
    s:settimeout(1)
    if not s:connect("127.0.0.1", port) then
        s:close()
        return nil
    end
    s:send("GET /json HTTP/1.1\r\nHost: 127.0.0.1:" .. port .. "\r\n\r\n")
    local length
    while true do
        local line = s:receive("*l")
        if not line then
            s:close()
            return nil
        end
        if line == "" then break end
        local n = line:lower():match("^content%-length:%s*(%d+)")
        if n then length = tonumber(n) end
    end
    local body = length and s:receive(length) or nil
    s:close()
    return body
end

--- Connect to the engine's page. nil while the engine isn't ready for it.
function Link.connect(port, json)
    local body = fetchPages(port)
    if not body then return nil end
    local ok, pages = pcall(json.decode, body)
    if not ok or type(pages) ~= "table" then return nil end
    local target
    for _i, p in ipairs(pages) do
        if type(p) == "table" and p.type == "page" and type(p.webSocketDebuggerUrl) == "string" then
            target = p
            break
        end
    end
    if not target then return nil end
    local path = target.webSocketDebuggerUrl:match("^ws://[^/]+(/.*)$")
    if not path then return nil end

    local socket = require("socket")
    local s = socket.tcp()
    s:settimeout(2)
    if not s:connect("127.0.0.1", port) then
        s:close()
        return nil
    end
    s:send("GET " .. path .. " HTTP/1.1\r\nHost: 127.0.0.1:" .. port .. "\r\nUpgrade: websocket\r\n"
        .. "Connection: Upgrade\r\nSec-WebSocket-Key: a2hvbWUtYnJvd3Nlci1rZXk=\r\nSec-WebSocket-Version: 13\r\n\r\n")
    local status = s:receive("*l")
    if not status or not status:find(" 101", 1, true) then
        s:close()
        return nil
    end
    while true do
        local line = s:receive("*l")
        if not line then
            s:close()
            return nil
        end
        if line == "" then break end
    end
    s:settimeout(0)
    return setmetatable({
        sock = s, json = json, target = target.id, buf = "", part = nil,
        next_id = 0, waiting = {}, closed = false, on_event = nil,
    }, Link)
end

--- Ask the engine to do something. `done(result, err)` is called with its answer.
function Link:send(method, params, done)
    if self.closed then return end
    self.next_id = self.next_id + 1
    local msg = { id = self.next_id, method = method, params = params }
    if done then self.waiting[self.next_id] = done end
    self.sock:settimeout(2)
    local ok = self.sock:send(Kindle.frame(self.json.encode(msg)))
    self.sock:settimeout(0)
    if not ok then self.closed = true end
end

function Link:message(text)
    local ok, msg = pcall(self.json.decode, text)
    if not ok or type(msg) ~= "table" then return end
    if type(msg.id) == "number" then
        local done = self.waiting[msg.id]
        self.waiting[msg.id] = nil
        if done then done(type(msg.result) == "table" and msg.result or nil, type(msg.error) == "table" and msg.error or nil) end
    elseif type(msg.method) == "string" and self.on_event then
        self.on_event(msg.method, type(msg.params) == "table" and msg.params or {})
    end
end

--- Take in what the engine has said since the last time. Never waits.
function Link:poll()
    if self.closed then return end
    while true do
        local data, err, partial = self.sock:receive(65536)
        data = data or partial
        if data and #data > 0 then self.buf = self.buf .. data end
        if err == "closed" then
            self.closed = true
            break
        end
        if not data or #data == 0 then break end
    end
    local pos = 1
    while true do
        local opcode, payload, next_pos, fin = Kindle.unframe(self.buf, pos)
        if opcode == nil then break end
        if opcode == false then
            self.closed = true
            break
        end
        pos = next_pos
        if opcode == 8 then
            self.closed = true
        elseif opcode == 9 then
            self.sock:settimeout(1)
            self.sock:send(Kindle.frame(payload, 10))
            self.sock:settimeout(0)
        elseif opcode == 1 or opcode == 0 then
            -- A long message may come in pieces.
            self.part = (self.part or "") .. payload
            if fin then
                local text = self.part
                self.part = nil
                self:message(text)
            end
        end
    end
    if pos > 1 then self.buf = self.buf:sub(pos) end
end

function Link:close()
    self.closed = true
    pcall(function() self.sock:close() end)
end

Kindle.Link = Link

-- ----------------------------------------------------------------------------
-- The screen

--[[
Show a web page. o:
  app_dir     the app's folder
  url         where to go ("" or nil: ask)
  zoom        text size, 1 = as the website made it for a phone
  block_ads, ad_hosts, user_agent
  words       what the buttons say (the table main.lua also gives the PocketBook's view)
  Kit         khome's kit
  from_input(text)        an address for what was typed
  is_marked(url), on_mark(title, url), on_unmark(url)
  on_visit(title, url), on_zoom(zoom), on_file(url), on_closed()
Returns the screen, or nil and what went wrong ("start").
--]]
function Kindle.open(o)
    local Blitbuffer = require("ffi/blitbuffer")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local Device = require("device")
    local Geom = require("ui/geometry")
    local GestureRange = require("ui/gesturerange")
    local InputContainer = require("ui/widget/container/inputcontainer")
    local LeftContainer = require("ui/widget/container/leftcontainer")
    local OverlapGroup = require("ui/widget/overlapgroup")
    local RightContainer = require("ui/widget/container/rightcontainer")
    local Size = require("ui/size")
    local UIManager = require("ui/uimanager")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local json = require("rapidjson")
    local logger = require("logger")
    local Screen = Device.screen
    local Kit = o.Kit
    local words = o.words or {}
    local function word(key, fallback) return words[key] or fallback end

    if not chrootReady() then return nil, "start" end
    local function clampZoom(zoom)
        return math.max(0.5, math.min(3, floor((tonumber(zoom) or 1.25) * 10 + 0.5) / 10))
    end
    -- Start the engine with the text at this size. Returns the scale it draws at.
    local function launch(zoom)
        local scale = Kindle.scale(Screen:getDPI(), zoom, Screen:getWidth())
        Kindle.stop()
        local ok = run(Kindle.command{
            scale = scale, user_agent = o.user_agent, ad_hosts = o.block_ads and o.ad_hosts or nil,
        })
        return ok and scale or nil
    end
    local first_zoom = clampZoom(o.zoom)
    local first_scale = launch(first_zoom)
    if not first_scale then return nil, "start" end

    local helper = "./luajit " .. shellQuote(o.app_dir .. "/web/kindle_x.lua") .. " "
    local function window(action)
        return run(helper .. action .. " >/dev/null 2>&1")
    end

    local View = InputContainer:extend{
        name = "khome_browser_web",
        covers_fullscreen = true,
        stop_events_propagation = true,
    }
    local view

    function View:init()
        local w, h = Screen:getWidth(), Screen:getHeight()
        self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
        local full = function() return self.dimen end
        self.ges_events = {
            WebTap = { GestureRange:new{ ges = "tap", range = full } },
            WebSwipe = { GestureRange:new{ ges = "swipe", range = full } },
            WebHold = { GestureRange:new{ ges = "hold", range = full } },
        }
        self.state = "starting"      -- "starting", "ready", "closed"
        self.started = os.time()
        self.title, self.url, self.loading = "", "", true
        self.zoom = first_zoom
        self.scale = first_scale
        self.hidden = true           -- the engine's window isn't on the screen
        self.blank = true            -- the page's place is khome's to paint (white)
        self.turns = 0
        self:layout()
    end

    function View:titleText()
        if self.state == "starting" then return word("starting", "Starting the browser…") end
        if self.loading then return word("loading", "Opening the page…") end
        return self.title ~= "" and self.title or word("browser", "Browser")
    end

    function View:layout()
        local w, h = self.dimen.w, self.dimen.h
        local ts, pad = Kit.touch_size(), Kit.pad()
        local thick = Size.line.thick
        self.top_h = ts + thick
        self.bottom_h = ts + thick
        self.web = Geom:new{ x = 0, y = self.top_h, w = w, h = h - self.top_h - self.bottom_h }
        local row = Geom:new{ w = w, h = ts }
        local back = Kit.button{
            text = word("back", "Back"), icon = "chevron.left", plain = true, height = ts,
            on_tap = function() self:back() end,
        }
        local more = Kit.button{
            text = word("more", "More"), plain = true, height = ts,
            on_tap = function() self:more() end,
        }
        local side = math.max(back:getSize().w, more:getSize().w)
        local title_w = math.max(1, w - 2 * side - 2 * pad)
        local title = Kit.tappable{
            CenterContainer:new{
                dimen = Geom:new{ w = title_w, h = ts },
                Kit.text(self:titleText(), "title", { width = title_w }),
            },
            on_tap = function() self:address() end,
        }
        local button_w = floor(w * 0.34)
        local host = self.url:match("^https?://([^/:?#]+)") or ""
        host = host:gsub("^www%.", "")
        if self[1] then self[1]:free() end
        self[1] = VerticalGroup:new{
            align = "left",
            OverlapGroup:new{
                dimen = row:copy(),
                allow_mirroring = false,
                LeftContainer:new{ dimen = row:copy(), back },
                RightContainer:new{ dimen = row:copy(), more },
                CenterContainer:new{ dimen = row:copy(), title },
            },
            Kit.line(w, thick),
            VerticalSpan:new{ width = self.web.h },   -- the page: the engine draws it
            Kit.line(w, thick),
            OverlapGroup:new{
                dimen = row:copy(),
                allow_mirroring = false,
                LeftContainer:new{ dimen = row:copy(), Kit.button{
                    text = word("previous", "Previous"), icon = "chevron.left", plain = true,
                    width = button_w, height = ts, on_tap = function() self:turn(-1) end,
                } },
                CenterContainer:new{ dimen = row:copy(), Kit.text(host, "small", { width = w - 2 * button_w }) },
                RightContainer:new{ dimen = row:copy(), Kit.button{
                    text = word("next", "Next"), icon = "chevron.right", plain = true,
                    width = button_w, height = ts, on_tap = function() self:turn(1) end,
                } },
            },
        }
    end

    function View:getSize() return self.dimen end

    -- Only the bars are khome's to paint: the page between them is the engine's, and
    -- is left alone unless the engine's window is off the screen.
    function View:paintTo(bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        local w, h = self.dimen.w, self.dimen.h
        bb:paintRect(x, y, w, self.top_h, Blitbuffer.COLOR_WHITE)
        bb:paintRect(x, y + h - self.bottom_h, w, self.bottom_h, Blitbuffer.COLOR_WHITE)
        if self.blank then
            bb:paintRect(x + self.web.x, y + self.web.y, self.web.w, self.web.h, Blitbuffer.COLOR_WHITE)
        end
        self[1]:paintTo(bb, x, y)
    end

    function View:bars()
        if self.state == "closed" then return end
        self:layout()
        UIManager:setDirty(self, function() return "ui", Geom:new{ x = 0, y = 0, w = self.dimen.w, h = self.top_h } end)
        UIManager:setDirty(self, function()
            return "ui", Geom:new{ x = 0, y = self.dimen.h - self.bottom_h, w = self.dimen.w, h = self.bottom_h }
        end)
    end

    -- Take the engine's window off the screen (something of khome's is in front). The
    -- Kindle wipes the place where it was; from then on it is khome's to keep white.
    function View:hide()
        if self.hidden then return end
        window("hide")
        self.hidden = true
        self.blank = true
    end

    function View:show()
        if self.state ~= "ready" or not self.hidden then return end
        self.blank = false
        self.hidden = false
        window("show")
    end

    function View:onTop()
        local stack = UIManager._window_stack
        local top = stack and stack[#stack]
        return top ~= nil and top.widget == self
    end

    -- A flashing refresh of the page now and then clears what e-ink leaves behind.
    function View:clean(delay)
        UIManager:scheduleIn(delay or 1, function()
            if self.state == "ready" and not self.hidden and self:onTop() then
                UIManager:setDirty(nil, "full", self.web)
            end
        end)
    end

    function View:send(method, params, done)
        if self.link then self.link:send(method, params, done) end
    end

    function View:run(script, done)
        self:send("Runtime.evaluate", { expression = script, returnByValue = true }, done)
    end

    -- Websites are shown as a phone shows them (the size of the window, and the scale
    -- the engine was started with, stay as they are).
    function View:metrics()
        self:send("Emulation.setDeviceMetricsOverride", {
            width = 0, height = 0, deviceScaleFactor = 0, mobile = true,
        })
    end

    function View:go(url)
        if not url or url == "" then return end
        self.loading = true
        self:bars()
        self:send("Page.navigate", { url = url })
    end

    -- Ask the engine where we are, and show it in the bars.
    function View:where()
        self:send("Page.getNavigationHistory", nil, function(result)
            local place = Kindle.place(result)
            if not place or self.state ~= "ready" then return end
            self.back_id, self.forward_id = place.back, place.forward
            local changed = place.url ~= self.url or place.title ~= self.title
            self.url, self.title = place.url, place.title
            if changed then self:bars() end
            if not self.loading and place.url:match("^https?://") and place.url ~= self.noted then
                self.noted = place.url
                if o.on_visit then o.on_visit(place.title, place.url) end
            end
        end)
    end

    function View:connected()
        local link = self.link
        link.on_event = function(method, params) self:event(method, params) end
        self:send("Page.enable")
        self:send("Page.getFrameTree", nil, function(result)
            local frame = result and type(result.frameTree) == "table" and result.frameTree.frame
            if type(frame) == "table" then self.frame = frame.id end
        end)
        self:send("Runtime.enable")
        self:send("Runtime.addBinding", { name = "khomeSay" })
        self:send("Page.addScriptToEvaluateOnNewDocument", { source = Kindle.pageScript(o.block_ads) })
        self:metrics()
        self:send("Emulation.setTouchEmulationEnabled", { enabled = true })
        self:send("Page.setDownloadBehavior", { behavior = "deny" })
        self:send("Target.setDiscoverTargets", { discover = true })
        window("place " .. self.web.x .. " " .. self.web.y .. " " .. self.web.w .. " " .. self.web.h)
        self.state = "ready"
        self.hidden = false
        self.blank = false
        -- The engine's window was over the whole screen for a moment: the bars again.
        UIManager:setDirty(self, "ui")
        if o.url and o.url ~= "" then
            self:go(o.url)
        else
            self.loading = false
            self:bars()
            self:address()
        end
    end

    function View:event(method, params)
        if method == "Page.frameStartedLoading" then
            if params.frameId == self.frame and not self.loading then
                self.loading = true
                self:bars()
            end
        elseif method == "Page.frameStoppedLoading" then
            if params.frameId == self.frame then
                self.loading = false
                self:bars()
                self:where()
                self:clean(1.5)
            end
        elseif method == "Page.frameNavigated" then
            local frame = params.frame
            if type(frame) == "table" and frame.parentId == nil then
                self.frame = frame.id
                self:where()
            end
        elseif method == "Page.navigatedWithinDocument" then
            self:where()
        elseif method == "Runtime.bindingCalled" then
            if params.name == "khomeSay" and type(params.payload) == "string" then
                local ok, said = pcall(json.decode, params.payload)
                if ok and type(said) == "table" then self:said(said) end
            end
        elseif method == "Page.javascriptDialogOpening" then
            self:dialog(params)
        elseif method == "Target.targetCreated" then
            -- A page that opened a window of its own: it gets this one.
            local info = params.targetInfo
            if type(info) == "table" and info.type == "page" and info.targetId ~= self.link.target then
                self:send("Target.closeTarget", { targetId = info.targetId })
                if type(info.url) == "string" and info.url:match("^https?://") then self:go(info.url) end
            end
        elseif method == "Inspector.targetCrashed" then
            self:failed()
        end
    end

    -- A website's own little windows (alert, confirm): shown as khome's.
    function View:dialog(params)
        local message = type(params.message) == "string" and params.message or ""
        local function answer(yes)
            self:send("Page.handleJavaScriptDialog", { accept = yes })
        end
        if params.type == "confirm" and message ~= "" then
            self:hide()
            local answered = false
            Kit.confirm{
                text = message,
                on_ok = function()
                    answered = true
                    answer(true)
                end,
                on_cancel = function()
                    if not answered then answer(false) end
                end,
            }
        else
            answer(true)
            if params.type == "alert" and message ~= "" then
                self:hide()
                Kit.message(message)
            end
        end
    end

    -- The page says something (see Kindle.pageScript).
    function View:said(said)
        if said.open then
            self:type(said)
        elseif type(said.file) == "string" and said.file:match("^https?://") then
            self:hide()
            if o.on_file then o.on_file(said.file) end
        end
    end

    -- A box on the page was tapped: khome's keyboard, then the text goes into the box.
    function View:type(box)
        local InputDialog = require("ui/widget/inputdialog")
        local _ = require("gettext")
        local ts = Kit.touch_size()
        local lines = box.lines == true
        local hint = type(box.hint) == "string" and box.hint or ""
        local dialog
        local function put(enter)
            local text = dialog:getInputText() or ""
            UIManager:close(dialog)
            self:run(Kindle.putScript(json.encode(text), enter))
        end
        local buttons = {
            {
                text = word("cancel", _("Cancel")), id = "close", height = ts,
                callback = function()
                    UIManager:close(dialog)
                    self:run("window.__khEl=null")
                end,
            },
            {
                text = word("done", _("Done")), id = "done", height = ts, is_enter_default = lines,
                callback = function() put(false) end,
            },
        }
        if not lines then
            table.insert(buttons, {
                text = word("go", _("Go")), id = "go", height = ts, is_enter_default = true,
                callback = function() put(true) end,
            })
        end
        self:hide()
        dialog = InputDialog:new{
            title = hint ~= "" and hint or word("type_here", _("Type here")),
            input = type(box.value) == "string" and box.value or "",
            text_type = box.secret == true and "password" or nil,
            allow_newline = lines,
            buttons = { buttons },
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end

    -- Where to? An address, or words to search for.
    function View:address()
        self:hide()
        Kit.input{
            title = word("go_to", "Go to a website or search"),
            subtitle = word("go_hint", "Type an address, or words to look for."),
            ok_text = word("go", "Go"),
            on_done = function(text)
                local url = o.from_input and o.from_input(text) or text
                if url and url ~= "" then
                    self:go(url)
                elseif self.url == "" or self.url == "about:blank" then
                    self:close()
                end
            end,
            on_cancel = function()
                if self.url == "" or self.url == "about:blank" then self:close() end
            end,
        }
    end

    function View:back()
        if self.state == "ready" and self.back_id then
            self.loading = true
            self:bars()
            self:send("Page.navigateToHistoryEntry", { entryId = self.back_id })
        else
            self:close()
        end
    end

    -- The engine only takes the size of things when it starts: so it is started again,
    -- at the page it was on (the pages gone through before are forgotten).
    function View:setZoom(zoom)
        zoom = clampZoom(zoom)
        if zoom == self.zoom or self.state ~= "ready" then return end
        local url = self.url
        self.link:close()
        self.link = nil
        local scale = launch(zoom)
        if not scale then return self:failed() end
        self.zoom, self.scale = zoom, scale
        if o.on_zoom then o.on_zoom(zoom) end
        o.url = url:match("^https?://") and url or o.url
        self.state, self.started = "starting", os.time()
        self.hidden, self.blank, self.loading = true, true, true
        self.back_id, self.forward_id = nil, nil
        self:layout()
        UIManager:setDirty(self, "ui")
    end

    function View:more()
        if self.state ~= "ready" then return self:close() end
        self:hide()
        local url, title = self.url, self.title
        local is_page = url:match("^https?://") ~= nil
        local marked = is_page and o.is_marked and o.is_marked(url)
        Kit.sheet{
            close_text = word("cancel", "Cancel"),
            items = {
                { text = word("go_to", "Go to a website or search"), primary = true,
                  on_tap = function() self:address() end },
                { text = marked and word("unmark", "Remove from bookmarks") or word("mark", "Add to bookmarks"),
                  enabled = is_page,
                  on_tap = function()
                      if marked then
                          if o.on_unmark then o.on_unmark(url) end
                      elseif o.on_mark then
                          o.on_mark(title ~= "" and title or url, url)
                      end
                  end },
                { text = word("reload", "Load the page again"),
                  on_tap = function()
                      self.loading = true
                      self:bars()
                      self:send("Page.reload")
                  end },
                { text = word("smaller", "Smaller text"), enabled = self.zoom > 0.5,
                  on_tap = function() self:setZoom(self.zoom - 0.2) end },
                { text = word("bigger", "Bigger text"), enabled = self.zoom < 3,
                  on_tap = function() self:setZoom(self.zoom + 0.2) end },
                { text = word("forward", "Forward"), enabled = self.forward_id ~= nil,
                  on_tap = function()
                      self.loading = true
                      self:bars()
                      self:send("Page.navigateToHistoryEntry", { entryId = self.forward_id })
                  end },
                { text = word("close", "Close the browser"), on_tap = function() self:close() end },
            },
        }
    end

    -- Nearly a screenful, so a line or two is seen twice and the place isn't lost.
    function View:turn(direction)
        if self.state ~= "ready" then return end
        self:run("window.scrollBy(0, Math.round(window.innerHeight * 0.9) * " .. direction .. ")")
        self.turns = self.turns + 1
        if self.turns % 6 == 0 then self:clean(0.8) end
    end

    function View:inPage(ges)
        local p = ges and ges.pos
        return p and self.state == "ready" and not self.hidden
            and p.x >= self.web.x and p.x < self.web.x + self.web.w
            and p.y >= self.web.y and p.y < self.web.y + self.web.h
    end

    function View:onWebTap(_arg, ges)
        if not self:inPage(ges) then return true end
        local x, y = Kindle.toPage(ges.pos.x, ges.pos.y, self.web.x, self.web.y, self.scale)
        self:send("Input.dispatchTouchEvent", { type = "touchStart", touchPoints = { { x = x, y = y } } })
        self:send("Input.dispatchTouchEvent", { type = "touchEnd", touchPoints = json.array({}) })
        return true
    end

    function View:onWebSwipe(_arg, ges)
        if Kit.isBackSwipe(ges) then
            self:back()
        elseif self:inPage(ges) then
            if ges.direction == "north" then
                self:turn(1)
            elseif ges.direction == "south" then
                self:turn(-1)
            elseif ges.direction == "west" or ges.direction == "east" then
                -- A page wider than the screen: a screenful sideways.
                self:run("window.scrollBy(Math.round(window.innerWidth * 0.8) * "
                    .. (ges.direction == "west" and 1 or -1) .. ", 0)")
            end
        end
        return true
    end

    function View:onWebHold() return true end

    -- The engine stopped by itself (out of memory, most likely).
    function View:failed()
        if self.state == "closed" then return end
        self:close()
        Kit.message(word("crashed", "The page was too much for the browser and was closed. Try another page."))
    end

    function View:tick()
        if self.state == "closed" then return end
        UIManager:scheduleIn(0.25, self.tick_fn)
        if self.state == "starting" then
            self.link = Link.connect(PORT, json)
            if self.link then
                self:connected()
            elseif os.time() - self.started > 45 or (os.time() - self.started > 3 and not enginePid()) then
                logger.warn("browser: the Kindle's web engine didn't start; see", LOG_FILE)
                self:close()
                Kit.error(word("no_start", "The browser couldn't be started."),
                    word("no_start_hint", "Turn on “Show pages as text only” on the Browser's first page, then try again."))
            end
            return
        end
        self.link:poll()
        if self.link.closed then return self:failed() end
        -- Something of khome's in front (a menu, a message, the sleep screen)? Then the
        -- engine's window must be out of its way; and back when it has gone.
        if self:onTop() then
            if self.hidden then self:show() end
        elseif not self.hidden then
            self:hide()
        end
        self.ticks = (self.ticks or 0) + 1
        if self.ticks % 8 == 0 and not self.hidden then self:where() end
    end

    function View:onSuspend()
        if self.state == "ready" then self:hide() end
    end

    function View:shutdown()
        if self.state == "closed" then return false end
        self.state = "closed"
        UIManager:unschedule(self.tick_fn)
        if self.link then self.link:close() end
        Kindle.stop()
        return true
    end

    function View:close()
        if not self:shutdown() then return end
        UIManager:close(self, "full")
        if o.on_closed then o.on_closed() end
    end

    -- Closed by someone else (khome going away): the engine must not be left running.
    function View:onCloseWidget()
        self:shutdown()
    end

    view = View:new{}
    view.tick_fn = function() view:tick() end
    UIManager:show(view, "ui")
    UIManager:scheduleIn(0.5, view.tick_fn)
    return view
end

return Kindle
