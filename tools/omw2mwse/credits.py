"""Author and description (intent) for a converted OpenMW package.

Names come only from the source package itself or from the caller (CLI / sidecar):
fomod/info.xml, an original *-metadata.toml, a README, a Lua/omwscripts header
comment, or a TES3 plugin header whose description belongs to this mod. A TES3
header that names a different mod (for example NFiBW's leftover "Go Home!"
header) is ignored. This module never invents a name.
"""
from __future__ import annotations

import re
import xml.etree.ElementTree as ET
from pathlib import Path

from . import tes3
from . import tomlcompat

CONVERTER_CREDIT = "converted for MWSE by dej (dejunai)"
TES3_CREDIT = "dej (dejunai)"  # TES3 author is 32 bytes; the full converter credit does not fit
UNKNOWN_AUTHOR = "not named in the original package"

_README_NAMES = {
    "readme", "readme.md", "readme.txt", "readme.rst", "readme.rtf",
    "read me.txt", "read_me.txt", "description.txt", "description.md",
}
_AUTHOR_LABEL = re.compile(
    r"(?im)^\s*(?:openmw-lua\s+script\s+author|script\s+author|authors?)\s*[:\-]\s*(.*)$"
)
_LIST_ITEM = re.compile(r"^\s*[-*]\s+\*{0,2}([^*]+?)\*{0,2}\s*(?:\([^)]*\))?\s*$")
_BOLD = re.compile(r"\*\*([^*]+)\*\*")
_HEADER_AUTHOR = re.compile(
    r"(?im)^\s*--\s*@?authors?\s*[:\-]\s*(.+)$"
)


def _clean(s: str) -> str:
    s = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", s)  # markdown links
    s = re.sub(r"[*_`]+", "", s)
    s = re.sub(r"\s+", " ", s).strip(" \t-–,:;")
    return s


def _split_names(s: str) -> list[str]:
    s = _clean(s)
    if not s:
        return []
    parts = re.split(r"\s*(?:,|;|&| and )\s*", s)
    out = []
    for p in parts:
        p = re.sub(r"\s*\([^)]*\)\s*$", "", p).strip()
        if p and p.lower() not in {"unknown", "n/a", "none", "tba", "tbd"}:
            out.append(p)
    return out


def _from_fomod(d: Path, found: dict) -> None:
    for x in d.iterdir() if d.is_dir() else []:
        if not (x.is_dir() and x.name.lower() == "fomod"):
            continue
        for f in x.iterdir():
            if f.name.lower() != "info.xml":
                continue
            try:
                root = ET.fromstring(f.read_bytes())
            except ET.ParseError:
                continue
            # Skip a fomod we wrote ourselves (a second convert must not treat
            # "converted for MWSE by dej (dejunai)" as the original author).
            author_el = root.find("Author")
            desc_el = root.find("Description")
            blob = " ".join([
                author_el.text if author_el is not None and author_el.text else "",
                desc_el.text if desc_el is not None and desc_el.text else "",
            ]).lower()
            if "converted for mwse by dej" in blob or "unofficial mwse conversion" in blob:
                continue
            for tag, key in (("Name", "title"), ("Author", "author"), ("Website", "url"),
                             ("Description", "description")):
                el = root.find(tag)
                if el is not None and (el.text or "").strip():
                    found.setdefault(key, el.text.strip())


def _from_metadata_toml(d: Path, found: dict) -> None:
    for f in sorted(d.glob("*metadata.toml")):
        try:
            data = tomlcompat.loads(f.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if str(data.get("tools", {}).get("mwse", {}).get("lua-mod", "")).startswith("mwsuite."):
            continue
        pkg = data.get("package", {})
        if pkg.get("name"):
            found.setdefault("title", str(pkg["name"]))
        authors = [str(a) for a in pkg.get("authors", []) if "mwsuite" not in str(a).lower()
                   and "dej (dejunai)" not in str(a).lower()
                   and "unknown" not in str(a).lower()]
        if authors:
            found.setdefault("author", re.sub(r"\s*\((original mod|author)\)$", "", authors[0]))
            if len(authors) > 1:
                found.setdefault("authors", [
                    re.sub(r"\s*\((original mod|author)\)$", "", a) for a in authors
                ])
        if pkg.get("homepage"):
            found.setdefault("url", str(pkg["homepage"]))
        desc = (pkg.get("description") or "").strip()
        if desc and not desc.lower().startswith("unofficial mwsuite"):
            found.setdefault("description", desc)


def _readme_paths(d: Path) -> list[Path]:
    out = []
    for f in sorted(d.iterdir()) if d.is_dir() else []:
        if f.is_file() and f.name.lower() in _README_NAMES:
            out.append(f)
    return out


def _from_readme_text(text: str) -> dict:
    found: dict = {}
    # Prefer an explicit "OpenMW-Lua script author" / "script author" over a
    # listed asset-pack author (Mage Robes README credits Melchior Dahrk for the
    # robes and johnnyhostile for the OpenMW-Lua script).
    script_author = None
    listed: list[str] = []
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        m = _AUTHOR_LABEL.match(lines[i])
        if m:
            label = lines[i].split(":")[0].strip().lower() if ":" in lines[i] else ""
            rest = m.group(1).strip()
            names = _split_names(rest) if rest else []
            if not names:
                j = i + 1
                while j < len(lines):
                    item = _LIST_ITEM.match(lines[j])
                    if item:
                        names.extend(_split_names(item.group(1)))
                        j += 1
                        continue
                    if lines[j].strip() == "":
                        j += 1
                        if j < len(lines) and _LIST_ITEM.match(lines[j]):
                            continue
                    break
            if "script author" in label:
                script_author = names
            elif names:
                listed.extend(names)
        i += 1
    names = script_author or listed
    if names:
        # unique, order preserved
        seen, uniq = set(), []
        for n in names:
            k = n.lower()
            if k not in seen:
                seen.add(k)
                uniq.append(n)
        found["author"] = ", ".join(uniq)
        if len(uniq) > 1:
            found["authors"] = uniq
    # First prose paragraph after an optional # title, before Credits/Installation
    para: list[str] = []
    started = False
    for line in lines:
        st = line.strip()
        if st.startswith("#"):
            if started and para:
                break
            continue
        if re.match(r"(?i)^#{0,3}\s*(credits?|installation|requirements?|web|localization|lua interface)\b", st):
            break
        if not st:
            if para:
                break
            continue
        started = True
        para.append(st)
    if para:
        found["description"] = _clean(" ".join(para))
    return found


def _from_readme(d: Path, found: dict) -> None:
    for f in _readme_paths(d):
        try:
            text = f.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            try:
                text = f.read_text(encoding="latin-1")
            except OSError:
                continue
        got = _from_readme_text(text)
        for k, v in got.items():
            found.setdefault(k, v)
        if got:
            break


def _from_script_headers(d: Path, found: dict) -> None:
    if "author" in found:
        return
    for folder in (d, d / "scripts"):
        if not folder.is_dir():
            continue
        for f in sorted(folder.rglob("*")):
            if f.suffix.lower() not in {".lua", ".omwscripts"}:
                continue
            try:
                text = f.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            for line in text.splitlines()[:30]:
                m = _HEADER_AUTHOR.match(line)
                if m:
                    names = _split_names(m.group(1))
                    if names:
                        found.setdefault("author", ", ".join(names))
                        return


def _title_tokens(*parts: str) -> set[str]:
    stop = {"the", "a", "an", "of", "for", "and", "in", "to", "on", "openmw", "lua", "mwse", "mod"}
    tok: set[str] = set()
    for p in parts:
        for t in re.findall(r"[A-Za-z]{4,}", p or ""):
            low = t.lower()
            if low not in stop:
                tok.add(low)
    return tok


def _from_tes3(d: Path, found: dict, title_hint: str) -> None:
    """Use a TES3/omwaddon header only when its description belongs to this mod.

    An empty description with a non-empty author is accepted. A description that
    does not share any content word with the mod title (NFiBW's header is
    "MWScript bridge for Go Home!") is rejected, author included.
    """
    if not d.is_dir():
        return
    for f in sorted(d.iterdir()):
        if f.suffix.lower() not in {".esp", ".esm", ".omwaddon", ".omwgame"}:
            continue
        try:
            data = f.read_bytes()
        except OSError:
            continue
        info = tes3.hedr_fields(data)
        if not info:
            continue
        author, desc = info["author"], info["description"]
        # Installed copies we patched (TES3 author "dej (dejunai)", or a
        # description that names the MWSE conversion) must not be read back
        # as the original author on a second convert.
        blob = f"{author} {desc}".lower()
        if "dej (dejunai)" in blob or "mwse conversion by dej" in blob or "converted for mwse by dej" in blob:
            continue
        if desc:
            tokens = _title_tokens(title_hint, d.name, found.get("title", ""))
            desc_tok = _title_tokens(desc)
            if tokens and not (tokens & desc_tok):
                continue  # leftover header from another mod
            found.setdefault("description", desc)
        if author and author.lower() not in {"unknown", "none"}:
            found.setdefault("author", author)


def detect_credits(dirs, title_hint: str = "") -> dict:
    """Original mod name, author, page and a brief intent description from the
    package next to the source. Best effort; never invents a name."""
    found: dict = {}
    for d in dirs:
        d = Path(d)
        if not d.is_dir():
            continue
        _from_fomod(d, found)
        _from_metadata_toml(d, found)
        _from_readme(d, found)
        _from_script_headers(d, found)
        _from_tes3(d, found, title_hint or found.get("title") or d.name)
    return found


def authors_list(c: dict) -> list[str]:
    """Original authors (if any) followed by the converter credit. Never includes
    the word 'unknown' as an author."""
    raw = c.get("authors")
    if isinstance(raw, str):
        raw = _split_names(raw)
    names = [a for a in (raw or []) if a and "unknown" not in a.lower()
             and a != UNKNOWN_AUTHOR]
    if not names:
        author = (c.get("author") or "").strip()
        if author and "unknown" not in author.lower() and author != UNKNOWN_AUTHOR:
            names = _split_names(author) or [author]
    names = [n for n in names if CONVERTER_CREDIT not in n and "mwsuite / dej" not in n]
    names.append(CONVERTER_CREDIT)
    return names


def original_author_line(c: dict) -> str:
    """Display form for notices and the MCM tab, or UNKNOWN_AUTHOR."""
    names = [n for n in authors_list(c) if n != CONVERTER_CREDIT]
    return ", ".join(names) if names else UNKNOWN_AUTHOR


def tes3_author_field(c: dict) -> str:
    """Fits in a 32-byte TES3 author field (31 chars + NUL)."""
    orig = original_author_line(c)
    if orig == UNKNOWN_AUTHOR:
        return TES3_CREDIT
    # first author only if the joined list is long
    first = (c.get("authors") or [orig])[0] if isinstance(c.get("authors"), list) else orig.split(",")[0].strip()
    for cand in (f"{orig} / {TES3_CREDIT}", f"{orig} / dej", f"{first} / {TES3_CREDIT}", f"{first} / dej", first):
        if len(cand) <= 31:
            return cand
    return first[:31]


def tes3_description_field(c: dict) -> str:
    intent = (c.get("description") or "").strip()
    title = c.get("title") or "this mod"
    if intent:
        s = intent
        if TES3_CREDIT not in s and "dej (dejunai)" not in s:
            s = s.rstrip(".") + ".  MWSE conversion by " + TES3_CREDIT + "."
    else:
        auth = original_author_line(c)
        if auth == UNKNOWN_AUTHOR:
            s = f"Unofficial MWSE conversion of {title} by {TES3_CREDIT}."
        else:
            s = f"Unofficial MWSE conversion of {title} by {auth}.  Converted for MWSE by {TES3_CREDIT}."
    return s[:255]


def metadata_description(c: dict, built_by: str = "") -> str:
    intent = (c.get("description") or "").strip()
    title = c.get("title") or "this mod"
    auth = original_author_line(c)
    if auth == UNKNOWN_AUTHOR:
        conv = f"Unofficial MWSE conversion of {title}. Converted for MWSE by dej (dejunai)."
    else:
        conv = f"Unofficial MWSE conversion of {title} by {auth}. Converted for MWSE by dej (dejunai)."
    parts = [p for p in (intent, conv) if p]
    if built_by:
        parts.append(built_by.rstrip(".") + ".")
    return " ".join(parts)


def render_fomod(name: str, c: dict, version: str = "", *, website: str | None = None) -> str:
    """fomod/info.xml. Vortex (and other FOMod-aware managers) read Name, Author,
    Version, Website and Description from this file when present in an archive."""
    def esc(s: str) -> str:
        return (s or "").replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

    title = c.get("title") or name
    author = ", ".join(authors_list(c))
    desc = metadata_description(c)
    url = website or c.get("url") or ""
    lines = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        "<fomod>",
        f"  <Name>{esc(title)}</Name>",
        f"  <Author>{esc(author)}</Author>",
    ]
    if version:
        lines.append(f"  <Version>{esc(version)}</Version>")
    if url:
        lines.append(f"  <Website>{esc(url)}</Website>")
    lines.append(f"  <Description>{esc(desc)}</Description>")
    lines.append("</fomod>")
    lines.append("")
    return "\n".join(lines)
