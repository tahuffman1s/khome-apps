--[[
Weather: now, the hours ahead and the week, for the places the reader chooses.

The forecast comes from Open-Meteo (no account, no key) and is kept on the device, so
the app opens at once and still has something to show without Wi-Fi: a forecast
fetched this morning knows this evening's weather too. forecast.lua holds everything
that isn't a screen.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Font = require("ui/font")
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
local Widget = require("ui/widget/widget")
local T = require("ffi/util").template
local _ = require("gettext")

local floor, max, min = math.floor, math.max, math.min

local STALE = 30 * 60        -- look again by itself when the forecast is older than this
local RAIN_WORTH_SAYING = 20 -- percent; under this a chance of rain is left out

-- ----------------------------------------------------------------------------
-- Asking the service

local function decode(body)
    local ok, rapidjson = pcall(require, "rapidjson")
    if ok then
        local good, value = pcall(rapidjson.decode, body)
        return good and type(value) == "table" and value or nil
    end
    local good, value = pcall(function() return require("json").decode(body) end)
    return good and type(value) == "table" and value or nil
end

-- The answer to one question, as a table, or nil.
local function ask(url)
    local socketutil = require("socketutil")
    local ltn12 = require("ltn12")
    local lfs = require("libs/libkoreader-lfs")
    local chunks = {}
    local req = {
        url = url, method = "GET", sink = ltn12.sink.table(chunks),
        headers = { ["User-Agent"] = "khome-weather/1.0", ["Accept"] = "application/json",
                    ["Accept-Encoding"] = "identity" },
    }
    local http
    if url:match("^https:") then
        http = require("ssl.https")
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
    local ok, r, code = pcall(http.request, req)
    socketutil:reset_timeout()
    if not ok or not r or tonumber(code) ~= 200 then return nil end
    return decode(table.concat(chunks))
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
-- A week's temperatures on one scale: a grey track with the day's own span in black.

local RangeBar = Widget:extend{ width = 0, height = 0, thick = 0, from = 0, to = 1 }

function RangeBar:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function RangeBar:paintTo(bb, x, y)
    local h = self.thick
    local top = y + floor((self.height - h) / 2)
    bb:paintRoundedRect(x, top, self.width, h, Blitbuffer.COLOR_LIGHT_GRAY, floor(h / 2))
    local w = max(h, floor((self.to - self.from) * self.width + 0.5))
    local left = min(x + floor(self.from * self.width + 0.5), x + self.width - w)
    bb:paintRoundedRect(left, top, w, h, Blitbuffer.COLOR_BLACK, floor(h / 2))
end

-- ----------------------------------------------------------------------------

local App = {}

function App.open(ctx)
    local Kit = ctx.Kit
    local Forecast = ctx.require("forecast")
    local page

    local places = ctx.setting("places")
    if type(places) ~= "table" then places = {} end
    local chosen = tonumber(ctx.setting("chosen")) or 1
    if chosen < 1 or chosen > #places then chosen = 1 end

    local function place()
        return places[chosen]
    end

    local function unit()
        local u = ctx.setting("unit")
        if u == "c" or u == "f" then return u end
        return Forecast.unitFor(place())
    end

    local function savePlaces()
        ctx.saveSetting("places", places)
        ctx.saveSetting("chosen", chosen)
    end

    -- Forecasts are kept in a file of their own, one for each place.
    local store
    local function forecasts()
        if store == nil then
            local ok, opened = pcall(function()
                return require("luasettings"):open(require("datastorage"):getSettingsDir() .. "/khome_weather.lua")
            end)
            store = ok and opened or false
        end
        return store or nil
    end
    local function key(p)
        return string.format("%.3f,%.3f", p.lat, p.lon)
    end
    local function kept(p)
        local s = forecasts()
        local data = s and p and s:readSetting(key(p))
        return type(data) == "table" and data or nil
    end
    local function keep(p, data)
        local s = forecasts()
        if not s then return end
        if data then s:saveSetting(key(p), data) else s:delSetting(key(p)) end
        pcall(s.flush, s)
    end

    local function picture(name, size)
        return IconWidget:new{
            file = ctx.dir .. "/icons/" .. name .. ".svg", width = size, height = size, alpha = false,
        }
    end

    -- Fetch the chosen place's forecast and show it.
    local function fetch()
        local p = place()
        if not p then return end
        local busy = Kit.busy(T(_("Getting the weather for %1…"), p.name))
        local decoded = ask(Forecast.forecastUrl(p))
        local data = decoded and Forecast.parse(decoded, os.time())
        busy:close()
        if data then
            keep(p, data)
        else
            Kit.error(_("The weather couldn't be fetched."), _("Check that Wi-Fi is on, then tap Look again."))
        end
        if page and Kit.topPage() == page then page:update() end
    end

    local function lookAgain()
        whenOnline(fetch)
    end

    -- Back to the weather itself, from wherever the reader went.
    local function toWeather()
        local guard = 0
        while Kit.topPage() and Kit.topPage() ~= page and guard < 8 do
            Kit.pop()
            guard = guard + 1
        end
        if Kit.topPage() == page then page:update() end
    end

    local function show(i)
        chosen = i
        savePlaces()
        toWeather()
        local data = kept(place())
        if not data or os.time() - (data.fetched or 0) > STALE or not Forecast.view(data, os.time()) then
            if data and not isOnline() then return end -- an older forecast is on screen; leave Wi-Fi alone
            lookAgain()
        end
    end

    local function addPlace()
        Kit.input{
            title = _("Add a place"),
            hint = _("A town or city"),
            ok_text = _("Search"),
            on_done = function(typed)
                typed = tostring(typed or ""):gsub("^%s+", ""):gsub("%s+$", "")
                if typed == "" then return end
                whenOnline(function()
                    local language = tostring(G_reader_settings:readSetting("language") or "en"):match("^%a%a") or "en"
                    local busy = Kit.busy(T(_("Looking for %1…"), typed))
                    local decoded = ask(Forecast.searchUrl(typed, language:lower()))
                    busy:close()
                    if not decoded then
                        return Kit.error(_("The search didn't work."), _("Check that Wi-Fi is on, then try again."))
                    end
                    local found = Forecast.places(decoded)
                    if #found == 0 then
                        return Kit.error(T(_("No place called “%1” was found."), typed),
                            _("Check the spelling, or try a bigger town nearby."))
                    end
                    local items = {}
                    for i, p in ipairs(found) do items[i] = { p.name, i, Forecast.whereabouts(p) } end
                    Kit.choice{
                        title = _("Which one?"),
                        items = items,
                        on_choose = function(i)
                            local p = found[i]
                            for n, old in ipairs(places) do
                                if key(old) == key(p) then return show(n) end
                            end
                            table.insert(places, p)
                            show(#places)
                        end,
                    }
                end)
            end,
        }
    end

    local function remove(i)
        local p = places[i]
        Kit.confirm{
            text = T(_("Remove %1 from your places?"), p.name),
            ok_text = _("Remove"),
            on_ok = function()
                keep(p, nil)
                table.remove(places, i)
                if chosen > i or chosen > #places then chosen = max(1, chosen - 1) end
                savePlaces()
                local top = Kit.topPage()
                if top then top:update() end
            end,
        }
    end

    local function options()
        Kit.push(Kit.Page:new{
            title = _("Places and units"),
            rows = function()
                local rows = { Kit.sectionHeader(_("Places")) }
                for i, p in ipairs(places) do
                    local items = {}
                    if i ~= chosen then
                        items[#items + 1] = { text = _("Show this place"), primary = true, on_tap = function() show(i) end }
                    end
                    items[#items + 1] = { text = _("Remove this place"), on_tap = function() remove(i) end }
                    rows[#rows + 1] = Kit.row{
                        title = p.name,
                        subtitle = Forecast.whereabouts(p),
                        bold = i == chosen,
                        value = i == chosen and _("Showing") or nil,
                        chevron = true,
                        on_tap = function() Kit.sheet{ title = p.name, items = items } end,
                    }
                end
                rows[#rows + 1] = Kit.row{
                    title = _("Add a place"),
                    subtitle = _("Search for a town or city by name."),
                    chevron = true,
                    on_tap = addPlace,
                }
                rows[#rows + 1] = Kit.sectionHeader(_("Units"))
                rows[#rows + 1] = Kit.choiceRow{
                    title = _("Temperature"),
                    subtitle = _("Wind is in mph with °F, and in km/h with °C."),
                    items = { { "°F", "f" }, { "°C", "c" } },
                    value_func = unit,
                    on_choose = function(u, row)
                        ctx.saveSetting("unit", u)
                        if row then row:update() end
                    end,
                }
                rows[#rows + 1] = Kit.textRow(_("Weather data by Open-Meteo.com."))
                return rows
            end,
        })
    end

    -- ------------------------------------------------------------------------
    -- The screen

    -- A picture, a heading, a sentence and one button, in the middle.
    local function invitation(width, height, icon, heading, text, button)
        local ts, pad = Kit.touch_size(), Kit.pad()
        local inner = min(width - 4 * pad, ts * 7)
        return CenterContainer:new{
            dimen = Geom:new{ w = width, h = height },
            VerticalGroup:new{
                align = "center",
                picture(icon, min(ts * 3, floor(height / 3))),
                VerticalSpan:new{ width = pad },
                Kit.text(heading, "title", { width = inner }),
                VerticalSpan:new{ width = pad },
                Kit.text(text, "body", { width = inner, wrap = true, align = "center" }),
                VerticalSpan:new{ width = 2 * pad },
                Kit.button{ text = button.text, primary = true, on_tap = button.on_tap },
            },
        }
    end

    local function rule(width)
        return Kit.line(width, Size.line.medium, Blitbuffer.COLOR_GRAY)
    end

    -- Now: a big picture, a very big temperature, and what it is like out.
    local function hero(view, width, u)
        local ts, pad = Kit.touch_size(), Kit.pad()
        local now = view.now
        local icon_size = min(floor(ts * 2.2), floor(width * 0.3))
        local text_w = width - icon_size - 5 * pad
        local big = Font:getFace("cfont", floor(Kit.fontSize("title") * 2.8))
        local details = {}
        if now.feels then details[#details + 1] = T(_("Feels like %1"), Forecast.temp(now.feels, u)) end
        if view.today then
            details[#details + 1] = T(_("High %1"), Forecast.temp(view.today.hi, u))
            details[#details + 1] = T(_("Low %1"), Forecast.temp(view.today.lo, u))
        end
        local words = VerticalGroup:new{
            align = "left",
            Kit.text(Forecast.temp(now.temp, u), "title", { face = big, bold = true, width = text_w }),
            Kit.text(Forecast.describe(now.code), "title", { width = text_w }),
            Kit.text(table.concat(details, "  ·  "), "small", { width = text_w, wrap = true, max_lines = 2 }),
        }
        local group = HorizontalGroup:new{
            align = "center",
            picture(Forecast.icon(now.code, now.day), icon_size),
            HorizontalSpan:new{ width = 2 * pad },
            words,
        }
        return CenterContainer:new{
            dimen = Geom:new{ w = width, h = max(icon_size, words:getSize().h) + pad },
            group,
        }
    end

    -- Four things worth a glance, side by side.
    local function facts(view, width, u, twelve)
        local pad = Kit.pad()
        local now, today = view.now, view.today
        local sun_label, sun_time = _("Sunset"), today and today.sunset
        if today and today.sunrise and view.clock < today.sunrise then
            sun_label, sun_time = _("Sunrise"), today.sunrise
        elseif today and today.sunset and view.clock >= today.sunset and view.days[2] then
            sun_label, sun_time = _("Sunrise"), view.days[2].sunrise
        end
        local list = {
            { _("Wind"), Forecast.wind(now.wind, u) },
            { _("Humidity"), Forecast.percent(now.humidity) },
            { _("Rain"), Forecast.percent(today and today.rain or now.rain) },
            { sun_label, Forecast.clock(sun_time, twelve) },
        }
        local each = floor(width / #list)
        local row = HorizontalGroup:new{ align = "center" }
        local height = 0
        local cells = {}
        for i, fact in ipairs(list) do
            cells[i] = VerticalGroup:new{
                align = "center",
                Kit.text(fact[1], "small", { width = each - pad }),
                Kit.text(fact[2], "body", { width = each - pad, bold = true }),
            }
            height = max(height, cells[i]:getSize().h)
        end
        height = height + pad
        for _i, cell in ipairs(cells) do
            table.insert(row, CenterContainer:new{ dimen = Geom:new{ w = each, h = height }, cell })
        end
        return row
    end

    -- The hours ahead, every other one.
    local function hours(view, width, u, twelve)
        local ts, pad = Kit.touch_size(), Kit.pad()
        local count = max(4, min(8, floor(width / (ts * 1.4))))
        local each = floor(width / count)
        local icon_size = min(floor(ts * 0.75), each - 2 * pad)
        local cells = {}
        local height = 0
        for n = 1, count do
            local hour = view.hours[(n - 1) * 2 + 1]
            if not hour then break end
            local rain = hour.rain and hour.rain >= RAIN_WORTH_SAYING and Forecast.percent(hour.rain) or " "
            local cell = VerticalGroup:new{
                align = "center",
                Kit.text(n == 1 and _("Now") or Forecast.clock(hour.t, twelve, true), "small", { width = each - pad }),
                picture(Forecast.icon(hour.code, hour.day), icon_size),
                Kit.text(Forecast.temp(hour.temp, u), "body", { width = each - pad, bold = true }),
                Kit.text(rain, "small", { width = each - pad }),
            }
            cells[#cells + 1] = cell
            height = max(height, cell:getSize().h)
        end
        height = height + pad
        local row = HorizontalGroup:new{ align = "center" }
        for _i, cell in ipairs(cells) do
            table.insert(row, CenterContainer:new{ dimen = Geom:new{ w = each, h = height }, cell })
        end
        return row
    end

    -- One day of the week: its name, its weather, and where it sits between the
    -- week's coldest night and warmest afternoon.
    local function dayRow(view, day, width, height, u)
        local pad = Kit.pad()
        local name_w = floor(width * 0.27)
        local icon_size = min(floor(height * 0.8), floor(Kit.touch_size() * 0.65))
        local rain_w = floor(width * 0.13)
        local temp_w = floor(width * 0.12)
        local bar_w = width - 2 * pad - name_w - icon_size - rain_w - 2 * temp_w - 2 * pad
        local span = max(1, view.week_hi - view.week_lo)
        local function cell(Container, w, widget)
            return Container:new{ dimen = Geom:new{ w = w, h = height }, widget }
        end
        local name = day == view.today and _("Today") or Forecast.dayName(day.date)
        local rain = day.rain and day.rain >= RAIN_WORTH_SAYING and Forecast.percent(day.rain) or ""
        return HorizontalGroup:new{
            align = "center",
            HorizontalSpan:new{ width = pad },
            cell(LeftContainer, name_w, Kit.text(name, "body", { width = name_w, bold = day == view.today })),
            cell(CenterContainer, icon_size, picture(Forecast.icon(day.code, true), icon_size)),
            cell(CenterContainer, rain_w, Kit.text(rain, "small", { width = rain_w })),
            cell(RightContainer, temp_w, Kit.text(Forecast.temp(day.lo, u), "body", { width = temp_w })),
            HorizontalSpan:new{ width = pad },
            RangeBar:new{
                width = max(1, bar_w), height = height, thick = max(4, floor(Kit.mm(1.4) * Kit.scale())),
                from = (day.lo - view.week_lo) / span, to = (day.hi - view.week_lo) / span,
            },
            HorizontalSpan:new{ width = pad },
            cell(RightContainer, temp_w, Kit.text(Forecast.temp(day.hi, u), "body", { width = temp_w, bold = true })),
            HorizontalSpan:new{ width = pad },
        }
    end

    local function weather(view, width, height)
        local ts = Kit.touch_size()
        local u, twelve = unit(), Kit.twelveHour()
        local top = hero(view, width, u)
        local glance = facts(view, width, u, twelve)
        local ahead = hours(view, width, u, twelve)
        local line_h = rule(width):getSize().h
        local row_min = Kit.text("0", "body"):getSize().h
        -- What doesn't fit a small screen is left out, the week last.
        local room = height - top:getSize().h - line_h
        if room - glance:getSize().h - ahead:getSize().h - 2 * line_h < 3 * row_min then
            ahead:free()
            ahead = nil
        else
            room = room - ahead:getSize().h - line_h
        end
        if room - glance:getSize().h - line_h < 3 * row_min then
            glance:free()
            glance = nil
        else
            room = room - glance:getSize().h - line_h
        end
        local group = VerticalGroup:new{ align = "left", top, rule(width) }
        if glance then
            table.insert(group, glance)
            table.insert(group, rule(width))
        end
        if ahead then
            table.insert(group, ahead)
            table.insert(group, rule(width))
        end
        local count = min(#view.days, floor(room / row_min))
        if count > 0 then
            local row_h = min(floor(room / count), floor(ts * 0.95))
            for i = 1, count do
                table.insert(group, dayRow(view, view.days[i], width, row_h, u))
            end
        end
        return group
    end

    page = Kit.Page:new{
        title = function()
            local p = place()
            return p and p.name or ctx.app.name
        end,
        right = { text = _("Options"), on_tap = options },
        build = function(_page, width, height)
            local p = place()
            if not p then
                return invitation(width, height, "partly-day", _("Weather for any place"),
                    _("Choose a town or city to see its weather now, for the hours ahead and for the week."),
                    { text = _("Choose a place"), on_tap = addPlace })
            end
            local view = Forecast.view(kept(p), os.time())
            if not view then
                return invitation(width, height, "cloudy", _("No weather yet"),
                    T(_("The weather for %1 hasn't been fetched. It needs Wi-Fi."), p.name),
                    { text = _("Look again"), on_tap = lookAgain })
            end
            return weather(view, width, height)
        end,
        footer = function(_page, width)
            local p = place()
            local data = kept(p)
            if not p or not data or not Forecast.view(data, os.time()) then return nil end
            local ts, pad = Kit.touch_size(), Kit.pad()
            local when = Kit.timeText(data.fetched)
            if os.date("%Y-%m-%d", data.fetched) ~= os.date("%Y-%m-%d") then
                when = Forecast.dayName(os.date("%Y-%m-%d", data.fetched)) .. ", " .. when
            end
            local button = Kit.button{ text = _("Look again"), on_tap = lookAgain }
            local text_w = width - button:getSize().w - 3 * pad
            local words = VerticalGroup:new{
                align = "left",
                Kit.text(T(_("Updated %1"), when), "small", { width = text_w }),
                Kit.text(_("Weather data by Open-Meteo.com"), "small", { width = text_w, wrap = true, max_lines = 2 }),
            }
            local dimen = Geom:new{ w = width, h = max(ts, words:getSize().h) + pad }
            return VerticalGroup:new{
                align = "left",
                rule(width),
                OverlapGroup:new{
                    dimen = dimen:copy(),
                    allow_mirroring = false,
                    LeftContainer:new{
                        dimen = dimen:copy(),
                        HorizontalGroup:new{
                            HorizontalSpan:new{ width = pad },
                            words,
                        },
                    },
                    RightContainer:new{
                        dimen = dimen:copy(),
                        HorizontalGroup:new{ button, HorizontalSpan:new{ width = pad } },
                    },
                },
            }
        end,
    }
    Kit.push(page)

    -- An old forecast is shown at once and replaced when Wi-Fi is on; with none to
    -- show, ask for Wi-Fi.
    local p = place()
    if p then
        local data = kept(p)
        local showing = data and Forecast.view(data, os.time())
        if not showing or (os.time() - (data.fetched or 0) > STALE and isOnline()) then
            UIManager:scheduleIn(0.2, function()
                if Kit.topPage() ~= page then return end
                if showing then fetch() else lookAgain() end
            end)
        end
    end
end

return App
