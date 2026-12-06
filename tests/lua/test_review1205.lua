-- omwcompat: review of the Dec 4-5 2026 sessions. A 'loaded' handler that claims the event must not
-- leave omwcompat uninitialized, the restore line names the records, and a totals line shows how
-- often the sound gate and the swap reuse fired.
-- Written for omwcompat by dej (dejunai).
package.path = "Data Files/MWSE/lib/?.lua;" .. os.getenv("TESTS_DIR") .. "/?.lua;" .. package.path
local mock = require("mock_mwse").install({})
local W = mock.W
local pass, fail = 0, 0
local function check(c, m) if c then pass = pass + 1; print("  ok   " .. m) else fail = fail + 1; print("  FAIL " .. m) end end
local function section(s) print("\n== " .. s) end
local function logs(pat)
    local n = 0
    for _, l in ipairs(mock.allLogs()) do if l:find(pat, 1, true) then n = n + 1 end end
    return n
end

local SYN = (os.getenv("TMPDIR_SYNTH") or "/tmp/omwcompat-synth") .. "-review1205/"
os.execute("mkdir -p '" .. SYN .. "scripts'")
local f = assert(io.open(SYN .. "scripts/swap.lua", "w"))
f:write([[
local types = require('openmw.types')
local world = require('openmw.world')
local data = { reverseRecordLookup = {}, generatedRecords = {} }
local function offOf(l)
  local rec = data.generatedRecords[l.recordId]
  if not rec then
    local r = world.createRecord(types.Light.createRecordDraft({ template = types.Light.record(l), isOffByDefault = true }))
    rec = r.id
    data.generatedRecords[l.recordId] = rec
    data.reverseRecordLookup[rec] = l.recordId
  end
  return rec
end
local function place(cell, pos, rot, count, recordId)
  return world.createObject(recordId, count):teleport(cell, pos, { rotation = rot })
end
return {
  interfaceName = 'TRv', interface = {
    swapOff = function(l)
      local pos, cell, rot, count = l.position, l.cell, l.rotation, l.count
      local rec = offOf(l)
      l:remove()
      return place(cell, pos, rot, count, rec)
    end,
    placeAgain = function(cell, pos, recordId) return place(cell, pos, nil, 1, recordId) end,
    offRecord = function(id) return data.generatedRecords[id] end,
  },
  engineHandlers = {
    onSave = function() return data end,
    onLoad = function(d) if d then data = d end end,
  },
}
]])
f:close()

local FIRE = { id = "Fire 40", filename = "Fx\\envrn\\fire.wav" }
mock.addLight({ id = "light_torch_01", sound = FIRE })
local rt = require("omwcompat")
local objects = rt.objects
rt.register({ mod = "ReviewTest", root = SYN, scripts = { { flags = { "GLOBAL" }, path = "scripts/swap.lua" } } })
mock.fire("initialized", {})
local ext = mock.addCell({ id = "Seyda Neen", gridX = -2, gridY = -9 })
W.activeCell = ext
local torch = mock.placeRef(ext, "light_torch_01", { 100, 0, 0 })
mock.newPlayer(ext)

section("1. another mod claims 'loaded' before omwcompat's handler")
-- real MWSE stops the event at the first handler that returns non-nil; the mock stops on false
event.register("loaded", function() return false end, { priority = 0 })
mock.fire("loaded", { newGame = true })
check(rt.getInterface("TRv") == nil, "after the claimed event omwcompat has not started the mod's scripts")
mock.frames(2)
local T = rt.getInterface("TRv")
check(T ~= nil, "the first frame initializes omwcompat late (interface TRv available)")
check(logs("the 'loaded' event did not reach omwcompat") == 1, "a WARNING line says so, once")
mock.frames(3)
check(logs("the 'loaded' event did not reach omwcompat") == 1, "later frames do not repeat it")
local inMwse, inLib = 0, 0
for _, l in ipairs(W.logs) do if l:find("did not reach omwcompat", 1, true) then inMwse = inMwse + 1 end end
for _, l in ipairs(mock.libLogs()) do if l:find("did not reach omwcompat", 1, true) then inLib = inLib + 1 end end
check(inLib == 1 and inMwse == 0, "the WARNING goes to omwcompat.log, not MWSE.log (lib " .. inLib .. ", MWSE " .. inMwse .. ")")

section("2. a normal load does not trigger the late path")
local before = logs("the 'loaded' event did not reach omwcompat")
-- drop the claimer so the event reaches omwcompat as it does in a normal session
for i = #W.handlers.loaded, 1, -1 do
    local h = W.handlers.loaded[i]
    if h.priority == 0 then table.remove(W.handlers.loaded, i) end
end
mock.fire("loaded", { newGame = false })
mock.frames(3)
check(logs("the 'loaded' event did not reach omwcompat") == before, "no warning when onLoaded ran by itself")

section("3. restore line names the records; totals line after a save")
T = rt.getInterface("TRv")
T.swapOff(objects.wrap(torch))
mock.frames(2)
local offRecId = T.offRecord("light_torch_01")
tes3.getObject(offRecId).isOffByDefault = false
mock.load(mock.save())
mock.frames(2)
local named = false
for _, l in ipairs(mock.allLogs()) do
    if l:find("restored 'off by default' on 1 ", 1, true) and l:find(offRecId, 1, true) then named = true end
end
check(named, "restored line lists " .. tostring(offRecId))
T = rt.getInterface("TRv")
local offRef
for _, r in ipairs(ext._refs) do if not r._gone and not r.disabled and objects.isGeneratedId(r.object.id) then offRef = r end end
T.placeAgain(objects.wrap(offRef).cell, offRef.position, offRef.object.id)    -- reuses the live copy
mock.frames(1)
local e = { reference = offRef, sound = FIRE, flags = 1 }
mock.fire("addSound", e)
check(e.block == true, "gate blocked the off copy's own loop")
mock.save()
local totals
for _, l in ipairs(mock.allLogs()) do if l:find("totals so far", 1, true) then totals = l end end
check(totals ~= nil and totals:find("offCopy=1", 1, true) and totals:find("reused a live copy=1", 1, true),
    "a save writes the totals: " .. tostring(totals))
local n1 = logs("totals so far")
mock.save()
check(logs("totals so far") == n1, "a second save with nothing new writes no new totals line")

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
