# WZXP · 桌面 AI 客户端

> **为老旧系统而做**：最初是在对使用XP 系统的设备维护时遇到的需求——浏览器方案在老机器上不好用、老系统的 TLS 也接不上现代 AI 接口。于是做成 **Lazarus + FPC 原生编译的单个 exe**：约 6.5 MB、无运行时依赖、双击即用，XP SP3 起可跑，新 Windows 上同样工作。
> 
> 目标：**一个能兼容较旧和不同系统的桌面级小应用，方便接入 AI、让模型直接在本机动手干活。**

当前版本 **0.49** · 单实例 · MIT 许可。原版是「本地 HTTP 服务 + 浏览器界面」，本版把 UI 换成真正的 LCL 窗口，工具循环、上下文折叠、技能、记忆、MCP、CDP 浏览器自动化、Win32 原生工具等子系统按原逻辑移植。

**中文** · [English](README.en.md)　|　[在线主页](https://hl561.github.io/WZXP/)　|　仓库镜像：[Gitee](https://gitee.com/null_341_8794/wzxp) · [GitHub](https://github.com/HL561/WZXP)

---

![WZXP 对话界面](docs/images/ui-chat.png)

<p align="center"><sub>一次真实会话：模型调用 shell 工具检查 U 盘文件系统（17.5 秒），把结果整理成表格，并给出下一步建议。左侧是会话列表，底部状态栏有上下文占比、缓存命中与 token 用量。（会话标题与目录路径已打码）</sub></p>

## 1. 快速开始

### 下载预编译包

不想自己编译的话，现成的包在两个平台各发了一份，文件与 SHA-256 完全一致，就近下载即可：

- **国内** → [Gitee 发行版](https://gitee.com/null_341_8794/wzxp/releases)
- **海外** → [GitHub Releases](https://github.com/HL561/WZXP/releases)

| 平台 | 文件 | 说明 |
| --- | --- | --- |
| Windows x86-32 | `WZXP-0.49-Windows-x86_32-Setup.exe` | 安装程序，装到 `%LOCALAPPDATA%\Programs\WZXP`，不要管理员权限；64 位 Windows 同样能跑 |
| Windows x86-32 | `WZXP-0.49-Windows-x86_32-portable.zip` | 解压即用，只拷 `wzxp.exe` 也能跑 |
| Linux x86-64 | `wzxp-0.49-linux-x86_64.run` | 自解压安装器，装到 `/opt/wzxp` |
| Linux x86-64 | `wzxp-0.49-linux-x86_64.zip` | 绿色包，解压出单个可执行文件 |
| Linux i686 | `wzxp-0.49-linux-i686.run` / `wzxp-0.49-linux-i686.zip` | 同上，32 位 |
| macOS x86_64 | `WZXP-0.49-macOS-x86_64.dmg` / `.zip` | Intel 版；Apple 芯片上走 Rosetta |

Linux 与 macOS 的详细步骤在包内的 `INSTALL-Linux.txt`、`INSTALL-macOS.txt`。

发行版里还带一份 `SHA256SUMS.txt`，下完先核对一下再装：

| 文件 | SHA-256 |
| --- | --- |
| `WZXP-0.49-Windows-x86_32-Setup.exe` | `27c04646edffc5c9735e55c90c90bfcb6719460fc2b26b84730d6ce70c29315c` |
| `WZXP-0.49-Windows-x86_32-portable.zip` | `4fce3188a17b627fdc31cfaeb8c32e91794e391d54712b62aaa72a58eb3474de` |
| `wzxp-0.49-linux-x86_64.run` | `532f0d6a453a06dda7733462582c511a282aee76dc8b379a2f283bd53fefa6da` |
| `wzxp-0.49-linux-x86_64.zip` | `5a6177fc72f434b63a23a153a2b6c2c9f5979678b8daa4917c604618c6fd995b` |
| `wzxp-0.49-linux-i686.run` | `16011cf00a0927364ed7cfa7f358ee4e91988f7b98ffabe083de8aadc22f9cf2` |
| `wzxp-0.49-linux-i686.zip` | `ed54bd3711bc133dff76d2f5b607ae72b36d38388e14e8e2cee5d0d203c3990f` |
| `WZXP-0.49-macOS-x86_64.dmg` | `94f02467878065de87c434a5aa4bbc1256e6b693ddb1ac731641e01e44aeb51c` |
| `WZXP-0.49-macOS-x86_64.zip` | `ea2a56871d8bcd42f2efdca6c1427ca85cbbac1049b5d2105f3851de1c3a1ff7` |

校验办法：Linux / macOS 把包和 `SHA256SUMS.txt` 放同一目录，`sha256sum -c SHA256SUMS.txt`（macOS 用 `shasum -a 256 -c`）；Windows 用 `certutil -hashfile 文件名 SHA256` 或 PowerShell 的 `Get-FileHash`。对不上说明下载中断或被改过，重下即可。

> 各平台进度不完全同步：Windows 版迭代最快；Linux 与 macOS 由同一套代码移植而来，界面层改动会滞后一轮 —— 例如「推理强度」「思考模式」目前只在 Windows 版里有。

1. 双击 `wzxp.exe`（XP 上会自动在后台拉起内置 TLS 桥，见第 3 节）。
2. 点侧栏 **设置**，填 API Key 与模型；Key 也会从环境变量 `DEEPSEEK_API_KEY` / `OPENAI_API_KEY` 读取。
3. 在输入框写问题，**Enter 发送 / Shift+Enter 换行**。模型可调用本机工具（需审批），助手回答支持 Markdown 渲染、选中复制。

命令行参数（全部可选）：

| 参数                  | 作用                                   |
| ------------------- | ------------------------------------ |
| `--config=<路径>`     | 指定配置文件，跳过自动查找                        |
| `--engine=<名字>`     | 引擎：`deepseek` / `openai` / `codex` … |
| `--workdir=<目录>`    | 会话默认工作目录，缺省为 `<exe 所在目录>\WORK`       |
| `--skills-dir=<目录>` | 技能目录                                 |
| `--memory-dir=<目录>` | 记忆根目录                                |
| `--mcp=<路径>`        | `.mcp.json` 路径                       |

程序是**单实例**的：重复双击不会开第二个进程，只会把已在运行的窗口恢复并前置；互斥体为 `WZX.SingleInstance.v1`，调试时需要多开请先关闭前一个。

## 2. 能做什么

| 能力           | 说明                                                                                                                                 |
| ------------ | ---------------------------------------------------------------------------------------------------------------------------------- |
| 多轮工具调用       | `tool_calls` → 执行 → 回灌 → 再请求，受步数/时长/token 约束（限制总开关默认关）                                                                             |
| 流式输出         | SSE 边收边显示，长回答可折叠、块内可滚动，流式期间界面不卡不闪                                                                                                  |
| 运行中插话        | 任务进行中仍可输入，回车作为插话交给当前回合；来不及的自动续成下一轮                                                                                                 |
| 回合用时         | 思考 / 工具用时直接显示在对应标签和卡片标题后，状态栏显示本轮用时、会话累计的输入 / 输出 token 与消耗速度（每 5 秒采一次，速度 = 本次累计 - 上次累计，单位 K tok/s；入 / 出都是整个会话的总值，随 session.json 落盘） |
| 顶栏状态         | 依次显示「思考中 N 秒 / 输出中 / 执行 <工具> / 就绪」，思考中每秒刷新已等待时长                                                                                    |
| 工具审批         | 写类工具执行前弹框：允许一次 / 本会话一律允许 / 拒绝；只读工具不问                                                                                               |
| 只读模式         | 一键拒绝所有写入类工具，顶栏有状态标记                                                                                                                |
| API Key 加密   | 落盘走 Windows DPAPI，密文绑定当前用户与本机；老明文配置保存时自动迁移                                                                                         |
| 会话管理         | 多会话独立历史与工作目录；右键重命名 / 归档 / 删除；重启回到上次选中的会话                                                                                           |
| 定时任务         | 到点自动跑提示词或本机命令，结果写进固定的「定时任务」会话，后台执行不打断当前对话；仅在程序运行时生效                                                                                |
| 技能           | `.wzxp\skills\<name>\skill.md` 按需加载；技能页支持从目录 / ZIP 安装                                                                                    |
| 三层记忆         | 全局记忆每轮注入；会话目的与结论按需查询；对话流水自动落盘                                                                                                      |
| MCP 客户端      | stdio 子进程 + JSON-RPC 2.0；默认不启用，设置页勾选后拉起                                                                                            |
| CDP 浏览器自动化   | 接管 Chrome/Edge 的调试端口，实现 eval / click / text / shot                                                                                 |
| Windows 原生工具 | 进程、注册表读取、磁盘、命令执行；探到 Python/Node 时额外注册 `python` / `node` 工具                                                                         |
| 运行环境检查       | 启动探 Python / Node.js / bash，缺了询问后把安装说明交给模型自己执行                                                                                     |
| 中英双语界面       | 自动跟随系统 / 固定中文 / 固定 English；四套配色、字体字号可调                                                                                             |

## 3. XP 与老系统：TLS 桥

XP SP3 的 SChannel 只支持 **TLS 1.0**，而现代 AI 接口要求 TLS 1.2 以上，直连会报 `错误 12157：安全通道建立失败`。程序的处理办法是**本机 TLS 桥**（`wxtlsbridge.exe`，Go 1.10.8 / 386 编译）：

- 系统主版本号 ≤ 5（2000/XP/2003）时，HTTPS 请求改为连 `http://127.0.0.1:18781`，目标写在 `X-Wx-Upstream` 头里，由桥用 Go 自己的 TLS 栈握手，**证书校验不跳过**（XP 上读不到系统证书库，桥靠内置根校验：DigiCert G2/CA/G3、ISRG X1、GlobalSign Root R46 共 5 张；新增引擎若是新 CA，需往 `bridge/certs.go` 补对应根并重编桥）。
- 桥按「exe 同目录 → `bridge\` → `..\bridge\` → exe 内嵌资源释放到 `%LOCALAPPDATA%\WZX\`」查找。**XP 上只拷一个 `wzxp.exe` 就能用**；首次释放约 3.5 MB，杀软可能拦一次，允许即可。
- 桥只监听回环，随主程序启动，父进程退出（含崩溃、被强杀）即退出，空闲 15 分钟自退。
- 消息流里出现「本次请求经本机 TLS 桥转发」即表示走了桥；`set WXD_TLS=always` 强制走桥、`WXD_TLS=never` 强制直连，默认 `auto`（只在 XP/2003 走桥）。

## 4. 配置与数据

配置与数据统一放在 exe 目录的 `.wzxp\` 子目录下（`wzxp.json`、`.mcp.json`、`skills`、`memory`）。exe 旁的老位置（平铺的 `wzxp.json` / `wzx.json` / `.mcp.json`、`skills`、`memory`）首次启动自动搬进 `.wzxp\`，老文件留着不动当备份；exe 外的老位置（当前目录、`%USERPROFILE%\.wzxp\`、`.wzx\`）仍然认、只读不迁。查找顺序均为：命令行显式参数 → exe 目录 `.wzxp\` → exe 目录老位置 → 当前目录 → 用户目录老位置。配置保存采用「读旧文件 → 覆盖已知键 → 写回」，手工加的未知键与中文原样保留。

```
wzxp.json                        配置（引擎/模型/Key/开关/上限/提示词/界面/审批/依赖…）
skills/<name>/skill.md           技能正文（YAML frontmatter：name/description/emoji/requires/os）
memory/global/memory.jsonl       跨会话全局记忆
memory/sessions/<id>/            会话元信息 session.json 与消息流水 messages.jsonl
memory/schedule.json             定时任务表（结果固定写入 session_id 指定的会话）
<workdir>/.wzxp/memo/<id>.jsonl  会话级目的、摘要与自动流水（旧的 .wzx/memo 仍会读取并自动迁入）
```

`memory/` 是运行时数据，删掉只丢历史，不影响启动。`memory.enabled=false` 只关闭全局记忆工具，历史对话照常读写。

**安全相关**：Key 用 DPAPI 加密后存 `api_key_enc`（密文换机器/换账户解不开，原密文会保留）；写类工具默认弹审批框；定时任务运行时审批自动放行——不要把会执行 `shell` 或写文件的提示词放进定时任务。

各项参数的含义、默认值与填错后果见 [`docs/设置项说明.md`](docs/设置项说明.md)；上下文折叠与拼接机制见 [`docs/上下文折叠说明.md`](docs/上下文折叠说明.md)、[`docs/上下文拼接说明.md`](docs/上下文拼接说明.md)。英文版：[settings.md](docs/settings.md)、[context-folding.md](docs/context-folding.md)、[context-assembly.md](docs/context-assembly.md)。

## 5. 界面速览

```
┌──────────────┬────────────────────────────────────────────┐
│ W  WZXP      │ [引擎·模型] [目录] [工作目的 ▾]              │ 顶栏
│ DOS·VBS·网页 │  助手回答（Markdown / 代码块 / 工具卡）      │
│ + 新对话     │  ───────────────────────────────────────── │
│ 设置         │  [只读模式][后台操作][清空][添加文件]        │ 工具行
│              │  [ 输入框：Enter 发送 / Shift+Enter 换行 ]  │
│ 会话列表     │  状态：引擎 · 目录 · 用量 · 上下文 · 缓存   │
└──────────────┴────────────────────────────────────────────┘
```

- 侧栏只有「新对话」「设置」两个按钮，可收起（`Ctrl+B`）；会话项右键重命名 / 归档 / 删除。
- 设置是一个八页签对话框：**设置 / 外观与语言 / 工具 / 技能 / 记忆 / MCP / 定时任务 / 工作目录**。
- 四套配色（Graphite / Sandstone 默认浅色 / Porcelain / Midnight）、界面与等宽字体、字号、语言均可调，改完立即生效并记住。
- 助手气泡与工具卡支持拖选复制、双击选中整条、右键复制；长内容折叠与内部滚动，展开收起不跳位。
- 侧栏品牌行右端的「关于」里有版本、打赏二维码与联系方式；点击邮箱可复制。

## 6. 构建

依赖：**Lazarus 4.8**（`lazbuild.exe`）、**FPC 3.2.2**，目标 `i386-win32`；只用 LCL + FCL，无需第三方包。

```bat
build.bat            :: 增量构建（需要 CRLF 行尾）
build.bat clean      :: 全量构建
```

```sh
./build-fpc.sh          # 纯 fpc 直编，增量
./build-fpc.sh clean    # 全量
```

路径可用 `FPC=... LAZARUS=... ./build-fpc.sh` 覆盖（`LAZARUS` 要写 Windows 风格路径）；不写时脚本会在 `C:/ D:/ E:/ F:/` 下找 `lazarus/fpc/3.2.2`。两条路径产物字节级一致。`version.res` 已随仓库提供，提供 exe「属性 → 详细信息」中的版本与产品信息；版本号一变，需要手工换成对应版本。

产物校验：`PE machine = 0x014c (i386)`、`Subsystem = 2 (Windows GUI)`；若出现 `.stab` / `.stabstr` 段说明误带了调试信息。

> 以上是 Windows 构建。Linux（GTK2）与 macOS（Cocoa）要先替换平台层：`uses Windows` 的单元、DPAPI 存密钥、注册表探测、XP 专用 TLS 桥都有对应替代，逐项清单见 [`docs/移植说明.md`](docs/移植说明.md)。这两个平台的构建脚本不在本仓库，预编译包见发行版页面。

构建配置踩过的坑，改配置前先扫一眼：

- LCL 路径必须写进响应文件（`lib/fpc.cfg`），直接放在命令行会被 fpc 当成相对路径；响应文件里用 `C:/lazarus` 这样的 Windows 路径，不要用 `/c/lazarus`。
- `-o` 后面不能有空格（要写 `-owzxp.exe`）；旧进程会锁住 exe，两个构建脚本都会先 `taskkill`。
- 图标资源故意不叫 `wzx.res`（`lazbuild` 每次构建都会重写同名 `.res` 并把 `MAINICON` 顶掉）；`version.res` 也不能交给 fpcres 生成 `VERSIONINFO`，得直接写二进制，且文件开头要留一条 32 字节空条目。
- 关调试信息要设 `<GenerateDebugInfo Value="False"/>` 并配 `<UseLineInfoUnit Value="False"/>`；Lazarus 4.8 没有 `dsNone`，写了会被当成 `dsAuto` 反而带上 `-g`。
- `build.bat` 必须是 CRLF 行尾，否则 cmd 会把 `rem` 行当命令执行、续行失效。`build-fpc.sh` 用 LF 无妨。

### 打包发布

安装包与便携 ZIP 由作者在本地生成，**打包脚本不随本仓库发布**（生成 exe 资源、拼 payload、调 NSIS 的那套工具留在作者机器上）。

| 文件 | 说明 |
| --- | --- |
| `WZXP-<版本>-Windows-x86_32-Setup.exe` | 安装程序（NSIS）。装到 `%LOCALAPPDATA%\Programs\WZXP`，按用户安装、不要管理员权限；建开始菜单项和桌面快捷方式（完成页可勾选），写卸载项；卸载时会问一句要不要删 `.wzxp`（配置 / 会话 / 记忆 / 技能） |
| `WZXP-<版本>-Windows-x86_32-portable.zip` | 解压即用，根目录 `WZXP-<版本>\`，内容与安装包 payload 完全一致 |

包内构成：`wzxp.exe`、`使用说明.txt`、`wzxp.example.json`、`docs\设置项说明.md`、初始技能库 `.wzxp\skills\`（即本仓库 `skills\` 下那五个技能）。**不带** `wzxp.json`——程序首次运行会自己生成默认配置。老系统用的 TLS 桥已经以 RCDATA 内嵌在 `wzxp.exe` 里，运行时按需释放到 `%LOCALAPPDATA%\WZX\`，所以只拷一个 exe 也能跑。

**本仓库的 README 不进发行包**：它含构建步骤与源码结构，装到用户机器上没用。用户向的说明是 `assets\使用说明.txt`，它也内嵌在 exe 的「关于 → 使用说明」里；用 `.txt` 而非 `.md`，是因为目标机器可能是 XP，那里 `.md` 没有关联程序，而 `.txt` 记事本就能开（文件带 UTF-8 BOM，否则记事本按 GBK 解会乱码）。

安装包**未做代码签名**：Windows 上首次运行会被 SmartScreen 提示「未知发布者」；macOS 上会被 Gatekeeper 拦一次（右键 →「打开」，或 `xattr -dr com.apple.quarantine`）。要彻底消掉得买对应平台的代码签名证书。各平台的预编译包见[发行版页面](https://gitee.com/null_341_8794/wzxp/releases)，也可以按上一节自行构建。

## 7. 源码结构

`src/` 下 30 个单元，按职责分组：

| 分组       | 单元                                                                            |
| -------- | ----------------------------------------------------------------------------- |
| 启动与装配    | `wzxp.lpr`、`wxmain`、`wxhub`、`wxsingle`                                        |
| 界面与绘图    | `wxui`、`wxchatview`、`wxdraw`、`wxtheme`、`wxdialogs`、`wxi18n`                   |
| 模型与上下文   | `wxagent`、`wxprovider`、`wxcontext`、`wxguard`、`wxtypes`、`wxjson`、`wxprompt`    |
| 工具与系统    | `wxtools`、`wxwintools`、`wxsysenv`、`wxbrowser`、`wxmcp`、`wxhttp`、`wxutil`       |
| 记忆、技能与配置 | `wxmemory`、`wxmemo`、`wxskills`、`wxschedule`、`wxsecret`、`wxworkdir`、`wxconfig` |

与原版的主要差异：不起本地 HTTP 服务（事件用 `QueueAsyncCall` 回主线程）；HTML 界面换成 LCL 自绘；六个网页弹窗合并为一个多页签对话框；工作目录默认 `<exe 目录>\WORK`；缺 Key 只警告不退出；全链路 UTF-8（GBK 只在 IO 边界转换）；多一种「模型压缩」上下文折叠方式。

开发期不碰真接口的假模型、调试配置见 [`mock/README.md`](mock/README.md)。

## 8. 已知限制

- 主开发平台是 Windows：新功能先上 Windows 版，Linux / macOS 由同一套代码移植、进度滞后一轮；两个平台的预编译包在发行版页面，源码本身要先做平台层改造才能在那边编，清单见 [`docs/移植说明.md`](docs/移植说明.md)。
- 换主题是逐控件按旧色板映射，不重建界面；手写的色值或第三方控件不会被换掉。
- GDI 渲染的中文在 125% 缩放下略糊（LCL 老问题），不影响功能。
- 定时任务没有后台服务：关闭程序即停，重新打开只补最近一次；跑的时候审批自动放行。
- 浏览器自动化需要本机有 Chrome 或 Edge，否则不注册 `browser_*` 工具。
- XP 默认走 TLS 桥；桥不可用时退回直连并放宽证书校验，会在对话区提示（新系统默认不放宽）。

## 9. 排错

| 现象                      | 处理                                                                  |
| ----------------------- | ------------------------------------------------------------------- |
| 启动只弹空窗口                 | 没配 Key：进设置页填，或设置环境变量                                                |
| 发送后立刻报错                 | Key 无效 / Base URL 错 / 模型名在该网关不存在；错误原文显示在对话区                         |
| 一直停在「已运行 N 秒」           | 网络问题或网关不支持流式；设置页关掉「流式」重试                                            |
| `shell` 总被拒             | 只读模式开着；点工具行「只读模式」关掉                                                 |
| 技能数显示 0                 | `.wzxp\skills\` 里没有技能；把技能目录放进去，或指定 `--skills-dir=`                  |
| 链接报 error code 5        | 上一次的 `wzxp.exe` 还在跑，`taskkill /f /im wzxp.exe` 后重编                  |
| 换了主题重启又回去               | 配置文件不可写（只读目录 / UAC），看状态条是否报保存失败                                     |
| 错误 12157（XP）            | 桥没起来、退回了直连；看提示后半句的路径 / 错误码，应急可把 `wxtlsbridge.exe` 放 exe 同目录         |
| 对话区提示「已放宽证书校验」          | XP 正常现象（无 SNI + 根库旧）；提示带对端证书主题可核对是否连对站点                             |
| Key 变空白 / 提示重填          | 换了账户或机器（DPAPI 绑定用户+机器），重填一次即可，原密文不会丢                                |
| 每条命令都弹确认                | 设置页取消「启用工具审批」或勾「自动审批」；也可点「本会话一律允许」                                  |
| 明明装了 Python/Node 却显示未安装 | 查找顺序：PATH → 注册表 PATH → 注册表安装信息 → 运行目录 → 默认目录；还不行把解释器放 exe 旁或加进 PATH |
| 版本号后有 `*`               | 解释器不是从 PATH 找到的，shell 里直接敲命令可能失败，按提示用完整路径                           |
| 重启后模型忘了之前的事             | 看记忆页：全局记忆空则模型没调 `memory_add`；会话摘要跟着工作目录走；会话流水默认按需查询                 |
| 想验证依赖提示框                | `set WXD_FAKE_MISSING=python,node` 后启动，假装这几样没装                      |

## 10. 支持项目

如果 WZXP 帮你省了时间，欢迎打赏支持开发；不打赏也照样能用，所有功能都不设门槛。

- **微信**：打开侧栏品牌行右端的「关于」窗口扫码，金额随意，纯属自愿。
- **海外 / PayPal**：`yuyico123@outlook.com`（「关于」窗口里点邮箱可一键复制）。

你的支持会用于继续维护支持更多系统兼容与 AI 接入能力。

---

## 更多资料

- [`docs/设置项说明.md`](docs/设置项说明.md)、[`docs/上下文折叠说明.md`](docs/上下文折叠说明.md)、[`docs/上下文拼接说明.md`](docs/上下文拼接说明.md) — 分项机制说明（中文）。
- [`docs/settings.md`](docs/settings.md)、[`docs/context-folding.md`](docs/context-folding.md)、[`docs/context-assembly.md`](docs/context-assembly.md) — the same three documents in English.
- [`docs/移植说明.md`](docs/移植说明.md) / [`docs/porting.md`](docs/porting.md) — macOS / Linux 移植方案（中英各一份）。
- [`mock/README.md`](mock/README.md)、[`mock/README.en.md`](mock/README.en.md) — 假模型与联调配置（中英各一份）。
