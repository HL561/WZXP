# Cross-platform variants (only for a target skill that must also run on POSIX)

This skill is Windows-only: the machine it runs on is Windows, XP through 11. But the
skill you are *writing* may have to run on macOS and Linux too. In that case keep the
body's Windows commands in ```bat blocks and move the POSIX counterparts here, or -
better - push the logic into Python and leave one neutral invocation in the body.

## Invocation

| Platform | Interpreter |
|---|---|
| Windows XP / 2003 | `python` (3.4.4 ceiling, often 2.7) |
| Windows Vista - 11 | `python` or `py -3` |
| macOS | `python3` (the system 2.7 binary is gone in current releases) |
| Linux | `python3` (Debian/Ubuntu 20.04+, RHEL/CentOS 8+ have **no** `python`) |

Never rely on the shebang or on a file's executable bit: both are commonly lost after
copy or unzip, so call `python3 x.py` / `sh x.sh` explicitly.

## Probe blocks

```bat
:: Windows
for %d in ("%CD%\skills" "%CD%\.wzxp\skills" "%CD%\..\.wzxp\skills" "%USERPROFILE%\.wzxp\skills") do @if exist "%~d" echo FOUND %~d
```

```sh
# macOS / Linux
for d in ./skills ../skills ./.wzxp/skills ~/.wzxp/skills ~/.codebuddy/skills ~/.claude/skills ~/.config/skills; do [ -d "$d" ] && echo "FOUND $d"; done
```

## Rules when a body must carry both families

1. Give every platform-specific command **twice**, each in a fence tagged with its
   language (```bat and ```sh), so the model picks according to the Step 0 probe.
2. Name the interpreter per platform in the text, and never hardcode
   `/opt/homebrew/bin/python3` or `C:\Python34\python.exe`.
3. Prefer pushing the logic into Python under `scripts/`: one implementation serves
   three platforms and there is only one description to maintain.
4. Do not build path separators by hand - `os.path.join` in scripts, placeholders in
   the body.
5. `.sh` needs LF and, when it must be executed directly, the executable bit; a ZIP
   usually drops both, so invoke it as `sh x.sh`.
6. A skill that gives only one shell family should declare `os:` in the frontmatter,
   or `check_skill.py` will warn that it looks platform-locked.

## Distribution

For a cross-platform ZIP keep the frontmatter intersection (`name` + `description`,
optionally `emoji`) and check that no file has a CRLF-in-`.sh` or LF-in-`.bat`
mismatch - `package_skill.py` normalises the line endings for you and forces `.bat`
back to CRLF.
