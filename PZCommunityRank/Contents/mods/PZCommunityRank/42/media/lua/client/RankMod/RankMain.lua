-- ============================================================
--  RankMain.lua - Ponto de entrada (B42.20+)
-- ============================================================

require "RankMod/RankLog"
require "RankMod/RankData"
require "RankMod/RankCode"
require "RankMod/RankUI"
require "RankMod/RankListUI"
require "RankMod/RankFile"
require "RankMod/RankSandbox"
require "RankMod/RankGameMode"
require "RankMod/RankSandboxExport"
require "RankMod/RankModCheck"
require "RankMod/RankModAutoFix"
require "RankMod/RankDeathCause"

RankMain = {}
RankMain.submitted = {}

-- Referência ao botão lateral — criado em OnGameStart, destruído em OnExitToMenu.
local _sidePanel = nil

-- True durante os primeiros ~120 ticks apos OnGameStart para ignorar
-- OnPlayerDeath disparado ao carregar um save com personagem ja morto.
local _isStartingUp = false

-- True quando a sessao atual e um jogo do desafio BRASILEIRAO.
-- Persiste durante toda a sessao para que checks periodicos possam
-- chamar verifyAndCorrect() em vez de apenas check().
local _isChallengeGame = false

-- True se foi detectada alteracao no preset completo durante o desafio.
-- Uma vez ativado, permanece true pelo resto da sessao mesmo apos correcao.
-- Persiste via ModData para saves carregados (PZCommunityRank_SandboxViolation).
local _sandboxViolationDetected = false

-- True se foi detectado uso de modo debug durante o desafio Brasileirao.
-- Persiste via ModData (PZCommunityRank_DebugViolation).
local _debugViolationDetected = false

-- Mod fora da Oficina da Steam (v2.33.0). A lista fica no ModData para sempre
-- (PZCommunityRank_LocalMods): tirar o mod depois nao limpa a run.
local _localModsChecked = false
local _localModsActive  = false

-- PZ Optimization instalado na pasta do jogo (v2.35.0): proibido no campeonato. A marca fica
-- no ModData para sempre (PZCommunityRank_Pzopt): desinstalar depois nao limpa a run.
local _pzoptActive = false

-- True se o preset do desafio foi alterado (sandbox), independente de debug.
-- Persiste via ModData (PZCommunityRank_PresetViolation, v2.31.0+). Separado da marca de
-- debug para que a anistia de debug concedida pelo moderador nunca cubra sandbox alterado.
local _presetViolationDetected = false

-- True se foi detectado uso de mod nao permitido durante o desafio Brasileirao.
-- Vale so para a sessao: mods nao desclassificam de forma permanente (regra do servidor),
-- a checagem e refeita a cada sessao.
local _modViolationDetected = false

-- Possivel sessao jogada sem o mod, detectada ao carregar o save (v2.31.0+).
-- {min = minutos de jogo sem o mod, at = tempo de jogo (min) no carregamento}.
-- Nao desclassifica: vai no codigo como aviso para revisao do moderador.
local _modGap = nil

-- Lista de violacoes de mod da sessao atual (ex: {"NAO_PERMITIDO:SomeMod","AUSENTE:Other"}).
-- Disponivel apenas na sessao em que a violacao foi detectada (nao persiste).
local _modViolationList = {}

-- Ultimo codigo gerado pelo silentUpdate - evita salvar arquivos sem mudanca de estado.
local _lastSilentCode = nil

-- Contador para disparo periodico (~5 min a 60fps).
local _periodicTick  = 0
local PERIODIC_TICKS = 18000

-- Contador de kills desde o ultimo silentUpdate por kills.
local _killsSinceSync = 0
local KILLS_PER_SYNC  = 5    -- dispara sync a cada 5 kills

-- Gap de horas in-game sem o mod ativo que gera aviso ao moderador.
-- A marca de "mod ativo" e gravada a cada 10 min de jogo (markModAlive), entao o save
-- carrega no maximo ~10 min de atraso; 1h cobre crashes sem falso positivo.
local GAP_HOURS_THRESHOLD = 1.0

-- Minutos de jogo sobrevividos (mesma unidade do tempo_min do codigo).
local function survivedMinutes(player)
    return math.floor((player:getHoursSurvived() or 0) * 60)
end

-- Registra no save que o mod estava ativo nesta hora de jogo. Base da deteccao de gap.
-- Chamado a cada 10 min de jogo: o autosave e o save ao sair sempre levam um valor recente.
-- (Antes era gravado so no silentUpdate, que pula quando nada mudou, e no OnPostSave,
-- que roda depois do save - o valor se perdia e gerava falso positivo.)
local function markModAlive(player)
    if not player then return end
    player:getModData()["PZCommunityRank_LastSyncHours"] = player:getHoursSurvived()
end

-- Caches in-memory para sets de IDs unicos: evita O(n) string:find() a cada evento.
-- Populados a partir do ModData ao fim do grace period. Resetados em onGameStart.
local _lootedBldCache     = {}  -- PZCommunityRank_LootedBldSet
local _sleepLocCache      = {}  -- PZCommunityRank_SleepLocSet
local _spiffoCache        = {}  -- PZCommunityRank_SpiffoSet
local _basementCache      = {}  -- PZCommunityRank_BasementSet
local _animalSpeciesCache = {}  -- PZCommunityRank_AnimalSpeciesSet
local _stationsCache      = {}  -- PZCommunityRank_StationsSet
local _heatKillCellsCache = {}  -- PZCommunityRank_HeatKillCells

-- Verifica todos os valores do preset completo. Se houver divergencias:
--   1. Ativa _sandboxViolationDetected (permanente na sessao).
--   2. Persiste PZCommunityRank_SandboxViolation no ModData do jogador.
--   3. Chama verifyAndCorrect() para corrigir os valores (impede vantagem continua).
-- Retorna true se o preset estava integro (sem violacoes detectadas).
local function checkAndDisqualify(player)
    local presetOk, violations = true, {}
    pcall(function()
        presetOk, violations = RankSandbox.verifyFullPreset()
    end)

    if not presetOk then
        _sandboxViolationDetected = true
        _presetViolationDetected  = true
        RankLog.warn(string.format(
            "DESCLASSIFICADO: %d alteracao(es) no preset do desafio detectada(s).", #violations))
        pcall(function()
            if player then
                local md = player:getModData()
                md["PZCommunityRank_SandboxViolation"] = true
                md["PZCommunityRank_PresetViolation"]  = true
            end
        end)
    end

    -- Corrige os valores independentemente da desclassificacao.
    pcall(function() RankSandbox.verifyAndCorrect() end)

    return presetOk
end

-- Retorna true se o save atual e um jogo do desafio Brasileirao.
-- Usa ModData (PZCommunityRank_IsChallenge) para distinguir de sessoes genéricas.
local function isBrasileiraoGame(player)
    if not player then return false end
    local ok, md = pcall(function() return player:getModData() end)
    return ok and md and md["PZCommunityRank_IsChallenge"] == true
end

-- Verifica se o modo debug esta ativo durante um jogo Brasileirao.
-- Se ativo: desclassifica o jogador (permanente na sessao + persistido no ModData).
-- Continua checando depois da primeira deteccao para registrar a ULTIMA hora de jogo em
-- que o debug foi visto (PZCommunityRank_DebugSeenMin). O servidor usa esse valor na
-- anistia: o moderador perdoa ate aquela hora, e um debug posterior desclassifica de novo.
local function checkDebugMode(player)
    local debugActive = false
    pcall(function()
        debugActive = getCore():getDebug() == true
    end)
    if not debugActive then return end

    pcall(function()
        if player then
            local md = player:getModData()
            md["PZCommunityRank_SandboxViolation"] = true
            md["PZCommunityRank_DebugViolation"]   = true
            md["PZCommunityRank_DebugSeenMin"]     = survivedMinutes(player)
            md["PZCommunityRank_DebugSeenEstimated"] = nil  -- hora real, nao mais estimada
        end
    end)

    if _debugViolationDetected then return end
    _debugViolationDetected   = true
    _sandboxViolationDetected = true
    RankLog.warn("DESCLASSIFICADO: modo debug ativo durante o desafio Brasileirao.")
end

-- Verifica mods ativos contra a whitelist gerada pelo Companion.
-- Se violacoes encontradas: marca _modViolationDetected (so na sessao, ver declaracao).
-- Retorna true se nenhuma violacao foi detectada (ou whitelist ausente).
local function checkModViolation(player)
    if _modViolationDetected then return false end

    local violations = nil
    pcall(function() violations = RankModCheck.check() end)

    if violations == nil then return true end  -- whitelist ausente, ignora
    if #violations == 0  then return true end  -- sem violacoes

    _modViolationDetected = true
    _modViolationList     = violations
    RankLog.warn(string.format("DESCLASSIFICADO: %d mod(s) nao permitido(s) detectado(s).", #violations))
    for _, v in ipairs(violations) do RankLog.warn("  -> " .. v) end
    return false
end

-- Procura mods fora da Oficina uma vez por sessao (os mods nao mudam com o jogo aberto) e
-- grava no save. Quem desclassifica e o servidor, ao receber "local_mods=" no codigo.
local function checkLocalMods(player)
    if _localModsChecked or not player then return end
    _localModsChecked = true

    local ids = RankModCheck.getLocalModIds()
    if #ids == 0 then return end
    _localModsActive = true

    local md = player:getModData()
    local merged, seen = {}, {}
    for old in tostring(md["PZCommunityRank_LocalMods"] or ""):gmatch("[^,]+") do
        seen[old] = true
        merged[#merged + 1] = old
    end
    for _, id in ipairs(ids) do
        local clean = id:gsub("[&|,=]", "")
        if not seen[clean] then
            seen[clean] = true
            merged[#merged + 1] = clean
        end
    end
    md["PZCommunityRank_LocalMods"] = table.concat(merged, ",")
    RankLog.warn("DESCLASSIFICADO: mod(s) fora da Oficina da Steam: " .. md["PZCommunityRank_LocalMods"])
end

-- Procura o PZ Optimization (RankModCheck.isPzoptInstalled) e grava no save, com a ultima hora
-- de jogo em que foi visto (base da anistia). Quem desclassifica e o servidor, ao receber
-- "pzopt=1" no codigo. Ele so muda com o jogo fechado, mas a checagem e barata: roda em todo
-- ponto de verificacao para a hora acompanhar a run.
local function checkPzopt(player)
    if not player then return end
    if not _pzoptActive then
        if not RankModCheck.isPzoptInstalled() then return end
        _pzoptActive = true
        RankLog.warn("DESCLASSIFICADO: PZ Optimization instalado na pasta do jogo (proibido no campeonato).")
    end
    local md = player:getModData()
    md["PZCommunityRank_Pzopt"]        = true
    md["PZCommunityRank_PzoptSeenMin"] = survivedMinutes(player)
end

-- Retorna a string de motivo de desclassificacao por mod, incluindo a lista de IDs.
-- Formato: "mods:NAO_PERMITIDO:id1,AUSENTE:id2" (maximo 10 entradas para nao inflar o codigo).
-- Retorna "mods" se a lista nao estiver disponivel (violacao restaurada via ModData).
local function buildModReason()
    if #_modViolationList == 0 then return "mods" end
    local cap = {}
    for i = 1, math.min(10, #_modViolationList) do
        cap[i] = _modViolationList[i]
    end
    return "mods:" .. table.concat(cap, ",")
end

-- Informacoes extras que vao no campo motivo do codigo, depois do motivo principal,
-- separadas por "&" (v2.31.0+; o servidor le a partir da v4.28.0):
--   "debug_min=<n>": ultima hora de jogo (min) em que o debug foi visto - base da anistia
--   "debug_est=1":   essa hora e estimada (marca de antes da v2.31.0, sem hora registrada)
--   "preset=1":      preset alterado alem do debug - a anistia de debug nao cobre
--   "gap=<n>@<at>":  possivel sessao sem o mod - aviso ao moderador, nao desclassifica
--   "local_mods=<ids>": mods fora da Oficina - o servidor desclassifica (v2.33.0)
--   "local_min=<n>":  ultima hora de jogo (min) com esses mods - base da anistia
--   "pzopt=1":        PZ Optimization instalado - o servidor desclassifica (v2.35.0)
--   "pzopt_min=<n>":  ultima hora de jogo (min) com ele - base da anistia
local function buildReasonExtra(player)
    local extra = {}
    if _debugViolationDetected then
        local seen = nil
        pcall(function() seen = player:getModData()["PZCommunityRank_DebugSeenMin"] end)
        if seen then extra[#extra + 1] = "debug_min=" .. math.floor(seen) end
        local estimated = false
        pcall(function() estimated = player:getModData()["PZCommunityRank_DebugSeenEstimated"] == true end)
        if estimated then extra[#extra + 1] = "debug_est=1" end
        if _presetViolationDetected then extra[#extra + 1] = "preset=1" end
    end
    if _modGap then
        extra[#extra + 1] = string.format("gap=%d@%d", _modGap.min, _modGap.at)
    end
    pcall(function()
        local md = player:getModData()
        local localMods = md["PZCommunityRank_LocalMods"]
        if not localMods or localMods == "" then return end
        if _localModsActive or not md["PZCommunityRank_LocalSeenMin"] then
            md["PZCommunityRank_LocalSeenMin"] = survivedMinutes(player)
        end
        extra[#extra + 1] = "local_mods=" .. localMods
        extra[#extra + 1] = "local_min=" .. math.floor(md["PZCommunityRank_LocalSeenMin"])
    end)
    pcall(function()
        local md = player:getModData()
        if not md["PZCommunityRank_Pzopt"] then return end
        if not md["PZCommunityRank_PzoptSeenMin"] then
            md["PZCommunityRank_PzoptSeenMin"] = survivedMinutes(player)
        end
        extra[#extra + 1] = "pzopt=1"
        extra[#extra + 1] = "pzopt_min=" .. math.floor(md["PZCommunityRank_PzoptSeenMin"])
    end)
    return table.concat(extra, "&")
end

-- Coleta dados, gera codigo, salva arquivo e abre a UI de resultado.
-- O Companion (app externo) faz o sync via arquivo - nenhuma rede aqui.
local function triggerRank(player, playerIndex, isDead, deathCause)
    playerIndex = playerIndex or 0

    if RankMain.submitted[playerIndex] then
        RankLog.info("triggerRank ignorado: ja submetido index=" .. playerIndex)
        return
    end
    RankMain.submitted[playerIndex] = true

    local entry = RankData.collect(player, isDead)
    if not entry then
        RankLog.error("Falha ao coletar dados.")
        RankMain.submitted[playerIndex] = false
        return
    end
    entry.death_cause = (deathCause and deathCause ~= "") and deathCause or ""

    -- Checa debug antes de qualquer outra validacao — garante captura mesmo que o
    -- tick periodico nao tenha disparado ainda (ex: morte nos primeiros 5 minutos).
    pcall(function() checkDebugMode(player) end)
    pcall(function() checkModViolation(player) end)
    pcall(function() checkLocalMods(player) end)
    pcall(function() checkPzopt(player) end)

    -- Valida sandbox: desclassificacao por preset alterado tem prioridade sobre check pontual.
    local sandboxOk = true
    if _sandboxViolationDetected then
        sandboxOk = false
        RankLog.warn("triggerRank: desclassificado por alteracao no preset - codigo marcado invalido.")
    else
        pcall(function() sandboxOk = (RankSandbox.check(false) == true) end)
        if not sandboxOk then
            RankLog.warn("triggerRank: sandbox invalido - codigo sera marcado como 'invalido'.")
        end
    end
    local anyViolation = not sandboxOk
    entry.sandbox_ok = not anyViolation
    if anyViolation then
        if _debugViolationDetected then
            entry.disqualification_reason = "debug"
        elseif _modViolationDetected then
            entry.disqualification_reason = buildModReason()
        else
            entry.disqualification_reason = "sandbox"
        end
    end
    pcall(function() entry.reason_extra = buildReasonExtra(player) end)

    local code = RankCode.generate(entry)
    if not RankCode.isValid(code) then
        RankLog.error("Codigo invalido apos geracao.")
        RankMain.submitted[playerIndex] = false
        return
    end

    -- Heatmap ANTES do rank: o Companion le o heatmap quando o arquivo de rank muda
    pcall(function() RankFile.saveHeatmap(player, entry.character_name) end)
    RankFile.save(entry, code)
    pcall(function() RankFile.saveStats(entry) end)
    pcall(function() RankFile.saveManifest(entry) end)
    -- Exporta sandbox em arquivo separado - independente do PZRX2
    pcall(function() RankSandboxExport.export(entry.character_name) end)
    -- RankSubmitUI.open sem pcall: se lançar, submitted[playerIndex] fica true
    -- e o jogador nunca mais consegue gerar rank neste run (estado travado).
    local uiOk, uiErr = pcall(function() RankSubmitUI.open(entry, code, playerIndex) end)
    if not uiOk then
        RankLog.error("RankSubmitUI.open falhou: " .. tostring(uiErr))
        RankMain.submitted[playerIndex] = false
    end
end

RankMain.triggerRank = triggerRank

-- Salva arquivo sem abrir UI - usada em saves periodicos e ao sair do mundo.
-- Deduplicacao via codigo: se o estado nao mudou, nao gera novo arquivo.
-- IMPORTANTE: chamada sempre dentro de pcall para nao desregistrar handlers de evento.
local function silentUpdate(player, playerIndex)
    playerIndex = playerIndex or 0
    if RankMain.submitted[playerIndex] then return end  -- jogador ja morreu neste run

    local entry = RankData.collect(player, false)
    if not entry then return end

    local sandboxOk = true
    if _sandboxViolationDetected then
        sandboxOk = false
    else
        pcall(function() sandboxOk = (RankSandbox.check(false) == true) end)
    end
    local anyViolation = not sandboxOk
    entry.sandbox_ok = not anyViolation
    if anyViolation then
        if _debugViolationDetected then
            entry.disqualification_reason = "debug"
        elseif _modViolationDetected then
            entry.disqualification_reason = buildModReason()
        else
            entry.disqualification_reason = "sandbox"
        end
    end
    pcall(function() entry.reason_extra = buildReasonExtra(player) end)

    local code = RankCode.generate(entry)
    if not RankCode.isValid(code) then return end

    -- Registra hora atual para detectar gap de jogo sem o mod na proxima sessao.
    -- Antes do dedup: estado inalterado ainda significa que o mod esta ativo.
    if _isChallengeGame then
        pcall(markModAlive, player)
    end

    if code == _lastSilentCode then
        RankLog.info("silentUpdate: estado inalterado, arquivo nao regravado")
        return
    end
    _lastSilentCode = code

    -- Heatmap ANTES do rank: o Companion le o heatmap quando o arquivo de rank muda
    pcall(function() RankFile.saveHeatmap(player, entry.character_name) end)
    RankFile.save(entry, code)
    pcall(function() RankFile.saveStats(entry) end)
    pcall(function() RankFile.saveManifest(entry) end)
    pcall(function() RankSandboxExport.export(entry.character_name) end)

    RankLog.info("silentUpdate: arquivo sincronizado - " .. (entry.character_name or "?"))
end

-- Wrapper seguro: garante que silentUpdate nao pode crashar o handler do evento.
local function safeSilentUpdate(player, playerIndex)
    local ok, err = pcall(silentUpdate, player, playerIndex)
    if not ok then
        RankLog.error("silentUpdate falhou (protegido): " .. tostring(err))
    end
end

local function isLocalPlayer(player)
    if not player then return false end
    -- Kahlua lanca RuntimeException ao chamar via ':' qualquer valor nao-funcao,
    -- mesmo dentro de pcall (a excecao e Java, nao Lua).
    -- Checar apenas ~= nil e insuficiente: campos Java booleanos (ex: false) passam
    -- no teste nil mas crasham ao ser chamados via ':'. type() == "function" garante
    -- que o campo e um metodo Java chamavel antes de qualquer invocacao.
    if type(player.isLocalPlayer) ~= "function" then return false end
    local ok, result = pcall(function() return player:isLocalPlayer() end)
    if ok and result == true  then return true  end
    if ok and result == false then return false end
    return not (isClient and isClient())
end

-- Forward declaration: recordHeatmapDeath é definida abaixo mas referenciada
-- aqui dentro de pcall(recordHeatmapDeath, player). Sem isso resolve nil em Lua.
local recordHeatmapDeath

-- -- Evento: morte do jogador --------------------------------
local function onPlayerDeath(player, playerIndex)
    if not player then return end
    playerIndex = playerIndex or 0
    if not isLocalPlayer(player) then return end

    -- Ignora disparos durante o carregamento de saves com personagem morto
    if _isStartingUp then
        RankLog.info("OnPlayerDeath ignorado: save carregado com personagem ja morto.")
        return
    end

    RankLog.info("OnPlayerDeath: jogador local morreu, index=" .. playerIndex)
    RankMain.submitted[playerIndex] = false

    -- Captura a causa da morte usando detecção estruturada do RankDeathCause.
    local capturedCause = ""
    pcall(function()
        capturedCause = RankDeathCause.detect(player) or ""
    end)
    RankLog.info("OnPlayerDeath: causa da morte = " .. capturedCause)

    -- Registra posição de morte para heatmap antes da tela de morte
    pcall(recordHeatmapDeath, player)

    -- Aguarda ~60 ticks para a tela de morte renderizar antes de abrir a UI.
    -- Events.OnPreUI foi removido no B42.19; usa OnTick como fallback.
    local capturedPlayer = player
    local capturedIndex  = playerIndex
    local frames = 0

    local waitTick
    waitTick = function()
        frames = frames + 1
        if frames >= 60 then
            pcall(function() Events.OnTick.Remove(waitTick) end)
            triggerRank(capturedPlayer, capturedIndex, true, capturedCause)
        end
    end

    local ok = pcall(function() Events.OnTick.Add(waitTick) end)
    if not ok then
        RankLog.warn("OnPlayerDeath: Events.OnTick indisponivel, chamando direto.")
        triggerRank(capturedPlayer, capturedIndex, true, capturedCause)
    end
end

-- -- Evento: inicio de partida -------------------------------
-- v2.30.0: celula (100x100 tiles) onde o personagem NASCEU, gravada uma vez por
-- personagem. So vale para personagem recem-criado (< 2h de jogo); quem atualiza o
-- mod no meio da run fica -1 (sem dado), senao o "inicio" seria onde ele esta agora.
local function recordStartCell(player)
    if not player or not isLocalPlayer(player) then return end
    local md = player:getModData()
    if md["PZCommunityRank_StartGX"] ~= nil then return end
    if (tonumber(player:getHoursSurvived()) or 999) < 2 then
        md["PZCommunityRank_StartGX"] = math.floor(player:getX() / 100)
        md["PZCommunityRank_StartGY"] = math.floor(player:getY() / 100)
        RankLog.info("Inicio da run registrado (celula " .. md["PZCommunityRank_StartGX"] .. "," .. md["PZCommunityRank_StartGY"] .. ")")
    else
        md["PZCommunityRank_StartGX"] = -1
        md["PZCommunityRank_StartGY"] = -1
    end
end

pcall(function()
    Events.OnCreatePlayer.Add(function(playerIndex, player)
        pcall(recordStartCell, player)
    end)
end)

local function onGameStart()
    RankMain.submitted = {}
    _killsSinceSync           = 0
    _lastSilentCode           = nil
    _periodicTick             = 0
    _isChallengeGame          = false
    _sandboxViolationDetected = false
    _debugViolationDetected   = false
    _presetViolationDetected  = false
    _modViolationDetected     = false
    _localModsChecked         = false
    _localModsActive          = false
    _pzoptActive              = false
    _modGap                   = nil
    _lootedBldCache     = {}
    _sleepLocCache      = {}
    _spiffoCache        = {}
    _basementCache      = {}
    _animalSpeciesCache = {}
    _stationsCache      = {}
    _heatKillCellsCache = {}
    RankLog.info("OnGameStart: submissoes resetadas.")

    -- Grace period: bloqueia OnPlayerDeath nos primeiros 120 ticks para evitar
    -- falso disparo ao carregar save com personagem morto.
    _isStartingUp = true
    local graceTicks = 0
    local clearStartup
    clearStartup = function()
        graceTicks = graceTicks + 1
        if graceTicks >= 120 then
            _isStartingUp = false
            pcall(function() Events.OnTick.Remove(clearStartup) end)
            RankLog.info("OnGameStart: grace period concluido.")
            pcall(recordStartCell, getPlayer())

            -- Com o mod ativo, qualquer sessao e tratada como desafio.
            -- _RankMod_PendingBrasileiraoSetup indica novo jogo via modo desafio:
            -- nesse caso apenas marca o save no ModData e limpa o flag global.
            _isChallengeGame = true

            if _RankMod_PendingBrasileiraoSetup then
                _RankMod_PendingBrasileiraoSetup = nil
                pcall(function()
                    local p2 = getPlayer()
                    if p2 then
                        p2:getModData()["PZCommunityRank_IsChallenge"] = true
                    end
                end)
                RankLog.info("OnGameStart: novo jogo BRASILEIRAO - marcado como desafio.")
            else
                RankLog.info("OnGameStart: mod ativo - aplicando preset do desafio.")
            end

            -- Restaura desclassificacao gravada em sessao anterior.
            pcall(function()
                local p2 = getPlayer()
                if p2 and p2:getModData()["PZCommunityRank_SandboxViolation"] then
                    _sandboxViolationDetected = true
                    RankLog.warn("OnGameStart: save com desclassificacao previa - sandbox_ok=false.")
                end
            end)
            pcall(function()
                local p2 = getPlayer()
                if p2 and p2:getModData()["PZCommunityRank_DebugViolation"] then
                    _debugViolationDetected   = true
                    _sandboxViolationDetected = true
                    local md = p2:getModData()
                    -- Marca gravada antes da v2.31.0 nao tem a hora do debug: usa a hora
                    -- atual (limite superior - o debug aconteceu em algum momento antes)
                    -- e marca como ESTIMADA (debug_est=1). Sem isso, uma anistia dada pela
                    -- analise dos logs era derrubada pela propria hora do carregamento.
                    -- Debug visto de verdade depois substitui a estimativa (checkDebugMode).
                    if not md["PZCommunityRank_DebugSeenMin"] then
                        md["PZCommunityRank_DebugSeenMin"]       = survivedMinutes(p2)
                        md["PZCommunityRank_DebugSeenEstimated"] = true
                    end
                    RankLog.warn(string.format(
                        "OnGameStart: save com desclassificacao por debug previa (visto ate %d min de jogo%s).",
                        md["PZCommunityRank_DebugSeenMin"],
                        md["PZCommunityRank_DebugSeenEstimated"] and ", hora estimada" or ""))
                end
            end)
            pcall(function()
                local p2 = getPlayer()
                if p2 and p2:getModData()["PZCommunityRank_PresetViolation"] then
                    _presetViolationDetected = true
                end
            end)
            pcall(function()
                -- Ate a v2.30.1 a marca de mod ficava no save para sempre - inclusive a
                -- gerada pelo falso positivo de gap. Mods nao sao permanentes: remove.
                local p2 = getPlayer()
                if p2 and p2:getModData()["PZCommunityRank_ModViolation"] then
                    p2:getModData()["PZCommunityRank_ModViolation"] = nil
                    RankLog.info("OnGameStart: marca antiga de mod removida (mods sao verificados a cada sessao).")
                end
            end)

            -- Debug e ligado na abertura do jogo: checa ja no carregamento (v2.31.1).
            -- Antes a primeira checagem era ~5 min depois ou no save - uma sessao curta
            -- so era pega no save ao sair, depois de gravado, e a marca se perdia.
            -- Checando aqui, o proximo save (autosave ou ao sair) ja leva a marca.
            pcall(function()
                local p2 = getPlayer()
                if p2 then
                    checkDebugMode(p2)
                    checkLocalMods(p2)
                    checkPzopt(p2)
                end
            end)

            -- Detecta gap de horas jogadas sem o mod ativo (bypass via desativacao do mod).
            -- Nao desclassifica: vai como aviso no codigo para o moderador revisar.
            pcall(function()
                local p2 = getPlayer()
                if not p2 then return end
                local md = p2:getModData()
                local lastKnownHours = md["PZCommunityRank_LastSyncHours"]
                local currentHours = p2:getHoursSurvived()
                md["PZCommunityRank_LastSyncHours"] = currentHours
                -- Valor gravado por versao < v2.31.0 pode estar atrasado (falso positivo):
                -- no primeiro carregamento com a versao nova, so passa a confiar dali em diante.
                local trusted = md["PZCommunityRank_AliveTrackV2"] == true
                md["PZCommunityRank_AliveTrackV2"] = true
                if not lastKnownHours or not trusted then return end
                local gap = currentHours - lastKnownHours
                if gap > GAP_HOURS_THRESHOLD then
                    _modGap = { min = math.floor(gap * 60), at = survivedMinutes(p2) }
                    RankLog.warn(string.format(
                        "OnGameStart: possivel sessao sem o mod: %.1fh de jogo (last=%.2f atual=%.2f) - aviso enviado ao moderador.",
                        gap, lastKnownHours, currentHours))
                end
            end)

            -- Reaplica o preset completo (SandboxVars + Java SandboxOptions).
            RankLog.info("OnGameStart: reaplicando preset completo do desafio...")
            pcall(function() RankSandbox.applyFullPreset() end)

            -- Sync inicial apos carregamento estavel e correcao de sandbox.
            RankLog.info("OnGameStart: sync inicial")
            local ok, player = pcall(getPlayer)
            if ok and player and isLocalPlayer(player) then
                safeSilentUpdate(player, 0)
            end

            -- Popula caches in-memory a partir do ModData (O(1) lookup durante a sessao).
            pcall(function()
                local p2 = getPlayer()
                if not p2 then return end
                local mdOk, md = pcall(function() return p2:getModData() end)
                if not mdOk or not md then return end
                local function initCache(setKey, cache)
                    local s = md[setKey]
                    if type(s) == "string" then
                        s:gsub("|([^|]+)|", function(id) cache[id] = true end)
                    end
                end
                initCache("PZCommunityRank_LootedBldSet",     _lootedBldCache)
                initCache("PZCommunityRank_SleepLocSet",      _sleepLocCache)
                initCache("PZCommunityRank_SpiffoSet",        _spiffoCache)
                initCache("PZCommunityRank_BasementSet",      _basementCache)
                initCache("PZCommunityRank_AnimalSpeciesSet", _animalSpeciesCache)
                initCache("PZCommunityRank_StationsSet",      _stationsCache)
                initCache("PZCommunityRank_HeatKillCells",    _heatKillCellsCache)
                RankLog.info("OnGameStart: caches in-memory populados.")
            end)

            -- Cria botao lateral persistente para abrir a tela de rank.
            pcall(function()
                if _sidePanel then
                    local removedOk, removed = pcall(function() return _sidePanel:isRemoved() end)
                    if not removedOk or not removed then
                        pcall(function() _sidePanel:removeFromUIManager() end)
                    end
                end
                _sidePanel = RankSidePanel.show(0)
            end)
        end
    end
    pcall(function() Events.OnTick.Add(clearStartup) end)
end

-- -- Menu de contexto ----------------------------------------
local function onGenerateRank(worldObjects, playerIndex)
    local player = getSpecificPlayer(playerIndex)
    if not player then return end
    RankMain.submitted[playerIndex] = false
    triggerRank(player, playerIndex, false)
end

-- OnFillWorldObjectContextMenu: primeiro arg e o indice do jogador (numero inteiro),
-- nao o objeto player - o nome 'player' nas funcoes do jogo e enganoso.
local function onFillWorldContextMenu(playerIndex, context, worldObjects, test)
    if test then return end
    local player = getSpecificPlayer(playerIndex)
    if not player then return end
    context:addOption("Gerar Rank", worldObjects, onGenerateRank, playerIndex)
end

Events.OnPlayerDeath.Add(onPlayerDeath)
Events.OnGameStart.Add(onGameStart)
Events.OnFillWorldObjectContextMenu.Add(onFillWorldContextMenu)

-- ── Heatmap — acumula eventos por célula de grid ────────────────────────────
-- Célula = coordenada // 100 (cada célula cobre 100×100 blocos do jogo).
-- Os acumuladores ficam no ModData e são lidos pelo RankFile antes de enviar.

-- Obtém a célula de grid do jogador local (retorna nil se indisponível).
local function getPlayerGridCell(player)
    local xOk, x = pcall(function() return player:getX() end)
    local yOk, y = pcall(function() return player:getY() end)
    if not xOk or not yOk or not x or not y then return nil end
    return math.floor(x / 100), math.floor(y / 100)
end

-- Incrementa o contador de kills na célula do jogador.
local function incHeatmapKill(player)
    if not player then return end
    local gx, gy = getPlayerGridCell(player)
    if not gx then return end
    local mdOk, md = pcall(function() return player:getModData() end)
    if not mdOk or not md then return end
    local key = "PZCommunityRank_HeatKill_" .. gx .. "_" .. gy
    md[key] = (tonumber(md[key]) or 0) + 1
    -- Mantém índice de células para iteração no RankFile
    local cellId  = gx .. "_" .. gy
    local cellTag = "|" .. cellId .. "|"
    if not _heatKillCellsCache[cellId] then
        _heatKillCellsCache[cellId] = true
        md["PZCommunityRank_HeatKillCells"] = (md["PZCommunityRank_HeatKillCells"] or "") .. cellTag
    end
end

-- Registra a posição de morte do jogador.
-- NOTA: não usar "local function" aqui — forward declaration está acima (linha ~328).
recordHeatmapDeath = function(player)
    if not player then return end
    local gx, gy = getPlayerGridCell(player)
    if not gx then return end
    local mdOk, md = pcall(function() return player:getModData() end)
    if not mdOk or not md then return end
    md["PZCommunityRank_HeatDeathGX"] = gx
    md["PZCommunityRank_HeatDeathGY"] = gy
end

-- Registra a posição atual como base (chamado no silentUpdate periódico).
local function recordHeatmapBase(player)
    if not player then return end
    local gx, gy = getPlayerGridCell(player)
    if not gx then return end
    local mdOk, md = pcall(function() return player:getModData() end)
    if not mdOk or not md then return end
    md["PZCommunityRank_HeatBaseGX"] = gx
    md["PZCommunityRank_HeatBaseGY"] = gy
end

-- ── Contadores PZRX3 — estatísticas estendidas ──────────────────────────────
-- Cada listener incrementa um contador no ModData do jogador local.
-- Eventos opcionais mudam entre builds do PZ. Acessar `.Add` em um evento
-- inexistente gera "attempted index: Add of non-table: null" mesmo dentro de
-- pcall, portanto validamos o objeto de evento antes de registrar o listener.

local function addOptionalEvent(eventName, callback)
    local event = Events and Events[eventName]
    if not event then
        return false
    end

    local ok, err = pcall(function()
        event.Add(callback)
    end)
    if not ok then
        RankLog.warn("Falha ao registrar " .. eventName .. ": " .. tostring(err))
        return false
    end
    return true
end

-- Registra somente o primeiro alias existente. Algumas builds expõem mais de
-- um nome para a mesma ação; registrar todos faria o contador subir em dobro.
local function addFirstAvailableEvent(eventNames, callback, featureName)
    for _, eventName in ipairs(eventNames) do
        if addOptionalEvent(eventName, callback) then
            RankLog.info(featureName .. ": usando evento " .. eventName .. ".")
            return true
        end
    end
    RankLog.warn(featureName .. ": nenhum evento compativel nesta build; usando apenas APIs/fallbacks disponiveis.")
    return false
end

-- Incrementa um contador inteiro no ModData do jogador local.
local function incModCounter(key)
    local ok, player = pcall(getPlayer)
    if not ok or not player then return end
    local mdOk, md = pcall(function() return player:getModData() end)
    if not mdOk or not md then return end
    md[key] = (tonumber(md[key]) or 0) + 1
end

-- Animais abatidos -----------------------------------------------------------
-- B42.20 nao expoe OnAnimalDead. Rastreia animais atingidos pelo jogador ate
-- morrerem (inclusive os que fogem sangrando) e integra o abate manual.
local _trackedAnimals = {}
local _countedAnimals = {}
local ANIMAL_TRACK_TICKS = 18000 -- abandona referencias antigas apos ~5 min

local function recordAnimalKill(animal)
    local animalKey = animal and tostring(animal)
    if not animalKey or _countedAnimals[animalKey] then return end
    _countedAnimals[animalKey] = true
    incModCounter("PZCommunityRank_AnimalsKilled")
    RankLog.info("Animal abatido contabilizado.")
end

local function trackAnimalHit(owner, weapon, hitObject)
    if not owner or not isLocalPlayer(owner) then return end
    if not hitObject or not instanceof(hitObject, "IsoAnimal") then return end
    local hitKey = tostring(hitObject)
    if _countedAnimals[hitKey] then return end

    for _, tracked in ipairs(_trackedAnimals) do
        if tracked.animal == hitObject then
            tracked.ticks = 0
            return
        end
    end
    _trackedAnimals[#_trackedAnimals + 1] = { animal = hitObject, ticks = 0 }
end

local function updateTrackedAnimalDeaths()
    for i = #_trackedAnimals, 1, -1 do
        local tracked = _trackedAnimals[i]
        local animal = tracked.animal
        tracked.ticks = tracked.ticks + 1

        -- isDead/isExistInTheWorld são Java; RuntimeException escapa pcall único.
        local dead, exists = false, true
        pcall(function() dead = animal:isDead() end)
        pcall(function() exists = animal:isExistInTheWorld() end)
        if dead or not exists then
            recordAnimalKill(animal)
            table.remove(_trackedAnimals, i)
        elseif tracked.ticks >= ANIMAL_TRACK_TICKS then
            table.remove(_trackedAnimals, i)
        end
    end
end

addOptionalEvent("OnWeaponHitXp", trackAnimalHit)
addOptionalEvent("OnTick", updateTrackedAnimalDeaths)

-- Abate pela ação contextual (animais domésticos/presos).
pcall(function()
    require "TimedActions/Animals/ISKillAnimal"
    if ISKillAnimal and ISKillAnimal.complete and not ISKillAnimal._pzRankPatched then
        local originalComplete = ISKillAnimal.complete
        ISKillAnimal.complete = function(self)
            local animal = self and self.animal
            local character = self and self.character
            originalComplete(self)
            if character and isLocalPlayer(character) and animal then
                recordAnimalKill(animal)
            end
        end
        ISKillAnimal._pzRankPatched = true
        RankLog.info("Animais abatidos: fallback B42 instalado.")
    end
end)

-- Mantém compatibilidade caso uma build futura volte a expor OnAnimalDead.
addFirstAvailableEvent({ "OnAnimalDead" }, function(animal)
    local ok, player = pcall(getPlayer)
    if not ok or not player then return end
    -- Confirma que foi o jogador local que matou (lastAttacker pode ser nil)
    local attackerOk, attacker = pcall(function() return animal:getAttackedBy() end)
    if attackerOk and attacker and instanceof(attacker, "IsoGameCharacter") and attacker ~= player then return end
    recordAnimalKill(animal)
end, "Animais abatidos")

-- Peixes capturados
local function recordFishCaught(player)
    if not isLocalPlayer(player) then return end
    incModCounter("PZCommunityRank_FishCaught")
    RankLog.info("Peixe capturado contabilizado.")
end

-- B42.20 conclui a pesca por ISPickupFishAction e nao expoe evento publico.
-- self.isFish distingue peixe verdadeiro de lixo retirado da agua.
pcall(function()
    require "TimedActions/Fishing/TimedActions/ISPickupFishAction"
    if ISPickupFishAction and ISPickupFishAction.complete
            and not ISPickupFishAction._pzRankPatched then
        local originalComplete = ISPickupFishAction.complete
        ISPickupFishAction.complete = function(self)
            originalComplete(self)
            if self and self.isFish and not self._pzRankFishCounted then
                self._pzRankFishCounted = true
                recordFishCaught(self.character)
            end
        end
        ISPickupFishAction._pzRankPatched = true
        RankLog.info("Peixes capturados: fallback B42 instalado.")
    end
end)

-- Mantém compatibilidade com builds futuras que voltem a expor o evento.
addFirstAvailableEvent({ "OnPlayerFishCaught", "OnFishCaught" }, function(player)
    recordFishCaught(player)
end, "Peixes capturados")

-- Vegetais colhidos: OnPlantHarvested/OnFarmPlantHarvested NAO EXISTEM no B42
-- (confirmado: zero ocorrencias em todo o media/lua do jogo real) — o contador
-- nunca disparava. Confirmado em producao: 0 em 100% das entries, sempre.
-- Fix: patch em ISHarvestPlantAction:complete() — a TimedAction real usada
-- por toda colheita de planta cultivada (chama SFarmingSystem.instance:harvest()
-- internamente; complete() so roda quando a colheita de fato aconteceu).
local _harvestPatched = false
pcall(function()
    require "Farming/TimedActions/ISHarvestPlantAction"
    if ISHarvestPlantAction and ISHarvestPlantAction.complete and not ISHarvestPlantAction._pzRankPatched then
        local origHarvest = ISHarvestPlantAction.complete
        ISHarvestPlantAction.complete = function(self)
            local result = origHarvest(self)
            if self and self.character and isLocalPlayer(self.character) then
                incModCounter("PZCommunityRank_CropsHarvested")
            end
            return result
        end
        ISHarvestPlantAction._pzRankPatched = true
        _harvestPatched = true
        RankLog.info("Vegetais colhidos: patch instalado (ISHarvestPlantAction).")
    end
end)
if not _harvestPatched then
    RankLog.warn("Vegetais colhidos: ISHarvestPlantAction indisponivel nesta build - stat ficara zerado.")
end

-- Itens fabricados via receita (crafting) + categorizacao (ceramica, forja,
-- refeicoes, materiais, roupas, armas, queijo, estacoes usadas).
--
-- v2.26.0: o B42 tem DOIS caminhos de crafting e o mod so escutava o errado.
--   - ISHandcraftAction (shared/Entity/TimedActions) — a janela de crafting e as
--     bancadas do B42. E o caminho de praticamente TODA receita do jogo.
--   - ISCraftAction (shared/TimedActions) — sistema antigo de receitas; no B42.20.4
--     so e criado por ISInventoryPaneContextMenu (caminho legado).
-- Ate a v2.25.5 so havia patch no ISCraftAction -> items_crafted, meals_cooked,
-- weapons/clothes/materials/ceramic/forged, cheese e stations ficavam em 0 pra
-- todo mundo (confirmado: 0 em 54 runs com stats pelo Companion, media 89 dias).
-- Os eventos OnCraftRecipeCompleted/OnCraftResult do fallback antigo NAO existem
-- no B42 (conferido contra LuaEventManager) — fallback removido.
local function countCraftRecipe(recipe)
    incModCounter("PZCommunityRank_ItemsCrafted")
    pcall(function()
        -- recipeKey = nome da receita + categoria + tags, em minusculas
        local recipeKey = tostring(recipe:getName() or ""):lower()
        -- Categoria do B42 (Cooking, Tailoring, Weaponry, Pottery, Blacksmithing...):
        -- entra no recipeKey pra que as palavras-chave abaixo casem com ela tambem.
        -- Nenhum Lua do jogo usa getCategory() -> pcall (existe em CraftRecipe.class).
        local okCat, cat = pcall(function() return recipe:getCategory() end)
        if okCat and cat then recipeKey = recipeKey .. " " .. tostring(cat):lower() end
        local okTags, tags = pcall(function() return recipe:getTags() end)
        if okTags and tags then
            for i = 0, tags:size() - 1 do
                local okTag, tag = pcall(function() return tostring(tags:get(i)) end)
                if okTag and tag then recipeKey = recipeKey .. " " .. tag:lower() end
            end
        end

        if recipeKey:find("ceramic", 1, true) or recipeKey:find("clay", 1, true) or
           recipeKey:find("argila", 1, true) or recipeKey:find("cerami", 1, true) or
           recipeKey:find("pottery", 1, true) or recipeKey:find("bowl", 1, true) or
           recipeKey:find("jug", 1, true) then
            incModCounter("PZCommunityRank_CeramicItems")
        end

        if recipeKey:find("forg", 1, true) or recipeKey:find("smelt", 1, true) or
           recipeKey:find("anvil", 1, true) or recipeKey:find("forja", 1, true) or
           recipeKey:find("smit", 1, true) or recipeKey:find("blacksmith", 1, true) then
            incModCounter("PZCommunityRank_ForgedWeapons")
        end

        if recipeKey:find("cook", 1, true) or recipeKey:find("bake", 1, true) or
                   recipeKey:find("cooking", 1, true) or
           recipeKey:find("grill", 1, true) or recipeKey:find("cozi", 1, true) or
           recipeKey:find("assar", 1, true) or recipeKey:find("stew", 1, true) or
           recipeKey:find("soup", 1, true)  or recipeKey:find("fry", 1, true) or
           recipeKey:find("roast", 1, true) or recipeKey:find("simmer", 1, true) then
            incModCounter("PZCommunityRank_MealsCooked")
        end

        if recipeKey:find("plank", 1, true) or recipeKey:find("lumber", 1, true) or
           recipeKey:find("board", 1, true) or recipeKey:find("taboa", 1, true) or
           recipeKey:find("log ", 1, true) then
            incModCounter("PZCommunityRank_MaterialsCrafted")
        end

        -- Roupas fabricadas: sem acesso ao item resultante em perform() (so
        -- existe dentro de complete(), nao fica em self) — usa so palavras-chave.
        if recipeKey:find("sew", 1, true) or recipeKey:find("tailor", 1, true) or
           recipeKey:find("costur", 1, true) or recipeKey:find("clothing", 1, true) or
           recipeKey:find("shirt", 1, true) or recipeKey:find("pants", 1, true) or
           recipeKey:find("jacket", 1, true) or recipeKey:find("vest", 1, true) or
           recipeKey:find("camiseta", 1, true) or recipeKey:find("calca", 1, true) or
           recipeKey:find("jaqueta", 1, true) or recipeKey:find("blusa", 1, true) then
            incModCounter("PZCommunityRank_ClothesCrafted")
        end

        if recipeKey:find("cheese", 1, true) or recipeKey:find("queijo", 1, true) then
            incModCounter("PZCommunityRank_CheeseProduced")
        end

        if recipeKey:find("spear", 1, true) or recipeKey:find("lanca", 1, true) or
           recipeKey:find("lance", 1, true) or recipeKey:find("knife", 1, true) or
           recipeKey:find("faca",  1, true) or recipeKey:find("blade", 1, true) or
           recipeKey:find("sword", 1, true) or recipeKey:find("espada",1, true) or
           recipeKey:find("arrow", 1, true) or recipeKey:find("flecha",1, true) or
           recipeKey:find("bow",   1, true) or recipeKey:find("arco",  1, true) or
           recipeKey:find("club",  1, true) or recipeKey:find("clava", 1, true) or
           recipeKey:find("pike",  1, true) or recipeKey:find("shiv",  1, true) or
           recipeKey:find("shank", 1, true) or recipeKey:find("mace",  1, true) or
           recipeKey:find("weapon", 1, true) or recipeKey:find("weaponry", 1, true) then
            incModCounter("PZCommunityRank_WeaponsCrafted")
        end

        -- Estacoes de craft usadas: track categorias unicas (_stationsCache
        -- e upvalue do arquivo, ja carregado do ModData — nao redeclarar aqui)
        local ok2, player2 = pcall(getPlayer)
        if ok2 and player2 then
            local mdOk, md = pcall(function() return player2:getModData() end)
            if mdOk and md then
                local changed = false
                local function addSt(tag)
                    if _stationsCache[tag] then return end
                    _stationsCache[tag] = true
                    md["PZCommunityRank_StationsSet"] = (md["PZCommunityRank_StationsSet"] or "") .. "|" .. tag .. "|"
                    changed = true
                end
                if recipeKey:find("wood", 1, true) or recipeKey:find("carpent", 1, true) or
                   recipeKey:find("madei", 1, true) or recipeKey:find("marcen", 1, true) then addSt("woodwork") end
                if recipeKey:find("weld", 1, true) or recipeKey:find("metalwork", 1, true) or
                   recipeKey:find("sold", 1, true) or recipeKey:find("metal ", 1, true) then addSt("metalwork") end
                if recipeKey:find("forg", 1, true) or recipeKey:find("anvil", 1, true) or
                   recipeKey:find("blacksmith", 1, true) or recipeKey:find("ferr", 1, true) then addSt("blacksmith") end
                if recipeKey:find("mason", 1, true) or recipeKey:find("alvenar", 1, true) or
                   recipeKey:find("mortar", 1, true) or recipeKey:find("brick", 1, true) then addSt("masonry") end
                if recipeKey:find("potter", 1, true) or recipeKey:find("ceramic", 1, true) or
                   recipeKey:find("clay", 1, true) or recipeKey:find("argila", 1, true) then addSt("pottery") end
                if recipeKey:find("glass", 1, true) or recipeKey:find("vidro", 1, true) or
                   recipeKey:find("kiln", 1, true) then addSt("glassmaking") end
                if recipeKey:find("sew", 1, true) or recipeKey:find("tailor", 1, true) or
                   recipeKey:find("costur", 1, true) or recipeKey:find("clothing", 1, true) then addSt("tailoring") end
                if recipeKey:find("cook", 1, true) or recipeKey:find("bake", 1, true) or
                   recipeKey:find("grill", 1, true) or recipeKey:find("cozi", 1, true) then addSt("cooking") end
                if changed then
                    local cnt = 0
                    for _ in pairs(_stationsCache) do cnt = cnt + 1 end
                    md["PZCommunityRank_StationsUsed"] = cnt
                end
            end
        end
    end)
end

local _craftPatched = false
-- Caminho principal do B42: janela de crafting / bancadas
pcall(function()
    -- shared/ ja e carregado pelo jogo; require isolado: se o caminho falhar, nao
    -- pode abortar o patch (a classe global normalmente ja existe)
    pcall(require, "Entity/TimedActions/ISHandcraftAction")
    if ISHandcraftAction and ISHandcraftAction.perform and not ISHandcraftAction._pzRankPatched then
        local origHandcraft = ISHandcraftAction.perform
        ISHandcraftAction.perform = function(self)
            local result = origHandcraft(self)
            -- perform() roda uma vez por item fabricado (multicraft chama de novo)
            if self and self.character and isLocalPlayer(self.character) and self.craftRecipe then
                countCraftRecipe(self.craftRecipe)
            end
            return result
        end
        ISHandcraftAction._pzRankPatched = true
        _craftPatched = true
        RankLog.info("Itens fabricados: patch instalado (ISHandcraftAction).")
    end
end)
-- Caminho legado (receitas antigas pelo menu de contexto do inventario)
pcall(function()
    pcall(require, "TimedActions/ISCraftAction")
    if ISCraftAction and ISCraftAction.perform and not ISCraftAction._pzRankPatched then
        local origCraft = ISCraftAction.perform
        ISCraftAction.perform = function(self)
            local result = origCraft(self)
            if self and self.character and isLocalPlayer(self.character) and self.recipe then
                countCraftRecipe(self.recipe)
            end
            return result
        end
        ISCraftAction._pzRankPatched = true
        _craftPatched = true
        RankLog.info("Itens fabricados: patch instalado (ISCraftAction, legado).")
    end
end)
if not _craftPatched then
    RankLog.warn("Itens fabricados: ISHandcraftAction/ISCraftAction indisponiveis nesta build - stats de crafting ficarao zerados.")
end

-- Casas saqueadas: conta prédios únicos onde o jogador retirou um item de um
-- container. OnContainerUpdate NAO e confiavel pra isso — dispara ao
-- adicionar/remover o CONTAINER do mundo (fogueira, foraging global sem
-- argumento — ver forageSystem.lua) e praticamente nunca ao simplesmente abrir
-- um movel ja existente numa casa. Confirmado em producao: 0 em 997 entries,
-- sempre zero, nunca incrementou uma unica vez.
-- Fix: patch em ISInventoryTransferAction:transferItem — chamado pelo proprio
-- motor toda vez que um item sai de fato de um container (o jogo marca
-- srcContainer:setHasBeenLooted(true) nesse exato ponto, a fonte oficial
-- desse conceito — ver ISInventoryTransferAction.lua).
local _lootPatched = false
pcall(function()
    require "TimedActions/ISInventoryTransferAction"
    if ISInventoryTransferAction and ISInventoryTransferAction.transferItem and not ISInventoryTransferAction._pzRankPatched then
        local origTransfer = ISInventoryTransferAction.transferItem
        ISInventoryTransferAction.transferItem = function(self, item)
            origTransfer(self, item)
            if not (self and self.character and isLocalPlayer(self.character) and self.srcContainer) then return end
            pcall(function()
                -- so conta looting de container fixo do mundo (moveis/prateleiras
                -- de uma casa) — ignora inventario do proprio jogador e o chao.
                if self.srcContainer:isInCharacterInventory(self.character) then return end
                if self.srcContainer:getType() == "floor" then return end
                -- Obtém o building ID: bld:getDef():hashCode() é cadeia perigosa —
                -- getDef() chamado duas vezes no mesmo pcall; se retornar null Java
                -- a segunda chamada lança RuntimeException que escapa pcall único.
                local bldId = nil
                pcall(function()
                    local parent = self.srcContainer:getParent()
                    local sq = parent and parent:getSquare()
                    if not sq then return end
                    local sqBldOk, bld = pcall(function() return sq:getBuilding() end)
                    if not sqBldOk or not bld then return end
                    local defOk, def = pcall(function() return bld:getDef() end)
                    if not defOk or not def then return end
                    local hashOk, hash = pcall(function() return def:hashCode() end)
                    if hashOk and hash then bldId = tostring(hash) end
                end)
                if not bldId then return end
                if _lootedBldCache[bldId] then return end
                _lootedBldCache[bldId] = true
                local ok2, player = pcall(getPlayer)
                if not ok2 or not player then return end
                local mdOk, md = pcall(function() return player:getModData() end)
                if not mdOk or not md then return end
                md["PZCommunityRank_LootedBldSet"] = (md["PZCommunityRank_LootedBldSet"] or "") .. "|" .. bldId .. "|"
                md["PZCommunityRank_HousesLooted"] = (tonumber(md["PZCommunityRank_HousesLooted"]) or 0) + 1
            end)
        end
        ISInventoryTransferAction._pzRankPatched = true
        _lootPatched = true
        RankLog.info("Casas saqueadas: patch instalado (ISInventoryTransferAction).")
    end
end)
if not _lootPatched then
    RankLog.warn("Casas saqueadas: ISInventoryTransferAction indisponivel nesta build - stat ficara zerado.")
end

-- Horas sem dormir (pico): atualizado a cada tick periódico e ao adormecer.
-- Ao acordar, o pico NÃO é resetado — queremos o recorde acumulado da run.
local function updateHoursWithoutSleep()
    local ok, player = pcall(getPlayer)
    if not ok or not player then return end
    -- B42.20 nao expoe Stats:getHoursWithoutSleep() ao Lua. Deriva o valor
    -- usando o horario registrado pelo evento de sono quando ele existir.
    local mdOk, md = pcall(function() return player:getModData() end)
    if not mdOk or not md then return end
    local hoursOk, hours = pcall(function() return player:getHoursSurvived() end)
    if not hoursOk or not hours then return end

    -- Fix: o marco de referencia so era criado no evento de INICIO do sono —
    -- quem nunca dorme (exatamente quem tenta as conquistas Insone/Sem Sono)
    -- nunca disparava esse evento, entao o contador nunca saia de 0. Se ainda
    -- nao existe marco nesta run, usa o inicio da run como referencia.
    if md["PZCommunityRank_LastSleepHours"] == nil then
        md["PZCommunityRank_LastSleepHours"] = hours
    end

    local current = math.max(0, math.floor(hours - md["PZCommunityRank_LastSleepHours"]))
    local prev = tonumber(md["PZCommunityRank_HoursWithoutSleep"]) or 0
    if current > prev then
        md["PZCommunityRank_HoursWithoutSleep"] = current
    end
end

-- OnPlayerStartSleeping/OnPlayerSleep NAO EXISTEM no B42 (confirmado: zero
-- ocorrencias em todo o media/lua do jogo real) — addFirstAvailableEvent
-- registrava um callback que nunca era chamado, entao NEM updateHoursWithoutSleep()
-- NEM o rastreio de locais de sono jamais rodavam, pra ninguem, mesmo apos o
-- lazy-init da v2.25.0 (que corrigia a logica interna de uma funcao que
-- seguia inalcancavel). Confirmado em producao: hours_without_sleep e
-- sleep_locations em 0 em 100% das entries, sempre.
-- Fix: poll via OnTick usando player:isAsleep() (API real, ver ISSleepingUI.lua)
-- pra detectar a transicao acordado->dormindo, e chama updateHoursWithoutSleep()
-- a cada ciclo independente de estar dormindo — e o unico jeito de capturar
-- quem literalmente nunca dorme (exatamente o alvo da conquista).
local _sleepCheckTick = 0
local SLEEP_CHECK_TICKS = 300  -- ~5s a 60fps
local _wasAsleep = false
addOptionalEvent("OnTick", function()
    _sleepCheckTick = _sleepCheckTick + 1
    if _sleepCheckTick < SLEEP_CHECK_TICKS then return end
    _sleepCheckTick = 0
    if _isStartingUp then return end

    local ok, player = pcall(getPlayer)
    if not ok or not player then return end
    if not isLocalPlayer(player) then return end

    pcall(updateHoursWithoutSleep)

    local asleepOk, asleep = pcall(function() return player:isAsleep() end)
    if not asleepOk then return end
    if asleep and not _wasAsleep then
        -- Acabou de adormecer: guarda o pico antes de zerar a referencia.
        pcall(updateHoursWithoutSleep)
        local mdOk, md = pcall(function() return player:getModData() end)
        if mdOk and md then
            local hOk, hours = pcall(function() return player:getHoursSurvived() end)
            if hOk and hours then
                md["PZCommunityRank_LastSleepHours"] = hours
            end
            -- Rastreia locais únicos de sono (célula de 20x20 tiles)
            pcall(function()
                local xOk, x = pcall(function() return player:getX() end)
                local yOk, y = pcall(function() return player:getY() end)
                if not xOk or not yOk then return end
                local cx = math.floor(x / 20)
                local cy = math.floor(y / 20)
                local sleepId = cx .. "_" .. cy
                local tag = "|" .. sleepId .. "|"
                if not _sleepLocCache[sleepId] then
                    _sleepLocCache[sleepId] = true
                    md["PZCommunityRank_SleepLocSet"] = (md["PZCommunityRank_SleepLocSet"] or "") .. tag
                    md["PZCommunityRank_SleepLocations"] = (tonumber(md["PZCommunityRank_SleepLocations"]) or 0) + 1
                end
            end)
        end
    end
    _wasAsleep = asleep
end)

-- Restaurantes Spiffo visitados — detecta pelo tipo de room (spiffo_dining / spiffoskitchen)
-- Usa set de building IDs no ModData para contar cada restaurante uma unica vez.
local SPIFFO_ROOMS = { spiffo_dining = true, spiffoskitchen = true }

local function checkSpiffoVisit()
    local ok, player = pcall(getPlayer)
    if not ok or not player then return end
    local sqOk, sq = pcall(function() return player:getCurrentSquare() end)
    if not sqOk or not sq then return end
    local roomOk, room = pcall(function() return sq:getRoom() end)
    if not roomOk or not room then return end
    local nameOk, roomName = pcall(function() return room:getName() end)
    if not nameOk or not roomName then return end
    if not SPIFFO_ROOMS[roomName:lower()] then return end

    -- bld:getDef():hashCode() — cadeia perigosa; getDef() chamado 2x no mesmo pcall.
    local bldId = nil
    pcall(function()
        local sqBldOk, bld = pcall(function() return sq:getBuilding() end)
        if not sqBldOk or not bld then return end
        local defOk, def = pcall(function() return bld:getDef() end)
        if not defOk or not def then return end
        local hashOk, hash = pcall(function() return def:hashCode() end)
        if hashOk and hash then bldId = tostring(hash) end
    end)
    if not bldId then return end

    local mdOk, md = pcall(function() return player:getModData() end)
    if not mdOk or not md then return end
    local setKey = "PZCommunityRank_SpiffoSet"
    local tag = "|" .. bldId .. "|"
    if _spiffoCache[bldId] then return end
    _spiffoCache[bldId] = true
    md[setKey] = (md[setKey] or "") .. tag
    md["PZCommunityRank_SpiffoVisited"] = (tonumber(md["PZCommunityRank_SpiffoVisited"]) or 0) + 1
    RankLog.info("Spiffo visitado! bldId=" .. bldId .. " total=" .. md["PZCommunityRank_SpiffoVisited"])
end

-- Árvores cortadas — patch primario; evento so registrado se nao existir o patch
local _chopTreePatched = false
pcall(function()
    require "TimedActions/ISChopTreeAction"
    if ISChopTreeAction and ISChopTreeAction.perform and not ISChopTreeAction._pzRankPatched then
        local orig = ISChopTreeAction.perform
        ISChopTreeAction.perform = function(self)
            local result = orig(self)
            if self and self.character and isLocalPlayer(self.character) then
                incModCounter("PZCommunityRank_TreesCut")
            end
            return result
        end
        ISChopTreeAction._pzRankPatched = true
        _chopTreePatched = true
        RankLog.info("Arvores cortadas: patch instalado.")
    end
end)
if not _chopTreePatched then
    addOptionalEvent("OnChopTree", function(player)
        if player and isLocalPlayer(player) then incModCounter("PZCommunityRank_TreesCut") end
    end)
end

-- Livros lidos — patch primario; evento so registrado se nao existir o patch
local _readBookPatched = false
pcall(function()
    require "TimedActions/ISReadABook"
    if ISReadABook and ISReadABook.perform and not ISReadABook._pzRankPatched then
        local orig = ISReadABook.perform
        ISReadABook.perform = function(self)
            local result = orig(self)
            if self and self.character and isLocalPlayer(self.character) then
                incModCounter("PZCommunityRank_BooksRead")
            end
            return result
        end
        ISReadABook._pzRankPatched = true
        _readBookPatched = true
        RankLog.info("Livros lidos: patch instalado.")
    end
end)
if not _readBookPatched then
    addOptionalEvent("OnReadBook", function(player)
        if player and isLocalPlayer(player) then incModCounter("PZCommunityRank_BooksRead") end
    end)
end

-- Estruturas construídas — patch primario; evento so registrado se nao existir o patch
local _buildPatched = false
pcall(function()
    require "BuildingObjects/TimedActions/ISBuildAction"
    if ISBuildAction and ISBuildAction.perform and not ISBuildAction._pzRankPatched then
        local orig = ISBuildAction.perform
        ISBuildAction.perform = function(self)
            local result = orig(self)
            if self and self.character and isLocalPlayer(self.character) then
                incModCounter("PZCommunityRank_StructuresBuilt")
                -- Verifica se é estrutura de pedra ou móvel
                pcall(function()
                    -- self.item e a definicao da construcao (tabela Lua com campo .name)
                    local n = tostring(self.item and self.item.name or ""):lower()
                    if n:find("stone", 1, true) or n:find("pedra", 1, true) or
                       n:find("rock", 1, true) or n:find("cobble", 1, true) then
                        incModCounter("PZCommunityRank_StoneStructures")
                    end
                    if n:find("chair", 1, true) or n:find("table", 1, true) or
                       n:find("sofa", 1, true)  or n:find("couch", 1, true) or
                       n:find("shelf", 1, true) or n:find("desk", 1, true) or
                       n:find("bed", 1, true)   or n:find("crib", 1, true) or
                       n:find("cabinet", 1, true) or n:find("drawer", 1, true) or
                       n:find("wardrobe", 1, true) or n:find("bookcase", 1, true) or
                       n:find("cadeira", 1, true) or n:find("mesa", 1, true) or
                       n:find("cama", 1, true)   or n:find("prateleira", 1, true) or
                       n:find("armario", 1, true) or n:find("estante", 1, true) then
                        incModCounter("PZCommunityRank_FurnitureCrafted")
                    end
                end)
            end
            return result
        end
        ISBuildAction._pzRankPatched = true
        _buildPatched = true
        RankLog.info("Estruturas construidas: patch instalado.")
    end
end)
if not _buildPatched then
    addFirstAvailableEvent({ "OnBuildComplete", "OnBuildAction" }, function(player)
        if player and isLocalPlayer(player) then incModCounter("PZCommunityRank_StructuresBuilt") end
    end, "Estruturas construidas (evento)")
end

-- Culturas plantadas — patch primario; evento so registrado se nao existir o patch
local _seedPatched = false
pcall(function()
    require "Farming/TimedActions/ISSeedActionNew"
    if ISSeedActionNew and ISSeedActionNew.perform and not ISSeedActionNew._pzRankPatched then
        local orig = ISSeedActionNew.perform
        ISSeedActionNew.perform = function(self)
            local result = orig(self)
            if self and self.character and isLocalPlayer(self.character) then
                incModCounter("PZCommunityRank_CropsPlanted")
            end
            return result
        end
        ISSeedActionNew._pzRankPatched = true
        _seedPatched = true
        RankLog.info("Culturas plantadas: patch instalado.")
    end
end)
if not _seedPatched then
    addFirstAvailableEvent({ "OnPlantSeeds", "OnPlant" }, function(player)
        if player and isLocalPlayer(player) then incModCounter("PZCommunityRank_CropsPlanted") end
    end, "Culturas plantadas (evento)")
end

-- Ovos coletados (B42.20: ISHutchGrabEgg substituiu ISCollectEgg)
-- Fix: o :perform() so dispara UMA vez ao fim de toda a acao de coletar (que pode
-- pegar varios ovos ao longo de :update()), entao contava "1 acao" em vez de "N ovos"
-- — e em builds onde o :perform() nao reflete exatamente o fim bem-sucedido, contava
-- 0. Patch movido pra :update(), medindo a queda real de ovos no ninho (getEggsNb())
-- a cada tick — cada ovo de fato removido incrementa o contador uma vez.
local _eggPatched = false
pcall(function()
    require "TimedActions/Animals/ISHutchGrabEgg"
    if ISHutchGrabEgg and ISHutchGrabEgg.update and not ISHutchGrabEgg._pzRankPatched then
        local origEgg = ISHutchGrabEgg.update
        ISHutchGrabEgg.update = function(self)
            local before = 0
            pcall(function() if self.nestbox then before = self.nestbox:getEggsNb() end end)
            origEgg(self)
            if self and self.character and isLocalPlayer(self.character) then
                pcall(function()
                    if not self.nestbox then return end
                    local after = self.nestbox:getEggsNb()
                    if after < before then
                        for _ = 1, (before - after) do incModCounter("PZCommunityRank_EggsCollected") end
                    end
                end)
            end
        end
        ISHutchGrabEgg._pzRankPatched = true
        _eggPatched = true
        RankLog.info("Ovos coletados: patch instalado.")
    end
end)
if not _eggPatched then
    addFirstAvailableEvent({ "OnChickenLayEgg", "OnPlayerCollectEgg", "OnCollectEgg" }, function(player)
        if player and isLocalPlayer(player) then incModCounter("PZCommunityRank_EggsCollected") end
    end, "Ovos coletados (evento)")
end

-- Leite produzido (B42: ordenha manual de animais)
-- Fix: a producao real acontece dentro de :milk() (chamada varias vezes por sessao
-- de ordenha via :update()), que pode terminar via forceStop() em vez do fluxo normal
-- complete()->perform() — o :perform() antigo podia nunca disparar mesmo com leite
-- de verdade produzido. Patch movido pra :milk(), medindo a queda real de leite no
-- animal (getMilkQuantity()) a cada chamada — so incrementa quando ha extracao real
-- (os retornos antecipados de :milk() por estresse/balde cheio/sem leite acontecem
-- ANTES da extracao, entao nunca reduzem a quantidade do animal).
local _milkPatched = false
pcall(function()
    require "TimedActions/Animals/ISMilkAnimal"
    if ISMilkAnimal and ISMilkAnimal.milk and not ISMilkAnimal._pzRankPatched then
        local origMilk = ISMilkAnimal.milk
        -- v2.27.0: conta LITROS (o que saiu do animal), nao chamadas. O jogo chama
        -- milk() varias vezes numa mesma ordenha (a cada timePerLiter em update()) e
        -- ate a v2.26.0 cada chamada somava 1 — valor inflado (44 mil em 8 runs).
        -- Chave nova (MilkLiters) pra nao herdar o valor antigo.
        ISMilkAnimal.milk = function(self)
            local before = nil
            pcall(function() if self.animal then before = self.animal:getData():getMilkQuantity() end end)
            local result = origMilk(self)
            if before ~= nil and self and self.character and isLocalPlayer(self.character) then
                pcall(function()
                    if not self.animal then return end
                    local liters = (tonumber(before) or 0) - (tonumber(self.animal:getData():getMilkQuantity()) or 0)
                    if liters <= 0 then return end
                    local md = self.character:getModData()
                    local total = (tonumber(md["PZCommunityRank_MilkLitersF"]) or 0) + liters
                    md["PZCommunityRank_MilkLitersF"] = total
                    md["PZCommunityRank_MilkLiters"]  = math.floor(total)
                end)
            end
            return result
        end
        ISMilkAnimal._pzRankPatched = true
        _milkPatched = true
        RankLog.info("Leite produzido: patch instalado.")
    end
end)
-- (fallback por evento removido na v2.27.0: OnPlayerMilkAnimal/OnMilkAnimal/
-- OnAnimalMilked nao existem no B42 — conferido contra LuaEventManager)
if not _milkPatched then
    RankLog.warn("Leite produzido: ISMilkAnimal indisponivel nesta build - stat ficara zerado.")
end

-- (Categorizacao de receitas — ceramica, forja, refeicoes, materiais, roupas,
-- armas, queijo, estacoes — consolidada em countCraftRecipe(), mais acima.
-- O handler antigo baseado em OnCraftRecipeCompleted/OnCraftResult foi removido
-- daqui: esse evento nunca existiu no B42, entao nunca rodava.)

-- Quilometros dirigidos (como MOTORISTA), pelo velocimetro do veiculo.
-- v2.27.0: ate a v2.26.0 somava distancia em tiles (supondo 500 tiles = 1 km) e a
-- cada ~10s fazia "total += floor(pendente); pendente = 0" — com pendente entre
-- 0,5 e 1 o floor dava 0 e o trecho era DESCARTADO (a 50 km/h, 10s = ~0,14 km).
-- Resultado real: 9 km somados em 5 runs. Agora integra getCurrentSpeedKmHour()
-- pelo tempo real de cada tick e guarda a fracao no ModData (nada se perde).
local _pendingKm = 0.0
local _kmSaveTick = 0
local KM_SAVE_INTERVAL = 600   -- grava no ModData a cada ~10s (60fps)
local KM_MAX_SPEED     = 300   -- km/h — descarta leitura absurda (glitch de fisica)

local function updateVehicleDistance()
    local ok, player = pcall(getPlayer)
    if not ok or not player then return end
    local vehOk, vehicle = pcall(function() return player:getVehicle() end)
    if vehOk and vehicle then
        local drvOk, driver = pcall(function() return vehicle:getDriver() end)
        if drvOk and driver == player then
            local spOk, speed = pcall(function() return vehicle:getCurrentSpeedKmHour() end)
            local dtOk, dt = pcall(function() return getGameTime():getRealworldSecondsSinceLastUpdate() end)
            speed = spOk and math.abs(tonumber(speed) or 0) or 0
            dt = dtOk and (tonumber(dt) or 0) or 0
            -- dt > 1s = pausa/carregamento: ignora pra nao somar distancia fantasma
            if speed > 0 and speed <= KM_MAX_SPEED and dt > 0 and dt <= 1 then
                _pendingKm = _pendingKm + speed * dt / 3600
            end
        end
    end

    _kmSaveTick = _kmSaveTick + 1
    if _kmSaveTick >= KM_SAVE_INTERVAL and _pendingKm > 0 then
        _kmSaveTick = 0
        local mdOk, md = pcall(function() return player:getModData() end)
        if mdOk and md then
            local total = (tonumber(md["PZCommunityRank_KmDrivenF"]) or tonumber(md["PZCommunityRank_KmDriven"]) or 0) + _pendingKm
            md["PZCommunityRank_KmDrivenF"] = total
            md["PZCommunityRank_KmDriven"]  = math.floor(total)
            _pendingKm = 0.0
        end
    end
end
addOptionalEvent("OnTick", updateVehicleDistance)

-- Cidades e bases militares visitadas (verificacao periodica de zonas do tile atual)
local _visitedCityZones = {}

-- Base Militar Secreta (objetivo "Operacao Base Militar", ao norte de Rosewood):
-- area das zonas SecretBase (superficie) + SecretLab (subsolo, z -1 a -17) do mapa
-- do B42 — media/maps/*/objects.lua: SecretBase x=5534 y=12437 138x92; SecretLab
-- de x=5513 a 5593, y=12411 a 12514. v2.27.0: deteccao por POSICAO (dados do jogo).
-- Antes era por palavra-chave ("mil"/"fort"/"base" no nome da zona ou comodo):
-- sq:getZone() devolve UMA zona por tile (quase nunca a ZombiesType da base) e
-- "base" casaria ate com "BaseballFan" — 0 em 100% das runs de producao.
local MILITARY_BASE_AREA = { x1 = 5513, y1 = 12411, x2 = 5672, y2 = 12529 }

local function checkZoneVisit()
    local ok, player = pcall(getPlayer)
    if not ok or not player then return end
    local sqOk, sq = pcall(function() return player:getCurrentSquare() end)
    if not sqOk or not sq then return end
    local mdOk, md = pcall(function() return player:getModData() end)
    if not mdOk or not md then return end

    -- Cidades visitadas (zona do tile atual)
    pcall(function()
        local zone = sq:getZone()
        if not zone then return end

        local zoneName, zoneType = "", ""
        pcall(function() zoneName = tostring(zone:getName() or "") end)
        pcall(function() zoneType = tostring(zone:getType() or "") end)
        local nl = zoneName:lower()
        local tl = zoneType:lower()

        -- Cidades (zona de tipo Town/City ou nome de cidade conhecida)
        if not _visitedCityZones[zoneName] then
            if tl:find("town", 1, true) or tl:find("city", 1, true) or
               nl:find("muldraugh", 1, true) or nl:find("rosewood", 1, true) or
               nl:find("west point", 1, true) or nl:find("riverside", 1, true) or
               nl:find("louisville", 1, true) or nl:find("march ridge", 1, true) or
               nl:find("ekron", 1, true) or nl:find("doe valley", 1, true) then
                _visitedCityZones[zoneName] = true
                md["PZCommunityRank_CitiesVisited"] = (tonumber(md["PZCommunityRank_CitiesVisited"]) or 0) + 1
                RankLog.info("Cidade visitada: " .. zoneName)
            end
        end

    end)

    -- Base militar: basta pisar uma vez na area (qualquer andar)
    pcall(function()
        if (tonumber(md["PZCommunityRank_MilitaryVisited"]) or 0) >= 1 then return end
        local x, y = player:getX(), player:getY()
        local a = MILITARY_BASE_AREA
        if x >= a.x1 and x <= a.x2 and y >= a.y1 and y <= a.y2 then
            md["PZCommunityRank_MilitaryVisited"] = 1
            RankLog.info(string.format("Base militar visitada: pos=(%d,%d)", math.floor(x), math.floor(y)))
        end
    end)
end

-- Poroes explorados: conta edificios unicos visitados no subsolo (z < 0)
-- DECLARADO ANTES do OnTick que o chama para evitar forward-reference nil
local function checkBasementVisit()
    local ok, player = pcall(getPlayer)
    if not ok or not player then return end
    local zOk, z = pcall(function() return player:getZ() end)
    if not zOk or not z or z >= 0 then return end
    local sqOk, sq = pcall(function() return player:getCurrentSquare() end)
    if not sqOk or not sq then return end
    -- bld:getDef():hashCode() — cadeia perigosa; getDef() chamado 2x no mesmo pcall.
    local bldId = nil
    pcall(function()
        local sqBldOk, bld = pcall(function() return sq:getBuilding() end)
        if not sqBldOk or not bld then return end
        local defOk, def = pcall(function() return bld:getDef() end)
        if not defOk or not def then return end
        local hashOk, hash = pcall(function() return def:hashCode() end)
        if hashOk and hash then bldId = tostring(hash) end
    end)
    if not bldId then return end
    local mdOk, md = pcall(function() return player:getModData() end)
    if not mdOk or not md then return end
    local tag = "|" .. bldId .. "|"
    if _basementCache[bldId] then return end
    _basementCache[bldId] = true
    md["PZCommunityRank_BasementSet"] = (md["PZCommunityRank_BasementSet"] or "") .. tag
    md["PZCommunityRank_BasementsExplored"] = (tonumber(md["PZCommunityRank_BasementsExplored"]) or 0) + 1
    RankLog.info("Porao explorado: bldId=" .. bldId)
end

local _zoneCheckTick = 0
local ZONE_CHECK_TICKS = 1800  -- ~30s a 60fps
addOptionalEvent("OnTick", function()
    _zoneCheckTick = _zoneCheckTick + 1
    if _zoneCheckTick >= ZONE_CHECK_TICKS then
        _zoneCheckTick = 0
        if not _isStartingUp then
            pcall(checkZoneVisit)
            pcall(checkBasementVisit)
        end
    end
end)

-- Água coletada (torneiras, pocos, coletores de chuva), em LITROS.
-- v2.26.0: ate a v2.25.5 isto escutava OnPlayerFillContainer/OnFillLiquidContainer
-- (nao existem no B42) e caia em OnFillContainer — que EXISTE, mas e o evento de
-- GERACAO DE LOOT em containers (server/Items/LootLog.lua), com (sala, tipo,
-- container) e nunca o jogador -> contador sempre 0.
-- Fix: patch em ISTakeWaterAction:transferFluid(amount) — por onde a agua sai da
-- fonte. Com self.item = enchendo um recipiente (conta); sem item = bebendo direto
-- da fonte (nao conta). Mede o que ENTROU de fato no recipiente (antes/depois) —
-- o valor pedido pode ser maior que o transferido quando a fonte esta acabando, e
-- a proxima atualizacao pede a diferenca de novo (somar o pedido contaria a mais).
-- Acumula fracao de litro e grava o total inteiro.
local _waterPatched = false
pcall(function()
    pcall(require, "TimedActions/ISTakeWaterAction")
    if ISTakeWaterAction and ISTakeWaterAction.transferFluid and not ISTakeWaterAction._pzRankPatched then
        local origTransfer = ISTakeWaterAction.transferFluid
        ISTakeWaterAction.transferFluid = function(self, amount)
            local fc, before = nil, nil
            pcall(function()
                if self and self.item and self.character and isLocalPlayer(self.character) then
                    fc = self.item:getFluidContainer()
                    if fc then before = fc:getAmount() end
                end
            end)
            local result = origTransfer(self, amount)
            pcall(function()
                if not fc or before == nil then return end
                local liters = (tonumber(fc:getAmount()) or 0) - (tonumber(before) or 0)
                if liters <= 0 then return end
                local mdOk, md = pcall(function() return self.character:getModData() end)
                if not mdOk or not md then return end
                local total = (tonumber(md["PZCommunityRank_WaterCollectedL"]) or 0) + liters
                md["PZCommunityRank_WaterCollectedL"] = total
                md["PZCommunityRank_WaterCollected"] = math.floor(total)
            end)
            return result
        end
        ISTakeWaterAction._pzRankPatched = true
        _waterPatched = true
        RankLog.info("Agua coletada: patch instalado (ISTakeWaterAction).")
    end
end)
if not _waterPatched then
    RankLog.warn("Agua coletada: ISTakeWaterAction indisponivel nesta build - stat ficara zerado.")
end

-- Rastros de animais seguidos (conquista "Rastreador: siga 50 rastros").
-- v2.27.0: ate a v2.26.0 escutava OnPlayerTrackAnimal/OnAnimalTrackFound/OnTrackAnimal
-- — nenhum existe no B42 (0 em 100% das runs). A acao real e examinar um rastro
-- encontrado: ISInspectAnimalTrackAction (client/TimedActions/Animal), criada pelo
-- menu de rastros (ISAnimalTracksMenu). Como fica em client/, pode ainda nao estar
-- carregada quando este arquivo roda: tenta agora e de novo no OnGameStart.
local _tracksPatched = false
local function patchAnimalTracks()
    if _tracksPatched then return end
    pcall(function()
        pcall(require, "TimedActions/Animal/ISInspectAnimalTrackAction")
        if ISInspectAnimalTrackAction and ISInspectAnimalTrackAction.perform
           and not ISInspectAnimalTrackAction._pzRankPatched then
            local origInspect = ISInspectAnimalTrackAction.perform
            ISInspectAnimalTrackAction.perform = function(self)
                local result = origInspect(self)
                if self and self.character and isLocalPlayer(self.character) then
                    incModCounter("PZCommunityRank_AnimalTracks")
                end
                return result
            end
            ISInspectAnimalTrackAction._pzRankPatched = true
            _tracksPatched = true
            RankLog.info("Rastros de animais: patch instalado (ISInspectAnimalTrackAction).")
        end
    end)
end
patchAnimalTracks()
if not _tracksPatched then
    addOptionalEvent("OnGameStart", function()
        patchAnimalTracks()
        if not _tracksPatched then
            RankLog.warn("Rastros de animais: ISInspectAnimalTrackAction indisponivel - stat ficara zerado.")
        end
    end)
end

-- v2.30.1: comando /rank removido - o B42 nao tem mais OnTryTalkInChat e o
-- "Gerar Rank" do menu de contexto (clique direito no mundo) faz o mesmo.

-- -- Atualizacao + validacao ao salvar / sair do mundo -----
-- B42: OnSave foi substituido por OnPostSave (dispara apos o save, inclusive ao sair para o menu).
pcall(function()
    Events.OnPostSave.Add(function()
        if _isStartingUp then return end
        RankLog.info("OnPostSave: disparando sync")
        local ok, player = pcall(getPlayer)
        if not ok or not player then return end
        if not isLocalPlayer(player) then return end
        if _isChallengeGame then
            local p2 = player
            pcall(function() checkDebugMode(p2) end)
            pcall(function() checkModViolation(p2) end)
            pcall(function() checkLocalMods(p2) end)
            pcall(function() checkPzopt(p2) end)
            pcall(function() checkAndDisqualify(p2) end)
        else
            pcall(function() RankSandbox.check(false) end)
        end
        safeSilentUpdate(player, 0)
    end)
end)

-- -- Atualizacao ao subir de nivel em qualquer skill --------
-- A assinatura do evento varia entre versoes do PZ; capturamos o player direto.
pcall(function()
    Events.LevelPerk.Add(function(...)
        if _isStartingUp then return end
        RankLog.info("LevelPerk: disparando sync")
        local ok, player = pcall(getPlayer)
        if not ok or not player then return end
        if not isLocalPlayer(player) then return end
        safeSilentUpdate(player, 0)
    end)
end)

-- ── Novos contadores PZRX8 ──────────────────────────────────────────────────

-- Portas abertas — B42.20 usa ISOpenCloseDoor (shared), nao ISOpenDoorAction.
-- A logica real esta em complete() (ToggleDoor); perform() e so cleanup.
local _doorPatched = false
pcall(function()
    require "TimedActions/ISOpenCloseDoor"
    if ISOpenCloseDoor and ISOpenCloseDoor.complete and not ISOpenCloseDoor._pzRankPatched then
        local orig = ISOpenCloseDoor.complete
        ISOpenCloseDoor.complete = function(self)
            local result = orig(self)
            if self and self.character and isLocalPlayer(self.character) then
                incModCounter("PZCommunityRank_DoorsOpened")
            end
            return result
        end
        ISOpenCloseDoor._pzRankPatched = true
        _doorPatched = true
        RankLog.info("Portas abertas: patch ISOpenCloseDoor.complete instalado.")
    end
end)
if not _doorPatched then
    addFirstAvailableEvent({ "OnDoorOpen", "OnOpenDoor" }, function(player)
        if player and isLocalPlayer(player) then incModCounter("PZCommunityRank_DoorsOpened") end
    end, "Portas abertas (evento)")
end

-- Dias sem enlatados: patch em ISEatFoodAction, flag persistida no ModData
local _eatFoodPatched = false
pcall(function()
    require "TimedActions/ISEatFoodAction"
    if ISEatFoodAction and ISEatFoodAction.perform and not ISEatFoodAction._pzRankPatched then
        local orig = ISEatFoodAction.perform
        ISEatFoodAction.perform = function(self)
            local result = orig(self)
            if result ~= false and self and self.character and isLocalPlayer(self.character) then
                pcall(function()
                    local item = self.item
                    if not item then return end
                    -- getEatType() retorna "Can"/"Candrink" para enlatados (API vanilla)
                    local isCanned = false
                    local eatOk, eatType = pcall(function() return tostring(item:getEatType() or "") end)
                    if eatOk and (eatType == "Can" or eatType == "Candrink") then
                        isCanned = true
                    end
                    -- fallback por nome caso getEatType nao esteja disponivel
                    if not isCanned then
                        local typeName = tostring(item:getType() or ""):lower()
                        local dispName = tostring(item:getDisplayName() or ""):lower()
                        if typeName:find("can", 1, true) or typeName:find("tin", 1, true) or
                           dispName:find("canned", 1, true) or dispName:find("enlatad", 1, true) then
                            isCanned = true
                        end
                    end
                    if isCanned then
                        local mdOk, md = pcall(function() return self.character:getModData() end)
                        if mdOk and md then md["PZCommunityRank_AteCannedToday"] = 1 end
                    end
                end)
            end
            return result
        end
        ISEatFoodAction._pzRankPatched = true
        _eatFoodPatched = true
        RankLog.info("Dias sem enlatados: patch instalado.")
    end
end)

-- Especies de animais criados/alimentados (B42.20: ISFeedAnimalFromHand substituiu ISFeedAnimal)
local _animalSpeciesPatched = false
pcall(function()
    require "TimedActions/Animals/ISFeedAnimalFromHand"
    if ISFeedAnimalFromHand and ISFeedAnimalFromHand.complete and not ISFeedAnimalFromHand._pzRankPatched then
        local orig = ISFeedAnimalFromHand.complete
        ISFeedAnimalFromHand.complete = function(self)
            local result = orig(self)
            if self and self.character and isLocalPlayer(self.character) and self.animal then
                pcall(function()
                    local animal = self.animal
                    local speciesOk, species = pcall(function()
                        if type(animal.getSpecies) == "function" then
                            return tostring(animal:getSpecies())
                        end
                        if type(animal.getType) == "function" then
                            return tostring(animal:getType())
                        end
                        return nil
                    end)
                    if not speciesOk or not species or species == "" or species == "nil" then return end
                    local mdOk, md = pcall(function() return self.character:getModData() end)
                    if not mdOk or not md then return end
                    local speciesId = species:lower()
                    local tag = "|" .. speciesId .. "|"
                    if not _animalSpeciesCache[speciesId] then
                        _animalSpeciesCache[speciesId] = true
                        md["PZCommunityRank_AnimalSpeciesSet"] = (md["PZCommunityRank_AnimalSpeciesSet"] or "") .. tag
                        md["PZCommunityRank_AnimalSpecies"] = (tonumber(md["PZCommunityRank_AnimalSpecies"]) or 0) + 1
                        RankLog.info("Nova especie de animal: " .. species)
                    end
                end)
            end
            return result
        end
        ISFeedAnimalFromHand._pzRankPatched = true
        _animalSpeciesPatched = true
        RankLog.info("Especies de animais: patch instalado.")
    end
end)
if not _animalSpeciesPatched then
    addFirstAvailableEvent({ "OnAnimalFed", "OnFeedAnimal" }, function(animal, player)
        if not player or not isLocalPlayer(player) then return end
        if not animal then return end
        pcall(function()
            local speciesOk, species = pcall(function()
                if type(animal.getSpecies) == "function" then return tostring(animal:getSpecies()) end
                return tostring(animal:getType())
            end)
            if not speciesOk or not species or species == "" then return end
            local mdOk, md = pcall(function() return player:getModData() end)
            if not mdOk or not md then return end
            local speciesId = species:lower()
            local tag = "|" .. speciesId .. "|"
            if not _animalSpeciesCache[speciesId] then
                _animalSpeciesCache[speciesId] = true
                md["PZCommunityRank_AnimalSpeciesSet"] = (md["PZCommunityRank_AnimalSpeciesSet"] or "") .. tag
                md["PZCommunityRank_AnimalSpecies"] = (tonumber(md["PZCommunityRank_AnimalSpecies"]) or 0) + 1
            end
        end)
    end, "Especies de animais (evento)")
end

-- -- Abates por arma (v2.29.0) -------------------------------------------
-- OnHitZombie guarda a arma do ULTIMO golpe do jogador em cada zumbi; no
-- OnZombieDead o abate vai para essa arma. Sem golpe registrado mas morto pelo
-- jogador (atropelado, fogo, empurrao) = "other". Tipos = WeaponCategory do B42.
local WEAPON_CATS = {
    { "AXE", "axe" }, { "SPEAR", "spear" }, { "LONG_BLADE", "longblade" },
    { "SMALL_BLADE", "smallblade" }, { "BLUNT", "blunt" }, { "SMALL_BLUNT", "smallblunt" },
    { "UNARMED", "unarmed" }, { "IMPROVISED", "improvised" },  -- improvisada por ultimo
}
local _lastHit      = {}
local _lastHitCount = 0

local function weaponInfo(weapon)
    if not weapon then return { ft = "Base.BareHands", cat = "unarmed" } end
    local ft, cat
    pcall(function() ft = weapon:getFullType() end)
    pcall(function()
        if weapon:isRanged() then cat = "firearm"; return end
        local si = weapon:getScriptItem()
        for _, c in ipairs(WEAPON_CATS) do
            local wc = WeaponCategory[c[1]]
            if wc and si:containsWeaponCategory(wc) then cat = c[2]; return end
        end
    end)
    return { ft = ft, cat = cat or "other" }
end

pcall(function()
    Events.OnHitZombie.Add(function(zombie, wielder, bodyPart, weapon)
        pcall(function()
            if not zombie or not wielder or not isLocalPlayer(wielder) then return end
            if _lastHitCount > 500 then _lastHit = {}; _lastHitCount = 0 end
            if not _lastHit[zombie] then _lastHitCount = _lastHitCount + 1 end
            _lastHit[zombie] = weaponInfo(weapon)
        end)
    end)
end)

local function recordWeaponKill(zombie)
    local hit = _lastHit[zombie]
    if hit then
        _lastHit[zombie] = nil
        _lastHitCount = math.max(0, _lastHitCount - 1)
    end
    local player = getPlayer()
    if not player or not isLocalPlayer(player) then return end
    if not hit then
        local byOk, by = pcall(function() return zombie:getAttackedBy() end)
        if not byOk or by ~= player then return end
        hit = { cat = "other" }
    end
    local md = player:getModData()
    local ck = "PZCommunityRank_WK_" .. hit.cat
    md[ck] = (tonumber(md[ck]) or 0) + 1
    if hit.ft and hit.ft:match("^[%w_%.]+$") then
        local tk = "PZCommunityRank_WT_" .. hit.ft
        if not md[tk] then
            md["PZCommunityRank_WTSet"] = (md["PZCommunityRank_WTSet"] or "") .. "|" .. hit.ft .. "|"
        end
        md[tk] = (tonumber(md[tk]) or 0) + 1
    end
end

-- -- Atualizacao ao matar um zumbi (debounce: 1 sync a cada 5 kills) --
pcall(function()
    Events.OnZombieDead.Add(function(zombie)
        if _isStartingUp then return end
        _killsSinceSync = _killsSinceSync + 1
        pcall(recordWeaponKill, zombie)

        -- Acumula kill na célula de grid do jogador (heatmap)
        local ok2, player2 = pcall(getPlayer)
        if ok2 and player2 and isLocalPlayer(player2) then
            pcall(incHeatmapKill, player2)
        end

        if _killsSinceSync < KILLS_PER_SYNC then return end
        _killsSinceSync = 0
        RankLog.info("OnZombieDead: " .. KILLS_PER_SYNC .. " kills - disparando sync")
        local ok, player = pcall(getPlayer)
        if not ok or not player then return end
        if not isLocalPlayer(player) then return end
        safeSilentUpdate(player, 0)
    end)
end)

-- -- Marca de "mod ativo" a cada 10 min de jogo -------------
-- So grava no ModData (sem sync nem arquivo): o proximo save leva o valor atualizado.
pcall(function()
    Events.EveryTenMinutes.Add(function()
        if _isStartingUp or not _isChallengeGame then return end
        local ok, player = pcall(getPlayer)
        if not ok or not player or not isLocalPlayer(player) then return end
        pcall(markModAlive, player)
    end)
end)

-- -- Atualizacao a cada novo dia no jogo --------------------
pcall(function()
    Events.EveryDays.Add(function()
        if _isStartingUp then return end
        RankLog.info("EveryDays: novo dia - disparando sync")
        local ok, player = pcall(getPlayer)
        if not ok or not player then return end
        if not isLocalPlayer(player) then return end
        -- Atualiza contador de dias sem enlatados
        pcall(function()
            local mdOk, md = pcall(function() return player:getModData() end)
            if not mdOk or not md then return end
            if md["PZCommunityRank_AteCannedToday"] == 1 then
                md["PZCommunityRank_DaysNoCanned"] = 0
            else
                md["PZCommunityRank_DaysNoCanned"] = (tonumber(md["PZCommunityRank_DaysNoCanned"]) or 0) + 1
            end
            md["PZCommunityRank_AteCannedToday"] = 0
        end)
        if _isChallengeGame then
            local p2 = player
            pcall(function() checkDebugMode(p2) end)
            pcall(function() checkModViolation(p2) end)
            pcall(function() checkLocalMods(p2) end)
            pcall(function() checkPzopt(p2) end)
            pcall(function() checkAndDisqualify(p2) end)
        end
        safeSilentUpdate(player, 0)
    end)
end)

-- -- Verificacao + correcao periodica do desafio (~5 min) ---
-- Para jogos de desafio: verifica o sandbox e aplica correcoes se necessario,
-- depois sincroniza o arquivo. Garante que alteracoes externas (outros mods,
-- configuracoes manuais) sejam revertidas automaticamente.
local _spiffoCheckTick = 0
local SPIFFO_CHECK_TICKS = 300  -- ~5 segundos a 60fps

Events.OnTick.Add(function()
    -- Verificacao rapida de visita a Spiffo (a cada ~5s, independente do ciclo principal)
    _spiffoCheckTick = _spiffoCheckTick + 1
    if _spiffoCheckTick >= SPIFFO_CHECK_TICKS then
        _spiffoCheckTick = 0
        if not _isStartingUp then
            pcall(checkSpiffoVisit)
        end
    end

    _periodicTick = _periodicTick + 1
    if _periodicTick < PERIODIC_TICKS then return end
    _periodicTick = 0

    if _isStartingUp then return end

    local ok, player = pcall(getPlayer)
    if not ok or not player then return end
    if not isLocalPlayer(player) then return end

    if _isChallengeGame then
        RankLog.info("Periodic: ~5 min - verificando preset completo do desafio")
        local capturedPlayer = player
        pcall(function() checkDebugMode(capturedPlayer) end)
        pcall(function() checkModViolation(capturedPlayer) end)
        pcall(function() checkLocalMods(capturedPlayer) end)
        pcall(function() checkPzopt(capturedPlayer) end)
        local presetOk = false
        pcall(function() presetOk = checkAndDisqualify(capturedPlayer) end)
        if not presetOk then
            RankLog.warn("Periodic: violacoes corrigidas" ..
                (_sandboxViolationDetected and " - jogador DESCLASSIFICADO." or "."))
        end
    else
        RankLog.info("Periodic: ~5 min - disparando sync")
    end

    -- Atualiza pico de horas sem dormir a cada ciclo periódico
    pcall(updateHoursWithoutSleep)

    -- Registra posição atual como base (usada no heatmap)
    pcall(recordHeatmapBase, player)

    safeSilentUpdate(player, 0)
end)

-- -- Tela de morte: desabilita "Criar Novo Personagem" no desafio Brasileirao --
-- ISPostDeathUI.prerender seta buttonRespawn:setVisible() a cada frame.
-- Sobrescrevemos apos o original rodar e forcamos o botao invisivel quando
-- PZCommunityRank_IsChallenge = true no ModData do jogador.
-- O resultado e cacheado no objeto (self._rankIsChallengeGame) para evitar
-- lookup de ModData a cada frame — o valor nao muda durante a sessao de morte.
pcall(function()
    if not ISPostDeathUI then return end
    local _origPrerender = ISPostDeathUI.prerender
    ISPostDeathUI.prerender = function(self)
        pcall(function() _origPrerender(self) end)
        if not self.buttonRespawn then return end
        -- buttonRespawn:isVisible() pode lançar RuntimeException — pcall obrigatório.
        -- Roda todo frame na tela de morte; uma falha sem pcall desregistraria o handler.
        local visOk, vis = pcall(function() return self.buttonRespawn:isVisible() end)
        if not visOk or not vis then return end
        if self._rankIsChallengeGame == nil then
            local ok2, player = pcall(function() return getSpecificPlayer(self.playerIndex or 0) end)
            self._rankIsChallengeGame = ok2 and isBrasileiraoGame(player) or false
        end
        if self._rankIsChallengeGame then
            pcall(function() self.buttonRespawn:setVisible(false) end)
        end
    end
    RankLog.info("ISPostDeathUI: patch instalado - botao Criar Novo Personagem desabilitado no desafio.")
end)

RankLog.info("Mod carregado - B42.20+ | v2.37.0 | storage: " .. (RankStorage.usingModStorage() and "mod_storage" or "Lua"))
