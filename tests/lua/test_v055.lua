-- omwcompat 0.5.5: day/night swaps keep reusing the same off copies (records and references).
-- LTLO's original LTLO_g.lua runs inside the MWSE mock; the world is saved and loaded between
-- several day/night cycles. After the first cycle nothing new may be created: no Generated
-- record, no reference (live or tombstoned). Written for omwcompat by dej (dejunai).
-- Run from staging/LeaveTheLightsOff via tests/run_lua_tests.sh.
package.path = "Data Files/MWSE/lib/?.lua;" .. os.getenv("TESTS_DIR") .. "/?.lua;" .. package.path
local mock = require("mock_mwse").install({ files = {
    ["meshes\\omwc\\ltlo\\72d5ca40.nif"] = true,
} })
local W = mock.W
local pass, fail = 0, 0
local function check(cond, msg)
    if cond then pass = pass + 1; print("  ok   " .. msg) else fail = fail + 1; print("  FAIL " .. msg) end
end
local function section(s) print("\n== " .. s) end

mock.addLight({ id = "light_de_lantern_01", mesh = "l\\light_de_lantern_01.nif", canCarry = true, name = "Lantern" })
mock.addLight({ id = "light_de_streetlight_01", mesh = "l\\light_de_streetlight_01.nif", canCarry = false })
mock.addLight({ id = "light_paper_lantern_01", mesh = "l\\light_paper_lantern_01.nif", canCarry = true })
local ext = mock.addCell({ id = "Balmora", gridX = -3, gridY = -2 })
local int = mock.addCell({ id = "Balmora, Guild of Mages", isInterior = true })
W.activeCell = ext
mock.placeRef(ext, "light_de_lantern_01", { 100, 200, 300 }, { rotZ = 1.25 })
mock.placeRef(ext, "light_de_lantern_01", { 160, 200, 300 })
mock.placeRef(ext, "light_de_streetlight_01", { 500, 0, 0 }, { scale = 1.5 })
mock.placeRef(ext, "light_de_streetlight_01", { 560, 0, 0 })
mock.placeRef(ext, "light_paper_lantern_01", { 900, 0, 0 })
mock.newPlayer(ext)

dofile("Data Files/MWSE/mods/mwsuite/openmw/LeaveTheLightsOff/main.lua")
local rt = require("omwcompat")
local objects = rt.objects
mock.fire("initialized", {})
mock.setHour(12)
mock.fire("loaded", { newGame = true })

local function genRecords()
    local n = 0
    for _, o in ipairs(W.objectList) do if o.id:find("^Generated:") then n = n + 1 end end
    return n
end
local function allRefs() return #mock.refsIn(ext, true) end
local function liveOff()
    local n = 0
    for _, r in ipairs(mock.refsIn(ext, false)) do if r.object.isOffByDefault then n = n + 1 end end
    return n
end
local function counters() return rt.counters or {} end
local function dayNight(day)
    mock.setHour(day and 12 or 22)
    mock.frames(240)
end
local function saveLoad()
    mock.load(mock.save())
    mock.frames(5)
end

section("first cycle creates the off copies")
dayNight(true)
check(liveOff() == 5, "five off copies by day (" .. liveOff() .. ")")
dayNight(false)
dayNight(true)
local G1, R1 = genRecords(), allRefs()
check(G1 == 3, "three generated records, one per base light (" .. G1 .. ")")
check(R1 == 10, "five originals plus five off copies = 10 references (" .. R1 .. ")")

section("six more day/night cycles, a save/load between every half cycle")
local ok = true
local firstSwap = nil
for cycle = 1, 6 do
    dayNight(false); saveLoad()
    dayNight(true); saveLoad()
    if genRecords() ~= G1 or allRefs() ~= R1 then
        ok = false
        print(string.format("    cycle %d: generated records %d (was %d), references %d (was %d)", cycle, genRecords(), G1, allRefs(), R1))
    end
end
check(ok, "no new Generated record and no new reference after the first cycle")
check(liveOff() == 5, "five live off copies by day after all cycles (" .. liveOff() .. ")")
local c = counters()
local reused = (c.swapReused or 0) + (c.swapResurrected or 0)
check(reused > 0, "the swaps reuse existing copies: live=" .. tostring(c.swapReused) .. " tombstoned=" .. tostring(c.swapResurrected))

section("the tombstone marker on a removed off copy is lost (as after a rebuilt reference)")
dayNight(false)
local stripped = 0
for _, r in ipairs(ext._refs) do
    if not r._gone and r.disabled and objects.isGeneratedId(r.object.id) then
        rawset(r, "_data", nil); rawset(r, "itemData", nil); stripped = stripped + 1
    end
end
check(stripped == 5, "five removed off copies lost their marker (" .. stripped .. ")")
saveLoad()
dayNight(true); saveLoad()
dayNight(false); dayNight(true)
check(allRefs() == R1, "no stacking of new references when the marker is missing (" .. allRefs() .. "/" .. R1 .. ")")
check(liveOff() == 5, "still five live off copies (" .. liveOff() .. ")")

section("LTLO's own saved lookup is lost: the records are found again, not duplicated")
dayNight(false)
mock.fire("save", {})
tes3.player.data.omwcompat_LeaveTheLightsOff = nil
local snap = mock.save()
tes3.player.data.omwcompat_LeaveTheLightsOff = nil
snap.cells = snap.cells
mock.load(snap)
mock.frames(5)
dayNight(true); dayNight(false); dayNight(true)
check(genRecords() == G1, "generated records still " .. G1 .. " (" .. genRecords() .. ")")
check(liveOff() == 5, "five live off copies (" .. liveOff() .. ")")
check(allRefs() == R1, "no new references (" .. allRefs() .. "/" .. R1 .. ")")

section("leaving the cell and coming back across night and day")
W.activeCell = int
mock.setHour(22); mock.frames(240)
mock.setHour(12); mock.frames(240)
W.activeCell = ext
mock.frames(240)
check(genRecords() == G1 and allRefs() == R1 and liveOff() == 5,
    string.format("records %d, references %d, off copies %d", genRecords(), allRefs(), liveOff()))

section("the Off Default flag and the sound gate stay as they were")
local offId
for _, r in ipairs(mock.refsIn(ext, false)) do if r.object.isOffByDefault then offId = r.object.id end end
check(offId and rt.isOffCopyId(offId), "off copy ids are known to the sound gate (" .. tostring(offId) .. ")")
local flagged = true
for _, o in ipairs(W.objectList) do if o.id:find("^Generated:") and not o.isOffByDefault then flagged = false end end
check(flagged, "every generated record has Off Default after load")

section("the totals line in omwcompat.log counts the reuse")
mock.save()
local totals
for _, l in ipairs(mock.libLogs()) do if l:find("totals so far", 1, true) then totals = l end end
local live, res = (totals or ""):match("reused a live copy=(%d+), resurrected a tombstoned copy=(%d+)")
check(totals ~= nil and tonumber(res) and tonumber(res) > 0, "totals: " .. tostring(totals))

local errs = 0
for _, l in ipairs(mock.allLogs()) do if l:find("ERROR") then errs = errs + 1; print("    " .. l:sub(1, 300)) end end
check(errs == 0, "no runtime errors logged")

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
