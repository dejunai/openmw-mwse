-- omwcompat: generated off copies whose record lost the "off by default" flag stay silent
-- (mwsoundguard "Fire 40" repeats on LTLO generated torches, Dec 2026). Saves written by 0.5.0
-- list LTLO's generated torches without the flag (sss_q_1796317612.ess: Generated:0x5/0x8/0xb/0xc).
-- Run from staging/LeaveTheLightsOff via tests/run_lua_tests.sh. Written for omwcompat by dej (dejunai).
package.path = "Data Files/MWSE/lib/?.lua;" .. os.getenv("TESTS_DIR") .. "/?.lua;" .. package.path
local mock = require("mock_mwse").install({})
local W = mock.W
local pass, fail = 0, 0
local function check(c, m) if c then pass = pass + 1; print("  ok   " .. m) else fail = fail + 1; print("  FAIL " .. m) end end
local function section(s) print("\n== " .. s) end

local SYN = (os.getenv("TMPDIR_SYNTH") or "/tmp/omwcompat-synth") .. "-offcopy/"
os.execute("mkdir -p '" .. SYN .. "scripts'")
local f = assert(io.open(SYN .. "scripts/swap.lua", "w"))
f:write([[
local types = require('openmw.types')
local world = require('openmw.world')
local data = { reverseRecordLookup = {} }
local function swap(l)
  local pos, cell, rot, count = l.position, l.cell, l.rotation, l.count
  local rec = world.createRecord(types.Light.createRecordDraft({ template = types.Light.record(l), isOffByDefault = true }))
  data.reverseRecordLookup[rec.id] = l.recordId
  l:remove()
  world.createObject(rec.id, count):teleport(cell, pos, { rotation = rot })
end
return {
  interfaceName = 'TOff', interface = { swap = function(l) swap(l) end },
  engineHandlers = {
    onSave = function() return data end,
    onLoad = function(d) if d then data = d end end,
  },
}
]])
f:close()

local FIRE = { id = "Fire 40" }
mock.addLight({ id = "light_torch_01", sound = FIRE })
mock.addLight({ id = "light_vanilla_off", sound = FIRE, isOffByDefault = true })
local rt = require("omwcompat")
local objects = rt.objects
rt.register({ mod = "OffCopyTest", root = SYN, scripts = { { flags = { "GLOBAL" }, path = "scripts/swap.lua" } } })
mock.fire("initialized", {})
local ext = mock.addCell({ id = "Pelagiad", gridX = 0, gridY = -8 })
W.activeCell = ext
local torch = mock.placeRef(ext, "light_torch_01", { 100, 0, 0 })
local voff = mock.placeRef(ext, "light_vanilla_off", { 700, 0, 0 })
mock.newPlayer(ext)
mock.fire("loaded", { newGame = true })
mock.frames(3)
local T = rt.getInterface("TOff")

local function liveAt(x)
    for _, r in ipairs(ext._refs) do
        if not r._gone and not r.disabled and r.position.x == x then return r end
    end
end
local function startsOf(r) return W.loopStarts[r] or 0 end

section("swap to an off copy, then the copy's record loses the off-by-default flag")
T.swap(objects.wrap(torch))
mock.frames(3)
local off = liveAt(100)
check(off and objects.isGeneratedId(off.object.id) and off.object.isOffByDefault, "torch swapped to a Generated off copy with the flag")
check(rt.isOffCopyId(off.object.id), "the runtime recorded the draft's off-by-default request (" .. tostring(off.object.id) .. ")")
local silenced = 0
for _, x in ipairs(W.sounds) do if x.op == "remove" and x.ref == off and x.sound == nil then silenced = silenced + 1 end end
check(silenced >= 1, "placing the off copy stopped whatever could play on it")
off.object.isOffByDefault = false          -- as in the 0.5.0 save: flag not set on the saved record
W.notPlayingQuirk = false
mock.engineSounds(6)
check(startsOf(off) == 0, "engine restart attempts blocked although the record flag is missing (" .. startsOf(off) .. " starts)")
local e = { reference = off, sound = FIRE, flags = 1 }
check(mock.fire("addSound", e) == false and e.block == true, "addSound of the record's own loop is blocked and claimed")

section("vanilla off-by-default content lights are untouched")
mock.engineSounds(2)
check(startsOf(voff) >= 1 and W.loops[voff] == true, "a vanilla off-by-default record still plays its loop")

section("save / load: the runtime list of off copies survives")
local snap = mock.save()
mock.load(snap)
mock.frames(3)
local off2 = liveAt(100)
check(off2 and off2.object.isOffByDefault and objects.isGeneratedId(off2.object.id), "after load: the Off Default bit was restored on the saved generated copy")
check(rt.isOffCopyId(off2.object.id), "after load: saved offCopies still names it")
for r in pairs(W.loopStarts) do W.loopStarts[r] = nil end
mock.engineSounds(6)
check(startsOf(off2) == 0, "after load: still silent (" .. startsOf(off2) .. " starts)")

section("old 0.5.0 save: recover the off copy from the converted mod's saved reverseRecordLookup")
local pdata = tes3.player.data
pdata.omwcompat_rt = nil                   -- 0.5.0 runtime payload had no offCopies
mock.load(snap)
-- re-create the 0.5.0 situation: runtime payload gone, mod payload with reverseRecordLookup kept
local pdata2 = tes3.player.data
local kept = {}
for k, v in pairs(pdata2) do if type(k) == "string" and k:sub(1, 10) == "omwcompat_" and k ~= "omwcompat_rt" then kept[k] = v end end
for k in pairs(pdata2) do if type(k) == "string" and k:sub(1, 10) == "omwcompat_" then pdata2[k] = nil end end
for k, v in pairs(kept) do pdata2[k] = v end
mock.fire("loaded", {})
mock.frames(3)
local off3 = liveAt(100)
check(off3 and objects.isGeneratedId(off3.object.id), "old save: generated copy present")
check(rt.isOffCopyId(off3.object.id), "old save: recovered from the mod's reverseRecordLookup")
for r in pairs(W.loopStarts) do W.loopStarts[r] = nil end
mock.engineSounds(6)
check(startsOf(off3) == 0, "old save: off copy silent (" .. startsOf(off3) .. " starts)")

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
