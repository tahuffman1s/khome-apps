--[[
Turns a web page into something an e-reader can show: a list of blocks of plain text
(headings, paragraphs, list items), each with the links found in it, plus the simple
forms of the page (a search box, say).

    local page = Html.parse(html, "https://example.com/a/b.html")
    page.title    "Example"
    page.blocks   { { kind = "heading" | "text" | "item" | "pre", text = , level = ,
                      links = { { text = , url = }, ... }, pure = true when (nearly) the whole
                      block is one link },
                    { kind = "image", url = , alt = , w = , h = (as the page says, or nil),
                      link = where a tap on it leads, or nil },   -- only with opts.images
                    { kind = "input", form = , field = , text = label },
                    { kind = "submit", form = , text = label }, ... }
    page.menu     the same, for what the page keeps in <nav> or before its <main>

No scripts and no styles. Html.rescue finds the text some script-built pages carry
with them. Plain Lua with no KOReader modules, so it can be
tested anywhere (tools/tests/browser_html.lua).
--]]

local Html = {}

-- ----------------------------------------------------------------------------
-- Text

local NAMED = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ", ensp = " ", emsp = " ",
    thinsp = " ", shy = "", zwnj = "", zwj = "", lrm = "", rlm = "",
    copy = "©", reg = "®", trade = "™", hellip = "…", mdash = "—", ndash = "–",
    lsquo = "‘", rsquo = "’", sbquo = "‚", ldquo = "“", rdquo = "”", bdquo = "„",
    laquo = "«", raquo = "»", lsaquo = "‹", rsaquo = "›", bull = "•", middot = "·",
    deg = "°", euro = "€", pound = "£", yen = "¥", cent = "¢", times = "×", divide = "÷",
    minus = "−", plusmn = "±", ne = "≠", le = "≤", ge = "≥", asymp = "≈", infin = "∞",
    rarr = "→", larr = "←", uarr = "↑", darr = "↓", harr = "↔", hearts = "♥",
    sect = "§", para = "¶", dagger = "†", Dagger = "‡", prime = "′", Prime = "″",
    frac12 = "½", frac14 = "¼", frac34 = "¾", sup1 = "¹", sup2 = "²", sup3 = "³",
    micro = "µ", iexcl = "¡", iquest = "¿", ordf = "ª", ordm = "º", szlig = "ß",
    agrave = "à", aacute = "á", acirc = "â", atilde = "ã", auml = "ä", aring = "å", aelig = "æ",
    ccedil = "ç", egrave = "è", eacute = "é", ecirc = "ê", euml = "ë",
    igrave = "ì", iacute = "í", icirc = "î", iuml = "ï", ntilde = "ñ",
    ograve = "ò", oacute = "ó", ocirc = "ô", otilde = "õ", ouml = "ö", oslash = "ø",
    ugrave = "ù", uacute = "ú", ucirc = "û", uuml = "ü", yacute = "ý", yuml = "ÿ",
    Agrave = "À", Aacute = "Á", Acirc = "Â", Atilde = "Ã", Auml = "Ä", Aring = "Å", AElig = "Æ",
    Ccedil = "Ç", Egrave = "È", Eacute = "É", Ecirc = "Ê", Euml = "Ë",
    Igrave = "Ì", Iacute = "Í", Icirc = "Î", Iuml = "Ï", Ntilde = "Ñ",
    Ograve = "Ò", Oacute = "Ó", Ocirc = "Ô", Otilde = "Õ", Ouml = "Ö", Oslash = "Ø",
    Ugrave = "Ù", Uacute = "Ú", Ucirc = "Û", Uuml = "Ü", Yacute = "Ý",
    alpha = "α", beta = "β", gamma = "γ", delta = "δ", pi = "π", mu = "μ", omega = "ω",
    lambda = "λ", sigma = "σ", theta = "θ", Delta = "Δ", Omega = "Ω", Sigma = "Σ",
}

local function utf8char(n)
    if n < 0x80 then
        return string.char(n)
    elseif n < 0x800 then
        return string.char(0xC0 + math.floor(n / 0x40), 0x80 + n % 0x40)
    elseif n < 0x10000 then
        return string.char(0xE0 + math.floor(n / 0x1000), 0x80 + math.floor(n / 0x40) % 0x40, 0x80 + n % 0x40)
    elseif n < 0x110000 then
        return string.char(0xF0 + math.floor(n / 0x40000), 0x80 + math.floor(n / 0x1000) % 0x40,
            0x80 + math.floor(n / 0x40) % 0x40, 0x80 + n % 0x40)
    end
    return "?"
end

--- "&amp;" -> "&", "&#233;" -> "é". Unknown names are left as they are.
function Html.decode(s)
    if not s:find("&", 1, true) then return s end
    return (s:gsub("&(#?[%w]+)(;?)", function(name, semi)
        if name:sub(1, 1) == "#" then
            local n
            if name:sub(2, 2):lower() == "x" then
                n = tonumber(name:sub(3), 16)
            else
                n = tonumber(name:sub(2))
            end
            if not n or n == 0 or (n >= 0xD800 and n <= 0xDFFF) then return nil end
            if n == 0xA0 then return " " end
            return utf8char(n)
        end
        -- Without its ";" a name is more likely part of an address ("?a=1&copy=2").
        if semi == "" then return nil end
        return NAMED[name]
    end))
end

local function trim(s)
    return (s:gsub("^[%s]+", ""):gsub("[%s]+$", ""))
end
Html.trim = trim

-- Windows-1252's own characters in 0x80..0x9F (the rest of the page is Latin-1).
local CP1252 = {
    [0x80] = 0x20AC, [0x82] = 0x201A, [0x83] = 0x0192, [0x84] = 0x201E, [0x85] = 0x2026,
    [0x86] = 0x2020, [0x87] = 0x2021, [0x88] = 0x02C6, [0x89] = 0x2030, [0x8A] = 0x0160,
    [0x8B] = 0x2039, [0x8C] = 0x0152, [0x8E] = 0x017D, [0x91] = 0x2018, [0x92] = 0x2019,
    [0x93] = 0x201C, [0x94] = 0x201D, [0x95] = 0x2022, [0x96] = 0x2013, [0x97] = 0x2014,
    [0x98] = 0x02DC, [0x99] = 0x2122, [0x9A] = 0x0161, [0x9B] = 0x203A, [0x9C] = 0x0153,
    [0x9E] = 0x017E, [0x9F] = 0x0178,
}

--- The character set a page says it is written in (lowercase), or nil.
function Html.charset(content_type, body)
    local cs = content_type and content_type:lower():match("charset%s*=%s*[\"']?([%w_%-]+)")
    if not cs and body then
        cs = body:sub(1, 4096):lower():match("<meta[^>]-charset%s*=%s*[\"']?([%w_%-]+)")
    end
    return cs
end

--- A page in Latin-1 or Windows-1252, as UTF-8. Anything else is returned untouched.
function Html.toUtf8(body, charset)
    charset = charset and charset:lower() or ""
    if not (charset == "iso-8859-1" or charset == "latin1" or charset == "windows-1252"
            or charset == "cp1252" or charset == "iso8859-1" or charset == "us-ascii") then
        return body
    end
    return (body:gsub("[\128-\255]", function(c)
        local b = c:byte()
        return utf8char(CP1252[b] or b)
    end))
end

-- ----------------------------------------------------------------------------
-- Addresses

local function escapeUrl(u)
    -- Spaces, quotes and anything outside ASCII, the way a server expects them.
    return (u:gsub("[^%w%-%._~:/%?#%[%]@!%$&'%(%)%*%+,;=%%]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function unescape(s)
    return (s:gsub("%+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function escapeValue(s)
    return (s:gsub("[^%w%-%._~ ]", function(c) return string.format("%%%02X", c:byte()) end):gsub(" ", "+"))
end

local function normalizePath(path)
    local out = {}
    local last
    for seg in (path .. "/"):gmatch("([^/]*)/") do
        last = seg
        if seg == ".." then
            if #out > 1 then table.remove(out) end
        elseif seg ~= "." then
            out[#out + 1] = seg
        end
    end
    if last == "." or last == ".." then out[#out + 1] = "" end
    local p = table.concat(out, "/")
    if p:sub(1, 1) ~= "/" then p = "/" .. p end
    return p
end

-- "https://host/a/b?q" -> "https", "host", "/a/b", "?q"
local function parts(url)
    local scheme, host, rest = url:match("^(%a[%w+.-]*)://([^/?#]*)(.*)$")
    if not scheme then return nil end
    rest = rest:gsub("#.*$", "")
    local path, query = rest:match("^([^?]*)(.*)$")
    if path == "" then path = "/" end
    return scheme:lower(), host, path, query
end

--- The full address a link on the page at `base` points to. nil for what a browser
-- like this can't follow: a place on the same page, mail, scripts.
function Html.resolve(base, ref)
    if type(ref) ~= "string" then return nil end
    ref = trim(ref):gsub("[\r\n\t]", "")
    if ref:sub(1, 1) == "#" then return nil end
    ref = ref:gsub("#.*$", "")
    local scheme = ref:match("^(%a[%w+.-]*):")
    if scheme then
        scheme = scheme:lower()
        if scheme ~= "http" and scheme ~= "https" then return nil end
        local s, host, path, query = parts(ref)
        if not s or host == "" then return nil end
        return escapeUrl(s .. "://" .. host .. normalizePath(path) .. query)
    end
    local bs, bhost, bpath, bquery = parts(base or "")
    if not bs then return nil end
    if ref == "" then return escapeUrl(bs .. "://" .. bhost .. bpath .. bquery) end
    if ref:sub(1, 2) == "//" then return Html.resolve(base, bs .. ":" .. ref) end
    local path, query = ref:match("^([^?]*)(.*)$")
    if path == "" then
        path = bpath
    elseif path:sub(1, 1) ~= "/" then
        path = bpath:gsub("[^/]*$", "") .. path
    end
    return escapeUrl(bs .. "://" .. bhost .. normalizePath(path) .. query)
end

--- Some search pages wrap every result in an address of their own: the real one.
function Html.unwrap(url)
    if url and url:match("^https?://[%w%.]*duckduckgo%.com/l/%?") then
        local target = url:match("[?&]uddg=([^&]+)")
        target = target and Html.resolve(nil, unescape(target))
        if target then return target end
    end
    return url
end

--- "example.com" from "https://www.example.com/page".
function Html.host(url)
    local _s, host = parts(url or "")
    if not host then return nil end
    host = host:gsub("^[^@]*@", ""):gsub(":%d+$", ""):gsub("^www%.", "")
    return host
end

--- The last part of an address, as a file name, or nil.
function Html.fileName(url)
    local _s, _h, path = parts(url or "")
    if not path then return nil end
    local name = unescape(path:match("([^/]*)$") or ""):gsub("[%c/\\:*?\"<>|]", "_")
    name = trim(name)
    if name == "" or name == "." or name == ".." then return nil end
    return name
end

Html.SEARCH = "https://lite.duckduckgo.com/lite/?q=%s"
-- For the full web view, which can show the ordinary search page.
Html.SEARCH_FULL = "https://duckduckgo.com/?q=%s"

--- What someone typed in the address box: an address, or words to search for.
-- Returns the address to open and true when it is a search.
function Html.fromInput(text, search)
    text = trim(text or "")
    if text == "" then return nil end
    if text:match("^https?://[^%s]+$") then return Html.resolve(nil, text), false end
    if not text:find("%s") then
        local host = text:match("^([^/?#]+)")
        if host and (host:match("^[%w%-%.]+%.%a%a+:?%d*$") or host:match("^localhost:?%d*$")
                or host:match("^%d+%.%d+%.%d+%.%d+:?%d*$")) then
            -- A number or "localhost" is a machine nearby, which rarely has HTTPS.
            local scheme = host:match("^%a[%w%-%.]*%.%a%a+") and "https://" or "http://"
            return Html.resolve(nil, scheme .. text), false
        end
    end
    return string.format(search or Html.SEARCH, escapeValue(text)), true
end

-- ----------------------------------------------------------------------------
-- Forms

--- What to ask the server for when a form is sent: an address, and for forms that
-- post, the body to send with it.
function Html.formRequest(form)
    local pairs_ = {}
    for _i, f in ipairs(form.fields) do
        if f.name and f.name ~= "" then
            pairs_[#pairs_ + 1] = escapeValue(f.name) .. "=" .. escapeValue(f.value or "")
        end
    end
    local data = table.concat(pairs_, "&")
    if form.method == "post" then return form.action, data end
    local s, host, path = parts(form.action)
    return s .. "://" .. host .. path .. "?" .. data, nil
end

function Html.textFields(form)
    local n = 0
    for _i, f in ipairs(form.fields) do
        if f.kind == "text" then n = n + 1 end
    end
    return n
end

-- ----------------------------------------------------------------------------
-- Pages

local VOID = {}
for name in ("area base br col embed hr img input link meta param source track wbr"):gmatch("%S+") do
    VOID[name] = true
end

local BLOCK = {}
for name in ([[address article aside blockquote body caption dd details dialog div dl dt
        fieldset figcaption figure footer form h1 h2 h3 h4 h5 h6 header hgroup hr li main menu nav ol
        p pre section summary table tbody tfoot thead tr ul]]):gmatch("%S+") do
    BLOCK[name] = true
end

-- Left out with everything inside them.
local SKIP = {}
for name in ("svg template iframe object canvas audio video button select math"):gmatch("%S+") do
    SKIP[name] = true
end

local TEXT_INPUT = { text = true, search = true, email = true, url = true, tel = true, number = true }

-- Class names sites use for what is not part of the text: things only a screen
-- reader or a mouse gets, edit buttons, footnote marks.
local HIDDEN_CLASS = {}
for name in ([[noprint mw-editsection mw-jump-link reference sr-only visually-hidden screen-reader-text
        d-none]]):gmatch("%S+") do
    HIDDEN_CLASS[name] = true
end

-- ... and for menus that aren't marked up as <nav>.
local MENU_CLASS = {}
for name in ("navbox sidebar vector-dropdown mw-portlet dropdown-menu"):gmatch("%S+") do
    MENU_CLASS[name] = true
end

local function hasClass(attrs, set)
    local class = attrs.class
    if not class or class == "" then return false end
    for name in class:gmatch("%S+") do
        if set[name] then return true end
    end
    return false
end

-- ----------------------------------------------------------------------------
-- Adverts
--
-- Nothing here runs scripts or loads pictures or frames, which is how most adverts
-- arrive. What is left: parts of the page marked as adverts, links to advertising
-- companies, and the tags on links that follow a reader from site to site.

local AD_WORDS = { "advert", "sponsor", "adsbygoogle", "taboola", "outbrain", "promoted", "dfp-", "googlead" }
local AD_EXACT = {}
for name in ("ad ads adbox adunit adslot adzone adwrap adcontainer banner-ad banner_ad"):gmatch("%S+") do
    AD_EXACT[name] = true
end
-- Never the whole page, whatever it is called ("has-ads" on <body> is common).
local AD_NEVER = { html = true, body = true, main = true, article = true, a = true, input = true, form = true }

local function adName(value)
    if not value or value == "" then return false end
    for name in value:lower():gmatch("%S+") do
        if AD_EXACT[name] or name:find("^ads?[-_]") or name:find("[-_]ads?$") or name:find("[-_]ads?[-_]") then
            -- "no-ads", "has-ads", "ad-free" describe the page, not an advert.
            if not (name:find("^no[-_]") or name:find("^has[-_]") or name:find("^with")
                    or name:find("ads?[-_]free")) then
                return true
            end
        end
        for _i, word in ipairs(AD_WORDS) do
            if name:find(word, 1, true) then return true end
        end
    end
    return false
end

--- Is this part of a page an advert, going by what the site calls it?
function Html.isAd(tag, attrs)
    if AD_NEVER[tag] then return false end
    return adName(attrs.class) or adName(attrs.id) or attrs["data-ad"] ~= nil or attrs["data-ad-slot"] ~= nil
        or attrs["data-ad-unit"] ~= nil
end

local AD_HOSTS = {}
for name in ([[doubleclick.net googlesyndication.com googleadservices.com googletagservices.com
        googletagmanager.com adservice.google.com amazon-adsystem.com taboola.com outbrain.com criteo.com
        criteo.net adnxs.com rubiconproject.com pubmatic.com openx.net adsrvr.org scorecardresearch.com
        quantserve.com moatads.com zedo.com adform.net smartadserver.com casalemedia.com advertising.com
        adroll.com mgid.com revcontent.com popads.net propellerads.com bidswitch.net media.net
        ads-twitter.com ads.linkedin.com adsystem.com 2mdn.net yieldmo.com sharethrough.com
        teads.tv buysellads.com carbonads.net carbonads.com adcolony.com inmobi.com]]):gmatch("%S+") do
    AD_HOSTS[name] = true
end

--- The advertising companies' websites, as a list.
function Html.adHosts()
    local list = {}
    for name in pairs(AD_HOSTS) do list[#list + 1] = name end
    table.sort(list)
    return list
end

--- Does this address belong to an advertising company?
function Html.isAdUrl(url)
    local _s, host, path = parts(url or "")
    if not host then return false end
    host = host:lower():gsub("^[^@]*@", ""):gsub(":%d+$", "")
    if host:find("^ads?%d*%.") or host:find("^adserver") or host:find("^adclick") then return true end
    -- The host itself, or any name above it: "x.y.doubleclick.net".
    local name = host
    while name do
        if AD_HOSTS[name] then return true end
        name = name:match("^[^.]+%.(.+%..+)$")
    end
    -- Search pages send paid results through an address of their own.
    if host:find("duckduckgo%.com$") and path:find("^/y%.js") then return true end
    if host:find("google%.") and path:find("^/aclk") then return true end
    return false
end

local TRACKING = {}
for name in ([[fbclid gclid gclsrc dclid msclkid mc_eid mc_cid igshid yclid twclid ttclid _ga _gl
        ref_src ref_url oly_anon_id oly_enc_id vero_id wickedid s_cid mkt_tok]]):gmatch("%S+") do
    TRACKING[name] = true
end

--- An address without the tags that follow a reader around ("utm_source", "fbclid").
function Html.untrack(url)
    local head, query = url:match("^([^?]*)%?(.*)$")
    if not head then return url end
    local kept = {}
    for pair in query:gmatch("[^&]+") do
        local name = (pair:match("^([^=]*)") or ""):lower()
        if not (TRACKING[name] or name:find("^utm_")) then kept[#kept + 1] = pair end
    end
    if #kept == 0 then return head end
    return head .. "?" .. table.concat(kept, "&")
end

local function hidden(attrs)
    if attrs.hidden or attrs["aria-hidden"] == "true" then return true end
    if hasClass(attrs, HIDDEN_CLASS) then return true end
    local style = attrs.style
    if style then
        style = style:lower()
        if style:find("display%s*:%s*none") or style:find("visibility%s*:%s*hidden") then return true end
    end
    return false
end

-- Reads a tag's attributes starting at `pos`; returns them and the position after ">".
local function readAttrs(html, pos)
    local attrs = {}
    local len = #html
    while pos <= len do
        pos = html:find("[^%s/]", pos) or len + 1
        if pos > len then break end
        if html:sub(pos, pos) == ">" then return attrs, pos + 1 end
        local s, e, name = html:find("^([^%s=/>]+)", pos)
        if not s then
            pos = pos + 1
        else
            pos = e + 1
            local value = ""
            local es = html:find("^%s*=", pos)
            if es then
                local _s, ee = html:find("^%s*=%s*", pos)
                pos = ee + 1
                local q = html:sub(pos, pos)
                if q == '"' or q == "'" then
                    local close = html:find(q, pos + 1, true) or len + 1
                    value = html:sub(pos + 1, close - 1)
                    pos = close + 1
                else
                    local _vs, ve = html:find("^[^%s>]*", pos)
                    value = html:sub(pos, ve)
                    pos = ve + 1
                end
            end
            name = name:lower()
            if attrs[name] == nil then attrs[name] = Html.decode(value) end
        end
    end
    return attrs, len + 1
end

local function labelFor(attrs)
    local label = attrs.placeholder or attrs["aria-label"] or attrs.title
    if not label or trim(label) == "" then
        label = (attrs.name or ""):gsub("[_%-%[%]]+", " ")
        if #label <= 1 then label = "" end
    end
    label = trim(label)
    if label ~= "" then label = label:sub(1, 1):upper() .. label:sub(2) end
    return label
end

-- Where a picture really is: pages that load pictures late keep the address aside.
local function imageSource(attrs)
    local src = attrs["data-src"] or attrs["data-lazy-src"] or attrs["data-original"] or attrs.src
    if not src or trim(src) == "" or src:find("^%s*data:") then
        local set = attrs.srcset or attrs["data-srcset"]
        src = set and set:match("^%s*(%S+)")
        if src then src = src:gsub(",$", "") end
    end
    if not src or src:find("^%s*data:") then return nil end
    return src
end

-- Icons, spacers and counters: pictures the page itself says are tiny.
local function smallImage(attrs)
    local w = tonumber((attrs.width or ""):match("^%s*(%d+)"))
    local h = tonumber((attrs.height or ""):match("^%s*(%d+)"))
    return (w and w < 48) or (h and h < 48) or false, w, h
end

--- Parse a page. `opts.picture` is the word for a link that is only a picture;
-- `opts.images` puts the page's pictures in the blocks; `opts.block_ads` leaves adverts out.
function Html.parse(html, base, opts)
    opts = opts or {}
    local picture = opts.picture or "Picture"
    local block_ads = opts.block_ads == true
    local show_images = opts.images == true
    local seen_images = {}
    local lower = html:lower()
    local len = #html
    local page = { title = nil, blocks = {}, menu = {}, base = base, ads = 0 }
    local blocks, menu = page.blocks, page.menu

    local cur = { buf = {}, len = 0, links = {}, ends_space = true }
    local kind, level, prefix = "text", nil, nil
    local link            -- { url = , buf = {}, label = }
    local nav             -- { tag = , depth = }: inside a menu
    local pre_depth = 0
    local lists = {}
    local skip            -- { tag = , depth = }
    local form, select_field
    local forms = {}
    local seen_main = false

    local function out() return nav and menu or blocks end

    local function emit(s)
        if s == "" then return end
        if cur.len == 0 or cur.ends_space then s = s:gsub("^ +", "") end
        if s == "" then return end
        cur.buf[#cur.buf + 1] = s
        cur.len = cur.len + #s
        local last = s:sub(-1)
        cur.ends_space = last == " " or last == "\n"
        if link then link.buf[#link.buf + 1] = s end
    end

    local function text(s)
        s = Html.decode(s)
        if pre_depth > 0 then
            if s ~= "" then
                cur.buf[#cur.buf + 1] = s
                cur.len = cur.len + #s
                cur.ends_space = false
                if link then link.buf[#link.buf + 1] = s end
            end
            return
        end
        emit((s:gsub("\194\160", " "):gsub("[ \t\r\n\f]+", " ")))
    end

    -- The part of the open link that lies in this block.
    local function linkPiece(final)
        if not link then return end
        local t = trim(table.concat(link.buf):gsub("%s+", " "))
        if t == "" and final and not link.pictured then
            t = trim(link.label or "")
            if t == "" and link.has_picture then t = picture end
            if t ~= "" then
                link.buf = {}
                emit(cur.len > 0 and not cur.ends_space and (" " .. t) or t)
            end
        end
        if t ~= "" then cur.links[#cur.links + 1] = { text = t, url = link.url } end
        link.buf = {}
    end

    local function flush()
        linkPiece(false)
        local t = table.concat(cur.buf)
        local links = cur.links
        cur = { buf = {}, len = 0, links = {}, ends_space = true }
        if kind == "pre" then
            t = t:gsub("\r\n?", "\n"):gsub("^\n+", ""):gsub("%s+$", "")
        else
            t = trim(t:gsub(" *\n *", "\n"):gsub("\n\n\n+", "\n\n"))
        end
        if t == "" then return false end
        local block = { kind = kind, text = t, links = links }
        if kind == "heading" then block.level = level end
        -- One link and little else ("3. A headline", "Kingdom: Animalia"): the whole
        -- line is the link.
        if #links == 1 and kind ~= "pre" and #t - #links[1].text <= math.max(12, math.floor(#t * 0.25)) then
            block.pure = true
        end
        -- A link on a line of its own already looks like a list row: no bullet.
        if kind == "item" and prefix and not (block.pure and prefix == "• ") then block.text = prefix .. t end
        prefix = nil
        local list = out()
        list[#list + 1] = block
        return true
    end

    local function closeLink()
        if not link then return end
        linkPiece(true)
        link = nil
    end

    local function closeForm()
        if not form then return end
        flush()
        if Html.textFields(form) > 1 and not form.blocked then
            local list = out()
            list[#list + 1] = { kind = "submit", form = form, text = form.submit or "" }
        end
        form = nil
    end

    local function addField(attrs, field_kind, value)
        if not form then return nil end
        local field = { name = attrs.name, value = value or attrs.value or "", kind = field_kind }
        form.fields[#form.fields + 1] = field
        return field
    end

    local function addInput(attrs, field_kind)
        flush()
        kind = "text"
        local field = addField(attrs, "text", field_kind == "textarea" and "" or nil)
        if not field then return end
        local list = out()
        list[#list + 1] = { kind = "input", form = form, field = field, text = labelFor(attrs) }
    end

    local pos = 1
    while pos <= len do
        local lt = html:find("<", pos, true)
        if not lt then
            if not skip then text(html:sub(pos)) end
            break
        end
        if lt > pos and not skip then text(html:sub(pos, lt - 1)) end
        pos = lt

        if html:find("^<!%-%-", pos) then
            local _s, e = html:find("-->", pos + 4, true)
            pos = (e or len) + 1
        elseif html:find("^<[!?]", pos) then
            local e = html:find(">", pos, true)
            pos = (e or len) + 1
        elseif html:find("^</%a", pos) then
            local _s, e, name = html:find("^</(%a[%w:%-]*)[^>]*>?", pos)
            pos = e + 1
            name = name:lower()
            if skip then
                if name == skip.tag then
                    skip.depth = skip.depth - 1
                    if skip.depth <= 0 then
                        if select_field then select_field = nil end
                        skip = nil
                    end
                end
            elseif name == "a" then
                closeLink()
            elseif name == "form" then
                closeForm()
            elseif name == "td" or name == "th" then
                -- the next cell adds the gap
            elseif BLOCK[name] then
                flush()
                kind, prefix = "text", nil
                if name == "pre" then
                    pre_depth = math.max(0, pre_depth - 1)
                elseif name == "ul" or name == "ol" then
                    table.remove(lists)
                end
            end
            if nav and name == nav.tag and not skip then
                nav.depth = nav.depth - 1
                if nav.depth <= 0 then
                    flush()
                    nav = nil
                end
            end
        elseif html:find("^<%a", pos) then
            local _s, e, name = html:find("^<(%a[%w:%-]*)", pos)
            name = name:lower()
            local attrs
            attrs, pos = readAttrs(html, e + 1)
            if skip then
                if name == skip.tag and not VOID[name] then
                    skip.depth = skip.depth + 1
                elseif select_field and name == "option" then
                    if select_field.value == nil or attrs.selected then
                        select_field.value = attrs.value or ""
                    end
                end
            elseif name == "script" or name == "style" then
                local _cs, ce = lower:find("</" .. name .. "[^>]*>", pos)
                pos = (ce or len) + 1
            elseif name == "title" or name == "textarea" then
                local cs, ce = lower:find("</" .. name .. "[^>]*>", pos)
                if name == "title" then
                    if not page.title then
                        local t = trim(Html.decode(html:sub(pos, (cs or len + 1) - 1)):gsub("%s+", " "))
                        if t ~= "" then page.title = t end
                    end
                elseif not hidden(attrs) then
                    addInput(attrs, "textarea")
                end
                pos = (ce or len) + 1
            elseif block_ads and not VOID[name] and Html.isAd(name, attrs) then
                page.ads = page.ads + 1
                skip = { tag = name, depth = 1 }
            elseif not VOID[name] and (hidden(attrs) or SKIP[name]) then
                if name == "select" and form and not hidden(attrs) then
                    select_field = addField(attrs, "hidden", nil)
                    if select_field then select_field.value = nil end
                elseif name == "button" and form and attrs.type ~= "button" and attrs.type ~= "reset" then
                    form.submit = form.submit or trim(attrs.value or attrs["aria-label"] or "")
                end
                skip = { tag = name, depth = 1 }
            elseif name == "a" then
                closeLink()
                local url = attrs.href and Html.unwrap(Html.resolve(page.base, attrs.href))
                if url and block_ads then
                    if Html.isAdUrl(url) or Html.isAd("div", attrs) then
                        page.ads = page.ads + 1
                        skip = { tag = "a", depth = 1 }
                        url = nil
                    else
                        url = Html.untrack(url)
                    end
                end
                if url then
                    link = { url = url, buf = {}, label = attrs["aria-label"] or attrs.title }
                end
            elseif name == "img" then
                local shown = false
                if show_images and not nav and not hidden(attrs) then
                    local src = imageSource(attrs)
                    local url = src and Html.resolve(page.base, src)
                    local small, w, h = smallImage(attrs)
                    if url and not small and not seen_images[url] and not url:find("%.svg$") and not url:find("%.svg%?")
                            and not (block_ads and (Html.isAdUrl(url) or Html.isAd("img", attrs))) then
                        seen_images[url] = true
                        flush()
                        local list = out()
                        list[#list + 1] = {
                            kind = "image", url = url, alt = trim((attrs.alt or ""):gsub("%s+", " ")),
                            w = w, h = h, link = link and link.url or nil,
                        }
                        if link then link.pictured = true end
                        shown = true
                    end
                end
                if link and not shown then
                    link.has_picture = true
                    if attrs.alt and trim(attrs.alt) ~= "" then link.label = attrs.alt end
                end
            elseif name == "br" then
                if cur.len > 0 then
                    cur.buf[#cur.buf + 1] = "\n"
                    cur.ends_space = true
                end
            elseif name == "base" then
                local b = attrs.href and Html.resolve(page.base, attrs.href)
                if b then page.base = b end
            elseif name == "td" or name == "th" then
                if cur.len > 0 and not cur.ends_space then
                    cur.buf[#cur.buf + 1] = "  "
                    cur.ends_space = true
                end
            elseif name == "input" then
                local t = (attrs.type or "text"):lower()
                if hidden(attrs) then t = "hidden" end
                if not form then
                    -- an input outside any form can't be sent
                elseif t == "password" or t == "file" then
                    form.blocked = true
                elseif t == "hidden" then
                    addField(attrs, "hidden")
                elseif t == "checkbox" or t == "radio" then
                    if attrs.checked then addField(attrs, "hidden", attrs.value or "on") end
                elseif t == "submit" or t == "image" then
                    if not form.submit then
                        form.submit = trim(attrs.value or attrs.alt or "")
                        if attrs.name and attrs.name ~= "" and t == "submit" then
                            addField(attrs, "hidden")
                        end
                    end
                elseif TEXT_INPUT[t] then
                    addInput(attrs, t)
                end
            elseif name == "form" then
                closeForm()
                flush()
                local action = Html.resolve(page.base, attrs.action or "") or page.base
                if action then
                    form = {
                        action = action,
                        method = (attrs.method or "get"):lower() == "post" and "post" or "get",
                        fields = {},
                    }
                    forms[#forms + 1] = form
                end
            elseif BLOCK[name] then
                local flushed = flush()
                if nav then
                    if name == nav.tag then nav.depth = nav.depth + 1 end
                elseif name == "nav" or attrs.role == "navigation" or hasClass(attrs, MENU_CLASS) then
                    nav = { tag = name, depth = 1 }
                end
                if name == "main" or attrs.role == "main" then
                    if not seen_main and not nav then
                        seen_main = true
                        for _i, b in ipairs(blocks) do menu[#menu + 1] = b end
                        page.blocks = {}
                        blocks = page.blocks
                    end
                end
                if name:match("^h%d$") then
                    kind, level = "heading", tonumber(name:sub(2))
                elseif name == "li" then
                    kind = "item"
                    local list = lists[#lists]
                    if list and list.ordered then
                        list.n = list.n + 1
                        prefix = list.n .. ". "
                    else
                        prefix = "• "
                    end
                elseif name == "pre" then
                    kind = "pre"
                    pre_depth = pre_depth + 1
                elseif name == "dd" then
                    kind, prefix = "item", "   "
                elseif flushed or kind == "heading" or kind == "pre" then
                    kind = "text"
                end
                if name == "ul" or name == "ol" then
                    lists[#lists + 1] = { ordered = name == "ol", n = (tonumber(attrs.start) or 1) - 1 }
                end
            end
        else
            if not skip then text("<") end
            pos = pos + 1
        end
    end
    closeLink()
    closeForm()
    flush()

    -- Forms that ask for a password can't be sent safely from here: leave them out.
    local function clean(list)
        local kept = {}
        for _i, b in ipairs(list) do
            if not (b.form and b.form.blocked) then kept[#kept + 1] = b end
        end
        return kept
    end
    page.blocks, page.menu = clean(page.blocks), clean(page.menu)
    if #page.blocks == 0 and #page.menu > 0 then
        page.blocks, page.menu = page.menu, {}
    end
    return page
end

-- ----------------------------------------------------------------------------
-- Pages built by a script
--
-- Scripts can't be run here. But a page that builds itself with one often carries its
-- text along for search engines, as data: this digs it out.

-- The value of the first "key": "..." in a piece of JSON, unescaped.
local function jsonString(html, key)
    local _s, e = html:find('"' .. key .. '"%s*:%s*"')
    if not e then return nil end
    local out, i, len = {}, e + 1, #html
    while i <= len do
        local j = html:find('[\\"]', i)
        if not j then return nil end
        if j > i then out[#out + 1] = html:sub(i, j - 1) end
        if html:sub(j, j) == '"' then break end
        local c = html:sub(j + 1, j + 1)
        i = j + 2
        if c == "n" or c == "r" then
            out[#out + 1] = "\n"
        elseif c == "t" then
            out[#out + 1] = " "
        elseif c == "u" then
            local n = tonumber(html:sub(i, i + 3), 16)
            i = i + 4
            if n and n >= 0xD800 and n <= 0xDBFF and html:sub(i, i + 1) == "\\u" then
                local low = tonumber(html:sub(i + 2, i + 5), 16)
                if low and low >= 0xDC00 and low <= 0xDFFF then
                    n = 0x10000 + (n - 0xD800) * 0x400 + (low - 0xDC00)
                    i = i + 6
                end
            end
            if n and not (n >= 0xD800 and n <= 0xDFFF) then out[#out + 1] = utf8char(n) end
        else
            out[#out + 1] = c
        end
    end
    return table.concat(out)
end

-- Text that may hold tags and entities, as plain text.
local function plain(s)
    s = s:gsub("<br%s*/?>", "\n"):gsub("</p>", "\n"):gsub("<[^>]+>", "")
    return trim(Html.decode(s):gsub("\194\160", " "):gsub("[ \t]+", " "))
end

--- The text a script-built page carries with it: { title = , blocks = } or nil.
function Html.rescue(html)
    local meta = {}
    local lower = html:lower()
    local pos = 1
    while true do
        local s, e = lower:find("<meta%s", pos)
        if not s then break end
        local attrs
        attrs, pos = readAttrs(html, e)
        local name = (attrs.property or attrs.name or ""):lower()
        if name ~= "" and attrs.content and meta[name] == nil then meta[name] = attrs.content end
    end
    local title = jsonString(html, "headline") or meta["og:title"] or meta["twitter:title"]
    local body = jsonString(html, "articleBody")
    local summary = jsonString(html, "description") or meta["og:description"] or meta["description"]
    local blocks = {}
    if title and plain(title) ~= "" then
        title = plain(title)
        blocks[#blocks + 1] = { kind = "heading", level = 1, text = title, links = {} }
    else
        title = nil
    end
    local text = body and plain(body) or ""
    if text == "" and summary then text = plain(summary) end
    for para in (text .. "\n"):gmatch("(.-)\n") do
        para = trim(para)
        if para ~= "" then blocks[#blocks + 1] = { kind = "text", text = para, links = {} } end
    end
    if text == "" then return nil end
    return { title = title, blocks = blocks }
end

--- How much text a list of blocks holds, in bytes.
function Html.textSize(list)
    local n = 0
    for _i, b in ipairs(list) do
        if b.text then n = n + #b.text end
    end
    return n
end

--- A page that is plain text: one block per paragraph.
function Html.parseText(body)
    local page = { blocks = {}, menu = {} }
    body = body:gsub("\r\n?", "\n")
    for para in (body .. "\n\n"):gmatch("(.-)\n[ \t]*\n") do
        para = para:gsub("^\n+", ""):gsub("%s+$", "")
        if para ~= "" then
            page.blocks[#page.blocks + 1] = { kind = "pre", text = para, links = {} }
        end
    end
    return page
end

--- How many links a list of blocks holds.
function Html.countLinks(list)
    local n = 0
    for _i, b in ipairs(list) do
        if b.links then n = n + #b.links end
    end
    return n
end

-- ----------------------------------------------------------------------------
-- Fitting long text on a screen

--- Cut `text` into pieces of at most `budget` bytes: at the end of a line or a
-- sentence when there is one, else at a space, never inside a character.
function Html.split(text, budget)
    local pieces = {}
    budget = math.max(40, budget)
    while #text > budget do
        local head = text:sub(1, budget)
        local floor_at = math.floor(budget * 0.4)
        local cut
        for i = #head, floor_at, -1 do
            if head:byte(i) == 10 then cut = i break end
        end
        if not cut then
            for i = #head - 1, floor_at, -1 do
                local c = head:byte(i)
                if (c == 46 or c == 33 or c == 63) and head:byte(i + 1) == 32 then cut = i + 1 break end
            end
        end
        if not cut then
            for i = #head, floor_at, -1 do
                if head:byte(i) == 32 then cut = i break end
            end
        end
        if not cut then
            cut = budget
            -- Step back to the start of a UTF-8 character.
            while cut > 1 and text:byte(cut + 1) and text:byte(cut + 1) >= 0x80 and text:byte(cut + 1) < 0xC0 do
                cut = cut - 1
            end
        end
        local piece = text:sub(1, cut):gsub("%s+$", "")
        if piece ~= "" then pieces[#pieces + 1] = piece end
        text = text:sub(cut + 1):gsub("^[ \n]+", "")
    end
    text = text:gsub("%s+$", "")
    if text ~= "" then pieces[#pieces + 1] = text end
    return pieces
end

--- A block as the pieces that fit a screen: the same block when it is short. Each
-- link goes with the piece its words are in.
function Html.fit(block, budget)
    if not block.text or #block.text <= budget then return { block } end
    local pieces = Html.split(block.text, budget)
    if #pieces <= 1 then return { block } end
    local out = {}
    for i, piece in ipairs(pieces) do
        out[i] = { kind = block.kind, level = block.level, text = piece, links = {}, part = i > 1 }
    end
    for _i, l in ipairs(block.links or {}) do
        local home = out[#out]
        for _j, b in ipairs(out) do
            if b.text:find(l.text, 1, true) then home = b break end
        end
        home.links[#home.links + 1] = l
    end
    return out
end

return Html
