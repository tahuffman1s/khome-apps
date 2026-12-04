--[[
Tests for the News app's feeds (apps/news/feed.lua). Plain Lua:

    luajit tools/tests/news_feed.lua
--]]

local here = arg[0]:match("^(.*)/tools/tests/[^/]+$") or "."
local Feed = dofile(here .. "/apps/news/feed.lua")

local count = 0
local function eq(got, want, what)
    count = count + 1
    if got ~= want then
        error(string.format("%s:\n  got:  %s\n  want: %s", what or "values differ", tostring(got), tostring(want)), 2)
    end
end
local function slurp(name)
    local f = assert(io.open(here .. "/tools/tests/news_site/" .. name, "rb"))
    local s = f:read("*a")
    f:close()
    return s
end

-- Characters
eq(Feed.entities("a &amp; b &lt;c&gt; &#233; &#x2014; &rsquo;&nosuch; &#0;"), "a & b <c> é — ’&nosuch; &#0;", "entities")
eq(Feed.entities("5&nbsp;m&#160;x"), "5 m x", "no-break spaces become spaces")
eq(Feed.line("  A <em>fine</em>\n day &amp; night "), "A fine day & night", "a line")
eq(Feed.line(nil), "", "no line")

-- Markup
local ps = Feed.paragraphs("<p>One <b>bold</b> thing.</p><p>Two<br>lines.</p><div>Three</div>"
    .. "<script>var x = '<p>no</p>';</script><ul><li>first</li><li>second</li></ul><!-- <p>hidden</p> -->"
    .. "<figure><img src=x><figcaption>caption</figcaption></figure><h2>Head</h2>tail &amp; end")
eq(#ps, 7, "paragraphs: " .. table.concat(ps, " | "))
eq(ps[1], "One bold thing.", "inline tags vanish")
eq(ps[2], "Two lines.", "a line break is a space")
eq(ps[3], "Three", "a div is a paragraph")
eq(ps[4], "• first", "a list item")
eq(ps[5], "• second", "the next list item")
eq(ps[6], "Head", "a heading")
eq(ps[#ps], "tail & end", "text outside any tag")
eq(#Feed.paragraphs("just words"), 1, "plain text is one paragraph")
eq(#Feed.paragraphs(""), 0, "nothing")
eq(#Feed.paragraphs(nil), 0, "no markup")

-- Pieces that fit a screen
local long = string.rep("This is a sentence of some length. ", 30)
local pieces = Feed.chunks({ "Short.", long }, 200)
eq(pieces[1], "Short.", "a short paragraph is left alone")
eq(#pieces > 4, true, "a long one is cut")
for i = 2, #pieces do
    eq(#pieces[i] <= 200, true, "piece " .. i .. " fits")
    eq(pieces[i]:sub(-1), ".", "piece " .. i .. " ends with its sentence")
end
eq(table.concat(pieces, " ", 2), (long:gsub("%s+$", "")), "nothing is lost")
local unbroken = string.rep("x", 500)
eq(#Feed.chunks({ unbroken }, 200), 1, "a word that can't be cut is left whole")
eq(#Feed.chunks(nil), 0, "no paragraphs")

-- Dates
eq(Feed.date("Fri, 04 Dec 2026 13:15:00 GMT"), 1796390100, "RFC 822")
eq(Feed.date("Fri, 04 Dec 2026 14:15:00 +0100"), 1796390100, "with an offset")
eq(Feed.date("04 Dec 2026 08:15 EST"), 1796390100, "no day name, no seconds, a zone's name")
eq(Feed.date("Friday, 4 December 2026 13:15:00 GMT"), 1796390100, "long names")
eq(Feed.date("2026-12-04T13:15:00Z"), 1796390100, "ISO")
eq(Feed.date("2026-12-04T15:15:00.250+02:00"), 1796390100, "ISO with a fraction and an offset")
eq(Feed.date("2026-12-04T05:15-08:00"), 1796390100, "ISO without seconds")
eq(Feed.date("2026-12-04"), 1796385600, "a day alone is its noon")
eq(Feed.date("1970-01-01T00:00:00Z"), 0, "the beginning")
eq(Feed.date("2024-02-29T00:00:00Z"), 1709164800, "a leap day")
eq(Feed.date("soon"), false, "not a date")
eq(Feed.date(nil), false, "no date")

-- Addresses
eq(Feed.normalize(" example.com/news "), "https://example.com/news", "a bare address")
eq(Feed.normalize("HTTP://Example.com/a"), "http://Example.com/a", "a scheme is kept")
eq(Feed.normalize("feed://example.com/rss"), "https://example.com/rss", "feed://")
eq(Feed.normalize("feed:https://example.com/rss"), "https://example.com/rss", "feed:")
eq(Feed.normalize("http://127.0.0.1:8139/world.xml"), "http://127.0.0.1:8139/world.xml", "a number")
eq(Feed.normalize("the news"), nil, "words")
eq(Feed.normalize("news"), nil, "one word")
eq(Feed.normalize("ftp://example.com/x"), nil, "not the web")
eq(Feed.normalize(""), nil, "nothing")
eq(Feed.resolve("https://example.com/blog/index.html", "feed.xml"), "https://example.com/blog/feed.xml", "relative")
eq(Feed.resolve("https://example.com/blog/", "/feed.xml"), "https://example.com/feed.xml", "from the root")
eq(Feed.resolve("https://example.com", "feed.xml"), "https://example.com/feed.xml", "no path")
eq(Feed.resolve("https://example.com/a", "//feeds.example.org/x"), "https://feeds.example.org/x", "another host")
eq(Feed.resolve("https://example.com/a", "http://other.org/f?a=1&amp;b=2"), "http://other.org/f?a=1&b=2", "whole, escaped")
eq(Feed.resolve("https://example.com/a", "mailto:x@example.com"), nil, "not an address to fetch")
eq(Feed.host("https://www.example.com:8080/x"), "example.com", "host")
eq(Feed.discover(slurp("blog/index.html"), "http://127.0.0.1:8139/blog/index.html"),
    "http://127.0.0.1:8139/blog/feed.xml", "a page's feed")
eq(Feed.discover(slurp("plain.html"), "http://127.0.0.1:8139/plain.html"), nil, "a page without one")
eq(Feed.discover("<link href='/a.atom' type='application/atom+xml' rel='alternate'>", "https://example.com/x/y"),
    "https://example.com/a.atom", "single quotes, another order")

-- RSS
local rss = assert(Feed.parse(slurp("world.xml")))
eq(rss.title, "The Harbour Gazette", "the feed's name, not its picture's")
eq(#rss.items, 3, "items")
local a = rss.items[1]
eq(a.title, "Lighthouse keeper retires after forty years & a storm", "title")
eq(a.link, "http://127.0.0.1:8139/articles/lighthouse.html", "link")
eq(a.id, "gazette-1001", "id")
eq(a.date, Feed.date("2026-12-03T18:15:00Z"), "date")
eq(a.author, "Ada Moor", "author")
eq(#a.text, 5, "the whole article, not the one-line description: " .. #a.text)
eq(a.text[1]:sub(1, 17), "After forty years", "no caption before the first paragraph")
eq(a.text[1]:find("“The sea doesn’t retire,”", 1, true) ~= nil, true, "quotation marks")
eq(a.text[3], "• Built: 1871", "a list")
eq(a.text[4], "• Height: 31 m", "a no-break space")
eq(a.text[5], "Her last entry in the log reads: Wind north-west, light. All well.", "no script, the last paragraph")
eq(a.cut, nil, "not shortened")
local b = rss.items[2]
eq(b.text[1], "The last boat now leaves at five — an hour earlier than in summer.", "escaped twice")
eq(b.date, Feed.date("2026-12-02T06:00:00Z"), "a date with an offset")
eq(b.author, false, "no author")
local c = rss.items[3]
eq(c.link, false, "no link")
eq(#c.text, 0, "only a headline")

-- Atom
local atom = assert(Feed.parse(slurp("tech.atom")))
eq(atom.title, "Tide & Signal", "the feed's name")
eq(#atom.items, 2, "entries")
eq(atom.items[1].title, "A radio that runs on seawater", "a title with markup")
eq(atom.items[1].link, "http://127.0.0.1:8139/articles/radio.html", "the article, not the recording")
eq(atom.items[1].date, Feed.date("2026-12-04T06:00:00Z"), "published, not updated")
eq(atom.items[1].author, "Sam Reed", "the author's name, not the address")
eq(#atom.items[1].text, 2, "content, not summary")
eq(atom.items[1].text[2], "It is not loud.", "the second paragraph")
eq(atom.items[2].link, "http://127.0.0.1:8139/articles/charts.html", "a link without rel")
eq(atom.items[2].text[1], "The harbour office will stop printing charts in the spring.", "a summary")

-- RDF, old characters, odd feeds
local rdf = assert(Feed.parse('<?xml version="1.0" encoding="ISO-8859-1"?>\n<rdf:RDF xmlns:rdf="x"><channel><title>Caf\233</title>'
    .. '<items><rdf:Seq/></items></channel>'
    .. '<item rdf:about="https://example.com/1"><title>Cr\232me</title><link>https://example.com/1</link>'
    .. '<dc:date>2026-12-04T13:15:00Z</dc:date></item></rdf:RDF>'))
eq(rdf.title, "Café", "old characters in the name")
eq(#rdf.items, 1, "one item, and <items> isn't one")
eq(rdf.items[1].title, "Crème", "old characters in a title")
eq(rdf.items[1].date, 1796390100, "dc:date")
local untitled = assert(Feed.parse("<rss><channel><title>Notes</title><item><description>" .. string.rep("word ", 40)
    .. "</description><guid>https://example.com/n/1</guid></item><item></item></channel></rss>"))
eq(#untitled.items, 1, "an empty item is left out")
eq(#untitled.items[1].title <= 94, true, "a note without a title is named by its start")
eq(untitled.items[1].title:sub(-3), "…", "and says it was cut")
eq(untitled.items[1].link, "https://example.com/n/1", "a guid that is an address")
local twice = assert(Feed.parse("<rss><channel><item><title>A</title><guid>1</guid></item><item><title>A again</title><guid>1</guid></item></channel></rss>"))
eq(#twice.items, 1, "the same item twice is once")
local many = {}
for i = 1, 50 do many[i] = "<item><title>T" .. i .. "</title><guid>g" .. i .. "</guid></item>" end
eq(#assert(Feed.parse("<rss><channel>" .. table.concat(many) .. "</channel></rss>")).items, Feed.MAX_ITEMS, "no more than is kept")
local huge = assert(Feed.parse("<rss><channel><item><title>Long</title><description>"
    .. string.rep("&lt;p&gt;" .. string.rep("word ", 200) .. "&lt;/p&gt;", 20) .. "</description></item></channel></rss>"))
eq(huge.items[1].cut, true, "a very long article is shortened")
eq(#table.concat(huge.items[1].text) <= Feed.MAX_TEXT, true, "to what is kept")
eq(#huge.items[1].text >= 5, true, "by whole paragraphs")
local _n, why = Feed.parse(slurp("blog/index.html"))
eq(why, "page", "a web page")
_n, why = Feed.parse("{\"not\": \"a feed\"}")
eq(why, "bad", "something else")
_n, why = Feed.parse("")
eq(why, "bad", "nothing")
eq(#assert(Feed.parse("<rss><channel><title>Empty</title></channel></rss>")).items, 0, "a feed with no items")

-- Looking again
local function it(id, date) return { id = id, title = id, date = date or false, text = {} } end
local kept = Feed.merge(nil, { it("a", 300), it("b", 100), it("c") }, 200)
eq(kept[1].id .. kept[2].id .. kept[3].id, "acb", "newest first, the undated one by when it was seen")
eq(kept[2].seen, 200, "first seen now")
kept = Feed.merge(kept, { it("d", 400), it("c"), it("a", 300) }, 500)
eq(#kept, 4, "what the feed dropped is kept")
eq(kept[1].id .. kept[2].id .. kept[3].id .. kept[4].id, "dacb", "the new one first")
eq(kept[3].seen, 200, "first seen is remembered")
local flood = {}
for i = 1, 40 do flood[i] = it("n" .. i, 1000 + i) end
kept = Feed.merge(kept, flood, 600)
eq(#kept, Feed.MAX_ITEMS, "the oldest fall off")
eq(kept[1].id, "n40", "the newest is first")
eq(kept[1]._n, nil, "nothing left behind")

print(string.format("news_feed: %d checks passed", count))
