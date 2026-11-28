#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Generate the skeleton of a new skill (cross-platform + cross-Python-version).

Compatible range: Python 2.7 / 3.4+, Windows XP SP3 -> Windows 11, macOS, Linux.
Standard library only, deliberately avoiding newer APIs (no pathlib / f-string / subprocess.run /
shutil.which / re.fullmatch / write_text(newline=)）。

Usage:
    python init_skill.py <skill-name> [--path <output dir>] [--full]

    --path   the directory to create the skill under (default: the auto-probed skill root)
    --full   also create references/ and assets/ (default: SKILL.md + scripts/ only)

Generates files as UTF-8 without BOM, with LF line endings.
"""
from __future__ import print_function

import io
import os
import re
import sys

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

# ---- compatibility layer: Python 2.7 lacks these ---------------------------
def u(s):
    """Turn a literal into unicode (under py2, Chinese in the source is a str)."""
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


def fullmatch(pattern, s):
    """re.fullmatch is 3.4+; py2.7 does not have it."""
    m = re.match(pattern + r"\Z", s)
    return m


def makedirs(path):
    """os.makedirs(exist_ok=) is 3.2+ but the pathlib variant is newer; hand-written is safest."""
    if not os.path.isdir(path):
        os.makedirs(path)


def write_lf(path, text):
    """UTF-8 without BOM + LF line endings. io.open's newline argument is supported on py2.7."""
    text = u(text)                       # py2: convert str to unicode; py3: return as is
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    f = io.open(path, "w", encoding="utf-8", newline="\n")
    try:
        f.write(text)
    finally:
        f.close()


# ---- templates -------------------------------------------------------------
SKILL_TEMPLATE = u("""---
name: {name}
description: [TODO required: what this skill does + what the user says to trigger it. Include BOTH Chinese trigger phrases and English keywords - this line is the only information the model can always see]
emoji: {emoji}
---

# {title}（{name}）

[TODO: state the positioning in one sentence, and say where the rules in this file come from (measured / official docs / version number),
so a later model does not apply stale experience from a different environment.]

## Environment assumptions (read these first)

**Probe before you act; do not assume.** This skill is not bound to any one machine.

| Item | How to determine |
|---|---|
| Platform and shell | see `[SYSTEM ENVIRONMENT]` in the system prompt; Windows = cmd/PowerShell, macOS/Linux = sh/bash/zsh |
| Windows version | the `ver` command; XP=5.1, Vista=6.0, Win7=6.1, Win8=6.2, Win8.1=6.3, Win10/11=10.0 |
| Python | XP runs 3.4.4 at most (2.7 is common); Win7/Vista top out at 3.8.10; Win8+ take the latest. Write scripts for dual 2.7/3.4+ compatibility |
| Working directory | relative paths are based on the session working directory; do not hardcode absolute paths |
| Known unavailable | [TODO: things measured absent on this machine - list them here so the model does not keep retrying] |

## When to use / not use

**Use**: [TODO trigger scenarios]

**Do not use**: [TODO similar scenarios that belong elsewhere - stating the boundary clearly cuts false triggers a lot]

## Flow

### Step 1 — [TODO what to do]

Give commands that can be copied directly. For a cross-platform skill give both the Windows and the POSIX variant:

```bat
:: Windows (cmd)
<TODO>
```

```sh
# macOS / Linux
<TODO>
```

### Step 2 — [TODO what to do]

<TODO>

## Common pitfalls

| Symptom | Cause | Fix |
|---|---|---|
| [TODO verbatim error] | [TODO root cause] | [TODO concrete remedy] |

## Example output

[TODO: a fragment of real output - never ship a command you have not verified]
""")

EXAMPLE_SCRIPT = u('''#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Helper script for {title} (an example - turn it into something real or delete it).

Standard library only, unless you are sure the target machine has the third-party package.
Written for dual Python 2.7 / 3.4+ compatibility: Python on legacy Windows (XP/Win7) is usually old.
"""
from __future__ import print_function

import sys

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")   # Python 3.7+
except Exception:
    pass


def main(argv):
    if not argv:
        print(__doc__)
        return 2
    # TODO: implement the logic. Build paths with os.path.join; do not hand-write separators.
    print("args: %s" % (argv,))
    return 0


if __name__ == "__main__":
    sys.exit(main(argv_unicode()))
''')

EXAMPLE_REFERENCE = u("""# {title} — reference document (an example - make it real or delete it)

Put long content here and leave only "read `references/xxx.md` before you start" in SKILL.md.
That keeps the skill body lean and loads detail on demand - level 3 of progressive disclosure.

Good fits: API field tables, format specifications, long examples, domain knowledge, troubleshooting guides.
""")

EXAMPLE_ASSET = u("""This is a placeholder file under assets/ (delete it and put real material here).

assets/ holds **artifact material** that never enters context: templates (.pptx/.docx/project skeletons),
images, icons, fonts, sample data. The difference from references/ is:
references are for the model to read, assets are for the output to use.
""")


def title_of(name):
    return " ".join(w.capitalize() for w in name.split("-"))


def valid_name(name):
    """hyphen-case, <=40 characters, no leading/trailing hyphen, no doubled hyphens."""
    if not fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", name):
        return u("not hyphen-case (only lowercase letters, digits and single hyphens are allowed)")
    if len(name) > 40:
        return u("longer than 40 characters")
    return None


def detect_skills_root():
    """Probe the skill root, nearest first.

    A session directory is usually <root>/WORK, while the skills live in
    <root>/.wzxp/skills - so every ancestor of the working directory is probed for
    both "skills" and ".wzxp/skills" before falling back to the home directory.
    Probing only "skills" and "../skills" made this fail on a real WZXP layout.
    """
    home = as_unicode(os.path.expanduser("~"))
    cands = []

    def add(p):
        p = as_unicode(p)
        if p and p not in cands:
            cands.append(p)

    base = current_dir()
    seen = 0
    while seen < 4:
        add(os.path.join(base, "skills"))
        add(os.path.join(base, ".wzxp", "skills"))
        add(os.path.join(base, ".codebuddy", "skills"))
        add(os.path.join(base, ".claude", "skills"))
        parent = os.path.dirname(base)
        if parent == base:
            break
        base = parent
        seen += 1
    for d in (".wzxp", ".codebuddy", ".claude", ".config", ""):
        add(os.path.join(home, d, "skills") if d else os.path.join(home, "skills"))
    found = [c for c in cands if os.path.isdir(c)]
    return (found[0] if found else None), cands


def read_head(path, n=800):
    try:
        f = io.open(path, "r", encoding="utf-8", errors="ignore")
        try:
            return f.read(n)
        finally:
            f.close()
    except (IOError, OSError):
        return u("")


def main(argv):
    args = [a for a in argv if not a.startswith("--")]
    if not args:
        print(u(__doc__))
        return 2
    name = args[0]
    bad = valid_name(name)
    if bad:
        print(u("[ERROR] invalid skill name %r: %s") % (name, bad))
        return 2

    full = "--full" in argv
    if "--path" in argv:
        i = argv.index("--path")
        if i + 1 >= len(argv):
            print(u("[ERROR] --path must be followed by a directory"))
            return 2
        root = abspath(argv[i + 1])
    else:
        root, cands = detect_skills_root()
        if root is None:
            print(u("[ERROR] no skill root could be probed; specify one with --path. Tried:"))
            for c in cands:
                print(u("   - %s") % c)
            return 2
        print(u("[INFO] skill root chosen automatically: %s (use --path to change it)") % root)

    skill_dir = os.path.join(root, name)
    if os.path.exists(skill_dir):
        print(u("[ERROR] directory already exists: %s") % skill_dir)
        return 1

    # sibling name check: another directory may already declare the same name
    try:
        siblings = sorted(os.listdir(root))
    except OSError:
        siblings = []
    for other in siblings:
        od = os.path.join(root, other)
        if not os.path.isdir(od) or od == skill_dir:
            continue
        f = None
        for cand in ("SKILL.md", "skill.md"):
            p = os.path.join(od, cand)
            if os.path.isfile(p):
                f = p
                break
        if not f:
            continue
        m = re.search(r"^name:\s*(.+)$", read_head(f), re.M)
        if m and m.group(1).strip().strip("\"'") == name:
            print(u("[WARN] the frontmatter of directory %r already uses name: %s - a duplicate makes the loader's choice undefined")
                  % (other, name))

    try:
        makedirs(os.path.join(skill_dir, "scripts"))
        if full:
            makedirs(os.path.join(skill_dir, "references"))
            makedirs(os.path.join(skill_dir, "assets"))
    except OSError as e:
        print(u("[ERROR] failed to create the directory: %s") % e)
        return 1

    def write(rel, text):
        p = os.path.join(skill_dir, *rel.split("/"))
        write_lf(p, text)
        print(u("[OK] %s") % os.path.relpath(p, root))

    emoji = os.environ.get("SKILL_EMOJI", "")
    write("SKILL.md", SKILL_TEMPLATE.format(name=name, title=title_of(name), emoji=emoji))
    write("scripts/example.py", EXAMPLE_SCRIPT.format(title=title_of(name)))
    if full:
        write("references/notes.md", EXAMPLE_REFERENCE.format(title=title_of(name)))
        write("assets/README.txt", EXAMPLE_ASSET)

    sp = os.path.join(skill_dir, "scripts", "example.py")
    try:                                # give the executable bit on POSIX; meaningless on Windows, so ignore failure
        os.chmod(sp, 0o755)
    except OSError:
        pass

    print(u("\nSkill skeleton created: %s") % skill_dir)
    print(u("Next steps:"))
    print(u("  1. Fill in the [TODO]s in SKILL.md, especially description (it decides whether the skill triggers)"))
    print(u("  2. Delete the example files and empty directories you do not need"))
    print(u("  3. Validate: python <skill-creator>/scripts/check_skill.py %s") % skill_dir)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
