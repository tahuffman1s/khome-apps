--[[
The Weather app's forecasts: the addresses to ask Open-Meteo, what its answers mean,
and how a forecast is worded. Plain Lua (no screen, no network), so it can be tested
on its own: tools/tests/weather_forecast.lua.

    Forecast.forecastUrl(place)           place = { lat = , lon = }
    Forecast.searchUrl(name)
    Forecast.places(decoded)              a search's answer -> { { name, region, country, cc, lat, lon }, ... }
    Forecast.parse(decoded, fetched)      a forecast's answer -> data to keep, or nil
    Forecast.view(data, now)              what to show at `now` (seconds), or nil when it is too old

Everything is kept in Celsius and km/h, with times as the place's own clock reads them
("2026-12-04T15:00"), and turned into the reader's units when shown.
--]]

local _ = require("gettext")

local Forecast = {
    -- Both can be pointed elsewhere for tests.
    API = os.getenv("KHOME_WEATHER_API") or "https://api.open-meteo.com",
    GEO = os.getenv("KHOME_WEATHER_GEO") or "https://geocoding-api.open-meteo.com",
    DAYS = 7,
    FRESH = 90 * 60, -- for this long, "now" is what the service measured
}

local floor = math.floor

local function num(v)
    if type(v) == "number" then return v end
    return false
end

local function escape(text)
    return (tostring(text):gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", c:byte()) end))
end

function Forecast.forecastUrl(place)
    return string.format("%s/v1/forecast?latitude=%.4f&longitude=%.4f"
        .. "&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,is_day"
        .. "&hourly=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,"
        .. "precipitation_probability,is_day"
        .. "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,sunrise,sunset"
        .. "&timezone=auto&forecast_days=%d",
        Forecast.API, place.lat, place.lon, Forecast.DAYS)
end

function Forecast.searchUrl(name, language)
    return string.format("%s/v1/search?name=%s&count=8&language=%s&format=json",
        Forecast.GEO, escape(name), escape(language or "en"))
end

--- The places a search found.
function Forecast.places(decoded)
    local out = {}
    if type(decoded) ~= "table" or type(decoded.results) ~= "table" then return out end
    for _i, r in ipairs(decoded.results) do
        if type(r) == "table" and type(r.name) == "string" and num(r.latitude) and num(r.longitude) then
            out[#out + 1] = {
                name = r.name,
                region = type(r.admin1) == "string" and r.admin1 ~= r.name and r.admin1 or nil,
                country = type(r.country) == "string" and r.country or nil,
                cc = type(r.country_code) == "string" and r.country_code:upper() or nil,
                lat = r.latitude, lon = r.longitude,
            }
        end
    end
    return out
end

--- "Oregon, United States": what tells two places of the same name apart.
function Forecast.whereabouts(place)
    local parts = {}
    if place.region then parts[#parts + 1] = place.region end
    if place.country then parts[#parts + 1] = place.country end
    return table.concat(parts, ", ")
end

-- The countries that read temperatures in Fahrenheit.
local FAHRENHEIT = { US = true, BS = true, BZ = true, KY = true, LR = true, PW = true, FM = true, MH = true }

function Forecast.unitFor(place)
    return place and FAHRENHEIT[place.cc or ""] and "f" or "c"
end

local function isTime(v)
    return type(v) == "string" and v:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d") ~= nil
end

--- Keep what the app shows of a forecast. nil when the answer isn't a forecast.
function Forecast.parse(decoded, fetched)
    if type(decoded) ~= "table" then return nil end
    local c, h, d = decoded.current, decoded.hourly, decoded.daily
    if type(c) ~= "table" or type(h) ~= "table" or type(d) ~= "table" then return nil end
    if type(h.time) ~= "table" or type(d.time) ~= "table" or not num(c.temperature_2m) then return nil end
    local data = {
        fetched = fetched or os.time(),
        offset = num(decoded.utc_offset_seconds) or 0,
        current = {
            t = isTime(c.time) and c.time or false,
            temp = c.temperature_2m,
            feels = num(c.apparent_temperature),
            humidity = num(c.relative_humidity_2m),
            code = num(c.weather_code),
            wind = num(c.wind_speed_10m),
            day = c.is_day ~= 0,
        },
        hours = {},
        days = {},
    }
    local function at(list, i)
        return type(list) == "table" and num(list[i]) or false
    end
    for i, t in ipairs(h.time) do
        if isTime(t) and at(h.temperature_2m, i) then
            data.hours[#data.hours + 1] = {
                t = t,
                temp = at(h.temperature_2m, i),
                feels = at(h.apparent_temperature, i),
                humidity = at(h.relative_humidity_2m, i),
                code = at(h.weather_code, i),
                wind = at(h.wind_speed_10m, i),
                rain = at(h.precipitation_probability, i),
                day = at(h.is_day, i) ~= 0,
            }
        end
    end
    for i, date in ipairs(d.time) do
        if type(date) == "string" and date:match("^%d%d%d%d%-%d%d%-%d%d$")
                and at(d.temperature_2m_max, i) and at(d.temperature_2m_min, i) then
            local rise = type(d.sunrise) == "table" and d.sunrise[i]
            local set = type(d.sunset) == "table" and d.sunset[i]
            data.days[#data.days + 1] = {
                date = date,
                code = at(d.weather_code, i),
                hi = at(d.temperature_2m_max, i),
                lo = at(d.temperature_2m_min, i),
                rain = at(d.precipitation_probability_max, i),
                sunrise = isTime(rise) and rise or false,
                sunset = isTime(set) and set or false,
            }
        end
    end
    if #data.hours == 0 or #data.days == 0 then return nil end
    return data
end

--- The place's own clock at `now`: "2026-12-04T15:07".
function Forecast.localTime(data, now)
    return os.date("!%Y-%m-%dT%H:%M", now + (data.offset or 0))
end

--[[
What to show at `now`: { now = , hours = , days = , today = , week_lo = , week_hi = }.
A forecast fetched a while ago is still good: "now" then comes from its hour-by-hour
part. nil once the forecast has run out.
--]]
function Forecast.view(data, now)
    if type(data) ~= "table" or type(data.hours) ~= "table" or type(data.days) ~= "table" then return nil end
    local clock = Forecast.localTime(data, now)
    local hour_key = clock:sub(1, 13) .. ":00"
    local today = clock:sub(1, 10)
    local first
    for i, hour in ipairs(data.hours) do
        if hour.t >= hour_key then
            first = i
            break
        end
    end
    if not first then return nil end
    local view = { hours = {}, days = {}, clock = clock }
    for i = first, #data.hours do view.hours[#view.hours + 1] = data.hours[i] end
    for _i, day in ipairs(data.days) do
        if day.date >= today then view.days[#view.days + 1] = day end
    end
    if #view.days == 0 then return nil end
    view.today = view.days[1].date == today and view.days[1] or nil
    local age = now - (data.fetched or 0)
    if data.current and age >= 0 and age < Forecast.FRESH then
        view.now = data.current
    else
        view.now = view.hours[1]
        view.estimated = true
    end
    for _i, day in ipairs(view.days) do
        view.week_lo = math.min(view.week_lo or day.lo, day.lo)
        view.week_hi = math.max(view.week_hi or day.hi, day.hi)
    end
    return view
end

-- ----------------------------------------------------------------------------
-- Words and pictures

-- The service's weather codes (WMO 4677, the few it uses): words, picture by day, by night.
local CODES = {
    [0] = { _("Clear"), "clear-day", "clear-night" },
    [1] = { _("Mostly clear"), "clear-day", "clear-night" },
    [2] = { _("Partly cloudy"), "partly-day", "partly-night" },
    [3] = { _("Cloudy"), "cloudy" },
    [45] = { _("Fog"), "fog" },
    [48] = { _("Freezing fog"), "fog" },
    [51] = { _("Light drizzle"), "drizzle" },
    [53] = { _("Drizzle"), "drizzle" },
    [55] = { _("Heavy drizzle"), "drizzle" },
    [56] = { _("Freezing drizzle"), "sleet" },
    [57] = { _("Freezing drizzle"), "sleet" },
    [61] = { _("Light rain"), "rain" },
    [63] = { _("Rain"), "rain" },
    [65] = { _("Heavy rain"), "heavy-rain" },
    [66] = { _("Freezing rain"), "sleet" },
    [67] = { _("Freezing rain"), "sleet" },
    [71] = { _("Light snow"), "snow" },
    [73] = { _("Snow"), "snow" },
    [75] = { _("Heavy snow"), "snow" },
    [77] = { _("Snow"), "snow" },
    [80] = { _("Light showers"), "rain" },
    [81] = { _("Showers"), "rain" },
    [82] = { _("Heavy showers"), "heavy-rain" },
    [85] = { _("Snow showers"), "snow" },
    [86] = { _("Heavy snow showers"), "snow" },
    [95] = { _("Thunderstorm"), "thunder" },
    [96] = { _("Thunderstorm with hail"), "thunder" },
    [99] = { _("Thunderstorm with hail"), "thunder" },
}

Forecast.ICONS = {
    "clear-day", "clear-night", "partly-day", "partly-night", "cloudy", "fog", "drizzle",
    "rain", "heavy-rain", "sleet", "snow", "thunder",
}

function Forecast.describe(code)
    local entry = CODES[code or -1]
    return entry and entry[1] or _("Weather")
end

--- The name of the picture for a weather code (in the app's icons folder).
function Forecast.icon(code, day)
    local entry = CODES[code or -1]
    if not entry then return "cloudy" end
    if day == false and entry[3] then return entry[3] end
    return entry[2]
end

local function round(n)
    return floor(n + 0.5)
end

--- "72°" (unit "f") or "22°" ("c") from Celsius. "–" when there is nothing to say.
function Forecast.temp(celsius, unit)
    if not celsius then return "–" end
    local n = unit == "f" and celsius * 9 / 5 + 32 or celsius
    n = round(n)
    if n == 0 then n = 0 end -- never "-0"
    return n .. "°"
end

--- "12 mph" or "19 km/h" from km/h.
function Forecast.wind(kmh, unit)
    if not kmh then return "–" end
    if unit == "f" then return round(kmh * 0.621371) .. " mph" end
    return round(kmh) .. " km/h"
end

function Forecast.percent(n)
    if not n then return "–" end
    return round(n) .. "%"
end

--- "7:05 AM" or "07:05" from "2026-12-04T07:05". `short` leaves ":00" out of AM/PM times.
function Forecast.clock(iso, twelve, short)
    local h, m = tostring(iso or ""):match("T(%d%d):(%d%d)")
    if not h then return "–" end
    h = tonumber(h)
    if not twelve then return string.format("%02d:%s", h, m) end
    local suffix = h < 12 and "AM" or "PM"
    local h12 = h % 12
    if h12 == 0 then h12 = 12 end
    if short and m == "00" then return h12 .. " " .. suffix end
    return string.format("%d:%s %s", h12, m, suffix)
end

--- 1 (Sunday) to 7 (Saturday) for "2026-12-04".
function Forecast.weekday(date)
    local y, m, d = tostring(date or ""):match("^(%d+)%-(%d+)%-(%d+)")
    if not y then return nil end
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    local t = { 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 }
    if m < 3 then y = y - 1 end
    return (y + floor(y / 4) - floor(y / 100) + floor(y / 400) + t[m] + d) % 7 + 1
end

local DAY_NAMES = {
    _("Sunday"), _("Monday"), _("Tuesday"), _("Wednesday"), _("Thursday"), _("Friday"), _("Saturday"),
}

function Forecast.dayName(date)
    return DAY_NAMES[Forecast.weekday(date) or 0] or tostring(date)
end

return Forecast
