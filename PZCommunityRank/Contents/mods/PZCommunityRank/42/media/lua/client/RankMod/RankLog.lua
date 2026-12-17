-- ============================================================
--  RankLog.lua - Log proprio do mod (facilita diagnostico)
--
--  Grava em PZRank_log.txt (B42.23+: Zomboid/mod_storage/
--  pzcommunityrank/; antes: Zomboid/Lua/), alem do
--  console padrao (prefixo [PZRank]). Nao trava o mod se a
--  escrita em arquivo falhar - vira so um print no console.
-- ============================================================

require "RankMod/RankStorage"

RankLog = {}

local LOG_FILE = "PZRank_log.txt"

local function timestamp()
    local ok, str = pcall(function() return os.date("%Y-%m-%d %H:%M:%S") end)
    if ok and str then return str end
    local okTime, t = pcall(function() return os.time() end)
    return okTime and tostring(t) or "?"
end

local function writeLine(level, msg)
    local line = string.format("[%s] [%s] %s", timestamp(), level, tostring(msg))
    print("[PZRank] " .. line)

    local ok, writer = pcall(RankStorage.writer, LOG_FILE, true)
    if ok and writer then
        pcall(function()
            writer:write(line .. "\n")
            writer:close()
        end)
    end
end

function RankLog.info(msg)  writeLine("INFO", msg)  end
function RankLog.warn(msg)  writeLine("WARN", msg)  end
function RankLog.error(msg) writeLine("ERROR", msg) end
