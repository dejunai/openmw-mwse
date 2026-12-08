# omwcompat runtime

omwcompat is an MWSE Lua library at `Data Files/MWSE/lib/omwcompat.lua` plus `omwcompat/`.
It runs OpenMW GLOBAL, object-attached, CUSTOM and PLAYER scripts unmodified. Version 0.6.0.

## Layout

| File | Role |
|---|---|
| `omwcompat.lua` | Entry point: `require("omwcompat")` returns the runtime. |
| `omwcompat/runtime.lua` | Script host, the `openmw.*` module tables, events, timers, save/load, activation. |
| `omwcompat/objects.lua` | GameObject, Cell, Record and Inventory wrappers, `openmw.types`, lifecycle rules R1-R3. |
| `omwcompat/serial.lua` | Serializer for OpenMW "serializable data" into one Lua-literal string. |
| `omwcompat/util.lua` | `openmw.util`: vectors, transforms, colors, helpers. |
| `omwcompat/actors.lua` | Actor APIs: stats, `isDead`, factions (0.3.2), `openmw.nearby`, `I.AI`; equipment, stance, level, skills, controls, Player quests, `core.factions`, `castRay` (0.4.0). |
| `omwcompat/player.lua` | PLAYER-script modules `openmw.ui` (showMessage), `openmw.ambient`, `openmw.input`, `core.sound`, key events (0.4.0). |
| `omwcompat/guards.lua` | Rule-based guards `activeDedupe` / `safeIteration` (0.3.2). |
| `omwcompat/timing.lua` | Per-script handler timing counters (0.3.2). |
| `omwcompat/diag.lua` | Read-only inspection and probe hooks for the optional smoke test mod (0.5.0). See [SMOKETEST.md](SMOKETEST.md). |
| `omwcompat/manifest.json` | Support status of each symbol. The `omw2mwse scan` command reads it. |

A packaged mod adds `MWSE/mods/mwsuite/openmw/<Mod>/main.lua`, which calls:

```lua
require("omwcompat").register({ mod = "<Mod>", root = "Data Files/MWSE/mods/mwsuite/openmw/<Mod>/omw/",
    scripts = { { flags = { "GLOBAL" }, path = "scripts/..." } }, meshmap = { ... } })
```

**Layout (0.2.1, unchanged in 0.2.2).** All converted mods live under `MWSE/mods/mwsuite/openmw/<Mod>/` (MWSE loads
`main.lua` at any depth), so they are easy to find next to the suite's own mods. The hosted
OpenMW Lua is in that folder's `omw/` subfolder, loaded with `loadfile`, not `require`, so no
`mwsuite.openmw.<Mod>` module path is involved. MWSE runs *every* `main.lua` it finds under
`MWSE/mods`, so a hosted script that is itself called `main.lua` is stored as `main.lua.omw`
(the runtime loads either name; `Off/` keeps the real name). The runtime stays at
`MWSE/lib/omwcompat*`: that is on MWSE's guaranteed library path, so `require("omwcompat")`
works with or without the suite's own `mwsuite/main.lua` (which edits `package.path`), there is
one copy shared by every converted mod, and it has no `main.lua` so MWSE never runs it as a mod.
The complete original package is `Off/<Mod>/OpenMW/<original paths>`.

## Script host

- Each script gets its own environment through `setfenv`. The environment holds safe globals and a
  `print` that writes to the library log (`Data Files/MWSE/logs/omwcompat.log`) with a prefix.
- The `require` inside a script maps `openmw.*` and `openmw_aux.*` to the shims. Any other name
  loads a module relative to the mod root (`a.b` becomes `a/b.lua` or `a/b/init.lua`).
- Scripts are re-instantiated on every MWSE `loaded` event, as OpenMW does when a game loads:
  - If the save has a payload for the script, `onLoad(data)` runs. Otherwise `onInit()` runs.
  - After that come `onNewGame` (new games only) and `onPlayerAdded`.
  - Last, the runtime fires `onObjectActive` for every enabled reference in the active cells.
    MWSE does not refire `referenceActivated` for a cell that was already loaded.
- On `enterFrame`, the runtime does these steps in order:
  1. Run the deferred work from the previous frame.
  2. Deliver queued `sendGlobalEvent` events. Handlers run newest first, and `false` stops the chain.
  3. Flush the `onObjectActive` / `onActorActive` / `onItemActive` queue.
  4. Tick the timers.
  5. Call `onUpdate(dt)`. `dt` is 0 in menu mode, which matches OpenMW's paused world.
  6. Local scripts' `onUpdate(dt)`, then PLAYER scripts' `onFrame(dt)` with the real frame time (also while paused, 0.4.0).
- `referenceActivated` queues `onObjectActive`. Tombstoned, disabled and deleted references are skipped.
- Every handler runs inside `xpcall`. Errors go to the library log, at most 5 per site; only the
  first error of a site gets a `debug.traceback` (0.3.2), later ones are logged with the
  message only (2-5) or just counted, so a handler that fails every frame stays cheap. The
  counts are in the timing snapshot (`errors`).

## Local scripts (0.3.0)

Scripts declared with NPC, CREATURE, ACTOR, CONTAINER, DOOR, LIGHT or ACTIVATOR attach by rule,
never per mod:

- **Attach:** when an object of a matching type becomes active (`referenceActivated`, or the
  active cells after a load), each matching script gets its own instance. The chunk runs, then
  `onInit` the first time or `onLoad(saved)` after that, then `onActive`. The player never gets
  NPC/ACTOR scripts.
- **Run:** `onUpdate(dt)` each unpaused frame, timers, `eventHandlers` reached through
  `GameObject:sendEvent`, and `onActivated(actor)` when the object is activated.
- **Detach:** on `referenceDeactivated`, or when the object is disabled, deleted or removed:
  `onInactive`, then the `onSave` result and named timers are kept for that object and the
  instance is dropped. Unsavable timers are dropped.
- **Save:** active instances are saved as well. Data goes into the mod's save payload under the
  object's stable id. An object whose scripts keep nothing never gets an id in its `ref.data`.

Local scripts get `openmw.self` (a GameObject equal to the object, plus `object`, `isActive`,
`enableAI`) and `openmw.nearby` (actors, players, items, containers, doors, activators in the
active cells, cached per frame), and not `openmw.world`. Actor scripts also get `I.AI`
(see `omwcompat/actors.lua`). `types.Actor.stats.dynamic`, `.attributes`, `.ai` and
`types.Actor.isDead` map to the mobile (`mobile.health`, `mobile.fight`, `mobile.isDead`, ...),
falling back to the record when the actor is not loaded.

The scanner checks the same scopes: `openmw.self`/`openmw.nearby` in a GLOBAL script,
`openmw.world` in a local script, or `I.AI` outside an actor script is a blocker.

## CUSTOM and PLAYER scripts (0.4.0)

- **CUSTOM.** `obj:addScript(path, initData)` takes a CUSTOM script of any converted mod. The
  attachment is saved (`omwcompat_rt.attached`, by persistent object id). The script starts on
  the next frame if the object is active, with `onInit(initData)`, otherwise when it becomes
  active; after that it is an ordinary local script (`onSave`/`onLoad`, timers, events).
  `removeScript` drops it with its saved data, without calling a handler.
- **PLAYER.** PLAYER scripts are local scripts on `tes3.player` (object id `player`, stable
  across saves), attached on load. They also get `openmw.ui`, `openmw.ambient` and
  `openmw.input`, and the handlers `onFrame`, `onKeyPress` / `onKeyRelease` (MWSE `keyDown` /
  `keyUp`, outside menus) and `onQuestUpdate` (MWSE `journal`).
- **Built-in events.** `obj:sendEvent` reaches the object's local scripts; afterwards, unless a
  handler returned `false`, the runtime handles OpenMW's documented built-in `ShowMessage` (to
  the player), `Unequip` and `PlaySound3d` events.

## Per-mod Enabled switch (0.4.0)

`settings.addTab` puts a **Mod enabled** on/off switch first on every mod's MCM tab;
`RT.setEnabled(m, on)` stores it (`settings.setModEnabled`, `MWSE/config/omwcompat_<Mod>.json`).
Off: `freezeMod` encodes the mod's state like a save into `m.frozen`, marks its scripts dead and
drops its timers, activation handlers and subscribers. On: `resumeMod` runs on the next frame and
starts the mod from `m.frozen` like a load (`loadMod`), attaches its local scripts to active
objects (`attachLocal(ref, m)`) and calls its active-object handlers. While off, `onSave` writes
`m.frozen` back and `onLoaded` keeps the save's string without starting the mod. Behaviour and
limits: [GAPS.md](GAPS.md#per-mod-enabled-switch-040).

## Runtime version check (0.3.1)

Each generated `main.lua` declares the omwcompat it was built with (`local BUILT_FOR = "0.4.4"`,
also passed to `register` as `runtimeVersion`). Vortex deploys one copy of the shared
`MWSE/lib/omwcompat` files, so a mod may run on a different runtime. When `omwcompat.VERSION`
differs, `main.lua` writes exactly one line, e.g.
`[omwcompat 0.3.1] SomeMod was built for omwcompat 0.2.2 (loaded 0.3.1)`. Since omw2mwse 0.3.2
that line goes through `omwcompat.note` to the library log when the loaded runtime is 0.4.4 or
newer, and falls back to MWSE.log on older runtimes (`omwcompat.note or mwse.log`). The check
lives in `main.lua` so it still works if an older copy of the library won in Vortex. Nothing is
logged when they match. If the loaded runtime cannot host some of the mod's script flags, its
"not hosted" warning ends with `(built for omwcompat X, loaded Y)` (runtimes 0.3.1 and later)
and also goes to the library log (0.4.4).

## Guards (0.3.2)

omw2mwse detects two patterns statically (`tools/omw2mwse/patterns.py`, see
[TIDY-INTEGRATION.md](TIDY-INTEGRATION.md#rule-based-workarounds-pattern-entries-and-guards-024--omwcompat-032))
and writes `guards = { ... }` next to the script in `main.lua`. The runtime then gives that
script's environment (and the modules it `require`s) guarded standard functions; the mod's
Lua is never edited and scripts without guards get the plain functions.

- `activeDedupe`: `table.insert(list, obj)` with a GameObject that is already in `list`
  (`rawequal`) is skipped while the script's `onObjectActive` / `onActorActive` /
  `onItemActive` handler runs. GameObjects are cached per reference id (`objects.wrap`), so the
  same reference is the same table, before and after its cell is unloaded and loaded again.
  Inserts at other times are unchanged.
- `safeIteration`: the script's `next`, `pairs` and `ipairs` (plain tables only; tables with a
  metatable use the normal functions) and `table.remove`. Removing the element a traversal
  just returned makes the next step visit the element that shifted into its slot instead of
  skipping it (for-in loops and `k = next(t, k)` cursors kept between frames alike);
  `next(t, k)` with a key that is no longer in the table restarts from the first key instead
  of raising "invalid key to 'next'".

The first time a guard changes something for a script, one WARNING line names the script and
the rule; later cases are counted (`omwcompat.guards.stats`, and `guards` in timing snapshots).

## Timing counters (0.3.2)

`callAll` (global scripts' engine handlers) and `updateLocals` (local scripts' `onUpdate`), and
local `onActive` / `onInactive`, are timed per mod + script + handler: `calls`, `total` and
`max` seconds (local instances of one script share an entry). `frame` is all omwcompat work in
one `enterFrame` (event delivery, timers and deferred calls included). The clock is
`QueryPerformanceCounter` through LuaJIT ffi on Windows when available, else `os.clock`.

```lua
local omwc = include("omwcompat")            -- nil when no converted mod is installed
if omwc and omwc.timing then
    local snap = omwc.timing.snapshot()      -- cumulative since load / reset
    -- snap = { version, clock, enabled, since, elapsed, frame = { frames, total, max },
    --          scripts = { { mod, script, handler, isLocal, calls, total, max, errors }, ... },  -- slowest first
    --          guards = { { mod, script, dedupeSkipped, shiftRevisits, nextRestarts }, ... } }
    local d = omwc.timing.delta("mwhangwatch")   -- same shape, calls/total/frames since this consumer's last call
    local line = omwc.timing.line("mwhangwatch", 5)  -- one line: ms/frame + the 5 slowest handlers
end
```

`omwcompat.getTimings` is `timing.snapshot`; `timing.reset()` and `timing.setEnabled(on)` exist
too. Each `delta` / `line` consumer name has its own window, so several readers do not disturb
each other. An optional periodic line goes to the library log when
`Data Files/MWSE/config/omwcompat.json` holds `{ "timingLogSeconds": 10 }` (0 or no file: off);
`"timing": false` turns the counters off. omwcompat never writes that file.

mwhangwatch (mwsuite, not changed here) already logs one line per second from its `enterFrame`
hook and looks up other suite mods with `include()`; adding
`log("  %s", omwc.timing.line("mwhangwatch", 5))` next to its fps line would put omwcompat's
share of each second in `mwhangwatch.log`.

## Save data

- On MWSE `save`, each script's `onSave()` result is serialized into a single string:
  `tes3.player.data["omwcompat_<Mod>"]`. Saved timers and storage sections go in the same string.
- Runtime state is stored in `tes3.player.data.omwcompat_rt`. It holds the generated record models,
  the id counter, the tombstones and (0.4.0) the CUSTOM scripts attached with `addScript`.
- A mod switched off keeps its last string unchanged (0.4.0).
- Each value is a string primitive, so a nested table is never assigned into `.data`. The MWSE
  storing-data guide warns against that.
- The serializer accepts plain tables, numbers (including inf and nan), strings and booleans. It also
  accepts `util` vectors, transforms and colors, and GameObjects, which are stored by id
  (inventory items as `inv:<owner id>:<record id>`, rebuilt as inventory items on load; 0.4.0).
- Like OpenMW, it rejects functions, custom metatables, and shared or cyclic tables.
- Decoding runs `loadstring` in an environment that holds only the tag constructors.
- Timers are kept in omwcompat's own queue and not in MWSE timers, because MWSE cancels its timers
  right before `loaded`. Timers made with `registerTimerCallback` are saved and re-armed after
  `onLoad`. Unsavable timers are dropped on load, as in OpenMW.

## GameObject ids

| Kind | id |
|---|---|
| Reference from an ESM/ESP | `c:<plugin>:<sourceFormId>`. Stable across saves. `ref.data` is never touched. |
| Reference created by omwcompat | `r:<hex time>:<n>`, stored in `ref.data.omwcompat_id`. |
| Other runtime reference (dropped item, spawn) | `s:<n>`, valid for the session only. It is made persistent only if a script saves the object. |

Lights are items, and on item references `ref.data` *is* the itemData. omwcompat therefore never
creates itemData on content references. Doing so could stop picked-up lanterns from stacking.

## Lifecycle rules

These rules turn OpenMW's "objects are values" model into Morrowind references.

- **R1 `remove()`**
  - A content reference is disabled and tombstoned. The tombstone set is saved in `omwcompat_rt`.
  - A reference created by omwcompat is disabled and deleted.
  - (0.4.1) Either way the sounds playing on the reference are stopped first
    (`tes3.removeSound{ reference = ref }`): Morrowind keeps a disabled light's loop playing.
    `GameObject.enabled = false` does the same.
  - (0.4.1) The removed object keeps its `recordId`, as in OpenMW (No Fires in Bad Weather reads
    it right after `remove()`). `isValid()` is false and `count` is 0.
  - A removed reference is never reported active again: `referenceActivated` and
    `objectBecameActive` skip disabled and tombstoned references.
- **R2 `world.createObject(id):teleport(cell, pos, {rotation})`**
  - If a tombstoned reference of the same record lies within 2 units in the target cell, it is
    re-enabled and returned. This avoids reference growth with day/night swaps.
  - Otherwise `tes3.createReference` is called. The cell is passed only for interiors.
  - Either way, `onObjectActive` fires for the object.
- **R3 `createObject(X):moveInto(types.NPC.inventory(actor))` inside an activation handler**
  - If a tombstoned X sits under the activated object, the vanilla activation is blocked.
  - Next frame, the original is re-enabled with `appCulled` set, its dynamic light is detached, and
    `actor:activate(original)` runs. Vanilla then handles pickup, ownership and crime.
  - If vanilla does not take the item, the original is shown again and reported active again.
  - In every other case `tes3.addItem` is used.
- **R4 record models longer than 31 characters**
  - `world.createRecord` sets `mesh` to the packager's alias `omwc/<slug>/<sha1-8>.nif` when that
    file exists.
  - Otherwise it keeps the template mesh and logs a warning (the documented fallback).
  - `record.model` of a generated record reports the *requested* model, so mods that compare models
    on load (LTLO does) do not regenerate records on every load.

Generated records get ids `Generated:0x<n>`, like OpenMW. They are created with `createCopy`
during play, so MWSE writes them to the save.

## Sound gate (0.4.1)

OpenMW never plays the own loop of a light whose record is off by default (`mwclass/light.cpp`
`insertObject`), and removed objects make no sound. Morrowind plays a light's own sound whatever
the flag says. The off copies that Leave The Lights Off and No Fires in Bad Weather place
(`createRecordDraft{ template = torch, isOffByDefault = true }`) therefore kept crackling, and the
engine restarted those loops over and over because it reported them as not playing (mwsoundguard
logged them as runaway loops on 2026-11-26). `tes3light.sound` is read-only in MWSE, so the copy
cannot simply lose its sound. An `addSound` handler (priority 1000, before mwsoundguard) blocks:

- any sound on a reference omwcompat removed (an R1 tombstone);
- the record's own sound on a light whose record omwcompat generated (`Generated:0x..`) and that is
  off by default.

Other mods' lights and vanilla records are never touched. The first block of each kind is logged
once (`[omwcompat] sound gate: kept ... from playing`); later ones are counted in
`omwcompat.soundGate` (`removed`, `disabled`, `offCopy`, and `oneOff` for blocked non-looping
sounds).

0.5.0 extends the gate to one-off sounds and disabled lights. `addSound` only carries sounds by id
(`tes3.playSound{ sound }`, `core.sound.playSound3d`, light loops); sound files, `tes3.say` and
sound generators come through `addTempSound`, which is now gated too (same priority). A light that
a converted script disabled (`GameObject.enabled = false`, remembered for the session in
`objects.isScriptDisabled`) blocks every sound while it stays disabled, as in OpenMW. A light
disabled by anything else is left alone. The off-copy rule stays `addSound`-only. Voice-over
(`isVoiceover`) is never blocked.

**0.5.1 sound fixes.** Generated torch copies saved by 0.5.0 were found without the Off Default
bit (LHDT 0x0020), so the flag-only off-copy rule did not silence them. Four changes:

- *Flag enforced at the source.* When a light draft asks for `isOffByDefault`, omwcompat sets
  the copy's `isOffByDefault` after it is created, reads it back and marks the record modified
  (`enforceOffFlag`, from `createRecord`). One warning goes to the library log if it did not
  stick. The copy's id is kept in the saved `state.offCopies`.
- *Load-time repair.* Saves written by 0.5.0 still hold generated lights without the flag. On
  load, `repairOffCopyFlags` (from `RT.onLoaded`) checks every id in `state.offCopies`, plus
  `state.recoveredOffCopies` rebuilt from the converted mods' saved `reverseRecordLookup`
  (`player.data["omwcompat_<mod>"]`, LTLO / NFiBW), and restores the flag where it is missing.
  One library-log line reports the repair.
- *`addTempSound` covered.* The off-copy rule no longer skips the `addTempSound` event; a temp
  sound is matched by its sound object or by its path against the light's own sound file.
- *Per-reference rate limit.* For generated lights only, more than 3 own-loop starts (event
  `flags == 1`) on the same reference within 2.0 s are blocked. One throttled line goes to the
  library log (`[omwcompat] sound rate limit: blocked repeated restarts of ...`), and blocks are
  counted in `omwcompat.soundGate.rateLimited`. MWSE.log is not touched.

**Idempotent swaps (0.5.1).** LTLO and NFiBW swap a light by `remove()` + `createObject` +
`teleport`. `remove()` on a runtime-created reference now disables it and tombstones it instead of
deleting it (deleted created references cannot be iterated and so cannot be reused). A teleport
out of limbo reuses a live reference of the same record at that spot, else a tombstone, else it
creates a new reference (`findLive`), so repeated swaps do not stack copies.

**0.5.2 additions.** Three small changes, all logged to omwcompat.log only (MWSE.log is not touched):

- *Late init.* If another mod's handler claims the `loaded` event before omwcompat's handler
  (priority -100) runs, omwcompat initializes on the first frame instead and writes
  `[omwcompat] WARNING: the 'loaded' event did not reach omwcompat (another mod claimed it first);
  initializing on the first frame instead`. It appears at most once per load.
- *Totals line.* On each save, if the sound gate counts (`removed`, `disabled`, `offCopy`,
  `oneOff`), the rate-limit count or the swap-reuse count changed, one line is written:
  `[omwcompat] totals so far: sound gate removed=N disabled=N offCopy=N oneOff=N, rate limited=N,
  swaps reused a live copy=N` (0.5.5 adds `, resurrected a tombstoned copy=N, off-copy records reused=N`). The per-case lines still log only the first case of each kind.
- *Restore line.* `restored 'off by default' on N generated off-copy light record(s) from this
  save (Generated:0x5, ...)` now names the records. It appears on every load of a save that holds
  such copies, because the bit does not persist in the save for those records.

**0.5.3 performance.** Busy exteriors cost less per frame; behaviour is unchanged:

- `nearby.actors` and the other `nearby` lists are kept between frames. A list is rebuilt after
  0.25 s of game time, or right after a reference becomes active or inactive, or a script removes,
  enables, disables, creates or moves an object. A reference disabled by a non-omwcompat mod can
  stay in the list for up to 0.25 s.
- Local scripts without onUpdate are checked for "still in the world" every 10 frames and right
  before one of their timers fires, instead of every frame.
- `world.mwscript.getGlobalScript(id)` returns the same object each time for that id.
- An optional perf line goes to omwcompat.log when `Data Files/MWSE/config/omwcompat.json` holds
  `{ "perfLogSeconds": 30 }` (0 or no file: off; values under 10 count as 10):
  `[omwcompat 0.5.3] perf: <frames> frames, <ms> ms/frame omwcompat (worst ...); local scripts <n>
  (<checks>/s checks, <n>/s onUpdate); timers <n>/s (...); nearby rebuilds <n>/s (reused <n>/s,
  <n> refs/s); wraps <n>/s; swap scans <n>/s (<n> refs/s); Lua heap <KB> KB (all MWSE mods)`.
  omwcompat never writes the config file.

**0.5.4 authors and intent.** Each conversion tab in the MCM can lead with a one- or two-line
statement of what the original mod does (`credits.description`), then the original author.
If the original package did not name an author, the tab says `not named in the original
package`. The converter fills the same fields into `<Mod>-metadata.toml`, `fomod/info.xml`
and the TES3 header of an installed `.esp`.

**0.5.5 off-copy reuse.** Day/night swaps (Leave The Lights Off, No Fires in Bad Weather) must
reuse the off copy they made, not make another one:

- *Counter.* `swaps reused a live copy` only counts a swap that finds an enabled copy already
  at the spot. The normal swap finds a removed copy kept as a tombstone and brings it back, so
  that count stayed 0 for ever. The totals line now also shows `resurrected a tombstoned copy=N`
  (a removed off copy or original brought back) and `off-copy records reused=N`.
- *Tombstones without a marker.* A disabled reference of a generated off-copy record at the
  spot is reused even when its tombstone marker is missing; before, a swap then stacked a new
  reference on every cycle. A marked tombstone is still preferred.
- *Records.* `createRecord` of an identical off-copy light draft (same mod, template and
  fields) returns the record it made before, this session or from the save (`draftRecords` in
  the runtime payload), so a converted mod that lost its own lookup no longer adds Generated
  records. Other drafts still get a new record each time. The Off Default restore on load and
  the sound gate are unchanged.
- *In omwcompat.log* a healthy session shows a reuse count above 0 and a `restored 'off by
  default' on N` count that stays the same from load to load.

## MENU scripts (0.4.1)

When the mod's spec has `probeSettings` (omw2mwse sets it when the mod declares settings), a MENU
script is run once at `modConfigReady` by the settings probe, so its `I.Settings` pages and groups
reach the MCM. That is all most MENU scripts do, so there is no "not hosted" warning any more. If
the script returns engine or event handlers, one warning names them: those are not run. Without
`probeSettings` a MENU script is still skipped with the warning.

Custom settings renderers draw OpenMW UI, which the MCM cannot run. Since 0.4.1 a setting whose
value is a flat table of numbers and/or booleans (ThievesPickpocket's `tpMultiNumber` and
`tpMultiSelect`) gets one MCM control per key: sliders using the renderer argument's per-key
`min`/`max`/`integer`, on/off buttons for booleans, labels from `aliases`. Changing one key writes
the whole table back. Other custom renderers keep the fallback control and its warning.

**0.6.0 settings-only MENU scripts.** The converter now also sets `probeSettings` when a MENU
script only registers settings (a page alone is enough), so its page and groups reach the MCM
even when the mod declares no groups elsewhere. A MENU script that does more (other `openmw.*`
modules, handlers, `openmw.menu`, `ui`) is still blocked by the scanner; see GAPS.md.

## Nexus survey API (0.6.0)

Added for the eight Nexus mods surveyed on 2026-12-07 (see GAPS.md for the full mapping):

- `types.Actor.getCurrentSpeed(a)` is the length of `mobile.velocity` while the mobile has a
  movement flag set (`isMovingForward/Back/Left/Right`, jumping, falling, swimming, flying),
  else 0. `getEncumbrance(a)` / `getCapacity(a)` are `mobile.encumbrance.current` / `.base`.
- `types.Lockable.getTrapSpell(o)` / `setTrapSpell(o, spell|id|nil)` use `tes3.getTrap` /
  `tes3.setTrap` and mark the reference modified. An unknown spell id raises.
- `I.Crimes` (version 2, global scripts only) and the built-in global event `CommitCrime` map
  `commitCrime(player, {type, victim, faction, arg, victimAware})` to `tes3.triggerCrime`, and
  return `{ wasCrimeSeen = <bool> }`. `types.Player.OFFENSE_TYPE` has OpenMW 0.49 values.
- Engine event `Died`: on MWSE `death`, sent to the local scripts hosted on the actor that died.
- Records: `servicesOffered` (NPC and creature, from `aiConfig`), NPC `class` / `race`,
  `isRespawning`, creature `type` (`types.Creature.TYPE`), Book `isScroll`, and
  `types.LevelledCreature.record(s)` with `creatures {id, level}`, `chanceNone` and
  `calculateFromAllLevels`. Ammunition is a `types.Weapon`.
- Writing an AI stat's `base` (`stats.ai.alarm(a).base = v`) is now stored per actor in the
  reference's data, so the same write after every load sets the same value instead of stacking.

## Animations (0.4.2 stubs, 0.5.0 mapping)

`require('openmw.animation')` works in every hosted script and actor local scripts have
`I.AnimationController` (version 1). `PRIORITY`, `BLEND_MASK` and `BONE_GROUP` have OpenMW's
values. Since 0.5.0 (actors.lua):

- Group names map to `tes3.animationGroup` by lower-cased name; MWSE's `...HandToHand` movement
  and idle groups also answer to OpenMW's `...hh` names (`idlehh`, `walkforwardhh`), while
  `handtohand` and `inventoryhandtohand` keep theirs. Anything else (replacer groups such as
  `give02` or `search1`) is not a vanilla group.
- `playBlended` / `playBlendedAnimation`: a vanilla group the actor has
  (`animationData.animationGroups`), default `start`/`stop` keys -> `tes3.playAnimation`.
  Priority `Scripted` on an NPC or creature uses `group` (whole body, AI paused). Otherwise the
  blend mask picks `lower` (LowerBody), `upper` (Torso or RightArm) and `shield` (LeftArm), so the
  AI keeps control. The player is always layered. `loops` -> `loopCount` (>= 1e6 is infinite).
  `startFlag` is immediate.
- `playQueued`: `group`, `loopCount` default infinite, `startFlag` normal, or immediate if
  `clearAnimationQueue` ran for that actor in the same frame (OpenMW's `PlayGroup ..., 1` recipe).
- `hasAnimation` (animation data present), `hasGroup`, `isPlaying` (current group of any body
  section), `getActiveGroup` (LowerBody -> lower, Torso/RightArm -> upper, LeftArm -> shield arm,
  as an OpenMW name), `getCurrentTime` (`animationData.timings`).
- `cancel(group)` and `clearAnimationQueue(actor, true)` call `tes3.playAnimation{ group = 0 }`,
  which hands the actor back to its AI, only for a group omwcompat started.
  `setLoopingEnabled(false)` on a playing group -> `tes3.cancelAnimationLoop`.
  `skipAnimationThisFrame` -> `tes3.skipAnimationFrame`.
- `I.AnimationController`: `playBlendedAnimation` runs the script's
  playBlendedAnimation handlers (newest first, `false` stops the chain, `options.skip` skips the
  play), then plays as above. Text key handlers (per group, or `''` for all) get `start` from
  MWSE's `playGroup` event (registered on the first text key handler, deduplicated per actor,
  group and frame) and `stop` when a group omwcompat started ends. animationEnded handlers get
  `(group, { startKey, stopKey, completion = 1 })` then. The end is found by a per-frame poll of
  `currentAnimGroups` (`actors.animTick`). A play that never shows up within 10 frames is
  dropped silently. Engine-started animations never reach the play or ended handlers.

Still no-ops answering "not playing": `isLoopingAnimation`, `hasBone` (false);
`getCompletion`, `getTextKeyTime`, `getLoopCount`, `getSpeed` (nil); `setSpeed`, `addGlow`,
`addVfx`, `removeVfx`, `removeAllVfx`, and any name not listed. Non-vanilla groups, groups the
actor lacks, custom start/stop keys and an empty blend mask also play nothing. No text keys
other than `start`/`stop` fire, so mods that wait for `hit`/`attach` need their own timer
fallback (Thieves Pickpocket has one). Every MWSE call is wrapped: a failure is logged once
(`MWSE refused tes3.playAnimation ...`) and the call is skipped.

Logging (library log only): the first unmapped call of each mod logs one warning,
`<mod>: <call> does nothing (<reason>): omwcompat ... maps only simple vanilla-group calls ...`.
The first mapped play logs one note, `<mod>: <call> is played through MWSE ...`. All calls are
counted in `omwcompat.actors.animCalls[mod][name]`. Since 0.5.0 the manifest lists
`openmw.animation` as a partial module (mapped calls partial, no-ops stub, the enums full) and
`I.AnimationController.*` as partial, so the scanner no longer blocks on them. Members that
OpenMW does not document (`getBoneTransform`, `play`) and the engine-internal `_onPlayAnimation`
handlers stay unsupported.

`types.NPC.getDisposition` / `getBaseDisposition` (0.4.2) read the NPC instance's effective /
base disposition (Morrowind has one per NPC, the player argument is ignored);
`setBaseDisposition` / `modifyBaseDisposition` write the base value, clamped to 0..100.

## Movement controls (0.4.3, 0.5.0)

Reads: `sneak`, `run`, `jump` -> `mobile.isSneaking` / `isRunning` / `isJumping`;
`movement` / `sideMovement` -> 1, -1 or 0 from `isMovingForward`/`isMovingBack` and
`isMovingRight`/`isMovingLeft`; `yawChange` / `pitchChange` -> 0 (OpenMW consumes them each
frame).

Writes (0.5.0), on NPCs and creatures that are not the player:

- `yawChange` -> `reference.facing = wrap(facing + value)`, applied at write time. Positive turns
  right, matching OpenMW (`rotation:getYaw()` is `orientation.z` in both). Thieves Pickpocket and
  Vaults Restricted write `angleDifference / 6` every 0.03 s, which converges on the player.
- `run` / `sneak` -> `mobile.forceRun` / `forceSneak` (tes3mobileNPC only; creatures warn).
- `jump = true` -> `mobile:doJump()`; `jump = false` does nothing.

Everything else (`pitchChange`, `movement`, `sideMovement`, `use`, unknown fields, any write on
the player) logs one warning per field (`self.controls.<name> cannot be set (<reason>) ...`) and
is ignored. Mapped writes log one note per field (`self.controls.<name> is applied as ...`).
Counts are in `omwcompat.actors.controlWrites`. A write never raises: Thieves Pickpocket's
`onInactive` writes `yawChange = 0` in `stopTracking` and must still run `finishApology`.

## Library log (0.4.4)

MWSE.log gets only initialization lines, so converted mods and the runtime do not spam it:

- `[omwcompat 0.4.4] loaded`
- `[omwcompat 0.4.4] library log: Data Files/MWSE/logs/omwcompat.log`
- `[omwcompat 0.4.4] registered <Mod> (N script(s)). <notice>` once per registered mod

Everything else (warnings, errors with tracebacks, stub / sound-gate / BUILT_FOR notes, the
optional timing line, debug `RT.log`, hosted scripts' `print()`, and a settings-tab failure)
goes to `Data Files/MWSE/logs/omwcompat.log`. Relative `io.open` paths resolve from the
Morrowind install root, which is MWSE's working directory. `Data Files/MWSE/` already holds
`lib/`, `mods/` and `config/`; `logs/` sits beside them and is not overwritten when Vortex
deploys the library folder (a log under `lib/omwcompat/` would be). `lfs` creates the folder
if it is missing. At session start the previous file is renamed to `omwcompat.log.prev` (one
copy is kept) and a new file is opened; each line is timestamped (`YYYY-MM-DD HH:MM:SS`) and
flushed so a crash does not drop it. If the file cannot be opened, one MWSE.log line says so
and further messages fall back to MWSE.log. Per-site `warnOnce` and the 5-error cap are
unchanged. Hosted scripts still have no `mwse` table: OpenMW mods use `print()`, and injecting
`mwse` would make a dual-engine script take the MWSE path.

A generated `main.lua` from before omw2mwse 0.3.2 still writes its BUILT_FOR mismatch line to
MWSE.log; re-convert the mod to move that line into the library log. A missing-runtime error
from `main.lua` always stays on MWSE.log, because the library never loaded.

## Activation dispatch

1. Object handlers (`addHandlerForObject`), newest first.
2. Type handlers (`addHandlerForType`), newest first.
3. Global `onActivate(object, actor)` engine handlers.

A handler that returns `false` stops the chain and blocks the vanilla activation. The vanilla
activation is also blocked when the target becomes invalid inside a handler, for example
`remove()`. omwcompat's own `actor:activate(original)` call in R3 passes straight through to vanilla.

## Settings (0.2)

`omwcompat.settings` emulates `I.Settings` and `openmw.storage`:

- `registerPage` and `registerGroup` record pages and groups. The renderers `checkbox`,
  `number` (min/max/integer), `select` (items, l10n), `textLine` and `color` (hex text) get
  native MCM controls. `inputBinding` is shown as info only. Custom renderers fall back to a
  control chosen by the default value's type.
- Storage sections named after a settings group are kept in
  `MWSE/config/omwcompat_<Mod>.json` (`mwse.loadConfig`/`saveConfig`), not in the save. Other
  sections stay in the mod's save payload. `subscribe` callbacks run on the next frame after
  every `set`, including MCM edits. Old subscribers are dropped on load.
- At `modConfigReady`, mods with `probeSettings = true` run their declared scripts once in
  probe mode: openmw modules other than storage, interfaces, util, core.l10n and
  async:callback are inert stand-ins, and `API_REVISION` reads 100. That collects the groups
  even from PLAYER/MENU scripts that omwcompat cannot host yet. Their MCM then says changes
  have no effect in game.
- **One shared MCM, "MW Conversions"** (`omwcompat/conversions.lua`). MWSE's Mod Config list
  is flat, so all converted mods share one template, as the suite's `mwmanagermenu` does for
  "MW Conflict Tools". That mod hooks `mwse.registerModConfig` to capture templates the suite
  mods already built; converted mods all register through this one runtime, so the template is
  built directly at `modConfigReady`, one MWSE page (tab) per mod. Tab 1 is always the fixed
  `Disclaimer` page (`C.DISCLAIMER`), including a no-redistribution paragraph (personal use only;
  uploading or sharing a converted mod is forbidden); mod tabs start at tab 2, sorted by original mod name. A
  mod tab is always created, even with nothing to configure, and shows `Original mod:`,
  `Original author:` (or `unknown`), page/license when known, and the one support constant
  `C.SUPPORT` (in the sidebar and as the first item). Settings groups follow as categories. The
  same support line ends the MWSE.log registration line. Closing the menu saves every mod's
  settings and applies pending reloads.
- Hard-coded values that omw2mwse converted call `omwcompat.cfg(key, original)`, which reads
  the `omw2mwse_<Mod>` group (and falls back to the original value when the stored type is
  wrong). `apply = "live"` values are read on every evaluation. For `apply = "reload"` values,
  closing the MCM after a change reloads the mod's scripts in place: `onSave`, then the chunk
  runs again, then `onLoad(saved)`. Activation handlers, subscribers and named timers are
  rebound, and `onObjectActive` refires for active objects.
