unit wxconfig;
{ 配置读写与落盘：
  wzxp.json 的读写。保存时采用「读旧文件 → 覆盖已知键 → 写回」的合并策略，
  这样配置文件里手工加的、本程序不认识的键不会丢。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, fpjson, wxutil, wxjson, wxguard, wxcontext, wxsecret, wxi18n,
  wxwintools;

type
  { 三态布尔：既区分 true/false，也区分「配置文件里没写」 }
  TOptBool = record
    Set_: Boolean;
    Val: Boolean;
  end;

  TEngineCfg = record
    Name: string;
    Model: string;
    APIKey: string;
    BaseURL: string;
    ContextWindow: Integer;
    { 密文解不开（配置从别的机器/账户拷来的）。此时 APIKey 为空，
      但保存时不能把原密文抹掉，否则用户换个账户打开一次就把 Key 弄丢了 }
    KeyBroken: Boolean;
  end;
  TEngineCfgArr = array of TEngineCfg;

  TConfigFile = record
    Path: string;
    EngineType: string;
    Engines: TEngineCfgArr;
    Stream: TOptBool;
    System: string;            // 中文系统提示词
    SystemEn: string;          // 英文系统提示词（界面切到英文时用它）
    SkillsEnabled: TOptBool;
    SkillsDisabled: TStrArr;
    MemoryEnabled: TOptBool;
    AutoMemo: TOptBool;      // 每轮结束自动往本会话摘要追加一条对话流水（默认开）
    { true（默认）= 会话流水 / 结论（SESSION PURPOSE / MEMO / LOG）不注入
      system，模型需要时用 memo_list 查；false = 每轮拼进 system 尾部。
      只管会话级摘要：全局记忆由 THub.CtxPromptFor 每轮注入，不受它影响。
      按需模式让 messages[0] 逐轮保持字节一致，前缀缓存才复用地起来。 }
    MemoOnDemand: TOptBool;
    MCPEnabled: TOptBool;
    MCPDisabled: TStrArr;
    ReadOnly: TOptBool;
    { 放宽 TLS 证书校验（配置键 tls_relaxed，默认 false/关闭）。
      打开后直连遇到证书错误会自动忽略再试；默认关闭，出问题优先走 TLS 桥。 }
    TlsRelaxed: TOptBool;
    { 工具执行超时（秒）。0 = 用内置默认（脚本/命令 90 / 装包 300）。
      只从配置文件读，设置界面不放这一项，避免把高级参数摆到前台。 }
    ToolTimeoutSec: Integer;
    DepTimeoutSec: Integer;
    { 网络错误自动重试。0 = 用内置默认（延时 10 秒 / 3 次）。
      只从配置文件读，界面不摆这两项。NetRetryTimes 负数 = 关闭自动重试。 }
    NetRetryDelaySec: Integer;
    NetRetryTimes: Integer;
    MaxSteps: Integer;
    TurnWall: Integer;
    RepeatStop: Integer;
    StaleStop: Integer;
    TokenPct: Integer;
    { 单轮 token 上限（绝对值）：0 = 不设，按「窗口 × TokenPct%」算 }
    TurnCap: Integer;
    { 上下文折叠方式：'local' = 本地摘要（默认，老行为），'model' = 先让模型
      压缩汇总再一次性折叠。空串按 model 处理，见 wxcontext.FoldModeOf。 }
    FoldMode: string;
    { 推理强度。空串 = 不往请求体里加 reasoning_effort，走服务端默认；
      low / medium / high 等值原样透传，网关不认就由它自己报错。 }
    ReasoningEffort: string;
    { 思考开关。未设置 = 不发字段（按模型默认）；设置后发 enable_thinking。
      纯思考模型（如 QwQ / -thinking）无法关闭，由服务端自己决定。 }
    EnableThinking: TOptBool;
    { 一次性折叠掉多少比例（百分比，20~80，默认 50）。0 = 用默认值 }
    FoldPct: Integer;
    { 对话 token 最大上限：整段对话可累计消耗的 token，0 = 用默认值 }
    TokenCap: Integer;
    Theme: string;          // UI 风格：graphite / sandstone / porcelain / midnight
    { 字体：界面 / 等宽两套字体名，界面基准字号，对话区正文字号。
      留空或 0 表示用内置默认（Microsoft YaHei / Consolas / 9 / 10）。 }
    UiFont: string;
    UiFontSize: Integer;
    MonoFont: string;
    ChatFontSize: Integer;
    { 界面语言：auto / zh / en（auto = 跟随系统）。只管界面字，不动提示词 }
    Lang: string;
    { 上次选中的会话 ID。重启后按它恢复，找不到（被删了/换了机器）才退回最新的一个 }
    LastSession: string;
    { 浏览器 exe 的手动指定路径。空 = 自动探测（固定目录 → 注册表 App Paths）。
      给精简系统或装在不常见位置的情况留一个口子 }
    BrowserExe: string;
    { 左侧栏是否显示（默认显示）。收起后主区能多出 245px，状态记在配置里，
      下次启动还是收起的样子 }
    SidebarVisible: TOptBool;
    { 关窗后是否缩到托盘继续运行（托盘右键复选框）。默认 true，
      用户切过之后写进配置，下次启动沿用。 }
    KeepInTray: TOptBool;
    Guard: TOptBool;
    GuardNoBudget: TOptBool;
    GuardNoRepeat: TOptBool;
    GuardNoStale: TOptBool;
    Approval: TOptBool;      // 工具审批：执行写操作/命令前先确认（默认开）
    ApprovalAuto: TOptBool;  // 自动审批：不弹框，直接放行
    CheckPython: TOptBool;   // 启动时检查 Python（默认开）
    CheckNode: TOptBool;     // 启动时检查 Node.js（默认开）
    CheckBash: TOptBool;     // 启动时检查 bash（默认开；Windows 上一般来自 Git for Windows）
    { 图片上传总开关（配置 image.enabled，默认关）。
      关掉之后「截图」「读取图片」两个工具干脆不注册，模型也收不到图 ——
      有些网关按图片张数计费，或者公司代理压根不让过 base64 大包，
      用户需要能一键把这个能力拿掉，而不是每次寄希望于模型自己别用。 }
    ImageEnabled: TOptBool;
    { 单张图片上限（KB，配置 image.max_kb，默认 300）。
      超了就在本地压到上限以内再发（缩尺寸 + 降 JPEG 质量），
      不是直接拒绝 —— 用户随手截一张 4K 屏就是几 MB，
      直接拒绝等于这个功能不可用。0 或越界由 wxvision.SanitizeVisionKB 兜。 }
    ImageMaxKB: Integer;
    { 视觉能力手动指派（配置 image.vision）：''/'auto' = 自动判断，
      'yes' = 强制当作支持，'no' = 强制当作不支持。
      自动判断总有判错的时候（新模型、私有部署改了名字、网关自建），
      这条是给用户的出口：不用等程序升级，改一个字就能用。 }
    ImageVision: string;
    { 工具拿到的图要不要摆进对话区（配置 image.show_screenshot / show_read_image）。
      默认都关：图主要是喂给模型的，界面上再摊一排只会占地方；
      想看的时候单独打开，两个开关分开是因为「截图」和「读图」的频次差很多。 }
    ImageShowShot: TOptBool;
    ImageShowRead: TOptBool;
  end;

function NewOptBool(b: Boolean): TOptBool;
function OptBoolOf(const o: TOptBool; def: Boolean): Boolean;
function NewConfig: TConfigFile;
{ 配置缺失/损坏时用的全新配置：引擎表按内置默认表铺满，不只有 deepseek }
function NewDefaultConfig: TConfigFile;

{ 找配置文件：显式指定 > exe 同目录 > 当前目录 > 用户目录 }
function FindConfigPath(const explicit: string): string;
{ 一份都没找到时，决定以后写哪：exe 同目录优先（便携） }
function DefaultConfigPath: string;

function LoadConfig(const path: string; out cfg: TConfigFile; out err: string): Boolean;
function SaveConfig(const cfg: TConfigFile; out err: string): Boolean;

function EngineIndex(const cfg: TConfigFile; const name: string): Integer;
function EngineGet(const cfg: TConfigFile; const name: string): TEngineCfg;
procedure EnginePut(var cfg: TConfigFile; const e: TEngineCfg);
function EngineNames(const cfg: TConfigFile): TStrArr;
function DefaultBaseURL(const engine: string): string;
function DefaultModelFor(const engine: string): string;
function GuardConfigFrom(const cfg: TConfigFile): TGuardConfig;

implementation

function NewOptBool(b: Boolean): TOptBool;
begin
  Result.Set_ := True;
  Result.Val := b;
end;

function OptBoolOf(const o: TOptBool; def: Boolean): Boolean;
begin
  if o.Set_ then
    Result := o.Val
  else
    Result := def;
end;

function NewConfig: TConfigFile;
begin
  Result.Path := '';
  Result.EngineType := '';
  SetLength(Result.Engines, 0);
  Result.Stream.Set_ := False;
  Result.Stream.Val := False;
  Result.System := '';
  Result.SystemEn := '';
  Result.SkillsEnabled.Set_ := False;
  Result.SkillsEnabled.Val := False;
  SetLength(Result.SkillsDisabled, 0);
  Result.MemoryEnabled.Set_ := False;
  Result.MemoryEnabled.Val := False;
  Result.AutoMemo.Set_ := False;
  Result.AutoMemo.Val := False;
  Result.MemoOnDemand.Set_ := False;
  Result.MemoOnDemand.Val := True;
  Result.MCPEnabled.Set_ := False;
  Result.MCPEnabled.Val := False;
  SetLength(Result.MCPDisabled, 0);
  Result.ReadOnly.Set_ := False;
  Result.ReadOnly.Val := False;
  Result.TlsRelaxed.Set_ := False;
  Result.TlsRelaxed.Val := False;
  Result.ToolTimeoutSec := 0;
  Result.DepTimeoutSec := 0;
  Result.MaxSteps := 0;
  Result.TurnWall := 0;
  Result.RepeatStop := 0;
  Result.StaleStop := 0;
  Result.TokenPct := 0;
  Result.TurnCap := 0;
  Result.FoldMode := '';
  Result.ReasoningEffort := '';
  Result.EnableThinking.Set_ := False;
  Result.EnableThinking.Val := False;
  Result.FoldPct := 0;
  Result.TokenCap := 0;
  Result.UiFont := '';
  Result.UiFontSize := 0;
  Result.MonoFont := '';
  Result.ChatFontSize := 0;
  Result.Lang := '';
  Result.LastSession := '';
  Result.BrowserExe := '';
  Result.SidebarVisible.Set_ := False;
  Result.SidebarVisible.Val := True;
  Result.KeepInTray.Set_ := False;
  Result.KeepInTray.Val := True;
  Result.Guard.Set_ := False;
  Result.Guard.Val := False;
  Result.GuardNoBudget.Set_ := False;
  Result.GuardNoBudget.Val := False;
  Result.GuardNoRepeat.Set_ := False;
  Result.GuardNoRepeat.Val := False;
  Result.GuardNoStale.Set_ := False;
  Result.GuardNoStale.Val := False;
  Result.Approval.Set_ := False;
  Result.Approval.Val := False;
  Result.ApprovalAuto.Set_ := False;
  Result.ApprovalAuto.Val := False;
  Result.CheckPython.Set_ := False;
  Result.CheckPython.Val := False;
  Result.CheckNode.Set_ := False;
  Result.CheckNode.Val := False;
  Result.CheckBash.Set_ := False;
  Result.CheckBash.Val := False;
  Result.ImageEnabled.Set_ := False;
  { 默认关：看图会改变每一次请求的体积，还牵着「模型到底支不支持」这种
    判不准的事。让用户明确打开一次，比默认开着再让他去关要体面。 }
  Result.ImageEnabled.Val := False;
  { 0 = 「没配」，取默认 300KB。真写进文件的 0 也会被当成默认值 }
  Result.ImageMaxKB := 0;
  Result.ImageVision := '';
  Result.ImageShowShot.Set_ := False;
  Result.ImageShowShot.Val := False;
  Result.ImageShowRead.Set_ := False;
  Result.ImageShowRead.Val := False;
end;

function NewDefaultConfig: TConfigFile;
const
  { 与 wzxp.example.json 的 engines 表一致。mock 是联调专用的，不预置。 }
  DefaultEngines: array[0..8] of string = (
    'deepseek', 'openai', 'codex', 'openrouter', 'kimi',
    'mimo', 'qwen', 'google', 'vertex_ai');
var
  i: Integer;
  e: TEngineCfg;
begin
  Result := NewConfig;
  { 首次生成配置文件时把超时默认值写进去，用户改起来直观；
    NewConfig 里保持 0，这样已有配置缺键时仍走内置默认，不会被悄悄改写 }
  Result.ToolTimeoutSec := defaultToolTimeoutSec;
  Result.DepTimeoutSec := defaultDepTimeoutSec;
  Result.NetRetryDelaySec := 10;
  Result.NetRetryTimes := 3;
  Result.TlsRelaxed := NewOptBool(False);   // 默认关闭，显式写进首次生成的配置
  for i := Low(DefaultEngines) to High(DefaultEngines) do
  begin
    e.Name := DefaultEngines[i];
    e.Model := DefaultModelFor(e.Name);
    e.BaseURL := DefaultBaseURL(e.Name);
    e.APIKey := '';
    e.KeyBroken := False;
    e.ContextWindow := 0;
    { 与示例配置一致：这三家给出已知的真实窗口，其余按 0（运行时用内置兜底） }
    if e.Name = 'deepseek' then
      e.ContextWindow := 1048576
    else if (e.Name = 'mimo') or (e.Name = 'qwen') then
      e.ContextWindow := 1000000;
    EnginePut(Result, e);
  end;
end;

function ExeDirPath: string;
begin
  Result := ExeDir;
end;

function FindConfigPath(const explicit: string): string;
var
  cands: array[0..3] of string;
  i: Integer;
  home, dataDir, newPath, legacy, content: string;
begin
  if explicit <> '' then
    Exit(explicit);
  { 配置统一放在 exe 目录的 .wzxp\ 子目录里。老位置（exe 同目录平铺、
    用户目录 .wzxp / .wzx）仍然认，exe 旁的那份首次启动自动搬进 .wzxp；
    exe 外的老位置只读不迁，免得把别的目录里的配置悄悄挪走。 }
  dataDir := PathJoin(ExeDirPath, '.wzxp');
  newPath := PathJoin(dataDir, 'wzxp.json');
  if FileExistsU(newPath) then
    Exit(newPath);
  legacy := PathJoin(ExeDirPath, 'wzxp.json');
  if not FileExistsU(legacy) then
    legacy := PathJoin(ExeDirPath, 'wzx.json');
  if FileExistsU(legacy) then
  begin
    content := ReadFileText(legacy);
    if (content <> '') and EnsureDir(dataDir) and WriteFileText(newPath, content) then
      Exit(newPath);
    Exit(legacy);       // 搬不动（只读目录等）：继续用老位置
  end;
  home := SysUtils.GetEnvironmentVariable('USERPROFILE');
  cands[0] := PathJoin(SysUtils.GetCurrentDir, 'wzxp.json');
  cands[1] := PathJoin(SysUtils.GetCurrentDir, 'wzx.json');
  cands[2] := PathJoin(PathJoin(home, '.wzxp'), 'wzxp.json');
  cands[3] := PathJoin(PathJoin(home, '.wzx'), 'wzx.json');
  for i := 0 to High(cands) do
    if (cands[i] <> '') and FileExistsU(cands[i]) then
      Exit(cands[i]);
  Result := '';
end;

function DefaultConfigPath: string;
var
  dataDir: string;
begin
  dataDir := PathJoin(ExeDirPath, '.wzxp');
  EnsureDir(dataDir);
  Result := PathJoin(dataDir, 'wzxp.json');
  if Result = 'wzxp.json' then
    Result := PathJoin(SysUtils.GetCurrentDir, 'wzxp.json');
end;

function DefaultBaseURL(const engine: string): string;
begin
  if engine = 'deepseek' then
    Result := 'https://api.deepseek.com'
  else if (engine = 'openai') or (engine = 'codex') then
    Result := 'https://api.openai.com/v1'
  else if engine = 'openrouter' then
    Result := 'https://openrouter.ai/api/v1'
  else if engine = 'kimi' then
    Result := 'https://api.moonshot.cn/v1'
  else if engine = 'mimo' then
    Result := 'https://api.xiaomimimo.com/v1'
  else if engine = 'qwen' then
    Result := 'https://token-plan.maas.qianwenaiapi.com/compatible-mode/v1'
  else if engine = 'google' then
    Result := 'https://generativelanguage.googleapis.com/v1beta/openai'
  else if engine = 'vertex_ai' then
    Result := 'https://aiplatform.googleapis.com/v1/publishers/google'
  else if engine = 'mock' then
    Result := 'http://127.0.0.1:8799/v1'
  else
    Result := 'https://api.deepseek.com';
end;

function DefaultModelFor(const engine: string): string;
begin
  if engine = 'mock' then
    Result := 'mock-chat'
  else if engine = 'qwen' then
    Result := 'auto'
  else if engine = 'mimo' then
    Result := 'mimo-v2.6-flash'
  else if engine = 'vertex_ai' then
    Result := 'gemini-2.5-flash'
  else if engine = 'google' then
    Result := 'gemini-1.5-pro'
  else if engine = 'codex' then
    Result := 'gpt-5.2'
  else if (engine = 'openai') then
    Result := 'gpt-4o'
  else if engine = 'openrouter' then
    Result := 'anthropic/claude-3.5-sonnet'
  else if engine = 'kimi' then
    Result := 'kimi-k2.5'
  else if engine = 'deepseek' then
    Result := 'deepseek-flash'
  else
    Result := 'deepseek-chat';  // 未知引擎的兜底
end;

function EngineIndex(const cfg: TConfigFile; const name: string): Integer;
var
  i: Integer;
begin
  for i := 0 to High(cfg.Engines) do
    if cfg.Engines[i].Name = name then
      Exit(i);
  Result := -1;
end;

function EngineGet(const cfg: TConfigFile; const name: string): TEngineCfg;
var
  i: Integer;
begin
  Result.Name := name;
  Result.Model := '';
  Result.APIKey := '';
  Result.BaseURL := '';
  Result.ContextWindow := 0;
  i := EngineIndex(cfg, name);
  if i >= 0 then
    Result := cfg.Engines[i];
end;

procedure EnginePut(var cfg: TConfigFile; const e: TEngineCfg);
var
  i: Integer;
begin
  i := EngineIndex(cfg, e.Name);
  if i < 0 then
  begin
    SetLength(cfg.Engines, Length(cfg.Engines) + 1);
    cfg.Engines[High(cfg.Engines)] := e;
  end
  else
    cfg.Engines[i] := e;
end;

function EngineNames(const cfg: TConfigFile): TStrArr;
var
  i: Integer;
begin
  SetLength(Result, Length(cfg.Engines));
  for i := 0 to High(cfg.Engines) do
    Result[i] := cfg.Engines[i].Name;
end;

{ ---------------- 读 ---------------- }

function StrArrOf(A: TJSONArray): TStrArr;
var
  i: Integer;
begin
  SetLength(Result, 0);
  if A = nil then
    Exit;
  for i := 0 to A.Count - 1 do
    if A.Items[i].JSONType = jtString then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := A.Items[i].AsString;
    end;
end;

function HasKey(o: TJSONObject; const k: string): Boolean;
begin
  Result := (o <> nil) and (o.Find(k) <> nil);
end;

function LoadConfig(const path: string; out cfg: TConfigFile; out err: string): Boolean;
var
  raw: string;
  d: TJSONData;
  o, en, sub: TJSONObject;
  a: TJSONArray;
  i: Integer;
  e: TEngineCfg;
  x: TJSONData;
begin
  Result := False;
  err := '';
  cfg := NewConfig;
  cfg.Path := path;
  if (path = '') or (not FileExistsU(path)) then
  begin
    err := Tr('配置文件不存在', 'Config file not found');
    Exit;
  end;
  raw := ReadFileText(path);
  d := JSONTryParse(raw);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    d.Free;
    err := Tr('配置文件不是合法 JSON', 'Config file is not valid JSON');
    Exit;
  end;
  o := TJSONObject(d);
  try
    if HasKey(o, 'engine_type') then
      cfg.EngineType := JStr(o, 'engine_type');
    if HasKey(o, 'stream') then
      cfg.Stream := NewOptBool(JBool(o, 'stream', True));
    if HasKey(o, 'system') then
      cfg.System := JStr(o, 'system');
    if HasKey(o, 'system_en') then
      cfg.SystemEn := JStr(o, 'system_en');
    if HasKey(o, 'ui_theme') then
      cfg.Theme := JStr(o, 'ui_theme');
    if HasKey(o, 'ui_font') then
      cfg.UiFont := JStr(o, 'ui_font');
    cfg.UiFontSize := JInt(o, 'ui_font_size', 0);
    if HasKey(o, 'mono_font') then
      cfg.MonoFont := JStr(o, 'mono_font');
    cfg.ChatFontSize := JInt(o, 'chat_font_size', 0);
    if HasKey(o, 'ui_lang') then
      cfg.Lang := JStr(o, 'ui_lang');
    if HasKey(o, 'last_session') then
      cfg.LastSession := TrimU(JStr(o, 'last_session'));
    if HasKey(o, 'browser_exe') then
      cfg.BrowserExe := TrimU(JStr(o, 'browser_exe'));
    { ui_sidebar 缺省 = 显示；只有显式写了 false 才收起 }
    if HasKey(o, 'ui_sidebar') then
      cfg.SidebarVisible := NewOptBool(JBool(o, 'ui_sidebar', True));
    { ui_tray_keep 缺省 = true（关窗缩托盘继续跑） }
    if HasKey(o, 'ui_tray_keep') then
      cfg.KeepInTray := NewOptBool(JBool(o, 'ui_tray_keep', True));
    if HasKey(o, 'read_only') then
      cfg.ReadOnly := NewOptBool(JBool(o, 'read_only', False));
    if HasKey(o, 'tls_relaxed') then
      cfg.TlsRelaxed := NewOptBool(JBool(o, 'tls_relaxed', False));
    cfg.ToolTimeoutSec := JInt(o, 'tool_timeout_sec', 0);
    cfg.DepTimeoutSec := JInt(o, 'dep_timeout_sec', 0);
    cfg.NetRetryDelaySec := JInt(o, 'net_retry_delay_seconds', 0);
    cfg.NetRetryTimes := JInt(o, 'net_retry_times', 0);
    cfg.MaxSteps := JInt(o, 'max_steps', 0);
    cfg.TurnWall := JInt(o, 'turn_wall_seconds', 0);
    cfg.RepeatStop := JInt(o, 'repeat_stop', 0);
    cfg.StaleStop := JInt(o, 'stale_stop', 0);
    cfg.TokenPct := JInt(o, 'turn_token_percent', 0);
    { 单轮 token 上限（绝对值）。键名没用 turn_token_cap —— 那个是更早的
      「单轮绝对上限」的老键，下面还留着它的迁移分支，撞名会读串。 }
    cfg.TurnCap := JInt(o, 'turn_token_limit', 0);
    { 折叠方式与折叠比例。都没写过 = 本地摘要 + 50%，与老版本行为一致 }
    if HasKey(o, 'fold_mode') then
      cfg.FoldMode := TrimU(JStr(o, 'fold_mode'));
    cfg.ReasoningEffort := TrimU(JStr(o, 'reasoning_effort'));
    if HasKey(o, 'enable_thinking') then
      cfg.EnableThinking := NewOptBool(JBool(o, 'enable_thinking', True));
    cfg.FoldPct := JInt(o, 'fold_percent', 0);
    { 老键 turn_token_cap 当时是「单轮 token 绝对上限」，默认 1000 万（＝不限）。
      现在这个数改叫「对话 token 最大上限」，管的是整段对话的累计量。
      老键里正好等于旧默认 1000 万的，迁移时当成没设，落到新默认（50M）；
      其它数值原样搬过来。键已经换成 conv_token_cap，不会再被这层重写。 }
    if HasKey(o, 'conv_token_cap') then
      cfg.TokenCap := JInt(o, 'conv_token_cap', 0)
    else
    begin
      cfg.TokenCap := JInt(o, 'turn_token_cap', 0);
      if cfg.TokenCap = 10000000 then
        cfg.TokenCap := 0;
    end;
    if HasKey(o, 'guard_enabled') then
      cfg.Guard := NewOptBool(JBool(o, 'guard_enabled', False));
    if HasKey(o, 'guard_no_budget') then
      cfg.GuardNoBudget := NewOptBool(JBool(o, 'guard_no_budget', False));
    if HasKey(o, 'guard_no_repeat') then
      cfg.GuardNoRepeat := NewOptBool(JBool(o, 'guard_no_repeat', False));
    if HasKey(o, 'guard_no_stale') then
      cfg.GuardNoStale := NewOptBool(JBool(o, 'guard_no_stale', False));

    // 注意：JObj / JArr 返回的是树里的引用，不能 Free（随 o 一起释放）
    en := JObj(o, 'engines');
    if en <> nil then
      for i := 0 to en.Count - 1 do
      begin
        x := en.Items[i];
        if (x = nil) or (x.JSONType <> jtObject) then
          Continue;
        e.Name := en.Names[i];
        e.Model := JStr(TJSONObject(x), 'model');
        e.APIKey := '';
        e.KeyBroken := False;
        if HasKey(TJSONObject(x), 'api_key_enc') then
        begin
          // 新格式：DPAPI 密文。解不开只记一笔，不清数据库里的东西
          if not SecretDecrypt(JStr(TJSONObject(x), 'api_key_enc'), e.APIKey) then
          begin
            e.KeyBroken := True;
            e.APIKey := '';
          end;
        end
        else
          // 老配置的明文 Key：先照用，下次保存时自动换成密文
          e.APIKey := JStr(TJSONObject(x), 'api_key');
        e.BaseURL := JStr(TJSONObject(x), 'base_url');
        e.ContextWindow := JInt(TJSONObject(x), 'context_window', 0);
        EnginePut(cfg, e);
      end;

    sub := JObj(o, 'skills');
    if sub <> nil then
    begin
      if HasKey(sub, 'enabled') then
        { 缺省关闭：技能要用户自己在设置页打开，避免没配置时默认就往请求里塞技能清单 }
        cfg.SkillsEnabled := NewOptBool(JBool(sub, 'enabled', False));
      a := JArr(sub, 'disabled');
      if a <> nil then
        cfg.SkillsDisabled := StrArrOf(a);
    end;

    sub := JObj(o, 'memory');
    if sub <> nil then
    begin
      if HasKey(sub, 'enabled') then
        cfg.MemoryEnabled := NewOptBool(JBool(sub, 'enabled', True));
      if HasKey(sub, 'auto_log') then
        cfg.AutoMemo := NewOptBool(JBool(sub, 'auto_log', True));
      if HasKey(sub, 'on_demand') then
        cfg.MemoOnDemand := NewOptBool(JBool(sub, 'on_demand', True));
    end;

    sub := JObj(o, 'approval');
    if sub <> nil then
    begin
      if HasKey(sub, 'enabled') then
        cfg.Approval := NewOptBool(JBool(sub, 'enabled', True));
      if HasKey(sub, 'auto') then
        cfg.ApprovalAuto := NewOptBool(JBool(sub, 'auto', False));
    end;

    sub := JObj(o, 'deps');
    if sub <> nil then
    begin
      if HasKey(sub, 'check_python') then
        cfg.CheckPython := NewOptBool(JBool(sub, 'check_python', True));
      if HasKey(sub, 'check_node') then
        cfg.CheckNode := NewOptBool(JBool(sub, 'check_node', True));
      if HasKey(sub, 'check_bash') then
        cfg.CheckBash := NewOptBool(JBool(sub, 'check_bash', True));
    end;

    sub := JObj(o, 'image');
    if sub <> nil then
    begin
      if HasKey(sub, 'enabled') then
        cfg.ImageEnabled := NewOptBool(JBool(sub, 'enabled', False));
      if HasKey(sub, 'max_kb') then
        cfg.ImageMaxKB := JInt(sub, 'max_kb', 0);
      if HasKey(sub, 'vision') then
        cfg.ImageVision := JStr(sub, 'vision');
      if HasKey(sub, 'show_screenshot') then
        cfg.ImageShowShot := NewOptBool(JBool(sub, 'show_screenshot', False));
      if HasKey(sub, 'show_read_image') then
        cfg.ImageShowRead := NewOptBool(JBool(sub, 'show_read_image', False));
    end;

    sub := JObj(o, 'mcp');
    if sub <> nil then
    begin
      if HasKey(sub, 'enabled') then
        cfg.MCPEnabled := NewOptBool(JBool(sub, 'enabled', False));
      a := JArr(sub, 'disabled');
      if a <> nil then
        cfg.MCPDisabled := StrArrOf(a);
    end;

    Result := True;
  finally
    o.Free;
  end;
end;

{ ---------------- 写 ---------------- }

procedure SetStr(o: TJSONObject; const k, v: string);
var
  x: TJSONData;
begin
  x := o.Find(k);
  if x <> nil then
    o.Delete(k);
  o.Add(k, v);
end;

procedure SetInt(o: TJSONObject; const k: string; v: Integer);
var
  x: TJSONData;
begin
  x := o.Find(k);
  if x <> nil then
    o.Delete(k);
  o.Add(k, v);
end;

procedure SetBool(o: TJSONObject; const k: string; v: Boolean);
var
  x: TJSONData;
begin
  x := o.Find(k);
  if x <> nil then
    o.Delete(k);
  o.Add(k, v);
end;

function SubObj(o: TJSONObject; const k: string): TJSONObject;
var
  x: TJSONData;
begin
  x := o.Find(k);
  if (x <> nil) and (x.JSONType = jtObject) then
    Exit(TJSONObject(x));
  if x <> nil then
    o.Delete(k);
  Result := TJSONObject.Create;
  o.Add(k, Result);
end;

function SaveConfig(const cfg: TConfigFile; out err: string): Boolean;
var
  path, raw, outText: string;
  root: TJSONObject;
  d: TJSONData;
  en, sub: TJSONObject;
  a: TJSONArray;
  i: Integer;
  enc: string;
begin
  Result := False;
  err := '';
  path := cfg.Path;
  if path = '' then
    path := DefaultConfigPath;

  root := nil;
  if FileExistsU(path) then
  begin
    raw := ReadFileText(path);
    d := JSONTryParse(raw);
    if (d <> nil) and (d.JSONType = jtObject) then
      root := TJSONObject(d)
    else
      d.Free;
  end;
  if root = nil then
    root := TJSONObject.Create;
  try
    if cfg.EngineType <> '' then
      SetStr(root, 'engine_type', cfg.EngineType)
    else
      SetStr(root, 'engine_type', 'deepseek');

    en := SubObj(root, 'engines');
    for i := 0 to High(cfg.Engines) do
    begin
      sub := SubObj(en, cfg.Engines[i].Name);
      if cfg.Engines[i].Model <> '' then
        SetStr(sub, 'model', cfg.Engines[i].Model);
      if cfg.Engines[i].BaseURL <> '' then
        SetStr(sub, 'base_url', cfg.Engines[i].BaseURL);
      if cfg.Engines[i].APIKey <> '' then
      begin
        enc := SecretEncrypt(cfg.Engines[i].APIKey);
        if enc <> '' then
        begin
          SetStr(sub, 'api_key_enc', enc);
          // 迁移：明文不再留。老版本读到 api_key_enc 会当没填，所以两边永不共存
          if sub.Find('api_key') <> nil then
            sub.Delete('api_key');
        end
        else
          // DPAPI 不可用（理论上不会）时退回明文，至少还能用
          SetStr(sub, 'api_key', cfg.Engines[i].APIKey);
      end
      else if not cfg.Engines[i].KeyBroken then
      begin
        // 用户主动清空 Key：连密文一起删
        if sub.Find('api_key_enc') <> nil then
          sub.Delete('api_key_enc');
        if sub.Find('api_key') <> nil then
          sub.Delete('api_key');
      end;
      // KeyBroken 且 APIKey 为空：保持原样，别把解不开的密文抹掉
      if cfg.Engines[i].ContextWindow > 0 then
        SetInt(sub, 'context_window', cfg.Engines[i].ContextWindow);
    end;

    if cfg.Stream.Set_ then
      SetBool(root, 'stream', cfg.Stream.Val);
    if cfg.System <> '' then
      SetStr(root, 'system', cfg.System);
    if cfg.SystemEn <> '' then
      SetStr(root, 'system_en', cfg.SystemEn);
    if cfg.Theme <> '' then
      SetStr(root, 'ui_theme', cfg.Theme);
    if cfg.UiFont <> '' then
      SetStr(root, 'ui_font', cfg.UiFont);
    if cfg.UiFontSize > 0 then
      SetInt(root, 'ui_font_size', cfg.UiFontSize);
    if cfg.MonoFont <> '' then
      SetStr(root, 'mono_font', cfg.MonoFont);
    if cfg.ChatFontSize > 0 then
      SetInt(root, 'chat_font_size', cfg.ChatFontSize);
    { 空 = 跟随系统。写空串会被当成非法值，所以没设就删键 }
    if cfg.Lang <> '' then
      SetStr(root, 'ui_lang', cfg.Lang)
    else if root.Find('ui_lang') <> nil then
      root.Delete('ui_lang');
    { 上次选中的会话：空串则删键，下次启动退回「最新一个」 }
    if cfg.LastSession <> '' then
      SetStr(root, 'last_session', cfg.LastSession)
    else if root.Find('last_session') <> nil then
      root.Delete('last_session');
    { 浏览器路径同理：空串删键，回到自动探测 }
    if cfg.BrowserExe <> '' then
      SetStr(root, 'browser_exe', cfg.BrowserExe)
    else if root.Find('browser_exe') <> nil then
      root.Delete('browser_exe');
    if cfg.ReadOnly.Set_ then
      SetBool(root, 'read_only', cfg.ReadOnly.Val);
    if cfg.TlsRelaxed.Set_ then
      SetBool(root, 'tls_relaxed', cfg.TlsRelaxed.Val)
    else if root.Find('tls_relaxed') <> nil then
      root.Delete('tls_relaxed');
    { 侧栏可见性：只在用户真的切过之后才写，没切过就保持默认（显示） }
    if cfg.SidebarVisible.Set_ then
      SetBool(root, 'ui_sidebar', cfg.SidebarVisible.Val)
    else if root.Find('ui_sidebar') <> nil then
      root.Delete('ui_sidebar');
    { 托盘开关：只在用户真的切过之后才写，没切过保持默认 }
    if cfg.KeepInTray.Set_ then
      SetBool(root, 'ui_tray_keep', cfg.KeepInTray.Val)
    else if root.Find('ui_tray_keep') <> nil then
      root.Delete('ui_tray_keep');
    if cfg.ToolTimeoutSec > 0 then
      SetInt(root, 'tool_timeout_sec', cfg.ToolTimeoutSec);
    if cfg.DepTimeoutSec > 0 then
      SetInt(root, 'dep_timeout_sec', cfg.DepTimeoutSec);
    { 0 = 没写（用默认）：合并模式下要删掉旧键，否则关掉一次后改回 0
      仍留着旧值，跟「0 就是没写」的约定不符。负数 = 关闭，要持久化。 }
    if cfg.NetRetryDelaySec > 0 then
      SetInt(root, 'net_retry_delay_seconds', cfg.NetRetryDelaySec)
    else if root.Find('net_retry_delay_seconds') <> nil then
      root.Delete('net_retry_delay_seconds');
    if cfg.NetRetryTimes <> 0 then
      SetInt(root, 'net_retry_times', cfg.NetRetryTimes)
    else if root.Find('net_retry_times') <> nil then
      root.Delete('net_retry_times');
    if cfg.MaxSteps > 0 then
      SetInt(root, 'max_steps', cfg.MaxSteps);
    if cfg.TurnWall > 0 then
      SetInt(root, 'turn_wall_seconds', cfg.TurnWall);
    if cfg.RepeatStop > 0 then
      SetInt(root, 'repeat_stop', cfg.RepeatStop);
    if cfg.StaleStop > 0 then
      SetInt(root, 'stale_stop', cfg.StaleStop);
    if cfg.TokenPct > 0 then
      SetInt(root, 'turn_token_percent', cfg.TokenPct);
    { 0 是有意义的值（取消单轮上限），所以要显式删键，
      否则清空之后下次启动又被读回来。 }
    if cfg.TurnCap > 0 then
      SetInt(root, 'turn_token_limit', cfg.TurnCap)
    else if root.Find('turn_token_limit') <> nil then
      root.Delete('turn_token_limit');
    if cfg.TokenCap > 0 then
      SetInt(root, 'conv_token_cap', cfg.TokenCap);
    { fold_mode 只在真的切到「模型压缩」时才写：默认的 local 不落盘，
      老配置文件就不会平白多出一行。fold_percent 同理（0 = 默认 50）。 }
    if cfg.FoldMode <> '' then
      SetStr(root, 'fold_mode', cfg.FoldMode)
    else if root.Find('fold_mode') <> nil then
      root.Delete('fold_mode');
    { 留空表示回到默认（不发这个字段），所以显式删键，别把旧值留在盘上 }
    if cfg.ReasoningEffort <> '' then
      SetStr(root, 'reasoning_effort', cfg.ReasoningEffort)
    else if root.Find('reasoning_effort') <> nil then
      root.Delete('reasoning_effort');
    if cfg.EnableThinking.Set_ then
      SetBool(root, 'enable_thinking', cfg.EnableThinking.Val)
    else if root.Find('enable_thinking') <> nil then
      root.Delete('enable_thinking');
    if cfg.FoldPct > 0 then
      SetInt(root, 'fold_percent', cfg.FoldPct)
    else if root.Find('fold_percent') <> nil then
      root.Delete('fold_percent');
    // 老键不再写，留一个名字不同的空键只会让下次读取时分不清哪个生效
    if root.Find('turn_token_cap') <> nil then
      root.Delete('turn_token_cap');
    if cfg.Guard.Set_ then
      SetBool(root, 'guard_enabled', cfg.Guard.Val);
    if cfg.GuardNoBudget.Set_ then
      SetBool(root, 'guard_no_budget', cfg.GuardNoBudget.Val);
    if cfg.GuardNoRepeat.Set_ then
      SetBool(root, 'guard_no_repeat', cfg.GuardNoRepeat.Val);
    if cfg.GuardNoStale.Set_ then
      SetBool(root, 'guard_no_stale', cfg.GuardNoStale.Val);

    sub := SubObj(root, 'skills');
    if cfg.SkillsEnabled.Set_ then
      SetBool(sub, 'enabled', cfg.SkillsEnabled.Val);
    { 禁用名单是「当前生效的全集」，不是增量：先删旧键再按当前值写。
      只写非空的话，把技能重新启用后旧名单会永远留在文件里，
      下次启动又按旧名单把它禁回去（就是「禁用改不回来」的那个毛病）。 }
    if sub.Find('disabled') <> nil then
      sub.Delete('disabled');
    if Length(cfg.SkillsDisabled) > 0 then
    begin
      a := TJSONArray.Create;
      for i := 0 to High(cfg.SkillsDisabled) do
        a.Add(cfg.SkillsDisabled[i]);
      sub.Add('disabled', a);
    end;

    sub := SubObj(root, 'memory');
    if cfg.MemoryEnabled.Set_ then
      SetBool(sub, 'enabled', cfg.MemoryEnabled.Val);
    if cfg.AutoMemo.Set_ then
      SetBool(sub, 'auto_log', cfg.AutoMemo.Val);
    { 这一项已经没有界面开关了，只能在配置文件里改；所以无论有没有被设置过
      都要写出来 —— 否则配置文件重建后找不到这个键，用户根本无从下手 }
    if cfg.MemoOnDemand.Set_ then
      SetBool(sub, 'on_demand', cfg.MemoOnDemand.Val)
    else
      SetBool(sub, 'on_demand', True);

    sub := SubObj(root, 'approval');
    if cfg.Approval.Set_ then
      SetBool(sub, 'enabled', cfg.Approval.Val);
    if cfg.ApprovalAuto.Set_ then
      SetBool(sub, 'auto', cfg.ApprovalAuto.Val);

    sub := SubObj(root, 'deps');
    if cfg.CheckPython.Set_ then
      SetBool(sub, 'check_python', cfg.CheckPython.Val);
    if cfg.CheckNode.Set_ then
      SetBool(sub, 'check_node', cfg.CheckNode.Val);
    if cfg.CheckBash.Set_ then
      SetBool(sub, 'check_bash', cfg.CheckBash.Val);

    sub := SubObj(root, 'image');
    if cfg.ImageEnabled.Set_ then
      SetBool(sub, 'enabled', cfg.ImageEnabled.Val);
    { 只在用户真改过上限时写 max_kb：留着 0 让下次启动按默认值走，
      免得以后默认值从 300 改成别的，老配置文件还固执地钉着 300 }
    if cfg.ImageMaxKB > 0 then
      SetInt(sub, 'max_kb', cfg.ImageMaxKB);
    { 只有用户手动指派过才写：'auto' 相当于没配，不写反而更干净 }
    if TrimU(cfg.ImageVision) <> '' then
      SetStr(sub, 'vision', LowerU(TrimU(cfg.ImageVision)));
    { 这两个不像别的开关那样「改过才写」：设置页里没有它们，用户只能改文件，
      文件里没有这一行就等于「这功能不存在」。所以始终写出来（值取默认 false），
      让人能看见、能改。 }
    SetBool(sub, 'show_screenshot', OptBoolOf(cfg.ImageShowShot, False));
    SetBool(sub, 'show_read_image', OptBoolOf(cfg.ImageShowRead, False));

    sub := SubObj(root, 'mcp');
    if cfg.MCPEnabled.Set_ then
      SetBool(sub, 'enabled', cfg.MCPEnabled.Val);
    if Length(cfg.MCPDisabled) > 0 then
    begin
      a := TJSONArray.Create;
      for i := 0 to High(cfg.MCPDisabled) do
        a.Add(cfg.MCPDisabled[i]);
      if sub.Find('disabled') <> nil then
        sub.Delete('disabled');
      sub.Add('disabled', a);
    end;

    outText := PrettyJSON(root, '    ') + #10;
    if not WriteFileText(path, outText) then
    begin
      err := Tr('写入配置文件失败: ', 'Failed to write config file: ') + path;
      Exit;
    end;
    Result := True;
  finally
    root.Free;
  end;
end;

function GuardConfigFrom(const cfg: TConfigFile): TGuardConfig;
begin
  Result := DefaultGuardConfig;
  if cfg.MaxSteps > 0 then
    Result.MaxSteps := cfg.MaxSteps;
  if cfg.TurnWall > 0 then
    Result.WallSeconds := cfg.TurnWall;
  if cfg.RepeatStop > 0 then
    Result.RepeatStop := cfg.RepeatStop;
  if cfg.StaleStop > 0 then
    Result.StaleStop := cfg.StaleStop;
  if cfg.TokenPct > 0 then
    Result.TokenPct := cfg.TokenPct;
  if cfg.TurnCap > 0 then
    Result.TurnTokenCap := cfg.TurnCap;
  if cfg.TokenCap > 0 then
    Result.ConvTokenCap := cfg.TokenCap;
  if cfg.Guard.Set_ then
    Result.Disabled := not cfg.Guard.Val;
  if cfg.GuardNoBudget.Set_ then
    Result.NoBudget := cfg.GuardNoBudget.Val;
  if cfg.GuardNoRepeat.Set_ then
    Result.NoRepeat := cfg.GuardNoRepeat.Val;
  if cfg.GuardNoStale.Set_ then
    Result.NoStale := cfg.GuardNoStale.Val;
  Result := SanitizeGuard(Result);
end;

end.
