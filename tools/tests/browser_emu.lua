--[[
The Browser app in khome's emulator, against the little website in browser_site/
(tools/tests/browser_emu.sh starts both). Takes a screenshot of every screen.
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
local site = assert(os.getenv("BROWSER_TEST_SITE"), "set BROWSER_TEST_SITE")

G_reader_settings:saveSetting("khome_app_browser", {
    bookmarks = {
        { title = "The Sea Library", url = site .. "/index.html" },
        { title = "A page that isn't there", url = site .. "/missing.html" },
    },
})

local app = assert(KApps.get("browser"), "the Browser app should be found")
assert(KApps.open(app, shell), "the app should open")
wait(0.8)
shot("browser_1_start")
local start = Kit.topPage()

-- A painted row of the top page whose text holds `text`.
local function row(text)
    local found = H.find(Kit.topPage(), function(w)
        if type(w.spec) ~= "table" or not w.dimen then return false end
        local t = w.spec.item and w.spec.item.text or w.spec.title
        return type(t) == "string" and t:find(text, 1, true) ~= nil
    end)
    return assert(found[1], "no row with “" .. text .. "” on screen")
end
local function tapRow(text)
    local x, y = H.centre(row(text))
    tap(x, y)
    wait(1)
end
local function title()
    local page = Kit.topPage()
    return page.web and page.web.data and page.web.data.title or page.title
end

tapRow("The Sea Library")
assert(title() == "Whales & the sea", "the page should open, got " .. tostring(title()))
shot("browser_2_page")
local data = Kit.topPage().web.data
assert(#data.menu > 0, "the site's menu should be folded away")
for _i, b in ipairs(data.blocks) do
    assert(not b.text:find("hidden"), "hidden text is shown")
    assert(not b.text:find("Scripts"), "a script's text is shown")
end

swipe("west")
shot("browser_3_page_two")
assert(Kit.topPage().web.view.page == 2, "a swipe should turn the page")
local turned = 2
while Kit.topPage().web.view.starts[turned + 1] do
    swipe("west")
    turned = turned + 1
    assert(turned < 40, "the page never ends")
end
shot("browser_4_last_page")
assert(Kit.topPage().web.view.total == turned, "the last page should know the count")
row("ships")
for _i = 1, turned - 1 do swipe("east") end
assert(Kit.topPage().web.view.page == 1, "swiping back should reach the first page")

tapRow("This website's menu")
shot("browser_5_menu")
row("Ships")
H.tapBack()
wait(0.5)

tapRow("The whale is the largest")
shot("browser_6_links")
Kit.closePanels()
wait(0.3)

tapRow("The blue whale")
assert(title() == "Ships", "a link should open, got " .. tostring(title()))
shot("browser_7_short_page")
H.tapBack()
wait(0.5)
assert(title() == "Whales & the sea", "Back should return to the page before")

-- The More button
tap(H.w - math.floor(H.ts * 0.8), math.floor(H.ts * 1.5))
wait(0.5)
shot("browser_8_more")
Kit.closePanels()
wait(0.3)

-- A file
Kit.topPage().web.view.page = 1
tapRow("This website's menu")
tapRow("Our book")
shot("browser_9_file")
Kit.closePanels()
wait(0.3)

-- Save it
local function panelButton(text)
    local panels = Kit._panels
    local found = H.find(assert(panels[#panels], "no panel is open"), function(w)
        return w.text == text and w.on_tap and w.dimen
    end)
    return assert(found[1], "no button “" .. text .. "”")
end
tapRow("Our book")
tap(H.centre(panelButton("Save")))
wait(1.5)
shot("browser_10_saved")
local saved = os.getenv("KHOME_LIBRARY_DIR") .. "/Downloads/book.epub"
local lfs = require("libs/libkoreader-lfs")
local size = lfs.attributes(saved, "size")
assert(size == 134, "the file should be saved whole, got " .. tostring(size))
Kit.closePanels()
wait(0.3)

-- A page that isn't there
tapRow("Maps")
shot("browser_11_missing")
assert(#Kit._panels == 1, "a missing page should be an error message")
Kit.closePanels()
wait(0.3)
H.tapBack()
wait(0.5)

-- A search box: type, and the form is sent
tapRow("Search the library")
local stack = require("ui/uimanager")._window_stack
local dialog = stack[#stack].widget
assert(dialog.setInputText, "the keyboard should be up")
shot("browser_12_typing")
dialog:setInputText("blue whales")
dialog.buttons[1][2].callback()
wait(1.5)
assert(title() == "Search results", "the form should be sent, got " .. tostring(title()))
assert(Kit.topPage().web.data.url:find("found.html?q=blue+whales", 1, true), "with what was typed: " .. Kit.topPage().web.data.url)
H.tapBack()
wait(0.5)
H.tapBack()
wait(0.5)
assert(Kit.topPage() == start, "Back should end at the start page")
start:update()
wait(0.5)
shot("browser_13_start_with_history")
local history = G_reader_settings:readSetting("khome_app_browser").history
assert(history and #history == 3, "pages opened are remembered, once each")
assert(history[1].title == "Search results", "newest first, got " .. history[1].title)

-- A website added to khome's Store opens here, at its address
H.tapBack()
wait(0.5)
assert(Kit.topPage() == nil, "Back from the start page should leave the Browser")
local ok_store, Store = pcall(require, "khomeui_store")
if ok_store and Store.openSite and Store.sitesOf(shell) then
    local Sites = Store.sitesOf(shell)
    G_reader_settings:delSetting("khome_store_sites")
    assert(Sites.add(site .. "/index.html", "The Sea Library"))
    shell:showTab("store")
    shell:updateTab("store")
    wait(0.5)
    shot("browser_14_store")
    local found = H.find(shell, function(w)
        return type(w.spec) == "table" and w.dimen and w.spec.title == "The Sea Library"
    end)
    tap(H.centre(assert(found[1], "the website should be on the Store tab")))
    wait(1.5)
    assert(title() == "Whales & the sea", "the website should open in the Browser, got " .. tostring(title()))
    shot("browser_15_from_store")
    H.tapBack()
    wait(0.5)
    assert(Kit.topPage() and Kit.topPage().title == app.name, "Back should be the Browser's start page")
    H.tapBack()
    wait(0.5)
    assert(Kit.topPage() == nil and shell:currentTab().id == "store", "and Back again, the Store")
    G_reader_settings:delSetting("khome_store_sites")
else
    print("browser_emu: this khome has no websites on its Store tab; that step was skipped")
end
-- Opened with an address that isn't a website's: the start page, nothing more
assert(KApps.open(app, shell, { url = "file:///etc/passwd" }), "the app should open")
wait(0.8)
assert(Kit.topPage().title == app.name, "an address that isn't a website's is ignored")
H.tapBack()
wait(0.5)
print("browser_emu: all steps passed")
