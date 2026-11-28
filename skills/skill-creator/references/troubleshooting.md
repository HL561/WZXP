# Troubleshooting (Step 8 and the pitfalls worth repeating)

## Verification checklist after a change

1. the skill count on the client's skill page matches and the new skill is listed;
2. `use_skill(<name>)` returns the full text and the description it echoes is the
   **new** one;
3. the skill is enabled (not written into the config's disabled array, e.g. WZXP's
   `wzxp.json` → `skills.disabled`).

What takes effect when:

| What you changed | When it takes effect |
|---|---|
| body (after the `---`) | most clients read it from disk live - saving is enough, re-check with `use_skill` in the same turn |
| frontmatter (`name` / `description` / ...) | scanned and cached at process start - restart the client |
| a newly created skill directory | same as above |

Measured on WZXP 0.49: after changing `description`, the system prompt for that turn
and the description echoed by `use_skill` still showed the old value, while the body
returned by the same call was already new. Use the echoed description line to tell
whether the cache refreshed. Confirm the client is a single instance before restarting
(double-clicking WZXP again only brings the existing window forward and does not
rescan the skill directory).

## "Installed, but the skill does not work" decision tree

| Check | How |
|---|---|
| did it really restart | `tasklist \| findstr /i <process>` - see whether the PID changed |
| is the directory on the search path | a skill count of 0 is almost always this: move it where the client looks, or pass the directory at launch (WZXP: `--skills-dir=`). Remember a session directory is usually `<root>\WORK`, so the skills sit in `<root>\.wzxp\skills` |
| is `name` written | some clients reject the install outright when `name` is missing (WZXP: "it will not appear in the list even after installing") |
| is there a duplicate name | two directories declaring the same `name` → the winner is undefined; disambiguate |
| is the master switch off | when off, `use_skill` is not even in this turn's tool list |
| is it individually disabled | check the config's disabled array; "disable for this window" lasts only for that run - a permanent disable goes in the config |

Installing from the UI (WZXP: Settings → "Skills" → "Install from directory" /
"Install from ZIP"): the directory must contain the three-level structure, or the ZIP
must contain a `skill.md`; a name collision prompts "Skip / Overwrite" and overwrite
deletes the old directory first; suspicious ZIP paths (`..`, absolute paths) are
refused.

## Pitfall table

| Symptom | Cause | Fix |
|---|---|---|
| skill count is 0 | the skills directory is not on the search path | put it where the client looks, or pass it at launch |
| installed but not listed | frontmatter has no `name` | add `name:`, matching the directory name |
| `use_skill` says no such skill | the list is scanned at process start, or it is disabled | restart the client; check the disabled array |
| `use_skill` missing from the tool list | the skills master switch is off | turn it on in the settings |
| changed the description, display is still old | frontmatter is cached per process, only the body is live | restart; compare the description echoed by `use_skill` |
| Chinese turns into mojibake | not UTF-8 (cmd `>` redirect writes GBK) or a BOM is present | write with the file tool or `io.open(encoding="utf-8", newline="\n")` |
| a script crashes printing an emoji | console is GBK/CP437 | use the `safe_print` in `legacy-windows.md`; do not rely on `reconfigure` (3.7+) |
| `rem` in a `.bat` is executed as a command | line endings are LF | `.bat` must be CRLF |
| a script raises `SyntaxError` on XP/Win7 | f-string, `:=`, `async` or another 3.6+ construct | rewrite for 2.7/3.4; the audit in `check_skill.py` lists them |
| `AttributeError: 'module' object has no attribute 'run'` on XP | `subprocess.run` / `shutil.which` / `pathlib` | see the prohibition table in `legacy-windows.md` |
| `UnicodeDecodeError: 'ascii' codec can't decode byte 0xd7` | py2 `sys.argv` / `os.getcwd()` are bytes | decode with `sys.getfilesystemencoding()` at the entry point |
| a Chinese path makes the script fail *after* doing its work | printing a byte-string path mixed with a unicode format | keep every path unicode; see section 4 of `legacy-windows.md` |
| Python will not install on XP | CPython 3.4.5+ needs Vista+ | XP tops out at 3.4.4 and often only has 2.7 |
| Python is "missing" although it is installed | `python -V` on 2.7 writes to stderr, so `2>nul` hides it | probe with `python -c "import sys;print(sys.version)"` |
| the skill never triggers | `description` too short or no trigger phrases | add the user's likely verbatim words, in both languages |
| the skill triggers too often | `description` too broad | narrow the scenarios, state the "do not use" cases in the body |
| a declared dependency breaks the run | `requires` lists a command absent on the machine | change the implementation, or demote it to optional in the body |
| it breaks on another machine | hardcoded absolute paths, or only one shell syntax given | probe instead of assuming; give both variants or push into Python |
| directory name and `name` disagree | common when a marketplace package is renamed on install | align them, or delete the duplicate |
| `[Native] the body references scripts/x.py but the file does not exist` | a placeholder was never replaced | create the file or drop the reference |
| a parent script loses Chinese from a child's output | the child wrote GBK while the parent read UTF-8 | set `PYTHONIOENCODING=utf-8` for the child and decode defensively |

## Validating the checker itself

When you change `check_skill.py`, test it on **both** interpreters, from a directory
whose path contains Chinese characters (an easy way to catch the py2 bytes/unicode
class of bug), and against a deliberately bad script:

```bat
python scripts\check_skill.py <a skill with a subprocess.run in it>
py -2 scripts\check_skill.py <same dir>
```

Both runs must report the same findings. A run that prints
"no API newer than Python 3.4 found" for a script full of f-strings means the audit
is broken, not that the script is clean.
