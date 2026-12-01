--[[
Device status: everything khome knows about the device, on one page that can be
refreshed. An example of a khome app: it uses khome's UI kit (ctx.Kit) and the khome
plugin's own modules, which every app may require.
--]]

local _ = require("gettext")

local App = {}

local function sections()
    local ok, System = pcall(require, "khome_system")
    if not ok then return nil end
    return System.about()
end

function App.open(ctx)
    local Kit = ctx.Kit
    local page
    page = Kit.Page:new{
        title = ctx.app.name,
        rows = function()
            local rows = {}
            local list = sections()
            if not list then
                table.insert(rows, Kit.textRow(_("khome's device details aren't available here.")))
                return rows
            end
            for _i, section in ipairs(list) do
                table.insert(rows, Kit.sectionHeader(section.title))
                for _j, row in ipairs(section.rows) do
                    table.insert(rows, Kit.row{ title = row[1], value = tostring(row[2]) })
                end
            end
            table.insert(rows, Kit.row{
                title = _("Look again"),
                subtitle = _("Reads everything again."),
                chevron = true,
                on_tap = function() page:update() end,
            })
            return rows
        end,
    }
    Kit.push(page)
end

return App
