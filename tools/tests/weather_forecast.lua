--[[
Tests for the Weather app's forecasts (apps/weather/forecast.lua). Plain Lua:

    luajit tools/tests/weather_forecast.lua
--]]

local here = arg[0]:match("^(.*)/tools/tests/[^/]+$") or "."
package.loaded.gettext = function(s) return s end
local Forecast = dofile(here .. "/apps/weather/forecast.lua")

local count = 0
local function eq(got, want, what)
    count = count + 1
    if got ~= want then
        error(string.format("%s:\n  got:  %s\n  want: %s", what or "values differ", tostring(got), tostring(want)), 2)
    end
end

-- Addresses
local url = Forecast.forecastUrl({ lat = 45.5, lon = -122.25 })
eq(url:match("^https://api%.open%-meteo%.com/v1/forecast%?latitude=45%.5000&longitude=%-122%.2500&") ~= nil, true, "forecast address")
eq(url:find("timezone=auto", 1, true) ~= nil, true, "the place's own clock")
eq(Forecast.searchUrl("São Paulo", "pt"),
    "https://geocoding-api.open-meteo.com/v1/search?name=S%C3%A3o%20Paulo&count=8&language=pt&format=json", "search address")

-- A search's answer
local found = Forecast.places({ results = {
    { name = "Portland", latitude = 45.5, longitude = -122.6, country = "United States", country_code = "us", admin1 = "Oregon" },
    { name = "Singapore", latitude = 1.29, longitude = 103.85, country = "Singapore", country_code = "SG", admin1 = "Singapore" },
    { name = "Nowhere" },
} })
eq(#found, 2, "a place without a position is left out")
eq(Forecast.whereabouts(found[1]), "Oregon, United States", "whereabouts")
eq(Forecast.whereabouts(found[2]), "Singapore", "a region of the same name isn't repeated")
eq(Forecast.unitFor(found[1]), "f", "Fahrenheit in the United States")
eq(Forecast.unitFor(found[2]), "c", "Celsius elsewhere")
eq(Forecast.unitFor(nil), "c", "Celsius with no place")
eq(#Forecast.places({}), 0, "nothing found")
eq(#Forecast.places("no"), 0, "not an answer")

-- A forecast's answer: three days from 2026-12-04, in a place two hours ahead of UTC.
local NULL = setmetatable({}, { __tostring = function() return "null" end }) -- what a JSON null may decode to
local function answer()
    local h = { time = {}, temperature_2m = {}, apparent_temperature = {}, relative_humidity_2m = {},
                weather_code = {}, wind_speed_10m = {}, precipitation_probability = {}, is_day = {} }
    for day = 4, 6 do
        for hour = 0, 23 do
            local i = #h.time + 1
            h.time[i] = string.format("2026-12-%02dT%02d:00", day, hour)
            h.temperature_2m[i] = day + hour / 10
            h.apparent_temperature[i] = day
            h.relative_humidity_2m[i] = 50
            h.weather_code[i] = 61
            h.wind_speed_10m[i] = 10
            h.precipitation_probability[i] = day == 6 and NULL or 40
            h.is_day[i] = (hour >= 8 and hour < 16) and 1 or 0
        end
    end
    return {
        utc_offset_seconds = 7200,
        current = { time = "2026-12-04T15:15", temperature_2m = 21.6, apparent_temperature = 20.1,
                    relative_humidity_2m = 64, weather_code = 2, wind_speed_10m = 19.3, is_day = 1 },
        hourly = h,
        daily = {
            time = { "2026-12-04", "2026-12-05", "2026-12-06" },
            weather_code = { 2, 61, NULL },
            temperature_2m_max = { 22, 18, 25 },
            temperature_2m_min = { 9, 11, -2 },
            precipitation_probability_max = { 10, 80, NULL },
            sunrise = { "2026-12-04T07:31", "2026-12-05T07:32", "2026-12-06T07:33" },
            sunset = { "2026-12-04T16:27", "2026-12-05T16:27", "2026-12-06T16:26" },
        },
    }
end
-- 2026-12-04 15:15 at the place is 13:15 UTC.
local at = 1796390100
eq(os.date("!%Y-%m-%dT%H:%M", at), "2026-12-04T13:15", "the test's own clock")

local data = Forecast.parse(answer(), at)
eq(#data.hours, 72, "hours kept")
eq(#data.days, 3, "days kept")
eq(data.current.temp, 21.6, "now")
eq(data.current.day, true, "day")
eq(data.hours[1].day, false, "night")
eq(data.hours[72].rain, false, "a missing number is kept as nothing")
eq(data.days[3].code, false, "a missing code is kept as nothing")
eq(Forecast.localTime(data, at), "2026-12-04T15:15", "the place's clock")
eq(Forecast.parse({}), nil, "not a forecast")
eq(Forecast.parse("no"), nil, "not a table")
local broken = answer()
broken.current.temperature_2m = NULL
eq(Forecast.parse(broken), nil, "no temperature, no forecast")

-- Shown at once
local view = Forecast.view(data, at)
eq(view.now, data.current, "fresh: what was measured")
eq(view.estimated, nil, "fresh: not estimated")
eq(view.hours[1].t, "2026-12-04T15:00", "the hours start with this one")
eq(view.days[1].date, "2026-12-04", "the week starts today")
eq(view.today, view.days[1], "today")
eq(view.week_lo, -2, "the week's coldest")
eq(view.week_hi, 25, "the week's warmest")

-- Shown the next morning, without Wi-Fi
view = Forecast.view(data, at + 18 * 3600)
eq(view.hours[1].t, "2026-12-05T09:00", "later: the hours have moved on")
eq(view.now, view.hours[1], "later: now comes from the hours")
eq(view.estimated, true, "later: estimated")
eq(#view.days, 2, "later: yesterday is gone")
eq(view.today.date, "2026-12-05", "later: today")
eq(view.week_hi, 25, "later: the warmest of what is left")

-- Run out
eq(Forecast.view(data, at + 4 * 86400), nil, "a forecast that has run out")
eq(Forecast.view(nil, at), nil, "no forecast")
eq(Forecast.view({}, at), nil, "an empty forecast")

-- Words and pictures
eq(Forecast.describe(0), "Clear", "clear")
eq(Forecast.describe(95), "Thunderstorm", "thunder")
eq(Forecast.describe(12345), "Weather", "an unknown code")
eq(Forecast.describe(false), "Weather", "no code")
eq(Forecast.icon(0, true), "clear-day", "sun")
eq(Forecast.icon(0, false), "clear-night", "moon")
eq(Forecast.icon(2, false), "partly-night", "moon and cloud")
eq(Forecast.icon(63, false), "rain", "rain is rain at night")
eq(Forecast.icon(false, true), "cloudy", "no code: a cloud")
local lfs_ok = io.open(here .. "/apps/weather/icons/clear-day.svg")
if lfs_ok then
    lfs_ok:close()
    for code = 0, 99 do
        for _i, day in ipairs({ true, false }) do
            local f = io.open(here .. "/apps/weather/icons/" .. Forecast.icon(code, day) .. ".svg")
            eq(f ~= nil, true, "a picture for code " .. code)
            f:close()
        end
    end
    for _i, name in ipairs(Forecast.ICONS) do
        local f = io.open(here .. "/apps/weather/icons/" .. name .. ".svg")
        eq(f ~= nil, true, "the picture " .. name)
        f:close()
    end
end

eq(Forecast.temp(21.6, "c"), "22°", "Celsius")
eq(Forecast.temp(21.6, "f"), "71°", "Fahrenheit")
eq(Forecast.temp(-0.4, "c"), "0°", "never minus nought")
eq(Forecast.temp(-17.9, "f"), "0°", "never minus nought in Fahrenheit")
eq(Forecast.temp(-3.6, "c"), "-4°", "below freezing")
eq(Forecast.temp(false, "c"), "–", "no temperature")
eq(Forecast.wind(19.3, "c"), "19 km/h", "km/h")
eq(Forecast.wind(19.3, "f"), "12 mph", "mph")
eq(Forecast.wind(false, "f"), "–", "no wind known")
eq(Forecast.percent(64.4), "64%", "percent")
eq(Forecast.percent(false), "–", "no percent")
eq(Forecast.clock("2026-12-04T07:05", true), "7:05 AM", "morning")
eq(Forecast.clock("2026-12-04T16:27", true), "4:27 PM", "afternoon")
eq(Forecast.clock("2026-12-04T00:00", true), "12:00 AM", "midnight")
eq(Forecast.clock("2026-12-04T12:00", true, true), "12 PM", "noon, short")
eq(Forecast.clock("2026-12-04T16:27", false), "16:27", "24 hours")
eq(Forecast.clock("2026-12-04T05:00", false, true), "05:00", "24 hours is never shortened")
eq(Forecast.clock(false, true), "–", "no time")
eq(Forecast.weekday("2026-12-04"), 6, "a Friday")
eq(Forecast.weekday("2024-02-29"), 5, "a leap day, a Thursday")
eq(Forecast.weekday("2000-01-01"), 7, "a Saturday")
eq(Forecast.dayName("2026-12-06"), "Sunday", "day name")
eq(Forecast.dayName("soon"), "soon", "not a date")

print(string.format("weather_forecast: %d checks passed", count))
