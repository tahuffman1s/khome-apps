--[[
Files: look through the device's storage, open what can be read, and copy, move,
rename or delete files and folders.

Each folder is a page; Back goes up. Tap a folder to open it, tap a file for what can
be done with it; hold either for the same choices. Copy and Move put the thing "in
hand": a bar at the bottom says so until it is put down with "Put it here" in another
folder, or let go with Cancel.

Books keep KOReader's notes, progress and collections when moved or renamed (their
.sdr folders move with them), and the folders khome itself lives in can't be deleted,
moved or renamed.
--]]

local Device = require("device")
local IconWidget = require("ui/widget/iconwidget")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local T = require("ffi/util").template
local _ = require("gettext")

local App = {}

-- ----------------------------------------------------------------------------
-- Where things are

local function isDir(path)
    return path and lfs.attributes(path, "mode") == "directory"
end

-- The storage the reader puts books on: /mnt/us on a Kindle, /mnt/ext1 on a PocketBook.
local function storageRoot()
    local home = Device.home_dir
    if Device:isEmulator() then
        local ok, Books = pcall(require, "khomeui_books")
        local lib = ok and Books.libraryDir() or nil
        if lib then return lib end
    end
    if isDir(home) then return (home:gsub("(.)/+$", "%1")) end
    return lfs.currentdir()
end

-- Folders khome and KOReader need: never deleted, moved or renamed from here.
local function protectedFolders(root, Ops)
    local list = {}
    local function add(p)
        if type(p) == "string" and p ~= "" then table.insert(list, (p:gsub("/+$", ""))) end
    end
    add(lfs.currentdir()) -- KOReader's own folder
    local ok, DataStorage = pcall(require, "datastorage")
    if ok then add(DataStorage:getDataDir()) end
    local okc, Common = pcall(require, "khome_common")
    if okc and type(Common) == "table" and Common.P then add(Common.P.khome_dir) end
    add(Ops.join(root, "system"))
    add(Ops.join(root, "khome"))
    if Device:isKindle() then add(Ops.join(root, "extensions")) end
    if Device:isPocketBook() then add(Ops.join(root, "applications")) end
    return list
end

-- ----------------------------------------------------------------------------
-- Keeping KOReader's records of books in step with the disk

local function quietly(f, ...)
    local ok, err = pcall(f, ...)
    if not ok then logger.warn("files: bookkeeping failed:", err) end
end

local Records = {}

local function deps()
    local ok1, DocSettings = pcall(require, "docsettings")
    local ok2, ReadHistory = pcall(require, "readhistory")
    local ok3, ReadCollection = pcall(require, "readcollection")
    return ok1 and DocSettings or nil, ok2 and ReadHistory or nil, ok3 and ReadCollection or nil
end

function Records.moved(from, to, is_dir)
    local DocSettings, ReadHistory, ReadCollection = deps()
    if is_dir then
        if ReadHistory then quietly(ReadHistory.updateItemsByPath, ReadHistory, from, to) end
        if ReadCollection then quietly(ReadCollection.updateItemsByPath, ReadCollection, from, to) end
    else
        if DocSettings then quietly(DocSettings.updateLocation, from, to) end
        if ReadHistory then quietly(ReadHistory.updateItem, ReadHistory, from, to) end
        if ReadCollection then quietly(ReadCollection.updateItem, ReadCollection, from, to) end
    end
end

function Records.copied(from, to, is_dir)
    if is_dir then return end -- the .sdr folders inside came along
    local DocSettings = deps()
    if DocSettings then quietly(DocSettings.updateLocation, from, to, true) end
end

function Records.deleted(path, is_dir)
    local DocSettings, ReadHistory, ReadCollection = deps()
    if is_dir then
        if ReadHistory then quietly(ReadHistory.folderDeleted, ReadHistory, path) end
        if ReadCollection then quietly(ReadCollection.removeItemsByPath, ReadCollection, path) end
    else
        local okb, BookList = pcall(require, "ui/widget/booklist")
        if okb and BookList.resetBookInfoCache then quietly(BookList.resetBookInfoCache, path) end
        if DocSettings then quietly(DocSettings.updateLocation, path) end
        if ReadHistory then quietly(ReadHistory.fileDeleted, ReadHistory, path) end
        if ReadCollection then quietly(ReadCollection.removeItem, ReadCollection, path) end
    end
end

-- ----------------------------------------------------------------------------
-- The app

function App.open(ctx)
    local Kit = ctx.Kit
    local Ops = ctx.require("fileops")
    local root = storageRoot()
    local protected = protectedFolders(root, Ops)
    local device_name = Kit.deviceText(_("Kindle"))

    local state = {
        held = nil, -- { path =, is_dir =, mode = "copy" | "move" }
    }

    local function sortMode() return ctx.setting("sort") or "name" end
    local function showHidden() return ctx.setting("hidden") == true end

    local function isProtected(path)
        for _i, p in ipairs(protected) do
            -- The folder itself or anything holding it.
            if Ops.isInside(p, path) then return true end
        end
        return false
    end

    local function refuseProtected()
        Kit.error(_("khome needs this folder to work."), _("Leave it where it is."))
    end

    -- "Kindle › documents › Books"
    local function placeText(path)
        if path == root then return device_name end
        local rel = path:sub(#root + 2)
        return device_name .. " › " .. rel:gsub("/", " › ")
    end

    local function errorFor(code)
        if code == "exists" then
            Kit.error(_("Something with that name is already here."), _("Choose another name."))
        elseif code == "bad_name" then
            Kit.error(_("That name can't be used."), _("Use a name without a slash (/)."))
        elseif code == "inside_itself" then
            Kit.error(_("A folder can't go inside itself."), _("Choose a folder outside it."))
        elseif code == "missing" then
            Kit.error(_("It is no longer there."), _("Go back and look again."))
        elseif code == "partly" then
            Kit.error(_("It was copied, but the original couldn't be deleted."), _("Delete the original yourself."))
        else
            Kit.error(_("That didn't work."), _("Check there is free space and try again."))
        end
    end

    local function icon(kind)
        local size = math.floor(Kit.touch_size() * 0.5)
        return IconWidget:new{
            file = ctx.dir .. "/" .. (kind == "folder" and "folder.svg" or "file.svg"),
            width = size, height = size, alpha = false,
        }
    end

    local function dateText(t)
        if not t then return "" end
        return os.date("%d %b %Y", t)
    end

    local function canOpen(path)
        local ok, DocumentRegistry = pcall(require, "document/documentregistry")
        return ok and DocumentRegistry:hasProvider(path) and true or false
    end

    local function openFile(path)
        if lfs.attributes(path, "mode") ~= "file" then return errorFor("missing") end
        if ctx.shell and ctx.shell.openBook then
            ctx.shell:openBook(path)
        else
            require("apps/reader/readerui"):showReader(path)
        end
    end

    local openFolder -- defined below

    -- ------------------------------------------------------------------------
    -- Doing things

    local function hold(entry, mode)
        if mode == "move" and isProtected(entry.path) then return refuseProtected() end
        state.held = { path = entry.path, is_dir = entry.kind == "folder", mode = mode, name = entry.name }
        local top = Kit.topPage()
        if top then top:update() end
    end

    local function putDown(page, dir)
        local held = state.held
        if not held then return end
        local busy = Kit.busy(held.mode == "move" and _("Moving…") or _("Copying…"))
        local to, err
        if held.mode == "move" then
            to, err = Ops.move(held.path, dir)
        else
            to, err = Ops.copy(held.path, dir)
        end
        busy:close()
        if to and to ~= held.path then
            if held.mode == "move" then
                Records.moved(held.path, to, held.is_dir)
            else
                Records.copied(held.path, to, held.is_dir)
            end
        end
        if not to or err then
            errorFor(err)
            if not to then return end
        end
        state.held = nil
        page:update()
    end

    local function rename(page, entry)
        if isProtected(entry.path) then return refuseProtected() end
        Kit.input{
            title = entry.kind == "folder" and _("Rename folder") or _("Rename file"),
            text = entry.name,
            ok_text = _("Rename"),
            on_done = function(text)
                local to, err = Ops.rename(entry.path, text)
                if not to then return errorFor(err) end
                if to ~= entry.path then
                    Records.moved(entry.path, to, entry.kind == "folder")
                    if state.held and Ops.isInside(state.held.path, entry.path) then
                        state.held.path = to .. state.held.path:sub(#entry.path + 1)
                        state.held.name = Ops.basename(state.held.path)
                    end
                end
                page:update()
            end,
        }
    end

    local function delete(page, entry)
        if isProtected(entry.path) then return refuseProtected() end
        local is_dir = entry.kind == "folder"
        local text
        if is_dir then
            local c = Ops.count(entry.path)
            local n = c.files + c.folders
            if n == 0 then
                text = T(_("Delete the empty folder “%1”?"), entry.name)
            elseif n == 1 then
                text = T(_("Delete the folder “%1” and the 1 thing in it? This can't be undone."), entry.name)
            else
                text = T(_("Delete the folder “%1” and the %2 things in it? This can't be undone."), entry.name, n)
            end
        else
            text = T(_("Delete “%1”? This can't be undone."), entry.name)
        end
        Kit.confirm{
            text = text,
            ok_text = _("Delete"),
            on_ok = function()
                local busy = is_dir and Kit.busy(_("Deleting…")) or nil
                local ok, err = Ops.remove(entry.path)
                if busy then busy:close() end
                if not ok then errorFor(err) end
                Records.deleted(entry.path, is_dir)
                if state.held and Ops.isInside(state.held.path, entry.path) then state.held = nil end
                page:update()
            end,
        }
    end

    local function details(entry)
        local lines = { entry.name }
        if entry.kind == "folder" then
            local c = Ops.count(entry.path)
            table.insert(lines, T(_("Folder: %1 files, %2 folders, %3"), c.files, c.folders, Ops.sizeText(c.bytes)))
        else
            table.insert(lines, T(_("Size: %1"), Ops.sizeText(entry.size)))
        end
        table.insert(lines, T(_("Changed: %1"), dateText(entry.modified)))
        table.insert(lines, T(_("In: %1"), placeText(Ops.parent(entry.path))))
        Kit.message(table.concat(lines, "\n"))
    end

    local function actions(page, entry)
        local is_dir = entry.kind == "folder"
        local items = {}
        if is_dir then
            table.insert(items, { text = _("Open"), primary = true, on_tap = function() openFolder(entry.path) end })
        elseif canOpen(entry.path) then
            table.insert(items, { text = _("Open"), primary = true, on_tap = function() openFile(entry.path) end })
        end
        table.insert(items, { text = _("Copy"), on_tap = function() hold(entry, "copy") end })
        table.insert(items, { text = _("Move"), on_tap = function() hold(entry, "move") end })
        table.insert(items, { text = _("Rename"), on_tap = function() rename(page, entry) end })
        table.insert(items, { text = _("Delete"), on_tap = function() delete(page, entry) end })
        table.insert(items, { text = _("Details"), on_tap = function() details(entry) end })
        Kit.sheet{ title = entry.name, close_text = _("Cancel"), items = items }
    end

    local function newFolder(page, dir)
        Kit.input{
            title = _("New folder"),
            hint = _("Name"),
            ok_text = _("Make folder"),
            on_done = function(text)
                local path, err = Ops.mkdir(dir, text)
                if not path then return errorFor(err) end
                page:update()
            end,
        }
    end

    local SORT_ITEMS = {
        { _("Name"), "name", _("A to Z, folders first.") },
        { _("Date changed"), "date", _("Newest first.") },
        { _("Size"), "size", _("Biggest first.") },
    }

    local function more(page, dir)
        Kit.sheet{
            title = page.title,
            close_text = _("Cancel"),
            items = {
                { text = _("New folder"), on_tap = function() newFolder(page, dir) end },
                { text = _("Sort by…"), on_tap = function()
                    Kit.choice{
                        title = _("Sort by"), items = SORT_ITEMS, value = sortMode(),
                        on_choose = function(v)
                            ctx.saveSetting("sort", v)
                            page:update()
                        end,
                    }
                end },
                { text = showHidden() and _("Hide hidden files") or _("Show hidden files"), on_tap = function()
                    ctx.saveSetting("hidden", not showHidden())
                    page:update()
                end },
            },
        }
    end

    -- ------------------------------------------------------------------------
    -- A folder's page

    local function visible(entry)
        if showHidden() then return true end
        -- KOReader's notes for a book: they travel with it, nobody needs to see them.
        return not (entry.kind == "folder" and entry.name:match("%.sdr$"))
    end

    local function heldBar(page, width, dir)
        local held = state.held
        if not held then return nil end
        local VerticalGroup = require("ui/widget/verticalgroup")
        local VerticalSpan = require("ui/widget/verticalspan")
        local pad = Kit.pad()
        local what = held.mode == "move" and T(_("Moving “%1”"), held.name) or T(_("Copying “%1”"), held.name)
        return VerticalGroup:new{
            align = "center",
            Kit.line(width),
            VerticalSpan:new{ width = math.floor(pad / 2) },
            Kit.text(what, "body", { width = width - 2 * pad, align = "center" }),
            Kit.text(_("Open the folder it should go in, then tap Put it here."), "small",
                { width = width - 2 * pad, align = "center", wrap = true, max_lines = 2 }),
            VerticalSpan:new{ width = math.floor(pad / 2) },
            Kit.buttonRow{
                width = width,
                { text = _("Cancel"), on_tap = function()
                    state.held = nil
                    page:update()
                end },
                { text = _("Put it here"), primary = true, on_tap = function() putDown(page, dir) end },
            },
        }
    end

    openFolder = function(dir)
        if not isDir(dir) then return errorFor("missing") end
        local page
        page = Kit.Page:new{
            title = dir == root and device_name or Ops.basename(dir),
            right = { text = _("More"), on_tap = function(p) more(p, dir) end },
            footer = function(p, width) return heldBar(p, width, dir) end,
            rows = function(p)
                local rows = {}
                local list = Ops.list(dir, { hidden = showHidden(), sort = sortMode() })
                if not list then
                    table.insert(rows, Kit.textRow(_("This folder can't be read. Go back and try another.")))
                    return rows
                end
                local shown = 0
                for _i, entry in ipairs(list) do
                    if visible(entry) then
                        shown = shown + 1
                        local subtitle
                        if entry.kind == "folder" then
                            subtitle = nil
                        else
                            subtitle = Ops.sizeText(entry.size) .. " · " .. dateText(entry.modified)
                        end
                        table.insert(rows, Kit.row{
                            title = entry.name,
                            subtitle = subtitle,
                            icon = icon(entry.kind),
                            chevron = entry.kind == "folder",
                            on_tap = function()
                                if entry.kind == "folder" then
                                    openFolder(entry.path)
                                else
                                    actions(p, entry)
                                end
                            end,
                            on_hold = function() actions(p, entry) end,
                        })
                    end
                end
                if shown == 0 then
                    table.insert(rows, Kit.textRow(_("This folder is empty.")))
                elseif dir == root then
                    table.insert(rows, Kit.textRow(_("Hold a folder to copy, move, rename or delete it.")))
                end
                return rows
            end,
        }
        Kit.push(page)
        return page
    end

    if not isDir(root) then
        return Kit.error(_("The storage can't be found."), _("Restart khome and try again."))
    end
    openFolder(root)
end

return App
