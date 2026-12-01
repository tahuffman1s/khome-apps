--[[
What the Files app does to the disk, with nothing about the screen in it, so it can be
tested anywhere LuaFileSystem is.

    local Ops = ctx.require("fileops")
    Ops.list(dir, { hidden = false, sort = "name" })  -- { { name, path, kind, size, modified }, ... } or nil, err
    Ops.copy(from, into_dir)       -- copies a file or a whole folder; returns the new path or nil, err
    Ops.move(from, into_dir)       -- moves (renames, or copies then deletes across disks)
    Ops.rename(path, new_name)     -- returns the new path or nil, err
    Ops.remove(path)               -- deletes a file or a whole folder
    Ops.mkdir(dir, name)           -- returns the new path or nil, err
    Ops.count(path)                -- files, folders and bytes in a folder (or one file)

Names that already exist are never overwritten: a copy becomes "name (2).ext".
Errors are short codes ("exists", "bad_name", "inside_itself", "missing", "failed")
that the screen turns into sentences.
--]]

local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then lfs = require("lfs") end

local Ops = {}

Ops.CHUNK = 256 * 1024

local function mode(path)
    return lfs.attributes(path, "mode")
end

local function exists(path)
    return lfs.symlinkattributes(path, "mode") ~= nil
end

function Ops.join(dir, name)
    if dir:sub(-1) == "/" then return dir .. name end
    return dir .. "/" .. name
end

function Ops.parent(path)
    local p = path:gsub("/+$", ""):match("^(.*)/[^/]*$")
    if p == nil or p == "" then return "/" end
    return p
end

function Ops.basename(path)
    return (path:gsub("/+$", ""):match("([^/]*)$"))
end

--- Is `path` the folder `dir` or somewhere inside it?
function Ops.isInside(path, dir)
    dir = dir:gsub("/+$", "")
    path = path:gsub("/+$", "")
    return path == dir or path:sub(1, #dir + 1) == dir .. "/"
end

--- A name a person may give a file or folder.
function Ops.validName(name)
    if type(name) ~= "string" then return false end
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" or name == "." or name == ".." then return false end
    if name:find("[/%z]") then return false end
    if #name > 255 then return false end
    return true, name
end

--- "book.epub" -> "book", ".epub"; "folder" -> "folder", ""; ".profile" -> ".profile", "".
function Ops.splitExt(name, is_dir)
    if is_dir then return name, "" end
    local stem, ext = name:match("^(.+)(%.[^.]+)$")
    if not stem then return name, "" end
    return stem, ext
end

--- A name in `dir` that is free: `name`, else "stem (2).ext", "stem (3).ext", ...
function Ops.freeName(dir, name, is_dir)
    if not exists(Ops.join(dir, name)) then return name end
    local stem, ext = Ops.splitExt(name, is_dir)
    stem = stem:gsub(" %(%d+%)$", "")
    for n = 2, 9999 do
        local candidate = string.format("%s (%d)%s", stem, n, ext)
        if not exists(Ops.join(dir, candidate)) then return candidate end
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- Looking

local function lower(s) return s:lower() end

local SORTS = {
    name = function(a, b)
        local la, lb = lower(a.name), lower(b.name)
        if la ~= lb then return la < lb end
        return a.name < b.name
    end,
    date = function(a, b)
        if a.modified ~= b.modified then return (a.modified or 0) > (b.modified or 0) end
        return lower(a.name) < lower(b.name)
    end,
    size = function(a, b)
        if a.size ~= b.size then return (a.size or 0) > (b.size or 0) end
        return lower(a.name) < lower(b.name)
    end,
}
Ops.SORTS = { "name", "date", "size" }

--- What is in a folder: folders first, then files, each sorted.
function Ops.list(dir, opts)
    opts = opts or {}
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return nil, "missing" end
    local folders, files = {}, {}
    for name in iter, state do
        if name ~= "." and name ~= ".." and (opts.hidden or name:sub(1, 1) ~= ".") then
            local path = Ops.join(dir, name)
            local attr = lfs.attributes(path)
            if attr then
                local entry = { name = name, path = path, modified = attr.modification }
                if attr.mode == "directory" then
                    entry.kind = "folder"
                    table.insert(folders, entry)
                elseif attr.mode == "file" then
                    entry.kind = "file"
                    entry.size = attr.size
                    table.insert(files, entry)
                end
            end
        end
    end
    local by = SORTS[opts.sort] or SORTS.name
    -- Folders have no size of their own: sort them by name when sorting by size.
    table.sort(folders, opts.sort == "size" and SORTS.name or by)
    table.sort(files, by)
    for _i, f in ipairs(files) do table.insert(folders, f) end
    return folders
end

--- How much is in `path`: { files =, folders =, bytes = } (a file counts as one).
function Ops.count(path, acc)
    acc = acc or { files = 0, folders = 0, bytes = 0 }
    local attr = lfs.symlinkattributes(path)
    if not attr then return acc end
    if attr.mode == "directory" then
        local ok, iter, state = pcall(lfs.dir, path)
        if ok then
            for name in iter, state do
                if name ~= "." and name ~= ".." then
                    local child = Ops.join(path, name)
                    if lfs.symlinkattributes(child, "mode") == "directory" then
                        acc.folders = acc.folders + 1
                    end
                    Ops.count(child, acc)
                end
            end
        end
    else
        acc.files = acc.files + 1
        acc.bytes = acc.bytes + (attr.size or 0)
    end
    return acc
end

-- ----------------------------------------------------------------------------
-- Changing

local function copyFile(from, to)
    local src = io.open(from, "rb")
    if not src then return nil, "failed" end
    local dst = io.open(to, "wb")
    if not dst then src:close() return nil, "failed" end
    while true do
        local chunk = src:read(Ops.CHUNK)
        if not chunk then break end
        if not dst:write(chunk) then
            src:close() dst:close() os.remove(to)
            return nil, "failed"
        end
    end
    src:close()
    local closed = dst:close()
    if not closed then os.remove(to) return nil, "failed" end
    local mtime = lfs.attributes(from, "modification")
    if mtime then pcall(lfs.touch, to, mtime, mtime) end
    return to
end

local function copyTree(from, to)
    local m = lfs.symlinkattributes(from, "mode")
    if m == "directory" then
        if not lfs.mkdir(to) then return nil, "failed" end
        for name in lfs.dir(from) do
            if name ~= "." and name ~= ".." then
                local ok, err = copyTree(Ops.join(from, name), Ops.join(to, name))
                if not ok then return nil, err end
            end
        end
        return to
    elseif m == "file" then
        return copyFile(from, to)
    end
    -- Links and devices are left behind: they aren't files a reader puts on a Kindle.
    return to
end

--- Delete a file, or a folder and everything in it.
function Ops.remove(path)
    local m = lfs.symlinkattributes(path, "mode")
    if not m then return nil, "missing" end
    if m == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                local ok, err = Ops.remove(Ops.join(path, name))
                if not ok then return nil, err end
            end
        end
        if not lfs.rmdir(path) then return nil, "failed" end
        return true
    end
    if not os.remove(path) then return nil, "failed" end
    return true
end

--- Copy a file or folder into `into_dir`. Returns the new path.
function Ops.copy(from, into_dir)
    if not exists(from) then return nil, "missing" end
    if mode(into_dir) ~= "directory" then return nil, "missing" end
    local is_dir = mode(from) == "directory"
    if is_dir and Ops.isInside(into_dir, from) then return nil, "inside_itself" end
    local name = Ops.freeName(into_dir, Ops.basename(from), is_dir)
    if not name then return nil, "exists" end
    local to = Ops.join(into_dir, name)
    local ok, err = copyTree(from, to)
    if not ok then
        Ops.remove(to) -- leave nothing half-copied behind
        return nil, err
    end
    return to
end

--- Move a file or folder into `into_dir`. Returns the new path.
function Ops.move(from, into_dir)
    if not exists(from) then return nil, "missing" end
    if mode(into_dir) ~= "directory" then return nil, "missing" end
    local is_dir = mode(from) == "directory"
    if is_dir and Ops.isInside(into_dir, from) then return nil, "inside_itself" end
    if Ops.parent(from) == into_dir:gsub("/+$", "") then return from end -- already there
    local name = Ops.freeName(into_dir, Ops.basename(from), is_dir)
    if not name then return nil, "exists" end
    local to = Ops.join(into_dir, name)
    if os.rename(from, to) then return to end
    -- Another disk (a PocketBook's SD card): copy, then delete the original.
    local copied, err = Ops.copy(from, into_dir)
    if not copied then return nil, err end
    local removed = Ops.remove(from)
    if not removed then return copied, "partly" end
    return copied
end

function Ops.rename(path, new_name)
    local ok, name = Ops.validName(new_name)
    if not ok then return nil, "bad_name" end
    if not exists(path) then return nil, "missing" end
    if name == Ops.basename(path) then return path end
    local to = Ops.join(Ops.parent(path), name)
    -- Only a change of capitals may "exist" already (on a FAT disk it is the same file).
    if exists(to) and to:lower() ~= path:lower() then return nil, "exists" end
    if not os.rename(path, to) then return nil, "failed" end
    return to
end

function Ops.mkdir(dir, name)
    local ok, clean = Ops.validName(name)
    if not ok then return nil, "bad_name" end
    local path = Ops.join(dir, clean)
    if exists(path) then return nil, "exists" end
    if not lfs.mkdir(path) then return nil, "failed" end
    return path
end

-- ----------------------------------------------------------------------------
-- Words

--- 1536 -> "1.5 KB"
function Ops.sizeText(bytes)
    bytes = bytes or 0
    if bytes < 1024 then return string.format("%d B", bytes) end
    local units = { "KB", "MB", "GB", "TB" }
    local n = bytes
    for _i, u in ipairs(units) do
        n = n / 1024
        if n < 1024 or u == "TB" then
            if n >= 100 then return string.format("%d %s", math.floor(n + 0.5), u) end
            return (string.format("%.1f %s", n, u):gsub("%.0 ", " "))
        end
    end
end

return Ops
