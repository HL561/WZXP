# WZXP · Desktop AI Client

> **Built for old systems**: it started from a need during Windows XP maintenance — browser-based tools were awkward on old machines, and old TLS stacks could not reach modern AI APIs. So it became **a single exe natively compiled with Lazarus + FPC**: about 6.5 MB, no runtime dependencies, double-click to run, works from XP SP3 up and equally well on modern Windows.
>
> Goal: **a desktop-grade small app that stays compatible with older and varied systems, makes AI easy to reach, and lets the model do real work on the local machine.**

Current version **0.49** · single instance · MIT license. The original was a "local HTTP service + browser UI"; this version replaces the UI with a real LCL window, while the tool loop, context folding, skills, memory, MCP, CDP browser automation and native Win32 tools are ported with the same logic.

[中文说明](README.md) · **English**　|　[Project site](https://hl561.github.io/WZXP/)　|　Mirrors: [Gitee](https://gitee.com/null_341_8794/wzxp) · [GitHub](https://github.com/HL561/WZXP)

---

![WZXP conversation view](docs/images/ui-chat.png)

<p align="center"><sub>A real session: the model calls the shell tool to inspect a USB drive's filesystem (17.5 s), lays the result out as a table, and suggests the next step. Sessions on the left; context usage, cache hits and token counts in the status bar. (Session titles and folder paths are pixelated.)</sub></p>

## 1. Quick start

### Prebuilt downloads

If you would rather not build it yourself, the packages are published on two mirrors with identical files and identical SHA-256 checksums — pick the closer one:

- **China** → [Gitee releases](https://gitee.com/null_341_8794/wzxp/releases)
- **Everywhere else** → [GitHub Releases](https://github.com/HL561/WZXP/releases)

| Platform | File | Notes |
| --- | --- | --- |
| Windows x86-32 | `WZXP-0.49-Windows-x86_32-Setup.exe` | Installer, installs to `%LOCALAPPDATA%\Programs\WZXP`, no admin rights needed; runs on 64-bit Windows too |
| Windows x86-32 | `WZXP-0.49-Windows-x86_32-portable.zip` | Unzip and run; copying `wzxp.exe` alone also works |
| Linux x86-64 | `wzxp-0.49-linux-x86_64.run` | Self-extracting installer, installs to `/opt/wzxp` |
| Linux x86-64 | `wzxp-0.49-linux-x86_64.zip` | Portable: a single executable |
| Linux i686 | `wzxp-0.49-linux-i686.run` / `wzxp-0.49-linux-i686.zip` | Same, 32-bit |
| macOS x86_64 | `WZXP-0.49-macOS-x86_64.dmg` / `.zip` | Intel build; runs under Rosetta on Apple silicon |

Detailed steps for Linux and macOS are in `INSTALL-Linux.txt` / `INSTALL-macOS.txt` inside those packages.

Each release also ships a `SHA256SUMS.txt` — check it before installing:

| File | SHA-256 |
| --- | --- |
| `WZXP-0.49-Windows-x86_32-Setup.exe` | `27c04646edffc5c9735e55c90c90bfcb6719460fc2b26b84730d6ce70c29315c` |
| `WZXP-0.49-Windows-x86_32-portable.zip` | `4fce3188a17b627fdc31cfaeb8c32e91794e391d54712b62aaa72a58eb3474de` |
| `wzxp-0.49-linux-x86_64.run` | `532f0d6a453a06dda7733462582c511a282aee76dc8b379a2f283bd53fefa6da` |
| `wzxp-0.49-linux-x86_64.zip` | `5a6177fc72f434b63a23a153a2b6c2c9f5979678b8daa4917c604618c6fd995b` |
| `wzxp-0.49-linux-i686.run` | `16011cf00a0927364ed7cfa7f358ee4e91988f7b98ffabe083de8aadc22f9cf2` |
| `wzxp-0.49-linux-i686.zip` | `ed54bd3711bc133dff76d2f5b607ae72b36d38388e14e8e2cee5d0d203c3990f` |
| `WZXP-0.49-macOS-x86_64.dmg` | `94f02467878065de87c434a5aa4bbc1256e6b693ddb1ac731641e01e44aeb51c` |
| `WZXP-0.49-macOS-x86_64.zip` | `ea2a56871d8bcd42f2efdca6c1427ca85cbbac1049b5d2105f3851de1c3a1ff7` |

To verify: put the package and `SHA256SUMS.txt` in the same folder and run `sha256sum -c SHA256SUMS.txt` (on macOS `shasum -a 256 -c`). On Windows use `certutil -hashfile <file> SHA256` or PowerShell `Get-FileHash`. A mismatch means the download broke or the file was altered — just download it again.

> The platforms are not perfectly in step: the Windows build moves fastest. Linux and macOS are ported from the same codebase, so UI-level changes land one round later — "reasoning effort" and "thinking mode", for example, are currently Windows-only.

1. Double-click `wzxp.exe` (on XP the built-in TLS bridge is started in the background automatically — see section 3).
2. Open **Settings** in the sidebar and fill in the API key and model. The key is also read from the `DEEPSEEK_API_KEY` / `OPENAI_API_KEY` environment variables.
3. Type in the input box — **Enter sends, Shift+Enter inserts a newline**. The model can call local tools (with approval); replies are rendered as Markdown and can be selected and copied.

Command-line arguments (all optional):

| Argument | Purpose |
| --- | --- |
| `--config=<path>` | Use a specific config file, skip auto-discovery |
| `--engine=<name>` | Engine: `deepseek` / `openai` / `codex` … |
| `--workdir=<dir>` | Default working directory for sessions; defaults to `<exe dir>\WORK` |
| `--skills-dir=<dir>` | Skills directory |
| `--memory-dir=<dir>` | Memory root |
| `--mcp=<path>` | Path to `.mcp.json` |

The program is **single-instance**: launching it again does not start a second process, it restores and focuses the running window. The mutex is `WZX.SingleInstance.v1`; close the running instance before debugging multiple copies.

## 2. What it does

| Capability | Description |
| --- | --- |
| Multi-turn tool loop | `tool_calls` → execute → feed back → request again, bounded by steps / wall time / tokens (the global limit switch is off by default) |
| Streaming output | SSE displayed as it arrives; long answers collapse and scroll internally; the UI neither stalls nor flickers while streaming |
| Interject while running | You can keep typing during a task; Enter hands the text to the current turn as an interjection, and anything too late continues as the next turn |
| Turn timing | Thinking / tool durations are shown right after the corresponding label and card title; the status bar shows the current turn's elapsed time plus session-wide input / output tokens and burn rate (sampled every 5 s; rate = current total − previous total, in K tok/s; both directions are session totals and persist in `session.json`) |
| Top-bar state | Shows "Thinking N s / Responding / Running <tool> / Ready"; the thinking counter refreshes every second |
| Tool approval | Write-type tools ask before running: allow once / allow for this session / deny; read-only tools never ask |
| Read-only mode | One click denies every write-type tool; the top bar shows a badge |
| API key encryption | Stored through Windows DPAPI; the ciphertext is bound to the current user and machine. Legacy plaintext configs migrate automatically on save |
| Sessions | Independent history and working directory per session; right-click to rename / archive / delete; restart returns to the last selected session |
| Scheduled tasks | Run a prompt or a local command on a schedule; results go to a fixed "Scheduled tasks" session and run in the background without interrupting the current chat; only while the program is running |
| Skills | `.wzxp\skills\<name>\skill.md` loaded on demand; the Skills page can install from a folder or ZIP |
| Three-layer memory | Global memory injected every turn; session purpose and conclusions queried on demand; chat log persisted automatically |
| MCP client | stdio subprocess + JSON-RPC 2.0; disabled by default, enabled from the settings page |
| CDP browser automation | Attaches to the Chrome/Edge debug port for eval / click / text / shot |
| Native Windows tools | Processes, registry reads, disks, command execution; when Python/Node are detected, `python` / `node` tools are registered too |
| Runtime dependency check | Probes Python / Node.js / bash at startup; if missing, asks and then hands the install instructions to the model to execute |
| Bilingual UI | Follows the system, or forced Chinese / English; four color schemes, adjustable fonts and sizes |

## 3. XP and old systems: the TLS bridge

XP SP3's SChannel supports only **TLS 1.0**, while modern AI APIs require TLS 1.2 or newer, so a direct connection fails with `error 12157: the security channel could not be established`. The program solves this with a **local TLS bridge** (`wxtlsbridge.exe`, built with Go 1.10.8 / 386):

- When the OS major version is ≤ 5 (2000 / XP / 2003), HTTPS requests go to `http://127.0.0.1:18781` with the target in the `X-Wx-Upstream` header, and the bridge performs the handshake with Go's own TLS stack. **Certificate validation is never skipped** (XP cannot read the system root store, so the bridge validates against built-in roots: DigiCert G2/CA/G3, ISRG X1 and GlobalSign Root R46 — five in total; a new engine on a new CA needs its root added to `bridge/certs.go` and the bridge rebuilt).
- The bridge is looked up in this order: exe directory → `bridge\` → `..\bridge\` → extracted from the exe's embedded resource to `%LOCALAPPDATA%\WZX\`. **On XP a single `wzxp.exe` is enough**; the first extraction is about 3.5 MB and antivirus may block it once — allow it.
- The bridge listens on loopback only, starts with the main program, exits when the parent exits (including crashes and force-kills), and self-terminates after 15 idle minutes.
- A message saying the request was forwarded through the local TLS bridge means the bridge was used. `set WXD_TLS=always` forces the bridge, `WXD_TLS=never` forces direct connections; the default is `auto` (bridge only on XP / 2003).

## 4. Configuration and data

Configuration and data live under the `.wzxp\` subdirectory next to the exe (`wzxp.json`, `.mcp.json`, `skills`, `memory`). Legacy locations beside the exe (flat `wzxp.json` / `wzx.json` / `.mcp.json`, `skills`, `memory`) are moved into `.wzxp\` on first start, leaving the old files untouched as a backup; legacy locations outside the exe directory (current directory, `%USERPROFILE%\.wzxp\`, `.wzx\`) are still read but never migrated. Lookup order everywhere: explicit command-line argument → `.wzxp\` next to the exe → legacy location next to the exe → current directory → legacy user-directory location. Saving reads the old file, overwrites known keys and writes back, so unknown keys and Chinese text added by hand survive.

```
wzxp.json                        config (engine/model/key/switches/limits/prompt/UI/approval/deps…)
skills/<name>/skill.md           skill body (YAML frontmatter: name/description/emoji/requires/os)
memory/global/memory.jsonl       cross-session global memory
memory/sessions/<id>/            session meta session.json and message log messages.jsonl
memory/schedule.json             scheduled tasks (results always go to the session_id they name)
<workdir>/.wzxp/memo/<id>.jsonl  per-session purpose, notes and automatic log (legacy .wzx/memo is still read and migrated)
```

`memory/` is runtime data; deleting it only loses history and does not affect startup. `memory.enabled=false` disables only the global memory tools — conversation history is still read and written.

**Security notes**: keys are DPAPI-encrypted into `api_key_enc` (ciphertext does not survive a machine or account change, and the original ciphertext is kept); write-type tools ask for approval by default; scheduled tasks auto-approve while running — do not put prompts that execute `shell` or write files into scheduled tasks.

See [`docs/settings.md`](docs/settings.md) for every setting's meaning, default and consequence of a wrong value; see [`docs/context-folding.md`](docs/context-folding.md) and [`docs/context-assembly.md`](docs/context-assembly.md) for context folding and assembly.

## 5. UI at a glance

```
┌──────────────┬────────────────────────────────────────────┐
│ W  WZXP      │ [engine·model] [dir] [purpose ▾]            │ top bar
│ DOS·VBS·web  │  assistant reply (Markdown / code / tools)   │
│ + New chat   │  ───────────────────────────────────────── │
│ Settings     │  [read-only][background][clear][attach]      │ tool row
│              │  [ input: Enter sends / Shift+Enter wraps ] │
│ session list │  status: engine · dir · usage · context     │
└──────────────┴────────────────────────────────────────────┘
```

- The sidebar has just **New chat** and **Settings**, and can be collapsed (`Ctrl+B`); right-click a session to rename / archive / delete.
- Settings is an eight-tab dialog: **Settings / Appearance & language / Tools / Skills / Memory / MCP / Scheduled tasks / Working directory**.
- Four color schemes (Graphite / Sandstone, the default light one / Porcelain / Midnight), UI and monospace fonts, font sizes and language are all adjustable, applied immediately and remembered.
- Assistant bubbles and tool cards support drag-select, double-click to select the whole block and right-click to copy; long content collapses and scrolls internally without jumping when toggled.
- **About** at the right end of the sidebar brand row shows the version, a tip QR code and contact details; clicking the email copies it.

## 6. Building

Requirements: **Lazarus 4.8** (`lazbuild.exe`) and **FPC 3.2.2**, target `i386-win32`; only LCL + FCL, no third-party packages.

```bat
build.bat            :: incremental build (requires CRLF line endings)
build.bat clean      :: full build
```

```sh
./build-fpc.sh          # plain fpc build, incremental
./build-fpc.sh clean    # full build
```

Paths can be overridden with `FPC=... LAZARUS=... ./build-fpc.sh` (`LAZARUS` must be a Windows-style path); without them the script looks for `lazarus/fpc/3.2.2` under `C:/ D:/ E:/ F:/`. Both build paths produce byte-identical output. `version.res` ships with the repository and supplies the version and product information on the exe's "Properties → Details" page; when the version number changes, replace it with the matching file by hand.

Verify the output: `PE machine = 0x014c (i386)` and `Subsystem = 2 (Windows GUI)`; a `.stab` / `.stabstr` section means debug info slipped in.

> The above is the Windows build. Linux (GTK2) and macOS (Cocoa) need the platform layer replaced first: the units that `uses Windows`, DPAPI key storage, registry probing and the XP-only TLS bridge each have a substitute. The itemised list is in [`docs/porting.md`](docs/porting.md). Build scripts for those platforms are not in this repository; prebuilt packages are on the releases page.

Build pitfalls worth a glance before touching the configuration:

- The LCL path must go into a response file (`lib/fpc.cfg`); on the command line fpc treats it as a relative path. Use Windows-style paths such as `C:/lazarus` in the response file, not `/c/lazarus`.
- No space after `-o` (write `-owzxp.exe`). A running instance locks the exe, so both build scripts `taskkill` first.
- The icon resource is deliberately not called `wzx.res` (`lazbuild` rewrites a file of that name on every build and clobbers `MAINICON`). `version.res` cannot be produced by fpcres either, because it writes `VERSIONINFO` string lengths in characters rather than bytes; it has to be written as binary directly, with a 32-byte empty entry at the start of the file.
- To disable debug info set `<GenerateDebugInfo Value="False"/>` together with `<UseLineInfoUnit Value="False"/>`; Lazarus 4.8 has no `dsNone`, so setting it is treated as `dsAuto` and adds `-g` anyway.
- `build.bat` must keep CRLF line endings, otherwise cmd executes `rem` lines as commands and line continuations break. `build-fpc.sh` is fine with LF.

### Packaging a release

The installer and portable ZIP are produced locally by the author; **the packaging scripts are not part of this repository** (the tooling that generates exe resources, assembles the payload and drives NSIS stays on the author's machine).

| File | Description |
| --- | --- |
| `WZXP-<version>-Windows-x86_32-Setup.exe` | NSIS installer. Installs to `%LOCALAPPDATA%\Programs\WZXP` per user without administrator rights; creates Start menu and desktop shortcuts (optional on the finish page) and an uninstall entry; on uninstall it asks whether to delete `.wzxp` (config / sessions / memory / skills) |
| `WZXP-<version>-Windows-x86_32-portable.zip` | Unzip and run; root folder `WZXP-<version>\`, identical to the installer payload |

Package contents: `wzxp.exe`, `使用说明.txt` (Chinese user manual), `wzxp.example.json`, `docs\设置项说明.md` and the initial skill library under `.wzxp\skills\` (the five skills in this repository's `skills\`). **No** `wzxp.json` — the program generates a default config on first run. The TLS bridge for old systems is embedded in `wzxp.exe` as an RCDATA resource and extracted to `%LOCALAPPDATA%\WZX\` on demand, so copying a single exe is enough.

**This README is not shipped in the package**: it contains build steps and source layout that are useless on a user's machine. The user-facing manual is `assets\使用说明.txt`, also embedded in the exe under "About → Help". It is `.txt` rather than `.md` because the target machine may be XP, where `.md` has no associated program while `.txt` opens in Notepad (the file carries a UTF-8 BOM, otherwise Notepad decodes it as GBK and shows garbage).

The packages are **not code-signed**: on Windows SmartScreen warns "unknown publisher" on first run; on macOS Gatekeeper blocks the app once (right-click → Open, or `xattr -dr com.apple.quarantine`). Removing that properly requires a code-signing certificate for each platform. Prebuilt packages are on the [releases page](https://gitee.com/null_341_8794/wzxp/releases); you can also build as described above.

## 7. Source layout

`src/` holds 30 units, grouped by responsibility:

| Group | Units |
| --- | --- |
| Startup and assembly | `wzxp.lpr`, `wxmain`, `wxhub`, `wxsingle` |
| UI and drawing | `wxui`, `wxchatview`, `wxdraw`, `wxtheme`, `wxdialogs`, `wxi18n` |
| Model and context | `wxagent`, `wxprovider`, `wxcontext`, `wxguard`, `wxtypes`, `wxjson`, `wxprompt` |
| Tools and system | `wxtools`, `wxwintools`, `wxsysenv`, `wxbrowser`, `wxmcp`, `wxhttp`, `wxutil` |
| Memory, skills and config | `wxmemory`, `wxmemo`, `wxskills`, `wxschedule`, `wxsecret`, `wxworkdir`, `wxconfig` |

Main differences from the original: no local HTTP service (events return to the main thread via `QueueAsyncCall`); the HTML UI is replaced by a hand-drawn LCL UI; six web dialogs are merged into one tabbed dialog; the working directory defaults to `<exe dir>\WORK`; a missing key only warns instead of exiting; UTF-8 end to end (GBK is converted only at IO boundaries); and one extra context-folding mode, "model compaction".

A fake model for development without touching a real API, plus debug configs, is described in [`mock/README.md`](mock/README.md).

## 8. Known limitations

- Windows is the primary platform: features land on Windows first, and Linux / macOS are ported from the same code one round later. Prebuilt packages for both are on the releases page, but this source needs platform-layer work before it will compile there — see [`docs/porting.md`](docs/porting.md).
- Theme switching maps existing controls from the old palette instead of rebuilding the UI; hand-written color values or third-party controls are not remapped.
- GDI-rendered Chinese is slightly blurry at 125% scaling (an old LCL issue); functionality is unaffected.
- Scheduled tasks have no background service: closing the program stops them, and reopening only catches up the most recent run. Approval is bypassed while they run.
- Browser automation needs Chrome or Edge installed, otherwise the `browser_*` tools are not registered.
- On XP the TLS bridge is used by default; when the bridge is unavailable the program falls back to a direct connection with relaxed certificate validation and says so in the chat area (modern systems do not relax by default).

## 9. Troubleshooting

| Symptom | Fix |
| --- | --- |
| Only an empty window at startup | No key configured: fill it in on the settings page or set the environment variable |
| Immediate error after sending | Invalid key / wrong base URL / model not available on that gateway; the raw error is shown in the chat area |
| Stuck at "running for N s" | Network problem or the gateway does not support streaming; turn off "Streaming" in settings and retry |
| `shell` is always denied | Read-only mode is on; click "Read-only" in the tool row to turn it off |
| Skill count shows 0 | No skills in `.wzxp\skills\`; put the skill folders there or pass `--skills-dir=` |
| Link fails with error code 5 | A previous `wzxp.exe` is still running; `taskkill /f /im wzxp.exe`, then rebuild |
| Theme reverts after restart | The config file is not writable (read-only directory / UAC); check whether the status bar reports a save failure |
| Error 12157 (XP) | The bridge did not start and the program fell back to a direct connection; read the path / error code in the second half of the message, or put `wxtlsbridge.exe` next to the exe as a stopgap |
| "Certificate validation relaxed" in the chat area | Normal on XP (no SNI + outdated root store); the message includes the peer certificate subject for verification |
| Key turned blank / asks to re-enter | Account or machine changed (DPAPI binds to user + machine); enter it once more, the old ciphertext is not lost |
| Every command asks for confirmation | Turn off "Enable tool approval" or enable "Auto approve" in settings; "Allow for this session" works too |
| Python/Node installed but reported missing | Lookup order: PATH → registry PATH → registry install info → runtime directory → default directory; otherwise put the interpreter next to the exe or add it to PATH |
| A `*` after the version number | The interpreter was not found on PATH, so running it from a shell may fail; use the full path shown in the message |
| The model forgets earlier context after a restart | Check the Memory tab: empty global memory means the model never called `memory_add`; session notes follow the working directory; the chat log is queried on demand |
| Want to test the dependency prompt | `set WXD_FAKE_MISSING=python,node` before starting, to pretend those are missing |

## 10. Supporting the project

If WZXP saved you time, tips are welcome; everything works without them — no feature is gated.

- **WeChat**: open **About** at the right end of the sidebar brand row and scan the code; any amount, entirely voluntary.
- **Overseas / PayPal**: `yuyico123@outlook.com` (click the address in the About window to copy it).

Support goes toward maintaining compatibility with more systems and more AI providers.

---

## More documentation

- [`docs/settings.md`](docs/settings.md), [`docs/context-folding.md`](docs/context-folding.md), [`docs/context-assembly.md`](docs/context-assembly.md) — per-feature mechanics.
- [`docs/porting.md`](docs/porting.md) — plan and effort estimate for the macOS / Linux port.
- [`mock/README.en.md`](mock/README.en.md) — fake models and debug configurations.
- Chinese originals: [`docs/设置项说明.md`](docs/设置项说明.md), [`docs/上下文折叠说明.md`](docs/上下文折叠说明.md), [`docs/上下文拼接说明.md`](docs/上下文拼接说明.md), [`docs/移植说明.md`](docs/移植说明.md), [`mock/README.md`](mock/README.md).
