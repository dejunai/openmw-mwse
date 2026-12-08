#!/usr/bin/env python3
"""Build the mwsuite OpenMW Conversions Bundle zip (omwcompat 0.6.0 recipe, 2026-12-07).

Written for omw2mwse by dej (dejunai). Developer script: it only writes under --work and never
touches a game install, Data Files or a Vortex folder. Inputs (all read-only):

  --corpus     folder holding the three original OpenMW packages used for the first five mods
               (corpus/leave-the-lights-off/_archive/full/LeaveTheLightsOff, corpus/no-fires-in-bad-weather/_archive/full,
               corpus/wildlife-attacks-npcs-too/_archive/full); default <repo>/corpus
  --prev       the previous bundle build folder: its src-filtered/{mage,shield} (the Mage Robes and Shield
               Unequipper sources with their extras filtered out) and bundle/ (repaired LTLO textures)
  --nexus      folder with the 8 Nexus archives; SHA256SUMS.txt in it is checked first
  --work       output folder (stage/, src/, bundle/, out/)

Usage: scripts/build-suite-bundle.py --prev /workspace/bundle055-20261206 --nexus /workspace/nexus-downloads-20261207 --work /tmp/suite
The .7z archives need py7zr (pip install py7zr); zips use the standard library.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from suite_docs_060 import write_docs  # noqa: E402

REPO = Path(__file__).resolve().parents[1]
STAMP = "20261207"
VERSION = "0.6.0"
NEXUS = "https://www.nexusmods.com/morrowind/mods"
AGPL = "AGPL-3.0 (LICENSE in the original package)"


def perm(n: int) -> str:
    return f"see the Nexus Mods permissions of the original (mod {n})"


# (archive prefix, extract folder, source subfolder, --name, --title, --author, Nexus id, license, description)
NEW = [
    ("FatigueFix Main", "FF", "FatigueFix-main", "CreatureFatigueFix", "Creature Fatigue Fix", "Erin Pentecost, blurpandra", 58583, AGPL,
     "Caps creatures' maximum Fatigue at five times their maximum Health, so Hand-to-Hand, Drain Fatigue and Damage Fatigue work on them."),
    ("Dynamic Morag Tong Armor", "DMTA", "Dynamic Morag Tong Armor", "DynamicMoragTongArmor", "Dynamic Morag Tong Armor", "Rosynant, NazoX9", 58312, perm(58312),
     "Adds a new Morag Tong armor set and hands its pieces out to Morag Tong members by rank, including those from Tamriel Rebuilt and other mods. The player can buy the set after joining the guild and reaching rank 1."),
    ("ErnResetServiceProviders", "RSP", "ErnResetServiceProviders-main", "ResetServiceProviders", "Reset Service Providers", "Erin Pentecost, blurpandra", 60967, AGPL,
     "Puts Silt Strider and other service providers (travel and training by default) back on their platforms when they wander off or fall, in any cell."),
    ("Sneak Fatigue Drain", "SFD", "", "SneakFatigueDrain", "Sneak Fatigue Drain", "Sosnoviy Bor", 58433, perm(58433),
     "Sneaking drains the player's fatigue while moving: a base rate plus the Sneak skill and encumbrance, all configurable."),
    ("Alarmed Morrowind", "AM", "", "AlarmedMorrowind", "Alarmed Morrowind", "alerom1612", 57593, perm(57593),
     "Raises NPC alarm values to 90 or 100 so they react to and report crimes and defend their friends. Chosen NPCs can be blacklisted."),
    ("Daedra Use Bound Equipment", "DUBE", "", "DaedraUseBoundEquipment", "Daedra Use Bound Equipment", "alerom1612", 57698, perm(57698),
     "Removes the weapons, armor and shields from a Daedra's inventory when it dies, so Dremora and Golden Saints stop dropping extremely valuable gear. Rules and chances are configurable; includes the optional Daedric Tower Shield Placement plugin."),
    ("StolenGoods Main", "SG", "StolenGoods-main", "StolenGoodsProgression", "Stolen Goods Progression", "Erin Pentecost, blurpandra", 60332, AGPL,
     "Evidence Chests get harder each time they are plundered: every unlock raises the lock level by 10 and after enough unlocks the chest becomes trapped. Tracked per chest."),
    ("Shelf Control", "SC", "", "ShelfControl", "Shelf Control", "Sosnoviy Bor, Hyacinth, Tinumbra1", 57441, perm(57441),
     "Makes book ownership matter: books for sale must be bought before reading, other people's shelves are off limits unless the owner likes you enough, and libraries and temples stay free."),
]


def run(*args: str) -> None:
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    r = subprocess.run([str(REPO / "bin" / "omw2mwse"), *args], env=env, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"omw2mwse {' '.join(args[:3])} failed:\n{r.stdout}\n{r.stderr}")


def extract(nexus: Path, src: Path) -> None:
    sums = nexus / "SHA256SUMS.txt"
    for line in sums.read_text(encoding="utf-8").splitlines():
        want, _, name = line.strip().partition("  ")
        if name and hashlib.sha256((nexus / name).read_bytes()).hexdigest() != want.lower():
            sys.exit(f"SHA-256 mismatch: {name}")
    for prefix, folder, *_ in NEW:
        arc = next(p for p in sorted(nexus.iterdir()) if p.name.startswith(prefix) and p.suffix in (".zip", ".7z"))
        dest = src / folder
        if arc.suffix == ".zip":
            with zipfile.ZipFile(arc) as z:
                z.extractall(dest)
        else:
            import py7zr  # type: ignore
            with py7zr.SevenZipFile(arc) as z:
                z.extractall(dest)


def build_old(corpus: Path, prev: Path, stage: Path) -> None:
    ltlo = corpus / "leave-the-lights-off/_archive/full/LeaveTheLightsOff"
    run("package", str(ltlo), "--name", "LeaveTheLightsOff", "--title", "Leave The Lights Off", "--out", str(stage / "LeaveTheLightsOff"),
        "--force", "--sidecar", str(REPO / "sidecars/LeaveTheLightsOff.omw2mwse.toml"), "--accept-hardcode-conversions",
        "--meshes-from", str(ltlo / "meshes"), "--description",
        "Turns streetlights, lanterns, torches and lamps off during the day and back on at night or in dark weather (ash storms, blight storms and blizzards).")
    run("package", str(corpus / "no-fires-in-bad-weather/_archive/full"), "--name", "NoFiresinBadWeather", "--title", "No Fires in Bad Weather",
        "--out", str(stage / "NoFiresinBadWeather"), "--force", "--description",
        "Puts out outdoor torches, candles and fire pits in rain, thunderstorms and blizzards, and relights them when the weather clears.")
    run("package", str(corpus / "wildlife-attacks-npcs-too/_archive/full"), "--name", "wildlife_attacks_npc", "--title", "Wildlife Attacks NPCs Too",
        "--out", str(stage / "wildlife_attacks_npc"), "--force", "--description",
        "Makes listed wildlife creatures attack nearby NPCs, not only the player, based on each creature's Fight value.")
    run("package", str(prev / "src-filtered/mage"), "--name", "MageRobesForOpenMWLua", "--title", "Mage Robes for OpenMW-Lua",
        "--out", str(stage / "MageRobesForOpenMWLua"), "--force", "--author", "johnnyhostile",
        "--source-url", "https://gitlab.com/modding-openmw/mage-robes-for-openmw-lua",
        "--description", "Dynamically dresses NPCs with Mage Robes by Melchior Dahrk.")
    run("package", str(prev / "src-filtered/shield"), "--name", "ShieldUnequipper", "--title", "Shield Unequipper",
        "--out", str(stage / "ShieldUnequipper"), "--force", "--author", "johnnyhostile, mym",
        "--source-url", "https://gitlab.com/modding-openmw/shield-unequipper",
        "--description", "Un-equips the shield when equipping any two-handed weapon. You no longer can benefit from the armor rating of the shield while both hands are occupied.")


def build_new(src: Path, stage: Path) -> None:
    for _, folder, sub, name, title, author, nid, lic, desc in NEW:
        run("package", str(src / folder / sub) if sub else str(src / folder), "--name", name, "--title", title, "--out", str(stage / name),
            "--force", "--author", author, "--source-url", f"{NEXUS}/{nid}", "--license", lic, "--description", desc)


def sha(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def assemble(stage: Path, prev: Path, bundle: Path) -> None:
    if bundle.exists():
        shutil.rmtree(bundle)
    bundle.mkdir(parents=True)
    for m in sorted(p.name for p in stage.iterdir()):
        data = stage / m / "Data Files"
        for f in sorted(data.rglob("*")):
            if not f.is_file():
                continue
            t = bundle / f.relative_to(data)
            if t.exists():
                if sha(t) != sha(f):
                    sys.exit(f"two mods ship different {f.relative_to(data)}")
                continue
            t.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(f, t)
        rep = bundle / "MWSE/mods/mwsuite/openmw" / m / "OMW2MWSE-REPORT.md"
        shutil.copy2(stage / m / "OMW2MWSE-REPORT.md", rep)
    # the repaired LTLO textures (and their .repaired.sha256 records) are carried over unchanged
    for f in (prev / "bundle/textures").glob("*.dds"):
        shutil.copy2(f, bundle / "textures" / f.name)
    for f in (prev / "bundle/Off/LeaveTheLightsOff/OpenMW/textures").glob("*.repaired.sha256"):
        shutil.copy2(f, bundle / "Off/LeaveTheLightsOff/OpenMW/textures" / f.name)
    # README-mwsuite.md: paths relative to the zip root (the stage root is Data Files)
    for m in ["wildlife_attacks_npc"] + [n[3] for n in NEW]:
        p = bundle / "MWSE/mods/mwsuite/openmw" / m / "README-mwsuite.md"
        p.write_text(p.read_text(encoding="utf-8").replace("`Data Files/", "`"), encoding="utf-8", newline="")


def write_zip(bundle: Path, out: Path) -> Path:
    out.mkdir(parents=True, exist_ok=True)
    z = out / f"mwsuite - OpenMW Conversions Bundle (omwcompat {VERSION})-{STAMP}.zip"
    with zipfile.ZipFile(z, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for p in sorted(q for q in bundle.rglob("*") if q.is_file()):
            zf.write(p, p.relative_to(bundle).as_posix())
    return z


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--corpus", type=Path, default=REPO / "corpus")
    ap.add_argument("--prev", type=Path, required=True)
    ap.add_argument("--nexus", type=Path, required=True)
    ap.add_argument("--work", type=Path, required=True)
    a = ap.parse_args()
    stage, src = a.work / "stage", a.work / "src"
    for d in (stage, src):
        if d.exists():
            shutil.rmtree(d)
        d.mkdir(parents=True)
    extract(a.nexus, src)
    build_old(a.corpus, a.prev, stage)
    build_new(src, stage)
    assemble(stage, a.prev, a.work / "bundle")
    write_docs(a.work / "bundle", a.prev)
    z = write_zip(a.work / "bundle", a.work / "out")
    print(f"{z} {z.stat().st_size} bytes sha256 {sha(z)}")


if __name__ == "__main__":
    main()
