---
name: file-server
description: Serve a local directory over HTTP (start a local file server). Windows only (XP SP3 through Windows 11). Runs a mandatory sensitive-file scan (keys, credentials, configs, databases) before startup and refuses to serve if anything is found. Pure Python standard library; needs nothing but tasklist/taskkill, which every Windows ships. Use when the user asks to start a file server, share a directory, browse a folder over HTTP, or says "start a file server", "share this directory", "http server", "起个文件服务", "共享这个目录", "用浏览器访问某目录".
os: windows
emoji: 🌐
---

# File Server (file-server)

Share a local directory over HTTP. **A sensitive-file scan runs before startup and cannot be skipped** — if sensitive files are found, the server does not start.

**Windows only, XP SP3 through Windows 11.** The scripts use nothing but the Python standard library and run on Python 2.7 / 3.4+ as well as current 3.x, so the oldest Windows still in the field can use them. The only external programs involved are `tasklist` and `taskkill`, which ship with every Windows since XP — no `pkill`, `ss`, `netstat`, `hostname`, PowerShell or .NET dependency.

## When to use

- "start a file server / file service / http server"
- "share this directory" / "let others download files from here in a browser"
- "access some folder at localhost:8000"

**Not suitable** when you need authentication, uploads, resumable transfers, or long-term exposure to the public internet. Use IIS / nginx / caddy or an authenticated solution for those — this skill serves plaintext HTTP with no auth.

The server is a small handler built into `serve.py` itself (started as a detached child via the internal `_worker` subcommand). It deliberately does **not** call `python -m http.server --directory`, because `--directory` only exists from Python 3.7 and the module is named `SimpleHTTPServer` on Python 2.7; `os.chdir()` into the target directory works on every supported version instead.

## Prerequisites

Only Python is required, and on Windows the interpreter is called **`python`** (use `py -3` when the launcher is installed). `python3` does not exist on Windows except as a Microsoft Store stub that opens the Store instead of running anything.

Supported interpreters: **Python 2.7, 3.4+ and every current 3.x.** Windows XP runs at most Python 3.4.4 (32-bit) and more often has 2.7, which is why the scripts deliberately avoid `subprocess.run` (3.5+), `capture_output` (3.7+), `pathlib`, `os.scandir` (3.5+), `ProcessLookupError` (3.3+), f-strings (3.6+) and `open(encoding=)`.

**Probe rather than assume**: try `python -V`, then `py -3 -V`, and use whichever answers. Never hardcode an interpreter path such as `C:\Python27\python.exe` or `F:\anaconda3\python.exe` — where Python lives differs on every machine.

Windows XP SP3 is the floor. XP has no PowerShell 2.0+ by default and its SChannel stops at TLS 1.0, so nothing that needs a TLS 1.2 download will work there; this skill needs no network access at all.

## Workflow

### Step 1 — Confirm the parameters

| Parameter | Default | Notes |
|---|---|---|
| Directory | current working directory | the directory to serve |
| Port | 8000 | pick another if taken (8001, 8080…); the script detects this automatically |
| Bind address | `0.0.0.0` | use `--bind 127.0.0.1` for local-only access |

**Defaults are only defaults**: when the user does not name a directory, use the current session working directory. If that directory is a large or sensitive location such as `C:\`, any drive root, `C:\Users\<username>`, `C:\Windows` or `C:\ProgramData`, **ask for confirmation first**.

### Step 2 — One command does it all (scan → start → print the URL)

The skill ships `scripts/serve.py`, which chains "scan, port check, background start, print address" into a single step:

```bat
python <SKILL_DIR>\scripts\serve.py start <directory> --port 8000
```

**Dependency between files**: `serve.py` and `scan_sensitive.py` must stay in the same directory (the script imports it via a nearby `sys.path` entry). That is the current layout — do not copy only one of them.

Example output:

```
STATUS: SAFE
Started (PID 15926)
  Shared directory: D:\demo
  Local address:    http://localhost:8123
  LAN address:      http://192.168.1.20:8123
  Stop with:        python serve.py stop --port 8123
```

**Exit codes (branch on these):**

| Code | Meaning | What to do |
|---|---|---|
| 0 | Started | give the address to the user, go to Step 4 |
| 1 | Sensitive files found, **startup refused** | see "When sensitive files are found" below |
| 2 | Argument/path error | check the path, do not skip it |
| 3 | Port in use | retry on another port (the script suggests one) |
| 4 | Startup failed | have the user read the log at `%TEMP%\wzxp-file-server.log` |

### Step 3 (optional) — Scan only, do not start

When the user just wants to know whether a directory is clean, or you want to double-check separately:

```bat
python <SKILL_DIR>\scripts\serve.py check <directory>
# or use the scanner directly; it supports JSON for programmatic use
python <SKILL_DIR>\scripts\scan_sensitive.py <directory> [--json] [--quiet]
```

Scanner exit codes: `0` safe, `1` blocking files found, `2` argument/path error. In text mode the last line is always `STATUS: SAFE` or `STATUS: UNSAFE`.

#### When sensitive files are found (exit code 1)

**Stop by default — do not start the server.** Show the user the full list of matches and offer three options:

1. Delete or move those files away;
2. Serve a different, clean directory;
3. Serve anyway, accepting the risk — in that case you **must spell out the risk** ("everything below will be directly downloadable by anyone who can reach this port") and only restart with `--force` after the user explicitly confirms.

`--force` is the only switch that bypasses the block. Use it only after explicit user consent — never just to save yourself a step.

### Step 4 — Tell the user how to use it

Always provide these four items:

1. **Local address**: `http://localhost:<port>`
2. **LAN address**: `http://<local IP>:<port>` — `serve.py` detects and prints this automatically; there is no need to run `ipconfig` by hand
3. **The directory being shared** (absolute path)
4. **How to stop it**: see the next section

## Stopping the service

No `pkill` and no PowerShell — it shells out to `taskkill`, which every Windows has:

```bat
python <SKILL_DIR>\scripts\serve.py stop --port 8000      :: stop one port
python <SKILL_DIR>\scripts\serve.py stop                  :: stop everything this skill started
python <SKILL_DIR>\scripts\serve.py status                :: list what is still running
```

Under the hood that is `taskkill /PID <pid> /T /F`, followed by a wait loop polling
`tasklist /FI "PID eq <pid>"` until the process has really gone, so a following `start`
cannot collide on the port. To clean up by hand: `tasklist | findstr /i python`,
then `taskkill /PID <pid> /T /F`.

## Windows notes

- Use `python` or `py -3`, **not** `python3` — the Microsoft Store `python3` is a stub alias that opens the Store instead of running your script.
- **Probe the interpreter before using it**: `python -V`, then `py -3 -V`. Do not write a fixed path like `C:\Python27\python.exe` or `F:\anaconda3\python.exe`; Python's install location differs on every machine, and on XP it is usually a 32-bit 3.4.4 or 2.7 under `C:\Python27` / `C:\Python34`.
- The first start may raise a **Windows Firewall consent** dialog — allow "Private networks". Add `--bind 127.0.0.1` to avoid the prompt entirely when only this machine needs access. XP/Vista show the same dialog through the older "Windows Security Alert" wording.
- Quote paths containing spaces or Chinese characters: `python serve.py start "D:\我的 资料"`.
- Never share `C:\`, any drive root, `C:\Users\<username>`, `C:\Windows` or `C:\ProgramData`. The script already skips system directories such as `Windows`, `WinSxS`, `$Recycle.Bin` and `System Volume Information`.
- Windows-specific sensitive files are covered by the scan: `*.reg` (registry exports), `ntuser.dat*`, `sam`/`system`/`security` (hives), `unattend.xml`, `web.config`, `appsettings.json`, `*.rdp`.
- Junction and symlink loops are not a problem: every directory is de-duplicated through `os.path.realpath` before descending, and `MAX_DEPTH` caps runaway trees.
- The state file and log live in `%TEMP%` (`wzxp-file-server-state.json`, `wzxp-file-server.log`), which resolves to `C:\Documents and Settings\<user>\Local Settings\Temp` on XP and `%LOCALAPPDATA%\Temp` from Vista on — both handled by `tempfile.gettempdir()`, so nothing is hardcoded.
- Long paths: Windows' MAX_PATH is 260 characters and `LongPathsEnabled` only exists from Win10 1607 (and is off by default). Serving a tree with very deep nesting may fail on those entries; keep the shared directory reasonably shallow.

## Notes

- **Every file in the directory (including subdirectories) is readable by anyone who can reach the port.** There is no authentication by default.
- Do not share home directories, system directories, or directories holding keys or business data.
- The scan matches on **file names**, which is not absolute security: renamed credentials and business data can slip through. The user should eyeball the directory contents themselves.
- Stop the service when you are done; do not leave it running.

## Appendix: scan coverage

**Must block (UNSAFE)**

- Environment files: `.env`, `.env.*`
- Private keys / keystores: `*.pem`, `*.key`, `*.p12`, `*.pfx`, `*.jks`, `*.keystore`, `id_rsa*`, `id_dsa*`, `id_ecdsa*`, `id_ed25519*`, `*.ppk`, `*.asc`, `*.gpg`, `*.kdbx`
- Credentials / tokens: `credentials*`, `secrets*`, `token*`, `.netrc`, `_netrc`, `.git-credentials`, `.npmrc`, `.pypirc`, `.dockercfg`, `.pgpass`, `*.htpasswd`
- Non-Windows artifacts worth blocking anyway (they appear in directories copied from other systems or synced by cloud clients): `*.keychain`, `*.keychain-db`, `.Trashes`
- Windows: `*.reg`, `ntuser.dat*`, `sam`, `system`, `security`
- System account files that may sit in a copied Linux/UNIX tree: `shadow`, `gshadow`, `master.passwd`
- Databases / dumps: `*.sqlite`, `*.sqlite3`, `*.db`, `*.mdb`, `*.accdb`, `*.sql`, `*.dump`
- Remote access / VPN: `*.ovpn`, `*.mobileconfig`, `*.rdp`
- Shell and REPL history: `.bash_history`, `.zsh_history`, `.python_history`, `.mysql_history`, `.psql_history` (PowerShell history lives under `%APPDATA%\Microsoft\Windows\PowerShell\`, outside a shared tree, but `.python_history` is common enough to matter)

**Worth reviewing (not blocked, reported only)**: `config.json`, `settings.json`, `web.config`, `appsettings.json`, `application.properties/yml`, `unattend.xml`, `*.csr`/`*.crt`/`*.cer`, `*.conf`/`*.cfg`/`*.ini`.

**Skipped automatically**: `.git`, `node_modules`, `__pycache__`, `venv`, `site-packages`, plus the Windows directories `Windows`, `WinSxS`, `$Recycle.Bin` and `System Volume Information`. Junctions and symlinks are loop-checked through `realpath` so recursion cannot run away; directories without read permission are listed for manual review.

**Large files**: anything over 50 MB is reported separately (it may eat bandwidth).

To change the rules, edit the `CRITICAL_PATTERNS` / `REVIEW_PATTERNS` / `SKIP_DIRS` lists in `scan_sensitive.py`.
