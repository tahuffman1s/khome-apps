--[[
The News app's feeds: reading what a website publishes for news readers (RSS, Atom
and RDF), and turning an article's markup into paragraphs. Plain Lua (no screen, no
network), so it can be tested on its own: tools/tests/news_feed.lua.

    Feed.normalize(typed)           an address the reader typed -> "https://…", or nil
    Feed.parse(body)                a feed -> { title = , items = { ... } }
                                    nil, "page" when it is a web page instead; nil, "bad" otherwise
    Feed.discover(html, address)    the feed a web page points to, or nil
    Feed.merge(old, new, now)       the items to keep after looking again
    Feed.chunks(paragraphs)         paragraphs cut to pieces that fit a screen

An item: { id = , title = , link = , date = seconds or false, author = or false,
           text = { paragraph, ... }, cut = true when the text was shortened }
--]]

local Feed = {
    MAX_ITEMS = 30,      -- kept for each feed
    MAX_TEXT = 6000,     -- characters of one article kept on the device
    CHUNK = 420,         -- characters of one piece of a paragraph on screen
}

local floor = math.floor

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- ----------------------------------------------------------------------------
-- Characters

local function utf8(n)
    if n < 0x80 then
        return string.char(n)
    elseif n < 0x800 then
        return string.char(0xC0 + floor(n / 0x40), 0x80 + n % 0x40)
    elseif n < 0x10000 then
        return string.char(0xE0 + floor(n / 0x1000), 0x80 + floor(n / 0x40) % 0x40, 0x80 + n % 0x40)
    elseif n < 0x110000 then
        return string.char(0xF0 + floor(n / 0x40000), 0x80 + floor(n / 0x1000) % 0x40,
            0x80 + floor(n / 0x40) % 0x40, 0x80 + n % 0x40)
    end
    return ""
end

local NAMED = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ",
    mdash = "—", ndash = "–", hellip = "…", lsquo = "‘", rsquo = "’", ldquo = "“", rdquo = "”",
    laquo = "«", raquo = "»", bull = "•", middot = "·", copy = "©", reg = "®", trade = "™",
    euro = "€", pound = "£", yen = "¥", cent = "¢", deg = "°", times = "×", frac12 = "½",
    eacute = "é", egrave = "è", ecirc = "ê", euml = "ë", aacute = "á", agrave = "à", acirc = "â",
    auml = "ä", aring = "å", atilde = "ã", ccedil = "ç", iacute = "í", icirc = "î", iuml = "ï",
    ntilde = "ñ", oacute = "ó", ocirc = "ô", ouml = "ö", otilde = "õ", oslash = "ø", uacute = "ú",
    ucirc = "û", uuml = "ü", szlig = "ß", Eacute = "É", Auml = "Ä", Ouml = "Ö", Uuml = "Ü",
    Aring = "Å", Oslash = "Ø", Ccedil = "Ç", Ntilde = "Ñ", aelig = "æ", AElig = "Æ",
    shy = "", zwnj = "", zwj = "", ensp = " ", emsp = " ", thinsp = " ",
}

--- "&amp;" and its kind, as the characters they stand for.
function Feed.entities(s)
    return (s:gsub("&(#?[%w]+);", function(name)
        if name:sub(1, 1) == "#" then
            local n = name:sub(2, 2):lower() == "x" and tonumber(name:sub(3), 16) or tonumber(name:sub(2))
            if n and n > 0 then
                if n == 160 then return " " end
                return utf8(n)
            end
            return nil
        end
        return NAMED[name]
    end))
end

-- A feed in western Europe's old one-byte characters, as UTF-8.
local function fromLatin1(s)
    return (s:gsub("[\128-\255]", function(c) return utf8(c:byte()) end))
end

-- ----------------------------------------------------------------------------
-- Markup

--- An article's markup as paragraphs of plain text.
function Feed.paragraphs(html)
    if type(html) ~= "string" then return {} end
    local s = html
    s = s:gsub("<!%-%-.-%-%->", "")
    for _i, tag in ipairs({ "script", "style", "figure", "iframe", "svg", "noscript", "form" }) do
        s = s:gsub("<" .. tag .. "[%s>].-</" .. tag .. "%s*>", "\n\n")
    end
    s = s:gsub("<[lL][iI]%s[^>]*>", "\n\n• "):gsub("<[lL][iI]>", "\n\n• ")
    s = s:gsub("<[bB][rR]%s*/?>", "\n")
    s = s:gsub("</?([%a][%w]*)[^>]*>", function(name)
        name = name:lower()
        if name == "p" or name == "div" or name == "blockquote" or name == "tr" or name == "ul" or name == "ol"
                or name == "table" or name == "section" or name == "article" or name == "pre"
                or name:match("^h[1-6]$") then
            return "\n\n"
        end
        return ""
    end)
    s = s:gsub("<[^>]*>", "")
    s = Feed.entities(s)
    s = s:gsub("\r", ""):gsub("[ \t]+", " ")
    local out = {}
    for block in (s .. "\n\n"):gmatch("(.-)\n%s*\n") do
        block = trim(block:gsub("%s*\n%s*", " "))
        if block ~= "" and block ~= "•" then out[#out + 1] = block end
    end
    return out
end

--- One line of plain text from a title's markup.
function Feed.line(html)
    if type(html) ~= "string" then return "" end
    local s = html:gsub("<[^>]*>", "")
    s = Feed.entities(s)
    return trim(s:gsub("%s+", " "))
end

-- Keep the start of an article: whole paragraphs up to the limit. Returns the
-- paragraphs and whether some were left out.
local function shorten(paragraphs, limit)
    local out, used = {}, 0
    for _i, p in ipairs(paragraphs) do
        if used + #p > limit then
            if #out == 0 then
                -- One enormous paragraph: cut it at a space, never inside a character.
                local piece = p:sub(1, limit):gsub("[\128-\191]*$", ""):gsub("%s+%S*$", "")
                out[1] = piece .. "…"
            end
            return out, true
        end
        out[#out + 1] = p
        used = used + #p
    end
    return out, false
end

--- Paragraphs cut into pieces short enough to share a screen, at the ends of sentences.
function Feed.chunks(paragraphs, limit)
    limit = limit or Feed.CHUNK
    local out = {}
    for _i, p in ipairs(paragraphs or {}) do
        while #p > limit do
            local head = p:sub(1, limit)
            local cut
            -- The last end of a sentence in the first `limit` characters, else the last space.
            for pos in head:gmatch("()[%.%?!…”\"']+%s") do cut = pos end
            if cut and cut > limit * 0.4 then
                cut = head:find("%s", cut)
            else
                cut = head:match(".*()%s")
            end
            if not cut or cut < 2 then break end
            out[#out + 1] = trim(p:sub(1, cut))
            p = trim(p:sub(cut + 1))
        end
        if p ~= "" then out[#out + 1] = p end
    end
    return out
end

-- ----------------------------------------------------------------------------
-- Dates

local MONTHS = { jan = 1, feb = 2, mar = 3, apr = 4, may = 5, jun = 6, jul = 7, aug = 8, sep = 9, oct = 10, nov = 11, dec = 12 }
local ZONES = { gmt = 0, ut = 0, utc = 0, z = 0, est = -5, edt = -4, cst = -6, cdt = -5, mst = -7, mdt = -6, pst = -8, pdt = -7,
                bst = 1, cet = 1, cest = 2 }

-- Seconds since 1970 for a moment in UTC.
local function seconds(y, m, d, hh, mm, ss)
    if m <= 2 then
        y = y - 1
        m = m + 12
    end
    local days = 365 * y + floor(y / 4) - floor(y / 100) + floor(y / 400) + floor((153 * (m - 3) + 2) / 5) + d - 719469
    return days * 86400 + hh * 3600 + mm * 60 + ss
end

-- Seconds east of UTC for "+0100", "-05:00", "GMT", "EST".
local function zone(text)
    text = trim(text or "")
    local sign, h, m = text:match("^([%+%-])(%d%d):?(%d%d)")
    if sign then
        local off = tonumber(h) * 3600 + tonumber(m) * 60
        return sign == "-" and -off or off
    end
    return (ZONES[text:lower():match("^%a+") or ""] or 0) * 3600
end

--- When an item says it was published, as seconds since 1970, or false.
function Feed.date(text)
    if type(text) ~= "string" then return false end
    text = trim(text)
    -- 2026-12-04T18:15:00Z, 2026-12-04T18:15:00.123+01:00, 2026-12-04
    local y, mo, d, rest = text:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)(.*)$")
    if y then
        local hh, mm, tail = rest:match("^[T%s](%d%d):(%d%d)(.*)$")
        local ss = 0
        if hh then
            local s2, t2 = tail:match("^:(%d%d)(.*)$")
            if s2 then ss, tail = tonumber(s2), t2 end
            tail = tail:gsub("^[%.,]%d+", "")
        end
        return seconds(tonumber(y), tonumber(mo), tonumber(d), tonumber(hh or 12), tonumber(mm or 0), ss)
            - (hh and zone(tail) or 0)
    end
    -- Fri, 04 Dec 2026 18:15:00 GMT (the day's name and the seconds may be missing)
    local day, month, year, hh, mm, tail = text:match("(%d%d?)%s+(%a%a%a)%a*%s+(%d%d%d?%d?)%s+(%d%d?):(%d%d)(.*)$")
    if day and MONTHS[month:lower()] then
        year = tonumber(year)
        if year < 100 then year = year + (year < 70 and 2000 or 1900) end
        local ss = 0
        local s2, t2 = tail:match("^:(%d%d)(.*)$")
        if s2 then ss, tail = tonumber(s2), t2 end
        return seconds(year, MONTHS[month:lower()], tonumber(day), tonumber(hh), tonumber(mm), ss) - zone(tail)
    end
    return false
end

-- ----------------------------------------------------------------------------
-- Addresses

--- What the reader typed, as an address to fetch: "bbc.com/news" -> "https://bbc.com/news".
function Feed.normalize(typed)
    if type(typed) ~= "string" then return nil end
    local s = trim(typed)
    s = s:gsub("^[fF][eE][eE][dD]:(//)", "https:%1"):gsub("^[fF][eE][eE][dD]:", "")
    if not s:match("^%a[%w+.-]*://") then s = "https://" .. s end
    local scheme, host = s:match("^(%a+)://([^/%?#]+)")
    if not scheme or s:find("%s") then return nil end
    scheme = scheme:lower()
    if scheme ~= "http" and scheme ~= "https" then return nil end
    -- A name with a dot in it, or this machine (for tests), or a number.
    if not (host:find(".", 1, true) or host:match("^localhost")) then return nil end
    return scheme .. s:sub(#scheme + 1)
end

--- A link found on a page, as a whole address.
function Feed.resolve(base, ref)
    if type(ref) ~= "string" then return nil end
    ref = trim(Feed.entities(ref))
    if ref == "" then return nil end
    if ref:match("^https?://") then return ref end
    local scheme, host, path = tostring(base):match("^(https?)://([^/%?#]+)([^%?#]*)")
    if not scheme then return nil end
    if ref:sub(1, 2) == "//" then return scheme .. ":" .. ref end
    if ref:match("^%a[%w+.-]*:") then return nil end
    if ref:sub(1, 1) == "/" then return scheme .. "://" .. host .. ref end
    local dir = path:match("^(.*/)") or "/"
    return scheme .. "://" .. host .. dir .. ref
end

--- The name of the website an address is on: "www.example.com" -> "example.com".
function Feed.host(address)
    local host = tostring(address or ""):match("^%a+://([^/%?#:]+)")
    return host and (host:gsub("^www%.", "")) or nil
end

local function attr(tag, name)
    return tag:match("[%s\"']" .. name .. "%s*=%s*\"([^\"]*)\"") or tag:match("[%s\"']" .. name .. "%s*=%s*'([^']*)'")
end

--- The feed a web page says it has, or nil.
function Feed.discover(html, address)
    if type(html) ~= "string" then return nil end
    for tag in html:gmatch("<[lL][iI][nN][kK]%s[^>]*>") do
        local kind = (attr(tag, "type") or ""):lower()
        if kind:find("rss+xml", 1, true) or kind:find("atom+xml", 1, true) then
            local found = Feed.resolve(address, attr(tag, "href"))
            if found then return found end
        end
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- Feeds

-- What is between <name ...> and </name> in `xml`, CDATA unwrapped and "&amp;" decoded
-- once: nil when the tag isn't there.
local function field(xml, name)
    local pos = 1
    while true do
        local s, e = xml:find("<" .. name, pos, true)
        if not s then return nil end
        local after = xml:sub(e + 1, e + 1)
        if after == ">" or after == "/" or after:match("%s") then
            local close = xml:find(">", e + 1, true)
            if not close then return nil end
            if xml:sub(close - 1, close - 1) == "/" then return "" end
            local stop = xml:find("</" .. name, close + 1, true)
            if not stop then return nil end
            local raw = xml:sub(close + 1, stop - 1)
            if not raw:find("<![CDATA[", 1, true) then return Feed.entities(raw) end
            local out, at = {}, 1
            while true do
                local cs, ce = raw:find("<![CDATA[", at, true)
                if not cs then
                    out[#out + 1] = Feed.entities(raw:sub(at))
                    break
                end
                out[#out + 1] = Feed.entities(raw:sub(at, cs - 1))
                local cend = raw:find("]]>", ce + 1, true) or (#raw + 1)
                out[#out + 1] = raw:sub(ce + 1, cend - 1)
                at = cend + 3
            end
            return table.concat(out)
        end
        pos = e + 1
    end
end

local function first(xml, ...)
    for _i, name in ipairs({ ... }) do
        local v = field(xml, name)
        if v and trim(v) ~= "" then return v end
    end
    return nil
end

-- An Atom entry's link to the article itself.
local function atomLink(xml)
    local fallback
    for tag in xml:gmatch("<link%s[^>]*>") do
        local href = attr(tag, "href")
        local rel = attr(tag, "rel")
        if href and (rel == nil or rel == "alternate") then return Feed.entities(href) end
        fallback = fallback or (href and rel ~= "self" and rel ~= "enclosure" and Feed.entities(href)) or nil
    end
    return fallback
end

local function item(xml, atom)
    local title = Feed.line(first(xml, "title") or "")
    local link
    if atom then
        link = atomLink(xml)
    else
        link = first(xml, "link")
        link = link and trim(link) or nil
        if not link then
            local guid = first(xml, "guid")
            if guid and trim(guid):match("^https?://") then link = trim(guid) end
        end
    end
    if link and not link:match("^https?://[^%s]+$") then link = nil end
    local body
    if atom then
        body = first(xml, "content", "summary")
    else
        -- A feed with the whole article gives it apart from its one-line description.
        body = first(xml, "content:encoded", "description", "summary")
    end
    local text, cut = shorten(Feed.paragraphs(body), Feed.MAX_TEXT)
    if title == "" then
        title = text[1] and (#text[1] > 90 and (text[1]:sub(1, 90):gsub("[\128-\191]*$", ""):gsub("%s+%S*$", "") .. "…") or text[1]) or ""
    end
    if title == "" and not link then return nil end
    local author = first(xml, "dc:creator")
    if not author then
        local block = field(xml, "author")
        author = block and (field(block, "name") or (not block:find("<", 1, true) and block)) or nil
    end
    author = author and Feed.line(author) or ""
    local id = first(xml, atom and "id" or "guid")
    return {
        id = trim(id or link or title),
        title = title ~= "" and title or link,
        link = link or false,
        date = Feed.date(first(xml, "pubDate", "published", "updated", "dc:date")),
        author = author ~= "" and #author < 80 and author or false,
        text = text,
        cut = cut or nil,
    }
end

--- Read a feed. nil, "page" when `body` is a web page; nil, "bad" when it is neither.
function Feed.parse(body)
    if type(body) ~= "string" or body == "" then return nil, "bad" end
    body = body:gsub("^\239\187\191", "")
    local head = body:sub(1, 2000)
    local declared = (head:match("^%s*<%?xml[^>]-encoding%s*=%s*[\"']([^\"']+)") or ""):lower()
    if declared:match("^iso%-8859%-1") or declared == "latin1" or declared == "windows-1252" or declared == "us-ascii" then
        body = fromLatin1(body)
    end
    local atom = head:find("<feed[%s>]") ~= nil and not head:find("<rss[%s>]")
    local rss = head:find("<rss[%s>]") ~= nil or head:find("<rdf:RDF[%s>]") ~= nil
    if not atom and not rss then
        local low = head:lower()
        if low:find("<html", 1, true) or low:find("<!doctype html", 1, true) or low:find("<head", 1, true) then
            return nil, "page"
        end
        return nil, "bad"
    end
    local open, close = "<item", "</item>"
    if atom then open, close = "<entry", "</entry>" end
    local items, seen = {}, {}
    local first_item = body:find(open .. "[%s>]")
    -- The feed's own name is before its first item (an item has a title too).
    local top = first_item and body:sub(1, first_item - 1) or body
    local pos = first_item
    while pos and #items < Feed.MAX_ITEMS do
        local stop_s, stop_e = body:find(close, pos, true)
        if not stop_s then break end
        local it = item(body:sub(pos, stop_s - 1), atom)
        if it and not seen[it.id] then
            seen[it.id] = true
            items[#items + 1] = it
        end
        pos = body:find(open .. "[%s>]", stop_e + 1)
    end
    return { title = Feed.line(first(top, "title") or ""), items = items }
end

--[[
The items to keep after looking again: the feed's own, then the ones it has dropped
that are still worth keeping, newest first, no more than MAX_ITEMS. An item without a
date is given the moment it was first seen, so that it has a place among the others.
--]]
function Feed.merge(old, new, now)
    local was = {}
    for _i, it in ipairs(old or {}) do was[it.id] = it end
    local out, have = {}, {}
    for _i, it in ipairs(new or {}) do
        it.seen = was[it.id] and was[it.id].seen or now
        out[#out + 1] = it
        have[it.id] = true
    end
    for _i, it in ipairs(old or {}) do
        if not have[it.id] then out[#out + 1] = it end
    end
    for i, it in ipairs(out) do it._n = i end
    table.sort(out, function(a, b)
        local ta, tb = a.date or a.seen or 0, b.date or b.seen or 0
        if ta ~= tb then return ta > tb end
        return a._n < b._n
    end)
    for i = #out, 1, -1 do
        out[i]._n = nil
        if i > Feed.MAX_ITEMS then out[i] = nil end
    end
    return out
end

return Feed
