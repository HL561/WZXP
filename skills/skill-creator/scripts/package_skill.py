#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Package a skill directory into a distributable ZIP (cross-platform + cross-Python-version).

Compatible range: Python 2.7 / 3.4+, Windows XP SP3 -> Windows 11, macOS, Linux.
Standard library only, deliberately avoiding newer APIs such as pathlib / f-string / subprocess.run.

Usage:
    python package_skill.py <skill-dir> [output-dir]

Behaviour:
  1. it first calls check_skill.py from the same directory to validate; nothing is packaged if there are ERRORs;
  2. packaging normalises to forward-slash paths, LF line endings and no BOM, with the skill directory itself as the ZIP top level;
  3. junk files are skipped automatically: __pycache__ / .DS_Store / Thumbs.db / *.pyc / .git /
     underscore-prefixed backup files (_legacy_* / *.bak).

Writes <name>.zip.
"""
from __future__ import print_function

import io
import os
import subprocess
import sys
import zipfile

PY2 = sys.version_info[0] == 2

# The code page Windows hands sys.argv over in (py2 only): GBK on a Chinese XP/Win7,
# and decoding with "ascii" is what used to crash on any folder with Chinese in it.
try:
    FSE = sys.getfilesystemencoding() or "mbcs"
except Exception:
    FSE = "mbcs"


def argv_unicode():
    """Decode sys.argv (bytes on Python 2) once, at the entry point."""
    if not PY2:
        return sys.argv[1:]
    out = []
    for a in sys.argv[1:]:
        if isinstance(a, bytes) or isinstance(a, str):
            out.append(a.decode(FSE, "replace"))
        else:
            out.append(a)
    return out


def current_dir():
    """os.getcwd() is bytes on Python 2; os.getcwdu() does not exist on Python 3."""
    if PY2:
        try:
            return os.getcwdu()
        except AttributeError:
            pass
    return os.getcwd()


def as_unicode(p):
    if PY2 and isinstance(p, str):
        return p.decode(FSE, "replace")
    return p


def abspath(p):
    p = as_unicode(p)
    try:
        p = os.path.expanduser(p)
    except (UnicodeError, ValueError):
        pass
    if not os.path.isabs(p):
        p = os.path.join(current_dir(), p)
    return os.path.normpath(p)

SKIP_DIRS = set(["__pycache__", ".git", ".svn", "node_modules", ".idea", ".vscode"])
SKIP_FILES = set([".DS_Store", "Thumbs.db", "desktop.ini"])
SKIP_SUFFIX = set([".pyc", ".pyo", ".bak"])
TEXT_SUFFIX = set([".md", ".txt", ".py", ".sh", ".bat", ".json",
                   ".yaml", ".yml", ".csv", ".js", ".ps1"])


def u(s):
    if PY2 and isinstance(s, str):
        return s.decode("utf-8")
    return s


def safe_print(msg):
    """Print safely across Python versions and console code pages.

    Legacy Windows consoles are mostly GBK/CP437: printing unicode containing an emoji
    raises UnicodeEncodeError, while forcing UTF-8 garbles Chinese on a GBK console,
    and reconfigure only exists from 3.7 (absent on Python 2.7/3.4 under XP). So print
    in the console's own encoding and downgrade characters it cannot render.
    """
    text = msg if isinstance(msg, type(u(""))) else u(msg)
    enc = getattr(sys.stdout, "encoding", None)
    if not enc:
        # Python 2 leaves .encoding as None when stdout is a pipe, and it ignores
        # PYTHONIOENCODING for pipes too, so the old hard fallback to utf-8 turned
        # every Chinese path into mojibake in a cmd window. The ANSI code page is
        # what a legacy console actually renders.
        try:
            import locale
            enc = locale.getpreferredencoding() or "utf-8"
        except Exception:
            enc = "utf-8"
    if PY2:
        sys.stdout.write(text.encode(enc, "replace") + b"\n")
    else:
        try:
            sys.stdout.write(text + "\n")
        except UnicodeEncodeError:
            sys.stdout.write(text.encode(enc, "replace").decode(enc, "replace") + "\n")
    try:
        sys.stdout.flush()
    except Exception:
        pass


print = safe_print




def should_skip(rel_path):
    parts = rel_path.replace("\\", "/").split("/")
    if any(part in SKIP_DIRS for part in parts):
        return True
    name = parts[-1]
    if name in SKIP_FILES:
        return True
    ext = os.path.splitext(name)[1].lower()
    if ext in SKIP_SUFFIX:
        return True
    if name.startswith("_legacy") or name.startswith(".bak"):
        return True
    return False


def normalize_text(data, name):
    """Normalise text files to LF without a BOM; return binaries unchanged. .bat is the exception and is forced to CRLF."""
    ext = os.path.splitext(name)[1].lower()
    if ext not in TEXT_SUFFIX:
        return data
    try:
        t = data.decode("utf-8")
    except UnicodeDecodeError:
        return data
    if t.startswith(u("\ufeff")):
        t = t[1:]
    t = t.replace("\r\n", "\n").replace("\r", "\n")
    if ext == ".bat":                       # cmd needs CRLF, otherwise rem is run as a command and line continuation breaks
        t = t.replace("\n", "\r\n")
    return t.encode("utf-8")


def validate(skill_dir):
    """Run check_skill.py. Uses Popen rather than subprocess.run (the latter needs 3.5+)."""
    here = os.path.dirname(os.path.abspath(__file__))
    checker = os.path.join(here, "check_skill.py")
    if not os.path.isfile(checker):
        print(u("[WARN] check_skill.py not found; skipping validation"))
        return True
    print(u("[INFO] validating first ..."))
    # Force the child to output UTF-8: otherwise under a Windows pipe the child writes in the
    # console code page (GBK/CP437) while the parent reads UTF-8, garbling or losing Chinese.
    # PYTHONIOENCODING works on both py2.7 and 3.x.
    env = dict(os.environ)
    env["PYTHONIOENCODING"] = "utf-8"
    cmd = [sys.executable, checker, skill_dir]
    if PY2:
        # Python 2 subprocess takes bytes on Windows; a unicode argument list with
        # Chinese in it is not reliable, so re-encode with the filesystem code page.
        cmd = [x.encode(FSE, "replace") if not isinstance(x, bytes) else x for x in cmd]
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    out, err = proc.communicate()
    # The child is already forced to UTF-8, so decode as UTF-8 here and run each line through
    # safe_print (which adapts to the console code page, preventing an emoji line from raising
    # UnicodeEncodeError on a GBK console and being silently swallowed).
    for data in (out, err):
        if not data:
            continue
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            # the child (py2) wrote in the ANSI code page, not utf-8
            text = data.decode(FSE, "replace")
        for line in text.split("\n"):
            if line.strip():
                print(line)
    if proc.returncode != 0:
        print(u("[ERROR] validation failed (exit code %d); not packaging") % proc.returncode)
        return False
    return True


def makedirs(path):
    if not os.path.isdir(path):
        os.makedirs(path)


def main(argv):
    if not argv:
        print(u(__doc__))
        return 2
    skill_dir = abspath(argv[0])
    if not os.path.isdir(skill_dir):
        print(u("[ERROR] not a directory: %s") % skill_dir)
        return 2
    if not any(os.path.isfile(os.path.join(skill_dir, n)) for n in ("SKILL.md", "skill.md")):
        print(u("[ERROR] no SKILL.md in the directory: %s") % skill_dir)
        return 2

    out_dir = abspath(argv[1]) if len(argv) > 1 else current_dir()
    makedirs(out_dir)

    if not validate(skill_dir):
        return 1

    name = os.path.basename(skill_dir.rstrip("/\\"))
    zip_path = os.path.join(out_dir, "%s.zip" % name)
    parent = os.path.dirname(skill_dir)
    n_files = 0

    zf = zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED)
    try:
        for root, dirs, files in os.walk(skill_dir):
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
            for f in sorted(files):
                full = os.path.join(root, f)
                rel = os.path.relpath(full, parent)     # keep the top-level directory name inside the ZIP
                if should_skip(rel):
                    print(u("[SKIP] %s") % rel)
                    continue
                fh = open(full, "rb")
                try:
                    data = fh.read()
                finally:
                    fh.close()
                data = normalize_text(data, f)
                # ZipInfo uses forward slashes + fixed attributes so the result is reproducible across platforms
                zi = zipfile.ZipInfo(rel.replace(os.sep, "/"))
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.external_attr = 0o644 << 16
                zf.writestr(zi, data)
                n_files += 1
    finally:
        zf.close()

    print(u("-" * 62))
    print(u("[OK] packaged %d files -> %s") % (n_files, zip_path))
    print(u("     top-level directory in the ZIP: %s/ (install from either that directory or the whole ZIP)") % name)
    return 0


if __name__ == "__main__":
    sys.exit(main(argv_unicode()))
