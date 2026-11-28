# Porting WZXP to macOS and Linux

> This document records the plan and the effort estimate for turning the Windows build into something macOS and Linux can compile. The sources and build scripts in this repository target Windows (`src/`); the port is developed locally along these lines, and **prebuilt packages ship with the releases** (Linux x86_64 / i686, macOS x86_64). The ported sources themselves are not published separately yet. Porting means removing the XP-only TLS bridge (the whole `bridge/` folder) and deleting the `WXBRIDGE` resource entry from `appicon.rc`.

[中文](移植说明.md) · **English**

---

## 0. Where things stand (read this first)

FPC + LCL is cross-platform in itself, but this project has **18 source files that `uses Windows` directly**; what actually blocks compilation is Win32 API and Windows-only units. By amount of work there are three tiers:

| Tier | Units | Treatment |
| --- | --- | --- |
| A · no change | `wxagent` `wxcontext` `wxjson` `wxmemo` `wxmemory` `wxprovider` `wxschedule` `wxskills` `wxtypes` `wxguard` `wxhub` | pure logic, compiles as-is |
| B · small changes (swap units / conditional compilation) | `wxi18n` `wxconfig` `wxmain` `wxmcp` `wxdraw` `wxui` `wxtheme` `wxworkdir` `wxsysenv` | mostly environment/path/constant lookups, replace one by one |
| B+ · compiles but wording must change | `wxprompt` | pure string constants, compiles fine, but the default prompt hard-codes Windows command lines and must be rewritten — see section 2.5 |
| C · platform layer rewrite | `wxutil` `wxwintools` `wxsecret` `wxsingle` `wxhttp` `wxchatview` `wxdialogs` `wxbrowser` | Win32-heavy, needs a per-platform implementation |

> One more cross-platform trap sits **outside the unit tiers but still needs work**: the dependency-install dialog `DepInstallPrompt` in `wxdialogs.pas` (line 3902), which together with the install-command functions in `wxsysenv.pas` forms the whole "missing software" guidance — all of it Windows wording. See section 2.6. Such changes **do not affect compilation**, which makes them the easiest to miss: it builds, it chats, but the model types `dir` / `winget` because the prompt told it to, and the user receives Windows install steps.

Strategy: **give each tier-C unit an `xxx.unix.pas` and split with conditional compilation**, leaving the Windows version untouched:

```pascal
uses
  {$IFDEF MSWINDOWS} wxsecret.win {$ELSE} wxsecret.unix {$ENDIF}, ...;
```

---

## 1. Toolchain

### macOS
- Install FPC + Lazarus + the **Cocoa widgetset** (fpcupdeluxe is recommended, or `brew install fpc lazarus`).
- The GUI must use Cocoa; gtk/qt cannot build native macOS applications.
- Apple Silicon uses `aarch64`, Intel uses `x86_64`; `build.sh` selects by `uname -m` already.

### Linux
- Debian/Ubuntu: `sudo apt install fpc lazarus libgtk2.0-dev`
- Fedora: `sudo dnf install fpc lazarus gtk2-devel`
- Arch: `sudo pacman -S fpc lazarus gtk2`
- LCL uses the **GTK2 widgetset** (best compatibility; Qt5/Qt6 works too but needs bindings installed).

---

## 2. Windows APIs that must be replaced one by one

### 2.1 Unit-level replacement table

| Original unit / API | Where | Cross-platform replacement |
| --- | --- | --- |
| `Windows`, `wininet` | `wxhttp.pas` | `fphttpclient` + `opensslsockets` (bundled with FPC), or `libcurl` |
| `crypt32` DPAPI | `wxsecret.pas` | Keychain (mac) / libsecret or file permissions (Linux); plaintext with mode 600 is acceptable during the transition |
| `Registry` | `RegReadText` / `RootKeyOf` in `wxwintools.pas` | Return an empty string or read the config file; discovery of `shell`/python is covered in 2.3 |
| `ShellExecuteW` | `OpenFolderWin` in `wxwintools.pas` | `TOpenURL` / `xdg-open` (Linux) / `open` (mac) |
| `CreateToolhelp32Snapshot` etc. | `SnapshotProcesses` / `ProcListText` in `wxwintools.pas` | scan `/proc` (Linux) / `sysctl` + `proc_listpids` (mac), or simply shell out to `ps` |
| `FindResourceW`/`LoadResource` | `ReadRcDataResource` in `wxwintools.pas` | read files from `assets/` instead (section 4) |
| `FindFirstFileW` etc. | `ListDir` in `wxutil.pas` | FPC `FindFirst/FindNext` (cross-platform in `SysUtils`) or `TDirectory` |
| `LogicalDrives` / `GetDriveType` | `LogicalDrives` in `wxutil.pas` | return `('/',)`; use `StatFS` in `DiskUsageText` |
| `CreateMutexW`/`EnumWindows` etc. | the whole of `wxsingle.pas` | file lock (a `{$IFDEF UNIX}` branch is already stubbed, see 2.2) |
| `gdi32` clipping / `GetDC` | around line 321 of `wxchatview.pas` | LCL's `TCanvas.ClipRect` is read-only; use an offscreen bitmap with `SetClipRect`, or draw in clipped segments |
| `advapi32` `AllocateAndInitializeSid` / `CheckTokenMembership` | `IsUserAdmin` in `wxsysenv.pas` (around line 130) | used by the status bar "privilege admin/standard user". On Unix use `fpgeteuid = 0` (root) or `geteuid` (needs `BaseUnix`); with no notion of root, `Result := False` |

### 2.2 Single instance (wxsingle.pas)

The file already has a `{$IFDEF MSWINDOWS}` … `{$ENDIF}` skeleton (lines 35 and 296–301). The `{$ELSE}` branch should now receive a real implementation: use a **lock file** instead of a mutex —

```
start:  create <config dir>/wzxp.lock exclusively and write this machine's PID;
        failing to create means an instance already exists.
wake:   read the PID from the lock and signal the existing window
        (custom IPC or a local socket inside the GUI).
exit:   delete the lock file.
```

If multiple instances are acceptable early on, set the else branch of `AcquireSingleInstance` to `Result := True` and leave `ReleaseSingleInstance` empty to get it compiling.

**Waking from the tray after closing the window (already implemented on Windows)**: `DoCloseForm` by default turns closing into "hide the window + show a tray icon" (LCL's `TTrayIcon`, with the program still running); only the tray menu's "Exit" or clearing "keep running after close" really quits. Correspondingly, the window lookup in `wxsingle.pas` gained candidates for hidden windows (TFindCtx.HiddenExact / HiddenSameName) — otherwise, after minimising to the tray, a second double-click on the exe would filter out the main form via `IsWindowVisible`, the new process exits silently and the window cannot be brought back. On Unix, a lock-file scheme must likewise guarantee "an existing instance has no visible window but can still be woken": after signalling, the GUI side calls `Show` on the main form (LCL's `TTrayIcon` behaves differently on GTK2/Cocoa than on Windows; switch to appindicator/statusitem per platform when necessary).

### 2.3 Discovering external programs (tool calls depend on it)

- `wxsysenv.pas`: the environment check currently reads the registry for Python/Node. Change it to consult only `PATH` (with `FindEnvironmentVariable`/`TProcess`) plus common locations `/usr/bin` and `/opt/homebrew/bin`.
- `wxworkdir.pas`: `%LOCALAPPDATA%` → `${XDG_DATA_HOME:-$HOME/.local/share}` (Linux) / `$HOME/Library/Application Support` (mac).
- `CscriptPath` (`wxwintools.pas`): the VBS tool is meaningless on Unix; return an empty string so the VBS tool is not registered.
- `FindBrowser` (`wxwintools.pas`): look for `/usr/bin/google-chrome`, `chromium`, `/Applications/Google Chrome.app` and similar; replace `CreateProcessW` in `wxbrowser.pas` with `TProcess.Execute`.

### 2.4 Language detection (wxi18n.pas)

Windows uses `GetUserDefaultUILanguage`. On Unix read `LANG` / `LC_ALL` / `LC_MESSAGES` and test whether the value starts with `zh`.

### 2.5 Default system prompt (`wxprompt.pas`) — compiles, but must change

`DefaultSystemPrompt` / `DefaultSystemPromptEn` (lines 29 and 76) are two large string constants with no Win32 calls, so they **compile and pass self-tests**, yet the whole content is written for Windows and will steer the model wrong on macOS/Linux. Both language versions need sentence-by-sentence edits:

| Current wording (Windows) | Change to |
| --- | --- |
| "an AI assistant running on Windows" (line 32) / "running on Windows" (line 79) | the actual OS name, or a neutral "a desktop AI assistant"; if the OS name is really wanted, use the measured value from `wxsysenv`, never hard-code it |
| "shell: run DOS commands (cmd.exe /c). dir, type, copy, del, ren, mkdir, tasklist, systeminfo, ipconfig, net user, reg query, findstr, ver" (line 40) | `shell`: run a shell command (`/bin/sh -c` or `bash -c`), with commands such as `ls` `cat` `cp` `mv` `rm` `mkdir` `ps` `uname` `ifconfig`/`ip` `grep` |
| "this is cmd syntax: chain with & or &&, redirect with > / >>, pipe with \|; $() and bash quoting are not supported" (lines 41–42) | POSIX shell syntax: chain with `&&` / `;`, redirect with `>` / `>>`, pipe with `\|`, and $() and quoting **are** supported — invert the "not supported" sentence |
| "vbs: run VBScript (cscript //nologo) … MsgBox, WMI, registry" (lines 43–44) | Unix has no VBS/cscript/WMI/registry. Delete the section, or replace it with what AppleScript (mac) or the shell can do; and do not register the vbs tool (see `CscriptPath` in 2.3) |
| "ps: run PowerShell scripts, only when PowerShell is detected" (lines 45–46) | no pwsh by default; delete it, or say "only when `pwsh` is detected" |
| "GBK files are converted to UTF-8 automatically" (line 50) | Unix text is essentially all UTF-8; reword to "non-UTF-8 files are converted to UTF-8", or say the encoding follows `LANG` |
| "user says 'switch to D:\proj'" (line 63) / "switch to D:\proj" (line 125) | use Unix path examples such as `/Users/me/proj` / `/home/me/proj` |
| the explanation of the `[SYSTEM ENVIRONMENT]` section (lines 35–39, 82–89) | keep the wording, **but the section content itself is generated by `wxsysenv` and must change too** — see the last item of the next section |

`DefaultPromptForLang` / `EffectiveSystemPrompt` (lines 143, 151) only pick a slot by language and need no change. If the user typed their own system prompt, that content wins; these are merely the defaults for empty slots.

### 2.6 Missing-software install prompt (`wxsysenv.pas` + `wxdialogs.pas`)

This is the same origin as the prompt above and even easier to miss: when the startup check finds Python/Node/bash missing, the program assembles a "please install it yourself" instruction and sends it to the model. Three Windows-specific links in that chain:

1. **Download pages** `DepDownloadURL` (`wxsysenv.pas` line 1043)
   - `node` → `nodejs.org/zh-cn/download`, `bash` → `git-scm.com/download/win`, Python → `python.org/downloads/windows/`, all Windows installer pages.
   - Change to platform sources: macOS via Homebrew (`brew install python node`) or the official .pkg files; Linux via the distribution package manager (`apt` / `dnf` / `pacman`) and upstream sources/packages.

2. **Install commands** `WingetAvailable` + `DepInstallCommand` (lines 1054, 1060)
   - `winget install --id Python.Python.3.12 ... --scope user` and two more, all winget.
   - On Unix `WingetAvailable` is always False (no `winget.exe`), so the "download from the website" branch is taken — it does not crash, but the user gets Windows paths and flags. Change it to detect `brew` / `apt` and emit the matching command, or have this layer return package-manager commands; at minimum drop the word winget during the transition.

3. **Dialog body** `DepInstallPrompt` (`wxdialogs.pas` lines 3902–4006, both languages)
   Even with the two above changed, plenty of Windows hard-coding remains and must be edited line by line:
   - "prefer winget silent install", "winget was not found (Win7/XP…)" → package-manager wording;
   - silent flags `Python: /quiet InstallAllUsers=0 PrependPath=1`, `Node.js: msiexec /i <msi> /qn`, `Git for Windows: /VERYSILENT /NORESTART` (around lines 3978–3981, 3988) → meaningless on Unix, delete or replace with package-manager equivalents;
   - absolute-path examples `%LOCALAPPDATA%\Programs\Python\Python3xx\python.exe`, `C:\Program Files\Git\bin\bash.exe`, `C:\Program Files\nodejs\node.exe` (lines 3997–3998) → `/usr/bin/python3`, `/opt/homebrew/bin/node`, `/bin/bash`;
   - "winget source" in failure reasons (line 4001) → "repository source / network".

**Close relative in the same file**: `EnvPromptBlock` (`wxsysenv.pas` from line 1248, which generates the `[SYSTEM ENVIRONMENT]` section) hard-codes four capability flags `cmd` / `cscript` / `PowerShell` / `bash`, the first three of which are permanently "(missing)" on Unix; `EnvStrategy` above it (around line 1230) likewise branches on `Cmd` / `CScript`. Both should list only `bash` / `python` / `node` (plus `pwsh` when detected), so the model does not think Windows components are missing and try to install them.

> Neither section affects compilation, so **a dedicated "prompt check" belongs after item 4 of the verification checklist**: send any message and inspect the system content of the request for `cmd.exe`, `dir`, `winget`, `C:\`, `D:\`; and start once in an environment genuinely missing a dependency to see whether the notice is Windows wording.

---

## 3. Resources and icons

### 3.1 What has been removed
- All of `bridge/` (`main.go` `tlsconf.go` `certs.go` `wxtlsbridge.exe`) — not carried over.
- `certs/` (3 DigiCert roots) — not carried over. Those exist for importing into XP's "Trusted Root Certification Authorities" (XP's root store stops before 2014); macOS/Linux use their own system stores and do not need them.
- The `WXBRIDGE RCDATA ...` entry in `appicon.rc` — deleted.
- `BridgeExePath`, bridge extraction and the 12157 handling in `wxhttp.pas` — **must be compiled out**, since non-Windows uses system TLS, has no 12157 problem and can use plain HTTPS.

### 3.2 Resources kept but needing a new reader

`LoadWxQr` and `LoadHelpText` in `wxdialogs.pas` read `WXQR` / `WXHELP` / `WXHELP_EN` from the exe via `ReadRcDataResource` (a Win32 API). On Unix, read files from the same directory instead:

```pascal
function LoadHelpText: string;
var p: string;
begin
  Result := '';
  if gLangEn then p := ExeDir + 'assets/help_en.txt'
  else           p := ExeDir + 'assets/help.txt';
  if FileExists(p) then Result := ReadFileText(p);   // ReadFileText lives in wxutil, no change needed
end;
```

The QR code (`assets/wx.enc`) likewise becomes a file read of raw bytes, followed by the existing decryption and PNG decoding. At the top of `wzxp.lpr`, wrap `{$R appicon.res}` and `{$R version.res}` in `{$IFDEF MSWINDOWS}…{$ENDIF}` (both are Windows COFF resources and cannot be linked on Unix). `version.res` can be ignored on Unix; the version number still comes from `versionText` in `wxhub.pas`.

### 3.3 Application icon
- macOS: convert `icon.ico` to `.icns` (`iconutil` or an online converter), place it in `.app/Contents/Resources` and set `CFBundleIconFile` in `Info.plist`.
- Linux: prepare a `.png` (say 256×256) and set `Icon=` in `wzxp.desktop`.

---

## 4. Building and debugging

```sh
chmod +x build.sh
./build.sh            # build
./build.sh clean      # remove intermediates, then full build
```

- The LCL unit paths in `build.sh` are guesses based on common install locations; on "Can't find unit Interfaces", adjust the `LAZARUS` variable and the `-Fu` paths in the response file to match the machine.
- **Suggested debugging order**: first build a minimal LCL program that shows an empty window to confirm the widgetset works; then add tier-A units one by one; finally tackle tier C. Do not attempt a full build first.
- `mock/` carries the fake models and configs (`mock/config/*.json`, `mock/server/*.py`); point the base URL in `wzxp.example.json` at `mock/server` during integration and never touch the real API.
- `WX_FRAME=1 ./wzxp` enables per-frame performance logging (PerfFrame in `wxchatview.pas`) for tracking down UI stalls.

---

## 5. Verification checklist

Run these in order after porting; do not move on until each passes:

1. [ ] An empty window opens, the icon is right, the title bar reads WZXP.
2. [ ] The welcome page (empty-session layout) has four working example buttons and two lines of disclaimer.
3. [ ] Settings opens, edits and saves to `wzxp.json` (on Unix the path follows 3.2).
4. [ ] With a key filled in, real conversations work (streaming and non-streaming, one each).
4a. [ ] **Prompt check**: send a message and confirm the request's system content contains no `cmd.exe` / `dir` / `reg query` / `winget` / `C:\` / `D:\` (per sections 2.5 and 2.6; compiling is not the same as being correct here).
4b. [ ] **Missing-dependency guidance**: start once in an environment genuinely lacking Python/Node and confirm the notice gives this platform's package-manager commands, not winget / msiexec / `C:\Program Files\...`.
5. [ ] Tool calls: `file_server` reads and writes files, `shell` runs commands (verifies the `wxwintools` replacement).
6. [ ] Browser automation: with Chrome installed, `browser_*` tools register and can fetch the title.
7. [ ] About window: both the Chinese and English help open; the QR code displays (verifies the file-reading change).
8. [ ] Language switching: Chinese/English both ways, UI and help stay in sync.
9. [ ] Context folding and usage percentages behave (tier-A logic, should be platform-neutral).
10. [ ] After a restart, memory, sessions and config are all still there (paths ported correctly).
11. [ ] Single instance: launching twice only wakes the existing window (optional; skip if 2.2 was stubbed).

---

## 6. Distribution

- **macOS**: follow the `macdeployqt` idea or build the `.app` folder by hand, bundling `wzxp`, the resource folders, the `.icns` and any dylibs; signing and notarisation follow Apple's requirements separately.
- **Linux**: a plain archive of "executable + assets/skills folders" is fine; for a single file use AppImage and pack the resource folders inside.
- Neither platform should depend on `bridge/` any more — that is XP-only.

---

## 7. Project files not carried into the port (and why)

| File | Reason |
| --- | --- |
| `bridge/` (including `wxtlsbridge.exe`) | XP-only TLS bridge, a Windows executable, irrelevant cross-platform (left out by design) |
| `certs/` (3 DigiCert roots) | XP-only: for importing into the Windows trusted root store; macOS/Linux use the system store |
| `wzxp.exe` / `*.res` / `lib/*.o,*.ppu,*.a` | Windows build outputs, platform-specific, must be regenerated on the target machine |
| `wzxp.json` | Local config (contains DPAPI ciphertext bound to user + machine); do not ship it — use `wzxp.example.json` |
| `build.bat` / `build-fpc.sh` | Windows-only build scripts, replaced by `build.sh` |
| `WORK/` `memory/` `.workbuddy/` | Runtime and workspace data, not needed to compile |

> Note that this list describes the port's working copy, not this repository: the Windows repository does contain `bridge/`, `certs/` and the Windows build scripts, because the Windows build needs them.

For help documentation see `README.md` and `docs/`; for fake-model integration see `mock/README.md`.
