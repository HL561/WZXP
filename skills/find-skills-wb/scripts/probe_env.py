# -*- coding: utf-8 -*-
"""Step 0 probe for find-skills-wb: skill directories, OS, interpreter, installed skills.

One pass answers the four questions Step 0 needs, so the body does not have to
carry a cmд/PowerShell snippet for each of them:

  1. every skill directory that actually exists (session level first, then user level)
  2. the Windows version and build, and whether powershell.exe is present
  3. the Python interpreter running this script
  4. every installed skill (case-insensitive skill.md under each directory)

Standard library only. Python 2.7 / 3.4 compatible on purpose - the body of this
skill still works on an old XP box for Step 1, so the probe must not import
anything newer: no f-strings, no pathlib, no subprocess.run, no os.scandir.
"""
from __future__ import print_function

import io
import os
import sys

SKIP_PARTS = ('_legacy', '_backup', '.bak', 'node_modules', '.git', '__pycache__')


def _out(text):
    """print() that survives a legacy console code page (cp936 on zh-CN)."""
    try:
        print(text)
    except (UnicodeEncodeError, UnicodeError):
        enc = getattr(sys.stdout, 'encoding', None) or 'mbcs'
        try:
            sys.stdout.write((text + u"\n").encode(enc, 'replace').decode(enc, 'replace'))
        except Exception:
            sys.stdout.write(repr(text) + "\n")
    try:
        sys.stdout.flush()
    except Exception:
        pass


# How far up from the working directory to look. Measured need: the harness that
# exposed this bug sat at <root>\\WORK\\skills-test-2026..., i.e. two levels below
# the skills root, and a one-level walk found nothing on a machine with five
# installed skills. Sessions nest arbitrarily deep, so the depth is a parameter,
# not an assumption. 5 covers <root>\\a\\b\\c\\WORK without walking to C:\\.
MAX_UP = 5

REL_SUBDIRS = (
    ('skills',),
    ('.wzxp', 'skills'),
    ('.workbuddy', 'skills'),
    ('.claude', 'skills'),
)


def _ancestors(start, max_up=MAX_UP):
    """[start, parent, grandparent, ...] up to max_up levels, deepest first."""
    out, cur = [], os.path.abspath(start)
    for _ in range(max_up + 1):
        out.append(cur)
        nxt = os.path.dirname(cur.rstrip('\\/'))
        if not nxt or nxt == cur:
            break
        cur = nxt
    return out


def skill_dirs():
    """Candidate skill roots, deepest first (session level before user level)."""
    home = os.environ.get('USERPROFILE') or os.path.expanduser('~')
    cands = []
    # walk up from the working directory: the nearest match wins, so a project
    # that ships its own skills/ is preferred over the user-level one
    for base in _ancestors(os.getcwd()):
        for rel in REL_SUBDIRS:
            cands.append(os.path.join(base, *rel))
    for rel in REL_SUBDIRS:
        cands.append(os.path.join(home, *rel))
    seen, out = set(), []
    for c in cands:
        k = os.path.normcase(os.path.abspath(c))
        if k in seen or not os.path.isdir(c):
            continue
        seen.add(k)
        out.append(os.path.abspath(c))
    return out


def windows_info():
    """Windows name, build and PowerShell presence - without trusting CurrentBuild.

    On XP/Vista/Win7 the registry value `CurrentBuild` is the placeholder
    "1.511.1 () (Obsolete data - do not use)"; `CurrentBuildNumber` is the real
    one. `ver` shows 10.0 for both Win10 and Win11, so the build number is what
    splits them (>= 22000 is Win11).
    """
    name, build = u'unknown', None
    try:
        v = sys.getwindowsversion()
        major, minor, bnum = v[0], v[1], v[2]
        build = bnum
        names = {(5, 0): 'Windows 2000', (5, 1): 'Windows XP', (5, 2): 'Windows 2003',
                 (6, 0): 'Windows Vista', (6, 1): 'Windows 7', (6, 2): 'Windows 8',
                 (6, 3): 'Windows 8.1'}
        if (major, minor) in names:
            name = names[(major, minor)]
        elif (major, minor) == (10, 0):
            name = u'Windows 11' if (build or 0) >= 22000 else u'Windows 10'
        else:
            name = u'Windows (nt %d.%d)' % (major, minor)
    except Exception:
        pass
    try:
        try:
            import winreg
        except ImportError:
            import _winreg as winreg
        key = winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE,
                             r'SOFTWARE\Microsoft\Windows NT\CurrentVersion')
        try:
            rb = winreg.QueryValueEx(key, 'CurrentBuildNumber')[0]
            if rb:
                build = int(str(rb).split('.')[0])
        finally:
            key.Close()
        if build and build >= 22000:
            name = u'Windows 11'
        elif build and build >= 10200:
            name = u'Windows 10'
    except Exception:
        pass
    return name, build


def powershell_path():
    """powershell.exe in its standard home; XP has no PowerShell by default."""
    root = os.environ.get('SystemRoot') or r'C:\WINDOWS'
    for rel in (('System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe'),
                ('SysWOW64', 'WindowsPowerShell', 'v1.0', 'powershell.exe')):
        p = os.path.join(root, *rel)
        if os.path.isfile(p):
            return p
    return None


def is_skipped(path):
    low = path.lower()
    for s in SKIP_PARTS:
        if s in low:
            return True
    return False


def installed_skills(roots):
    """[(root, skill_name, skill_md_path)] for every installed skill.

    The file name is inconsistently cased across the ecosystem (skill.md,
    SKILL.md, Skill.md), so the comparison must be case-insensitive or half the
    installations go unnoticed.
    """
    found = []
    for root in roots:
        for dirpath, dirnames, filenames in os.walk(root):
            if is_skipped(os.path.join(dirpath, 'x')):
                dirnames[:] = []
                continue
            dirnames[:] = [d for d in dirnames if d.lower() not in
                           ('node_modules', '.git', '__pycache__')]
            for fn in filenames:
                if fn.lower() == 'skill.md':
                    found.append((root, os.path.basename(dirpath),
                                  os.path.join(dirpath, fn)))
                    break
    return found


def main(argv):
    roots = skill_dirs()
    _out(u'== Skill directories ==')
    if not roots:
        _out(u'  (none found - the session level <cwd>\\skills and the user level')
        _out(u'   %USERPROFILE%\\.wzxp\\skills do not exist; ask the user where')
        _out(u'   skills live before telling them one was installed)')
    for i, r in enumerate(roots):
        _out(u'  [%d] %s' % (i + 1, r))

    name, build = windows_info()
    _out(u'')
    _out(u'== System ==')
    _out(u'  Windows  : %s  (build %s)' % (name, build))

    ps = powershell_path()
    _out(u'  PowerShell: %s' % (ps or u'not present (XP ships none - use cmd/cscript)'))
    _out(u'  Python   : %s  [%s]' % (sys.version.split()[0], sys.executable or u'?'))
    _out(u'  curl.exe : %s' % (u'present' if _which_curl() else
                               u'not on PATH (needs Win10 1803+; use python urllib)'))
    cp = console_codepage()
    _out(u'  Console  : code page %s' % (cp or u'?'))
    if cp and cp != 65001:
        _out(u'             skill bodies are UTF-8, so `findstr` will NOT find a')
        _out(u'             non-ASCII keyword here (it matches the console code page).')
        _out(u'             Use python and read the file as UTF-8 instead.')

    non_ascii = [k for k in (argv or []) if any(ord(c) > 127 for c in k)]
    if non_ascii:
        _out(u'')
        _out(u'  NOTE: the keyword(s) %s are non-ASCII - do not hand them to' % non_ascii)
        _out(u'        findstr in this console; scan with python (see Step 1).')

    skills = installed_skills(roots)
    _out(u'')
    _out(u'== Installed skills (%d) ==' % len(skills))
    if not skills:
        _out(u'  (none)')
    for root, sname, path in skills:
        _out(u'  %s\t%s\t%s' % (sname, root, path))
    _out(u'')
    _out(u'Next: confirm the names above against this turn\'s use_skill list -')
    _out(u'      on disk and callable are two different sets.')
    return 0


def console_codepage():
    """Active console output code page, or None when it cannot be read."""
    try:
        if os.name == 'nt':
            import ctypes
            return ctypes.windll.kernel32.GetConsoleOutputCP()
    except Exception:
        pass
    return None


def _which_curl():
    """Is curl.exe on PATH? Win10 1803+ only; older systems have none."""
    for d in (os.environ.get('PATH') or '').split(os.pathsep):
        if d and os.path.isfile(os.path.join(d, 'curl.exe')):
            return True
    return False


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))