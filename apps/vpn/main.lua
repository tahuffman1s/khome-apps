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

local function get_tunnel_status(ctx)
    local iface = ctx.setting("iface") or "wg0"
    local cmd = string.format(
        "/bin/sh %s status %s %s %s %s",
        shell_quote(script_path(ctx)),
        shell_quote(wg_binary_path(ctx)),
        shell_quote(private_conf_path()),
        shell_quote(private_dir()),
        shell_quote(iface)
    )
    local ok, out = run_privileged(cmd)
    if ok and out == "UP" then
        return true
    end
    return false
end

local function set_tunnel_state(ctx, enable)
    local iface = ctx.setting("iface") or "wg0"
    local action = enable and "up" or "down"
    local cmd = string.format(
        "/bin/sh %s %s %s %s %s %s",
        shell_quote(script_path(ctx)),
        shell_quote(action),
        shell_quote(wg_binary_path(ctx)),
        shell_quote(private_conf_path()),
        shell_quote(private_dir()),
        shell_quote(iface)
    )
    return run_privileged(cmd)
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

function M.open(ctx)
    local Kit = ctx.Kit
    local parser = ctx.require("config_parser")

    local function render()
        local active = get_tunnel_status(ctx)
        local raw_conf = ctx.setting("wg_config") or ""
        local summary = parser.parse_summary(raw_conf)
        local iface = ctx.setting("iface") or "wg0"

        local page = Kit.Page:new({
            title = ctx.app.name or "VPN",
            onBack = function()
                Kit.pop()
            end,
        })

        page:add(Kit.sectionHeader("Tunnel"))

        page:add(Kit.toggleRow({
            title = "WireGuard Tunnel (" .. iface .. ")",
            subtitle = active and "Connected" or "Disconnected",
            value = active,
            onToggle = function(next_val)
                if next_val then
                    local valid, err = parser.validate(raw_conf)
                    if not valid then
                        Kit.error(
                            "Invalid or missing WireGuard configuration: " .. tostring(err),
                            "Paste a valid WireGuard configuration under Configuration before enabling the tunnel."
                        )
                        render()
                        return
                    end
                    local ok_write, write_err = write_private_conf(raw_conf)
                    if not ok_write then
                        Kit.error(
                            "Could not write private configuration: " .. tostring(write_err),
                            "Verify private storage permissions and root access."
                        )
                        render()
                        return
                    end
                end

                local busy = Kit.busy(next_val and "Starting WireGuard..." or "Stopping WireGuard...")
                local ok, out = set_tunnel_state(ctx, next_val)
                if busy and busy.close then busy:close() end

                if not ok then
                    Kit.error(
                        "Failed to " .. (next_val and "start" or "stop") .. " WireGuard: " .. tostring(out),
                        "Check endpoint reachability, TUN support, and /mnt/secure/su or root privileges."
                    )
                else
                    ctx.saveSetting("tunnel_enabled", next_val)
                    Kit.message(next_val and "VPN connected" or "VPN disconnected")
                end
                render()
            end,
        }))

        page:add(Kit.sectionHeader("Configuration"))

        page:add(Kit.textRow({
            title = "WireGuard Config (.conf)",
            subtitle = summary.has_public_key and ("Endpoint: " .. (summary.endpoint ~= "" and summary.endpoint or "set")) or "Not configured",
            value = raw_conf,
            multiline = true,
            placeholder = "[Interface]\nPrivateKey = ...\nAddress = 10.66.0.2/32\nDNS = 1.1.1.1\n\n[Peer]\nPublicKey = ...\nEndpoint = vpn.example.com:51820\nAllowedIPs = 0.0.0.0/0",
            onSave = function(new_val)
                local text = new_val or ""
                if text ~= "" then
                    local ok_val, val_err = parser.validate(text)
                    if not ok_val then
                        Kit.error(
                            "Configuration check failed: " .. tostring(val_err),
                            "Include both PrivateKey in [Interface] and PublicKey in [Peer]."
                        )
                        return
                    end
                end
                ctx.saveSetting("wg_config", text)
                if text ~= "" then
                    local ok_w, w_err = write_private_conf(text)
                    if not ok_w then
                        Kit.error(
                            "Saved in settings, but failed writing private config: " .. tostring(w_err),
                            "Ensure private folder is writable before bringing up the tunnel."
                        )
                        return
                    end
                end
                Kit.message("Configuration saved to private storage")
                render()
            end,
        }))

        page:add(Kit.textRow({
            title = "Interface Name",
            subtitle = "Default: wg0",
            value = iface,
            onSave = function(new_iface)
                local cleaned = (new_iface or ""):match("^%s*(.-)%s*$")
                if cleaned == "" or not cleaned:match("^[%w_-]+$") then
                    Kit.error("Invalid interface name", "Use letters, numbers, hyphens, or underscores (e.g. wg0).")
                    return
                end
                ctx.saveSetting("iface", cleaned)
                Kit.message("Interface set to " .. cleaned)
                render()
            end,
        }))

        page:add(Kit.sectionHeader("Diagnostics & Storage"))

        page:add(Kit.row({
            title = "Private Storage Path",
            subtitle = private_conf_path() .. " (never on FAT USB)",
        }))

        page:add(Kit.row({
            title = "Reset Saved Config",
            subtitle = "Disconnects tunnel and removes private config file",
            onPress = function()
                Kit.confirm(
                    "Remove VPN configuration and disconnect?",
                    function()
                        set_tunnel_state(ctx, false)
                        ctx.saveSetting("wg_config", "")
                        ctx.saveSetting("tunnel_enabled", false)
                        run_privileged("rm -f " .. shell_quote(private_conf_path()))
                        Kit.message("VPN configuration cleared")
                        render()
                    end
                )
            end,
        }))

        Kit.push(page)
    end

    render()
end

return M
