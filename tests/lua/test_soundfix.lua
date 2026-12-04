-- omwcompat: sound fixes continued (Dec 2026): Off Default bit enforced on generated off copies
-- and restored on load, off-copy rule also on addTempSound, idempotent swaps that reuse live or
-- tombstoned references, and a per-reference rate limit on own-loop restarts of generated lights.
-- Written for omwcompat by dej (dejunai).
package.path = "Data Files/MWSE/lib/?.lua;" .. os.getenv("TESTS_DIR") .. "/?.lua;" .. package.path
local mock = require("mock_mwse").install({})
local W = mock.W
local pass, fail = 0, 0
local function check(c, m) if c then pass = pass + 1; print("  ok   " .. m) else fail = fail + 1; print("  FAIL " .. m) end end
local function section(s) print("\n== " .. s) end

local SYN = (os.getenv("TMPDIR_SYNTH") or "/tmp/omwcompat-synth") .. "-soundfix/"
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
  interfaceName = 'TSf', interface = {
    swapOff = function(l)
      local pos, cell, rot, count = l.position, l.cell, l.rotation, l.count
      local rec = offOf(l)
      l:remove()
      return place(cell, pos, rot, count, rec)
    end,
    -- a second placement of the same off record at the same spot without removing anything
    placeAgain = function(cell, pos, recordId) return place(cell, pos, nil, 1, recordId) end,
    swapOn = function(l, originalId)
      local pos, cell, rot, count = l.position, l.cell, l.rotation, l.count
      l:remove()
      return place(cell, pos, rot, count, originalId)
    end,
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
local ROPE = { id = "plx_swingrope", filename = "plx_snd\\swingrope.WAV" }
mock.addLight({ id = "light_torch_01", sound = FIRE })
mock.addLight({ id = "light_de_streetlight_01_223", sound = ROPE })
mock.addLight({ id = "light_vanilla_off", sound = FIRE, isOffByDefault = true })
local rt = require("omwcompat")
local objects = rt.objects
rt.register({ mod = "SoundFixTest", root = SYN, scripts = { { flags = { "GLOBAL" }, path = "scripts/swap.lua" } } })
mock.fire("initialized", {})
local ext = mock.addCell({ id = "Pelagiad", gridX = 0, gridY = -8 })
W.activeCell = ext
local torch = mock.placeRef(ext, "light_torch_01", { 100, 0, 0 })
local street = mock.placeRef(ext, "light_de_streetlight_01_223", { 300, 0, 0 })
local voff = mock.placeRef(ext, "light_vanilla_off", { 700, 0, 0 })
mock.newPlayer(ext)
mock.fire("loaded", { newGame = true })
mock.frames(3)
local T = rt.getInterface("TSf")

local function refsOfRecord(id, includeDisabled)
    local out = {}
    for _, r in ipairs(ext._refs) do
        if not r._gone and (includeDisabled or not r.disabled) and r.object.id == id then out[#out + 1] = r end
    end
    return out
end
local function liveGenerated()
    local out = {}
    for _, r in ipairs(ext._refs) do
        if not r._gone and not r.disabled and objects.isGeneratedId(r.object.id) then out[#out + 1] = r end
    end
    return out
end

section("1. Off Default bit: enforced on creation, restored on load")
-- simulate an engine that drops the bit when it is set through the draft (torch copies in the save)
T.swapOff(objects.wrap(torch))
mock.frames(2)
local offRecId = T.offRecord("light_torch_01")
local offRec = tes3.getObject(offRecId)
check(offRec and offRec.isOffByDefault == true, "generated torch off copy has the Off Default bit (" .. tostring(offRecId) .. ")")
check(offRec and offRec.modified == true, "generated off copy marked modified so the save writes it")
-- old save: bit missing on the record; load repairs it from the saved offCopies list
offRec.isOffByDefault = false
local snap = mock.save()
mock.load(snap)
mock.frames(2)
local offRec2 = tes3.getObject(offRecId)
check(offRec2 and offRec2.isOffByDefault == true, "after load: Off Default bit restored on the generated off copy")
local restored = 0
for _, l in ipairs(mock.allLogs()) do if l:find("restored 'off by default'", 1, true) then restored = restored + 1 end end
check(restored >= 1, "restore logged once in the library log")

section("2. off-copy rule on addTempSound (sound object and file path)")
local offRef = liveGenerated()[1]
check(offRef ~= nil, "off copy reference is live")
offRef.object.isOffByDefault = false   -- rely on the tracked off-copy id
local et = { reference = offRef, sound = FIRE, flags = 1 }
check(mock.fire("addTempSound", et) == false and et.block == true, "addTempSound of the record's own sound is blocked")
local ep = { reference = offRef, path = "sound/fx/envrn/fire.wav", flags = 1 }
check(mock.fire("addTempSound", ep) == false and ep.block == true, "addTempSound by file path of the record's own sound is blocked")
local eo = { reference = offRef, path = "sound\\fx\\envrn\\thunder.wav", flags = 0 }
check(mock.fire("addTempSound", eo) ~= false and not eo.block, "a different file on the off copy is not blocked by the off-copy rule")

section("3. idempotent swaps: reuse a live off copy, reuse a tombstoned created ref")
local before = #liveGenerated()
T.placeAgain(objects.wrap(offRef).cell, offRef.position, offRef.object.id)
mock.frames(1)
check(#liveGenerated() == before, "placing the same off record again at the same spot did not add a reference (" .. #liveGenerated() .. ")")
-- day/night cycles: off -> on -> off must reuse the same created reference
local createdRefs = function()
    local n = 0
    for _, r in ipairs(ext._refs) do if not r._gone and objects.isGeneratedId(r.object.id) then n = n + 1 end end
    return n
end
local n0 = createdRefs()
local copyW = objects.wrap(offRef)
T.swapOn(copyW, "light_torch_01")
mock.frames(1)
local liveTorch = refsOfRecord("light_torch_01")
check(#liveTorch == 1 and liveTorch[1].position.x == 100 and not objects.isTomb(liveTorch[1]), "back on: the original torch reference is live again (tombstone resurrected)")
T.swapOff(objects.wrap(torch))
mock.frames(1)
check(createdRefs() == n0, "off again: the tombstoned created off copy was reused, no new reference (" .. createdRefs() .. "/" .. n0 .. ")")
check(#liveGenerated() == 1, "exactly one live off copy at the torch spot")

section("4. per-reference rate limit on own-loop restarts of generated lights")
rt.resetLoopRateLimit()
-- make a generated copy that is NOT an off copy so only the rate limit can act
local genLit = street.object:createCopy({ id = "Generated:0x7f" })
genLit.sound = ROPE
local litRef = mock.placeRef(ext, "Generated:0x7f", { 900, 0, 0 })
local allowed, blocked = 0, 0
for _ = 1, 8 do
    local e = { reference = litRef, sound = ROPE, flags = 1 }
    if mock.fire("addSound", e) == false or e.block then blocked = blocked + 1 else allowed = allowed + 1 end
end
check(allowed == rt.loopRateLimit.max and blocked == 8 - rt.loopRateLimit.max,
    "generated light: first " .. rt.loopRateLimit.max .. " own-loop starts pass, the rest are blocked (" .. allowed .. " allowed, " .. blocked .. " blocked)")
local lines = 0
for _, l in ipairs(mock.allLogs()) do if l:find("sound rate limit:", 1, true) then lines = lines + 1 end end
check(lines == 1, "one rate-limit line in the library log (" .. lines .. ")")
-- another reference of the same record is counted separately
local litRef2 = mock.placeRef(ext, "Generated:0x7f", { 950, 0, 0 })
local e2 = { reference = litRef2, sound = ROPE, flags = 1 }
check(mock.fire("addSound", e2) ~= false and not e2.block, "another reference of the same generated light is not limited by the first")
-- vanilla light never limited
local vb = 0
for _ = 1, 8 do
    local e = { reference = voff, sound = FIRE, flags = 1 }
    if mock.fire("addSound", e) == false or e.block then vb = vb + 1 end
end
check(vb == 0, "vanilla light: repeated own-loop starts are not rate limited")
print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
