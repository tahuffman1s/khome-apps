local M = {}

function M.parse_summary(content)
    local info = {
        interface_address = "",
        endpoint = "",
        allowed_ips = "",
        dns = "",
        has_private_key = false,
        has_public_key = false,
    }
    if not content or content == "" then
        return info
    end

    local section = ""
    for line in content:gmatch("[^\r\n]+") do
        local cleaned = line:gsub("#.*$", ""):match("^%s*(.-)%s*$")
        if cleaned ~= "" then
            if cleaned == "[Interface]" then
                section = "interface"
            elseif cleaned == "[Peer]" then
                section = "peer"
            else
                local k, v = cleaned:match("^([%w_]+)%s*=%s*(.+)$")
                if k and v then
                    v = v:match("^%s*(.-)%s*$")
                    if section == "interface" then
                        if k == "Address" then info.interface_address = v
                        elseif k == "DNS" then info.dns = v
                        elseif k == "PrivateKey" and v ~= "" then info.has_private_key = true
                        end
                    elseif section == "peer" then
                        if k == "Endpoint" then info.endpoint = v
                        elseif k == "AllowedIPs" then info.allowed_ips = v
                        elseif k == "PublicKey" and v ~= "" then info.has_public_key = true
                        end
                    end
                end
            end
        end
    end
    return info
end

function M.validate(content)
    local info = M.parse_summary(content)
    if not info.has_private_key then
        return false, "Missing PrivateKey under [Interface]"
    end
    if not info.has_public_key then
        return false, "Missing PublicKey under [Peer]"
    end
    return true, info
end

return M
