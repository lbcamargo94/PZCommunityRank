-- ============================================================
--  RankStorage.lua - Leitura e escrita dos arquivos do mod
--
--  B42.23+: usa getModStorage(), a API nova do jogo. Os arquivos
--  ficam em Zomboid/mod_storage/pzcommunityrank/ (a mesma pasta
--  que o getFileWriter antigo ja usava por baixo no 42.23, e que
--  o Companion v2.8.0+ le).
--
--  B42.20 a 42.22: getModStorage nao existe; cai para
--  getFileWriter/getFileReader, que gravam em Zomboid/Lua/.
--
--  Este arquivo nao depende de RankLog (RankLog depende dele).
-- ============================================================

RankStorage = {}

local MOD_ID = "PZCommunityRank"

-- nil = ainda nao tentou; false = API indisponivel nesta versao.
local storage = nil

local function modStorage()
    if storage then return storage end
    if storage == false then return nil end
    if type(getModStorage) ~= "function" then
        storage = false
        return nil
    end
    local ok, s = pcall(getModStorage, MOD_ID)
    if ok and s then
        storage = s
        return s
    end
    -- Falha pontual: tenta de novo na proxima chamada.
    return nil
end

-- Retorna um writer (com :write e :close) ou nil.
-- append=true acumula no fim do arquivo; false sobrescreve.
-- Cria as pastas intermediarias (ex.: pz_rank/) se faltarem.
function RankStorage.writer(path, append)
    local s = modStorage()
    if s then
        local ok, w = pcall(function()
            if append then return s:appender(path) end
            return s:writer(path)
        end)
        if ok and w then return w end
    end
    local ok, w = pcall(getFileWriter, path, true, append and true or false)
    if ok then return w end
    return nil
end

-- Retorna um reader (com :readLine e :close) ou nil se o arquivo
-- nao existir. No 42.23 tambem acha arquivos antigos em Zomboid/Lua/.
function RankStorage.reader(path)
    local s = modStorage()
    if s then
        local ok, r = pcall(function() return s:reader(path) end)
        if ok then return r end
    end
    local ok, r = pcall(getFileReader, path, true)
    if ok then return r end
    return nil
end

-- true quando a API nova (getModStorage) esta em uso.
function RankStorage.usingModStorage()
    return modStorage() ~= nil
end
