--[[
The Weather app in khome's emulator, against a stand-in for the weather service
(tools/tests/weather_emu.sh starts both). Takes a screenshot of every screen.
--]]
local function load_helpers()
    local dir = assert(os.getenv("KHOME_EMU_HELPERS"), "set KHOME_EMU_HELPERS")
    local chunk = assert(loadfile(dir .. "/khomeui_common.lua"))
    setfenv(chunk, getfenv(2))
    return chunk()
end
local H = load_helpers().start()
local Kit, shell = H.Kit, H.shell
local KApps = require("khome_apps")
local UIManager = require("ui/uimanager")

local function settings()
    return G_reader_settings:readSetting("khome_app_weather") or {}
end

-- A painted widget of `root` that shows `text` and can be tapped.
local function tappable(root, text)
    local found = H.find(root, function(w)
        if not w.dimen or not w.on_tap then return false end
        local t = w.text or (type(w.spec) == "table" and w.spec.title)
        return type(t) == "string" and t:find(text, 1, true) ~= nil
    end)
    return assert(found[1], "nothing to tap with “" .. text .. "” on screen")
end
local function tapOn(text, root)
    tap(H.centre(tappable(root or Kit.topPage(), text)))
    wait(1)
end
local function panel()
    return assert(Kit._panels[#Kit._panels], "no panel is open")
end
-- Is `text` written somewhere on the page?
local function written(text)
    return #H.find(Kit.topPage(), function(w)
        return type(w.text) == "string" and w.text:find(text, 1, true) ~= nil
    end) > 0
end

local app = assert(KApps.get("weather"), "the Weather app should be found")
assert(KApps.open(app, shell), "the app should open")
wait(0.8)
shot("weather_1_no_place")
local main = Kit.topPage()
assert(written("Weather for any place"), "with no place, the app should ask for one")

-- Choose a place
tapOn("Choose a place")
local stack = UIManager._window_stack
local dialog = stack[#stack].widget
assert(dialog.setInputText, "the keyboard should be up")
dialog:setInputText("Portland")
shot("weather_2_typing")
local search
for _i, row in ipairs(dialog.buttons) do
    for _j, b in ipairs(row) do if b.text == "Search" then search = b end end
end
assert(search, "the box should have a Search button").callback()
wait(1.5)
shot("weather_3_which_one")
tapOn("Portland", panel())
wait(1.5)
shot("weather_4_weather")
assert(Kit.topPage() == main, "the weather should be showing")
assert(#settings().places == 1 and settings().places[1].region == "Oregon", "the place should be kept")
assert(main.title(main) == "Portland", "the page should be named after the place")
assert(written("Today"), "the week should start today")
assert(written("Now"), "the hours should start now")
assert(written("°"), "temperatures should be shown")
assert(written("mph"), "a place in the United States starts in °F and mph")
assert(written("Updated"), "the page should say how old the forecast is")

-- Options: units, and a second place
tapOn("Options")
shot("weather_5_options")
tapOn("Temperature")
shot("weather_6_units")
tapOn("°C", panel())
assert(settings().unit == "c", "the unit should be kept")
H.tapBack()
wait(0.8)
shot("weather_7_celsius")
assert(written("km/h"), "°C comes with km/h")

tapOn("Options")
tapOn("Add a place")
stack = UIManager._window_stack
dialog = stack[#stack].widget
dialog:setInputText("Portland")
for _i, row in ipairs(dialog.buttons) do
    for _j, b in ipairs(row) do if b.text == "Search" then b.callback() end end
end
wait(1.5)
local maine = H.find(panel(), function(w)
    return w.on_tap and w.dimen and type(w.spec) == "table" and tostring(w.spec.subtitle):find("Maine", 1, true)
end)
tap(H.centre(assert(maine[1], "Portland, Maine should be offered")))
wait(1.5)
assert(#settings().places == 2 and settings().chosen == 2, "the second place should be added and shown")
assert(Kit.topPage() == main, "adding a place should lead back to the weather")

-- Remove it again
tapOn("Options")
shot("weather_8_two_places")
local rows = H.find(Kit.topPage(), function(w)
    return w.on_tap and w.dimen and type(w.spec) == "table" and tostring(w.spec.subtitle):find("Maine", 1, true)
end)
tap(H.centre(assert(rows[1], "the second place should be listed")))
wait(0.8)
shot("weather_9_place_sheet")
tapOn("Remove this place", panel())
shot("weather_10_remove")
tapOn("Remove", panel())
assert(#settings().places == 1 and settings().chosen == 1, "the place should be gone")
H.tapBack()
wait(0.8)

-- Large text: everything still fits
Kit.setScale(1.5)
main:update()
wait(0.8)
shot("weather_11_large_text")
Kit.setScale(1)

-- Without the service: the kept forecast is still shown, and Look again says why not
H.tapBack()
wait(0.5)
local ffi = require("ffi")
ffi.cdef("int setenv(const char *, const char *, int);")
ffi.C.setenv("KHOME_WEATHER_API", "http://127.0.0.1:9", 1)
assert(KApps.open(app, shell), "the app should open again")
wait(1)
assert(written("Today"), "the kept forecast should be shown at once")
tapOn("Look again")
wait(1)
shot("weather_12_no_service")
assert(#Kit._panels == 1, "a failed fetch should be an error message")
Kit.closePanels()
wait(0.3)
assert(written("Today"), "the kept forecast should stay on screen")
