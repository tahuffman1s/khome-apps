--[[
Browser: the web on an e-reader.

On a PocketBook, pages open in the full web view (engine.lua and web/: the firmware's
web engine with a screen of our own, so pictures and scripts work). A Kindle whose
firmware has a web engine (5.16.4 and later) gets the same (kindle.lua: the engine runs
under khome's own bars). On an older Kindle, or with "Show pages as text only" turned
on, pages are read as text, as described here.

The start page has the address box (an address, or words to search for), bookmarks and
the pages opened lately. A web page is shown the way khome shows everything: pages to
turn, no scrolling, big things to tap. A line that is a link opens it; a paragraph with
links in it says so underneath, and a tap lists them. What the site keeps in its menus
is folded away behind one row at the top. Back goes to the page before.

No scripts, styles or pictures, no signing in (forms that ask for a password are left
out, nothing is remembered between pages). Search boxes and other simple forms work.
Adverts are left out unless "Block ads" is turned off on the start page.
A link to a file (a book, say) offers to save it in the Downloads folder.

Opened with an address (`ctx.args.url`, which khome's Store hands over for a website
added there), the browser goes straight to it; Back from it is the start page.

html.lua turns a page into blocks of text; net.lua fetches.
The full web view keeps nothing a website gives it: sign-ins are gone when it closes.
--]]

local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local Size = require("ui/size")
local TopContainer = require("ui/widget/container/topcontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local T = require("ffi/util").template
local _ = require("gettext")

local floor, max = math.floor, math.max

local App = {}

local DEFAULT_BOOKMARKS = {
    { title = "Wikipedia", url = "https://en.wikipedia.org/" },
    { title = "Project Gutenberg", url = "https://www.gutenberg.org/" },
    { title = "Standard Ebooks", url = "https://standardebooks.org/ebooks" },
}
local HISTORY_MAX = 30
local SHEET_MAX = 5

local function inside(pos, d)
    return pos and d and pos.x >= d.x and pos.x < d.x + d.w and pos.y >= d.y and pos.y < d.y + d.h
end

-- ----------------------------------------------------------------------------
-- Widgets: a block of a web page, and pages of them built as they are turned to

local widgets

local function makeWidgets(Kit)
    if widgets then return widgets end

    -- One block: a heading, a paragraph, a list item. spec = { item = , on_tap = , on_hold = }
    local BlockRow = Kit.Row:extend{ kind = "block", separator = true }

    function BlockRow:build(width)
        local item = self.spec.item
        local pad = Kit.pad()
        local half = floor(pad / 2)
        local ts = Kit.touch_size()
        local role, bold, face = "body", nil, nil
        if item.kind == "heading" then
            role = (item.level or 2) <= 1 and "title" or ((item.level or 2) <= 3 and "heading" or "body")
            bold = true
        elseif item.kind == "pre" then
            role = "small"
            face = Font:getFace("infont", Kit.fontSize("small"))
        end
        if item.pure then
            local chevron = Kit.icon("chevron.right", floor(ts * 0.4))
            local text = Kit.text(item.text, role, {
                width = max(1, width - 3 * pad - chevron:getSize().w), wrap = true, max_lines = 4, bold = bold,
            })
            local dimen = Geom:new{ w = width, h = max(ts, text:getSize().h + pad) }
            return OverlapGroup:new{
                dimen = dimen:copy(),
                allow_mirroring = false,
                LeftContainer:new{ dimen = dimen:copy(), HorizontalGroup:new{ HorizontalSpan:new{ width = pad }, text } },
                RightContainer:new{ dimen = dimen:copy(), HorizontalGroup:new{ chevron, HorizontalSpan:new{ width = pad } } },
            }
        end
        local group = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = (item.kind == "heading" and not item.part) and pad or half },
            HorizontalGroup:new{
                HorizontalSpan:new{ width = pad },
                Kit.text(item.text, role, { width = max(1, width - 2 * pad), wrap = true, bold = bold, face = face }),
            },
        }
        local n = item.links and #item.links or 0
        if n > 0 then
            local label = n == 1 and T(_("%1 ›"), item.links[1].text) or T(_("%1 links ›"), n)
            local hint = Kit.text(label, "small", { bold = true, width = max(1, width - 2 * pad) })
            table.insert(group, RightContainer:new{
                dimen = Geom:new{ w = width, h = hint:getSize().h + half },
                HorizontalGroup:new{ hint, HorizontalSpan:new{ width = pad } },
            })
        end
        table.insert(group, VerticalSpan:new{ width = half })
        return group
    end

    -- Pages of rows, laid out one screen at a time: a long article is hundreds of
    -- blocks, and building them all at once would take the device a long while.
    --   items      what to show
    --   make_row   function(item) returning a row
    --   view       { page = 1, starts = { 1 } }: kept by the caller so the place survives a rebuild
    local Viewer = InputContainer:extend{
        width = nil,
        height = nil,
        items = nil,
        make_row = nil,
        view = nil,
    }

    function Viewer:init()
        self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
        if Device:isTouchDevice() then
            self.ges_events = {
                KitSwipe = { GestureRange:new{ ges = "swipe", range = function() return self.dimen end } },
            }
        end
        self.view = self.view or {}
        self.view.page = self.view.page or 1
        self.view.starts = self.view.starts or { 1 }
        self:showPage()
    end

    function Viewer:getSize()
        return self.dimen
    end

    function Viewer:fill(first, available)
        local rows, used, i = {}, 0, first
        local n = #self.items
        while i <= n do
            local row = self.make_row(self.items[i])
            row:layout(self.width)
            local h = row:getSize().h
            if used + h > available and #rows > 0 then
                row:free()
                break
            end
            rows[#rows + 1] = row
            used = used + h
            i = i + 1
        end
        -- A heading stays with what it is the heading of.
        if i <= n and #rows > 1 and self.items[i - 1].kind == "heading" then
            table.remove(rows):free()
            i = i - 1
        end
        return rows, i
    end

    function Viewer:showPage()
        local view = self.view
        local n = #self.items
        if self[1] then self[1]:free() end
        local first = view.starts[view.page] or 1
        local rows, next_first
        local pager_h = Kit.pagerHeight()
        if view.page == 1 and view.single == nil and n <= 12 then
            -- Short enough to need no page buttons?
            rows, next_first = self:fill(first, self.height)
            view.single = next_first > n
            if not view.single then
                for _i, row in ipairs(rows) do row:free() end
                rows = nil
            end
        end
        if not rows then
            view.single = view.single or false
            rows, next_first = self:fill(first, self.height - pager_h)
        end
        if next_first <= n then
            view.starts[view.page + 1] = next_first
        else
            view.total = view.page
        end
        local group = VerticalGroup:new{ align = "left" }
        for _i, row in ipairs(rows) do table.insert(group, row) end
        local body_h = self.height - (view.single and 0 or pager_h)
        local all = VerticalGroup:new{
            align = "left",
            TopContainer:new{ dimen = Geom:new{ w = self.width, h = body_h }, group },
        }
        if not view.single then table.insert(all, self:pager()) end
        self[1] = all
    end

    -- "‹ Previous   Page 2   Next ›": how many pages there are is only known at the end.
    function Viewer:pager()
        local view = self.view
        local width = self.width
        local ts = Kit.touch_size()
        local button_w = floor(width * 0.34)
        local dimen = Geom:new{ w = width, h = ts }
        local where = view.total and T(_("Page %1 of %2"), view.page, view.total) or T(_("Page %1"), view.page)
        return VerticalGroup:new{
            align = "left",
            Kit.line(width, Size.line.medium),
            OverlapGroup:new{
                dimen = dimen:copy(),
                allow_mirroring = false,
                LeftContainer:new{ dimen = dimen:copy(), Kit.button{
                    text = _("Previous"), icon = "chevron.left", plain = true, width = button_w, height = ts,
                    enabled = view.page > 1, on_tap = function() self:turn(-1) end,
                } },
                CenterContainer:new{ dimen = dimen:copy(), Kit.text(where, "small", { width = width - 2 * button_w }) },
                RightContainer:new{ dimen = dimen:copy(), Kit.button{
                    text = _("Next"), icon = "chevron.right", plain = true, width = button_w, height = ts,
                    enabled = view.starts[view.page + 1] ~= nil, on_tap = function() self:turn(1) end,
                } },
            },
        }
    end

    function Viewer:turn(delta)
        local view = self.view
        local new = view.page + delta
        if new < 1 or not view.starts[new] then return false end
        view.page = new
        self:showPage()
        Kit.refresh("page", self)
        return true
    end

    function Viewer:onKitSwipe(_arg, ges)
        if not ges or not inside(ges.pos, self.dimen) then return false end
        if ges.direction == "west" or ges.direction == "north" then
            self:turn(1)
            return true
        elseif ges.direction == "east" or ges.direction == "south" then
            self:turn(-1)
            return true
        end
        return false
    end

    -- Sent by khome's screen for the page-turn keys.
    function Viewer:onKitPageTurn(delta)
        self:turn(delta)
        return true
    end

    widgets = { BlockRow = BlockRow, Viewer = Viewer }
    return widgets
end

-- ----------------------------------------------------------------------------
-- The app

function App.open(ctx)
    local Kit = ctx.Kit
    local Html = ctx.require("html")
    local Net = ctx.require("net")
    local Engine = ctx.require("engine")
    local Kindle = ctx.require("kindle")
    Net.resolve = Html.resolve
    local W = makeWidgets(Kit)

    local state = { start = nil }
    local UIManager = require("ui/uimanager")
    -- The full web view: a program of its own on a PocketBook, a screen of khome's
    -- around the firmware's engine on a Kindle.
    local on_kindle = not Engine.available(ctx.dir) and Kindle.available(ctx.dir)
    local has_engine = on_kindle or Engine.available(ctx.dir)
    if on_kindle then pcall(Kindle.stop) end -- one left behind by a khome that stopped suddenly
    -- Is the full web view the one to use?
    local function full()
        return has_engine and ctx.setting("text_only") ~= true
    end
    local load, showLinks -- defined below

    -- ------------------------------------------------------------------------
    -- Bookmarks and the pages opened lately

    local function bookmarks()
        local list = ctx.setting("bookmarks")
        if type(list) ~= "table" then
            list = {}
            for i, b in ipairs(DEFAULT_BOOKMARKS) do list[i] = { title = b.title, url = b.url } end
        end
        return list
    end

    local function bookmarkIndex(url)
        for i, b in ipairs(bookmarks()) do
            if b.url == url then return i end
        end
        return nil
    end

    local function addBookmark(title, url)
        if bookmarkIndex(url) then return end
        local list = bookmarks()
        table.insert(list, { title = title, url = url })
        ctx.saveSetting("bookmarks", list)
    end

    local function removeBookmark(url)
        local list = bookmarks()
        local i = bookmarkIndex(url)
        if i then table.remove(list, i) end
        ctx.saveSetting("bookmarks", list)
    end

    local function history()
        local list = ctx.setting("history")
        return type(list) == "table" and list or {}
    end

    local function remember(title, url)
        local list = { { title = title, url = url } }
        for _i, h in ipairs(history()) do
            if h.url ~= url and #list < HISTORY_MAX then table.insert(list, h) end
        end
        ctx.saveSetting("history", list)
    end

    -- ------------------------------------------------------------------------
    -- Saying what went wrong

    local function fail(why, detail)
        if why == "name" then
            Kit.error(_("The website couldn't be found."), _("Check the address and that Wi-Fi is on."))
        elseif why == "secure" then
            Kit.error(_("The website's security couldn't be checked, so it wasn't opened."),
                Kit.deviceText(_("Check the Kindle's date and time, or try another website.")))
        elseif why == "slow" then
            Kit.error(_("The website took too long to answer."), _("Try again in a moment."))
        elseif why == "refused" then
            Kit.error(_("The website didn't answer."), _("Check Wi-Fi and try again later."))
        elseif why == "redirects" then
            Kit.error(_("The website kept sending the browser somewhere else."), _("Try another page."))
        elseif why == "status" and (detail == 404 or detail == 410) then
            Kit.error(_("That page doesn't exist."), _("Go back and try another link."))
        elseif why == "status" then
            Kit.error(T(_("The website wouldn't show the page (error %1)."), tostring(detail)),
                _("Try again later, or try another website."))
        else
            Kit.error(_("The page couldn't be opened."), _("Check Wi-Fi and try again."))
        end
    end

    -- ------------------------------------------------------------------------
    -- Files

    local function downloadsDir()
        -- Where the reader puts books: /mnt/us on a Kindle, /mnt/ext1 on a PocketBook.
        local home = Device.home_dir
        if Device:isEmulator() then
            local ok, Books = pcall(require, "khomeui_books")
            home = ok and Books.libraryDir() or nil
        end
        if not home or lfs.attributes(home, "mode") ~= "directory" then
            home = require("datastorage"):getDataDir()
        end
        local dir = home:gsub("/+$", "") .. "/Downloads"
        if lfs.attributes(dir, "mode") ~= "directory" then lfs.mkdir(dir) end
        return lfs.attributes(dir, "mode") == "directory" and dir or nil
    end

    local function freeName(dir, name)
        if not lfs.attributes(dir .. "/" .. name) then return name end
        local stem, ext = name:match("^(.*)(%.[^.]+)$")
        if not stem or stem == "" then stem, ext = name, "" end
        for i = 2, 999 do
            local try = string.format("%s (%d)%s", stem, i, ext)
            if not lfs.attributes(dir .. "/" .. try) then return try end
        end
        return os.time() .. "-" .. name
    end

    local function saveFile(url)
        local dir = downloadsDir()
        if not dir then
            return Kit.error(_("The Downloads folder couldn't be made."), _("Check there is free space and try again."))
        end
        local name = freeName(dir, Html.fileName(url) or "download")
        local path = dir .. "/" .. name
        local busy = Kit.busy(_("Saving the file…"))
        local ok, why = Net.download(url, path)
        busy:close()
        if not ok then
            if why == "big" then
                return Kit.error(_("The file is too big to save from here."), _("Copy it over from a computer instead."))
            elseif why == "storage" then
                return Kit.error(_("The file couldn't be saved."), _("Check there is free space and try again."))
            end
            return Kit.error(_("The file couldn't be fetched."), _("Check Wi-Fi and try again."))
        end
        local okd, DocumentRegistry = pcall(require, "document/documentregistry")
        if okd and DocumentRegistry:hasProvider(path) then
            Kit.confirm{
                text = T(_("“%1” is saved in the Downloads folder. Open it now?"), name),
                ok_text = _("Open"),
                cancel_text = _("Not now"),
                on_ok = function()
                    if ctx.shell and ctx.shell.openBook then
                        ctx.shell:openBook(path)
                    else
                        require("apps/reader/readerui"):showReader(path)
                    end
                end,
            }
        else
            Kit.message(T(_("“%1” is saved in the Downloads folder."), name))
        end
    end

    local function offerFile(url)
        Kit.confirm{
            text = T(Kit.deviceText(_("“%1” is a file, not a page. Save it on the Kindle?")),
                Html.fileName(url) or Html.host(url) or url),
            ok_text = _("Save"),
            on_ok = function() saveFile(url) end,
        }
    end

    -- ------------------------------------------------------------------------
    -- The full web view (engine.lua on a PocketBook, kindle.lua on a Kindle)

    local work_dir = require("datastorage"):getDataDir() .. "/khome-browser"

    -- Take in what the web view did: pages opened, bookmarks, text size.
    local function collect()
        local events, seen = Engine.events(work_dir, ctx.setting("web_seen"))
        if #events == 0 then return false end
        local closed = false
        for _i, ev in ipairs(events) do
            local url = type(ev.url) == "string" and ev.url:match("^https?://") and ev.url or nil
            local title = type(ev.title) == "string" and util.fixUtf8(ev.title, "?") or ""
            if title == "" then title = url and Html.host(url) or _("Web page") end
            if ev.t == "visit" and url then
                remember(title, url)
            elseif ev.t == "mark" and url then
                addBookmark(title, url)
            elseif ev.t == "unmark" and url then
                removeBookmark(url)
            elseif ev.t == "zoom" and type(ev.zoom) == "number" then
                ctx.saveSetting("zoom", max(0.5, math.min(3, ev.zoom)))
            elseif ev.t == "closed" then
                closed = true
            end
        end
        ctx.saveSetting("web_seen", seen)
        if state.start and Kit.topPage() == state.start then state.start:update() end
        return closed
    end

    -- While the web view is open, look now and then at what it has done.
    local function watch()
        if not state.start or not state.web_until then return end
        if collect() or os.time() > state.web_until then
            state.web_until = nil
            return
        end
        UIManager:scheduleIn(3, watch)
    end

    -- What the full web view's buttons say, in the reader's language.
    local function words()
        return {
            back = _("Back"), more = _("More"), browser = ctx.app.name, cancel = _("Cancel"),
            ok = _("OK"), go = _("Go"), done = _("Done"), next = _("Next"), previous = _("Previous"),
            go_to = _("Go to a website or search"),
            go_hint = _("Type an address, or words to look for."),
            loading = _("Opening the page…"),
            mark = _("Add to bookmarks"), unmark = _("Remove from bookmarks"),
            reload = _("Load the page again"),
            smaller = _("Smaller text"), bigger = _("Bigger text"),
            forward = _("Forward"), close = _("Close the browser"),
            type_here = _("Type here"),
            crashed = _("The page was too much for the browser and was closed. Try another page."),
            saving = _("Saving “%1” in the Downloads folder…"),
            saved = _("“%1” is saved in the Downloads folder."),
            not_saved = _("The file couldn't be saved. Check Wi-Fi and free space, then try again."),
        }
    end

    local USER_AGENT = "Mozilla/5.0 (Linux; Android 9; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) "

    -- On a Kindle the web view is a screen inside khome: it tells us what happens
    -- as it happens.
    local function openKindle(url)
        local block = ctx.setting("block_ads") ~= false
        local said = words()
        said.starting = _("Starting the browser…")
        local view = Kindle.open{
            app_dir = ctx.dir,
            Kit = Kit,
            url = url or "",
            zoom = tonumber(ctx.setting("zoom")) or 1.25,
            block_ads = block,
            ad_hosts = block and Html.adHosts() or nil,
            user_agent = USER_AGENT .. "Chrome/75.0.3770.143 Mobile Safari/537.36",
            words = said,
            from_input = function(text) return (Html.fromInput(text, Html.SEARCH_FULL)) end,
            is_marked = function(u) return bookmarkIndex(u) ~= nil end,
            on_mark = function(title, u) addBookmark(util.fixUtf8(title, "?"), u) end,
            on_unmark = function(u) removeBookmark(u) end,
            on_visit = function(title, u)
                title = util.fixUtf8(title or "", "?")
                if title == "" then title = Html.host(u) or _("Web page") end
                remember(title, u)
            end,
            on_zoom = function(zoom) ctx.saveSetting("zoom", zoom) end,
            on_file = function(u) offerFile(u) end,
            on_closed = function()
                if state.start and Kit.topPage() == state.start then state.start:update() end
            end,
        }
        if not view then
            Kit.error(_("The browser couldn't be started."),
                _("Turn on “Show pages as text only” on the Browser's first page, then try again."))
        end
    end

    -- Open `url` in the web view; with no `url`, the web view asks where to go.
    local function openWeb(url)
        local function go()
            if on_kindle then return openKindle(url) end
            collect()
            local marks = Engine.list({})
            for _i, b in ipairs(bookmarks()) do marks[#marks + 1] = b.url end
            local function px(role)
                local ok, face = pcall(Kit.face, role)
                return ok and face and tonumber(face.size) or Kit.fontSize(role)
            end
            local block = ctx.setting("block_ads") ~= false
            local ok = Engine.start{
                app_dir = ctx.dir,
                work_dir = work_dir,
                reader_dir = lfs.currentdir(),
                ad_hosts = block and Html.adHosts() or nil,
                config = {
                    url = url or "",
                    show = url and "" or "address",
                    sid = tostring(os.time()),
                    touch = Kit.touch_size(),
                    pad = Kit.pad(),
                    font_title = px("title"), font_body = px("body"), font_small = px("small"),
                    zoom = tonumber(ctx.setting("zoom")) or 1.25,
                    block_ads = block,
                    bookmarks = marks,
                    downloads = downloadsDir() or "",
                    search = Html.SEARCH_FULL,
                    user_agent = USER_AGENT .. "Chrome/69.0.3497.128 Mobile Safari/537.36",
                    keyboard = Engine.readerKeyboard() or Engine.list({}),
                    words = words(),
                },
            }
            if not ok then
                return Kit.error(_("The browser couldn't be started."),
                    _("Turn on “Show pages as text only” on the Browser's first page, then try again."))
            end
            local watching = state.web_until ~= nil
            state.web_until = os.time() + 4 * 3600
            if not watching then UIManager:scheduleIn(3, watch) end
        end
        local ok, NetworkMgr = pcall(require, "ui/network/manager")
        if not ok or NetworkMgr:isOnline() then go() else NetworkMgr:runWhenOnline(go) end
    end

    -- ------------------------------------------------------------------------
    -- A web page

    local function ask(text)
        -- A PocketBook's web view asks for the address itself. On a Kindle it is asked
        -- for here, before the engine is started (which takes a while).
        if full() and not on_kindle then return openWeb() end
        Kit.input{
            title = _("Go to a website or search"),
            hint = _("An address, or words to look for"),
            text = text,
            ok_text = _("Go"),
            on_done = function(typed)
                local url = Html.fromInput(typed, full() and Html.SEARCH_FULL or nil)
                if url then load(url) end
            end,
        }
    end

    -- How much text fits about half a screen: longer blocks are cut into pieces so
    -- none is taller than the screen.
    local function budget(width, height)
        local sample = "the quick brown fox jumps over the lazy dog "
        local probe = Kit.text(sample, "body")
        local per_char = max(1, probe:getSize().w / #sample)
        local line_h = max(1, probe:getSize().h)
        probe:free()
        local per_line = (width - 2 * Kit.pad()) / per_char
        local lines = max(4, floor(height * 0.45 / (line_h * 1.25)))
        return max(120, floor(per_line * lines * 0.85))
    end

    local function itemsFor(data, width, height)
        local key = width .. "x" .. height .. "@" .. Kit.scale()
        if data.items and data.items_key == key then return data.items, false end
        local limit = budget(width, height)
        local items = {}
        if #data.menu > 0 then items[#items + 1] = { kind = "menu" } end
        for _i, block in ipairs(data.blocks) do
            if block.text and block.kind ~= "input" and block.kind ~= "submit" then
                local b = block.kind == "pre" and floor(limit * 0.6) or limit
                for _j, piece in ipairs(Html.fit(block, b)) do items[#items + 1] = piece end
            else
                items[#items + 1] = block
            end
        end
        if #data.blocks == 0 then
            items[#items + 1] = { kind = "note",
                text = _("This page has no text to show. It may only work in a full web browser.") }
        elseif data.cut then
            items[#items + 1] = { kind = "note", text = _("The page is very long: this is the first part of it.") }
        end
        data.items, data.items_key = items, key
        return items, true
    end

    local function sendForm(form)
        local url, body = Html.formRequest(form)
        load(url, body)
    end

    local function linkChoices(link)
        local items = {
            { text = _("Open"), primary = true, on_tap = function() load(link.url) end },
        }
        if not bookmarkIndex(link.url) then
            table.insert(items, { text = _("Add to bookmarks"), on_tap = function()
                addBookmark(link.text, link.url)
            end })
        end
        table.insert(items, { text = _("Show its address"), on_tap = function() Kit.message(link.url) end })
        Kit.sheet{ title = link.text, close_text = _("Cancel"), items = items }
    end

    local function chooseLink(links)
        if #links == 1 then return load(links[1].url) end
        if #links > SHEET_MAX then return showLinks(_("Links"), links) end
        local items = {}
        for _i, l in ipairs(links) do
            table.insert(items, { text = l.text, on_tap = function() load(l.url) end })
        end
        Kit.sheet{ title = _("Where to?"), close_text = _("Cancel"), items = items }
    end

    local function makeRow(item, data)
        if item.kind == "menu" then
            return Kit.row{
                title = _("This website's menu"),
                subtitle = _("Its other sections and pages."),
                chevron = true,
                on_tap = function() showLinks(_("Menu"), nil, data.menu, data) end,
            }
        elseif item.kind == "note" then
            return Kit.textRow(item.text, { role = "small" })
        elseif item.kind == "input" then
            local field = item.field
            return Kit.row{
                title = item.text ~= "" and item.text or _("Type here"),
                subtitle = (field.value or "") ~= "" and field.value or _("Tap to type."),
                chevron = true,
                on_tap = function(row)
                    Kit.input{
                        title = item.text ~= "" and item.text or _("Type here"),
                        text = field.value,
                        ok_text = Html.textFields(item.form) == 1 and _("Send") or _("OK"),
                        on_done = function(typed)
                            field.value = typed
                            if Html.textFields(item.form) == 1 then
                                sendForm(item.form)
                            else
                                row:update()
                            end
                        end,
                    }
                end,
            }
        elseif item.kind == "submit" then
            return Kit.row{
                title = item.text ~= "" and item.text or _("Send"),
                subtitle = _("Sends what was typed above."),
                bold = true,
                chevron = true,
                on_tap = function() sendForm(item.form) end,
            }
        end
        local links = item.links or {}
        local spec = { item = item, separator = item.pure == true }
        if item.pure then
            spec.on_tap = function() load(links[1].url) end
            spec.on_hold = function() linkChoices(links[1]) end
        elseif #links > 0 then
            spec.on_tap = function() chooseLink(links) end
            if #links == 1 then spec.on_hold = function() linkChoices(links[1]) end end
        end
        return W.BlockRow:new{ spec = spec }
    end

    local function viewer(page, width, height, items, data)
        local web = page.web
        local key = width .. "x" .. height .. "@" .. Kit.scale()
        if web.view_key ~= key then
            web.view, web.view_key = { page = 1, starts = { 1 } }, key
        end
        return W.Viewer:new{
            width = width, height = height, items = items, view = web.view,
            make_row = function(item) return makeRow(item, data) end,
        }
    end

    -- A list of links (a paragraph's, or a website's menu) on a page of its own.
    showLinks = function(title, links, blocks, data)
        local items = {}
        if links then
            for _i, l in ipairs(links) do
                items[#items + 1] = { kind = "text", text = l.text, links = { l }, pure = true }
            end
        end
        local page
        page = Kit.Page:new{
            title = title,
            build = function(p, width, height)
                local list = items
                if blocks then
                    list = {}
                    local limit = budget(width, height)
                    for _i, block in ipairs(blocks) do
                        if block.text and block.kind ~= "input" and block.kind ~= "submit" then
                            for _j, piece in ipairs(Html.fit(block, limit)) do list[#list + 1] = piece end
                        else
                            list[#list + 1] = block
                        end
                    end
                end
                return viewer(p, width, height, list, data)
            end,
        }
        page.web = {}
        Kit.push(page)
    end

    local function backToStart()
        if not state.start then return end
        local guard = 0
        while Kit.topPage() and Kit.topPage() ~= state.start and guard < 200 do
            Kit.pop()
            guard = guard + 1
        end
    end

    local function more(page)
        local data = page.web.data
        local marked = bookmarkIndex(data.url)
        local items = {
            { text = _("Go to a website or search"), primary = true, on_tap = function() ask() end },
            { text = marked and _("Remove from bookmarks") or _("Add to bookmarks"), on_tap = function()
                if marked then removeBookmark(data.url) else addBookmark(data.title, data.url) end
            end },
            { text = _("Load the page again"), on_tap = function() load(data.url, nil, page) end },
            { text = _("Show the page's address"), on_tap = function() Kit.message(data.url) end },
        }
        if state.start then
            table.insert(items, { text = _("Bookmarks and start page"), on_tap = backToStart })
        end
        Kit.sheet{ title = data.title, close_text = _("Cancel"), items = items }
    end

    local function showPage(data, into)
        if into then
            into.web = { data = data }
            into:update()
            Kit.refresh("full")
            return
        end
        local page
        page = Kit.Page:new{
            title = function(p) return p.web.data.title end,
            right = { text = _("More"), on_tap = more },
            build = function(p, width, height)
                local d = p.web.data
                return viewer(p, width, height, (itemsFor(d, width, height)), d)
            end,
        }
        page.web = { data = data }
        Kit.push(page)
    end

    -- What the server sent, as a page to show.
    local function read(result)
        local headers = result.headers or {}
        local kind = (headers["content-type"] or ""):lower()
        local body = Html.toUtf8(result.body, Html.charset(kind, result.body))
        body = util.fixUtf8(body, "?")
        local parsed
        if kind:find("text/plain", 1, true) or (kind:find("json", 1, true)) then
            parsed = Html.parseText(body)
        else
            parsed = Html.parse(body, result.url, {
                picture = _("Picture"), block_ads = ctx.setting("block_ads") ~= false,
            })
        end
        local title = parsed.title
        if not title or title == "" then title = Html.host(result.url) or _("Web page") end
        return {
            url = result.url, title = title, blocks = parsed.blocks, menu = parsed.menu, cut = result.cut,
        }
    end

    -- Open `url` (sending `body` when a form posts). `into`: the page to show it in
    -- instead of a new one (loading again).
    load = function(url, body, into)
        if full() and not body then return openWeb(url) end
        local function go()
            local busy = Kit.busy(_("Opening the page…"))
            local result, why, detail = Net.fetch(url, { body = body })
            local data
            if result then
                local ok, d = pcall(read, result)
                if ok then
                    data = d
                else
                    logger.warn("browser: can't read", url, d)
                    why = "unreadable"
                end
            end
            busy:close()
            if data then
                if not body then remember(data.title, data.url) end
                showPage(data, into)
            elseif why == "binary" then
                offerFile(detail or url)
            elseif why == "unreadable" then
                Kit.error(_("This page can't be shown here."), _("Try another page."))
            else
                fail(why, detail)
            end
        end
        local ok, NetworkMgr = pcall(require, "ui/network/manager")
        if not ok or NetworkMgr:isOnline() then go() else NetworkMgr:runWhenOnline(go) end
    end

    -- ------------------------------------------------------------------------
    -- The start page

    local function savedChoices(page, entry, is_bookmark)
        local items = {
            { text = _("Open"), primary = true, on_tap = function() load(entry.url) end },
        }
        if is_bookmark then
            table.insert(items, { text = _("Remove from bookmarks"), on_tap = function()
                removeBookmark(entry.url)
                page:update()
            end })
        elseif not bookmarkIndex(entry.url) then
            table.insert(items, { text = _("Add to bookmarks"), on_tap = function()
                addBookmark(entry.title, entry.url)
                page:update()
            end })
        end
        table.insert(items, { text = _("Show its address"), on_tap = function() Kit.message(entry.url) end })
        Kit.sheet{ title = entry.title, close_text = _("Cancel"), items = items }
    end

    local start
    start = Kit.Page:new{
        title = ctx.app.name,
        on_close = function()
            state.start = nil
            state.web_until = nil
            UIManager:unschedule(watch)
        end,
        rows = function(page)
            local rows = {
                Kit.row{
                    title = _("Go to a website or search"),
                    subtitle = _("Type an address, or words to look for."),
                    bold = true,
                    chevron = true,
                    on_tap = function() ask() end,
                },
                Kit.sectionHeader(_("Bookmarks")),
            }
            local marks = bookmarks()
            for _i, b in ipairs(marks) do
                table.insert(rows, Kit.row{
                    title = b.title, subtitle = Html.host(b.url), chevron = true,
                    on_tap = function() load(b.url) end,
                    on_hold = function() savedChoices(page, b, true) end,
                })
            end
            if #marks == 0 then
                table.insert(rows, Kit.textRow(_("None yet. Open a page, tap More, then Add to bookmarks."), { role = "small" }))
            else
                table.insert(rows, Kit.textRow(_("Hold a bookmark to remove it."), { role = "small" }))
            end
            local past = history()
            if #past > 0 then
                table.insert(rows, Kit.sectionHeader(_("Opened lately")))
                for _i, h in ipairs(past) do
                    table.insert(rows, Kit.row{
                        title = h.title, subtitle = Html.host(h.url), chevron = true,
                        on_tap = function() load(h.url) end,
                        on_hold = function() savedChoices(page, h, false) end,
                    })
                end
                table.insert(rows, Kit.row{
                    title = _("Forget these pages"),
                    subtitle = _("Empties the list of pages opened lately."),
                    on_tap = function()
                        ctx.saveSetting("history", {})
                        page:update()
                    end,
                })
            end
            table.insert(rows, Kit.sectionHeader(_("Settings")))
            table.insert(rows, Kit.toggleRow{
                title = _("Block ads"),
                subtitle = _("Leaves out adverts, and stops links from following you between websites."),
                checked_func = function() return ctx.setting("block_ads") ~= false end,
                on_change = function(on) ctx.saveSetting("block_ads", on) end,
            })
            if has_engine then
                table.insert(rows, Kit.toggleRow{
                    title = _("Show pages as text only"),
                    subtitle = _("Quicker and easier on the battery, but no pictures, and some websites won't work."),
                    checked_func = function() return ctx.setting("text_only") == true end,
                    on_change = function(on)
                        ctx.saveSetting("text_only", on)
                        page:update()
                    end,
                })
            end
            if full() then
                table.insert(rows, Kit.textRow(
                    _("Websites forget you when the browser closes: sign in again next time."), { role = "small" }))
            else
                table.insert(rows, Kit.textRow(
                    _("Pages are shown as text: no pictures, and no signing in to websites."), { role = "small" }))
            end
            return rows
        end,
    }
    state.start = start
    if has_engine then pcall(collect) end
    Kit.push(start)
    -- Opened at a website (khome's Store does this for the websites added there).
    local first = type(ctx.args) == "table" and ctx.args.url or nil
    if type(first) == "string" and first:match("^https?://[^%s]+$") then load(first) end
end

return App
