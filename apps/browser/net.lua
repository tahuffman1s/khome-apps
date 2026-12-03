--[[
Fetching for the browser: one page (or file) at a time, following redirects itself so
the final address is known, checking HTTPS certificates against KOReader's list, and
giving up after a while or past a size instead of hanging.

    local r, why, detail = Net.fetch(url, { body = "a=b" })      -- a page, in memory
    local r = Net.fetch(url, { raw = true, max = 1000000 })      -- a picture: any bytes, soon or not at all
        r = { url = final address, code = 200, headers = {}, body = "...", cut = true if it was too long }
        when r is nil, why is one of:
            "binary"     a file, not a page (detail: its final address)
            "status"     the server said no (detail: the status code)
            "name", "secure", "slow", "refused", "redirects", "failed"
    local ok, why = Net.download(url, path)                       -- a file, to storage
--]]

local Net = {
    CA_FILE = "data/ca-bundle.crt",
    MAX_PAGE = 3 * 1024 * 1024,
    MAX_FILE = 300 * 1024 * 1024,
    MAX_REDIRECTS = 6,
    USER_AGENT = "Mozilla/5.0 (Linux; e-reader; text only) khome-browser/1.0",
    resolve = nil, -- function(base, ref): set by the app (html.lua's)
}

local REDIRECT = { [301] = true, [302] = true, [303] = true, [307] = true, [308] = true }

local function reason(err)
    err = tostring(err or ""):lower()
    if err:find("certificate") or err:find("handshake") or err:find("ssl") or err:find("tls") then
        return "secure"
    elseif err:find("host not found") or err:find("name or service") or err:find("no address")
            or err:find("temporary failure") or err:find("not known") then
        return "name"
    elseif err:find("timeout") or err:find("wantread") or err:find("wantwrite") then
        return "slow"
    elseif err:find("refused") or err:find("unreachable") or err:find("closed") or err:find("reset") then
        return "refused"
    end
    return "failed"
end

-- One request, no redirects. Returns code, headers, or nil, error text.
local function request(url, method, body, sink, quick)
    local socketutil = require("socketutil")
    local ltn12 = require("ltn12")
    local lfs = require("libs/libkoreader-lfs")
    local headers = {
        ["User-Agent"] = Net.USER_AGENT,
        ["Accept"] = "text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.5",
        ["Accept-Language"] = "en",
        ["Accept-Encoding"] = "identity",
    }
    local req = { url = url, method = method, headers = headers, sink = sink, redirect = false }
    if body then
        headers["Content-Type"] = "application/x-www-form-urlencoded"
        headers["Content-Length"] = tostring(#body)
        req.source = ltn12.source.string(body)
    end
    local http
    if url:match("^https:") then
        http = require("ssl.https")
        req.redirect = nil -- LuaSec never follows them, and minds being told
        req.verify = "peer"
        if lfs.attributes(Net.CA_FILE, "mode") == "file" then
            req.cafile = Net.CA_FILE
        else
            req.capath = "/etc/ssl/certs"
        end
    else
        http = require("socket.http")
    end
    if quick then socketutil:set_timeout(5, 15) else socketutil:set_timeout(10, 30) end
    local ok, r, code, resp_headers = pcall(http.request, req)
    socketutil:reset_timeout()
    if not ok then return nil, r end
    if not r then return nil, code end
    return tonumber(code), resp_headers or {}
end

-- Follows redirects. `make_sink` is called for each try and returns the sink and a
-- function telling why the sink stopped the transfer (or nil).
local function follow(url, method, body, make_sink, quick)
    for _i = 1, Net.MAX_REDIRECTS do
        local sink, stopped = make_sink()
        local code, headers = request(url, method, body, sink, quick)
        local why = stopped()
        if why then return nil, why, url end
        if not code then return nil, reason(headers), url end
        if REDIRECT[code] and headers.location then
            local to = Net.resolve(url, headers.location)
            if not to then return nil, "failed", url end
            if code ~= 307 and code ~= 308 then method, body = "GET", nil end
            url = to
        else
            return code, headers, url
        end
    end
    return nil, "redirects", url
end

-- Does the start of a download look like something other than text?
local function looksBinary(head)
    if head:find("%z") then return true end
    return head:match("^%%PDF") or head:match("^PK\003\004") or head:match("^\137PNG")
        or head:match("^\255\216\255") or head:match("^GIF8") or head:match("^\031\139")
end

function Net.fetch(url, opts)
    opts = opts or {}
    local chunks, size, cut
    local started
    local limit = opts.max or Net.MAX_PAGE
    local function make_sink()
        chunks, size, cut = {}, 0, false
        local why
        local sniffed = false
        return function(chunk)
            if not chunk then return 1 end
            started = started or os.time()
            if not sniffed and chunk ~= "" and not opts.raw then
                sniffed = true
                if looksBinary(chunk:sub(1, 1024)) then
                    why = "binary"
                    return nil, "binary"
                end
            end
            if os.time() - started > (opts.raw and 15 or 45) then
                -- Keep what arrived: most of a page beats none of it.
                cut = true
                return nil, "cut"
            end
            if size + #chunk > limit then
                chunk = chunk:sub(1, limit - size)
                chunks[#chunks + 1] = chunk
                size = size + #chunk
                cut = true
                return nil, "cut"
            end
            chunks[#chunks + 1] = chunk
            size = size + #chunk
            return 1
        end, function() return why end
    end
    local method = opts.body and "POST" or "GET"
    local code, headers, final = follow(url, method, opts.body, make_sink, opts.raw)
    if not code then
        if cut and size > 0 and not opts.raw then
            return { url = final, code = 200, headers = {}, body = table.concat(chunks), cut = true }
        end
        return nil, headers, final
    end
    local kind = (headers["content-type"] or ""):lower()
    -- A server's own "not found" page is rarely worth reading: say it khome's way.
    if code >= 400 then return nil, "status", code end
    if opts.raw then
        -- A picture: whole or not at all.
        if cut or size == 0 then return nil, "failed", final end
        return { url = final, code = code, headers = headers, body = table.concat(chunks) }
    end
    if kind ~= "" and not (kind:find("text/", 1, true) or kind:find("html", 1, true) or kind:find("xml", 1, true)
            or kind:find("json", 1, true)) then
        return nil, "binary", final
    end
    local enc = (headers["content-encoding"] or ""):lower()
    if enc ~= "" and enc ~= "identity" then return nil, "failed", final end
    return { url = final, code = code, headers = headers, body = table.concat(chunks), cut = cut }
end

function Net.download(url, path)
    local file, size, why
    local function make_sink()
        if file then file:close() end
        file = io.open(path, "wb")
        size, why = 0, nil
        return function(chunk)
            if not chunk then return 1 end
            if not file then
                why = "storage"
                return nil, why
            end
            size = size + #chunk
            if size > Net.MAX_FILE then
                why = "big"
                return nil, why
            end
            if not file:write(chunk) then
                why = "storage"
                return nil, why
            end
            return 1
        end, function() return why end
    end
    local code, headers = follow(url, "GET", nil, make_sink)
    if file then file:close() end
    if code and code >= 200 and code < 300 and size > 0 then return true, size end
    os.remove(path)
    if code then return nil, "status", code end
    return nil, headers
end

return Net
