# -*- coding: utf-8 -*-
"""Pick and register a font that can actually show CJK / non-Latin text.

Windows only (XP SP3 through Windows 11). reportlab's default fonts (Helvetica,
Times, Courier) are Latin-1 only: any Chinese / Japanese / Korean / Cyrillic-extra
/ Arabic character becomes a black box or a blank. That is the single most common
"why does my generated PDF look broken" failure.

No font path is hardcoded to a drive letter: every path is built from
%SystemRoot%\\Fonts, so a Windows installed on D: or E: works the same.

Two strategies, tried in order:
  1. embed a real TTF/TTC found on this machine (best fidelity, fully portable
     output because the glyphs travel inside the PDF)
  2. register reportlab's built-in CID font 'STSong-Light' (needs NO font file
     and works everywhere, but the PDF only references the font - the viewer
     substitutes a local CJK font)

Windows version note (matters on XP): Microsoft YaHei (msyh.ttc) shipped with
Vista and DengXian (Deng.ttf) with Windows 10, so neither exists on XP. SimHei
and SimSun do, which is why the candidate list includes them - the first file
that actually exists wins, so XP falls back to SimHei automatically.

Usage:
    from pdf_font import register_cjk_font
    font_name = register_cjk_font()      # -> a name usable as fontName=...

    python pdf_font.py            # probe only, prints what it found
    python pdf_font.py --lang ja  # prefer Japanese candidates
"""
from __future__ import print_function

import os
import sys

if hasattr(sys.stdout, "reconfigure"):          # Python 3.7+; a no-op on 2.7/3.4
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

# The system font directory, resolved at import time. %SystemRoot% is C:\Windows
# by default but can be any drive/folder, so never write the literal.
FONT_DIR = os.path.expandvars(r"%SystemRoot%\Fonts")
if not os.path.isdir(FONT_DIR):                 # last-ditch fallback
    FONT_DIR = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts")


def _fp(name):
    """Build a font path inside the system font directory."""
    return os.path.join(FONT_DIR, name)


# Candidate font files, most-preferred first. All are shipped by some version of
# Windows - do not add paths that require a download. The isfile() check in
# find_candidates() means an absent font is simply skipped.
CANDIDATES = [
    ("MSYH",     _fp("msyh.ttc")),      # Microsoft YaHei - Vista and later
    ("MSYH",     _fp("msyh.ttf")),
    ("SimHei",   _fp("simhei.ttf")),    # present since XP - the XP fallback
    ("SimSun",   _fp("simsun.ttc")),    # present since XP
    ("SimSun",   _fp("simsun.ttf")),
    ("DengXian", _fp("Deng.ttf")),      # Windows 10 and later
]

# Per-user fonts (Windows 10 1809+ installs "for me only" fonts here).
SEARCH_DIRS = [
    os.path.expandvars(r"%LOCALAPPDATA%\Microsoft\Windows\Fonts"),
]

CJK_HINTS = ("cjk", "song", "hei", "kai", "ming", "yahei", "msyh", "simsun",
             "simhei", "deng", "gothic", "mincho", "batang", "gulim", "malgun",
             "hiragino", "msgothic", "meiryo", "yugothic")

# Japanese / Korean candidates. macOS and Linux entries were removed when this
# skill became Windows-only; the Windows-shipped fonts are what remain.
LANG_EXTRA = {
    "ja": [("YuGothic",   _fp("YuGothR.ttc")),
           ("YuGothic",   _fp("YuGothM.ttc")),
           ("MSMincho",   _fp("msmincho.ttc")),
           ("MSMincho",   _fp("msmincho.ttf")),
           ("MSGothic",   _fp("msgothic.ttc")),
           ("Meiryo",     _fp("meiryo.ttc"))],
    "ko": [("MalgunGothic", _fp("malgun.ttf")),
           ("MalgunGothic", _fp("malgunbd.ttf")),
           ("Batang",       _fp("batang.ttc")),
           ("Gulim",        _fp("gulim.ttc"))],
}


def find_candidates(lang=None):
    """Yield (name, path) for font files that exist, in preference order.
    Paths are plain str (no pathlib: Path.expanduser needs 3.5)."""
    seen = set()
    lists = []
    if lang and lang in LANG_EXTRA:
        lists.append(LANG_EXTRA[lang])
    lists.append(CANDIDATES)
    for lst in lists:
        for name, path in lst:
            if (name, path) in seen:
                continue
            seen.add((name, path))
            try:
                if os.path.isfile(path):
                    yield name, path
            except OSError:
                continue


def scan_dirs(lang=None):
    """Last resort: scan the per-user font directory for anything CJK-ish.
    Uses os.listdir rather than Path.rglob (3.5+)."""
    for base in SEARCH_DIRS:
        if not base or not os.path.isdir(base):
            continue
        try:
            names = os.listdir(base)
        except OSError:
            continue
        for fn in sorted(names):
            low = fn.lower()
            if os.path.splitext(low)[1] not in (".ttf", ".ttc", ".otf"):
                continue
            if any(h in low for h in CJK_HINTS):
                yield low.split(".")[0][:24], os.path.join(base, fn)


def register_cjk_font(lang=None, prefer_embed=True, verbose=False):
    """Register a CJK-capable font with reportlab. Returns the fontName string.

    Never hardcode the result: always call this on the machine that builds the
    PDF. Raises RuntimeError if reportlab is missing or nothing usable exists.
    """
    try:
        from reportlab.pdfbase import pdfmetrics
        from reportlab.pdfbase.ttfonts import TTFont
    except ImportError as exc:
        raise RuntimeError(
            "reportlab is not installed - install it first "
            "(python -m pip install reportlab): %s" % exc)

    if prefer_embed:
        sources = list(find_candidates(lang)) + list(scan_dirs(lang))
        for name, path in sources:
            try:
                # subfontIndex=0 works for both .ttf and .ttc collections
                pdfmetrics.registerFont(TTFont(name, path))
                if verbose:
                    print("font: embedded %s from %s" % (name, path))
                return name
            except Exception as exc:
                if verbose:
                    print("font: %s failed (%s)" % (path, exc))
                continue

    # Built-in CID font: no file needed. Requires the Adobe Asian font pack in
    # very old viewers; every modern reader substitutes automatically.
    try:
        from reportlab.pdfbase.cidfonts import UnicodeCIDFont
        pdfmetrics.registerFont(UnicodeCIDFont("STSong-Light"))
        if verbose:
            print("font: using built-in CID font STSong-Light (not embedded)")
        return "STSong-Light"
    except Exception as exc:
        raise RuntimeError("no usable CJK font found on this Windows machine: %s" % exc)


def main(argv):
    lang = None
    verbose = True
    if "--lang" in argv:
        lang = argv[argv.index("--lang") + 1]
    print("platform: Windows")
    print("system font dir: %s" % FONT_DIR)
    print("\n-- font files found (preference order) --")
    found = list(find_candidates(lang)) + list(scan_dirs(lang))
    for name, path in found[:12]:
        print("  %-20s %s" % (name, path))
    if not found:
        print("  (none)")
    print("\n-- registering --")
    try:
        fn = register_cjk_font(lang=lang, verbose=verbose)
        print("OK: use fontName='%s' in ParagraphStyle / canvas.setFont" % fn)
        return 0
    except RuntimeError as exc:
        print("FAILED: %s" % exc)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
