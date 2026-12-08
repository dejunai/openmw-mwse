"""Bundle README and fomod/info.xml text for the 0.6.0 suite bundle (used by build-suite-bundle.py).
Written for omw2mwse by dej (dejunai)."""
from pathlib import Path

HEAD = """# mwsuite - OpenMW Conversions Bundle (omwcompat 0.6.0)

Thirteen OpenMW-only Lua mods converted to MWSE by omw2mwse 0.3.2, sharing ONE copy of the
omwcompat 0.6.0 runtime. Install as a normal Data Files root mod. Beta: back up your saves.

This is a stop-gap package (a single Vortex download instead of tidy converting staged mods
itself). Tooling and source: https://github.com/dejunai/openmw-mwse (omw2mwse + omwcompat; the
0.6.0 work is on branch v060-nexus, not yet on origin/main). Built 2026-12-07.
Support: dej (dejunai) via the Nexus Mods forums. Please do not contact the original authors about this build.

## Included mods

| Mod | Original author / page | What it does | MWSE folder |
|---|---|---|---|
| Leave The Lights Off | OwnlyMe, https://www.nexusmods.com/morrowind/mods/57510 | Lights go off by day and on at night or in dark weather. | `MWSE/mods/mwsuite/openmw/LeaveTheLightsOff` |
| No Fires in Bad Weather (OpenMW) | not named in the original package, Nexus mod 57579 | Puts out outdoor fires in rain, thunderstorms and blizzards. | `MWSE/mods/mwsuite/openmw/NoFiresinBadWeather` |
| Wildlife Attacks NPCs Too | not named in the original package, Nexus mod 54448 | Wildlife creatures attack nearby NPCs too. | `MWSE/mods/mwsuite/openmw/wildlife_attacks_npc` |
| Mage Robes for OpenMW-Lua | johnnyhostile, https://gitlab.com/modding-openmw/mage-robes-for-openmw-lua | Dresses NPCs with Mage Robes by Melchior Dahrk. | `MWSE/mods/mwsuite/openmw/MageRobesForOpenMWLua` |
| Shield Unequipper | johnnyhostile, mym, https://gitlab.com/modding-openmw/shield-unequipper | Un-equips the shield for a two-handed weapon. | `MWSE/mods/mwsuite/openmw/ShieldUnequipper` |
| Creature Fatigue Fix | Erin Pentecost, blurpandra (Nexus), https://www.nexusmods.com/morrowind/mods/58583 | Caps creature Fatigue at 5x their Health. | `MWSE/mods/mwsuite/openmw/CreatureFatigueFix` |
| Dynamic Morag Tong Armor | Rosynant (models by NazoX9), https://www.nexusmods.com/morrowind/mods/58312 | New Morag Tong armor worn by guild members and sold to the player. | `MWSE/mods/mwsuite/openmw/DynamicMoragTongArmor` |
| Reset Service Providers | Erin Pentecost, blurpandra (Nexus), https://www.nexusmods.com/morrowind/mods/60967 | Puts Silt Striders and other providers back on their platforms. | `MWSE/mods/mwsuite/openmw/ResetServiceProviders` |
| Sneak Fatigue Drain | Sosnoviy Bor, https://www.nexusmods.com/morrowind/mods/58433 | Sneaking drains fatigue while moving. | `MWSE/mods/mwsuite/openmw/SneakFatigueDrain` |
| Alarmed Morrowind | alerom1612, https://www.nexusmods.com/morrowind/mods/57593 | Raises NPC alarm so they react to crimes. | `MWSE/mods/mwsuite/openmw/AlarmedMorrowind` |
| Daedra Use Bound Equipment | alerom1612, https://www.nexusmods.com/morrowind/mods/57698 | Daedra gear vanishes when they die. | `MWSE/mods/mwsuite/openmw/DaedraUseBoundEquipment` |
| Stolen Goods Progression | Erin Pentecost, blurpandra (Nexus), https://www.nexusmods.com/morrowind/mods/60332 | Evidence chests get harder and then trapped as they are plundered. | `MWSE/mods/mwsuite/openmw/StolenGoodsProgression` |
| Shelf Control | Sosnoviy Bor (messages by Hyacinth, Tinumbra1), https://www.nexusmods.com/morrowind/mods/57441 | Book ownership matters: buy shop books, keep out of private shelves. | `MWSE/mods/mwsuite/openmw/ShelfControl` |

Each mod folder has its own `README-mwsuite.md` and `OMW2MWSE-REPORT.md`.
The complete original OpenMW packages are kept untouched under `Off/<plugin>/OpenMW/`
(Morrowind does not load anything from `Off/`).

## Layout

- `MWSE/lib/omwcompat.lua`, `MWSE/lib/omwcompat/*`: the single shared runtime (omwcompat 0.6.0, including `diag.lua`).
- `MWSE/mods/mwsuite/openmw/<Mod>/`: loader (`main.lua`), hosted OpenMW Lua, report.
- Plugins: `No Fires in Bad Weather.esp` (converted from the original .omwaddon) and
  `Dynamic_Morag_Tong_Armor.esp` (the new armor and the vendor edit) are what those two mods need.
  `Daedric Tower Shield Placement.ESP` is the optional plugin of Daedra Use Bound Equipment
  (it places one Daedric Tower Shield with a collector); enable it only if you want that.
  `wildlife_getfight.esp` is obsolete and is kept only under `Off/wildlife_attacks_npc/OpenMW/`.
  The Russian copy of the Daedric Tower Shield Placement plugin is under `Extras/` and is not enabled.
- `meshes/`, `textures/`: Leave The Lights Off assets (the `off99` meshes, the `meshes/omwc/ltlo`
  short-path aliases, and the repaired lantern textures) plus the Dynamic Morag Tong Armor meshes (`Meshes/NX9`).
  `Icons/`, `Textures/`: Dynamic Morag Tong Armor icons and textures.
- `*-metadata.toml`: per-mod MWSE package name, authors and a brief intent.
- `fomod/info.xml`: Author, Version and Description for Vortex (and other FOMod-aware managers).

## Changes since the 0.5.5 bundle (omwcompat 0.6.0)

Eight mods are new, and the runtime gained what they need. What the first five mods do is unchanged.

- New conversions: Creature Fatigue Fix, Dynamic Morag Tong Armor, Reset Service Providers,
  Sneak Fatigue Drain, Alarmed Morrowind, Daedra Use Bound Equipment, Stolen Goods Progression,
  Shelf Control. Each has a real author and a short description in its MCM tab, its metadata
  and `fomod/info.xml`.
- Settings pages of MENU scripts that only register settings now reach the MCM.
- New runtime API: actor speed, encumbrance and capacity; `Lockable.setTrapSpell`; `I.Crimes`
  (`commitCrime`) and `CommitCrime`, mapped to `tes3.triggerCrime`; the `Died` event for actors with
  a hosted local script; record `servicesOffered`, `class`, `race`, `isRespawning`, creature type,
  book `isScroll` and leveled creature lists. Details in the repository's `docs/GAPS.md`.
- Fixed: writing an AI stat's base value (Alarmed Morrowind) stacked on every load; a CRLF in a
  mod description broke a generated `main.lua` (Daedra Use Bound Equipment).
- The five existing conversions were rebuilt from the same originals with the same settings and
  credits; only the version and the runtime changed. The repaired lantern textures are unchanged.
- Dynamic Morag Tong Armor is a content mod (new armor, one edited vendor). Its author allows
  conversion with credit but forbids re-uploading; keep this bundle to yourself.

"""

AUTHORS = "OwnlyMe, johnnyhostile, mym, Erin Pentecost, blurpandra, Rosynant, NazoX9, Sosnoviy Bor, Hyacinth, Tinumbra1, alerom1612, converted for MWSE by dej (dejunai)"

DESC = ("Thirteen OpenMW Lua mods converted to run on Morrowind with MWSE: Leave The Lights Off (OwnlyMe), No Fires in Bad Weather, "
        "Wildlife Attacks NPCs Too, Mage Robes for OpenMW-Lua (johnnyhostile), Shield Unequipper (johnnyhostile, mym), "
        "Creature Fatigue Fix, Reset Service Providers and Stolen Goods Progression (Erin Pentecost, blurpandra), "
        "Dynamic Morag Tong Armor (Rosynant, models by NazoX9), Sneak Fatigue Drain and Shelf Control (Sosnoviy Bor; messages by Hyacinth and Tinumbra1), "
        "and Alarmed Morrowind and Daedra Use Bound Equipment (alerom1612). They share one omwcompat 0.6.0 runtime. "
        "Converted for MWSE by dej (dejunai). Personal use only; please do not contact the original authors about this build.")

XML = """<?xml version="1.0" encoding="UTF-8"?>
<fomod>
  <Name>mwsuite - OpenMW Conversions Bundle</Name>
  <Author>{authors}</Author>
  <Version>0.6.0</Version>
  <Website>https://github.com/dejunai/openmw-mwse</Website>
  <Description>{desc}</Description>
</fomod>
"""


def write_docs(out: Path, prev: Path) -> None:
    """Write Docs/<README> (the 0.6.0 section on top of the earlier sections) and fomod/info.xml into out."""
    old = (prev / "bundle/Docs/mwsuite - OpenMW Conversions Bundle - README.md").read_text(encoding="utf-8")
    body = HEAD + old[old.index("## Changes since the 0.5.4 bundle"):]
    (out / "Docs").mkdir(exist_ok=True)
    (out / "Docs/mwsuite - OpenMW Conversions Bundle - README.md").write_text(body, encoding="utf-8", newline="\n")
    (out / "fomod").mkdir(exist_ok=True)
    (out / "fomod/info.xml").write_text(XML.format(authors=AUTHORS, desc=DESC), encoding="utf-8", newline="\n")
