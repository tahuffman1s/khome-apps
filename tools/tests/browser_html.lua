--[[
Tests for the Browser app's page reader (apps/browser/html.lua). Plain Lua:

    luajit tools/tests/browser_html.lua
--]]

local here = arg[0]:match("^(.*)/tools/tests/[^/]+$") or "."
local Html = dofile(here .. "/apps/browser/html.lua")

local count = 0
local function eq(got, want, what)
    count = count + 1
    if got ~= want then
        error(string.format("%s:\n  got:  %s\n  want: %s", what or "values differ", tostring(got), tostring(want)), 2)
    end
end

-- Addresses
local base = "https://example.com/a/b/page.html?x=1#top"
eq(Html.resolve(base, "other.html"), "https://example.com/a/b/other.html", "relative")
eq(Html.resolve(base, "../up.html"), "https://example.com/a/up.html", "parent")
eq(Html.resolve(base, "../../../../up.html"), "https://example.com/up.html", "too many parents")
eq(Html.resolve(base, "/root"), "https://example.com/root", "root")
eq(Html.resolve(base, "//other.org/x"), "https://other.org/x", "scheme-relative")
eq(Html.resolve(base, "?q=2"), "https://example.com/a/b/page.html?q=2", "query only")
eq(Html.resolve(base, "#frag"), nil, "same page")
eq(Html.resolve(base, "x.html#frag"), "https://example.com/a/b/x.html", "fragment dropped")
eq(Html.resolve(base, "mailto:a@b.c"), nil, "mail")
eq(Html.resolve(base, "javascript:void(0)"), nil, "script")
eq(Html.resolve(base, "HTTP://Other.org"), "http://Other.org/", "bare host gets a path")
eq(Html.resolve(base, "a b/é.html"), "https://example.com/a/b/a%20b/%C3%A9.html", "escaping")
eq(Html.resolve(base, ""), "https://example.com/a/b/page.html?x=1", "empty")
eq(Html.resolve("https://example.com", "x"), "https://example.com/x", "base without path")
eq(Html.resolve(base, "./"), "https://example.com/a/b/", "dot")
eq(Html.resolve(base, ".."), "https://example.com/a/", "dot dot")
eq(Html.unwrap("https://duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fa%3Fb%3D1&rut=abc"),
    "https://example.org/a?b=1", "search wrapper")
eq(Html.host("https://www.example.com:8080/x"), "example.com", "host")
eq(Html.fileName("https://example.com/books/My%20Book.epub?download=1"), "My Book.epub", "file name")
eq(Html.fileName("https://example.com/"), nil, "no file name")

-- What is typed in the address box
eq(Html.fromInput("example.com"), "https://example.com/", "bare site")
eq(Html.fromInput("example.com/a?b=c"), "https://example.com/a?b=c", "bare site with path")
eq(Html.fromInput("http://example.com/x"), "http://example.com/x", "full address")
eq(Html.fromInput("192.168.1.1:8080"), "http://192.168.1.1:8080/", "a machine nearby")
eq(Html.fromInput("localhost:8000/a"), "http://localhost:8000/a", "localhost")
eq(Html.fromInput("moby dick"), "https://lite.duckduckgo.com/lite/?q=moby+dick", "search")
eq(Html.fromInput("whales"), "https://lite.duckduckgo.com/lite/?q=whales", "one word is a search")
eq(Html.fromInput("what is 2+2?"), "https://lite.duckduckgo.com/lite/?q=what+is+2%2B2%3F", "search escaping")
eq(Html.fromInput("   "), nil, "nothing typed")

-- Text
eq(Html.decode("a &amp; b &lt;c&gt; &#233; &#x41; &nbsp;&hellip; &bogus; AT&T"), "a & b <c> é A  … &bogus; AT&T", "entities")
eq(Html.decode("?a=1&copy=2"), "?a=1&copy=2", "a name without ; is left alone")
eq(Html.toUtf8("caf\233 \147hi\148", "windows-1252"), "café “hi”", "windows-1252")
eq(Html.toUtf8("caf\195\169", "utf-8"), "café", "utf-8 untouched")
eq(Html.charset("text/html; charset=ISO-8859-1"), "iso-8859-1", "charset from the server")
eq(Html.charset("text/html", '<html><head><meta charset="windows-1252">'), "windows-1252", "charset from the page")

-- A page
local page = Html.parse([[
<!DOCTYPE html>
<html><head><title> My &amp;
  Page </title>
<style>p { color: red }</style>
<script>if (a < b) { document.write("<p>no</p>") }</script>
</head>
<body>
<nav><ul><li><a href="/home">Home</a></li><li><a href="/about">About</a></li></ul></nav>
<h1>Hello   world</h1>
<p>First <b>bold</b> and a <a href="one.html">link one</a>, then
   <a href='/two'>link
   two</a>.</p>
<!-- a comment <p>not shown</p> -->
<p hidden>Hidden</p>
<div style="display: none"><div>Hidden too</div> still hidden</div>
<p><a href="solo.html">Only a link</a></p>
<ul><li>One</li><li><a href="#x">Two</a></li></ul>
<ol start="3"><li>Three</li><li><p>Four</p></li></ol>
<pre>
  keep
    this
</pre>
<p>Line one<br>Line two</p>
<a href="/card"><div>Card title</div><div>Card text</div></a>
<p><a href="/pic"><img src="x.png" alt="A cat"></a> <a href="/nopic"><img src="y.png"></a></p>
<table><tr><td>1.</td><td></td><td><a href="/story">Story</a></td></tr></table>
<svg><path d="M0 0"/><text>svg text</text></svg>
<p>2 < 3 and <unknown>tags</unknown> pass</p>
</body></html>]], "https://example.com/dir/index.html")

eq(page.title, "My & Page", "title")
eq(#page.menu, 2, "menu size")
eq(page.menu[1].text, "Home", "a list item that is one link has no bullet")
eq(page.menu[1].links[1].url, "https://example.com/home", "menu link")
eq(page.menu[1].pure, true, "menu item is one link")

local b = page.blocks
local function find(text)
    for i, block in ipairs(b) do
        if block.text == text then return block, i end
    end
    local all = {}
    for i, block in ipairs(b) do all[i] = "[" .. block.kind .. "] " .. block.text end
    error("no block “" .. text .. "” in:\n" .. table.concat(all, "\n"), 2)
end

eq(b[1].kind, "heading", "first block")
eq(b[1].text, "Hello world", "heading text")
eq(b[1].level, 1, "heading level")
local para = find("First bold and a link one, then link two.")
eq(#para.links, 2, "paragraph links")
eq(para.links[1].text, "link one", "link text")
eq(para.links[1].url, "https://example.com/dir/one.html", "link address")
eq(para.links[2].text, "link two", "link text over two lines")
eq(para.links[2].url, "https://example.com/two", "second link address")
eq(para.pure, nil, "a paragraph isn't one link")
eq(find("Only a link").pure, true, "a link alone")
eq(Html.parse("<p>3. <a href=x>A headline from the news</a> (new)</p>", "https://e.com/").blocks[1].pure, true,
    "a link and little else")
eq(Html.parse("<p>Read the long introduction first, then <a href=x>go on</a>.</p>", "https://e.com/").blocks[1].pure, nil,
    "a link in a sentence")
eq(find("• One").kind, "item", "list item")
eq(#find("• Two").links, 0, "a link to the same page is just text")
find("3. Three")
find("4. Four")
eq(find("  keep\n    this").kind, "pre", "pre keeps its spaces")
find("Line one\nLine two")
eq(find("Card title").links[1].url, "https://example.com/card", "a link over two blocks, first")
eq(find("Card text").links[1].url, "https://example.com/card", "a link over two blocks, second")
local pics = find("A cat Picture")
eq(pics.links[1].text, "A cat", "picture link named by its alt")
eq(pics.links[2].text, "Picture", "picture link without a name")
eq(find("1.  Story").links[1].url, "https://example.com/story", "table row")
find("2 < 3 and tags pass")
for _i, block in ipairs(b) do
    assert(not block.text:lower():find("hidden"), "hidden text shown: " .. block.text)
    assert(not block.text:find("svg text"), "svg text shown")
    assert(not block.text:find("not shown"), "comment shown")
    assert(not block.text:find("document"), "script shown")
    assert(not block.text:find("color"), "style shown")
end

-- <main> puts what came before it in the menu
page = Html.parse([[<body><header><a href="/">Site</a> <a href="/login">Log in</a></header>
<main><h1>Article</h1><p>Text.</p></main><footer>Foot</footer></body>]], "https://example.com/")
eq(#page.menu, 1, "header went to the menu")
eq(page.menu[1].text, "Site Log in", "header text")
eq(page.blocks[1].text, "Article", "main comes first")
eq(page.blocks[3].text, "Foot", "footer stays")

-- Menus that aren't <nav>, and things that aren't text
page = Html.parse([[<h1>Whale<span class="mw-editsection">[edit]</span></h1>
<div class="vector-dropdown lang"><div><ul><li><a href="/af">Afrikaans</a></li></ul></div></div>
<p>Whales are big.<sup class="reference"><a href="#cite1">[1]</a></sup> <span class="sr-only">Skip</span>Very.</p>
<div role="navigation"><div><a href="/x">X</a></div><div><a href="/y">Y</a></div></div>
<p>After.</p>]], "https://example.com/")
eq(#page.blocks, 3, "three blocks of text")
eq(page.blocks[1].text, "Whale", "edit button left out")
eq(page.blocks[2].text, "Whales are big. Very.", "footnote marks and screen-reader text left out")
eq(page.blocks[3].text, "After.", "text after a menu is text again")
eq(#page.menu, 3, "both menus folded away")
eq(page.menu[1].text, "Afrikaans", "menu by class")
eq(page.menu[3].text, "Y", "menu by role, to its end")

-- Adverts
local ad_page = [[<body class="has-ads page">
<h1>News</h1>
<div class="ad-container"><div><p>Buy shoes!</p></div><a href="https://shop.example/">Shoes</a></div>
<p>Real text with <a href="/story?id=7&utm_source=feed&fbclid=abc">a story</a> and
   <a href="https://ad.doubleclick.net/click?x=1">a paid link</a>.</p>
<aside id="sponsored-links"><p>Paid for</p></aside>
<ins class="adsbygoogle" data-ad-slot="1"></ins>
<table><tr class="result-sponsored"><td><a href="https://duckduckgo.com/y.js?ad_domain=x.com">Ad result</a></td></tr>
<tr><td><a href="https://example.org/">Real result</a></td></tr></table>
<p class="lead add-margin download-ad-free">Not an advert: <a href="/adventure">adventure</a>.</p>
<a class="sponsored" href="/partner">Partner</a>
</body>]]
page = Html.parse(ad_page, "https://example.com/", { block_ads = true })
local shown = {}
for i, block in ipairs(page.blocks) do shown[i] = block.text end
eq(table.concat(shown, " | "), "News | Real text with a story and . | Real result | Not an advert: adventure.",
    "adverts left out")
eq(page.blocks[2].links[1].url, "https://example.com/story?id=7", "tracking tags taken off")
eq(#page.blocks[2].links, 1, "a link to an advertising company is no link")
eq(page.ads, 6, "adverts counted")
page = Html.parse(ad_page, "https://example.com/", {})
shown = {}
for i, block in ipairs(page.blocks) do shown[i] = block.text end
eq(table.concat(shown, " | "), "News | Buy shoes! | Shoes | Real text with a story and a paid link. | Paid for | " ..
    "Ad result | Real result | Not an advert: adventure. | Partner", "with blocking off, everything is shown")
eq(page.blocks[4].links[1].url, "https://example.com/story?id=7&utm_source=feed&fbclid=abc", "and links are as written")
eq(page.ads, 0, "and nothing is counted")
eq(Html.isAdUrl("https://pagead2.googlesyndication.com/x"), true, "a name under an advertising company's")
eq(Html.isAdUrl("https://ads.example.com/x"), true, "an ads. host")
eq(Html.isAdUrl("https://adafruit.com/"), false, "adafruit is a shop")
eq(Html.isAdUrl("https://notdoubleclick.net/"), false, "only the company's own names")
eq(Html.isAdUrl("https://en.wikipedia.org/wiki/Advertising"), false, "a page about adverts")
eq(Html.untrack("https://e.com/a?utm_medium=x&gclid=1"), "https://e.com/a", "only tags: no question mark left")
eq(Html.untrack("https://e.com/a?q=utm_source"), "https://e.com/a?q=utm_source", "values are left alone")
eq(Html.isAd("div", { class = "header loader add badge" }), false, "words that only hold the letters")
eq(Html.isAd("div", { class = "top-ad" }), true, "top-ad")
eq(Html.isAd("body", { class = "ad" }), false, "never the whole page")

-- Only a menu: show it as the page
page = Html.parse([[<nav><a href="/a">A</a></nav>]], "https://example.com/")
eq(#page.blocks, 1, "menu shown when there is nothing else")
eq(#page.menu, 0, "and not twice")

-- <base>
page = Html.parse([[<base href="https://cdn.example.org/x/"><a href="y">Y</a>]], "https://example.com/")
eq(page.blocks[1].links[1].url, "https://cdn.example.org/x/y", "base")

-- Forms
page = Html.parse([[
<form action="/search" method="get">
  <input type="hidden" name="lang" value="en">
  <input type="search" name="q" placeholder="Search the site">
  <select name="sort"><option value="new">New</option><option value="top" selected>Top</option></select>
  <input type="checkbox" name="safe" checked>
  <input type="checkbox" name="unsafe">
  <button type="submit">Go</button>
</form>
<form action="/login" method="post"><input name="user"><input type="password" name="pass"><input type="submit" value="Log in"></form>
<form action="post.php" method="POST"><input name="title"><textarea name="text" placeholder="Your message"></textarea>
<input type="submit" name="send" value="Send it"></form>]], "https://example.com/dir/")
local kinds = {}
for i, block in ipairs(page.blocks) do kinds[i] = block.kind .. ":" .. block.text end
eq(table.concat(kinds, " | "), "input:Search the site | input:Title | input:Your message | submit:Send it", "form rows")
local search = page.blocks[1]
eq(Html.textFields(search.form), 1, "one box to type in")
search.field.value = "moby dick & co"
local url, body = Html.formRequest(search.form)
eq(url, "https://example.com/search?lang=en&q=moby+dick+%26+co&sort=top&safe=on", "get form")
eq(body, nil, "get form has no body")
local post = page.blocks[2]
post.field.value = "Hi"
page.blocks[3].field.value = "a\nb"
url, body = Html.formRequest(post.form)
eq(url, "https://example.com/dir/post.php", "post form address")
eq(body, "title=Hi&text=a%0Ab&send=Send+it", "post form body")

-- Broken pages don't hang or fail
for _i, broken in ipairs{ "<", "<a", "<a href=", "<a href='x", "<p", "</", "<!--", "<!", "<script>", "<title>t",
        "<div hidden>", "&", "&#;", "<a href=x>t", "<<<>>>", "<p a=1 b c='d' e=\"f\" / >x", "<select><option>" } do
    local ok, err = pcall(Html.parse, broken, "https://example.com/")
    assert(ok, "parse failed on " .. broken .. ": " .. tostring(err))
end
eq(Html.parse("<a href=x>t", "https://example.com/").blocks[1].links[1].url, "https://example.com/x", "unclosed link")

-- Plain text
page = Html.parseText("One\nline two\r\n\r\nTwo\n\n\n\nThree")
eq(#page.blocks, 3, "plain text paragraphs")
eq(page.blocks[1].text, "One\nline two", "plain text keeps lines")

-- Cutting long text
local long = string.rep("One sentence here. ", 40)
local pieces = Html.split(long, 200)
for _i, p in ipairs(pieces) do
    assert(#p <= 200, "piece too long")
    assert(p:sub(-1) == ".", "cut at the end of a sentence: " .. p:sub(-12))
end
eq(table.concat(pieces, " ") .. " ", long, "nothing lost")
pieces = Html.split(string.rep("é", 300), 101)
for _i, p in ipairs(pieces) do
    assert(#p % 2 == 0, "cut inside a character")
end
eq(table.concat(pieces), string.rep("é", 300), "nothing lost without spaces")
local fitted = Html.fit({ kind = "text", text = string.rep("Filler words go here. ", 20) .. "See the manual for more. " ..
    string.rep("More filler words here. ", 20), links = { { text = "the manual", url = "u" } } }, 200)
assert(#fitted > 2, "a long block is cut")
local owners = 0
for _i, f in ipairs(fitted) do
    if #f.links > 0 then
        owners = owners + 1
        assert(f.text:find("the manual", 1, true), "the link is with its words")
    end
end
eq(owners, 1, "one piece holds the link")
eq(#Html.fit({ kind = "text", text = "short", links = {} }, 200), 1, "short blocks are left alone")

print(string.format("browser_html: %d checks passed", count))
