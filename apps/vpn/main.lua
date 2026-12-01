local M = {}

local function shell_quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function is_pocketbook()
    if os.getenv("PB_MODEL") or os.getenv("POCKETBOOK") then
        return true
    end
    local f = io.open("/proc/device-tree/model", "r") or io.open("/sys/devices/system/cpu/cpu0/uevent", "r")
    if f then
        local txt = f:read("*a") or ""
        f:close()
        if txt:lower():match("pocketbook") or txt:lower():match("pb970") then
            return true
        end
    end
    -- Fallback check: /mnt/secure/khome exists on rooted PocketBook
    local d = io.open("/mnt/secure/khome", "r")
    if d then
        d:close()
        return true
    end
    return false
end

local function has_pb_su()
    local f = io.open("/mnt/secure/su", "r")
    if f then
        f:close()
        return true
    end
    return false
end

local function private_dir()
    if is_pocketbook() then
        return "/mnt/secure/khome"
    end
    return "/var/local/khome"
end

local function run_privileged(cmd_str)
    local full_cmd
    if is_pocketbook() then
        if not has_pb_su() then
            return false, "Root helper /mnt/secure/su not found"
        end
        full_cmd = "/mnt/secure/su /bin/sh -c " .. shell_quote(cmd_str)
    else
        full_cmd = "/bin/sh -c " .. shell_quote(cmd_str)
    end

    local p = io.popen(full_cmd .. " 2>&1")
    if not p then
        return false, "Failed to spawn shell command"
    end
    local out = p:read("*a") or ""
    local ok, _, code = p:close()
    if ok == true or code == 0 then
        return true, out:match("^%s*(.-)%s*$")
    end
    return false, out:match("^%s*(.-)%s*$")
end

local function privileged_cmd(cmd_str)
    if is_pocketbook() then
        if not has_pb_su() then
            return nil, "Root helper /mnt/secure/su not found"
        end
        return "/mnt/secure/su /bin/sh -c " .. shell_quote(cmd_str)
    end
    return "/bin/sh -c " .. shell_quote(cmd_str)
end

-- Run a slow command in the background and call on_done(ok, output) when it ends, or
-- after timeout_s. khome stays responsive meanwhile, and the result doesn't depend on
-- the pipe closing (wireguard-go keeps running after the script exits).
local function run_privileged_async(cmd_str, timeout_s, on_done)
    local full_cmd, err = privileged_cmd(cmd_str)
    if not full_cmd then
        on_done(false, err)
        return
    end
    local UIManager = require("ui/uimanager")
    local ok_c, C = pcall(require, "khome_common")
    if not (ok_c and C and C.runQuiet) then
        local ok, out = run_privileged(cmd_str)
        on_done(ok, out)
        return
    end
    local finished = false
    local function finish(ok, out)
        if finished then return end
        finished = true
        on_done(ok, out)
    end
    C.runQuiet(full_cmd, function(code, output)
        finish(code == 0, (output or ""):match("^%s*(.-)%s*$"))
    end)
    UIManager:scheduleIn(timeout_s, function()
        finish(false, "It took longer than " .. timeout_s .. " seconds.")
    end)
end

local function wg_binary_path(ctx)
    return ctx.dir .. "/bin/wireguard-go-arm"
end

local function script_path(ctx)
    return ctx.dir .. "/scripts/wg-ctl.sh"
end

local function private_conf_path()
    return private_dir() .. "/vpn/wg0.conf"
end

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

local function write_private_conf(content)
    local priv = private_dir()
    local conf = private_conf_path()
    local cmd = string.format(
        "mkdir -p %s %s && printf '%%s\\n' %s > %s && chmod 0700 %s && chmod 0600 %s",
        shell_quote(priv),
        shell_quote(priv .. "/vpn"),
        shell_quote(content),
        shell_quote(conf),
        shell_quote(priv .. "/vpn"),
        shell_quote(conf)
    )
    return run_privileged(cmd)
end

local function killswitch_on(ctx)
    return ctx.setting("killswitch") ~= false
end

local function tunnel_cmd(ctx, action)
    local iface = ctx.setting("iface") or "wg0"
    return string.format(
        "/bin/sh %s %s %s %s %s %s %s",
        shell_quote(script_path(ctx)),
        shell_quote(action),
        shell_quote(wg_binary_path(ctx)),
        shell_quote(private_conf_path()),
        shell_quote(private_dir()),
        shell_quote(iface),
        killswitch_on(ctx) and "1" or "0"
    )
end

-- "UP", "RECONNECTING" (the watchdog is restarting it) or "DOWN".
local function get_tunnel_status(ctx)
    local ok, out = run_privileged(tunnel_cmd(ctx, "status"))
    if ok and (out == "UP" or out == "RECONNECTING") then
        return out
    end
    return "DOWN"
end

local function set_tunnel_state(ctx, enable, on_done)
    run_privileged_async(tunnel_cmd(ctx, enable and "up" or "down"), enable and 90 or 30, on_done)
end

local function trace_path(ctx)
    return private_dir() .. "/vpn_state/" .. (ctx.setting("iface") or "wg0") .. ".trace"
end

local function log_path(ctx)
    return private_dir() .. "/vpn_state/" .. (ctx.setting("iface") or "wg0") .. ".log"
end

function M.available(ctx)
    for _, name in ipairs({ "wireguard-go-arm", "wgconf-arm" }) do
        local bin = io.open(ctx.dir .. "/bin/" .. name, "r")
        if not bin then
            return false
        end
        bin:close()
    end

    if is_pocketbook() and not has_pb_su() then
        return false
    end
    return true
end

local function storage_dir()
    local ok, Device = pcall(require, "device")
    if ok and Device and Device.home_dir then
        return Device.home_dir
    end
    if is_pocketbook() then
        return "/mnt/ext1"
    end
    return "/mnt/us"
end

function M.open(ctx)
    local _ = require("gettext")
    local UIManager = require("ui/uimanager")
    local Kit = ctx.Kit
    local parser = ctx.require("config_parser")

    local page
    local state = get_tunnel_status(ctx)
    local active = state ~= "DOWN"

    local function iface()
        return ctx.setting("iface") or "wg0"
    end

    local function refresh()
        state = get_tunnel_status(ctx)
        active = state ~= "DOWN"
        if page then page:update() end
    end

    local function set_killswitch(on)
        ctx.saveSetting("killswitch", on)
        if not active then
            refresh()
            return
        end
        run_privileged_async(tunnel_cmd(ctx, "ks"), 20, function(ok, out)
            if not ok then
                Kit.error(_("The kill switch could not be changed: ") .. tostring(out), _("Turn the VPN off and on again."))
            end
            refresh()
        end)
    end

    -- Parse `wg-ctl.sh check` and say in plain words whether traffic is protected.
    local function check_vpn()
        local busy = Kit.busy(_("Checking the VPN…"))
        run_privileged_async(tunnel_cmd(ctx, "check"), 30, function(ok, out)
            if busy and busy.close then busy:close() end
            local r = {}
            for k, v in tostring(out or ""):gmatch("([%w_]+)=([^\n]*)") do r[k] = v end
            if not r.state then
                Kit.error(_("The check did not run: ") .. tostring(out), _("Tap Show log for the details."))
                return
            end
            local age = tonumber(r.handshake_age or "")
            local lines = {}
            local problems = {}
            local function add(line) table.insert(lines, line) end

            if r.state == "UP" then
                add(_("Tunnel: running"))
            elseif r.state == "RECONNECTING" then
                add(_("Tunnel: down, reconnecting"))
                table.insert(problems, _("the tunnel is down"))
            else
                add(_("Tunnel: off"))
            end
            if r.state ~= "DOWN" then
                if age and age >= 0 then
                    add(string.format(_("Last contact with the VPN server: %d seconds ago"), age))
                    if age > 180 then table.insert(problems, _("no contact with the VPN server for over 3 minutes")) end
                elseif r.state == "UP" then
                    add(_("Last contact with the VPN server: never"))
                    table.insert(problems, _("the VPN server has not answered"))
                end
                if r.rx_bytes then
                    add(string.format(_("Through the VPN: %s KB received, %s KB sent"),
                        math.floor((tonumber(r.rx_bytes) or 0) / 1024), math.floor((tonumber(r.tx_bytes) or 0) / 1024)))
                end
                if r.tunnel_routes == "yes" then
                    add(_("Internet traffic: sent through the VPN"))
                elseif r.state == "UP" then
                    add(_("Internet traffic: not all of it goes through the VPN"))
                end
            end
            add(r.killswitch == "on" and _("Kill switch: on (internet is blocked if the VPN drops)")
                or _("Kill switch: off"))
            add(_("DNS servers: ") .. (r.dns ~= "" and r.dns or _("none")))
            add(_("DNS seen from the internet as: ") .. (r.dns_seen_as or _("unknown")))

            local verdict
            if r.state == "DOWN" then
                verdict = _("The VPN is off: traffic goes out directly, as usual.")
            elseif #problems == 0 and r.tunnel_routes == "yes" then
                verdict = _("Protected: internet traffic goes through the VPN.")
            elseif r.killswitch == "on" then
                verdict = _("Not connected, but the kill switch is blocking the internet: nothing leaks (") ..
                    table.concat(problems, "; ") .. ")."
            else
                verdict = _("Not protected: ") .. table.concat(problems, "; ") .. "."
            end
            local text = verdict .. "\n\n" .. table.concat(lines, "\n")
            local ok_c, C = pcall(require, "khome_common")
            if ok_c and C and C.showText then
                C.showText(_("VPN check"), text)
            else
                Kit.message(text)
            end
            refresh()
        end)
    end

    local function set_tunnel(enable)
        local raw_conf = ctx.setting("wg_config") or ""
        if enable then
            local valid, err = parser.validate(raw_conf)
            if not valid then
                Kit.error(
                    _("There is no usable WireGuard configuration") .. " (" .. tostring(err) .. ").",
                    _("Tap Import configuration and pick your .conf file.")
                )
                refresh()
                return
            end
            local ok_write, write_err = write_private_conf(raw_conf)
            if not ok_write then
                Kit.error(
                    _("The configuration could not be written to private storage: ") .. tostring(write_err),
                    _("Check that khome has root access.")
                )
                refresh()
                return
            end
        end

        local busy = Kit.busy(enable and _("Starting the VPN…") or _("Stopping the VPN…"))
        set_tunnel_state(ctx, enable, function(ok, out)
            if busy and busy.close then busy:close() end
            if not ok then
                if enable then
                    -- Don't leave half a tunnel behind (routes, DNS) after a failure or timeout.
                    set_tunnel_state(ctx, false, function() refresh() end)
                end
                Kit.error(
                    (enable and _("The VPN did not start: ") or _("The VPN did not stop: ")) .. tostring(out),
                    _("Tap Show log for the details, and check Wi-Fi and the server address.")
                )
            else
                ctx.saveSetting("tunnel_enabled", enable)
            end
            refresh()
        end)
    end

    local function show_log()
        local text = ""
        local ok, out = run_privileged(
            "echo '--- steps ---'; cat " .. shell_quote(trace_path(ctx)) .. " 2>/dev/null; " ..
            "echo; echo '--- wireguard-go ---'; tail -n 40 " .. shell_quote(log_path(ctx)) .. " 2>/dev/null"
        )
        text = out or ""
        if text == "" then text = _("Nothing logged yet.") end
        local ok_c, C = pcall(require, "khome_common")
        if ok_c and C and C.showText then
            C.showText(_("VPN log"), text)
        else
            Kit.message(text)
        end
    end

    local function import_from(path)
        local data = read_file(path)
        if not data or data == "" then
            Kit.error(_("That file could not be read."), _("Pick a WireGuard .conf file."))
            return
        end
        local valid, err = parser.validate(data)
        if not valid then
            Kit.error(
                _("That file is not a usable WireGuard configuration") .. " (" .. tostring(err) .. ").",
                _("Pick the .conf file your VPN provider or server gave you.")
            )
            return
        end
        ctx.saveSetting("wg_config", data)
        local ok_w, w_err = write_private_conf(data)
        if not ok_w then
            Kit.error(
                _("The configuration was saved, but not to private storage: ") .. tostring(w_err),
                _("Check that khome has root access.")
            )
        end
        refresh()
        Kit.confirm{
            text = _("Configuration imported. The file holds your private key: delete the copy on the device's storage?"),
            ok_text = _("Delete"),
            cancel_text = _("Keep"),
            on_ok = function()
                os.remove(path)
            end,
        }
    end

    local function pick_config()
        local PathChooser = require("ui/widget/pathchooser")
        UIManager:show(PathChooser:new{
            select_directory = false,
            select_file = true,
            path = storage_dir(),
            file_filter = function(name)
                return name:lower():match("%.conf$") ~= nil
            end,
            onConfirm = function(path)
                import_from(path)
            end,
        })
    end

    page = Kit.Page:new{
        title = ctx.app.name or "VPN",
        rows = function()
            local raw_conf = ctx.setting("wg_config") or ""
            local summary = parser.parse_summary(raw_conf)
            local configured = summary.has_private_key and summary.has_public_key
            local rows = {}

            table.insert(rows, Kit.sectionHeader(_("Tunnel")))
            table.insert(rows, Kit.toggleRow{
                title = _("VPN"),
                subtitle = (state == "UP" and _("Connected"))
                    or (state == "RECONNECTING" and (killswitch_on(ctx)
                        and _("Connection lost: reconnecting. Internet is blocked until it is back.")
                        or _("Connection lost: reconnecting. Traffic is NOT protected meanwhile.")))
                    or _("Not connected"),
                checked_func = function() return active end,
                on_change = function(checked)
                    set_tunnel(checked)
                end,
            })

            table.insert(rows, Kit.toggleRow{
                title = _("Kill switch"),
                subtitle = _("Block the internet if the VPN drops, so nothing goes out unprotected. The local network stays reachable."),
                checked_func = function() return killswitch_on(ctx) end,
                on_change = function(checked)
                    set_killswitch(checked)
                end,
            })
            table.insert(rows, Kit.row{
                title = _("Check VPN"),
                subtitle = _("Shows whether internet traffic really goes through the VPN."),
                chevron = true,
                on_tap = check_vpn,
            })

            table.insert(rows, Kit.sectionHeader(_("Configuration")))
            table.insert(rows, Kit.row{
                title = _("Import configuration"),
                subtitle = _("Pick a WireGuard .conf file on the device's storage."),
                chevron = true,
                on_tap = pick_config,
            })
            if configured then
                table.insert(rows, Kit.row{ title = _("Server"), value = summary.endpoint ~= "" and summary.endpoint or _("Not set") })
                table.insert(rows, Kit.row{ title = _("Address"), value = summary.interface_address ~= "" and summary.interface_address or _("Not set") })
                table.insert(rows, Kit.row{ title = _("DNS"), value = summary.dns ~= "" and summary.dns or _("Unchanged") })
            else
                table.insert(rows, Kit.textRow(_("No configuration yet. Copy your .conf file to the device's storage, then import it."), { role = "small" }))
            end
            table.insert(rows, Kit.row{
                title = _("Interface name"),
                value = iface(),
                chevron = true,
                on_tap = function()
                    Kit.input{
                        title = _("Interface name"),
                        subtitle = _("Letters, numbers, - and _. Usually wg0."),
                        text = iface(),
                        on_done = function(text)
                            local cleaned = (text or ""):match("^%s*(.-)%s*$")
                            if cleaned == "" or not cleaned:match("^[%w_-]+$") or #cleaned > 15 then
                                Kit.error(_("That interface name can't be used."), _("Use up to 15 letters, numbers, - or _, such as wg0."))
                                return
                            end
                            if active then
                                Kit.error(_("The VPN is on."), _("Turn it off before changing the interface name."))
                                return
                            end
                            ctx.saveSetting("iface", cleaned)
                            refresh()
                        end,
                    }
                end,
            })

            table.insert(rows, Kit.sectionHeader(_("Problems")))
            table.insert(rows, Kit.row{
                title = _("Show log"),
                subtitle = _("What happened the last time the VPN started."),
                chevron = true,
                on_tap = show_log,
            })

            if configured then
                table.insert(rows, Kit.row{
                    title = _("Remove configuration"),
                    subtitle = _("Turns the VPN off and deletes the saved configuration."),
                    on_tap = function()
                        Kit.confirm{
                            text = _("Turn the VPN off and delete its configuration?"),
                            ok_text = _("Remove"),
                            on_ok = function()
                                set_tunnel_state(ctx, false, function()
                                    ctx.saveSetting("wg_config", "")
                                    ctx.saveSetting("tunnel_enabled", false)
                                    run_privileged("rm -f " .. shell_quote(private_conf_path()))
                                    refresh()
                                end)
                            end,
                        }
                    end,
                })
            end
            return rows
        end,
    }
    Kit.push(page)
end

return M
