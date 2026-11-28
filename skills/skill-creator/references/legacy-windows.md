# Legacy Windows reference (XP SP3 → Windows 11)

Read this before writing any `.py` or `.bat` that ships inside a skill. Everything
here was measured on Windows XP SP3 with Python 2.7.13 and 3.4.0, not recalled.

## 1. Python version ceilings

| System | Newest CPython that installs | What is usually there |
|---|---|---|
| XP / Server 2003 | **3.4.4** (3.4.5+ requires Vista+) | 2.7.x is more common; no `py` launcher |
| Vista / 7 / Server 2008 - 2008R2 | **3.8.10** (3.9+ requires Win8.1+) | `python`, `py -3` |
| 8 / 8.1 / 10 / 11 | current | `python`, `py -3` |

Consequence: a skill meant for other people must run on **2.7 and 3.4+**. Write the
dual-compatible subset, not "modern Python with a fallback".

## 2. Do not use (prohibition table)

| Do not use | Introduced | Use instead |
|---|---|---|
| f-string `f"{x}"` | 3.6 | `"%s" % x` or `"...".format(x)` |
| `pathlib` | 3.4 (third-party on py2) | `os.path.join` / `os.path.dirname` |
| `subprocess.run` / `capture_output=` | 3.5 / 3.7 | `subprocess.Popen(...).communicate()` |
| `shutil.which` | 3.3 | walk `PATH` + `PATHEXT` yourself |
| `re.fullmatch` | 3.4 | `re.match(pat + r"\Z", s)` |
| `Path.home()` / `Path.expanduser()` | 3.5 | `os.path.expanduser("~")` |
| `os.makedirs(..., exist_ok=True)` | 3.2 | `if not os.path.isdir(p): os.makedirs(p)` |
| `open(..., encoding="utf-8")` | py3 only | `io.open(..., encoding="utf-8", newline="\n")` |
| `ast.unparse` | **3.9** | build the dotted name from `ast.Attribute` / `ast.Name` yourself |
| `ast.keyword.lineno` | **3.9** | take the line from the owning `ast.Call` |
| `ast.Try` | 3.3 | on py2 it is `ast.TryExcept` / `ast.TryFinally` - `getattr` all three |
| `except FileNotFoundError` / `PermissionError` | 3.3 | `except OSError as e:` then test `e.errno` |
| `:=` walrus, variable annotations, `async/await` | 3.8 / 3.6 / 3.5 | the ordinary form |
| `sys.stdout.reconfigure(...)` | 3.7 | wrap in `try/except` and degrade |

## 3. Python 2 trap: `re` does not understand `\uXXXX` in a pattern string

Measured, py2.7:

```python
re.match(u"[\u4e00-\u9fff]+", u"中")     # -> None   (wrong)
re.match(u"[一-鿿]+", u"中")              # -> match  (correct)
re.match(u"[\w.\-\u4e00-\u9fff/]+", u"`") # -> match  (!! the escape degrades to the
                                          #     literal text u4e00-u9fff, so "0-u"
                                          #     becomes the range 0x30..0x75)
```

Python 2's `re` has no unicode-escape support: `\u` is read as a literal `u`. Always
write **real characters** in a pattern that needs CJK, never `\uXXXX`.

## 4. Python 2 trap: paths and `sys.argv` are bytes

```python
# crash on any folder with Chinese in it:
# UnicodeDecodeError: 'ascii' codec can't decode byte 0xd7 ...
os.path.join(u"C:\\some", some_str_from_argv)
```

Copy this shape at the entry point of every script:

```python
PY2 = sys.version_info[0] == 2
try:
    FSE = sys.getfilesystemencoding() or "mbcs"   # cp936 on a Chinese XP/Win7
except Exception:
    FSE = "mbcs"


def argv_unicode():
    if not PY2:
        return sys.argv[1:]
    return [a.decode(FSE, "replace") if isinstance(a, str) else a for a in sys.argv[1:]]


def current_dir():
    if PY2:
        try:
            return os.getcwdu()        # os.getcwd() is bytes on py2
        except AttributeError:
            pass
    return os.getcwd()
```

Also: `ast.parse(text)` where `text` is a **unicode** string carrying
`# -*- coding: utf-8 -*-` raises `encoding declaration in Unicode string` on py2.
Pass `text.encode("utf-8")` there.

## 5. Console output: never print an emoji straight

Legacy consoles are GBK/CP437, so `print(u"🛠")` raises `UnicodeEncodeError`, and
forcing UTF-8 output garbles Chinese in a cmd window. `sys.stdout.reconfigure` is 3.7+.
Also note py2 leaves `sys.stdout.encoding` as **None** when stdout is a pipe, and
ignores `PYTHONIOENCODING` there. Copy this `safe_print`:

```python
def safe_print(msg):
    text = msg if isinstance(msg, type(u(""))) else u(msg)
    enc = getattr(sys.stdout, "encoding", None)
    if not enc:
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
```

And write files like this, both versions:

```python
f = io.open(path, "w", encoding="utf-8", newline="\n")
try:
    f.write(text)
finally:
    f.close()
```

When a parent process captures a child's output, force the child to UTF-8 with
`PYTHONIOENCODING=utf-8` in its environment **and** decode defensively (try UTF-8,
fall back to the ANSI code page), because py2 ignores that variable for pipes.

## 6. cmd commands that do not exist on XP

| Command | First ships in | XP replacement |
|---|---|---|
| `timeout` | Vista | `ping -n <seconds+1> 127.0.0.1 >nul` |
| `robocopy` | Vista (XP only in the Resource Kit) | `xcopy /e /i /h /y` |
| `icacls` | Vista | `cacls` |
| `where` | 2003 / Vista | `for %p in (cmd) do @echo %~$PATH:p` |
| `setx` | Vista (XP only in the Resource Kit) | `set` (session only) or `reg add` |
| `mklink` | Vista | not possible; use a folder copy |
| `choice` | XP has it only in the Resource Kit | `set /p ans=` |
| `wmic` | XP Pro only, absent on Home | `systeminfo` / `reg query` |
| `powershell` | Win7 (2.0 on Vista, optional) | VBScript via `cscript` |

Present on XP and safe to use: `dir`, `copy`, `xcopy`, `del`, `ren`, `md`, `rd`,
`find`, `findstr`, `type`, `tasklist`, `taskkill`, `schtasks`, `reg`, `cscript`,
`systeminfo`, `ipconfig`, `net user`.

Probe before use instead of assuming:

```bat
if exist "%SystemRoot%\System32\timeout.exe" (timeout /t 5 >nul) else (ping -n 6 127.0.0.1 >nul)
```

## 7. Line endings and encoding

- `.bat` / `.cmd`: **CRLF**. With LF, cmd executes `rem` as a command and breaks `^`
  line continuation.
- `.md` / `.py` / `.sh`: LF, UTF-8 without BOM.
- Never produce a Chinese file through a cmd `>` redirect (GBK). Use the file-writing
  tool or `io.open(..., encoding="utf-8")`.
- `ver` reports `10.0` for **both** Win10 and Win11 - use `CurrentBuildNumber`.
  On XP/Vista/Win7 the `CurrentBuild` value is the placeholder
  `1.511.1 () (Obsolete data - do not use)`.
