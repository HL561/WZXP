# -*- coding: utf-8 -*-
"""Probe this Windows machine for PDF capabilities (Windows XP SP3 - Windows 11).

Stdlib only. Prints a human-readable report, or JSON with --json.
Exit code: 0 if at least one render backend exists, 1 otherwise.

Written for Python 2.7 / 3.4+ dual compatibility, because that is all a Windows
XP box can run. `importlib.util` is 3.4+ only, so it is imported inside a guard
and have() falls back to importlib.find_loader / a real import.

Usage:
    python pdf_env.py [--json]
"""
from __future__ import print_function

import json
import os
import platform
import sys

try:
    import importlib.util as _ilu      # Python 3.4+
except ImportError:
    _ilu = None                        # Python 2.7 (the usual XP interpreter)

if hasattr(sys.stdout, "reconfigure"):
    # Windows console defaults to a legacy code page (GBK/CP437); without this
    # printing a font path or an emoji can raise UnicodeEncodeError.
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")

PY_LIBS = [
    "pypdf",
    "PyPDF2",
    "reportlab",
    "pdfplumber",
    "pypdfium2",
    "pymupdf",       # PyMuPDF >= 2.0 module name
    "fitz",          # PyMuPDF <= 1.x (and the 2.x deprecation shim)
    "pdf2image",     # poppler wrapper
    "PIL",           # Pillow
]

# Render backends in preference order: (import name, how to install on Windows)
BACKENDS = [
    ("pypdfium2", {
        "win": 'python -m pip install pypdfium2',
    }),
    ("fitz", {
        "win": 'python -m pip install PyMuPDF',
    }),
    ("pdf2image", {
        # pdf2image is only a wrapper; the poppler binaries are the real dep,
        # and there is no official poppler build for Windows at all.
        "win": 'python -m pip install pdf2image  +  download a Windows poppler build and put its bin dir on PATH (or pass poppler_path=...)',
    }),
]

SYSTEM_BINARIES = ["pdftoppm", "pdftotext", "pdfinfo", "qpdf", "gs"]

# ---------------------------------------------------------------------------
# Windows XP / Python 3.4 ceiling
#
# python.org documents every release from 3.5.0 on as "cannot be used on
# Windows XP or earlier", so Python 3.4.4 is the last interpreter XP can run.
# That freezes the whole dependency set at the last versions that still shipped
# a cp34 wheel or a py3-none-any wheel declaring >=3.4. Verified against PyPI
# release metadata - these are the ceilings, not guesses.
# ---------------------------------------------------------------------------
XP_MAX_PY = (3, 4)
XP_VERSIONS = {
    # package        newest XP-installable   why
    "PyPDF2":       ("1.28.6",   "last py3-none-any wheel; no `pypdf` exists for 3.4"),
    "reportlab":    ("3.5.23",   "last cp34-win32 / cp34-win_amd64 wheel"),
    "PyMuPDF":      ("1.16.6",   "last cp34-win32 wheel - the ONLY renderer on XP"),
    "Pillow":       ("5.4.1",    "last cp34-win32 wheel"),
    "pdfminer.six": ("20201018", "last pure wheel declaring requires_python >=3.4"),
    "pip":          ("19.1.1",   "19.2 added !=3.4.* to requires_python"),
    "setuptools":   ("43.0.0",   "44.x dropped 3.4"),
    "wheel":        ("0.33.6",   "later builds drop 3.4"),
}
XP_IMPOSSIBLE = {
    "pypdf":      "requires Python >=3.6 (current >=3.10); never existed for 3.4",
    "pypdfium2":  "no cp34 wheel, and the bundled pdfium needs Vista+ APIs",
    "pdfplumber": "requires Python >=3.8",
    "pdf2image":  "installable but useless: poppler has no XP build",
}


def is_xp_era():
    """True when this interpreter is old enough that XP ceilings apply."""
    return sys.version_info[:2] <= XP_MAX_PY


def windows_version():
    """(major, minor) of the running Windows, or None off Windows.

    sys.getwindowsversion() exists only on Windows. XP reports (5, 1) for
    client / (5, 2) for XP x64 and Server 2003; Vista is (6, 0).
    """
    f = getattr(sys, "getwindowsversion", None)
    if f is None:
        return None
    try:
        v = f()
        return (v[0], v[1])
    except Exception:
        return None


def is_windows_xp():
    v = windows_version()
    return v is not None and v <= (5, 2)



def have(mod):
    """Is this module importable? Works on Python 2.7 as well as 3.x.

    importlib.util.find_spec is 3.4+; importlib.find_loader is 2.7/3.x but was
    removed in 3.12; the last resort is a real import, which always works.
    """
    try:
        if _ilu is not None:
            return _ilu.find_spec(mod) is not None
    except (ImportError, ValueError, AttributeError):
        pass
    try:
        import importlib
        loader = getattr(importlib, "find_loader", None)
        if loader is not None:
            return loader(mod) is not None
    except (ImportError, AttributeError):
        pass
    try:
        __import__(mod)
        return True
    except Exception:
        return False


# import name -> PyPI distribution name, where they differ
DIST_NAME = {"fitz": "PyMuPDF", "PIL": "pillow", "pdf2image": "pdf2image"}


def version(mod):
    """Best-effort version string for an installed module, else None.

    Tries importlib.metadata first (authoritative, and works for packages like
    pypdfium2 whose `version` attribute is a submodule rather than a string),
    then falls back to module attributes.
    """
    if not have(mod):
        return None
    try:
        from importlib.metadata import version as _md_version, PackageNotFoundError
        for dist in (DIST_NAME.get(mod, mod), mod):
            try:
                return _md_version(dist)
            except PackageNotFoundError:
                continue
    except ImportError:
        pass  # Python < 3.8
    try:
        import importlib
        import warnings
        with warnings.catch_warnings():
            # importing the deprecated `fitz` shim emits a FutureWarning on
            # PyMuPDF 2.x; suppress it so the probe output stays clean.
            warnings.simplefilter("ignore")
            m = importlib.import_module(mod)
    except Exception as exc:  # native lib missing, broken install, ...
        return "import-failed: %s" % exc
    for attr in ("__version__", "Version", "VERSION", "V"):
        v = getattr(m, attr, None)
        if isinstance(v, str) and v:
            return v
        if isinstance(v, (tuple, list)) and v:
            return ".".join(str(x) for x in v)
    return "installed"


def which(name):
    """Cross-platform `which`, stdlib only."""
    exts = [""]
    if os.name == "nt":
        exts = os.environ.get("PATHEXT", ".EXE;.BAT;.CMD;.COM").split(os.pathsep)
    for d in os.environ.get("PATH", "").split(os.pathsep):
        if not d:
            continue
        for e in exts:
            p = os.path.join(d, name + e)
            if os.path.isfile(p) and os.access(p, os.X_OK):
                return p
    return None


def which_python_on_path():
    """True when a bare `python` is resolvable on PATH. On Windows XP/Vista the
    py launcher does not exist, so the advice has to differ per machine rather
    than per OS version."""
    return which("python") is not None


def plat_key():
    """Always "win": this skill is Windows-only. The function is kept so the
    report structure and the BACKENDS hint lookup stay unchanged."""
    return "win"


# On Windows XP only PyMuPDF 1.16.6 can ever work, so the hints must not point
# at pypdfium2 - the single most common piece of bad advice for that platform.
XP_RENDER_HINT = {
    "pypdfium2": "NOT AVAILABLE on Windows XP / Python 3.4 (no cp34 wheel, and "
                 "bundled pdfium needs Vista+ APIs)",
    "fitz":      "offline wheel: PyMuPDF==1.16.6 (cp34-win32) - the ONLY "
                 "renderer that works on XP",
    "pdf2image": "NOT VIABLE on XP: no poppler build exists for it",
}


def render_backends():
    """Return [(name, available, install_hint)] in preference order."""
    k = plat_key()
    xp = is_windows_xp() or is_xp_era()
    out = []
    for name, hints in BACKENDS:
        if name == "fitz":
            # PyMuPDF 2.x ships both `pymupdf` and a deprecated `fitz` shim;
            # PyMuPDF <= 1.x (XP's 1.16.6) ships only `fitz`.
            ok = have("pymupdf") or have("fitz")
        else:
            ok = have(name)
        if name == "pdf2image":
            # pdf2image without the poppler binaries still fails at runtime.
            ok = ok and (which("pdftoppm") is not None)
        hint = XP_RENDER_HINT[name] if xp else hints[k]
        out.append((name, ok, hint))
    if xp:
        # PyMuPDF is the only real option there; surface it first.
        out.sort(key=lambda t: 0 if t[0] == "fitz" else 1)
    return out


def report():
    k = plat_key()
    # On Windows the interpreter is `python` (or `py -3`); `python3` does not
    # exist there except as a Microsoft Store stub that opens the Store.
    interp_hint = "py -3" if not which_python_on_path() else "python"
    data = {
        "platform": {
            "system": platform.system(),
            "release": platform.release(),
            "machine": platform.machine(),
            "family": k,
            "python": sys.version.split()[0],
            "executable": sys.executable,
            "interpreter_name_to_use": interp_hint,
            "is_venv": sys.prefix != getattr(sys, "base_prefix", sys.prefix),
            "console_encoding": getattr(sys.stdout, "encoding", None),
        },
        "python_libs": {m: (version(m) if have(m) else None) for m in PY_LIBS},
        "system_binaries": {b: which(b) for b in SYSTEM_BINARIES},
        "render_backends": [
            {"backend": n, "available": a, "install": h}
            for n, a, h in render_backends()
        ],
        "parsing_backends": [
            {"backend": "pdfplumber", "available": have("pdfplumber"),
             "note": "best tables/layout; also pulls in pypdfium2"},
            {"backend": "pypdf", "available": have("pypdf") or have("PyPDF2"),
             "note": "baseline text extraction; no rendering"},
        ],
        "reportlab_available": have("reportlab"),
    }
    wv = windows_version()
    data["windows_version"] = list(wv) if wv else None
    data["is_windows_xp"] = is_windows_xp()
    data["python_is_xp_era"] = is_xp_era()

    first = next((b for b in data["render_backends"] if b["available"]), None)
    data["recommended_render_backend"] = first["backend"] if first else None
    data["can_render"] = first is not None
    data["can_generate"] = data["reportlab_available"]
    data["next_actions"] = []
    if not first:
        data["next_actions"].append(
            "No PDF renderer installed. Run: %s" % data["render_backends"][0]["install"])
        data["_no_renderer"] = True
    if not data["reportlab_available"]:
        data["next_actions"].append(
            "reportlab missing. Run: %s -m pip install reportlab"
            % (interp_hint if interp_hint != "python" else "python"))
    if not have("pdfplumber"):
        data["next_actions"].append(
            "pdfplumber missing (optional, better tables). See references/install.md")

    # --- Windows XP specifics -------------------------------------------
    xp = is_windows_xp() or is_xp_era()
    data["xp_route"] = None
    if xp:
        pins = dict((k, v[0]) for k, v in XP_VERSIONS.items())
        data["xp_route"] = {
            "detected_reason": ("Windows reports %s" % (wv,)) if is_windows_xp()
                               else ("Python %d.%d (XP ceiling is 3.4)"
                                     % sys.version_info[:2]),
            "max_python": "3.4.4",
            "pinned_versions": pins,
            "impossible": XP_IMPOSSIBLE,
            "renderer": "PyMuPDF 1.16.6 (old API: fitz.Document/getPixmap/pageCount)",
            "text_extraction": "pdfminer.six 20201018 (PyPDF2 1.x cannot decode CJK)",
            "install": "offline wheels only - see references/xp-windows.md",
        }
        # Drop every modern-install suggestion: on XP none of them are possible,
        # and leaving them in contradicts the XP route below.
        data["next_actions"] = [a for a in data["next_actions"]
                                if "pdfplumber" not in a
                                and "pypdfium2" not in a
                                and "reportlab missing" not in a]
        if not have("reportlab"):
            data["next_actions"].append(
                "reportlab missing. On XP install the pinned build from an "
                "offline wheel: reportlab==3.5.23 (cp34-win32)")
        xp_actions = [
            "Windows XP / Python 3.4 detected. Treat PyPI as unreachable from "
            "XP (stock SChannel tops out at TLS 1.0; PyPI needs TLS 1.2 since "
            "2018; KB3140245 only helps POSReady 2009 and still fails cert "
            "validation) - install from offline wheels downloaded on a modern "
            "machine. Read references/xp-windows.md",
        ]
        if have("pypdf"):
            xp_actions.append(
                "`pypdf` is present but cannot be installed on Python 3.4 - "
                "expect PyPDF2 1.28.6 on the XP box; pdf_compat.py handles both")
        if not have("fitz"):
            xp_actions.append(
                "No renderer installed. On XP the ONLY option is PyMuPDF "
                "1.16.6 (cp34-win32 wheel); pypdfium2 will never work there.")
            # suppress the generic "install pypdfium2" hint, which is wrong here
            data["next_actions"] = [
                a for a in data["next_actions"]
                if not a.startswith("No PDF renderer installed")]
        if not have("pdfminer"):
            xp_actions.append(
                "pdfminer.six missing. PyPDF2 1.x returns control characters "
                "instead of CJK glyphs - install pdfminer.six==20201018 or "
                "Chinese/Japanese/Korean text extraction is unusable.")
        # XP guidance first: it overrides everything else.
        merged, seen = [], set()
        for a in xp_actions + data["next_actions"]:
            if a not in seen:
                seen.add(a)
                merged.append(a)
        data["next_actions"] = merged
    return data


def main(argv):
    want_json = "--json" in argv
    d = report()
    if want_json:
        print(json.dumps(d, indent=2, ensure_ascii=False))
    else:
        p = d["platform"]
        print("=== PDF environment probe ===")
        print("OS      : %s %s (%s) -> family '%s'"
              % (p["system"], p["release"], p["machine"], p["family"]))
        print("Python  : %s  [%s]" % (p["python"], p["executable"]))
        print("Call as : %s   (venv=%s, console encoding=%s)"
              % (p["interpreter_name_to_use"], p["is_venv"], p["console_encoding"]))
        print("\n-- Python libs --")
        for m, v in d["python_libs"].items():
            print("  %-12s %s" % (m, v or "MISSING"))
        print("\n-- System binaries --")
        for b, path in d["system_binaries"].items():
            print("  %-10s %s" % (b, path or "not on PATH"))
        print("\n-- Render backends (in preference order) --")
        for b in d["render_backends"]:
            mark = "OK" if b["available"] else "missing"
            print("  %-12s %-8s %s" % (b["backend"], mark,
                                        "" if b["available"] else b["install"]))
        if d["xp_route"]:
            x = d["xp_route"]
            print("\n-- Windows XP / Python 3.4 route (%s) --" % x["detected_reason"])
            print("  Python ceiling : %s" % x["max_python"])
            print("  Renderer       : %s" % x["renderer"])
            print("  Text extraction: %s" % x["text_extraction"])
            print("  Pinned versions:")
            for k, v in sorted(x["pinned_versions"].items()):
                print("    %-14s %s" % (k, v))
            print("  NOT installable on XP:")
            for k, why in sorted(x["impossible"].items()):
                print("    %-12s %s" % (k, why))
        print("\nCan render pages to PNG : %s (%s)"
              % (d["can_render"], d["recommended_render_backend"] or "none"))
        print("Can generate PDFs       : %s" % d["can_generate"])
        for a in d["next_actions"]:
            print("ACTION: " + a)
        if not d["next_actions"]:
            print("ACTION: none - environment is complete.")
    return 0 if d["can_render"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
