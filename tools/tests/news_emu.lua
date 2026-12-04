--[[
The News app in khome's emulator, against the little website in news_site/
(tools/tests/news_emu.sh starts both). Takes a screenshot of every screen.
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
local site = assert(os.getenv("NEWS_TEST_SITE"), "set NEWS_TEST_SITE")

local function feeds()
    return (G_reader_settings:readSetting("khome_app_news") or {}).feeds or {}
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
-- Type an address into the box that is up, and press its button.
local function typeAddress(text)
    local stack = UIManager._window_stack
    local dialog = stack[#stack].widget
    assert(dialog.setInputText, "the keyboard should be up")
    dialog:setInputText(text)
    for _i, row in ipairs(dialog.buttons) do
        for _j, b in ipairs(row) do
            if b.text == "Add" then
                b.callback()
                wait(1.5)
                return
            end
        end
    end
    error("the box should have an Add button")
end

local app = assert(KApps.get("news"), "the News app should be found")
assert(KApps.open(app, shell), "the app should open")
wait(0.8)
shot("news_1_no_feeds")
local main = Kit.topPage()
assert(written("The news you choose"), "with no feeds, the app should ask for some")

-- Suggestions, and a feed by its address
tapOn("Choose what to read")
shot("news_2_add")
assert(written("Suggestions"), "suggestions should be offered")
tapOn("Type a website")
shot("news_3_typing")
typeAddress(site .. "/world.xml")
shot("news_4_headlines")
assert(Kit.topPage() == main, "adding a feed should lead to the headlines")
assert(#feeds() == 1 and feeds()[1].title == "The Harbour Gazette", "the feed should be kept under its own name")
assert(written("Lighthouse keeper"), "the headlines should be shown")
assert(written("The Harbour Gazette"), "a headline should say where it is from")
assert(written("Updated"), "the page should say how old the news is")

-- A website's own address: its page says where the feed is
tapOn("Feeds")
tapOn("Add news")
tapOn("Type a website")
typeAddress(site .. "/blog/index.html")
assert(#feeds() == 2 and feeds()[2].url == site .. "/blog/feed.xml", "the page's feed should be found")
assert(written("Mending day"), "its headline should be there")

-- An Atom feed
tapOn("Feeds")
tapOn("Add news")
tapOn("Type a website")
typeAddress(site .. "/tech.atom")
assert(#feeds() == 3 and feeds()[3].title == "Tide & Signal", "the Atom feed should be added")
shot("news_5_three_feeds")
assert(written("A radio that runs on seawater"), "its headline should be there")

-- An address with no feed
tapOn("Feeds")
tapOn("Add news")
tapOn("Type a website")
typeAddress(site .. "/plain.html")
shot("news_6_no_feed")
assert(#Kit._panels == 1, "a page without a feed should be an error message")
assert(#feeds() == 3, "nothing should be added")
Kit.closePanels()
wait(0.3)
H.tapBack()
wait(0.5)
shot("news_7_feeds")
assert(written("new"), "the feeds should say how much is unread")
H.tapBack()
wait(0.5)
assert(Kit.topPage() == main, "Back should lead to the headlines")

-- An article
local function isRead(title)
    local row = H.find(Kit.topPage(), function(w)
        return type(w.spec) == "table" and type(w.spec.title) == "string" and w.spec.title:find(title, 1, true)
    end)[1]
    return assert(row, "no headline “" .. title .. "”").spec.bold == false
end
assert(not isRead("Lighthouse keeper"), "a new headline should be unread")
tapOn("Lighthouse keeper")
shot("news_8_article")
assert(Kit.topPage().title == "The Harbour Gazette", "the article should open")
assert(written("After forty years"), "its text should be shown")
assert(written("Ada Moor"), "its author should be shown")
assert(not written("caption"), "a picture's caption is left out")
local list = Kit.topPage().list
local turned = 1
while turned < list.pages do
    swipe("west")
    turned = turned + 1
end
shot("news_9_article_end")
assert(written("Read it on the website"), "the article should end with the way to the website")
H.tapBack()
wait(0.5)
assert(isRead("Lighthouse keeper"), "an opened article should be read")
shot("news_10_read")

-- A headline with nothing under it
tapOn("Seal pups")
shot("news_11_headline_only")
assert(written("only the headline"), "an item without text should say so")
H.tapBack()
wait(0.5)

-- One feed's news, and removing a feed
tapOn("Feeds")
tapOn("Tide & Signal")
shot("news_12_feed_sheet")
tapOn("Show only its news", panel())
shot("news_13_one_feed")
assert(Kit.topPage().title == "Tide & Signal", "the feed's own page should open")
assert(written("Charts go paperless") and not written("Lighthouse keeper"), "only its news should be there")
H.tapBack()
wait(0.5)
tapOn("The Net Loft")
tapOn("Remove it", panel())
tapOn("Remove", panel())
assert(#feeds() == 2, "the feed should be gone")
H.tapBack()
wait(0.5)
assert(not written("Mending day"), "its headlines should be gone")

-- Large text
Kit.setScale(1.5)
main:update()
wait(0.8)
shot("news_14_large_text")
Kit.setScale(1)
H.tapBack()
wait(0.5)

-- Opened again: the news is there at once, read articles are remembered
assert(KApps.open(app, shell), "the app should open again")
wait(1)
shot("news_15_again")
assert(written("Lighthouse keeper"), "the kept news should be shown at once")
assert(isRead("Lighthouse keeper"), "what was read should be remembered")
