-- omwcompat.runtime: hosts unmodified OpenMW GLOBAL, object-attached (NPC, CREATURE, ACTOR,
-- CONTAINER, DOOR, LIGHT, ACTIVATOR), CUSTOM (GameObject:addScript) and PLAYER Lua scripts
-- inside MWSE.
-- See DESIGN.md (hybrid architecture, runtime first) and docs/RUNTIME.md.
-- MIT, Copyright (c) 2026 dej (dejunai). Built with Grok Bot.
local util = require("omwcompat.util")
local serial = require("omwcompat.serial")
local objects = require("omwcompat.objects")
local settings = require("omwcompat.settings")
local conversions = require("omwcompat.conversions")
local actors = require("omwcompat.actors")
local timing = require("omwcompat.timing")
local guards = require("omwcompat.guards")
local player = require("omwcompat.player")

local RT = { VERSION = "0.6.0", API_REVISION = 70, PROBE_API_REVISION = 100 }
local LOCAL_FLAG_NAMES
objects.init(RT)
settings.init(RT)
actors.init(RT, objects)
guards.init(RT, objects)
player.init(RT, objects)
objects.controlsOf = actors.controlsOf
-- 0.5.3: anything that can change what nearby.* returns drops the cached lists
objects.worldChanged = actors.invalidateNearby
timing.version = RT.VERSION
timing.guardStats = function()
    local out = {}
    for _, st in pairs(guards.stats) do
        out[#out + 1] = { mod = st.mod, script = st.script, dedupeSkipped = st.dedupeSkipped,
            shiftRevisits = st.shiftRevisits, nextRestarts = st.nextRestarts }
    end
    table.sort(out, function(a, b) return a.mod .. a.script < b.mod .. b.script end)
    return out
end
RT.timing = timing
RT.guards = guards
RT.getTimings = timing.snapshot

local mods = {}            -- registered mods, in registration order
local state = {
    ready = false,         -- scripts instantiated for the current save
    simTime = 0,
    frame = 0,
    nextFrame = {},        -- functions to run at the start of the next enterFrame
    activeQueue = {},      -- GameObjects waiting for onObjectActive
    activeQueued = {},
    activation = nil,      -- current activation context (R3)
    passthrough = {},      -- refs whose next activation goes straight to vanilla
    generated = {},        -- generated record id -> requested model (R4 + parity)
    offCopies = {},        -- generated light id -> true when the draft asked for isOffByDefault (saved)
    draftRecords = {},     -- 0.5.5: "<mod>|<draft>" -> generated off copy record id, so an identical draft finds its record again (saved)
    idCounter = 0,
    meshmap = {},          -- normalized long model path -> short alias (R4)
    tombs = {},            -- content ref id -> true while removed by a script (R1)
    localActive = {},      -- object id -> { key, self, scripts } for objects with local scripts in an active cell
    attached = {},         -- object id -> { { mod, path, initData } } CUSTOM scripts added with addScript (saved)
    playerInst = nil,      -- the player's local-script instance (PLAYER scripts and scripts added to the player)
    inFrame = false,       -- true while frameWork runs (objects.lua caches positions per frame then)
    posGen = 0,            -- bumped by every teleport (drops the per-frame position cache)
}
RT._state = state

---------------------------------------------------------------- logging
-- MWSE.log gets only initialization lines (the version banner, a pointer to this
-- file, and one "registered <mod> (N scripts)" line per mod). Everything else
-- (warnings, errors, stub counts, sound-gate notices, BUILT_FOR notes, debug,
-- and hosted scripts' print()) goes to Data Files/MWSE/logs/omwcompat.log.
-- io.open relative paths resolve from the Morrowind install root, which is MWSE's
-- cwd; Data Files/MWSE/ already holds lib/, mods/ and config/, so logs/ sits
-- beside them and is not overwritten when Vortex deploys the library folder.
RT.LOG_PATH = "Data Files/MWSE/logs/omwcompat.log"
RT.LOG_PREV = "Data Files/MWSE/logs/omwcompat.log.prev"

local warned = {}
local capture            -- a list while omwcompat.diag.capture runs a probe: library-log lines go here instead
local errCount = timing.errors   -- where -> count; shared with timing snapshots
local logFile, logOpened, logFallback, logOpenError
local announced = false

local function closeLog()
    local prev = logFile
    if mwse and mwse._omwcompatLogFile then
        prev = prev or mwse._omwcompatLogFile
        mwse._omwcompatLogFile = nil
    end
    logFile = nil
    if prev then pcall(function() prev:flush(); prev:close() end) end
end

local function ensureDir(dir)
    local okL, lfs = pcall(require, "lfs")
    if not okL or not lfs or not lfs.mkdir then return nil, "lfs.mkdir is not available" end
    local acc = ""
    for part in dir:gmatch("[^/\\]+") do
        acc = acc == "" and part or (acc .. "/" .. part)
        if lfs.attributes(acc, "mode") ~= "directory" then
            local made, err = lfs.mkdir(acc)
            if not made and lfs.attributes(acc, "mode") ~= "directory" then
                return nil, err or ("cannot create " .. acc)
            end
        end
    end
    return true
end

-- Returns nil on success, or an error string and sets logFallback.
-- Keeps one previous copy (omwcompat.log.prev). Used at session start and by tests.
function RT.openLibraryLog()
    closeLog()
    logOpened, logFallback, logOpenError = true, false, nil
    local dir = RT.LOG_PATH:match("^(.+)/[^/]+$")
    local ok, err = ensureDir(dir)
    if not ok then
        logFallback, logOpenError = true, err
        return err
    end
    local okL, lfs = pcall(require, "lfs")
    if okL and lfs and lfs.attributes(RT.LOG_PATH, "mode") == "file" then
        pcall(os.remove, RT.LOG_PREV)
        pcall(os.rename, RT.LOG_PATH, RT.LOG_PREV)
    end
    local f, oerr = io.open(RT.LOG_PATH, "w")
    if not f then
        logFallback, logOpenError = true, oerr or "open failed"
        return logOpenError
    end
    logFile = f
    if mwse then mwse._omwcompatLogFile = f end
    return nil
end

local function writeLib(line)
    if capture then capture[#capture + 1] = line; return end
    if not logOpened then
        local err = RT.openLibraryLog()
        if logFile then
            logFile:write(os.date("%Y-%m-%d %H:%M:%S") .. "  [omwcompat " .. RT.VERSION .. "] session start", "\n")
            logFile:flush()
        else
            logOpenError = logOpenError or err
        end
    end
    if logFile then
        logFile:write(os.date("%Y-%m-%d %H:%M:%S") .. "  " .. line, "\n")
        logFile:flush()
    else
        mwse.log("%s", line)
    end
end

-- Public hook used by generated main.lua (omw2mwse 0.3.2+):
--   (omwcompat.note or mwse.log)(fmt, ...).
-- Older main.lua files still call mwse.log for the BUILT_FOR mismatch; re-convert
-- to move that line into the library log. A missing-runtime error stays on MWSE.log
-- because this library never loaded.
function RT.note(fmt, ...)
    writeLib(string.format(fmt, ...))
end
function RT.log(fmt, ...)
    if not RT.debug then return end
    writeLib("[omwcompat] " .. string.format(fmt, ...))
end
function RT.warn(fmt, ...)
    writeLib("[omwcompat] WARNING: " .. string.format(fmt, ...))
end
function RT.warnOnce(key, fmt, ...)
    local seen = capture and capture.seen or warned
    if seen[key] then return end
    seen[key] = true
    RT.warn(fmt, ...)
end
-- diag.capture only (diagnostics, see diag.lua): route library-log lines into `list`, or back to the file with nil
function RT._setCapture(list) local prev = capture; capture = list; return prev end
function RT.logFallback() return logFallback end
function RT.logOpenError() return logOpenError end

-- One-time MWSE.log banner and pointer. Further messages go to the library log
-- (or stay on MWSE.log if the file could not be opened).
local function announce()
    if announced then return end
    announced = true
    if not logOpened then
        local err = RT.openLibraryLog()
        if logFile then
            logFile:write(os.date("%Y-%m-%d %H:%M:%S") .. "  [omwcompat " .. RT.VERSION .. "] session start", "\n")
            logFile:flush()
        else
            logOpenError = logOpenError or err
        end
    end
    mwse.log("[omwcompat %s] loaded", RT.VERSION)
    if logFallback then
        mwse.log("[omwcompat %s] could not open %s (%s); further messages go to MWSE.log",
            RT.VERSION, RT.LOG_PATH, tostring(logOpenError or "unknown"))
    else
        mwse.log("[omwcompat %s] library log: %s", RT.VERSION, RT.LOG_PATH)
    end
end
RT.announce = announce

-- The first error of each `where` is logged with a traceback; errors 2-5 with the message
-- only; later ones are just counted (timing snapshots carry the counts). A traceback is
-- built only for the first error of a `where`, so a handler that fails every frame stays cheap.
local function reportError(where, err)
    local n = (errCount[where] or 0) + 1
    errCount[where] = n
    if n <= 5 then
        writeLib(string.format("[omwcompat] ERROR in %s: %s", where, tostring(err)))
        if n == 5 then writeLib(string.format("[omwcompat] (further errors in %s suppressed; they are counted)", where)) end
    end
end
local currentWhere
local function onError(e)
    if errCount[currentWhere] then return e end   -- seen before: no traceback
    return debug.traceback(e, 2)
end
local function safecall(where, f, ...)
    local prev = currentWhere
    currentWhere = where
    local ok, a, b = xpcall(f, onError, ...)
    currentWhere = prev
    if not ok then reportError(where, a); return false end
    return true, a, b
end
RT.safecall = safecall

function RT.generatedModel(id) return id and state.generated[id] or nil end
function RT.activationContext() return state.activation end
function RT.defer(fn) state.nextFrame[#state.nextFrame + 1] = fn end

---------------------------------------------------------------- path helpers
local function normMesh(p)
    p = p:gsub("\\", "/"):lower()
    p = p:gsub("^/+", "")
    p = p:gsub("^meshes/", "")
    return p
end
RT.normMesh = normMesh

local function dataPath(vpath)
    -- OpenMW VFS paths are relative to the data directories; MWSE's cwd is the
    -- Morrowind install folder, so loose files live under "Data Files/".
    return "Data Files/" .. vpath:gsub("\\", "/")
end

---------------------------------------------------------------- timers
local timers = {}  -- { kind="sim"|"game"|"real", at=number, script=S, name=?, fn=?, arg=? }
local function now(kind)
    if kind == "game" then return RT.gameTime() end
    if kind == "real" then return os.clock() end
    return state.simTime
end
local function addTimer(t) timers[#timers + 1] = t end
local localStillActive   -- defined with the local-script code below
local timerPerf = { fired = 0, skippedInactive = 0 }
RT.timerPerf = timerPerf
local function tickTimers()
    local n = #timers
    if n == 0 then return end
    -- 0.5.3: most frames nothing is due; find that out without building two new lists every frame
    local sim, any = state.simTime, false
    for i = 1, n do
        local t = timers[i]
        if (t.script and t.script.dead) or (t.kind == "sim" and sim >= t.at) or (t.kind ~= "sim" and now(t.kind) >= t.at) then
            any = true
            break
        end
    end
    if not any then return end
    local due, keep = {}, {}
    for _, t in ipairs(timers) do
        if t.script and t.script.dead then
            -- local script detached: its timers were saved with it or dropped
        elseif now(t.kind) >= t.at then due[#due + 1] = t else keep[#keep + 1] = t end
    end
    if #due == 0 then return end
    timers = keep
    table.sort(due, function(a, b) return a.at < b.at end)
    for _, t in ipairs(due) do
        local fn = t.fn
        if not fn and t.name then
            fn = t.script.callbacks[t.name]
            if not fn then RT.warn("timer callback '%s' not registered in %s", t.name, t.script.path) end
        end
        local S = t.script
        if fn and S and S.inst and not S.dead and not localStillActive(S.inst) then
            -- 0.5.3: local scripts are checked for "still in the world" a few times a second
            -- (RT.updateLocals); a timer of one whose object went away since is not run
            timerPerf.skippedInactive = timerPerf.skippedInactive + 1
            fn = nil
        end
        if fn and S and not S.dead then
            timerPerf.fired = timerPerf.fired + 1
            -- timed like engine handlers, so timer-driven scripts show up in the timing line
            RT.callHandler(S, "timer", fn, t.arg)
        elseif fn and not S then
            safecall("timer", fn, t.arg)
        end
    end
end

local function makeAsync(S)
    local A = {}
    local CB = {}
    function A:registerTimerCallback(name, fn)
        S.callbacks[name] = fn
        return setmetatable({ _name = name }, CB)
    end
    function A:callback(fn) return fn end
    local function saved(kind, delay, cb, arg)
        if type(cb) ~= "table" or getmetatable(cb) ~= CB then
            error("callback must be created with async:registerTimerCallback", 3)
        end
        addTimer({ kind = kind, at = now(kind) + delay, script = S, name = cb._name, arg = arg })
    end
    local function unsaved(kind, delay, fn)
        addTimer({ kind = kind, at = now(kind) + delay, script = S, fn = fn })
    end
    function A:newSimulationTimer(d, cb, arg) saved("sim", d, cb, arg) end
    function A:newGameTimer(d, cb, arg) saved("game", d, cb, arg) end
    function A:newUnsavableSimulationTimer(d, fn) unsaved("sim", d, fn) end
    function A:newUnsavableGameTimer(d, fn) unsaved("game", d, fn) end
    function A:newRealTimer(d, cb, arg) unsaved("real", d, function() local f = S.callbacks[cb._name]; if f then f(arg) end end) end
    function A:newUnsavableRealTimer(d, fn) unsaved("real", d, fn) end
    return A
end

---------------------------------------------------------------- time
function RT.gameTime()
    local wc = tes3.worldController
    if not wc then return 0 end
    local days = wc.daysPassed and wc.daysPassed.value or 0
    local hour = wc.hour and wc.hour.value or 0
    return (days * 24 + hour) * 3600
end

---------------------------------------------------------------- events (sendGlobalEvent)
local eventQueue = {}
local localEventQueue = {}
-- Built-in local events OpenMW's own scripts handle (documented in "Events", 0.51): they run
-- after the mod's handlers (built-in scripts are attached first), unless a handler returned false.
--   ShowMessage {message} to the player -> tes3.messageBox (as ui.showMessage)
--   Unequip {item | slot} to an actor   -> mobile:unequip
--   PlaySound3d {sound | file, options} -> core.sound.playSound3d / playSoundFile3d on the object
local BUILTIN_LOCAL = {}
function BUILTIN_LOCAL.ShowMessage(ref, data)
    if ref ~= tes3.player or type(data) ~= "table" or data.message == nil then return end
    tes3.messageBox(tostring(data.message))
end
function BUILTIN_LOCAL.Unequip(ref, data)
    local mob = ref.mobile
    if not mob or type(data) ~= "table" then return end
    local w = objects.wrap(ref)
    local item = data.item
    if item == nil and data.slot ~= nil then item = actors.getEquipment(w, data.slot) end
    local id = type(item) == "string" and item:lower() or (type(item) == "table" and item.recordId) or nil
    if id and actors.hasEquipped(w, id) then mob:unequip({ item = id }) end
end
function BUILTIN_LOCAL.PlaySound3d(ref, data)
    if type(data) ~= "table" then return end
    local snd = player.soundModule(function(_, t) return t end)
    if data.file then snd.playSoundFile3d(data.file, objects.wrap(ref), data.options)
    elseif data.sound then snd.playSound3d(data.sound, objects.wrap(ref), data.options) end
end
RT.BUILTIN_LOCAL = BUILTIN_LOCAL

local function deliverLocalEvents()
    if #localEventQueue == 0 then return end
    local q = localEventQueue
    localEventQueue = {}
    for _, ev in ipairs(q) do
        local inst = state.localActive[ev.key]
        local stopped = false
        for i = #(inst and inst.scripts or {}), 1, -1 do
            local S = inst.scripts[i]
            local h = S.eventHandlers and S.eventHandlers[ev.name]
            if h then
                local ok, r = safecall(S.path .. " event " .. ev.name, h, ev.data)
                if ok and r == false then stopped = true; break end
            end
        end
        local b = BUILTIN_LOCAL[ev.name]
        if b and not stopped then
            local ref = objects.refOf(objects.fromId(ev.key))
            if ref then safecall("built-in event " .. ev.name, b, ref, ev.data) end
        elseif not inst and not b then
            RT.log("event %s for inactive object %s dropped", ev.name, tostring(ev.key))
        end
    end
end
function RT.sendLocalEvent(obj, name, data)
    local key = rawget(obj, "_id")
    if not key or rawget(obj, "_limbo") then return end
    localEventQueue[#localEventQueue + 1] = { key = key, name = name, data = data }
end
local function deliverEvents()
    deliverLocalEvents()
    if #eventQueue == 0 then return end
    local q = eventQueue
    eventQueue = {}
    for _, ev in ipairs(q) do
        local handlers = {}
        for _, m in ipairs(mods) do
            for _, S in ipairs(m.scripts) do
                local h = S.eventHandlers and S.eventHandlers[ev.name]
                if h then handlers[#handlers + 1] = { S, h } end
            end
        end
        local stopped = false
        for i = #handlers, 1, -1 do
            local ok, r = safecall(handlers[i][1].path .. " event " .. ev.name, handlers[i][2], ev.data)
            if ok and r == false then stopped = true; break end
        end
        -- 0.6.0: built-in global events (OpenMW's own global scripts handle them after the mods')
        if ev.name == "CommitCrime" and not stopped and type(ev.data) == "table" then
            safecall("built-in event CommitCrime", RT.crimesInterface.commitCrime, ev.data.player, ev.data)
        end
    end
end

---------------------------------------------------------------- module construction
local function unsupportedProxy(modname, t, fallback)
    return setmetatable(t, {
        __index = function(_, k)
            if fallback then
                local v = fallback[k]
                if v ~= nil then return v end
            end
            RT.warnOnce(modname .. "." .. tostring(k), "%s.%s is not supported by omwcompat %s", modname, tostring(k), RT.VERSION)
            return nil
        end,
    })
end

local function playerObject()
    return tes3.player and objects.wrap(tes3.player) or nil
end

local function weatherInfo(w)
    if not w then return nil end
    local names = { [0] = "Clear", "Cloudy", "Foggy", "Overcast", "Rain", "Thunderstorm", "Ashstorm", "Blight", "Snow", "Blizzard" }
    local idx = w.index
    local name = names[idx] or w.name
    return { name = name, recordId = name and name:lower() or nil, index = idx, scriptId = name }
end

-- openmw.types is the types table itself (mods iterate it with pairs); unknown keys warn once
function RT.typesModule()
    local types = objects.types
    if not getmetatable(types) then
        setmetatable(types, { __index = function(_, k)
            RT.warnOnce("openmw.types." .. tostring(k), "openmw.types.%s is not supported by omwcompat %s", tostring(k), RT.VERSION)
            return nil
        end })
    end
    return types
end

local loadHosted
local function buildModules(m, S)
    local types = objects.types
    local core = unsupportedProxy("openmw.core", {
        API_REVISION = RT.API_REVISION,
        getGameTime = RT.gameTime,
        getSimulationTime = function() return state.simTime end,
        getSimulationTimeScale = function() return 1 end,
        getGameTimeScale = function() local ts = tes3.findGlobal and tes3.findGlobal("timescale"); return ts and ts.value or 30 end,
        getRealTime = function() return os.clock() end,
        isWorldPaused = function() return tes3.menuMode() end,
        sendGlobalEvent = function(name, data) eventQueue[#eventQueue + 1] = { name = name, data = data } end,
        getGMST = function(name) local g = tes3.findGMST(name); return g and g.value or nil end,
        l10n = function(ctx) return settings.l10n(m, ctx) end,
        quit = function() RT.warnOnce("core.quit", "core.quit ignored") end,
        contentFiles = {
            has = function(name) return tes3.isModActive(name) end,
            indexOf = function() return nil end,
            list = {},
        },
        sound = player.soundModule(unsupportedProxy),
        factions = actors.factionsModule(),
        weather = {
            getCurrent = function(cell)
                local wc = tes3.worldController and tes3.worldController.weatherController
                if cell and not cell.hasSky then return nil end
                return wc and weatherInfo(wc.currentWeather) or nil
            end,
            getNext = function(cell)
                local wc = tes3.worldController and tes3.worldController.weatherController
                if cell and not cell.hasSky then return nil end
                return wc and weatherInfo(wc.nextWeather) or nil
            end,
            -- OpenMW: transition factor of the current weather (1 -> 0 while blending
            -- towards next); MWSE transitionScalar runs 0 -> 1. Open question Q7.
            getTransition = function(cell)
                local wc = tes3.worldController and tes3.worldController.weatherController
                if not wc or not wc.nextWeather then return nil end
                if cell and not cell.hasSky then return nil end
                return 1 - (wc.transitionScalar or 0)
            end,
        },
    })

    local world = unsupportedProxy("openmw.world", {
        createObject = function(recordId, count)
            if type(recordId) ~= "string" then error("createObject: recordId must be a string", 2) end
            if not tes3.getObject(recordId) then error("createObject: unknown record " .. recordId, 2) end
            return objects.limbo(recordId, count or 1)
        end,
        createRecord = function(draft) return RT.createRecord(m, draft) end,
        getCellByName = function(name) return objects.cellOf(tes3.getCell({ id = name })) end,
        getCellById = function(id) return objects.cellOf(tes3.getCell({ id = id })) end,
        getExteriorCell = function(x, y) return objects.cellOf(tes3.getCell({ x = x, y = y })) end,
        getGameTime = RT.gameTime,
        getSimulationTime = function() return state.simTime end,
        isWorldPaused = function() return tes3.menuMode() end,
        mwscript = setmetatable({ getGlobalScript = RT.getGlobalScript, getGlobalVariables = RT.getGlobalVariables },
            { __index = function(_, k)
            error("omwcompat: openmw.world.mwscript." .. tostring(k) .. " is not supported (MVP)", 2)
        end }),
    })
    -- dynamic fields
    local wmt = getmetatable(world)
    local wIndex = wmt.__index
    wmt.__index = function(t, k)
        if k == "players" then local p = playerObject(); return { p } end
        if k == "activeActors" then
            local out = {}
            for _, cell in ipairs(tes3.getActiveCells() or {}) do
                for ref in cell:iterateReferences({ tes3.objectType.npc, tes3.objectType.creature }) do
                    if not ref.disabled and not ref.deleted then out[#out + 1] = objects.wrap(ref) end
                end
            end
            local p = playerObject(); if p then table.insert(out, 1, p) end
            return out
        end
        if k == "cells" then
            local out = {}
            for _, c in ipairs(tes3.getActiveCells() or {}) do out[#out + 1] = objects.cellOf(c) end
            return out
        end
        return wIndex(t, k)
    end

    local vfs = unsupportedProxy("openmw.vfs", {
        open = function(path)
            local f = io.open(dataPath(path), "rb")
            if f then return f end
            return nil, "omwcompat: " .. path .. " not found as a loose file (BSA contents are not readable)"
        end,
        fileExists = function(path)
            return tes3.getFileExists(path:gsub("/", "\\")) or false
        end,
        pathsWithPrefix = function(prefix)
            local out = {}
            local base = dataPath(prefix)
            local dir = base:match("^(.*)/") or base
            local okL, lfs = pcall(require, "lfs")
            if okL and lfs and lfs.attributes(dir, "mode") == "directory" then
                for f in lfs.dir(dir) do
                    local p = (prefix:match("^(.*)/") or prefix) .. "/" .. f
                    if f ~= "." and f ~= ".." and p:lower():sub(1, #prefix) == prefix:lower() then out[#out + 1] = p:lower() end
                end
            end
            local i = 0
            return function() i = i + 1; return out[i] end
        end,
        lines = function(path)
            local f = io.open(dataPath(path), "r")
            if not f then error("file not found: " .. path, 2) end
            return f:lines()
        end,
    })

    local storage = unsupportedProxy("openmw.storage", {
        globalSection = function(name) return settings.section(name, m, S, S.probe) end,
        playerSection = function(name) return settings.section(name, m, S, S.probe) end,
        allPlayerSections = function() return m.storage end,
        LIFE_TIME = { Persistent = 0, GameSession = 1, Temporary = 2 },
    })

    local calendar = unsupportedProxy("openmw_aux.calendar", {
        gameTime = RT.gameTime,
        formatGameTime = function(fmt, t)
            t = t or RT.gameTime()
            return os.date("!" .. (fmt or "%H:%M"), math.floor(t))
        end,
        monthName = function(i) return tostring(i) end, -- stub
        daysInWeek = 7,
    })

    local function mapFilter(arr, f)
        local vals, scores = {}, {}
        for i = 1, #arr do
            local v = arr[i]
            local sc = f(v)
            if sc then vals[#vals + 1] = v; scores[#vals] = sc end
        end
        return vals, scores
    end
    local auxUtil = unsupportedProxy("openmw_aux.util", {
        deepToString = function(v, d)
            local ok, s = pcall(serial.encode, v, function(o) return o.id end)
            return ok and s or tostring(v)
        end,
        -- documented OpenMW contracts: mapFilter/mapFilterSort -> (values, scores) with
        -- falsy scores dropped (sorted ascending for mapFilterSort); findMinScore ->
        -- (element, score, index); callEventHandlers(nil) -> false.
        callEventHandlers = function(handlers, ...)
            if not handlers then return false end
            for i = #handlers, 1, -1 do if handlers[i](...) == false then return true end end
            return false
        end,
        callMultipleEventHandlers = function(lists, ...)
            for _, handlers in ipairs(lists) do
                for i = #handlers, 1, -1 do if handlers[i](...) == false then return true end end
            end
            return false
        end,
        mapFilter = mapFilter,
        mapFilterSort = function(arr, f)
            local vals, scores = mapFilter(arr, f)
            local order = {}
            for i = 1, #vals do order[i] = i end
            table.sort(order, function(a, b) return scores[a] < scores[b] end)
            local sv, ss = {}, {}
            for i, k in ipairs(order) do sv[i], ss[i] = vals[k], scores[k] end
            return sv, ss
        end,
        findMinScore = function(arr, f)
            local best, bs, bi
            for i = 1, #arr do
                local v = arr[i]
                local sc = f(v)
                if sc and (not bs or sc < bs) then best, bs, bi = v, sc, i end
            end
            return best, bs, bi
        end,
    })

    local modules = {
        ["openmw.core"] = core,
        ["openmw.world"] = world,
        ["openmw.types"] = RT.typesModule(),
        ["openmw.util"] = util,
        ["openmw.async"] = makeAsync(S),
        ["openmw.storage"] = storage,
        ["openmw.vfs"] = vfs,
        ["openmw.interfaces"] = RT.makeInterfaces(m, S),
        ["openmw_aux.calendar"] = calendar,
        ["openmw_aux.util"] = auxUtil,
        ["openmw_aux.time"] = unsupportedProxy("openmw_aux.time", {
            second = 1, minute = 60, hour = 3600, day = 86400,
            GameTime = "game", SimulationTime = "sim",
            runRepeatedly = function(fn, period, opts)
                local A = S.modules["openmw.async"]
                local kind = opts and opts.type == "game" and "game" or "sim"
                local stopped = false
                local function tick()
                    if stopped then return end
                    fn()
                    addTimer({ kind = kind, at = now(kind) + period, script = S, fn = tick })
                end
                addTimer({ kind = kind, at = now(kind) + (opts and opts.initialDelay or period), script = S, fn = tick })
                return function() stopped = true end
            end,
        }),
    }
    -- openmw.animation: simple vanilla-group calls are mapped, the rest are quiet no-ops (actors.lua, 0.5.0)
    modules["openmw.animation"] = actors.animationModule(m.name)
    if S.isLocal then
        -- local scripts: openmw.self / openmw.nearby exist, openmw.world does not (OpenMW rule)
        modules["openmw.world"] = nil
        modules["openmw.self"] = S.self
        modules["openmw.nearby"] = actors.nearbyModule()
    end
    if S.isPlayer then
        -- player scripts also get openmw.ui, openmw.ambient and openmw.input (partial, see player.lua)
        modules["openmw.ui"] = player.uiModule(unsupportedProxy)
        modules["openmw.ambient"] = player.ambientModule(unsupportedProxy)
        modules["openmw.input"] = player.inputModule(unsupportedProxy)
    end
    return modules
end

---------------------------------------------------------------- records (R4)
local function newGeneratedId()
    repeat
        state.idCounter = state.idCounter + 1
        local id = string.format("Generated:0x%x", state.idCounter)
        if not tes3.getObject(id) then return id end
    until false
end

local SETTABLE = {
    name = "name", radius = "radius", duration = "time", value = "value", weight = "weight",
    isOffByDefault = "isOffByDefault", isFire = "isFire", isNegative = "isNegative",
    isFlicker = "flickers", isFlickerSlow = "flickersSlowly", isPulse = "pulses", isPulseSlow = "pulsesSlowly",
    isDynamic = "isDynamic", isCarriable = "canCarry",
}

function RT.resolveMesh(m, requested)
    local n = normMesh(requested)
    if #n <= 31 then return n, "direct" end
    local alias = state.meshmap[n] or (m and m.meshmap and m.meshmap[n])
    if alias and tes3.getFileExists("meshes\\" .. alias:gsub("/", "\\")) then return alias, "alias" end
    return nil, alias and "alias-missing" or "too-long"
end

-- world.mwscript.getGlobalVariables([player]) -> the vanilla global variables: globals[name]
-- reads tes3.findGlobal(name).value (nil for an unknown name), assigning writes it (unknown
-- names raise). pairs() iterates the globals of the loaded content. player is ignored.
function RT.getGlobalVariables(_)
    local function list()
        local ok, l = pcall(function() return tes3.dataHandler.nonDynamicData.globals end)
        return ok and l or {}
    end
    return setmetatable({}, {
        __index = function(_, k)
            if type(k) ~= "string" then return nil end
            local g = tes3.findGlobal(k)
            return g and g.value or nil
        end,
        __newindex = function(_, k, v)
            local g = type(k) == "string" and tes3.findGlobal(k) or nil
            if not g then error("omwcompat: no global variable " .. tostring(k), 2) end
            if type(v) ~= "number" then error("omwcompat: global variables are numbers", 2) end
            g.value = v
        end,
        __pairs = function()
            local l, i = list(), 0
            return function()
                i = i + 1
                local g = l[i]
                if g then return g.id:lower(), g.value end
            end, nil, nil
        end,
    })
end

-- world.mwscript.getGlobalScript(recordId[, player]) -> MWScript-like object.
-- .variables reads/writes the vanilla global script's variables through
-- tes3.getScript(id).context (MWSE tes3scriptContext). Unknown variables read as nil;
-- writing one raises. .isRunning = true/false starts/stops the global script.
-- Returns nil when no script with that id exists. The player argument is accepted
-- and ignored (single player).
-- 0.5.3: one object per script id and session (No Fires in Bad Weather asks for it on every
-- frame), and no new closures per variable read. Cleared on load (RT.onLoaded).
local globalScriptCache = {}
local function getContext(script) return script.context end
local function readVar(c, k) return c[k] end
local function writeVar(c, k, v) c[k] = v end
function RT.getGlobalScript(recordId, player)
    if type(recordId) ~= "string" then error("getGlobalScript: recordId must be a string", 2) end
    local ck = recordId:lower()
    local hit = globalScriptCache[ck]
    if hit and player == nil then return hit end
    local script = tes3.getScript(recordId)
    if not script then return nil end
    local id = script.id or recordId
    local function ctx()
        local ok, c = pcall(getContext, script)
        return ok and c or nil
    end
    local variables = setmetatable({}, {
        __index = function(_, k)
            local c = ctx()
            if not c then return nil end
            local ok, v = pcall(readVar, c, k)
            if ok then return v end
            return nil
        end,
        __newindex = function(_, k, v)
            local c = ctx()
            if not c then error("omwcompat: mwscript " .. id .. " has no variable context", 2) end
            local ok = pcall(writeVar, c, k, v)
            if not ok then error("omwcompat: mwscript " .. id .. " has no variable " .. tostring(k), 2) end
        end,
    })
    local running = nil
    local obj = setmetatable({ recordId = id:lower(), variables = variables, player = player }, {
        __index = function(_, k) if k == "isRunning" then return running end end,
        __newindex = function(t, k, v)
            if k == "isRunning" then
                if v then tes3.startGlobalScript({ id = id }) else tes3.stopGlobalScript({ id = id }) end
                running = v and true or false
            else
                rawset(t, k, v)
            end
        end,
    })
    if player == nil then globalScriptCache[ck] = obj end
    return obj
end
function RT.resetGlobalScriptCache() globalScriptCache = {} end

-- Off copies (LTLO / NFiBW). The bundled-session save sss_q_1796317612.ess stores LTLO's generated
-- copies of non-carriable lights (torches, tiki torches: time -1, no FNAM) WITHOUT the "off by
-- default" bit (LHDT flags 0x51 / 0x11), while its copies of carriable lanterns have it (0x33).
-- LTLO asks for the flag for every off copy (LTLO_g.lua:310), so the bit was lost between
-- createRecord and the save. Set it explicitly, read it back, and mark the record modified so the
-- save writes it; the sound gate also knows the id from state.offCopies.
local function enforceOffFlag(obj, id, where)
    if not obj then return false end
    if obj.isOffByDefault ~= true then
        local ok, err = pcall(function() obj.isOffByDefault = true end)
        if not ok then
            RT.warnOnce("off copy flag set", "%s %s: cannot set off by default: %s", where, tostring(id), tostring(err))
        end
    end
    pcall(function() obj.modified = true end)
    if obj.isOffByDefault ~= true then
        RT.warnOnce("off copy flag", "%s %s: the record is not off by default although it is an off copy; the sound gate treats it as one anyway", where, tostring(id))
        return false
    end
    return true
end

-- Key of an off-copy light draft: the mod, the template record and every field the draft sets.
-- nil for any other draft (those always get a new record, as in OpenMW).
local function offDraftKey(m, draft, template)
    if draft._draftType ~= objects.types.Light or draft.isOffByDefault ~= true then return nil end
    local keys = {}
    for k, v in pairs(draft) do
        if type(k) == "string" and k:sub(1, 1) ~= "_" and k ~= "template" and type(v) ~= "table" and type(v) ~= "function" then
            keys[#keys + 1] = k
        end
    end
    table.sort(keys)
    local parts = { tostring(m and m.name or "?"), objects.normId(tostring(template.id)) }
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. tostring(draft[k]) end
    return table.concat(parts, "|")
end

function RT.createRecord(m, draft)
    if type(draft) ~= "table" or not draft._draftType then error("createRecord: argument must come from createRecordDraft", 2) end
    local T = draft._draftType
    local template = draft.template and objects.tesObjectOfRecord(draft.template)
    if not template then error("createRecord: drafts without a template are not supported (MVP)", 2) end
    -- 0.5.5: an identical off-copy draft from the same mod (same template, same fields) gets the record it
    -- got before, whether that was this session or a saved one. The converted mods keep their own
    -- lookup and normally never ask twice, but a lost or partly restored lookup used to mint a new
    -- Generated record for every light type on every such load, and each stays in the save for good.
    local dkey = offDraftKey(m, draft, template)
    if dkey then
        local known = state.draftRecords[dkey]
        local obj = known and tes3.getObject(known)
        if obj and obj.objectType == tes3.objectType.light then
            state.offCopies[objects.normId(known)] = true
            enforceOffFlag(obj, known, "createRecord")
            RT.counters.recordsReused = RT.counters.recordsReused + 1
            RT.log("createRecord %s <- %s: reused the off copy record of an identical draft", known, template.id)
            return objects.recordOf(obj)
        end
    end
    local id = newGeneratedId()
    local copy = template:createCopy({ id = id })
    if not copy then error("createRecord: createCopy failed", 2) end
    for k, v in pairs(draft) do
        local f = SETTABLE[k]
        if f then
            local ok, err = pcall(function() copy[f] = v end)
            if not ok then RT.warnOnce("set " .. k, "createRecord: cannot set %s: %s", k, tostring(err)) end
        end
    end
    -- Off copies (LTLO / NFiBW): remember that the draft asked for "off by default", and check
    -- that the flag really landed on the copy. Saves from 0.5.0 hold generated torches without
    -- the flag (sss_q_1796317612.ess: Generated:0x5/0x8/0xb/0xc), and the sound gate only knew
    -- the flag, so those copies kept restarting Fire 40 (mwsoundguard).
    if draft.isOffByDefault == true and T == objects.types.Light then
        state.offCopies[objects.normId(id)] = true
        enforceOffFlag(copy, id, "createRecord")
        if dkey then state.draftRecords[dkey] = id end
    end
    if draft.model then
        local mesh, how = RT.resolveMesh(m, draft.model)
        if mesh then
            copy.mesh = mesh:gsub("/", "\\") -- Morrowind-native separators
        else
            RT.warn("createRecord: model '%s' is longer than 31 chars and has no alias (%s); keeping template mesh '%s'",
                draft.model, how, tostring(template.mesh))
        end
        RT.log("createRecord %s <- %s model=%s (%s)", id, template.id, tostring(mesh), how)
        state.generated[objects.normId(id)] = draft.model
    end
    objects.invalidateRecordList(T)
    return objects.recordOf(copy)
end

---------------------------------------------------------------- interfaces
-- handler entries remember their owning script so a hot reload can drop them
local activation = { typeHandlers = {}, objectHandlers = {} }
local function resetInterfaces()
    activation.typeHandlers, activation.objectHandlers = {}, {}
end
local function dropHandlersOf(pred)
    for _, tbl in pairs({ activation.typeHandlers, activation.objectHandlers }) do
        for k, list in pairs(tbl) do
            local keep = {}
            for _, h in ipairs(list) do if not pred(h.owner) then keep[#keep + 1] = h end end
            tbl[k] = keep
        end
    end
end
local scriptInterfaces = {}
function RT.getInterface(name) return scriptInterfaces[name] end
function RT.makeInterfaces(m, S)
    local Activation = {
        version = 0,
        addHandlerForType = function(T, fn)
            if S.probe then return end
            local l = activation.typeHandlers[T] or {}
            l[#l + 1] = { fn = fn, owner = S }
            activation.typeHandlers[T] = l
        end,
        addHandlerForObject = function(obj, fn)
            if S.probe then return end
            local l = activation.objectHandlers[obj.id] or {}
            l[#l + 1] = { fn = fn, owner = S }
            activation.objectHandlers[obj.id] = l
        end,
    }
    local Settings = settings.interface(m, S)
    local Crimes = (not S.isLocal) and RT.crimesInterface or nil   -- OpenMW: a global-script interface
    local AI = S.isActor and actors.aiInterface(function() return S.self end) or nil
    local AnimationController = S.isActor and actors.animationControllerInterface(m.name, function() return S.self end, S) or nil
    return setmetatable({}, {
        __index = function(_, k)
            if k == "Activation" then return Activation end
            if k == "Crimes" and Crimes then return Crimes end
            if k == "AI" and AI then return AI end
            if k == "AnimationController" and AnimationController then return AnimationController end
            if k == "Settings" then return Settings end
            local v = scriptInterfaces[k]
            if v == nil and S.probe then return settings.dummy end
            return v
        end,
        __newindex = function() error("interfaces are read-only", 2) end,
    })
end

-- 0.6.0: I.Crimes (global scripts). commitCrime(player, options) -> tes3.triggerCrime.
-- options (OpenMW 0.49): type (types.Player.OFFENSE_TYPE, required), victim (an actor, optional),
-- faction (faction id, optional; the victim when no actor is given), arg (theft: the value of what
-- was stolen; the engine applies fCrimeStealing in both games), victimAware (not mapped: MWSE has no
-- such switch, the normal detection decides). Returns { wasCrimeSeen = bool }. The built-in global
-- event CommitCrime { player, type, victim, faction, arg, victimAware } calls it, as in OpenMW.
-- OFFENSE_TYPE -> tes3.crimeType: Theft -> theft, Assault -> attack, Murder -> killing,
-- Trespassing and SleepingInOwnedBed -> trespass, Pickpocket -> pickpocket.
local CRIME_OF_OFFENSE = { [0] = "theft", [1] = "attack", [2] = "killing", [3] = "trespass", [4] = "trespass", [5] = "pickpocket" }
local CRIME_DEFAULT = { theft = 5, attack = 1, killing = 2, pickpocket = 4, trespass = 6, werewolf = 7 }
RT.CRIME_OF_OFFENSE = CRIME_OF_OFFENSE
RT.crimesInterface = {
    version = 2,
    commitCrime = function(plr, options)
        local ref = plr and objects.refOf(plr)
        if not ref or ref ~= tes3.player then error("I.Crimes.commitCrime requires a player game object", 2) end
        options = options or {}
        if type(options) ~= "table" then error("I.Crimes.commitCrime: options must be a table", 2) end
        if options.faction ~= nil and type(options.faction) ~= "string" then error("I.Crimes.commitCrime: faction must be a string", 2) end
        if options.arg ~= nil and type(options.arg) ~= "number" then error("I.Crimes.commitCrime: arg must be a number", 2) end
        if options.victimAware ~= nil and type(options.victimAware) ~= "boolean" then error("I.Crimes.commitCrime: victimAware must be a boolean", 2) end
        local name = CRIME_OF_OFFENSE[options.type]
        if not name then error("I.Crimes.commitCrime: unknown crime type " .. tostring(options.type), 2) end
        local p = { type = (tes3.crimeType and tes3.crimeType[name]) or CRIME_DEFAULT[name] }
        if options.victim ~= nil then
            local vref = type(options.victim) == "table" and objects.refOf(options.victim)
            if not vref or not vref.object or vref.object.objectType ~= tes3.objectType.npc then
                error("I.Crimes.commitCrime: victim must be an NPC or nil", 2)
            end
            p.victim = vref.mobile or vref.object
        elseif options.faction and options.faction ~= "" then
            local f = tes3.getFaction and tes3.getFaction(options.faction)
            if f then p.victim = f else RT.warnOnce("crime faction " .. options.faction, "I.Crimes.commitCrime: unknown faction %s; crime has no victim", options.faction) end
        end
        if name == "theft" then p.value = options.arg or 0 end
        if options.victimAware == true then RT.warnOnce("crimes victimAware", "I.Crimes.commitCrime: victimAware is not mapped (MWSE detection decides)") end
        local ok, seen = pcall(tes3.triggerCrime, p)
        if not ok then error("I.Crimes.commitCrime: " .. tostring(seen), 2) end
        return { wasCrimeSeen = seen == true }
    end,
}

---------------------------------------------------------------- script host
local SAFE_GLOBALS = {
    "assert", "error", "ipairs", "next", "pairs", "pcall", "select", "tonumber", "tostring",
    "type", "unpack", "xpcall", "rawequal", "rawget", "rawset", "getmetatable", "setmetatable", "rawlen",
}
local function makeEnv(m, S)
    local env = {}
    for _, k in ipairs(SAFE_GLOBALS) do env[k] = _G[k] end
    env.math, env.string, env.table, env.coroutine = math, string, table, coroutine
    local okBit, bitlib = pcall(require, "bit")
    if okBit then env.bit = bitlib end
    env.os = { date = os.date, time = os.time, difftime = os.difftime, clock = os.clock }
    env.print = function(...)
        local p = {}
        for i = 1, select("#", ...) do p[i] = tostring((select(i, ...))) end
        writeLib(string.format("[%s] %s", m.name, table.concat(p, "\t")))
    end
    env._G = env
    -- omw2mwse hard-code conversions call omwcompat.cfg(key, original value)
    local cfgSection
    env.omwcompat = {
        cfg = function(key, default)
            if not m.cfgGroup then return default end
            cfgSection = cfgSection or settings.section(m.cfgGroup, m, nil, true)
            local v = cfgSection:get(key)
            if v == nil or type(v) ~= type(default) then return default end
            return v
        end,
    }
    local cache = {}
    env.require = function(name)
        if cache[name] ~= nil then return cache[name] end
        local mod = S.modules[name]
        if mod == nil and (name:find("^openmw%.") or name:find("^openmw_aux%.")) then
            if S.probe then return settings.dummy end
            error("omwcompat: module '" .. name .. "' is not supported", 2)
        end
        if mod == nil then
            local rel = name:gsub("%.", "/")
            local f = loadHosted(m.root .. rel .. ".lua") or loadHosted(m.root .. rel .. "/init.lua")
            if not f then error("omwcompat: cannot find module '" .. name .. "' under " .. m.root, 2) end
            setfenv(f, env)
            mod = f(name)
            if mod == nil then mod = true end
        end
        cache[name] = mod
        return mod
    end
    guards.apply(env, S)   -- rule-based workarounds omw2mwse switched on for this script
    return env
end

-- MWSE runs every main.lua it finds under MWSE/mods, at any depth. omw2mwse stores a hosted
-- script named main.lua as main.lua.omw so MWSE does not run it as a mod; load either name.
loadHosted = function(path)
    local f, err = loadfile(path)
    if f then return f end
    local f2 = loadfile(path .. ".omw")
    if f2 then return f2 end
    return nil, err
end

local LOCAL_KNOWN = { onUpdate = 1, onSave = 1, onLoad = 1, onInit = 1, onActive = 1, onInactive = 1, onActivated = 1,
    onInterfaceOverride = 1 }
local PLAYER_KNOWN = { onFrame = 1, onKeyPress = 1, onKeyRelease = 1, onQuestUpdate = 1 }
for k in pairs(LOCAL_KNOWN) do PLAYER_KNOWN[k] = 1 end
local function instantiate(m, spec, probe, selfRef)
    local S = { path = spec.path, flags = spec.flags, callbacks = {}, mod = m, probe = probe, timing = {} }
    if not probe then S.guards = guards.normalize(S, spec.guards) end
    if selfRef then
        S.isLocal = true
        S.self = objects.selfOf(selfRef)
        local ot = selfRef.object and selfRef.object.objectType
        S.isActor = ot == tes3.objectType.npc or ot == tes3.objectType.creature
        S.isPlayer = selfRef == tes3.player
    end
    S.modules = buildModules(m, S)
    if probe then
        -- settings probe: only storage / interfaces(Settings) / l10n / util are real
        local real = { ["openmw.storage"] = true, ["openmw.interfaces"] = true, ["openmw.util"] = true }
        for k, v in pairs(S.modules) do
            if k == "openmw.core" then
                -- a high revision: probes must not stop at "requires OpenMW 0.49+" guards
                S.modules[k] = setmetatable({ l10n = v.l10n, API_REVISION = RT.PROBE_API_REVISION }, { __index = function() return settings.dummy end })
            elseif k == "openmw.async" then
                S.modules[k] = setmetatable({ callback = function(_, fn) return fn end }, { __index = function() return function() return settings.dummy end end })
            elseif not real[k] then
                S.modules[k] = settings.dummy
            end
        end
    end
    local f, err = loadHosted(m.root .. spec.path)
    if not f then reportError("load " .. spec.path, err); return nil end
    setfenv(f, makeEnv(m, S))
    if probe then
        local ok, ret = pcall(f)
        if not ok then RT.warn("settings probe of %s stopped early: %s", spec.path, tostring(ret)); return nil end
        if m.menuSettingsOnly and m.menuSettingsOnly[RT.normPath(spec.path)] and type(ret) == "table" then
            local names = {}
            for _, k in ipairs({ "engineHandlers", "eventHandlers" }) do
                if type(ret[k]) == "table" then for h in pairs(ret[k]) do names[#names + 1] = tostring(h) end end
            end
            table.sort(names)
            if #names > 0 then
                RT.warnOnce("menu " .. m.name .. spec.path, "%s: MENU script %s: its settings are in the MCM; its menu handlers (%s) are not run",
                    m.name, spec.path, table.concat(names, ", "))
            end
        end
        return nil
    end
    local ok, ret = safecall("run " .. spec.path, f)
    if not ok then return nil end
    if type(ret) ~= "table" then ret = {} end
    S.engineHandlers = ret.engineHandlers or {}
    S.eventHandlers = ret.eventHandlers or {}
    if ret.interfaceName and ret.interface then scriptInterfaces[ret.interfaceName] = ret.interface end
    local known = S.isPlayer and PLAYER_KNOWN or S.isLocal and LOCAL_KNOWN or { onUpdate = 1, onSave = 1, onLoad = 1, onInit = 1, onNewGame = 1, onPlayerAdded = 1,
        onObjectActive = 1, onActorActive = 1, onItemActive = 1, onActivate = 1, onInterfaceOverride = 1 }
    for k in pairs(S.engineHandlers) do
        if not known[k] then RT.warnOnce(spec.path .. k, "%s: engine handler %s is not supported", spec.path, k) end
    end
    return S
end

-- Calls one engine handler of a script: timed (omwcompat.timing), with the activeDedupe
-- guard told that an onObjectActive/onActorActive/onItemActive handler is running.
local clock = timing.clock
local ACTIVE_HANDLERS = guards.ACTIVE_HANDLERS
local function callHandler(S, name, h, ...)
    local e = S.timing[name]
    if not e then
        e = timing.entry(S.mod.name, S.path, name, S.isLocal)
        S.timing[name] = e
    end
    local depth = S.activeDepth
    if depth and ACTIVE_HANDLERS[name] then S.activeDepth = depth + 1 else depth = nil end
    local ok, a, b
    if timing.enabled then
        local t0 = clock()
        ok, a, b = safecall(e.where, h, ...)
        local d = clock() - t0
        e.calls = e.calls + 1
        e.total = e.total + d
        if d > e.max then e.max = d end
    else
        ok, a, b = safecall(e.where, h, ...)
    end
    if depth then S.activeDepth = depth end
    return ok, a, b
end
RT.callHandler = callHandler

local function callAll(name, ...)
    for _, m in ipairs(mods) do
        for _, S in ipairs(m.scripts) do
            local h = S.engineHandlers[name]
            if h then callHandler(S, name, h, ...) end
        end
    end
end

---------------------------------------------------------------- save / load
local RT_KEY = "omwcompat_rt"
local function objectIdFor(o)
    local ref = objects.refOf(o)
    if ref then return objects.refId(ref, true) end
    return rawget(o, "_id")
end
local function resolveObject(id) return objects.fromId(id) end

-- One mod's save payload (a string): its global scripts' onSave data and named timers, the
-- onSave data of its active per-object/player scripts, its storage. nil if encoding failed.
local function encodeMod(m)
    for _, inst in pairs(state.localActive) do
        for _, S in ipairs(inst.scripts) do
            if S.mod == m then RT.storeLocal(S, inst) end
        end
    end
    local payload = { v = 1, scripts = {}, timers = {}, storage = m.storage, locals = m.localData }
    for _, S in ipairs(m.scripts) do
        local h = S.engineHandlers.onSave
        local data
        if h then
            local ok, r = safecall(S.path .. " onSave", h)
            if ok then data = r end
        end
        payload.scripts[S.path] = { data = data }
    end
    for _, t in ipairs(timers) do
        if t.name and t.script.mod == m and not t.script.isLocal then
            payload.timers[#payload.timers + 1] = { kind = t.kind, path = t.script.path, name = t.name, arg = t.arg,
                left = t.kind == "sim" and (t.at - state.simTime) or nil, at = t.kind ~= "sim" and t.at or nil }
        end
    end
    local ok, s2 = pcall(serial.encode, payload, objectIdFor)
    if ok then return s2 end
    reportError(m.name .. " serialize", s2)
    return nil
end

function RT.onSave()
    if not state.ready or not tes3.player then return end
    if RT.logTotals then pcall(RT.logTotals) end
    local pdata = tes3.player.data
    for _, m in ipairs(mods) do
        if m.disabled then
            -- switched off: keep the state it had when it was switched off (or as loaded)
            if m.frozen then pdata["omwcompat_" .. m.name] = m.frozen end
        else
            local s2 = encodeMod(m)
            if s2 then pdata["omwcompat_" .. m.name] = s2 end     -- one string primitive per mod
        end
    end
    pdata[RT_KEY] = serial.encode({ v = 1, generated = state.generated, idCounter = state.idCounter, tombs = state.tombs,
        attached = state.attached, offCopies = state.offCopies, draftRecords = state.draftRecords }, objectIdFor)
end

-- Start one mod's global scripts from its save payload string (nil: a new start, onInit).
local function loadMod(m, raw)
    m.scripts = {}
    local payload
    if type(raw) == "string" then
        local ok, r = pcall(serial.decode, raw, resolveObject)
        if ok then payload = r else reportError(m.name .. " decode", r) end
    end
    m.storage = payload and payload.storage or {}
    m.localData = payload and payload.locals or {}
    for _, spec in ipairs(m.globalSpecs) do
        local S = instantiate(m, spec)
        if S then m.scripts[#m.scripts + 1] = S end
    end
    for _, S in ipairs(m.scripts) do
        local saved = payload and payload.scripts and payload.scripts[S.path]
        if saved then
            if S.engineHandlers.onLoad then safecall(S.path .. " onLoad", S.engineHandlers.onLoad, saved.data, nil) end
        else
            if S.engineHandlers.onInit then safecall(S.path .. " onInit", S.engineHandlers.onInit, nil) end
        end
    end
    if payload and payload.timers then
        for _, t in ipairs(payload.timers) do
            for _, S in ipairs(m.scripts) do
                if S.path == t.path then
                    addTimer({ kind = t.kind, at = t.kind == "sim" and (state.simTime + (t.left or 0)) or t.at,
                        script = S, name = t.name, arg = t.arg })
                end
            end
        end
    end
end

-- Saves written before offCopies existed still carry each converted mod's own saved data
-- (player.data["omwcompat_<mod>"]), and LTLO / NFiBW keep reverseRecordLookup there:
-- generated off record id -> original record id. Collect those generated ids so the sound
-- gate knows them even when the copy's record lost its "off by default" flag.
function recoverOffCopies(pdata)
    local out = {}
    for key, raw in pairs(pdata or {}) do
        if type(key) == "string" and key:sub(1, 10) == "omwcompat_" and key ~= RT_KEY and type(raw) == "string"
            and raw:find("reverseRecordLookup", 1, true) then
            local ok, data = pcall(serial.decode, raw)
            if ok and type(data) == "table" then
                local scripts = type(data.scripts) == "table" and data.scripts or data
                for _, sd in pairs(scripts) do
                    local d = type(sd) == "table" and (type(sd.data) == "table" and sd.data or sd) or nil
                    local rev = d and d.reverseRecordLookup
                    if type(rev) == "table" then
                        for gen in pairs(rev) do
                            if objects.isGeneratedId(gen) then out[objects.normId(gen)] = true end
                        end
                    end
                end
            end
        end
    end
    return out
end
RT.recoverOffCopies = recoverOffCopies

-- Old saves (0.5.0) can hold generated off copies whose record lost the "off by default" bit.
-- Once the ids are known (saved offCopies, or recovered from a converted mod's saved
-- reverseRecordLookup), put the bit back on the record itself.
local function repairOffCopyFlags()
    local fixed, ids = 0, {}
    for _, set in ipairs({ state.offCopies, state.recoveredOffCopies or {} }) do
        for id in pairs(set) do
            local obj = tes3.getObject(id)
            if obj and obj.objectType == tes3.objectType.light and obj.isOffByDefault ~= true then
                if enforceOffFlag(obj, id, "load") then fixed = fixed + 1; ids[#ids + 1] = tostring(id) end
            end
        end
    end
    if fixed > 0 then
        table.sort(ids)
        -- Seen on every load of every save, including saves written while this code ran: the bit does not
        -- survive a save/load round trip for these records, so this repair is what keeps them quiet.
        writeLib(string.format("[omwcompat] restored 'off by default' on %d generated off-copy light record(s) from this save (%s)",
            fixed, table.concat(ids, ", ", 1, math.min(#ids, 12))))
    end
end
-- MWSE stops an event at the first handler that returns a non-nil value (core/lib/event.lua, trigger),
-- and RT.onLoaded sits at priority -100, near the end of the chain. noteLoaded (priority 1e6) records
-- that a game loaded; RT.onLoaded clears it. If it is still set on the next frame, another mod claimed
-- the event first and omwcompat never initialized, so do it now.
local loadWatch
local function noteLoaded(e) loadWatch = { newGame = e and e.newGame, filename = e and e.filename } end
RT.noteLoaded = noteLoaded
function RT.lateLoadCheck()
    if not loadWatch or not tes3.player then return end
    local w = loadWatch
    loadWatch = nil
    writeLib("[omwcompat] WARNING: the 'loaded' event did not reach omwcompat (another mod claimed it first); initializing on the first frame instead")
    RT.onLoaded({ newGame = w.newGame, filename = w.filename })
end
function RT.onLoaded(e)
    loadWatch = nil
    state.ready = false
    timers, eventQueue, localEventQueue = {}, {}, {}
    state.localActive = {}
    state.nextFrame, state.activeQueue, state.activeQueued = {}, {}, {}
    state.passthrough = {}
    state.activation = nil
    objects.reset(); objects.resetCells(); objects.resetRecordCaches()
    actors.resetNearby(); RT.resetGlobalScriptCache()
    resetInterfaces(); scriptInterfaces = {}
    settings.reset()
    local pdata = tes3.player and tes3.player.data or {}
    local rtp = nil
    if pdata[RT_KEY] then
        local ok, r = pcall(serial.decode, pdata[RT_KEY], resolveObject)
        if ok then rtp = r else reportError("decode runtime payload", r) end
    end
    state.generated = rtp and rtp.generated or {}
    state.idCounter = rtp and rtp.idCounter or 0
    state.tombs = rtp and rtp.tombs or {}
    state.attached = rtp and rtp.attached or {}
    state.offCopies = rtp and rtp.offCopies or {}
    state.draftRecords = rtp and rtp.draftRecords or {}
    state.recoveredOffCopies = recoverOffCopies(pdata)
    state.playerInst = nil
    for _, m in ipairs(mods) do
        local raw = pdata["omwcompat_" .. m.name]
        if m.disabled then
            m.scripts, m.localData, m.storage = {}, {}, {}
            m.frozen = type(raw) == "string" and raw or nil
        else
            m.frozen = nil
            loadMod(m, raw)
        end
    end
    repairOffCopyFlags()
    state.ready = true
    if e and e.newGame then callAll("onNewGame") end
    local p = playerObject()
    if p then callAll("onPlayerAdded", p) end
    if tes3.player then RT.attachLocal(tes3.player) end    -- PLAYER scripts
    -- OpenMW reports every active object after load; MWSE does not refire
    -- referenceActivated for an unchanged cell, so synthesize it.
    for _, cell in ipairs(tes3.getActiveCells() or {}) do
        for ref in cell:iterateReferences() do RT.queueActive(ref) end
    end
end

---------------------------------------------------------------- local scripts
-- OpenMW attaches NPC/CREATURE/... scripts to every matching object; they run while
-- the object is in an active cell. omwcompat follows the same rule with MWSE events:
--   attach  : the object becomes active (referenceActivated, or the active cells after
--             a load) -> one instance per (object, script): chunk runs, then onInit the
--             first time or onLoad(saved data) after that, then onActive.
--   detach  : referenceDeactivated, or the object is disabled/deleted -> onInactive,
--             onSave data and named timers are kept per object, the instance is dropped.
--             Unsavable timers are dropped (as OpenMW does on a save/load).
--   save    : active instances are saved too; data lives in the mod's save payload,
--             keyed by the object's stable id. Objects whose scripts keep nothing never
--             get an id written to their reference.
local LOCAL_FLAGS = {
    NPC = { "npc" }, CREATURE = { "creature" }, ACTOR = { "npc", "creature" },
    CONTAINER = { "container" }, DOOR = { "door" }, LIGHT = { "light" }, ACTIVATOR = { "activator" },
}
LOCAL_FLAG_NAMES = "NPC, CREATURE, ACTOR, CONTAINER, DOOR, LIGHT, ACTIVATOR, CUSTOM, PLAYER"
RT.LOCAL_FLAGS = LOCAL_FLAGS

local function specMatches(spec, ot)
    for _, f in ipairs(spec.localFlags) do
        for _, n in ipairs(LOCAL_FLAGS[f]) do
            if tes3.objectType[n] == ot then return true end
        end
    end
    return false
end

function RT.storeLocal(S, inst)
    local m = S.mod
    local data
    local h = S.engineHandlers.onSave
    if h then
        local ok, r = safecall(S.path .. " onSave", h)
        if ok then data = r end
    end
    local tl = {}
    for _, t in ipairs(timers) do
        if t.script == S and t.name then
            tl[#tl + 1] = { kind = t.kind, name = t.name, arg = t.arg,
                left = t.kind == "sim" and (t.at - state.simTime) or nil, at = t.kind ~= "sim" and t.at or nil }
        end
    end
    local ref = objects.refOf(inst.self)
    if not ref or ref.deleted then m.localData[inst.key] = nil; return end
    local need = data ~= nil or #tl > 0 or S.engineHandlers.onInit ~= nil
    local key = inst.key
    if need then
        key = objects.refId(ref, true) -- reuses the session id, so it stays inst.key
        inst.key = key
    end
    local per = m.localData[key] or {}
    per[S.path] = need and { init = true, data = data, timers = tl } or nil
    m.localData[key] = next(per) and per or nil
end

local modsByName = {}
local customByPath = {}   -- normalized path -> { m, spec } for CUSTOM scripts of every mod
local function normPath(p) return (tostring(p):gsub("\\", "/"):lower()) end
RT.normPath = normPath

-- start one local script on an instance: chunk, then onLoad(saved) or onInit(initData), timers
local function startLocal(inst, ref, m, spec, attachment)
    for _, S in ipairs(inst.scripts) do
        if S.mod == m and S.path == spec.path then return nil end   -- already running here
    end
    local S = instantiate(m, spec, false, ref)
    if not S then return nil end
    S.inst = inst
    S.custom = attachment ~= nil
    inst.scripts[#inst.scripts + 1] = S
    local saved = m.localData[inst.key] and m.localData[inst.key][spec.path]
    if saved and saved.init then
        if S.engineHandlers.onLoad then safecall(spec.path .. " onLoad", S.engineHandlers.onLoad, saved.data, nil) end
    elseif S.engineHandlers.onInit then
        safecall(spec.path .. " onInit", S.engineHandlers.onInit, attachment and attachment.initData or nil)
    end
    if attachment then attachment.initData = nil end
    for _, t in ipairs(saved and saved.timers or {}) do
        addTimer({ kind = t.kind, at = t.kind == "sim" and (state.simTime + (t.left or 0)) or t.at,
            script = S, name = t.name, arg = t.arg })
    end
    return S
end

-- Attach the local scripts of an object that became active: the scripts its type matches
-- (NPC, CREATURE, ...), PLAYER scripts for the player, and CUSTOM scripts added to it with
-- addScript. onlyMod: attach the scripts of that one mod (an existing instance gets them added).
function RT.attachLocal(ref, onlyMod)
    if not state.ready or not ref or not ref.object then return end
    local isPlayer = ref == tes3.player
    local ot = ref.object.objectType
    local key = objects.refId(ref, false)
    local inst = state.localActive[key]
    if inst and not onlyMod then return end
    local list = {}
    for _, m in ipairs(mods) do
        if not m.disabled and (onlyMod == nil or m == onlyMod) then
            for _, spec in ipairs(isPlayer and m.playerSpecs or m.localSpecs) do
                if isPlayer or specMatches(spec, ot) then list[#list + 1] = { m, spec } end
            end
        end
    end
    for _, a in ipairs(state.attached[key] or {}) do
        local m = modsByName[a.mod]
        local spec = m and m.customSpecs[normPath(a.path)]
        if spec and not m.disabled and (onlyMod == nil or m == onlyMod) then list[#list + 1] = { m, spec, a } end
    end
    if #list == 0 then return end
    if not inst then
        inst = { key = key, self = objects.selfOf(ref), scripts = {} }
        state.localActive[key] = inst
        if isPlayer then state.playerInst = inst end
    end
    local added = {}
    for _, e in ipairs(list) do
        local S = startLocal(inst, ref, e[1], e[2], e[3])
        if S then added[#added + 1] = S end
    end
    for _, S in ipairs(added) do
        local h = S.engineHandlers.onActive
        if h then callHandler(S, "onActive", h) end
    end
end

local function refIsActive(ref)
    if ref == tes3.player then return true end
    if ref.deleted or ref.disabled or objects.isTomb(ref) then return false end
    for _, c in ipairs(tes3.getActiveCells() or {}) do if c == ref.cell then return true end end
    return false
end

-- GameObject:addScript(path, initData): path must be a CUSTOM script of a registered mod. The
-- attachment is saved; the script starts on the next frame if the object is active (onInit
-- gets initData), otherwise when it becomes active. Adding a script that is already attached
-- is ignored with a warning.
function RT.addScript(obj, path, initData)
    if type(path) ~= "string" then error("addScript: scriptPath must be a string", 3) end
    local e = customByPath[normPath(path)]
    if not e then error("addScript: " .. path .. " is not a CUSTOM script of any converted mod", 3) end
    if rawget(obj, "_inv") or rawget(obj, "_limbo") then error("addScript: the object is not in the world", 3) end
    local ref = objects.refOf(obj)
    if not ref then error("addScript: invalid object", 3) end
    if ref.object.objectType == tes3.objectType.static then error("addScript: scripts can not be attached to Statics", 3) end
    local key = objects.refId(ref, true)
    local list = state.attached[key] or {}
    for _, a in ipairs(list) do
        if normPath(a.path) == normPath(path) then
            RT.warnOnce("addScript " .. key .. path, "addScript: %s is already attached to %s; ignored", path, key)
            return
        end
    end
    local a = { mod = e.m.name, path = e.spec.path, initData = initData }
    list[#list + 1] = a
    state.attached[key] = list
    RT.defer(function()
        local r = objects.refOf(obj)
        if r and not e.m.disabled and refIsActive(r) then
            local found = false
            for _, x in ipairs(state.attached[key] or {}) do if x == a then found = true end end
            if found then RT.attachLocal(r, e.m) end
        end
    end)
end

-- GameObject:removeScript(path): removes a script added with addScript (its saved data and
-- timers too); raises if that script was not added to the object.
function RT.removeScript(obj, path)
    local ref = objects.refOf(obj)
    if not ref then error("removeScript: invalid object", 3) end
    local key = objects.refId(ref, false)
    local list, idx = state.attached[key] or {}, nil
    for i, a in ipairs(list) do if normPath(a.path) == normPath(path) then idx = i end end
    if not idx then error("removeScript: " .. tostring(path) .. " was not added to this object with addScript", 3) end
    local a = table.remove(list, idx)
    state.attached[key] = #list > 0 and list or nil
    local m = modsByName[a.mod]
    local inst = state.localActive[key]
    if inst then
        local keep = {}
        for _, S in ipairs(inst.scripts) do
            if S.custom and S.path == a.path and S.mod == m then S.dead = true else keep[#keep + 1] = S end
        end
        inst.scripts = keep
        if #keep == 0 then
            state.localActive[key] = nil
            if state.playerInst == inst then state.playerInst = nil end
        end
        local tk = {}
        for _, t in ipairs(timers) do if not (t.script and t.script.dead) then tk[#tk + 1] = t end end
        timers = tk
    end
    if m and m.localData[key] then
        m.localData[key][a.path] = nil
        if next(m.localData[key]) == nil then m.localData[key] = nil end
    end
end

function RT.detachLocal(key)
    local inst = state.localActive[key]
    if not inst then return end
    state.localActive[key] = nil
    if state.playerInst == inst then state.playerInst = nil end
    for _, S in ipairs(inst.scripts) do
        local h = S.engineHandlers.onInactive
        if h then callHandler(S, "onInactive", h) end
        RT.storeLocal(S, inst)
        S.dead = true
    end
    local keep = {}
    for _, t in ipairs(timers) do if not (t.script and t.script.dead) then keep[#keep + 1] = t end end
    timers = keep
end

function RT.onReferenceDeactivated(ref)
    actors.invalidateNearby()
    if not state.ready or not ref then return end
    local ok, key = pcall(objects.refId, ref, false)
    if ok and state.localActive[key] then RT.detachLocal(key) end
end

-- 0.5.3: "is the object still in the world" used to be asked of every local-script instance on
-- every frame (four to six engine reads each), although most of them have no onUpdate: a CREATURE
-- script like Wildlife Attacks NPCs Too sits on every creature and only runs from a timer. Now an
-- instance with an onUpdate handler is checked every frame before it runs, as before; the others
-- are checked every LOCAL_CHECK_FRAMES frames, spread over the frames, and right before one of
-- their timers fires (tickTimers). referenceDeactivated still detaches at once.
local LOCAL_CHECK_FRAMES = 10
RT.LOCAL_CHECK_FRAMES = LOCAL_CHECK_FRAMES
local localPerf = { checks = 0, updates = 0 }
RT.localPerf = localPerf
local checkSpread = 0
local function instStillThere(inst)
    if inst == state.playerInst then return true end
    localPerf.checks = localPerf.checks + 1
    local ref = objects.refOf(inst.self)
    return ref ~= nil and not ref.deleted and not ref.disabled and not objects.isTomb(ref)
end
localStillActive = function(inst)
    if state.localActive[inst.key] ~= inst then return false end
    if instStillThere(inst) then return true end
    RT.detachLocal(inst.key)
    return false
end
function RT.updateLocals(dt)
    if next(state.localActive) == nil then return end
    local frame = state.frame
    local gone
    for key, inst in pairs(state.localActive) do
        local hasUpdate = false
        if dt > 0 then
            for _, S in ipairs(inst.scripts) do
                if S.engineHandlers.onUpdate and not S.dead then hasUpdate = true; break end
            end
        end
        local due = inst.checkAt
        if not due then
            checkSpread = (checkSpread + 1) % LOCAL_CHECK_FRAMES
            due = frame + checkSpread
            inst.checkAt = due
        end
        if hasUpdate or frame >= due then
            inst.checkAt = frame + LOCAL_CHECK_FRAMES
            if not instStillThere(inst) then
                gone = gone or {}
                gone[#gone + 1] = key
            elseif hasUpdate then
                for _, S in ipairs(inst.scripts) do
                    local h = S.engineHandlers.onUpdate
                    if h and not S.dead then
                        localPerf.updates = localPerf.updates + 1
                        callHandler(S, "onUpdate", h, dt)
                    end
                end
            end
        end
    end
    if gone then for _, key in ipairs(gone) do RT.detachLocal(key) end end
end

function RT.isLocalActive(obj) return state.localActive[rawget(obj, "_id")] ~= nil end
-- hasScript: added with addScript, running on the object, or matched by its type's flags
function RT.hasLocalScript(obj, path)
    if type(path) ~= "string" or rawget(obj, "_inv") or rawget(obj, "_limbo") then return false end
    local want = normPath(path)
    local ref = objects.refOf(obj)
    if not ref then return false end
    local key = objects.refId(ref, false)
    for _, a in ipairs(state.attached[key] or {}) do if normPath(a.path) == want then return true end end
    local inst = state.localActive[key]
    for _, S in ipairs(inst and inst.scripts or {}) do if normPath(S.path) == want then return true end end
    local isPlayer = ref == tes3.player
    for _, m in ipairs(mods) do
        for _, spec in ipairs(isPlayer and m.playerSpecs or m.localSpecs) do
            if normPath(spec.path) == want and (isPlayer or specMatches(spec, ref.object.objectType)) then return true end
        end
    end
    return false
end
RT.localInstances = function() return state.localActive end

---------------------------------------------------------------- object activity
function RT.queueActive(ref)
    actors.invalidateNearby()
    if not state.ready or ref.deleted or ref.disabled or objects.isTomb(ref) then return end
    local w = objects.wrap(ref)
    local id = rawget(w, "_id")
    if state.activeQueued[id] then return end
    state.activeQueued[id] = true
    state.activeQueue[#state.activeQueue + 1] = w
end
function RT.objectBecameActive(w)
    local ref = objects.refOf(w)
    if ref then RT.queueActive(ref) end
end
-- Sound gate (0.4.1, one-off sounds 0.5.0). OpenMW never plays the loop of a light whose
-- record is "off by default" (mwclass/light.cpp insertObject), and a removed or disabled
-- object makes no sound. Morrowind plays a light's own sound whatever the flag says and keeps
-- it on disabled references, so the off copies that LTLO / No Fires in Bad Weather place
-- (createRecordDraft{ isOffByDefault = true } of a torch) kept crackling, and the engine kept
-- restarting those loops because it reported them as not playing. Blocked here, before other
-- addSound / addTempSound handlers:
--   removed  : any sound on a reference omwcompat removed (R1 tombstone)
--   disabled : any sound on a light a script disabled (GameObject.enabled = false) that is
--              still disabled (0.5.0)
--   offCopy  : the record's own sound on a light omwcompat created ("Generated:0x..") that is
--              off by default (addSound only: sounds by id). Other mods' lights and vanilla
--              records are never touched.
-- addSound carries sounds by id (tes3.playSound{ sound }, core.sound.playSound3d, the
-- engine's light loops); addTempSound carries sound files and voice (tes3.playSound{
-- soundPath }, core.sound.playSoundFile3d, tes3.say, sound generators), so one-off plays
-- that a mod or the engine starts on a removed / disabled light are kept quiet too (0.5.0).
-- Voice-over (isVoiceover) is never blocked.
RT.soundGate = { enabled = true, removed = 0, disabled = 0, offCopy = 0, oneOff = 0, rateLimited = 0 }
-- Other things the library counts without a log line of their own (RT.log is debug-only).
RT.counters = { swapReused = 0, swapResurrected = 0, recordsReused = 0 }
local lastTotals
-- One "totals" line per save, only when something changed since the previous line, so a long session
-- shows how often the gate, the rate limit and the swap reuse really fired (the per-case lines above
-- log only the first case of each kind).
function RT.logTotals()
    local g, c = RT.soundGate, RT.counters
    -- 0.5.5: "swaps reused a live copy" alone stayed 0 for ever, because the normal swap reuses a tombstoned
    -- copy (a removed off copy, or a removed original, comes back instead of a new reference).
    local line = string.format("[omwcompat] totals so far: sound gate removed=%d disabled=%d offCopy=%d oneOff=%d, rate limited=%d, swaps reused a live copy=%d, resurrected a tombstoned copy=%d, off-copy records reused=%d",
        g.removed or 0, g.disabled or 0, g.offCopy or 0, g.oneOff or 0, g.rateLimited or 0, c.swapReused or 0, c.swapResurrected or 0, c.recordsReused or 0)
    if line ~= lastTotals then
        lastTotals = line
        local total = (g.removed or 0) + (g.disabled or 0) + (g.offCopy or 0) + (g.oneOff or 0) + (g.rateLimited or 0) + (c.swapReused or 0) + (c.swapResurrected or 0) + (c.recordsReused or 0)
        if total > 0 then writeLib(line) end
    end
end
-- true for a generated light that a converted mod created as its "off" version.
function RT.isOffCopyId(id)
    if type(id) ~= "string" then return false end
    local n = objects.normId(id)
    if state.offCopies[n] then return true end
    return state.recoveredOffCopies ~= nil and state.recoveredOffCopies[n] == true
end
local LIGHT_OT
local function normSoundPath(p)
    p = tostring(p):lower():gsub("/", "\\")
    p = p:gsub("^sound\\", "")
    return p
end
local function soundBlockReason(ref, snd, temp, path)
    if objects.isTomb(ref) then return "removed" end
    local obj = ref.object
    LIGHT_OT = LIGHT_OT or tes3.objectType.light
    if not obj or obj.objectType ~= LIGHT_OT then return nil end
    if objects.isScriptDisabled and objects.isScriptDisabled(ref) then return "disabled" end
    -- off copy = the record's flag says so, or a converted script asked for an off copy when it
    -- created the record (state.offCopies), or a converted mod's saved data lists it as one of
    -- its off versions (recovered on load for saves written before offCopies existed).
    -- addTempSound is checked too (it used to be skipped): it carries the sound object when the
    -- engine has one, and otherwise the file path, which is compared with the record's sound file.
    if not obj.isOffByDefault and not RT.isOffCopyId(obj.id) then return nil end
    if not objects.isGeneratedId(obj.id) then return nil end
    local own = obj.sound
    if not own then return nil end
    if snd then
        if snd ~= own and tostring(snd.id):lower() ~= tostring(own.id):lower() then return nil end
    elseif temp and path and path ~= "" then
        local f = own.filename
        if not f or normSoundPath(path) ~= normSoundPath(f) then return nil end
    else
        return nil
    end
    return "offCopy"
end
RT.soundBlockReason = soundBlockReason
local GATE_WHY = { removed = "an object a script removed", disabled = "a light a script disabled",
    offCopy = "a light that is off by default" }
-- Per-reference rate limit on own-loop restarts of generated lights.
-- Morrowind restarts a light loop it reports as "not playing" (mwsoundguard: "engine says playing:
-- no"), which is the runaway pattern. The first LOOP_RATE.max starts of the same own loop on the
-- same reference within LOOP_RATE.window seconds pass; further restarts inside that window are
-- blocked. Counted per reference, so one runaway light does not silence other lights. One log line
-- per session in omwcompat.log (writeLib), later cases only counted in RT.soundGate.rateLimited.
local LOOP_RATE = { max = 3, window = 2.0 }
RT.loopRateLimit = LOOP_RATE
local loopStarts = setmetatable({}, { __mode = "k" })
local function ownLoopRestart(ref, snd, path)
    local obj = ref.object
    -- only lights whose record omwcompat generated: vanilla and other mods' lights (including
    -- vanilla off-by-default lights, which keep playing in Morrowind) are never rate limited
    if not obj or not objects.isGeneratedId(obj.id) then return false end
    LIGHT_OT = LIGHT_OT or tes3.objectType.light
    if obj.objectType ~= LIGHT_OT then return false end
    local own = obj.sound
    if not own then return false end
    if snd then
        return snd == own or tostring(snd.id):lower() == tostring(own.id):lower()
    end
    if path and path ~= "" and own.filename then
        return normSoundPath(path) == normSoundPath(own.filename)
    end
    return false
end
local function rateLimited(e, temp)
    if e.flags ~= 1 then return false end            -- loops only
    local ref = e.reference
    if not ownLoopRestart(ref, e.sound, e.path) then return false end
    local now = os.clock()
    local r = loopStarts[ref]
    if not r or now - r.t0 > LOOP_RATE.window then
        loopStarts[ref] = { t0 = now, n = 1 }
        return false
    end
    r.n = r.n + 1
    return r.n > LOOP_RATE.max
end
RT.resetLoopRateLimit = function() loopStarts = setmetatable({}, { __mode = "k" }) end

local function gate(e, temp)
    local g = RT.soundGate
    if not g.enabled or e.block or e.isVoiceover then return end
    local ref = e.reference
    if not ref then return end
    local ok, why = pcall(soundBlockReason, ref, e.sound, temp, e.path)
    if not ok then why = nil end
    if not why then
        local ok2, limited = pcall(rateLimited, e, temp)
        if ok2 and limited then
            e.block = true
            g.rateLimited = (g.rateLimited or 0) + 1
            if g.rateLimited == 1 then
                local sid = e.sound and e.sound.id or (e.path ~= nil and e.path ~= "" and e.path) or "?"
                local oid = ref.object and ref.object.id or "?"
                writeLib(string.format("[omwcompat] sound rate limit: blocked repeated restarts of %s on %s (more than %d starts in %.1f s on one reference); further cases are counted, not logged",
                    tostring(sid), tostring(oid), LOOP_RATE.max, LOOP_RATE.window))
            end
            return false
        end
        return
    end
    e.block = true
    g[why] = g[why] + 1
    if temp or e.flags == 0 then g.oneOff = g.oneOff + 1 end
    if g[why] == 1 then
        local sid = e.sound and e.sound.id or (e.path ~= nil and e.path ~= "" and e.path) or "?"
        local oid = ref.object and ref.object.id or "?"
        writeLib(string.format("[omwcompat] sound gate: kept %s from playing on %s (%s), as OpenMW does; further cases are counted, not logged",
            tostring(sid), tostring(oid), GATE_WHY[why]))
    end
    return false
end
function RT.onAddSound(e) return gate(e, false) end
function RT.onAddTempSound(e) return gate(e, true) end

local function flushActive()
    if #state.activeQueue == 0 then return end
    local q = state.activeQueue
    state.activeQueue, state.activeQueued = {}, {}
    local types = objects.types
    for _, w in ipairs(q) do
        if w:isValid() then
            local ref = objects.refOf(w)
            if ref then RT.attachLocal(ref) end
            callAll("onObjectActive", w)
            local T = w.type
            if T == types.NPC or T == types.Creature then callAll("onActorActive", w)
            elseif T and T._isItem then callAll("onItemActive", w) end
        end
    end
end

---------------------------------------------------------------- activation (R3)
local function finishPickup(actorRef, orig)
    if orig.deleted then return end
    objects.setTomb(orig, false)
    orig:enable()
    local node = orig.sceneNode
    if node then pcall(function() node.appCulled = true end) end
    pcall(function() orig:detachDynamicLightFromAffectedNodes() end)
    state.passthrough[orig] = true
    actorRef:activate(orig)
    state.passthrough[orig] = nil
    if not orig.deleted and not orig.disabled then
        -- vanilla did not take it (not carriable, or blocked by another mod): show it again
        if node then pcall(function() node.appCulled = false end) end
        RT.queueActive(orig)
    end
end

function RT.onActivate(e)
    if not state.ready then return end
    local targetRef, actorRef = e.target, e.activator
    if not targetRef or not actorRef then return end
    if state.passthrough[targetRef] then return end
    local target, actor = objects.wrap(targetRef), objects.wrap(actorRef)
    local ctx = { targetRef = targetRef, actorRef = actorRef }
    state.activation = ctx
    local blocked = false
    local function run(list, where)
        if not list then return end
        for i = #list, 1, -1 do
            local ok, r = safecall(where, list[i].fn, target, actor)
            if ok and r == false then blocked = true; return true end
        end
    end
    local stop = run(activation.objectHandlers[rawget(target, "_id")], "activation object handler")
    if not stop then stop = run(activation.typeHandlers[target.type], "activation type handler") end
    if not stop then
        for _, m in ipairs(mods) do
            for _, S in ipairs(m.scripts) do
                local h = S.engineHandlers.onActivate
                if h then safecall(S.path .. " onActivate", h, target, actor) end
            end
        end
        local inst = state.localActive[rawget(target, "_id")]
        if inst then
            for _, S in ipairs(inst.scripts) do
                local h = S.engineHandlers.onActivated
                if h then safecall(S.path .. " onActivated", h, actor) end
            end
        end
    end
    state.activation = nil
    local orig = ctx.pickupOriginal
    if orig then
        state.nextFrame[#state.nextFrame + 1] = function() finishPickup(actorRef, orig) end
        return false
    end
    if blocked or not target:isValid() then return false end
end

---------------------------------------------------------------- perf counters (0.5.3, opt-in)
-- Data Files/MWSE/config/omwcompat.json: { "perfLogSeconds": N } writes one line every N seconds
-- (at least 10; 0, the default, is off) to omwcompat.log, never to MWSE.log:
--   perf: <frames> frames, <ms> ms/frame omwcompat (worst <ms>); local scripts <n> (<checks>/s
--   checks, <updates>/s onUpdate); timers <fired>/s (<skipped> skipped, <pending> pending);
--   nearby rebuilds <b>/s (reused <r>/s, <v> refs/s); wraps <w>/s; swap scans <s>/s (<sv> refs/s);
--   Lua heap <KB> KB (all MWSE mods, not just omwcompat)
-- Each rate is per second of real time over the window.
local perfEvery = 0
local perfAt, perfFrames, perfT0, perfTotal0
local function perfZero()
    local op = objects.perf
    for k in pairs(op) do op[k] = 0 end
    localPerf.checks, localPerf.updates = 0, 0
    timerPerf.fired, timerPerf.skippedInactive = 0, 0
end
local function maybeLogPerf()
    local now = (RT._perfClock or clock)()
    if not perfAt then perfAt, perfFrames, perfT0, perfTotal0 = now + perfEvery, timing.frame.frames, now, timing.frame.total; perfZero(); return end
    if now < perfAt then return end
    local secs = math.max(now - perfT0, 1e-6)
    local frames = timing.frame.frames - perfFrames
    local ms = frames > 0 and (timing.frame.total - perfTotal0) * 1000 / frames or 0
    local nLocal = 0
    for _ in pairs(state.localActive) do nLocal = nLocal + 1 end
    local op = objects.perf
    writeLib(string.format("[omwcompat %s] perf: %d frames, %.3f ms/frame omwcompat (worst %.2f ms since load); local scripts %d (%.0f checks/s, %.0f onUpdate/s); timers %.1f/s (%d skipped, %d pending); nearby rebuilds %.1f/s (reused %.1f/s, %.0f refs/s); wraps %.0f/s; swap scans %.1f/s (%.0f refs/s); Lua heap %.0f KB (all MWSE mods)",
        RT.VERSION, frames, ms, timing.frame.max * 1000, nLocal, localPerf.checks / secs, localPerf.updates / secs,
        timerPerf.fired / secs, timerPerf.skippedInactive, #timers, op.nearbyBuilds / secs, op.nearbyReuses / secs,
        op.nearbyVisits / secs, op.wraps / secs, op.refScans / secs, op.refScanVisits / secs, collectgarbage("count")))
    perfAt, perfFrames, perfT0, perfTotal0 = now + perfEvery, timing.frame.frames, now, timing.frame.total
    perfZero()
end
function RT.setPerfLog(seconds)
    seconds = tonumber(seconds) or 0
    if seconds > 0 and seconds < 10 then seconds = 10 end
    perfEvery = seconds
    perfAt = nil
end

---------------------------------------------------------------- frame
local timingLogAt = nil
local function maybeLogTiming()
    local every = timing.logEvery
    if not every or every <= 0 then return end
    local now = (RT._perfClock or clock)()
    if not timingLogAt then timingLogAt = now + every; timing.delta("log"); return end
    if now < timingLogAt then return end
    timingLogAt = now + every
    writeLib(string.format("[omwcompat %s] timing: %s", RT.VERSION, timing.line("log", 5)))
end
local frameWork
function RT.onEnterFrame(e)
    if loadWatch then RT.lateLoadCheck() end
    if not state.ready or not tes3.player then return end
    if timing.enabled then
        local t0 = clock()
        frameWork(e)
        timing.addFrame(clock() - t0)
        maybeLogTiming()
    else
        frameWork(e)
    end
end
frameWork = function(e)
    state.frame = state.frame + 1
    state.inFrame = true
    local nf = state.nextFrame
    if #nf > 0 then
        state.nextFrame = {}
        for _, f in ipairs(nf) do safecall("deferred", f) end
    end
    local dt = e.menuMode and 0 or (e.delta or 0)
    state.simTime = state.simTime + dt
    deliverEvents()
    flushActive()
    if dt > 0 then tickTimers() end
    callAll("onUpdate", dt)
    RT.updateLocals(dt)
    safecall("animation tick", actors.animTick)
    RT.playerHandlers("onFrame", e.delta or 0)   -- player scripts: every frame, also while paused
    state.inFrame = false
    if perfEvery > 0 then maybeLogPerf() end
end

---------------------------------------------------------------- player script handlers (0.4.0)
function RT.playerHandlers(name, ...)
    local inst = state.playerInst
    if not inst then return end
    for _, S in ipairs(inst.scripts) do
        local h = S.engineHandlers[name]
        if h and not S.dead then callHandler(S, name, h, ...) end
    end
end
-- onKeyPress / onKeyRelease: MWSE keyDown / keyUp, outside menus only (OpenMW also reports
-- keys in some menus; partial). onQuestUpdate(questId, stage): MWSE journal event.
function RT.onKey(e, name)
    if not state.ready or not state.playerInst then return end
    if tes3.menuMode and tes3.menuMode() then return end
    RT.playerHandlers(name, player.keyEvent(e))
end
function RT.onJournal(e)
    if not state.ready or not state.playerInst or not e.topic then return end
    RT.playerHandlers("onQuestUpdate", tostring(e.topic.id):lower(), e.index)
end

---------------------------------------------------------------- hot reload (settings)
-- Re-instantiate one mod's scripts in place: onSave -> rerun chunk -> onLoad(data).
-- Used when an MCM change touches a converted constant that is read at load time.
function RT.reloadMod(m)
    if not state.ready or m.disabled then return false end
    local saved = {}
    for _, S in ipairs(m.scripts) do
        local h = S.engineHandlers.onSave
        if h then local ok, r = safecall(S.path .. " onSave", h); if ok then saved[S.path] = r end end
    end
    local old = {}
    for _, S in ipairs(m.scripts) do old[S] = true end
    local keep = {}
    for _, t in ipairs(timers) do
        if not old[t.script] then keep[#keep + 1] = t elseif t.name then t.rebind = t.script.path; keep[#keep + 1] = t end
    end
    timers = keep
    dropHandlersOf(function(owner) return old[owner] end)
    settings.dropSubscribers(function(owner) return old[owner] end)
    m.scripts = {}
    for _, spec in ipairs(m.globalSpecs) do
        local S = instantiate(m, spec)
        if S then m.scripts[#m.scripts + 1] = S end
    end
    for _, S in ipairs(m.scripts) do
        if S.engineHandlers.onLoad then safecall(S.path .. " onLoad", S.engineHandlers.onLoad, saved[S.path], nil) end
        for _, t in ipairs(timers) do if t.rebind == S.path then t.script = S; t.rebind = nil end end
    end
    for _, cell in ipairs(tes3.getActiveCells() or {}) do
        for ref in cell:iterateReferences() do
            if not ref.deleted and not ref.disabled and not objects.isTomb(ref) then
                local w = objects.wrap(ref)
                for _, S in ipairs(m.scripts) do
                    local h = S.engineHandlers.onObjectActive
                    if h then RT.defer(function() if w:isValid() then callHandler(S, "onObjectActive", h, w) end end) end
                end
            end
        end
    end
    -- local scripts of this mod: save, detach and re-attach on every active object
    local again = {}
    for key, inst in pairs(state.localActive) do
        for _, S in ipairs(inst.scripts) do
            if S.mod == m then again[#again + 1] = key; break end
        end
    end
    for _, key in ipairs(again) do
        local ref = objects.refOf(state.localActive[key].self)
        RT.detachLocal(key)
        if ref then RT.attachLocal(ref) end
    end
    writeLib(string.format("[omwcompat] %s reloaded to apply changed settings", m.name))
    return true
end

---------------------------------------------------------------- Enabled switch (0.4.0)
-- Off: the mod's state is encoded as if saving (m.frozen), then its global, per-object and
-- player scripts are stopped (marked dead), its timers, activation handlers and settings
-- subscribers dropped. Saves keep writing m.frozen. On: next frame its scripts start from
-- m.frozen like after a load (onLoad, or onInit for scripts with no data), its per-object
-- scripts attach to active objects and get onActive, and its global scripts get
-- onPlayerAdded / onObjectActive / onActorActive / onItemActive for what is active.
-- Interfaces the mod registered stay registered (other mods may hold them).
local function dropOwned(m)
    local function owned(owner) return owner ~= nil and owner.mod == m end
    dropHandlersOf(owned)
    settings.dropSubscribers(owned)
    local keep = {}
    for _, t in ipairs(timers) do if not (t.script and t.script.mod == m) then keep[#keep + 1] = t end end
    timers = keep
end

local function freezeMod(m)
    if not state.ready then return end
    m.frozen = encodeMod(m)
    for key, inst in pairs(state.localActive) do
        local keep = {}
        for _, S in ipairs(inst.scripts) do
            if S.mod == m then S.dead = true else keep[#keep + 1] = S end
        end
        inst.scripts = keep
        if #keep == 0 then
            state.localActive[key] = nil
            if state.playerInst == inst then state.playerInst = nil end
        end
    end
    for _, S in ipairs(m.scripts) do S.dead = true end
    dropOwned(m)
    m.scripts, m.localData = {}, {}
end

local function resumeMod(m)
    if not state.ready or not tes3.player then return end
    local raw = m.frozen
    m.frozen = nil
    loadMod(m, raw)
    RT.attachLocal(tes3.player, m)
    local p = playerObject()
    local function call(name, ...)
        for _, S in ipairs(m.scripts) do
            local h = S.engineHandlers[name]
            if h then callHandler(S, name, h, ...) end
        end
    end
    if p then call("onPlayerAdded", p) end
    local types = objects.types
    for _, cell in ipairs(tes3.getActiveCells() or {}) do
        for ref in cell:iterateReferences() do
            if not ref.deleted and not ref.disabled and not objects.isTomb(ref) and ref ~= tes3.player then
                RT.attachLocal(ref, m)
                local w = objects.wrap(ref)
                call("onObjectActive", w)
                local T = w.type
                if T == types.NPC or T == types.Creature then call("onActorActive", w)
                elseif T and T._isItem then call("onItemActive", w) end
            end
        end
    end
end

function RT.isEnabled(m) return not m.disabled end
function RT.setEnabled(m, on)
    on = on and true or false
    if on == not m.disabled then return end
    settings.setModEnabled(m.name, on)
    if on then
        m.disabled = false
        RT.log("%s enabled", m.name)
        if state.ready then RT.defer(function() if not m.disabled then resumeMod(m) end end) end
    else
        if state.ready then freezeMod(m) end
        m.disabled = true
        RT.log("%s disabled", m.name)
    end
end
function RT.modByName(name) return modsByName[name] end

---------------------------------------------------------------- mwsuite notice
-- Converted mods are maintained by mwsuite; original authors must not get support
-- requests for them. They all appear in one Mod Config Menu entry, "MW Conversions",
-- one tab per mod (see conversions.lua), instead of one list entry each.
RT.MCM_NAME = conversions.NAME
function RT.notice(m)
    local a = conversions.about(m)
    local s = "Unofficial mwsuite conversion of " .. a.title .. " (original author: " .. a.author .. "). " .. conversions.SUPPORT
    if a.license then s = s .. " Original license: " .. a.license .. "." end
    if a.url then s = s .. " Original: " .. a.url end
    return s
end

---------------------------------------------------------------- settings / MCM
local function probeSettings(m)
    for _, spec in ipairs(m.spec.scripts) do instantiate(m, spec, true) end
end
RT.probeSettings = probeSettings
function RT.onModConfigReady()
    RT.mcm = RT.mcm or {}
    for _, m in ipairs(mods) do
        if m.spec.probeSettings then probeSettings(m) end
    end
    if #mods == 0 then return end
    local summaries, template = conversions.build(mods, settings.addTab, settings.closeMod)
    RT.mcm = summaries
    RT.mcmTemplate = template
end

---------------------------------------------------------------- registration
local wired = false
-- Data Files/MWSE/config/omwcompat.json (optional, never written by omwcompat):
--   { "timing": true, "timingLogSeconds": 0 }
function RT.loadTimingConfig()
    local ok, cfg = pcall(mwse.loadConfig, "omwcompat", { timing = true, timingLogSeconds = 0, perfLogSeconds = 0 })
    if not ok or type(cfg) ~= "table" then return end
    timing.setEnabled(cfg.timing ~= false)
    timing.logEvery = tonumber(cfg.timingLogSeconds) or 0
    RT.setPerfLog(cfg.perfLogSeconds)
end
local function wire()
    if wired then return end
    wired = true
    RT.loadTimingConfig()
    event.register(tes3.event.initialized, function() objects.initTypes(); actors.extendTypes(objects.types) end, { priority = 1000 })
    event.register(tes3.event.loaded, RT.noteLoaded, { priority = 1000000 })
    event.register(tes3.event.loaded, RT.onLoaded, { priority = -100 })
    event.register(tes3.event.save, RT.onSave, { priority = 100 })
    event.register(tes3.event.enterFrame, RT.onEnterFrame)
    event.register(tes3.event.activate, RT.onActivate, { priority = 10 })
    event.register(tes3.event.referenceActivated, function(e) RT.queueActive(e.reference) end)
    if tes3.event.referenceDeactivated then
        event.register(tes3.event.referenceDeactivated, function(e) RT.onReferenceDeactivated(e.reference) end)
    end
    event.register(tes3.event.modConfigReady, RT.onModConfigReady)
    if tes3.event.addSound then event.register(tes3.event.addSound, RT.onAddSound, { priority = 1000 }) end
    if tes3.event.addTempSound then event.register(tes3.event.addTempSound, RT.onAddTempSound, { priority = 1000 }) end
    event.register(tes3.event.keyDown, function(e) RT.onKey(e, "onKeyPress") end)
    event.register(tes3.event.keyUp, function(e) RT.onKey(e, "onKeyRelease") end)
    event.register(tes3.event.journal, RT.onJournal)
    if tes3.event.death then event.register(tes3.event.death, RT.onDeath) end
end

-- 0.6.0: the engine event Died (OpenMW sends it to a dead actor's local scripts) from MWSE's death
-- event; delivered next frame like any local event. Only actors with a hosted local script get it.
function RT.onDeath(e)
    local ref = e and e.reference
    if not ref then return end
    local w = objects.wrap(ref)
    local key = w and rawget(w, "_id")
    if key and state.localActive[key] then RT.sendLocalEvent(w, "Died", nil) end
end

-- spec = { mod = "Name", root = "Data Files/MWSE/mods/mwsuite/openmw/Name/omw/", scripts = {{flags={"GLOBAL"}, path="scripts/x.lua"}},
--          meshmap = { ["long/path.nif"] = "omwc/x/abcdef12.nif" }, debug = false,
--          probeSettings = true,      -- collect I.Settings declarations for the MCM at modConfigReady
--          settings = {               -- omw2mwse hard-code conversions (sidecar)
--              group = "omw2mwse_Name", page = { key=, name=, description= },
--              settings = { { key=, name=, description=, renderer=, default=, min=, max=, integer=, apply="live"|"reload" } } } }
function RT.register(spec)
    assert(type(spec) == "table" and spec.mod and spec.root and spec.scripts, "omwcompat.register: bad spec")
    -- runtimeVersion: the omwcompat the mod was converted with (omw2mwse 0.2.3+). The generated
    -- main.lua logs the one mismatch line itself (so it also works with older runtimes); here
    -- the versions only go into the warning for script flags this runtime cannot host.
    local built = spec.runtimeVersion and tostring(spec.runtimeVersion) or nil
    local versions = ""
    if built and built ~= RT.VERSION then
        versions = string.format(" (built for omwcompat %s, loaded %s)", built, RT.VERSION)
    end
    local root = spec.root:gsub("\\", "/")
    if root:sub(-1) ~= "/" then root = root .. "/" end
    local m = { name = spec.mod, builtFor = built, title = spec.title, credits = spec.credits, root = root, spec = spec, scripts = {}, storage = {}, meshmap = {},
        globalSpecs = {}, localSpecs = {}, localData = {}, playerSpecs = {}, customSpecs = {} }
    m.disabled = not settings.modEnabled(m.name)
    modsByName[m.name] = m
    for _, sp in ipairs(spec.scripts) do
        local isGlobal, lflags, skipped = false, {}, {}
        for _, f in ipairs(sp.flags or {}) do
            f = tostring(f):upper()
            if f == "GLOBAL" then isGlobal = true
            elseif f == "PLAYER" then m.playerSpecs[#m.playerSpecs + 1] = { path = sp.path, flags = sp.flags, localFlags = {} }
            elseif f == "CUSTOM" then
                local cs = { path = sp.path, flags = sp.flags, localFlags = {} }
                m.customSpecs[normPath(sp.path)] = cs
                customByPath[normPath(sp.path)] = { m = m, spec = cs }
            elseif LOCAL_FLAGS[f] then lflags[#lflags + 1] = f
            elseif f == "MENU" and spec.probeSettings then
                -- 0.4.1: a MENU script is run once at modConfigReady to collect its I.Settings
                -- pages and groups for the MCM (the settings probe). That is all most MENU
                -- scripts do; menu handlers it returns are reported by the probe.
                m.menuSettingsOnly = m.menuSettingsOnly or {}
                m.menuSettingsOnly[normPath(sp.path)] = true
            else skipped[#skipped + 1] = f end
        end
        if isGlobal then m.globalSpecs[#m.globalSpecs + 1] = sp end
        if #lflags > 0 then m.localSpecs[#m.localSpecs + 1] = { path = sp.path, flags = sp.flags, localFlags = lflags } end
        if #skipped > 0 then
            RT.warn("%s: script flag(s) %s of %s are not hosted (GLOBAL and %s are)%s", spec.mod, table.concat(skipped, ","),
                sp.path, LOCAL_FLAG_NAMES, versions)
        end
    end
    for k, v in pairs(spec.meshmap or {}) do
        local nk = normMesh(k)
        m.meshmap[nk] = v
        state.meshmap[nk] = v
    end
    if spec.debug then RT.debug = true end
    if spec.settings then
        local cs = spec.settings
        m.cfgGroup = cs.group or ("omw2mwse_" .. m.name)
        local pageKey = (cs.page and cs.page.key) or m.cfgGroup
        settings.registerPage(m, { key = pageKey, name = cs.page and cs.page.name or m.name,
            description = cs.page and cs.page.description })
        local reloadKeys, list = {}, {}
        for _, s in ipairs(cs.settings or {}) do
            local note = s.apply == "reload" and "Applies when a save is loaded or when this menu is closed in game."
                or "Applies immediately."
            list[#list + 1] = { key = s.key, name = s.name, description = s.description, renderer = s.renderer,
                default = s.default, min = s.min, max = s.max, integer = s.integer, argument = s.argument, mcmNote = note }
            if s.apply == "reload" then reloadKeys[s.key] = true end
        end
        settings.registerGroup(m, { key = m.cfgGroup, page = pageKey, name = cs.groupName or "Tunables", settings = list,
            permanentStorage = true, order = -1 })
        m.cfgNote = cs.note
        m.reloadPending = false
        m.onSettingChanged = function(groupKey, key)
            if groupKey == m.cfgGroup and reloadKeys[key] then m.reloadPending = true end
        end
        m.onSettingsClosed = function()
            if m.reloadPending and state.ready then
                m.reloadPending = false
                RT.reloadMod(m)
            end
        end
    end
    mods[#mods + 1] = m
    wire()
    mwse.log("[omwcompat %s] registered %s (%d script(s)). %s", RT.VERSION, m.name, #spec.scripts, RT.notice(m))
    return m
end

RT.settings = settings
RT.objects = objects
RT.util = util
RT.serial = serial
-- Read-only inspection and probe hooks for the optional omwcompat_smoketest mod (diag.lua).
RT.diag = require("omwcompat.diag").install(RT, { mods = mods, state = state, actors = actors, settings = settings,
    serial = serial, timing = timing, objects = objects, errCount = errCount, loadHosted = loadHosted })
announce()
return RT
