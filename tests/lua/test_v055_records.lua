-- omwcompat 0.5.5: createRecord finds the record of an identical off-copy draft again.
-- A converted mod that has lost its own lookup (it asks for a new record on every swap) must not
-- add a Generated record per light type per load. Other drafts still get a new record each time,
-- as in OpenMW. Written for omwcompat by dej (dejunai).
package.path = "Data Files/MWSE/lib/?.lua;" .. os.getenv("TESTS_DIR") .. "/?.lua;" .. package.path
local mock = require("mock_mwse").install({})
local W = mock.W
local pass, fail = 0, 0
local function check(c, m) if c then pass = pass + 1; print("  ok   " .. m) else fail = fail + 1; print("  FAIL " .. m) end end
local function section(s) print("\n== " .. s) end

local SYN = (os.getenv("TMPDIR_SYNTH") or "/tmp/omwcompat-synth") .. "-records/"
os.execute("mkdir -p '" .. SYN .. "scripts'")
local f = assert(io.open(SYN .. "scripts/forgetful.lua", "w"))
f:write([[
local types = require('openmw.types')
local world = require('openmw.world')
local function swap(l, off)
  local pos, cell, rot, count = l.position, l.cell, l.rotation, l.count
  local rec = world.createRecord(types.Light.createRecordDraft({ template = types.Light.record(l), isOffByDefault = off }))
  l:remove()
  world.createObject(rec.id, count):teleport(cell, pos, { rotation = rot })
end
return { interfaceName = 'Forgetful', interface = { swap = swap }, engineHandlers = {} }
]])
f:close()

local FIRE = { id = "Fire 40" }
mock.addLight({ id = "light_a", sound = FIRE })
mock.addLight({ id = "light_b", sound = FIRE })
local rt = require("omwcompat")
local objects = rt.objects
rt.register({ mod = "Forgetful", root = SYN, scripts = { { flags = { "GLOBAL" }, path = "scripts/forgetful.lua" } } })
mock.fire("initialized", {})
local ext = mock.addCell({ id = "Pelagiad", gridX = 0, gridY = -8 })
W.activeCell = ext
mock.placeRef(ext, "light_a", { 100, 0, 0 })
mock.placeRef(ext, "light_b", { 300, 0, 0 })
mock.placeRef(ext, "light_a", { 500, 0, 0 })
mock.newPlayer(ext)
mock.fire("loaded", { newGame = true })
mock.frames(3)

local function gen()
    local n = 0
    for _, o in ipairs(W.objectList) do if o.id:find("^Generated:") then n = n + 1 end end
    return n
end
local function refAt(x)
    for _, r in ipairs(ext._refs) do if not r._gone and not r.disabled and r.position.x == x then return r end end
end
local function swapAll(off)
    local T = rt.getInterface("Forgetful")
    for _, x in ipairs({ 100, 300, 500 }) do
        local r = refAt(x)
        if r then T.swap(objects.wrap(r), off) end
    end
    mock.frames(3)
end
local function backToOriginals()
    -- day to night: the originals come back (what a mod does when it swaps back)
    for _, r in ipairs(ext._refs) do
        if not r._gone and not r.disabled and objects.isGeneratedId(r.object.id) then objects.wrap(r):remove() end
    end
    for _, r in ipairs(ext._refs) do
        if not r._gone and r.disabled and r.object.id:find("^light_") then
            objects.setTomb(r, false); r:enable()
        end
    end
    mock.frames(3)
end

section("an identical off-copy draft finds its record again")
swapAll(true)
check(gen() == 2, "two light types give two records (" .. gen() .. ")")
local ids = {}
for _, r in ipairs(ext._refs) do if not r._gone and not r.disabled and objects.isGeneratedId(r.object.id) then ids[r.position.x] = r.object.id end end
check(ids[100] == ids[500] and ids[100] ~= ids[300], "the two light_a refs share one record, light_b has its own")
for i = 1, 4 do
    backToOriginals()
    mock.load(mock.save()); mock.frames(3)
    swapAll(true)
end
check(gen() == 2, "after four more cycles with a save/load each: still 2 Generated records (" .. gen() .. ")")
check((rt.counters.recordsReused or 0) > 0, "records reused counter above 0 (" .. tostring(rt.counters.recordsReused) .. ")")
local flagged = true
for _, o in ipairs(W.objectList) do if o.id:find("^Generated:") and not o.isOffByDefault then flagged = false end end
check(flagged, "every record keeps Off Default")
check(rt.isOffCopyId(ids[100]) and rt.isOffCopyId(ids[300]), "ids stay known to the sound gate")

section("other drafts are not folded together")
backToOriginals()
local before = gen()
swapAll(false)
local mid = gen()
backToOriginals()
swapAll(false)
check(mid == before + 3 and gen() == mid + 3, "drafts without Off Default get a new record each time (" .. before .. " -> " .. mid .. " -> " .. gen() .. ")")

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
