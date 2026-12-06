-- omwcompat 0.5.3: per-frame cost in busy exteriors.
--   1. nearby.* lists are kept between frames and rebuilt when something changed or after
--      NEARBY_MAX_AGE seconds; deleted and disabled references are skipped by iterateReferences;
--   2. local scripts without onUpdate are checked every LOCAL_CHECK_FRAMES frames, and right
--      before one of their timers fires;
--   3. world.mwscript.getGlobalScript returns one object per id and still reads live values;
--   4. off-copy swaps scan only references of the light's own type;
--   5. util vectors keep their results;
--   6. the opt-in perf line (perfLogSeconds) goes to omwcompat.log only and is off by default.
-- Run from staging/LeaveTheLightsOff via tests/run_lua_tests.sh. Written for omwcompat by dej (dejunai).
package.path = "Data Files/MWSE/lib/?.lua;" .. os.getenv("TESTS_DIR") .. "/?.lua;" .. package.path
local mock = require("mock_mwse").install({})
local W = mock.W
local pass, fail = 0, 0
local function check(c, m) if c then pass = pass + 1; print("  ok   " .. m) else fail = fail + 1; print("  FAIL " .. m) end end
local function section(s) print("\n== " .. s) end

local SYN = (os.getenv("TMPDIR_SYNTH") or "/tmp/omwcompat-synth") .. "-v053/"
os.execute("mkdir -p '" .. SYN .. "scripts'")
local function write(rel, text)
    local f = assert(io.open(SYN .. rel, "w")); f:write(text); f:close()
end
write("scripts/tick.lua", [[
local async = require('openmw.async')
local self = require('openmw.self')
local function tick()
    print('TICK ' .. self.recordId)
    async:newUnsavableSimulationTimer(1, tick)
end
async:newUnsavableSimulationTimer(1, tick)
return {}
]])
write("scripts/glob.lua", [[
local world = require('openmw.world')
local last
return { engineHandlers = { onUpdate = function()
    local g = world.mwscript.getGlobalScript('wet_monitor')
    local v = g.variables.actweather
    if v ~= last then print('WEATHER ' .. tostring(v)); last = v end
end } }
]])

local CT = tes3.objectType
mock.addObject({ id = "rat", objectType = CT.creature, aiConfig = { fight = 0 }, health = 10, inventory = {} })
mock.addObject({ id = "guar", objectType = CT.creature, aiConfig = { fight = 0 }, health = 10, inventory = {} })
mock.addObject({ id = "fargoth", objectType = CT.npc, aiConfig = { fight = 0 }, health = 30, inventory = {} })
mock.addObject({ id = "rock", objectType = CT.static })
mock.addScript("wet_monitor", { actweather = 0 })

local rt = require("omwcompat")
local actors = require("omwcompat.actors")
local objects = rt.objects
rt.register({ mod = "PerfProbe", root = SYN, scripts = {
    { flags = { "CREATURE" }, path = "scripts/tick.lua" },
    { flags = { "GLOBAL" }, path = "scripts/glob.lua" },
} })
mock.fire("initialized", {})
local ext = mock.addCell({ id = "Seyda Neen", gridX = -2, gridY = -9 })
W.activeCell = ext
local rats = {}
for i = 1, 4 do rats[i] = mock.placeRef(ext, "rat", { i * 100, 0, 0 }) end
local guar = mock.placeRef(ext, "guar", { 900, 0, 0 })
local npc = mock.placeRef(ext, "fargoth", { 1000, 0, 0 })
for i = 1, 50 do mock.placeRef(ext, "rock", { i, i, 0 }) end
local player = mock.newPlayer(ext)
for _, r in ipairs(rats) do mock.addMobile(r, { hp = 10 }) end
mock.addMobile(guar, { hp = 10 }); mock.addMobile(npc, { hp = 30 }); mock.addMobile(player, { hp = 100 })
mock.fire("loaded", { newGame = true })
mock.frames(2, 0.05)

local function libCount(pat, from)
    local n = 0
    for i, line in ipairs(mock.libLogs()) do if i >= (from or 1) and line:find(pat, 1, true) then n = n + 1 end end
    return n
end

section("nearby lists kept between frames")
local perf = objects.perf
local l1 = actors.collectNearby("actors")
check(#l1 == 7, "7 actors: 5 creatures, 1 NPC, the player (" .. #l1 .. ")")
local b0, r0 = perf.nearbyBuilds, perf.nearbyReuses
mock.frame(0.05)
local l2 = actors.collectNearby("actors")
check(l2 == l1 and perf.nearbyBuilds == b0 and perf.nearbyReuses == r0 + 1, "next frame: the same list, no rebuild")
mock.frames(6, 0.05) -- 0.3 s > NEARBY_MAX_AGE
local l3 = actors.collectNearby("actors")
check(l3 ~= l1 and perf.nearbyBuilds == b0 + 1, "rebuilt after NEARBY_MAX_AGE (" .. actors.NEARBY_MAX_AGE .. " s)")
local rat5 = mock.placeRef(ext, "rat", { 1200, 0, 0 })
mock.addMobile(rat5, { hp = 10 })
mock.fire("referenceActivated", { reference = rat5 })
mock.frame(0.05)
check(#actors.collectNearby("actors") == 8, "a newly active reference shows up on the next read")
rats[1].disabled = true
mock.fire("referenceDeactivated", { reference = rats[1] })
mock.frame(0.05)
local l4 = actors.collectNearby("actors")
local hasDisabled = false
for _, o in ipairs(l4) do if objects.refOf(o) == rats[1] then hasDisabled = true end end
check(#l4 == 7 and not hasDisabled, "a disabled reference is gone from the list")
objects.wrap(rats[2]):remove()
mock.frame(0.05)
local l5 = actors.collectNearby("actors")
local hasRemoved = false
for _, o in ipairs(l5) do if objects.refOf(o) == rats[2] then hasRemoved = true end end
check(not hasRemoved, "an object removed by a script is gone from the list on the next read")
local s0 = perf.nearbyBuilds
mock.load(mock.save())
mock.frame(0.05)
actors.collectNearby("actors")
check(perf.nearbyBuilds == s0 + 1, "loading a save drops the kept lists")

section("local scripts: staggered checks, timers")
mock.load(mock.save())
local refsNow = {}
for _, r in ipairs(ext._refs) do if r.object.id == "rat" and not r.disabled and not r._gone then refsNow[#refsNow + 1] = r end end
mock.frames(4, 0.05)
local lp = rt.localPerf
local c0 = lp.checks
mock.frames(20, 0.05)
local nInst = 0
for _ in pairs(rt._state.localActive) do nInst = nInst + 1 end
local per = (lp.checks - c0) / 20
check(nInst >= 4 and per <= nInst / rt.LOCAL_CHECK_FRAMES + 1,
    string.format("%d timer-only instances: %.1f checks/frame, not %d", nInst, per, nInst))
-- timer at 1 s intervals; disable a rat between two checks and right before its timer
local victim = refsNow[1]
local from = #mock.libLogs() + 1
mock.frames(25, 0.05)
check(libCount("TICK rat", from) >= #refsNow, "timers tick for every rat (" .. libCount("TICK rat", from) .. ")")
local sk0 = rt.timerPerf.skippedInactive
victim.disabled = true   -- another mod disables it; no referenceDeactivated
-- hold off its staggered check so only the timer path can notice
local vinst = rt._state.localActive[objects.refId(victim, false)]
if vinst then vinst.checkAt = math.huge end
from = #mock.libLogs() + 1
local before = libCount("TICK", 1)
mock.frames(40, 0.05)
local key = objects.refId(victim, false)
check(rt._state.localActive[key] == nil, "the disabled creature's script was detached")
local ticks = libCount("TICK rat", from)
check(ticks <= 2 * (#refsNow - 1) + 0, "its timer did not run after it was disabled (" .. ticks .. " rat ticks in 2 s for " .. (#refsNow - 1) .. " rats)")
check(rt.timerPerf.skippedInactive == sk0 + 1, "caught right before its timer: one timer skipped, then detached")
check(before > 0, "ticks logged before")

section("getGlobalScript: one object, live values")
from = #mock.libLogs() + 1
W.scripts["wet_monitor"]._vars.actweather = 3
mock.frames(2, 0.05)
check(libCount("WEATHER 3", from) == 1, "the change is read through the kept object")
local g1 = rt.getGlobalScript("wet_monitor")
check(g1 == rt.getGlobalScript("WET_MONITOR"), "same object for the same id, any case")
check(rt.getGlobalScript("wet_monitor", "p") ~= g1, "a player argument still gets its own object")
check(rt.getGlobalScript("no_such_script") == nil, "unknown id: nil")
g1.variables.actweather = 5
check(W.scripts["wet_monitor"]._vars.actweather == 5, "writes go through")

section("off-copy swap scans only the light's type")
local guarNow
for _, r in ipairs(ext._refs) do if r.object.id == "guar" and not r._gone then guarNow = r end end
local v0, sc0 = perf.refScanVisits, perf.refScans
local hit = objects.findLive(ext, "guar", guarNow.position)
check(hit ~= nil and hit == guarNow, "findLive finds the reference")
local visits = perf.refScanVisits - v0
check(perf.refScans == sc0 + 1 and visits <= 6, "it visits creatures only, not the 50 statics and the NPC (" .. visits .. ")")
local hidden = mock.placeRef(ext, "guar", { 5000, 0, 0 })
hidden.disabled = true
check(objects.findLive(ext, "guar", hidden.position) == nil, "a disabled reference is not live")

section("vectors")
local util = require("omwcompat.util")
local v3 = util.vector3
local a, b = v3(1, 2, 3), v3(4, 5, 6)
local s = a + b
check(s.x == 5 and s.y == 7 and s.z == 9, "add")
local d = b - a
check(d.x == 3 and d.y == 3 and d.z == 3, "sub")
check(a * b == 32, "vector * vector is the dot product")
local m = a * 2
check(m.x == 2 and m.y == 4 and m.z == 6, "scale")
local q = b / 2
check(q.x == 2 and q.y == 2.5 and q.z == 3, "divide")
local n = -a
check(n.x == -1 and n.y == -2 and n.z == -3, "negate")
check(math.abs(v3(3, 4, 0):length() - 5) < 1e-9, "length")
local c = a:cross(b)
check(c.x == -3 and c.y == 6 and c.z == -3, "cross")
local e = a:emul(b)
check(e.x == 4 and e.y == 10 and e.z == 18, "emul")
local v2 = util.vector2(3, 4)
check(v2:length() == 5 and (v2 + util.vector2(1, 1)).x == 4 and v2 * util.vector2(1, 2) == 11, "vector2 ops")
local v4 = util.vector4(1, 2, 3, 4)
check((v4 + v4).w == 8 and v4:dot(v4) == 30, "vector4 ops")
check(a.x == 1 and a.y == 2 and a.z == 3 and b.x == 4, "operands unchanged")

section("perf line")
check(libCount("] perf:", 1) == 0, "off by default")
local fakeNow = 1000
rt._perfClock = function() return fakeNow end
W.config = { omwcompat = { perfLogSeconds = 3 } }
rt.loadTimingConfig()
mock.frame(0.05)
fakeNow = fakeNow + 11
mock.frames(5, 0.05)
local nLib = libCount("] perf:", 1)
local nM = 0
for _, line in ipairs(mock.mwseLogs()) do if line:find("perf:", 1, true) then nM = nM + 1 end end
check(nLib == 1, "one perf line after 10 s (values under 10 are raised to 10): " .. nLib)
check(nM == 0, "nothing in MWSE.log")
local pl
for _, line in ipairs(mock.libLogs()) do if line:find("] perf:", 1, true) then pl = line end end
check(pl and pl:find("[omwcompat " .. rt.VERSION .. "] perf:", 1, true) and pl:find("nearby rebuilds", 1, true) and pl:find("Lua heap", 1, true), "line: " .. tostring(pl))
W.config = { omwcompat = { perfLogSeconds = 0 } }
rt.loadTimingConfig()
fakeNow = fakeNow + 100
mock.frames(3, 0.05)
check(libCount("] perf:", 1) == 1, "perfLogSeconds 0 turns it off")
rt._perfClock = nil

section("errors")
local errs = {}
for _, line in ipairs(mock.allLogs()) do if line:find("ERROR", 1, true) then errs[#errs + 1] = line end end
check(#errs == 0, "no runtime errors (" .. (errs[1] or "") .. ")")
print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
