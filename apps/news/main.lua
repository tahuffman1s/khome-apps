--[[
News: the headlines of the websites the reader chooses, and what each article's feed
gives of it, kept on the device so it can be read without Wi-Fi.

A website publishes its news as a feed (RSS or Atom). The reader picks from a few
suggestions or types a website's address, and the app finds its feed. Looking again
fetches every feed; what was fetched stays until newer items push it out. An article
that the feed gives only the start of can be opened whole in the Browser app.

feed.lua holds everything that isn't a screen.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local T = require("ffi/util").template
local _ = require("gettext")

local max, min = math.max, math.min

local STALE = 60 * 60          -- look again by itself when the news is older than this
local MAX_FEED = 2 * 1024 * 1024
local MAX_HEADLINES = 90       -- on the page of every feed together

-- Feeds to start with. The reader can add any other by its website's address.
local SUGGESTIONS = {
    { title = "BBC News", about = _("World news from the BBC."), url = "https://feeds.bbci.co.uk/news/rss.xml" },
    { title = "NPR News", about = _("News from the United States' public radio."), url = "https://feeds.npr.org/1001/rss.xml" },
    { title = "The Guardian", about = _("World news from The Guardian."), url = "https://www.theguardian.com/world/rss" },
    { title = "Al Jazeera", about = _("World news from Al Jazeera."), url = "https://www.aljazeera.com/xml/rss/all.xml" },
    { title = "Ars Technica", about = _("Technology and science."), url = "https://feeds.arstechnica.com/arstechnica/index" },
    { title = "Hacker News", about = _("What programmers are reading today."), url = "https://news.ycombinator.com/rss" },
    { title = "NASA", about = _("Space and science from NASA."), url = "https://www.nasa.gov/feed/" },
    { title = "Nature", about = _("New research from the journal Nature."), url = "https://www.nature.com/nature.rss" },
}

-- ----------------------------------------------------------------------------
-- Fetching

local REDIRECT = { [301] = true, [302] = true, [303] = true, [307] = true, [308] = true }

-- What is at an address: its text and the address it ended up at, or nil.
local function get(url, resolve)
    local socketutil = require("socketutil")
    local lfs = require("libs/libkoreader-lfs")
    for _i = 1, 5 do
        local chunks, size = {}, 0
        local req = {
            url = url, method = "GET", redirect = false,
            sink = function(chunk)
                if not chunk then return 1 end
                size = size + #chunk
                if size > MAX_FEED then return nil, "too big" end
                chunks[#chunks + 1] = chunk
                return 1
            end,
            headers = {
                ["User-Agent"] = "khome-news/1.0",
                ["Accept"] = "application/rss+xml, application/atom+xml, application/xml;q=0.9, text/xml;q=0.9, */*;q=0.5",
                ["Accept-Encoding"] = "identity",
            },
        }
        local http
        if url:match("^https:") then
            http = require("ssl.https")
            req.redirect = nil -- LuaSec never follows them, and minds being told
            req.verify = "peer"
            if lfs.attributes("data/ca-bundle.crt", "mode") == "file" then
                req.cafile = "data/ca-bundle.crt"
            else
                req.capath = "/etc/ssl/certs"
            end
        else
            http = require("socket.http")
        end
        socketutil:set_timeout(8, 20)
        local ok, r, code, headers = pcall(http.request, req)
        socketutil:reset_timeout()
        code = tonumber(code)
        if not ok or not r or not code then return nil end
        if REDIRECT[code] and type(headers) == "table" and headers.location then
            url = resolve(url, headers.location)
            if not url then return nil end
        elseif code == 200 then
            return table.concat(chunks), url
        else
            return nil
        end
    end
    return nil
end

local function isOnline()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    return not ok or NetworkMgr:isOnline()
end

-- Do it now, or once Wi-Fi is on (KOReader asks).
local function whenOnline(go)
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or NetworkMgr:isOnline() then go() else NetworkMgr:runWhenOnline(go) end
end

-- ----------------------------------------------------------------------------

local App = {}

function App.open(ctx)
    local Kit = ctx.Kit
    local Feed = ctx.require("feed")
    local main
    local list_page = {} -- the page of each list of headlines the reader was on

    -- The feeds the reader chose: { { url = , title = }, ... }
    local feeds = ctx.setting("feeds")
    if type(feeds) ~= "table" then feeds = {} end
    local function saveFeeds()
        ctx.saveSetting("feeds", feeds)
    end

    -- What was fetched, in a file of its own:
    --   news[url] = { fetched = seconds, items = { ... } },  read = { [item id] = true }
    local store
    local function file()
        if store == nil then
            local ok, opened = pcall(function()
                return require("luasettings"):open(require("datastorage"):getSettingsDir() .. "/khome_news.lua")
            end)
            store = ok and opened or false
        end
        return store or nil
    end
    local news, read = {}, {}
    do
        local f = file()
        local n, r = f and f:readSetting("news"), f and f:readSetting("read")
        if type(n) == "table" then news = n end
        if type(r) == "table" then read = r end
    end
    local function save()
        local f = file()
        if not f then return end
        f:saveSetting("news", news)
        f:saveSetting("read", read)
        pcall(f.flush, f)
    end

    local function fetchedAt()
        local newest
        for _i, feed in ipairs(feeds) do
            local kept = news[feed.url]
            if kept and kept.fetched then newest = max(newest or 0, kept.fetched) end
        end
        return newest
    end

    -- The headlines of one feed, or of all of them, newest first.
    local function headlines(only)
        local out = {}
        for _i, feed in ipairs(feeds) do
            if not only or only == feed then
                for _j, it in ipairs(news[feed.url] and news[feed.url].items or {}) do
                    out[#out + 1] = { item = it, feed = feed }
                end
            end
        end
        table.sort(out, function(a, b)
            return (a.item.date or a.item.seen or 0) > (b.item.date or b.item.seen or 0)
        end)
        for i = #out, MAX_HEADLINES + 1, -1 do out[i] = nil end
        return out
    end

    local function unread(feed)
        local n = 0
        for _i, it in ipairs(news[feed.url] and news[feed.url].items or {}) do
            if not read[it.id] then n = n + 1 end
        end
        return n
    end

    -- "14:05" today, "Yesterday", "Tuesday" this week, else the date.
    local DAYS = { _("Sunday"), _("Monday"), _("Tuesday"), _("Wednesday"), _("Thursday"), _("Friday"), _("Saturday") }
    local function when(seconds, with_time)
        if not seconds then return nil end
        local now = os.time()
        local today = os.date("*t", now)
        local midnight = os.time{ year = today.year, month = today.month, day = today.day, hour = 0 }
        local clock = Kit.timeText(seconds)
        if seconds > now + 3600 then return os.date("%Y-%m-%d", seconds) end
        if seconds >= midnight then return clock end
        local day
        if seconds >= midnight - 86400 then
            day = _("Yesterday")
        elseif seconds >= midnight - 6 * 86400 then
            day = DAYS[os.date("*t", seconds).wday]
        else
            day = os.date("%Y-%m-%d", seconds)
        end
        return with_time and (day .. ", " .. clock) or day
    end

    -- Forget which articles were read once they are gone from every feed.
    local function tidy()
        local here = {}
        for _i, feed in ipairs(feeds) do
            for _j, it in ipairs(news[feed.url] and news[feed.url].items or {}) do here[it.id] = true end
        end
        for id in pairs(read) do
            if not here[id] then read[id] = nil end
        end
        local chosen = {}
        for _i, feed in ipairs(feeds) do chosen[feed.url] = true end
        for url in pairs(news) do
            if not chosen[url] then news[url] = nil end
        end
    end

    -- Fetch one feed and keep what it has. True when it worked.
    local function fetchOne(feed)
        local body = get(feed.url, Feed.resolve)
        local parsed = body and Feed.parse(body)
        if not parsed then return false end
        local kept = news[feed.url] or {}
        kept.items = Feed.merge(kept.items, parsed.items, os.time())
        kept.fetched = os.time()
        news[feed.url] = kept
        if (not feed.title or feed.title == "") and parsed.title ~= "" then feed.title = parsed.title end
        return true
    end

    local function redraw()
        local top = Kit.topPage()
        if top then top:update() end
    end

    -- Fetch every feed (or one) and show what came.
    local function fetch(only)
        local failed = {}
        local count = 0
        for i, feed in ipairs(feeds) do
            if not only or only == feed then
                count = count + 1
                local busy = Kit.busy(only and T(_("Getting the news from %1…"), feed.title)
                    or T(_("Getting the news: %1 (%2 of %3)…"), feed.title, i, #feeds))
                local ok = fetchOne(feed)
                busy:close()
                if not ok then failed[#failed + 1] = feed.title end
            end
        end
        if count == 0 then return end
        tidy()
        save()
        saveFeeds()
        redraw()
        if #failed == count then
            Kit.error(_("The news couldn't be fetched."), _("Check that Wi-Fi is on, then tap Look again."))
        elseif #failed > 0 then
            Kit.error(T(_("No news came from %1."), table.concat(failed, ", ")),
                _("The rest is up to date. Tap Look again to try once more."))
        end
    end

    local function lookAgain()
        whenOnline(fetch)
    end

    -- Back to the first page, from wherever the reader went.
    local function toMain()
        local guard = 0
        while Kit.topPage() and Kit.topPage() ~= main and guard < 8 do
            Kit.pop()
            guard = guard + 1
        end
        if Kit.topPage() == main then main:update() end
    end

    local function has(url)
        for _i, feed in ipairs(feeds) do
            if feed.url == url then return feed end
        end
        return nil
    end

    local function picture(size)
        return IconWidget:new{ file = ctx.dir .. "/icon.svg", width = size, height = size, alpha = false }
    end

    local function rule(width)
        return Kit.line(width, Size.line.medium, Blitbuffer.COLOR_GRAY)
    end

    -- ------------------------------------------------------------------------
    -- An article

    local function openWhole(it)
        local ok, KApps = pcall(require, "khome_apps")
        local browser = ok and KApps.get("browser")
        if not browser then
            return Kit.error(_("The Browser app isn't installed."), _("Get it in Apps, under Get apps, then try again."))
        end
        local opened, why = KApps.open(browser, ctx.shell, { url = it.link })
        if not opened then Kit.error(why or _("The Browser couldn't be opened."), _("Try again.")) end
    end

    local function article(entry)
        local it, feed = entry.item, entry.feed
        if not read[it.id] then
            read[it.id] = true
            save()
        end
        Kit.push(Kit.Page:new{
            title = feed.title,
            rows = function()
                local rows = { Kit.textRow(it.title, { role = "title" }) }
                local facts = {}
                local time = when(it.date, true)
                if time then facts[#facts + 1] = time end
                if it.author then facts[#facts + 1] = it.author end
                if #facts > 0 then rows[#rows + 1] = Kit.textRow(table.concat(facts, "  ·  "), { role = "small" }) end
                local pieces = Feed.chunks(it.text)
                for _i, piece in ipairs(pieces) do rows[#rows + 1] = Kit.textRow(piece) end
                if it.link then
                    local note
                    if #pieces == 0 then
                        note = _("This feed gives only the headline. Opens the website in the Browser.")
                    elseif it.cut then
                        note = _("This is the start of it. Opens the website in the Browser.")
                    else
                        note = _("Opens the website in the Browser.")
                    end
                    rows[#rows + 1] = Kit.row{
                        title = _("Read it on the website"),
                        subtitle = note,
                        chevron = true,
                        on_tap = function() whenOnline(function() openWhole(it) end) end,
                    }
                elseif #pieces == 0 then
                    rows[#rows + 1] = Kit.textRow(_("This feed gives only the headline."))
                end
                return rows
            end,
        })
    end

    -- ------------------------------------------------------------------------
    -- Headlines

    -- A headline may take three lines; under it, where it is from and when.
    local Headline = Kit.Row:extend{}
    function Headline:textBlock(width)
        local spec = self.spec
        return VerticalGroup:new{
            align = "left",
            Kit.text(spec.title, "body", { width = width, wrap = true, max_lines = 3, bold = spec.bold }),
            Kit.text(spec.subtitle, "small", { width = width }),
        }
    end

    local function headlineRows(only)
        local rows = {}
        for _i, entry in ipairs(headlines(only)) do
            local it = entry.item
            local under = {}
            if not only then under[#under + 1] = entry.feed.title end
            under[#under + 1] = when(it.date or it.seen)
            rows[#rows + 1] = Headline:new{ spec = {
                title = it.title,
                subtitle = table.concat(under, "  ·  "),
                bold = not read[it.id],
                on_tap = function() article(entry) end,
            } }
        end
        return rows
    end

    -- A picture, a heading, a sentence and one button, in the middle.
    local function invitation(width, height, heading, text, button)
        local ts, pad = Kit.touch_size(), Kit.pad()
        local inner = min(width - 4 * pad, ts * 7)
        return CenterContainer:new{
            dimen = Geom:new{ w = width, h = height },
            VerticalGroup:new{
                align = "center",
                picture(math.floor(min(ts * 2.5, height / 3))),
                VerticalSpan:new{ width = pad },
                Kit.text(heading, "title", { width = inner, wrap = true, align = "center" }),
                VerticalSpan:new{ width = pad },
                Kit.text(text, "body", { width = inner, wrap = true, align = "center" }),
                VerticalSpan:new{ width = 2 * pad },
                Kit.button{ text = button.text, primary = true, on_tap = button.on_tap },
            },
        }
    end

    -- When the news was fetched, and the button that fetches it again.
    local function footer(width, only)
        local fetched = only and news[only.url] and news[only.url].fetched or (not only and fetchedAt())
        local ts, pad = Kit.touch_size(), Kit.pad()
        local button = Kit.button{
            text = _("Look again"),
            on_tap = function() whenOnline(function() fetch(only) end) end,
        }
        local text_w = width - button:getSize().w - 3 * pad
        local words = Kit.text(fetched and T(_("Updated %1"), when(fetched, true)) or _("Not fetched yet"),
            "small", { width = text_w })
        local dimen = Geom:new{ w = width, h = ts + pad }
        return VerticalGroup:new{
            align = "left",
            rule(width),
            OverlapGroup:new{
                dimen = dimen:copy(),
                allow_mirroring = false,
                LeftContainer:new{ dimen = dimen:copy(), HorizontalGroup:new{ HorizontalSpan:new{ width = pad }, words } },
                RightContainer:new{ dimen = dimen:copy(), HorizontalGroup:new{ button, HorizontalSpan:new{ width = pad } } },
            },
        }
    end

    -- A page of headlines: every feed's, or one feed's.
    local function headlinesPage(only, add)
        local key = only and only.url or "all"
        return Kit.Page:new{
            title = only and only.title or ctx.app.name,
            right = not only and { text = _("Feeds"), on_tap = function() add.feeds() end } or nil,
            build = function(_page, width, height)
                if #feeds == 0 then
                    return invitation(width, height, _("The news you choose"),
                        _("Pick the websites you read. Their headlines and articles are kept here, to read without Wi-Fi."),
                        { text = _("Choose what to read"), on_tap = function() add.choose() end })
                end
                local rows = headlineRows(only)
                if #rows == 0 then
                    return invitation(width, height, _("No news yet"),
                        _("The news hasn't been fetched. It needs Wi-Fi."),
                        { text = _("Look again"), on_tap = function() whenOnline(function() fetch(only) end) end })
                end
                return Kit.List:new{
                    width = width, height = height, rows = rows, page = list_page[key],
                    on_page_change = function(n) list_page[key] = n end,
                }
            end,
            footer = function(_page, width)
                if #feeds == 0 or #headlines(only) == 0 then return nil end
                return footer(width, only)
            end,
        }
    end

    -- ------------------------------------------------------------------------
    -- Feeds

    local pages = {}

    local function addFeed(url, title)
        local feed = has(url)
        if feed then return feed end
        feed = { url = url, title = title }
        feeds[#feeds + 1] = feed
        saveFeeds()
        return feed
    end

    -- Find the feed at an address the reader typed, add it and show the news.
    local function addAddress(typed)
        local url = Feed.normalize(typed)
        if not url then
            return Kit.error(_("That isn't a website's address."), _("Type one like example.com, then try again."))
        end
        whenOnline(function()
            local busy = Kit.busy(T(_("Looking for news at %1…"), Feed.host(url) or url))
            local body, final = get(url, Feed.resolve)
            local parsed, why
            if body then
                parsed, why = Feed.parse(body)
                if not parsed and why == "page" then
                    -- A website's own address: the page says where its feed is.
                    local found = Feed.discover(body, final)
                    body, final = nil, nil
                    if found then body, final = get(found, Feed.resolve) end
                    parsed = body and Feed.parse(body) or nil
                end
            end
            busy:close()
            if not body then
                if why == "page" then
                    return Kit.error(_("That website doesn't say where its news feed is."),
                        _("Look on the website for a link named RSS or Feed, and type that address."))
                end
                return Kit.error(_("Nothing could be fetched from that address."),
                    _("Check the address and that Wi-Fi is on, then try again."))
            end
            if not parsed then
                return Kit.error(_("No news feed was found at that address."),
                    _("Look on the website for a link named RSS or Feed, and type that address."))
            end
            local title = parsed.title ~= "" and parsed.title or Feed.host(final) or final
            local feed = addFeed(final, title)
            news[feed.url] = { fetched = os.time(), items = Feed.merge(nil, parsed.items, os.time()) }
            save()
            toMain()
        end)
    end

    function pages.choose()
        Kit.push(Kit.Page:new{
            title = _("Add news"),
            rows = function()
                local rows = {
                    Kit.row{
                        title = _("Type a website's address"),
                        subtitle = _("Any website that publishes its news as a feed."),
                        chevron = true,
                        on_tap = function()
                            Kit.input{
                                title = _("A website's address"),
                                hint = "example.com",
                                ok_text = _("Add"),
                                on_done = addAddress,
                            }
                        end,
                    },
                }
                local left = {}
                for _i, s in ipairs(SUGGESTIONS) do
                    if not has(s.url) then left[#left + 1] = s end
                end
                if #left > 0 then rows[#rows + 1] = Kit.sectionHeader(_("Suggestions")) end
                for _i, s in ipairs(left) do
                    rows[#rows + 1] = Kit.row{
                        title = s.title,
                        subtitle = s.about,
                        value = _("Add"),
                        on_tap = function()
                            local feed = addFeed(s.url, s.title)
                            redraw()
                            whenOnline(function() fetch(feed) end)
                        end,
                    }
                end
                return rows
            end,
        })
    end

    local function remove(feed)
        Kit.confirm{
            text = T(_("Remove %1 from your news?"), feed.title),
            ok_text = _("Remove"),
            on_ok = function()
                for i, f in ipairs(feeds) do
                    if f == feed then
                        table.remove(feeds, i)
                        break
                    end
                end
                saveFeeds()
                tidy()
                save()
                redraw()
            end,
        }
    end

    function pages.feeds()
        Kit.push(Kit.Page:new{
            title = _("Feeds"),
            rows = function()
                local rows = {}
                for _i, feed in ipairs(feeds) do
                    local n = unread(feed)
                    rows[#rows + 1] = Kit.row{
                        title = feed.title,
                        subtitle = Feed.host(feed.url),
                        value = n > 0 and T(_("%1 new"), n) or nil,
                        chevron = true,
                        on_tap = function()
                            Kit.sheet{
                                title = feed.title,
                                items = {
                                    { text = _("Show only its news"), primary = true,
                                      on_tap = function() Kit.push(headlinesPage(feed, pages)) end },
                                    { text = _("Remove it"), on_tap = function() remove(feed) end },
                                },
                            }
                        end,
                    }
                end
                rows[#rows + 1] = Kit.row{
                    title = _("Add news"),
                    subtitle = _("Pick from suggestions, or type a website's address."),
                    chevron = true,
                    on_tap = pages.choose,
                }
                return rows
            end,
        })
    end

    main = headlinesPage(nil, pages)
    Kit.push(main)

    -- Old news is shown at once and replaced when Wi-Fi is on; with none to show,
    -- ask for Wi-Fi.
    if #feeds > 0 then
        local fetched = fetchedAt()
        local showing = #headlines() > 0
        if not showing or (os.time() - (fetched or 0) > STALE and isOnline()) then
            UIManager:scheduleIn(0.2, function()
                if Kit.topPage() ~= main then return end
                if showing then fetch() else lookAgain() end
            end)
        end
    end
end

return App
