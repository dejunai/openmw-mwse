-- omwcompat 0.6.0: support added for the Nexus survey (2026-12-07). Each section is modeled on the
-- calls of one mod (Sneak Fatigue Drain, Reset Service Providers, Alarmed Morrowind, Daedra Use
-- Bound Equipment, Stolen Goods Progression, Shelf Control); the scripts below are written for the
-- tests, not copied from the mods. Written for omwcompat by dej (dejunai).
package.path = "Data Files/MWSE/lib/?.lua;" .. os.getenv("TESTS_DIR") .. "/?.lua;" .. package.path
local mock = require("mock_mwse").install({})
local W = mock.W
local pass, fail = 0, 0
local function check(c, m) if c then pass = pass + 1; print("  ok   " .. m) else fail = fail + 1; print("  FAIL " .. m) end end
local function section(s) print("\n== " .. s) end

-- MWSE pieces the shared mock does not have (values from the MWSE docs)
local OT = tes3.objectType
OT.spell = 1279610963
OT.leveledCreature = 1129727308
tes3.event.death = "death"
tes3.crimeType = { attack = 1, killing = 2, pickpocket = 4, theft = 5, trespass = 6, werewolf = 7 }
W.crimesTriggered = {}
tes3.triggerCrime = function(p) W.crimesTriggered[#W.crimesTriggered + 1] = p; return W.crimeSeen == true end
tes3.getFaction = function(id) for _, f in ipairs(W.factions) do if f.id:lower() == id:lower() then return f end end end
tes3.setTrap = function(p)
    local r = p.reference
    r.lockNode = r.lockNode or { level = 0, locked = false }
    r.lockNode.trap = p.spell
    return true
end
tes3.getTrap = function(p) return p.reference.lockNode and p.reference.lockNode.trap or nil end

local SYN = (os.getenv("TMPDIR_SYNTH") or "/tmp/omwcompat-synth") .. "-v060/"
os.execute("mkdir -p '" .. SYN .. "scripts'")
local function write(rel, text)
    local f = assert(io.open(SYN .. rel, "w")); f:write(text); f:close()
end

-- a settings-only MENU script, as in Sneak Fatigue Drain / Alarmed Morrowind
write("scripts/menu.lua", [[
local I = require('openmw.interfaces')
I.Settings.registerPage { key = 'SynthMenuPage', l10n = 'SynthMenu', name = 'Synth Menu', description = 'page' }
I.Settings.registerGroup {
  key = 'SettingsSynthMenu', page = 'SynthMenuPage', l10n = 'SynthMenu', name = 'Synth group', permanentStorage = true,
  settings = {
    { key = 'baseDrain', name = 'Base drain', renderer = 'number', default = 7.5 },
    { key = 'logging', name = 'Logging', renderer = 'checkbox', default = false },
  },
}
]])
write("scripts/player.lua", [[
local self = require('openmw.self')
local storage = require('openmw.storage')
local settings = storage.playerSection('SettingsSynthMenu')
return { engineHandlers = {
  onUpdate = function()
    print('REC drain', tostring(settings:get('baseDrain')))
    print('REC move', self.type.getCurrentSpeed(self), self.type.getEncumbrance(self), self.type.getCapacity(self))
  end,
} }
]])
-- NPC script reading servicesOffered, record.class and the per-actor AI base (Reset Service
-- Providers, Alarmed Morrowind)
write("scripts/npc.lua", [[
local self = require('openmw.self')
local types = require('openmw.types')
return {
  engineHandlers = {
    onActive = function()
      local r = self.type.record(self)
      local s = r.servicesOffered
      print('REC services', self.recordId, tostring(s.Travel), tostring(s.Training), tostring(s.Books), tostring(s.Barter), tostring(s.Spells), tostring(s.Weapon))
      print('REC class', tostring(r.class), tostring(r.isRespawning))
    end,
  },
  eventHandlers = {
    setAlarm = function(v)
      local a = types.Actor.stats.ai.alarm(self)
      if a.base ~= v then a.base = v end
      print('REC alarm', a.base, a.modified)
    end,
  },
}
]])
-- CREATURE script on the engine event Died, as in Daedra Use Bound Equipment
write("scripts/creature.lua", [[
local core = require('openmw.core')
local self = require('openmw.self')
return { eventHandlers = { Died = function() core.sendGlobalEvent('SynthDied', self) end } }
]])
write("scripts/global.lua", [[
local types = require('openmw.types')
local world = require('openmw.world')
local I = require('openmw.interfaces')
local function lists()
  local n, ids = 0, {}
  for _, lc in ipairs(types.LevelledCreature.records) do
    for _, it in ipairs(lc.creatures) do
      local cr = types.Creature.record(it.id)
      if cr and cr.type == types.Creature.TYPE.Daedra then n = n + 1; ids[#ids + 1] = it.id .. '@' .. it.level end
    end
  end
  return n, table.concat(ids, ',')
end
return {
  eventHandlers = {
    SynthDied = function(c)
      local rec = c.type.record(c.recordId)
      print('REC died', c.recordId, tostring(rec.type == types.Creature.TYPE.Daedra), tostring(rec.isRespawning))
      local removed = {}
      for _, item in ipairs(c.type.inventory(c):getAll()) do
        if types.Armor.objectIsInstance(item) or types.Weapon.objectIsInstance(item) then
          removed[#removed + 1] = item.recordId
          item:remove(item.count)
        end
      end
      table.sort(removed)
      print('REC removed', table.concat(removed, ','))
      print('REC levelled', lists())
    end,
    SynthChest = function(d)
      types.Lockable.lock(d.chest, math.min(100, 50 + d.timesPicked * 10))
      types.Lockable.setTrapSpell(d.chest, d.spell)
      local t = types.Lockable.getTrapSpell(d.chest)
      print('REC chest', types.Lockable.getLockLevel(d.chest), t and t.id or 'nil')
      local ok = pcall(types.Lockable.setTrapSpell, d.chest, 'no_such_spell')
      print('REC badspell', tostring(ok))
    end,
    SynthCrime = function(d)
      local player = world.players[1]
      local r = I.Crimes.commitCrime(player, { victim = d.victim, faction = d.faction, type = types.Player.OFFENSE_TYPE[d.kind], arg = d.arg })
      print('REC crime', tostring(r.wasCrimeSeen))
      local ok = pcall(I.Crimes.commitCrime, d.victim, { type = types.Player.OFFENSE_TYPE.Theft })
      print('REC badcrime', tostring(ok))
    end,
  },
}
]])
write("scripts/localcrimes.lua", [[
local I = require('openmw.interfaces')
return { engineHandlers = { onActive = function() print('REC localcrimes', tostring(I.Crimes)) end } }
]])

mock.addObject({ id = "trap_fire00", objectType = OT.spell, name = "Fire Trap" })
mock.addObject({ id = "caravaner", objectType = OT.npc, inventory = {}, class = { id = "Caravaner" }, isRespawn = false,
    aiConfig = { alarm = 0, fight = 0, offersTraining = true, bartersBooks = true, travelDestinations = { { cell = {} } } } })
mock.addObject({ id = "slave_m", objectType = OT.npc, inventory = {}, class = { id = "Slave" },
    aiConfig = { alarm = 0, fight = 0 } })
mock.addObject({ id = "dremora", objectType = OT.creature, type = 1, isRespawn = true, inventory = {}, aiConfig = { fight = 90 } })
mock.addObject({ id = "rat", objectType = OT.creature, type = 0, inventory = {}, aiConfig = { fight = 90 } })
mock.addObject({ id = "daedric_cuirass", objectType = OT.armor, slot = 1 })
mock.addObject({ id = "daedric_arrow", objectType = OT.ammunition, type = 12 })
mock.addObject({ id = "gold_001", objectType = OT.miscItem })
mock.addObject({ id = "ex_daedra_lev", objectType = OT.leveledCreature, chanceForNothing = 0,
    list = { { object = W.objects["dremora"], levelRequired = 10 }, { object = W.objects["rat"], levelRequired = 1 } } })
mock.addObject({ id = "stolen_goods", objectType = OT.container, inventory = {} })
mock.addObject({ id = "sc_paper", objectType = OT.book, type = 1, value = 3 })

local rt = require("omwcompat")
check(rt.VERSION == "0.6.0", "runtime 0.6.0 (" .. rt.VERSION .. ")")
rt.register({ mod = "SynthMenu", root = SYN, probeSettings = true, scripts = {
    { flags = { "MENU" }, path = "scripts/menu.lua" },
    { flags = { "PLAYER" }, path = "scripts/player.lua" },
} })
rt.register({ mod = "Synth060", root = SYN, scripts = {
    { flags = { "GLOBAL" }, path = "scripts/global.lua" },
    { flags = { "NPC" }, path = "scripts/npc.lua" },
    { flags = { "CREATURE" }, path = "scripts/creature.lua" },
    { flags = { "NPC" }, path = "scripts/localcrimes.lua" },
} })
mock.fire("initialized", {})
mock.fire("modConfigReady", {})

local ext = mock.addCell({ id = "Seyda Neen", gridX = -2, gridY = -9 })
W.activeCell = ext
local caravaner = mock.placeRef(ext, "caravaner", { 100, 0, 0 })
local slave = mock.placeRef(ext, "slave_m", { 200, 0, 0 })
local dremora = mock.placeRef(ext, "dremora", { 300, 0, 0 })
local chest = mock.placeRef(ext, "stolen_goods", { 400, 0, 0 })
local paper = mock.placeRef(ext, "sc_paper", { 450, 0, 0 })
local player = mock.newPlayer(ext)
mock.addMobile(caravaner, { hp = 30 })
local sm = mock.addMobile(slave, { hp = 30 })
local dm = mock.addMobile(dremora, { hp = 80 })
local pm = mock.addMobile(player, { hp = 100 })
dremora.object.inventory = { { object = W.objects["daedric_cuirass"], count = 1 }, { object = W.objects["daedric_arrow"], count = 20 },
    { object = W.objects["gold_001"], count = 5 } }

local function recs(tag)
    local out = {}
    for _, l in ipairs(mock.allLogs()) do
        local rest = l:match("^%[[%w]+%] REC " .. tag .. "\t?(.*)$")
        if rest then out[#out + 1] = rest end
    end
    return out
end
local function last(tag) local r = recs(tag); return r[#r] end
local function logged(needle)
    for _, l in ipairs(mock.allLogs()) do if l:find(needle, 1, true) then return true end end
    return false
end

section("a settings-only MENU script reaches the MCM (Sneak Fatigue Drain, Alarmed Morrowind)")
local reg = rt.settings.registry
check(reg.pages["SynthMenuPage"] ~= nil, "the MENU script's page is registered by the settings probe")
check(reg.groups["SettingsSynthMenu"] ~= nil and #reg.groups["SettingsSynthMenu"].settings == 2, "its group and both settings are registered")
local tab
for _, pg in ipairs((W.mcm[1] or { children = {} }).children) do if pg.label == "SynthMenu" then tab = pg end end
check(tab ~= nil, "the mod has its MCM tab")
local drain = tab and mock.mcmFind(tab, "Base drain")
check(drain ~= nil and mock.mcmGet(drain) == 7.5, "the MENU setting is an MCM control with its default")
check(not logged("MENU of scripts/menu.lua are not hosted"), "no 'not hosted' warning for the settings-only MENU script")
mock.fire("loaded", { newGame = true })
mock.frames(2)
check(last("drain") == "7.5", "the PLAYER script reads the default (" .. tostring(last("drain")) .. ")")
if drain then W.menuMode = true; mock.mcmSet(drain, 3); mock.frames(1); W.menuMode = false end
mock.frames(1)
check(last("drain") == "3", "a value set in the MCM reaches the PLAYER script's playerSection (" .. tostring(last("drain")) .. ")")

section("getCurrentSpeed / getEncumbrance / getCapacity (Sneak Fatigue Drain)")
pm.encumbrance = { current = 120, base = 200 }
pm.velocity = { x = 3, y = 4, z = 0 }
pm.isMovingForward = false
mock.frames(1)
check(last("move") == "0\t120\t200", "standing still: speed 0; encumbrance and capacity from mobile.encumbrance (" .. tostring(last("move")) .. ")")
pm.isMovingForward = true
mock.frames(1)
check(last("move") == "5\t120\t200", "moving: speed is the velocity length (" .. tostring(last("move")) .. ")")
pm.isMovingForward, pm.velocity = false, nil

section("record.servicesOffered, class, isRespawning (Reset Service Providers, Alarmed Morrowind)")
local svc = {}
for _, r in ipairs(recs("services")) do local id, rest = r:match("^(%S+)\t(.*)$"); svc[id] = rest end
check(svc.caravaner == "true\ttrue\ttrue\ttrue\tfalse\tfalse", "caravaner: Travel, Training, Books, Barter true; Spells, Weapon false (" .. tostring(svc.caravaner) .. ")")
check(svc.slave_m == "false\tfalse\tfalse\tfalse\tfalse\tfalse", "slave: offers nothing (" .. tostring(svc.slave_m) .. ")")
local classes = recs("class")
local sawSlave = false
for _, c in ipairs(classes) do if c == "slave\tfalse" then sawSlave = true end end
check(sawSlave, "record.class is the lower-case class id; isRespawning false")

section("per-actor AI base: a repeated base write does not stack (Alarmed Morrowind)")
local wslave = rt.objects.wrap(slave)
wslave:sendEvent("setAlarm", 100)
mock.frames(1)
check(sm.alarm == 100 and last("alarm") == "100\t100", "alarm base 100 -> mobile.alarm 100 (" .. tostring(last("alarm")) .. ")")
wslave:sendEvent("setAlarm", 100)
mock.frames(1)
check(sm.alarm == 100, "the same base written again leaves mobile.alarm at 100 (" .. tostring(sm.alarm) .. ")")
check(slave.data.omwcompat_aiBase and slave.data.omwcompat_aiBase.alarm == 100 and slave.modified, "the base is kept in ref.data (saved with the game)")

section("Lockable.setTrapSpell / getTrapSpell (Stolen Goods Progression)")
local wchest = rt.objects.wrap(chest)
rt.objects.types.Lockable.lock(wchest, 10)
-- the mod's hosted global script; its handlers are called directly, its openmw.core sends events
local G
for _, S in ipairs(rt.modByName("Synth060").scripts) do if S.eventHandlers.SynthChest then G = S end end
local gcore = G.modules["openmw.core"]
G.eventHandlers.SynthChest({ chest = wchest, timesPicked = 3, spell = "trap_fire00" })
check(last("chest") == "80\ttrap_fire00", "lock level 80 and the trap spell set through tes3.setTrap (" .. tostring(last("chest")) .. ")")
check(last("badspell") == "false", "an unknown spell id raises an error")
G.eventHandlers.SynthChest({ chest = wchest, timesPicked = 0, spell = nil })
check(last("chest") == "50\tnil" and chest.lockNode.trap == nil, "nil removes the trap")

section("I.Crimes.commitCrime and OFFENSE_TYPE (Shelf Control)")
W.crimeSeen = true
G.eventHandlers.SynthCrime({ victim = rt.objects.wrap(caravaner), kind = "Theft", arg = 30 })
local c1 = W.crimesTriggered[1]
check(c1 and c1.type == 5 and c1.value == 30 and c1.victim == caravaner.mobile, "Theft -> tes3.triggerCrime{ type = theft, value = arg, victim = the NPC's mobile }")
check(last("crime") == "true", "wasCrimeSeen from triggerCrime's result")
check(last("badcrime") == "false", "commitCrime needs the player as its first argument")
mock.addFaction({ id = "Mages Guild", name = "Mages Guild" })
W.crimeSeen = false
G.eventHandlers.SynthCrime({ faction = "mages guild", kind = "Trespassing" })
local c2 = W.crimesTriggered[#W.crimesTriggered]
check(c2 and c2.type == 6 and c2.victim and c2.victim.id == "Mages Guild" and c2.value == nil, "Trespassing against a faction -> trespass with the faction as victim")
check(last("crime") == "false", "wasCrimeSeen false when nobody saw it")
local n0 = #W.crimesTriggered
gcore.sendGlobalEvent("CommitCrime", { player = rt.objects.wrap(player), type = 0, arg = 7 })
mock.frames(1)
check(#W.crimesTriggered == n0 + 1 and W.crimesTriggered[#W.crimesTriggered].value == 7
    and W.crimesTriggered[#W.crimesTriggered].type == 5, "the built-in global event CommitCrime commits the crime")
check(last("localcrimes") == "nil", "I.Crimes is not available to local scripts (OpenMW: global only)")

section("engine event Died, Creature.TYPE, LevelledCreature, ammunition as Weapon (Daedra Use Bound Equipment)")
dm.isDead = true
mock.fire("death", { reference = dremora, mobile = dm })
mock.frames(3)
check(last("died") == "dremora\ttrue\ttrue", "Died reached the CREATURE script; record.type is Creature.TYPE.Daedra; isRespawning (" .. tostring(last("died")) .. ")")
check(last("removed") == "daedric_arrow,daedric_cuirass", "armor and arrows (Weapon) found by getAll and removed (" .. tostring(last("removed")) .. ")")
local left = {}
for _, st in ipairs(dremora.object.inventory) do left[#left + 1] = st.object.id end
check(#left == 1 and left[1] == "gold_001", "only the gold is left")
check(last("levelled") == "1\tdremora@10", "LevelledCreature.records lists creatures {id, level} (" .. tostring(last("levelled")) .. ")")
mock.fire("death", { reference = caravaner })
mock.frames(1)
check(not logged("event Died for inactive object"), "a death of an actor without a Died handler is not logged as dropped")

section("Book record isScroll (Shelf Control)")
local bookRec = rt.objects.types.Book.record("sc_paper")
check(bookRec.isScroll == true, "a scroll book reports isScroll")

section("errors")
local errs = {}
for _, l in ipairs(mock.allLogs()) do if l:find("ERROR", 1, true) or l:find("traceback", 1, true) then errs[#errs + 1] = l end end
check(#errs == 0, "no runtime errors logged (" .. tostring(errs[1]) .. ")")

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
