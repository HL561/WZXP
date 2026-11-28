---
name: skill-creator
description: Windows-only meta-skill, XP SP3 to Windows 11: create, update, validate and package agent skills (技能) - probe the environment, write frontmatter/body, run check_skill.py / package_skill.py, keep scripts on Python 2.7 / 3.4+. Triggers 写个技能、新建 skill、改一下 X 技能、把这套流程存成技能、create a skill、write a skill.
emoji: 🛠️
os: windows
---

# Skill Creator (Windows: XP ~ Windows 11)

Write a **Windows-only** skill that loads correctly, works on another machine, and
still works on an old Windows: probe the environment → define the boundary → write
the frontmatter → write the body → add supporting resources → validate → package →
verify it took effect.

Every number in the compatibility tables below was measured on Windows XP SP3 with
Python 2.7.13 and 3.4.0, not recalled from documentation. Do not replace them with
"the docs say 3.x supports it": the old interpreters are what the user actually has.

## Environment assumptions (probe before you act)

| Item | How to determine |
|---|---|
| Windows version | `ver` for the major number (5.1 XP / 5.2 2003 / 6.0 Vista / 6.1 Win7 / 6.2 Win8 / 6.3 Win8.1 / 10.0 Win10 **and** Win11), then `reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion" /v CurrentBuildNumber` to split 10 from 11 (≥22000 = Win11). **Never read `CurrentBuild`**: on XP/Vista/Win7 it holds the placeholder `1.511.1 () (Obsolete data - do not use)`. |
| Shell | XP ships **no PowerShell**. Anything meant to run on XP stays in cmd, VBScript (`cscript`) or Python. The `shell` tool is `cmd.exe /c`: chain with `&`, redirect with `>`, pipe with `|`, and no bash `$()` or single quotes. |
| Python | `python -c "import sys;print(sys.version)"`. Do **not** use `python -V` to test: on 2.7 it writes to stderr, so `python -V 2>nul` prints nothing and the probe looks like "python missing". Probe order: `python` → `py -3` → `py -2` → the full path from `[SYSTEM ENVIRONMENT]`. |
| Python ceiling | XP ≤ **3.4.4** and usually only 2.7; Vista/Win7 ≤ **3.8.10**; Win8+ take the latest. A skill shipped to other people must run on 2.7 **and** 3.4+. |
| Available commands | Do not assume `timeout`, `robocopy`, `icacls`, `where`, `setx`, `mklink`, `choice`, `wmic` or `powershell` exist - none of them are on XP. Full table: `references/legacy-windows.md`. |
| Working directory | Relative paths resolve against the session working directory. Never hardcode an absolute path. |

## When to use / not use

**Use**: the user wants a new reusable capability; wants to codify commands or scripts they keep handwriting; wants a multi-step procedure with ordering or safety constraints; wants to modify, validate or package an existing skill.

**Do not use**: the user only asks "is there a skill that can do X" → search first (`find-skills-wb`); a one-off task → just do it, leave no skill behind; the user wants an MCP server → that is client configuration, not a skill.

## Three levels of progressive disclosure

| Level | Content | When it enters context | Budget |
|---|---|---|---|
| L1 metadata | `name` + `description` | resident in the system prompt every turn | as short as possible, must hold the trigger phrases |
| L2 body | `SKILL.md` after the `---` | read in full on every `use_skill(name)` | under 20000 characters |
| L3 resources | `scripts/` `references/` `assets/` | on demand; scripts run **without being read** | effectively unlimited |

Put each piece of information in exactly one place. Details, field tables and long
examples belong in L3; the body keeps only "read `references/xxx.md` before you start".

## Pipeline (eight steps)

### Step 0 — Probe the environment (once per session)

`①` version and shell: see the table above. `②` skill root:

```bat
:: nearest match wins; the ..\ variants matter because a session usually lives in <root>\WORK
for %d in ("%CD%\skills" "%CD%\.wzxp\skills" "%CD%\..\skills" "%CD%\..\.wzxp\skills" "%CD%\..\..\.wzxp\skills" "%USERPROFILE%\.wzxp\skills" "%USERPROFILE%\.codebuddy\skills" "%USERPROFILE%\.claude\skills") do @if exist "%~d" echo FOUND %~d
```

`③` Python: as above; record the working command and the full path. `④` existing
skills, so the name does not collide:

```bat
dir /b /ad <SKILLS_DIR>
```

Skip `_legacy_*`, `*.bak`, `node_modules`, `.git` when scanning - duplicates make the
same skill match twice. `scripts/init_skill.py` without `--path` runs the same probe
itself and prints the root it chose.

### Step 1 — Clarify the requirements with concrete examples

Skip when the usage is already obvious. Establish: which operations must it support;
what the user will literally say to trigger it; which similar requests must **not**
route here. Ask the two or three most critical questions first, then follow up. The
answers decide `description`, which is the only thing the model always sees - a vague
description is the same as no skill at all.

### Step 2 — Plan the reusable resources

Walk each Step 1 example asking "what would I have to write from scratch again?":

| Characteristic | What to add |
|---|---|
| the same code rewritten every time (rotate a PDF, convert a format) | `scripts/xxx.py` - deterministic, runs without being read |
| the same rule set rediscovered every time (schemas, API fields, conventions) | `references/xxx.md` - long doc, loaded on demand |
| the output must embed fixed material (templates, fonts, icons, skeletons) | `assets/xxx` - never enters context |

`scripts` is what you **run**, `references` is what you **read**, `assets` is what you
**use**. Delete the directories you do not use rather than leaving empty shells.

### Step 3 — Initialise the skeleton

Skip when modifying an existing skill. Generate it with the script - it produces the
correct frontmatter, UTF-8 without BOM, LF endings and the example resources:

```bat
python scripts\init_skill.py <skill-name> --path <SKILLS_DIR> [--full]
```

Use the probed interpreter's full path when `python` is not on `PATH`. Always invoke
via an explicit interpreter (`python scripts\x.py`) - never rely on a shebang or on a
file association, both are commonly broken after copy/unzip.

### Step 4 — Write the frontmatter

Required: `name` (hyphen-case, ≤40 characters, **exactly** the directory name) and
`description` (what it does + when to use it + trigger phrases, Chinese **and** English).
Field-by-field rules, the keys WZXP parses versus the keys other clients accept, and
their caching behaviour: `references/frontmatter.md`.

### Step 5 — Write the body

The body is an operations manual for **another model instance**, not a product
introduction. Use the imperative ("to accomplish X, run Y"), and write only what the
model does not already know: ordering, domain details, interface conventions, and the
pitfalls you actually hit.

Pick one primary structure: **procedural** (overview → numbered pipeline → steps),
**task-oriented** (overview → quick start → Task A/B), **normative** (guidelines →
specification → usage), or **capability-oriented**. Write branch points as an explicit
conditional flow ("creating new content? → creation flow; changing existing? → editing
flow").

Compatibility rules for anything you ship, all mandatory:

1. **No POSIX shell, no macOS/Linux branches** - a Windows-only skill gives ```bat
   blocks only. If the target skill must also run on POSIX, read
   `references/cross-platform.md` and keep those variants there, not in the body.
2. **Scripts must run on Python 2.7 and 3.4+**: no f-strings, no `pathlib`, no
   `subprocess.run`, no `shutil.which`, no `open(encoding=)` unguarded, no
   `except FileNotFoundError`. Full prohibition table, the `safe_print` /
   `io.open` patterns to copy, and the XP command differences:
   `references/legacy-windows.md`.
3. **No hardcoded absolute paths**, no hardcoded interpreter/font/Office paths. Use
   `os.path.join` in scripts and `<SKILLS_DIR>`-style placeholders in the body.
4. `.bat`/`.cmd` must be **CRLF** (cmd otherwise executes `rem` as a command and breaks
   line continuation); `.md`/`.py`/`.sh` must be LF and UTF-8 without BOM.

### Step 6 — Validate

```bat
python scripts\check_skill.py <skill-dir>
python scripts\check_skill.py <skill-dir> --strict
```

13 checks: file name, BOM, line endings, frontmatter closure, `name` validity and
directory agreement, sibling name collision, `description` length and stray angle
brackets, unparsed keys, `emoji`, whether `requires` really exists, whether referenced
attachments exist, hardcoded absolute paths, platform lock-in (a Windows-only skill
carrying POSIX content), and a **legacy audit** over the bundled `.py` files. It also
blocks unfinished template markers.

Exit codes: `0` pass, `1` ERROR present, `2` usage/file error. `--strict` turns WARN
into failure - use it as the gate before packaging.

The legacy audit walks the AST rather than matching regexes, and it was measured to
report byte-identical findings on 2.7.13 and 3.4.0. If it prints "no API newer than
Python 3.4 found", the scripts really are clean - it is not the old silent skip that a
missing `ast.unparse` used to cause.

**Run every command before writing it into a skill** and paste the real output into
"Example output". That fragment is the most valuable part of a skill.

### Step 7 — Package for distribution (optional)

```bat
python scripts\package_skill.py <skill-dir> [<output-dir>]
```

Validation runs first and nothing is packaged while an ERROR stands. Packaging
normalises to forward-slash paths, LF endings and no BOM (`.bat` forced back to CRLF)
and skips `__pycache__`, `.DS_Store`, `Thumbs.db`, `*.pyc`, `_legacy_*`. The ZIP's top
level is the skill directory itself, so installation takes either a directory or a ZIP.

### Step 8 — Make it take effect and verify

The body and the frontmatter take effect at **different** times: the body is usually
read from disk live, while `name`/`description` are scanned and cached at process
start, so a frontmatter change needs a client restart. Verification checklist, restart
troubleshooting and the "installed but not listed" decision tree:
`references/troubleshooting.md`.

## Modifying an existing skill

1. Read the whole file first and change only what you must - preserve the original
   author's pitfall notes.
2. Back up first: `copy SKILL.md _legacy_SKILL.md`. Underscore-prefixed files are not
   loaded; only `SKILL.md` in the directory is read.
3. Re-run Step 6 and Step 8 afterwards.
4. For skills installed from a marketplace (the directory holds `_skillhub_meta.json`
   or `_knot_meta.json`), write `"userModified": true` into that JSON after editing, or
   auto-update will silently overwrite your work. Only after the file is definitely
   saved, and never for a skill you created yourself.

## Iterating

A skill is not finished in one pass. Use it on real tasks two or three times → note
where it stalls or an instruction is ambiguous → fix the body or extend `references/`
→ run again. User feedback is most accurate right after they used it.

## Resources bundled with this skill

```
skill-creator/
├── SKILL.md                          <- this file (L2)
├── scripts/
│   ├── init_skill.py                 <- skeleton generator (Step 3)
│   ├── check_skill.py                <- 13 checks, --strict (Step 6)
│   └── package_skill.py              <- validate + build the ZIP (Step 7)
└── references/
    ├── frontmatter.md                <- field rules, per-client keys (Step 4)
    ├── legacy-windows.md             <- py2.7/3.4 + cmd XP differences (Step 5)
    ├── cross-platform.md             <- POSIX variants for target skills
    └── troubleshooting.md            <- symptom → cause → fix, Step 8 checks
```

The three scripts are standard library only. They were tested on XP SP3 with Python
2.7.13 and 3.4.0, including with Chinese characters in the path; nothing in them needs
an API newer than 3.4, so they run unchanged on current Python.
