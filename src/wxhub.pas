unit wxhub;
{ 会话与全局配置管理。
  负责：多会话增删切换、运行时改配置并写回 wzxp.json、只读模式，
  以及技能 / 记忆 / MCP 的状态汇总。
  与原版的差别：原版把快照序列化成 JSON 给网页用，这里直接交给 LCL 界面。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, SyncObjs, fpjson, wxutil, wxtypes, wxjson, wxconfig,
  wxguard, wxcontext, wxprovider, wxtools, wxmemory, wxmemo, wxskills,
  wxsysenv, wxmcp, wxagent, wxprompt, wxworkdir, wxi18n, wxvision, wxbrowser;

const
  memoBaseSubdir = '.wzxp/memo';
  memoLegacySubdir = '.wzx/memo';   // 改名前的老目录，只在读取时回落
  versionText = '0.61';

type
  { 一个会话槽：自己的工具注册表、工作目录、摘要记忆、Agent }
  TSession = class
  private
    FWorkDir: string;
    FDefaultDir: Boolean;
    FMemo: TMemoStore;
    { 用户手动改的名字（空 = 用 agent 从首条消息自动生成的标题）。
      存在会话自己的 session.json 里，重启后还在。 }
    FTitleOverride: string;
    { 归档：侧栏主列表里不显示，数据一条不动 }
    FArchived: Boolean;
  public
    ID: string;
    Agent: TAgent;
    Reg: TRegistry;
    function WorkDir: string;
    function WorkDirIsDefault: Boolean;
    procedure SetWorkDir(const d: string; isDefault: Boolean);
    function GetMemo: TMemoStore;
    procedure SetMemo(m: TMemoStore);
    { 改名 / 归档都只动这两个字段，落盘由 THub 统一做（MetaOfLocked） }
    property TitleOverride: string read FTitleOverride write FTitleOverride;
    property Archived: Boolean read FArchived write FArchived;
    destructor Destroy; override;
  end;

  TSessionInfo = record
    ID: string;
    Title: string;
    Turns: Integer;
    Tokens: Integer;
    Active: Boolean;
    Updated: string;
    Purpose: string;
    Memos: Integer;
    WorkDir: string;
    WorkDirName: string;
    { 归档项默认不在侧栏显示，界面按这个字段过滤 }
    Archived: Boolean;
  end;
  TSessionInfoArr = array of TSessionInfo;

  TConfigUpdate = record
    Engine: string;
    Model: string;
    BaseURL: string;
    APIKey: string;
    ClearKey: Boolean;
    SystemText: string;
    { 这段提示词属于哪个语言槽：False=system（中文），True=system_en（英文）。
      设置页可能在切语言前就把框里的字读出来了，得跟着一起传过来。 }
    SystemLangEn: Boolean;
    { 同一窗口里先改了提示词又切了语言：另一槽的草稿别丢 }
    SystemTextOther: string;
    WorkDir: string;
    MaxSteps: Integer;
    TurnWall: Integer;
    RepeatStop: Integer;
    StaleStop: Integer;
    TokenPct: Integer;
    { 单轮 token 上限（绝对值），0 = 不设，按窗口百分比算 }
    TurnCap: Integer;
    TokenCap: Integer;
    ContextWindow: Integer;
    { 上下文折叠：'local' / 'model'；比例是百分数（20~80） }
    FoldMode: string;
    FoldPct: Integer;
    { '-' = 显式清空（回到服务端默认），'' = 本次不改，其余原样透传 }
    ReasoningEffort: string;
    { -1 = 恢复默认（删键、不发字段），0 = 关闭，1 = 开启 }
    EnableThinking: Integer;
    Stream: TOptBool;
    ReadOnly: TOptBool;
    SkillsEnabled: TOptBool;
    { 逐个技能的禁用名单（小写技能名）。Set_ = 本次提交带了名单，
      空数组表示「一个都不禁用」。设置页保存时一定要带上，
      否则禁用状态只活在内存里，重开软件就被清回「全部启用」。 }
    SkillsDisabled: TStrArr;
    SkillsDisabledSet: Boolean;
    MemoryEnabled: TOptBool;
    AutoMemo: TOptBool;
    { 记忆按需查询：true=不往 system 注入记忆块，false=每轮注入（旧行为） }
    MemoOnDemand: TOptBool;
    MCPEnabled: TOptBool;
    Guard: TOptBool;
    GuardNoBudget: TOptBool;
    GuardNoRepeat: TOptBool;
    GuardNoStale: TOptBool;
    Approval: TOptBool;
    ApprovalAuto: TOptBool;
    CheckPython: TOptBool;
    CheckNode: TOptBool;
    CheckBash: TOptBool;
    KeepInTray: TOptBool;   // 关窗缩托盘继续运行（设置页）
    { 图片上传开关与单张上限（KB）。0 = 用内置默认 300。
      这两个值不只影响设置页：Apply 里要立刻写进 wxvision 的运行期变量，
      下一条消息就按新上限压图，不用重启。 }
    ImageEnabled: TOptBool;
    ImageMaxKB: Integer;
    { 视觉能力手动指派：''=不改，'auto'/'yes'/'no' = 写进配置。
      用字符串而不是枚举：这个值要原样落盘，加一层转换只会多一处能写错的地方。 }
    ImageVision: string;
  end;

  { 设置面板用的配置快照 }
  TConfigSnapshot = record
    Engine: string;
    Engines: TStrArr;
    Model: string;
    BaseURL: string;
    HasKey: Boolean;
    KeyMask: string;
    SystemText: string;
    WorkDir: string;
    MaxSteps: Integer;
    TurnWall: Integer;
    RepeatStop: Integer;
    StaleStop: Integer;
    TokenPct: Integer;
    TurnCap: Integer;
    TokenCap: Integer;
    FoldMode: string;
    FoldPct: Integer;
    ReasoningEffort: string;
    EnableThinking: TOptBool;
    Stream: Boolean;
    ReadOnly: Boolean;
    Version: string;
    SkillsEnabled: Boolean;
    SkillsCount: Integer;
    MemoryEnabled: Boolean;
    MemoryCount: Integer;
    AutoMemo: Boolean;
    MemoOnDemand: Boolean;
    MCPEnabled: Boolean;
    MCPPath: string;
    MCPCount: Integer;
    ContextWindow: Integer;
    Guard: Boolean;
    GuardNoBudget: Boolean;
    GuardNoRepeat: Boolean;
    GuardNoStale: Boolean;
    Approval: Boolean;
    ApprovalAuto: Boolean;
    CheckPython: Boolean;
    CheckNode: Boolean;
    CheckBash: Boolean;
    KeepInTray: Boolean;    // 关窗缩托盘继续运行
    ImageEnabled: Boolean;
    ImageMaxKB: Integer;
    { 手动指派（vfUnknown = 自动）。自动判断的结果不放进快照：
      它和「哪个模型」绑定，设置页自己按框里的模型名调 VisionFlagFor 取，
      放进来只会多一份可能过期的副本。 }
    ImageVision: TVisionFlag;
    GuardNote: string;
    Purposes: TStrArr;
    MemoDir: string;
  end;

  { 设置页切换引擎时要「带入」的东西：这个引擎自己存的模型 / 接口 / Key 掩码 / 窗口。
    模型和接口为空时回默认值（DefaultModelFor / DefaultBaseURL），
    否则切到一个从没配过的引擎，框里留的会是上一个引擎的模型名 —— 这正是要修的毛病。 }
  TEngineProfile = record
    Name: string;
    Model: string;
    BaseURL: string;
    HasKey: Boolean;
    KeyMask: string;
    ContextWindow: Integer;    // 0 = 没设过，按模型名推断
  end;

  { 状态栏用的快照 }
  TStateSnapshot = record
    Engine: string;
    Model: string;
    Stream: Boolean;
    ReadOnly: Boolean;
    MaxSteps: Integer;
    TurnWall: Integer;
    RepeatStop: Integer;
    StaleStop: Integer;
    TokenPct: Integer;
    TurnCap: Integer;
    TokenCap: Integer;
    WorkDir: string;
    WorkDirName: string;
    WorkDirDefault: Boolean;
    DefaultWorkDir: string;
    ActiveID: string;
    Uptime: string;
    Skills: Integer;
    Memories: Integer;
    MCPReady: Integer;
    MCPTools: Integer;
    MCPServers: Integer;
    Os: string;
    OsShort: string;
    Arch: string;
    IsAdmin: Boolean;   // 当前进程是否管理员权限，状态栏显示用
    Context: TContextStats;
    ContextWindow: Integer;
    Guard: Boolean;
    GuardNote: string;
    Purpose: string;
    MemoCount: Integer;
    MemoDir: string;
    Purposes: TStrArr;
  end;

  { 会话级动态提示的生成器：绑定到具体会话，避免去抢 Hub 的大锁 }
  THub = class;      // 前置声明，供 TSessionCtx 引用

  TSessionCtx = class
  private
    FHub: THub;
    FSess: TSession;
  public
    constructor Create(h: THub; s: TSession);
    function Get: string;
  end;

  THub = class
  private
    FMu: SyncObjs.TCriticalSection;
    FCfg: TConfigFile;
    FCfgPath: string;
    FEngine: string;
    FProv: TProvider;
    { 接口 /models 自报的视觉能力，只当「资料」存着。
      读模型列表是**只读**动作：它不该改任何运行状态 —— 拉一次列表就把当前
      模型的判定改掉，等于「看一眼就生效」，用户还没保存模型就变了。
      真正拍板的是切换模型那一刻（Apply）：先查这张表，查不到再按模型名猜。 }
    FVisionHints: TStringList;
    FReg: TRegistry;
    FSkills: TSkillStore;
    FMem: TMemoryStore;
    FMCP: TMCPManager;
    FEnv: TSystemEnv;
    FOnApprove: TApproveFn;
    FSessions: TStringList;      // Objects[i] = TSession
    FActive: string;
    FSystem: string;
    FSystemCustom: Boolean;
    FSystemLangEn: Boolean;   // 当前 FSystem 属于英文槽吗
    { 记忆按需查询开关。它同时管 CtxPromptFor 里的 GLOBAL MEMORY 和
      agent 里的 SESSION PURPOSE / MEMO / LOG 两块，保证 system 一次会话内静态。 }
    FMemoOnDemand: Boolean;
    FGuard: TGuardConfig;
    FPurposes: TStrArr;
    FStarted: TDateTime;
    FSeq: Integer;

    function SessOf(const id: string): TSession;
    function ActiveSessLocked: TSession;
    function HubApprove(const toolName, argsJSON: string): TApproveDecision;
    function AttachSessionLocked(const id, wd: string; isDefault: Boolean): TSession;
    function NewSessionLocked: TSession;
    function NewMemoStoreFor(const id, workDir: string): TMemoStore;
    function SessionIDLocked: string;
    function InfoLocked(s: TSession): TSessionInfo;
    procedure ApplyReadOnlyLocked(b: Boolean);
    procedure AssignWorkDirLocked(s: TSession; const dir: string; isDefault: Boolean);
    { 由会话当前状态拼出要落盘的 meta。改名 / 归档 / 用量都从这里出，
      免得三处各写一份、漏掉某个字段就把用户改的名字丢了。 }
    function MetaOfLocked(s: TSession): TSessionMeta;
    procedure SaveMetaLocked(s: TSession);
    procedure HubPersist(const id: string; const msgs: TMessageArr);
    procedure HubArchive(const id: string; const msgs: TMessageArr);
    function PersistLocked: Boolean;
    function DefaultWorkDir_: string;
    function ActiveWorkDirLocked: string;
    procedure SetEngineInternal(const name: string);
  public
    constructor Create(const cfg: TConfigFile; const cfgPath, engine: string;
      prov: TProvider; reg: TRegistry; skills: TSkillStore; mem: TMemoryStore;
      mcp: TMCPManager; env: TSystemEnv; const systemText: string;
      const guard: TGuardConfig);
    destructor Destroy; override;

    property Prov: TProvider read FProv;
    property Reg: TRegistry read FReg;
    property Skills: TSkillStore read FSkills;
    property Mem: TMemoryStore read FMem;
    property MCP: TMCPManager read FMCP;
    property Env: TSystemEnv read FEnv;
    { 界面在这里挂「问用户」的实现；Hub 再把它转给每个会话的 agent }
    property OnApprove: TApproveFn read FOnApprove write FOnApprove;
    property Cfg: TConfigFile read FCfg;
    property SystemPrompt: string read FSystem;
    property Engine: string read FEngine;
    property GuardCfg: TGuardConfig read FGuard;
    property StartedAt: TDateTime read FStarted;

    { 会话 }
    procedure RestoreSessions;
    function Sessions: TSessionInfoArr;
    function NewSession: TSessionInfo;
    function Switch(const id: string): Boolean;
    function DeleteSession(const id: string; out err: string): Boolean;
    { 改会话名：传空串 = 恢复自动标题（agent 从首条消息生成的那个） }
    function RenameSession(const id, title: string; out err: string): Boolean;
    { 归档 / 取消归档：只改标记，消息与摘要一条不动 }
    function SetSessionArchived(const id: string; b: Boolean; out err: string): Boolean;
    function ActiveAgent: TAgent;
    { 定时任务用：全部结果都写进同一个「固定会话」。
      EnsureSession 找不到就建一个（**不切换当前会话**、不写 last_session），
      返回真实 ID 让调用方存进 schedule.json；AgentOf / SessionWorkDir 按 ID 取，
      这样后台线程不必先把会话切成「当前」再去碰它。 }
    function AgentOf(const id: string): TAgent;
    function SessionWorkDir(const id: string): string;
    function EnsureSession(const wantID, title: string; out realID: string): Boolean;
    function ActiveSession: TSession;
    function MemoOf(const id: string): TMemoStore;
    function ActiveMemo: TMemoStore;
    function ActiveID: string;
    procedure ResetActive;

    { 目录 }
    function DefaultWorkDir: string;
    function ActiveWorkDir: string;
    function SetSessionWorkDir(const id, dir: string; out info: TSessionInfo;
      out err: string): Boolean;
    function SetDefaultWorkDir(const dir: string; out err: string): Boolean;

    { 开关 }
    procedure SetReadOnly(b: Boolean);
    function IsReadOnly: Boolean;
    { 侧栏显示状态：纯界面偏好，但要跨会话记住，所以走 Hub 落盘 }
    procedure SetSidebarVisible(b: Boolean);
    { 浏览器 exe 路径（空 = 自动探测），落盘并通知 wxbrowser }
    procedure SetBrowserExe(const p: string);
    { 关窗缩托盘开关（设置页保存后从 Hub 读） }
    function IsKeepInTray: Boolean;

    { 配置 }
    { 记下接口自报的视觉能力（设置页拉完模型列表后调）。
      只存资料、不动当前状态 —— 见 FVisionHints 的注释。 }
    procedure SetVisionHints(const models: TModelInfoArr);
    { 按「接口自报 → 模型名 → 不确定」算出某个模型能不能看图。
      切换模型（Apply）走这个函数；设置页也要用同一个口径显示提示，
      所以对外公开，免得两处各写一套判定、显示出「界面说支持、实际不发图」。 }
    function VisionFlagFor(const model: string): TVisionFlag;
    function ConfigSnapshot: TConfigSnapshot;
    function StateSnapshot: TStateSnapshot;
    { 当前会话的累计用量（整个会话，不限于本回合）；状态栏每秒取一次 }
    function SessionUsage: TUsage;
    { 某个引擎自己存着的模型/接口/Key（设置页切引擎时带入用） }
    function EngineProfile(const name: string): TEngineProfile;
    { 拉接口的模型列表。apiKey 为空时按引擎名找已存的 Key；
      base 为空时按引擎配置/默认值补。网络请求期间不持锁。
      Infos 版本顺带带回各家自报的上下文长度（读不到就是 0）。 }
    function FetchModels(const engineName, base, apiKey: string;
      out models: TStrArr; out err: string): Boolean;
    function FetchModelInfos(const engineName, base, apiKey: string;
      out models: TModelInfoArr; out err: string): Boolean;
    { 查该引擎的账户余额。取 Key 的规则与 FetchModelInfos 相同；
      框里新敲的 Key 优先，其次是该引擎已存的 Key，最后才是当前运行中的 Key。 }
    function FetchBalance(const engineName, base, apiKey: string;
      out info: TBalanceInfo; out err: string): Boolean;
    function Apply(const u: TConfigUpdate; out err: string): Boolean;
    { 界面语言切换后：按新语言重取系统提示词，并推给所有已打开的会话 }
    procedure SwitchLangSystem;
    function PersistConfig: Boolean;
    { 界面偏好（主题 / 字体）落盘。
      这两个值原来由设置窗口自己「读文件-改-写」，但 Hub 手里还攥着启动时读进来的
      FCfg；之后任何一次 PersistLocked（切会话、新会话、开关只读、关窗）都会用那份
      旧值把文件覆盖回去 —— 表现就是「设置里换了主题/字体，重启又变回原样」。
      所以统一走这里：先更新 FCfg，再由它落盘。 }
    procedure SaveThemeKey(const key: string);
    procedure SaveFontPrefs(const uiFont, monoFont: string; uiPt, chatPt: Integer);
    function Purposes: TStrArr;
    function CtxPromptFor(s: TSession): string;
    function ToolsInfo: TToolInfoArr;
  end;

function NewConfigUpdate: TConfigUpdate;
function ShortDirName(const p: string): string;
function ShortTimeOf(t: TDateTime): string;
function DefaultPurposes: TStrArr;
function PurposeAltLang(const text: string): string;

implementation

function NewOpt(b: Boolean): TOptBool;
begin
  Result.Set_ := True;
  Result.Val := b;
end;

function NoOpt: TOptBool;
begin
  Result.Set_ := False;
  Result.Val := False;
end;

function NewConfigUpdate: TConfigUpdate;
begin
  Result.Engine := '';
  Result.Model := '';
  Result.BaseURL := '';
  Result.APIKey := '';
  Result.ClearKey := False;
  Result.SystemText := '';
  Result.SystemLangEn := False;
  Result.SystemTextOther := '';
  Result.WorkDir := '';
  Result.MaxSteps := 0;
  Result.TurnWall := 0;
  Result.RepeatStop := 0;
  Result.StaleStop := 0;
  Result.TokenPct := 0;
  Result.TurnCap := 0;
  Result.TokenCap := 0;
  Result.ContextWindow := 0;
  Result.FoldMode := '';
  Result.FoldPct := 0;
  Result.ReasoningEffort := '';
  Result.EnableThinking := -1;
  Result.Stream := NoOpt;
  Result.ReadOnly := NoOpt;
  Result.SkillsEnabled := NoOpt;
  SetLength(Result.SkillsDisabled, 0);
  Result.SkillsDisabledSet := False;
  Result.MemoryEnabled := NoOpt;
  Result.AutoMemo := NoOpt;
  Result.MemoOnDemand := NoOpt;
  Result.MCPEnabled := NoOpt;
  Result.Guard := NoOpt;
  Result.GuardNoBudget := NoOpt;
  Result.GuardNoRepeat := NoOpt;
  Result.GuardNoStale := NoOpt;
  Result.Approval := NoOpt;
  Result.ApprovalAuto := NoOpt;
  Result.CheckPython := NoOpt;
  Result.CheckNode := NoOpt;
  Result.CheckBash := NoOpt;
  Result.KeepInTray := NoOpt;
  Result.ImageEnabled := NoOpt;
  Result.ImageMaxKB := 0;
  Result.ImageVision := '';
end;

function ShortDirName(const p: string): string;
var
  s: string;
  i: Integer;
begin
  s := TrimU(p);
  while (s <> '') and ((s[Length(s)] = '\') or (s[Length(s)] = '/')) do
    SetLength(s, Length(s) - 1);
  if s = '' then
    Exit('');
  i := LastDelimiter('\/', s);
  if i > 0 then
  begin
    if (i = 3) and (s[2] = ':') then
      Exit(Copy(s, 1, 2));
    Result := Copy(s, i + 1, MaxInt);
    if Result = '' then
      Result := Copy(s, 1, 2);
  end
  else
    Result := s;
end;

function ShortTimeOf(t: TDateTime): string;
var
  d: TDateTime;
begin
  if t <= 0 then
    Exit('');
  d := Now - t;
  if d < 1 then
    Result := FormatDateTime('hh:nn', t)
  else if d < 2 then
    Result := Tr('昨天', 'Yesterday')
  else if d < 7 then
    Result := Format(Tr('%d 天前', '%d days ago'), [Trunc(d)])
  else
    Result := FormatDateTime('mm-dd', t);
end;

function DefaultPurposes: TStrArr;
begin
  { 预设项跟着界面语言走。已存下来的旧文本由界面层做一次对照显示，
    不在这里改，免得把用户当初选的内容悄悄换掉。 }
  SetLength(Result, 5);
  Result[0] := Tr('通用对话', 'General chat');
  Result[1] := Tr('写代码 / 改 bug', 'Write code / fix bugs');
  Result[2] := Tr('排查系统与网络问题', 'Debug system and network');
  Result[3] := Tr('整理文档与资料', 'Organise docs and notes');
  Result[4] := Tr('数据处理与批量脚本', 'Data processing and scripts');
end;

{ 预设目的的另一种语言说法。已存下来的目的是用户当初选的那一串原文，
  界面语言换过之后靠它把旧说法对到本语言的同一项，不改写存储内容。 }
function PurposeAltLang(const text: string): string;
const
  ZH: array[0..4] of string = ('通用对话', '写代码 / 改 bug', '排查系统与网络问题',
    '整理文档与资料', '数据处理与批量脚本');
  EN: array[0..4] of string = ('General chat', 'Write code / fix bugs',
    'Debug system and network', 'Organise docs and notes', 'Data processing and scripts');
var
  i: Integer;
begin
  Result := '';
  for i := 0 to 4 do
  begin
    if text = ZH[i] then
      Exit(EN[i]);
    if text = EN[i] then
      Exit(ZH[i]);
  end;
end;

{ =========================================================
   TSession
  ========================================================= }

function TSession.WorkDir: string;
begin
  Result := FWorkDir;
end;

function TSession.WorkDirIsDefault: Boolean;
begin
  Result := FDefaultDir;
end;

procedure TSession.SetWorkDir(const d: string; isDefault: Boolean);
begin
  FWorkDir := d;
  FDefaultDir := isDefault;
end;

function TSession.GetMemo: TMemoStore;
begin
  Result := FMemo;
end;

procedure TSession.SetMemo(m: TMemoStore);
begin
  FMemo := m;
end;

destructor TSession.Destroy;
begin
  Agent.Free;
  Reg.Free;
  // FMemo 的归属在 Hub（换目录时会被替换），由 Hub 统一释放
  inherited Destroy;
end;

{ =========================================================
   TSessionCtx
  ========================================================= }

constructor TSessionCtx.Create(h: THub; s: TSession);
begin
  inherited Create;
  FHub := h;
  FSess := s;
end;

function TSessionCtx.Get: string;
begin
  Result := FHub.CtxPromptFor(FSess);
end;

{ =========================================================
   THub
  ========================================================= }

constructor THub.Create(const cfg: TConfigFile; const cfgPath, engine: string;
  prov: TProvider; reg: TRegistry; skills: TSkillStore; mem: TMemoryStore;
  mcp: TMCPManager; env: TSystemEnv; const systemText: string;
  const guard: TGuardConfig);
begin
  inherited Create;
  FMu := SyncObjs.TCriticalSection.Create;
  { 名字不区分大小写：同一张列表里大小写可能不一致，用户手敲的模型名也未必
    和接口返回的一字不差 }
  FVisionHints := TStringList.Create;
  FVisionHints.CaseSensitive := False;
  FVisionHints.Sorted := False;
  FCfg := cfg;
  FCfgPath := cfgPath;
  FEngine := engine;
  FProv := prov;
  FReg := reg;
  FSkills := skills;
  FMem := mem;
  FMCP := mcp;
  FEnv := env;
  FSystem := systemText;
  FSystemCustom := (cfg.System <> '') or (cfg.SystemEn <> '');
  FSystemLangEn := gLangEn;
  FMemoOnDemand := OptBoolOf(cfg.MemoOnDemand, True);
  FGuard := SanitizeGuard(guard);
  { 折叠方式/比例不做归一：空串 / 0 本来就是「没设过」，wxcontext 的
    FoldModeOf / SanitizeFoldPct 会把它们解释成 local + 50%。
    原样留着，老配置文件才不会因为打开一次就多出两行。 }
  { 浏览器路径：配置里有值就让 wxbrowser 用它（文件不在会自动退回探测） }
  wxbrowser.SetBrowserOverride(cfg.BrowserExe);
  FStarted := Now;
  FSeq := 0;
  FPurposes := DefaultPurposes;
  FSessions := TStringList.Create;
  FSessions.CaseSensitive := True;
  FActive := '';
end;

destructor THub.Destroy;
var
  i: Integer;
  s: TSession;
begin
  for i := 0 to FSessions.Count - 1 do
  begin
    s := TSession(FSessions.Objects[i]);
    if s <> nil then
    begin
      if s.GetMemo <> nil then
        s.GetMemo.Free;
      s.Free;
    end;
  end;
  FSessions.Free;
  FVisionHints.Free;
  FMu.Free;
  inherited Destroy;
end;

procedure THub.SetVisionHints(const models: TModelInfoArr);
var
  i: Integer;
begin
  if FVisionHints = nil then
    Exit;
  FMu.Enter;
  try
    FVisionHints.Clear;
    for i := 0 to High(models) do
      if TrimU(models[i].Name) <> '' then
        FVisionHints.AddObject(LowerU(TrimU(models[i].Name)),
          TObject(PtrInt(Ord(models[i].Vision))));
  finally
    FMu.Leave;
  end;
end;

function THub.VisionFlagFor(const model: string): TVisionFlag;
var
  i: Integer;
  key: string;
begin
  Result := vfUnknown;
  key := LowerU(TrimU(model));
  if key = '' then
    Exit;
  { FMu 是可重入的临界区，Apply 里已经持着锁也能再进来 }
  FMu.Enter;
  try
    i := FVisionHints.IndexOf(key);
    if i >= 0 then
      Result := TVisionFlag(PtrInt(FVisionHints.Objects[i]));
    { 接口没报（Unknown）或名字压根不在列表里（没拉过列表 / 手敲的私有模型名）
      都回落到按名字猜。这条回落不能少：绝大多数用户从不点「读取模型列表」。 }
    if Result = vfUnknown then
      Result := ModelVisionFromName(key);
  finally
    FMu.Leave;
  end;
end;

function THub.SessOf(const id: string): TSession;
var
  i: Integer;
begin
  Result := nil;
  i := FSessions.IndexOf(id);
  if i >= 0 then
    Result := TSession(FSessions.Objects[i]);
end;

function THub.SessionIDLocked: string;
begin
  Result := NewSessionID;
end;

function THub.NewMemoStoreFor(const id, workDir: string): TMemoStore;
var
  root, legacyRoot: string;
begin
  root := '';
  legacyRoot := '';
  if workDir <> '' then
  begin
    root := PathJoin(workDir, memoBaseSubdir);
    legacyRoot := PathJoin(workDir, memoLegacySubdir);
  end;
  Result := TMemoStore.Create(root, id, legacyRoot);
end;

function THub.DefaultWorkDir_: string;
begin
  Result := FReg.GetWorkDir;
end;

function THub.DefaultWorkDir: string;
begin
  FMu.Enter;
  try
    Result := DefaultWorkDir_;
  finally
    FMu.Leave;
  end;
end;

function THub.ActiveWorkDirLocked: string;
var
  s: TSession;
begin
  s := SessOf(FActive);
  if (s <> nil) and (s.WorkDir <> '') then
    Exit(s.WorkDir);
  Result := DefaultWorkDir_;
end;

function THub.ActiveWorkDir: string;
begin
  FMu.Enter;
  try
    Result := ActiveWorkDirLocked;
  finally
    FMu.Leave;
  end;
end;

function THub.ActiveSessLocked: TSession;
begin
  Result := SessOf(FActive);
  if Result = nil then
  begin
    Result := NewSessionLocked;
    FActive := Result.ID;
  end;
end;

function THub.ActiveSession: TSession;
begin
  FMu.Enter;
  try
    Result := ActiveSessLocked;
  finally
    FMu.Leave;
  end;
end;

function THub.ActiveAgent: TAgent;
var
  s: TSession;
begin
  FMu.Enter;
  try
    s := ActiveSessLocked;
    Result := s.Agent;
  finally
    FMu.Leave;
  end;
end;

function THub.AgentOf(const id: string): TAgent;
var
  s: TSession;
begin
  FMu.Enter;
  try
    s := SessOf(id);
    if s = nil then
      Result := nil
    else
      Result := s.Agent;
  finally
    FMu.Leave;
  end;
end;

function THub.SessionWorkDir(const id: string): string;
var
  s: TSession;
begin
  FMu.Enter;
  try
    s := SessOf(id);
    if s = nil then
      Result := DefaultWorkDir_
    else
      Result := s.WorkDir;
  finally
    FMu.Leave;
  end;
end;

function THub.EnsureSession(const wantID, title: string; out realID: string): Boolean;
var
  s: TSession;
  i: Integer;
begin
  Result := False;
  realID := '';
  FMu.Enter;
  try
    if wantID <> '' then
    begin
      i := FSessions.IndexOf(wantID);
      if i >= 0 then
      begin
        s := TSession(FSessions.Objects[i]);
        { 名字**固定**：每次进来都写回调用方给的那个名字（「定时任务」）。
          用户要是右键改过名，下一次任务跑起来时会被改回来 —— 这是有意的，
          它就是同一个固定去处，名字飘了反而找不到。 }
        if s.TitleOverride <> title then
        begin
          s.TitleOverride := title;
          SaveMetaLocked(s);
        end;
        realID := s.ID;
        Exit(True);
      end;
    end;
    { 会话被删了 / 第一次用：新建一个。这里用 NewSessionLocked 而不是 NewSession ——
      后者会把 FActive 改到新会话上（还会写 last_session），那等于把用户正在看的
      对话换掉，正是这一版要避免的。 }
    s := NewSessionLocked;
    s.TitleOverride := title;
    SaveMetaLocked(s);
    realID := s.ID;
    Result := True;
  finally
    FMu.Leave;
  end;
end;

function THub.ActiveID: string;
begin
  FMu.Enter;
  try
    Result := FActive;
  finally
    FMu.Leave;
  end;
end;

function THub.ActiveMemo: TMemoStore;
var
  s: TSession;
begin
  FMu.Enter;
  try
    s := SessOf(FActive);
    if s = nil then
      Result := nil
    else
      Result := s.GetMemo;
  finally
    FMu.Leave;
  end;
end;

function THub.MemoOf(const id: string): TMemoStore;
var
  s: TSession;
begin
  FMu.Enter;
  try
    s := SessOf(id);
    if s = nil then
      Result := nil
    else
      Result := s.GetMemo;
  finally
    FMu.Leave;
  end;
end;

{ 转调界面挂上来的回调。没挂（无界面/自动化跑）就一律放行，别把 agent 卡死。 }
function THub.HubApprove(const toolName, argsJSON: string): TApproveDecision;
begin
  if Assigned(FOnApprove) then
    Result := FOnApprove(toolName, argsJSON)
  else
    Result := adAllow;
end;

function THub.AttachSessionLocked(const id, wd: string; isDefault: Boolean): TSession;
var
  s: TSession;
  rg: TRegistry;
  ctx: TSessionCtx;
  w: string;
  d: Boolean;
begin
  w := TrimU(wd);
  d := isDefault;
  if w = '' then
  begin
    w := DefaultWorkDir_;
    d := True;
  end;
  s := TSession.Create;
  s.ID := id;
  s.SetWorkDir(w, d);
  s.SetMemo(NewMemoStoreFor(id, w));

  rg := FReg.Clone(w);
  rg.Memo := s.GetMemo;      // 工具层必须拿「这个会话自己的」摘要
  s.Reg := rg;

  s.Agent := TAgent.Create(FProv, rg, FSystem, FGuard);
  s.Agent.ID := id;
  ctx := TSessionCtx.Create(Self, s);
  s.Agent.SetContextFn(@ctx.Get);
  s.Agent.SetMemo(s.GetMemo);
  s.Agent.SetAutoLog(OptBoolOf(FCfg.AutoMemo, True));
  { 按需模式下 agent 不再把会话摘要 / 流水拼进 messages[0] }
  s.Agent.SetMemoPromptInject(not FMemoOnDemand);
  s.Agent.SetApproval(OptBoolOf(FCfg.Approval, True), OptBoolOf(FCfg.ApprovalAuto, False));
  s.Agent.SetFoldPolicy(FCfg.FoldMode, FCfg.FoldPct);
  s.Agent.SetApproveFn(@HubApprove);
  if FMem <> nil then
  begin
    s.Agent.SetPersist(@HubPersist);
    s.Agent.SetArchive(@HubArchive);
  end;

  FSessions.AddObject(id, s);
  Result := s;
end;

{ 会话当前状态 → 落盘的 meta。改过名字、归档过、用量这些都在这一处拼，
  别处（消息持久化 / 换目录 / 清空）都复用它，否则哪处忘了带 title，
  用户刚改的名字就会被下一次自动保存冲掉。 }
function THub.MetaOfLocked(s: TSession): TSessionMeta;
var
  u: TUsage;
begin
  Result := EmptySessionMeta;
  if s = nil then
    Exit;
  Result.WorkDir := s.WorkDir;
  Result.DefaultDir := s.WorkDirIsDefault;
  Result.Title := s.TitleOverride;
  Result.Archived := s.Archived;
  if s.Agent <> nil then
  begin
    Result.AutoTitle := s.Agent.TitleText;
    u := s.Agent.UsageSnapshot;
    Result.Tokens := u.TotalTokens;
    Result.TokensIn := u.PromptTokens;
    Result.TokensOut := u.CompletionTokens;
    Result.CacheHit := u.CacheHitTokens;
    Result.CacheMiss := u.CacheMissTokens;
    Result.Cached := u.CachedTokens;
    Result.CachePrompt := u.CachePromptTokens;
  end;
end;

procedure THub.SaveMetaLocked(s: TSession);
begin
  if (FMem <> nil) and (s <> nil) then
    FMem.SaveSessionMeta(s.ID, MetaOfLocked(s));
end;

procedure THub.HubPersist(const id: string; const msgs: TMessageArr);
var
  s: TSession;
begin
  if FMem = nil then
    Exit;
  FMem.SaveSession(id, msgs);
  s := SessOf(id);
  if s <> nil then
    SaveMetaLocked(s);
end;

procedure THub.HubArchive(const id: string; const msgs: TMessageArr);
begin
  if FMem <> nil then
    FMem.AppendArchive(id, msgs);
end;

function THub.NewSessionLocked: TSession;
var
  id, wd: string;
  d: Boolean;
  cur: TSession;
begin
  Inc(FSeq);
  id := SessionIDLocked;
  if FSessions.IndexOf(id) >= 0 then
    id := id + '_' + IntToStr(FSeq);
  wd := '';
  d := True;
  cur := SessOf(FActive);
  if cur <> nil then
  begin
    wd := cur.WorkDir;
    d := cur.WorkDirIsDefault;
  end
  else
    wd := DefaultWorkDir_;
  Result := AttachSessionLocked(id, wd, d);
end;

function THub.InfoLocked(s: TSession): TSessionInfo;
var
  title, purpose: string;
  turns, memos: Integer;
  u: TUsage;
  m: TMemoStore;
begin
  Result.ID := s.ID;
  Result.Title := '';
  Result.Turns := 0;
  Result.Tokens := 0;
  Result.Active := (s.ID = FActive);
  Result.Updated := '';
  Result.Purpose := '';
  Result.Memos := 0;
  Result.WorkDir := s.WorkDir;
  Result.WorkDirName := ShortDirName(s.WorkDir);
  Result.Archived := s.Archived;
  { 用户改过名就一律用改过的：agent 那个自动标题是「首条消息前 30 字」，
    不该在下次刷新时把它顶回去 }
  Result.Title := s.TitleOverride;
  if s.Agent <> nil then
  begin
    s.Agent.Meta(title, turns, u);
    if Result.Title = '' then
    begin
      if title = '' then
        title := Tr('新对话', 'New chat');
      Result.Title := title;
    end;
    Result.Turns := turns;
    Result.Tokens := u.TotalTokens;
    Result.Updated := ShortTimeOf(s.Agent.UpdatedAt);
  end;
  m := s.GetMemo;
  if m <> nil then
  begin
    purpose := m.Purpose;
    memos := m.Count;
    Result.Purpose := purpose;
    Result.Memos := memos;
  end;
end;

function THub.Sessions: TSessionInfoArr;
var
  i: Integer;
begin
  FMu.Enter;
  try
    SetLength(Result, 0);
    for i := FSessions.Count - 1 downto 0 do
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := InfoLocked(TSession(FSessions.Objects[i]));
    end;
  finally
    FMu.Leave;
  end;
end;

function THub.NewSession: TSessionInfo;
var
  s: TSession;
begin
  FMu.Enter;
  try
    s := NewSessionLocked;
    FActive := s.ID;
    Result := InfoLocked(s);
    // 新会话即当前会话：记下来，免得重启又跳回别的
    FCfg.LastSession := FActive;
    PersistLocked;
  finally
    FMu.Leave;
  end;
end;

function THub.Switch(const id: string): Boolean;
begin
  FMu.Enter;
  try
    Result := FSessions.IndexOf(id) >= 0;
    if Result then
    begin
      FActive := id;
      { 记住这次选的会话。只在这一处落盘（切换不频繁），重启后由
        RestoreSessions 用它恢复，不再固定跳到最新的那一个。 }
      if FCfg.LastSession <> id then
      begin
        FCfg.LastSession := id;
        PersistLocked;
      end;
    end;
  finally
    FMu.Leave;
  end;
end;

function THub.DeleteSession(const id: string; out err: string): Boolean;
var
  i: Integer;
  s: TSession;
begin
  Result := False;
  err := '';
  FMu.Enter;
  try
    i := FSessions.IndexOf(id);
    if i < 0 then
    begin
      err := Tr('会话不存在', 'Conversation not found');
      Exit;
    end;
    if FSessions.Count <= 1 then
    begin
      err := Tr('至少要保留一个会话', 'At least one conversation must remain');
      Exit;
    end;
    s := TSession(FSessions.Objects[i]);
    FSessions.Delete(i);
    if s.GetMemo <> nil then
      s.GetMemo.Free;
    s.Free;
    if FMem <> nil then
      FMem.DeleteSession(id);
    if FActive = id then
    begin
      FActive := FSessions[FSessions.Count - 1];
      FCfg.LastSession := FActive;   // 删掉的正是当前会话：改记下一个
      PersistLocked;
    end;
    Result := True;
  finally
    FMu.Leave;
  end;
end;

function THub.RenameSession(const id, title: string; out err: string): Boolean;
var
  s: TSession;
  t: string;
  n: Integer;
begin
  Result := False;
  err := '';
  t := TrimU(title);
  { 侧栏一行放不下太长的话，标题会被省略号吃掉半句。截到 180 字节（约 60 个
    汉字），并且退到 UTF-8 字符边界上，别把一个字劈成两半。 }
  if Length(t) > 180 then
  begin
    n := 180;
    while (n > 0) and ((Byte(t[n]) and $C0) = $80) do
      Dec(n);
    t := Copy(t, 1, n);
  end;
  FMu.Enter;
  try
    s := SessOf(id);
    if s = nil then
    begin
      err := Tr('会话不存在', 'Conversation not found');
      Exit;
    end;
    s.TitleOverride := t;      // 空串 = 恢复自动标题
    SaveMetaLocked(s);
    Result := True;
  finally
    FMu.Leave;
  end;
end;

function THub.SetSessionArchived(const id: string; b: Boolean;
  out err: string): Boolean;
var
  s: TSession;
begin
  Result := False;
  err := '';
  FMu.Enter;
  try
    s := SessOf(id);
    if s = nil then
    begin
      err := Tr('会话不存在', 'Conversation not found');
      Exit;
    end;
    if s.Archived = b then
    begin
      Result := True;
      Exit;
    end;
    s.Archived := b;
    SaveMetaLocked(s);
    Result := True;
  finally
    FMu.Leave;
  end;
end;

procedure THub.ResetActive;
var
  s: TSession;
  id: string;
  memo: TMemoStore;
  meta: TSessionMeta;
  hasSess: Boolean;
begin
  FMu.Enter;
  try
    s := ActiveSessLocked;
    id := FActive;
    memo := nil;
    hasSess := False;
    meta := EmptySessionMeta;
    if s <> nil then
    begin
      memo := s.GetMemo;
      meta.WorkDir := s.WorkDir;
      meta.DefaultDir := s.WorkDirIsDefault;
      meta.Tokens := 0;      // 清空对话 = 这段对话的花费也清零
      { 清空消息不等于改名，也不等于取消归档：这两项要跟着留住，
        否则「清空对话」会把用户起的名字一起抹掉 }
      meta.Title := s.TitleOverride;
      meta.Archived := s.Archived;
      hasSess := True;
    end;
  finally
    FMu.Leave;
  end;
  if s <> nil then
    s.Agent.Clear;
  if memo <> nil then
    memo.Clear;
  if (FMem <> nil) and hasSess then
  begin
    FMem.DeleteSession(id);
    FMem.SaveSessionMeta(id, meta);
  end;
end;

procedure THub.RestoreSessions;
var
  snaps: TSessionSnapshotArr;
  i, j: Integer;
  s: TSession;
  wd: string;
  d: Boolean;
  u: TUsage;
begin
  if FMem = nil then
    Exit;
  snaps := FMem.LoadSessions;
  if Length(snaps) = 0 then
    Exit;
  FMu.Enter;
  try
    for i := 0 to High(snaps) do
    begin
      wd := TrimU(snaps[i].Meta.WorkDir);
      d := snaps[i].Meta.DefaultDir;
      if d then
        { 「跟随默认」的会话一律取当前默认目录，不认它落盘时记下的那个路径：
          默认值本身会变（这个版本就从 exe 目录改成了 exe\WORK），老会话要是
          死守着旧路径，界面上会一个会话一个目录，看着像是没生效。 }
        wd := DefaultWorkDir_
      else if (wd = '') or (not DirExistsU(wd)) then
      begin
        // 目录已经没了（换了机器 / 删了项目）：退回默认目录，别让会话打不开
        wd := DefaultWorkDir_;
        d := True;
      end;
      if FSessions.IndexOf(snaps[i].ID) >= 0 then
        Continue;
      s := AttachSessionLocked(snaps[i].ID, wd, d);
      // 改名与归档也要恢复，否则重启后侧栏又变回自动标题、归档项全冒出来
      s.Archived := snaps[i].Meta.Archived;
      s.TitleOverride := snaps[i].Meta.Title;
      { 先塞自动标题再灌消息：否则 Restore 扫消息时会把标题算成
        折叠之后的第一条提问（上下文折叠过的会话尤其明显） }
      s.Agent.SeedTitle(snaps[i].Meta.AutoTitle);
      s.Agent.Restore(snaps[i].Messages);
      // 累计用量与缓存命中都要恢复，否则重启后侧栏变 0 tok / 「接口未提供」
      u := EmptyUsage;
      u.TotalTokens := snaps[i].Meta.Tokens;
      u.PromptTokens := snaps[i].Meta.TokensIn;
      u.CompletionTokens := snaps[i].Meta.TokensOut;
      u.CacheHitTokens := snaps[i].Meta.CacheHit;
      u.CacheMissTokens := snaps[i].Meta.CacheMiss;
      u.CachedTokens := snaps[i].Meta.Cached;
      u.CachePromptTokens := snaps[i].Meta.CachePrompt;
      s.Agent.SetUsage(u);
    end;
    { 恢复上次选中的会话。找不到（被删了、目录换了机器、或者第一次运行）
      才退回最后一个 —— 以前是无条件选最后一个，于是重启永远跳到最新那条。 }
    if (FCfg.LastSession <> '') and (FSessions.IndexOf(FCfg.LastSession) >= 0) then
      FActive := FCfg.LastSession
    else if FSessions.Count > 0 then
      FActive := FSessions[FSessions.Count - 1];
  finally
    FMu.Leave;
  end;
  // 会话按最后活动时间排序，让最近用过的排在最后（界面倒序显示即为最新在上）
  FMu.Enter;
  try
    for i := 0 to FSessions.Count - 2 do
      for j := 0 to FSessions.Count - 2 - i do
        if TSession(FSessions.Objects[j]).Agent.UpdatedAt >
          TSession(FSessions.Objects[j + 1]).Agent.UpdatedAt then
          FSessions.Exchange(j, j + 1);
  finally
    FMu.Leave;
  end;
end;

procedure THub.SetReadOnly(b: Boolean);
var
  ro: Boolean;
begin
  FReg.SetReadOnly(b);
  FMu.Enter;
  try
    ApplyReadOnlyLocked(b);
    FCfg.ReadOnly := NewOptBool(b);
    ro := b;
    PersistLocked;
  finally
    FMu.Leave;
  end;
end;

{ 保存「浏览器 exe 路径」：空串 = 回到自动探测。同时通知 wxbrowser，
  本次进程内下一次启动浏览器就按新路径找（已经在跑的会话不受影响） }
procedure THub.SetBrowserExe(const p: string);
begin
  FMu.Enter;
  try
    FCfg.BrowserExe := TrimU(p);
    wxbrowser.SetBrowserOverride(FCfg.BrowserExe);
    PersistLocked;
  finally
    FMu.Leave;
  end;
end;

procedure THub.SetSidebarVisible(b: Boolean);
begin
  { 只动配置不动运行期对象：侧栏是 UI 自己的东西，Hub 不持有；
    落盘是为了「下次启动还是收起的样子」 }
  FMu.Enter;
  try
    FCfg.SidebarVisible := NewOptBool(b);
    PersistLocked;
  finally
    FMu.Leave;
  end;
end;

function THub.IsReadOnly: Boolean;
begin
  Result := FReg.IsReadOnly;
end;

function THub.IsKeepInTray: Boolean;
begin
  { 读 Hub 自己那份配置：设置保存后 Apply 已更新它，关窗时取这里最准 }
  FMu.Enter;
  try
    Result := OptBoolOf(FCfg.KeepInTray, True);
  finally
    FMu.Leave;
  end;
end;

procedure THub.ApplyReadOnlyLocked(b: Boolean);
var
  i: Integer;
  s: TSession;
begin
  for i := 0 to FSessions.Count - 1 do
  begin
    s := TSession(FSessions.Objects[i]);
    if (s <> nil) and (s.Reg <> nil) then
      s.Reg.SetReadOnly(b);
  end;
end;

procedure THub.AssignWorkDirLocked(s: TSession; const dir: string; isDefault: Boolean);
var
  old: TMemoStore;
  applied: Boolean;
begin
  if s = nil then
    Exit;
  s.SetWorkDir(dir, isDefault);
  if s.Reg <> nil then
    s.Reg.SetWorkDirSafe(dir);
  old := s.GetMemo;
  s.SetMemo(NewMemoStoreFor(s.ID, dir));
  if s.Reg <> nil then
    s.Reg.Memo := s.GetMemo;
  applied := True;
  if s.Agent <> nil then
    // 任务正在跑的时候 agent 拿不到自己的锁，新的记在待应用槽里，
    // 旧的那份也还指着 —— 只能等它这一轮跑完自己换、自己释放
    applied := s.Agent.SetMemo(s.GetMemo);
  if (old <> nil) and applied then
    old.Free;
end;

function THub.SetSessionWorkDir(const id, dir: string; out info: TSessionInfo;
  out err: string): Boolean;
var
  s: TSession;
  abs_: string;
  useDefault: Boolean;
begin
  Result := False;
  err := '';
  FMu.Enter;
  try
    s := SessOf(id);
    if s = nil then
    begin
      err := Tr('会话不存在', 'Conversation not found');
      Exit;
    end;
    if TrimU(dir) = '' then
    begin
      useDefault := True;
      abs_ := DefaultWorkDir_;
    end
    else
    begin
      useDefault := False;
      abs_ := NormalizeWorkDir(dir, err);
      if (err <> '') or (abs_ = '') then
        Exit;
    end;
    AssignWorkDirLocked(s, abs_, useDefault);
    SaveMetaLocked(s);
    info := InfoLocked(s);
    Result := True;
  finally
    FMu.Leave;
  end;
end;

function THub.SetDefaultWorkDir(const dir: string; out err: string): Boolean;
var
  abs_: string;
  i: Integer;
  s: TSession;
begin
  Result := False;
  err := '';
  abs_ := NormalizeWorkDir(dir, err);
  if (err <> '') or (abs_ = '') then
    Exit;
  FMu.Enter;
  try
    FReg.SetWorkDirSafe(abs_);
    // 只有「跟着默认走」的会话需要一起搬；单独指定过目录的不动
    for i := 0 to FSessions.Count - 1 do
    begin
      s := TSession(FSessions.Objects[i]);
      if (s <> nil) and s.WorkDirIsDefault then
        AssignWorkDirLocked(s, abs_, True);
    end;
    Result := True;
  finally
    FMu.Leave;
  end;
end;

function THub.Purposes: TStrArr;
begin
  { 现取而不是用 FPurposes 缓存：界面语言可以在运行中切换，
    缓存住的话切完英文下拉里还是中文 }
  Result := DefaultPurposes;
end;

function THub.CtxPromptFor(s: TSession): string;
var
  sb: string;
  wd: string;
begin
  Result := '';
  if FEnv.OSName <> '' then
  begin
    if FReg <> nil then
      sb := EnvPromptBlock(FEnv, FReg.ToolNames, FReg.IsReadOnly, '')
    else
      sb := EnvPromptBlock(FEnv, nil, False, '');
  end
  else
    sb := '';
  if s <> nil then
  begin
    wd := s.WorkDir;
    if wd <> '' then
    begin
      sb := sb + #10#10 + '[WORKSPACE]' + #10;
      sb := sb + '本会话的工作目录：' + wd + #10;
      sb := sb + 'shell / read_file / write_file / list_dir 里的相对路径都相对于它；' +
        '会话摘要与工作目的也存在 ' + PathJoin(wd, memoBaseSubdir) + '。' + #10;
      sb := sb + '这是这一个对话专用的目录，别的对话可能在别的目录里，不要假设文件一定在别处。' + #10;
    end;
  end;
  if FSkills <> nil then
    sb := sb + FSkills.IndexPrompt;
  { 全局记忆每轮都注入：它是「长期成立的事实与偏好」，条数少、只在 memory_add
    时才变，属于和技能 / MCP 同一类的能力清单与约束 —— 模型不查也知道用户的
    偏好。会话流水 / 结论（[SESSION PURPOSE] / [SESSION MEMO] / [SESSION LOG]）
    每轮都在变，仍然走按需（memo_list），否则 messages[0] 逐轮重建，前缀缓存
    全废。条目真要变多就精简记忆，而不是靠不注入来省 token。 }
  if FMem <> nil then
    sb := sb + FMem.Prompt;
  if FMCP <> nil then
    sb := sb + FMCP.Prompt;
  { 老版本用户自定义的系统提示词里写着「看 [SESSION MEMO] / [SESSION LOG]」。
    按需模式下这两段不再出现，得补一句静态说明纠正指引，否则模型会照着
    找不存在的段落。[GLOBAL MEMORY] 仍然每轮注入，所以不在纠正范围内。
    这一块不含任何记忆内容，一次会话内固定，不打断前缀缓存。 }
  if FMemoOnDemand and
     ((Pos('[SESSION MEMO]', FSystem) > 0) or
      (Pos('[SESSION PURPOSE]', FSystem) > 0) or
      (Pos('[SESSION LOG]', FSystem) > 0)) then
    sb := sb + #10#10'[MEMORY LOOKUP]'#10 +
      Tr('上面提到的 [SESSION PURPOSE] / [SESSION MEMO] / [SESSION LOG] 段不会自动注入系统提示；' +
         '需要这些内容时调用 memo_list（本会话）按需查询，不要假定它们已经出现在提示里。' +
         '[GLOBAL MEMORY] 段仍然每轮注入，可以直接使用。',
         'The [SESSION PURPOSE] / [SESSION MEMO] / [SESSION LOG] sections mentioned above are not injected. ' +
         'Call memo_list (this conversation) when you need them; do not assume they are present. ' +
         '[GLOBAL MEMORY] is still injected every turn and can be used directly.') + #10;
  Result := sb;
end;

function THub.ToolsInfo: TToolInfoArr;
begin
  if FReg = nil then
    Result := nil
  else
    Result := FReg.Infos;
end;

function THub.ConfigSnapshot: TConfigSnapshot;
var
  ec: TEngineCfg;
  i, n: Integer;
begin
  Result.Engine := FEngine;
  Result.Engines := EngineNames(FCfg);
  ec := EngineGet(FCfg, FEngine);
  Result.Model := FProv.Model;
  Result.BaseURL := FProv.BaseURL;
  Result.HasKey := FProv.HasKey();
  Result.KeyMask := FProv.KeyMask();
  Result.SystemText := FSystem;
  Result.WorkDir := FReg.GetWorkDir;
  Result.MaxSteps := FGuard.MaxSteps;
  Result.TurnWall := FGuard.WallSeconds;
  Result.RepeatStop := FGuard.RepeatStop;
  Result.StaleStop := FGuard.StaleStop;
  Result.TokenPct := FGuard.TokenPct;
  Result.TurnCap := FGuard.TurnTokenCap;
  Result.TokenCap := FGuard.ConvTokenCap;
  Result.FoldMode := FoldModeKey(FoldModeOf(FCfg.FoldMode));
  Result.FoldPct := SanitizeFoldPct(FCfg.FoldPct);
  Result.ReasoningEffort := FCfg.ReasoningEffort;
  Result.EnableThinking := FCfg.EnableThinking;
  Result.Stream := FProv.Stream;
  Result.ReadOnly := FReg.IsReadOnly;
  Result.Version := versionText;
  Result.SkillsEnabled := (FSkills <> nil) and FSkills.Enabled();
  n := 0;
  if FSkills <> nil then
    n := Length(FSkills.List);
  Result.SkillsCount := n;
  Result.MemoryEnabled := (FMem <> nil) and FMem.Enabled();
  Result.AutoMemo := OptBoolOf(FCfg.AutoMemo, True);
  Result.MemoOnDemand := FMemoOnDemand;
  Result.Approval := OptBoolOf(FCfg.Approval, True);
  Result.ApprovalAuto := OptBoolOf(FCfg.ApprovalAuto, False);
  Result.CheckPython := OptBoolOf(FCfg.CheckPython, True);
  Result.CheckNode := OptBoolOf(FCfg.CheckNode, True);
  Result.CheckBash := OptBoolOf(FCfg.CheckBash, True);
  Result.KeepInTray := OptBoolOf(FCfg.KeepInTray, True);
  Result.ImageEnabled := OptBoolOf(FCfg.ImageEnabled, False);
  Result.ImageMaxKB := SanitizeVisionKB(FCfg.ImageMaxKB);
  Result.ImageVision := VisionModeOf(FCfg.ImageVision);
  n := 0;
  if FMem <> nil then
    n := FMem.Count;
  Result.MemoryCount := n;
  Result.MCPEnabled := (FMCP <> nil) and FMCP.Enabled;
  if FMCP <> nil then
  begin
    Result.MCPPath := FMCP.ConfigPath;
    Result.MCPCount := Length(FMCP.Statuses);
  end
  else
  begin
    Result.MCPPath := '';
    Result.MCPCount := 0;
  end;
  Result.ContextWindow := FProv.ContextWindow;
  Result.Guard := not FGuard.Disabled;
  Result.GuardNoBudget := FGuard.NoBudget;
  Result.GuardNoRepeat := FGuard.NoRepeat;
  Result.GuardNoStale := FGuard.NoStale;
  Result.GuardNote := GuardNote(FGuard);
  Result.Purposes := FPurposes;
  Result.MemoDir := memoBaseSubdir;
end;

function THub.EngineProfile(const name: string): TEngineProfile;
var
  ec: TEngineCfg;
begin
  Result.Name := name;
  FMu.Enter;
  try
    ec := EngineGet(FCfg, name);
    Result.Model := ec.Model;
    if Result.Model = '' then
      Result.Model := DefaultModelFor(name);
    Result.BaseURL := ec.BaseURL;
    if Result.BaseURL = '' then
      Result.BaseURL := DefaultBaseURL(name);
    Result.HasKey := ec.APIKey <> '';
    Result.KeyMask := MaskKey(ec.APIKey);
    Result.ContextWindow := ec.ContextWindow;
  finally
    FMu.Leave;
  end;
end;

function THub.FetchModelInfos(const engineName, base, apiKey: string;
  out models: TModelInfoArr; out err: string): Boolean;
var
  ec: TEngineCfg;
  b, k, nm: string;
begin
  nm := engineName;
  if nm = '' then
    nm := FEngine;
  { 只在锁里把要用到的三个串拷出来。网络请求必须放在锁外：
    一次 TLS 握手几百毫秒到几十秒，捏着 FMu 会让整个界面连同 agent 一起卡住。 }
  FMu.Enter;
  try
    ec := EngineGet(FCfg, nm);
    k := apiKey;
    if k = '' then
      k := ec.APIKey;
    { 切到另一个引擎、那个引擎还没存 Key 时，别拿当前运行中的 Key 去试：
      那属于别的引擎，只会换来一个 401，把「没配 Key」这个真话说盖住。 }
    if (k = '') and (nm = FEngine) then
      k := FProv.APIKey;
    b := base;
    if b = '' then
    begin
      b := ec.BaseURL;
      if b = '' then
        b := DefaultBaseURL(nm);
    end;
  finally
    FMu.Leave;
  end;
  Result := ListModelInfos(b, k, models, err);
end;

function THub.FetchBalance(const engineName, base, apiKey: string;
  out info: TBalanceInfo; out err: string): Boolean;
var
  ec: TEngineCfg;
  b, k, nm: string;
begin
  nm := engineName;
  if nm = '' then
    nm := FEngine;
  { 只在锁里拷出要用的串：余额查询要发 HTTPS，捏着 FMu 会卡住界面和 agent }
  FMu.Enter;
  try
    ec := EngineGet(FCfg, nm);
    k := apiKey;
    if k = '' then
      k := ec.APIKey;
    { 别拿别的引擎的 Key 去试，只会换来一个 401 }
    if (k = '') and (nm = FEngine) then
      k := FProv.APIKey;
    b := base;
    if b = '' then
    begin
      b := ec.BaseURL;
      if b = '' then
        b := DefaultBaseURL(nm);
    end;
  finally
    FMu.Leave;
  end;
  Result := QueryBalance(b, k, info, err);
end;

function THub.FetchModels(const engineName, base, apiKey: string;
  out models: TStrArr; out err: string): Boolean;
var
  infos: TModelInfoArr;
  i: Integer;
begin
  Result := FetchModelInfos(engineName, base, apiKey, infos, err);
  SetLength(models, Length(infos));
  for i := 0 to High(infos) do
    models[i] := infos[i].Name;
end;

{ 当前会话的累计用量：整个会话所有回合加起来，状态栏用它显示「总值」 }
function THub.SessionUsage: TUsage;
var
  s: TSession;
begin
  FillChar(Result, SizeOf(Result), 0);
  FMu.Enter;
  try
    s := SessOf(FActive);
    if (s <> nil) and (s.Agent <> nil) then
      Result := s.Agent.UsageSnapshot;
  finally
    FMu.Leave;
  end;
end;

function THub.StateSnapshot: TStateSnapshot;
var
  s: TSession;
  m: TMemoStore;
  sts: TMCPStatusArr;
  i, tools: Integer;
begin
  FMu.Enter;
  try
    Result.Engine := FEngine;
    Result.Model := FProv.Model;
    Result.Stream := FProv.Stream;
    Result.ReadOnly := FReg.IsReadOnly;
    Result.MaxSteps := FGuard.MaxSteps;
    Result.TurnWall := FGuard.WallSeconds;
    Result.RepeatStop := FGuard.RepeatStop;
    Result.StaleStop := FGuard.StaleStop;
    Result.TokenPct := FGuard.TokenPct;
    Result.TurnCap := FGuard.TurnTokenCap;
    Result.TokenCap := FGuard.ConvTokenCap;
    Result.WorkDir := ActiveWorkDirLocked;
    Result.WorkDirName := ShortDirName(Result.WorkDir);
    s := SessOf(FActive);
    Result.WorkDirDefault := (s = nil) or s.WorkDirIsDefault;
    Result.DefaultWorkDir := DefaultWorkDir_;
    Result.ActiveID := FActive;
    Result.Uptime := ShortDur((Now - FStarted) * 86400.0);
    if FSkills <> nil then
      Result.Skills := Length(FSkills.List)
    else
      Result.Skills := 0;
    if FMem <> nil then
      Result.Memories := FMem.Count
    else
      Result.Memories := 0;
    Result.MCPReady := 0;
    Result.MCPTools := 0;
    Result.MCPServers := 0;
    if FMCP <> nil then
    begin
      sts := FMCP.Statuses;
      Result.MCPServers := Length(sts);
      tools := 0;
      for i := 0 to High(sts) do
      begin
        if sts[i].Ready then
          Inc(Result.MCPReady);
        Inc(tools, sts[i].ToolCount);
      end;
      Result.MCPTools := tools;
    end;
    Result.IsAdmin := FEnv.IsAdmin;
    if FEnv.OSName <> '' then
    begin
      Result.Os := EnvDescribe(FEnv);
      Result.OsShort := EnvShort(FEnv);
      Result.Arch := FEnv.Arch;
    end
    else
    begin
      Result.Os := '';
      Result.OsShort := '';
      Result.Arch := '';
    end;
    if s <> nil then
      Result.Context := s.Agent.ContextStats
    else
    begin
      Result.Context.Window := 0;
      Result.Context.Usable := 0;
      Result.Context.Reserve := 0;
      Result.Context.Used := 0;
      Result.Context.Percent := 0;
      Result.Context.Messages := 0;
      Result.Context.Folded := 0;
      Result.Context.Folds := 0;
      Result.Context.Trimmed := 0;
    end;
    Result.ContextWindow := FProv.ContextWindow;
    Result.Guard := not FGuard.Disabled;
    Result.GuardNote := GuardNote(FGuard);
    Result.Purpose := '';
    Result.MemoCount := 0;
    if s <> nil then
    begin
      m := s.GetMemo;
      if m <> nil then
      begin
        Result.Purpose := m.Purpose;
        Result.MemoCount := m.Count;
      end;
      Result.MemoDir := PathJoin(s.WorkDir, memoBaseSubdir);
    end
    else
      Result.MemoDir := '';
    Result.Purposes := FPurposes;
  finally
    FMu.Leave;
  end;
end;

function THub.PersistLocked: Boolean;
var
  err: string;
begin
  Result := False;
  if FCfgPath = '' then
    Exit(True);
  { 语言是运行期状态：FCfg 是启动时读进来的，用户在设置页改语言后它仍是旧值。
    每次落盘前从全局取一次，否则关窗时这次 PersistConfig 会把 ui_lang 删掉，
    下次启动又变回自动/中文。 }
  if gLangMode = lmAuto then
    FCfg.Lang := ''            // 自动档沿用「不写键」的约定
  else
    FCfg.Lang := LangModeKey(gLangMode);
  FCfg.Path := FCfgPath;
  Result := SaveConfig(FCfg, err);
end;

function THub.PersistConfig: Boolean;
begin
  FMu.Enter;
  try
    Result := PersistLocked;
  finally
    FMu.Leave;
  end;
end;

procedure THub.SaveThemeKey(const key: string);
begin
  if key = '' then
    Exit;
  FMu.Enter;
  try
    FCfg.Theme := key;
    PersistLocked;
  finally
    FMu.Leave;
  end;
end;

procedure THub.SaveFontPrefs(const uiFont, monoFont: string; uiPt, chatPt: Integer);
begin
  FMu.Enter;
  try
    if uiFont <> '' then
      FCfg.UiFont := uiFont;
    if monoFont <> '' then
      FCfg.MonoFont := monoFont;
    if uiPt > 0 then
      FCfg.UiFontSize := uiPt;
    if chatPt > 0 then
      FCfg.ChatFontSize := chatPt;
    PersistLocked;
  finally
    FMu.Leave;
  end;
end;

procedure THub.SwitchLangSystem;
var
  i: Integer;
  s: TSession;
begin
  FMu.Enter;
  try
    { Apply 已经把设置页里的提示词写进对应语言槽，这里按新语言重新取一次，
      再推给所有会话：界面切英文后，模型收到的也跟着是英文那份。 }
    FSystem := EffectiveSystemPrompt(FCfg.System, FCfg.SystemEn);
    FSystemLangEn := gLangEn;
    for i := 0 to FSessions.Count - 1 do
    begin
      s := TSession(FSessions.Objects[i]);
      if (s <> nil) and (s.Agent <> nil) then
        s.Agent.SetSystem(FSystem);
    end;
  finally
    FMu.Leave;
  end;
end;

procedure THub.SetEngineInternal(const name: string);
begin
  FEngine := name;
end;

function THub.Apply(const u: TConfigUpdate; out err: string): Boolean;
var
  switching, setKey, guardChanged, guardSwitched, stream2: Boolean;
  foldChanged: Boolean;
  ec: TEngineCfg;
  model, newBase, key, abs_: string;
  win, i, oldTurnCap: Integer;
  s: TSession;
begin
  Result := False;
  err := '';
  FMu.Enter;
  try
    switching := (u.Engine <> '') and (u.Engine <> FEngine);
    if switching then
    begin
      if EngineIndex(FCfg, u.Engine) < 0 then
      begin
        err := Tr('引擎不存在: ', 'Unknown engine: ') + u.Engine;
        Exit;
      end;
      FEngine := u.Engine;
    end;

    ec := EngineGet(FCfg, FEngine);

    model := u.Model;
    if (model = '') and switching then
    begin
      model := ec.Model;
      { 目标引擎从没配过：给它的默认模型，而不是把上一个引擎的模型名留下来。
        以前这里只回落到 ec.Model，空着就等于「不改」，请求仍用旧模型。 }
      if model = '' then
        model := DefaultModelFor(FEngine);
    end;
    newBase := u.BaseURL;
    if (newBase = '') and switching then
    begin
      newBase := ec.BaseURL;
      if newBase = '' then
        newBase := DefaultBaseURL(FEngine);
    end;

    setKey := False;
    key := '';
    if u.ClearKey then
    begin
      setKey := True;
      key := '';
    end
    else if u.APIKey <> '' then
    begin
      setKey := True;
      key := u.APIKey;
    end
    else if switching then
    begin
      setKey := True;
      key := ec.APIKey;
    end;

    stream2 := FProv.Stream;
    if u.Stream.Set_ then
      stream2 := u.Stream.Val;

    if u.MaxSteps > 0 then
      FGuard.MaxSteps := u.MaxSteps;
    if u.TurnWall > 0 then
      FGuard.WallSeconds := u.TurnWall;
    if u.RepeatStop > 0 then
      FGuard.RepeatStop := u.RepeatStop;
    if u.StaleStop > 0 then
      FGuard.StaleStop := u.StaleStop;
    if u.TokenPct > 0 then
      FGuard.TokenPct := u.TokenPct;
    if u.TokenCap > 0 then
      FGuard.ConvTokenCap := u.TokenCap;
    { 这个框里 0 是有意义的（取消单轮上限，回落到窗口百分比），
      所以不加 >0 的守卫，按原值赋。 }
    oldTurnCap := FGuard.TurnTokenCap;
    FGuard.TurnTokenCap := u.TurnCap;

    guardSwitched := False;
    if u.Guard.Set_ then
    begin
      FGuard.Disabled := not u.Guard.Val;
      guardSwitched := True;
    end;
    if u.GuardNoBudget.Set_ then
    begin
      FGuard.NoBudget := u.GuardNoBudget.Val;
      guardSwitched := True;
    end;
    if u.GuardNoRepeat.Set_ then
    begin
      FGuard.NoRepeat := u.GuardNoRepeat.Val;
      guardSwitched := True;
    end;
    if u.GuardNoStale.Set_ then
    begin
      FGuard.NoStale := u.GuardNoStale.Val;
      guardSwitched := True;
    end;
    FGuard := SanitizeGuard(FGuard);

    if u.SystemText <> '' then
    begin
      FSystem := u.SystemText;
      FSystemCustom := True;
      FSystemLangEn := u.SystemLangEn;
    end;
    if u.SystemTextOther <> '' then
    begin
      { 另一语言的草稿：写回另一个槽，别让切语言把刚编辑的内容冲掉 }
      if u.SystemLangEn then
        FCfg.System := u.SystemTextOther
      else
        FCfg.SystemEn := u.SystemTextOther;
    end;

    // Provider 是共享实例：所有会话立刻跟着换
    if newBase <> '' then
      FProv.BaseURL := newBase;
    if model <> '' then
    begin
      FProv.Model := model;
      { 换模型就重算「能不能看图」—— 判定就发生在这一刻，不在别处。
         VisionUsable 决定下一步 Tools.Defs 里还有没有 screenshot / read_image，
         少调一次就会出现「模型已经换成 deepseek-chat，界面还在给截图按钮」。
         口径统一走 VisionFlagFor：接口自报（拉过列表才有）→ 模型名 → 不确定。
         读列表本身不碰这个标志，它只是把资料存进 FVisionHints。 }
      wxvision.VisionModelFlag := VisionFlagFor(model);
    end;
    FProv.Stream := stream2;
    if setKey then
      FProv.APIKey := key;

    win := FProv.ContextWindow;
    if u.ContextWindow > 0 then
      win := u.ContextWindow
    else if switching then
    begin
      if ec.ContextWindow > 0 then
        win := ec.ContextWindow
      else
        { 引擎没写 context_window：用默认 1M，不再按模型名猜 ——
          设置页显示的默认档也是 1M，两边必须是同一个数。 }
        win := ctxDefaultWindow;
    end;
    if win > 0 then
    begin
      FProv.ContextWindow := win;
      for i := 0 to FSessions.Count - 1 do
        TSession(FSessions.Objects[i]).Agent.SetContextWindow(win);
    end;

    { 折叠方式 / 比例：改完立刻推给每个会话的 agent（拿不到锁的会记进待应用槽，
      下一步开头生效），同时落到配置里。 }
    foldChanged := False;
    if u.FoldMode <> '' then
    begin
      FCfg.FoldMode := FoldModeKey(FoldModeOf(u.FoldMode));
      foldChanged := True;
    end;
    if u.FoldPct > 0 then
    begin
      FCfg.FoldPct := SanitizeFoldPct(u.FoldPct);
      foldChanged := True;
    end;
    if foldChanged then
      for i := 0 to FSessions.Count - 1 do
        TSession(FSessions.Objects[i]).Agent.SetFoldPolicy(FCfg.FoldMode, FCfg.FoldPct);

    { 推理强度：全局 Provider 一次设置，所有会话下一轮请求即生效。
      '-' 是设置页用来表达「清空、回到默认」的哨兵值。 }
    if u.ReasoningEffort <> '' then
    begin
      if u.ReasoningEffort = '-' then
        FCfg.ReasoningEffort := ''
      else
        FCfg.ReasoningEffort := u.ReasoningEffort;
      SetReasoningEffort(FCfg.ReasoningEffort);
    end;
    if u.EnableThinking >= 0 then
    begin
      FCfg.EnableThinking := NewOptBool(u.EnableThinking = 1);
      SetEnableThinking(u.EnableThinking);
    end
    else
    begin
      FCfg.EnableThinking := NoOpt;
      SetEnableThinking(-1);
    end;

    if u.WorkDir <> '' then
    begin
      abs_ := NormalizeWorkDir(u.WorkDir, err);
      if (err = '') and (abs_ <> '') then
      begin
        if abs_ <> FReg.GetWorkDir then
        begin
          FReg.SetWorkDirSafe(abs_);
          for i := 0 to FSessions.Count - 1 do
          begin
            s := TSession(FSessions.Objects[i]);
            if (s <> nil) and s.WorkDirIsDefault then
              AssignWorkDirLocked(s, abs_, True);
          end;
        end;
      end
      else
        err := '';
    end;
    if u.ReadOnly.Set_ then
    begin
      FReg.SetReadOnly(u.ReadOnly.Val);
      ApplyReadOnlyLocked(u.ReadOnly.Val);
    end;

    if u.SkillsEnabled.Set_ and (FSkills <> nil) then
    begin
      FSkills.SetEnabled(u.SkillsEnabled.Val);
      FCfg.SkillsEnabled := NewOptBool(u.SkillsEnabled.Val);
    end;
    { 逐个技能的禁用名单：运行期与配置一起改，缺了这一步禁用状态就只活到本次进程 }
    if u.SkillsDisabledSet and (FSkills <> nil) then
    begin
      FSkills.SetDisabled(u.SkillsDisabled);
      FCfg.SkillsDisabled := u.SkillsDisabled;
    end;
    if u.MemoryEnabled.Set_ and (FMem <> nil) then
    begin
      FMem.SetEnabled(u.MemoryEnabled.Val);
      FCfg.MemoryEnabled := NewOptBool(u.MemoryEnabled.Val);
    end;
    if u.AutoMemo.Set_ then
    begin
      FCfg.AutoMemo := NewOptBool(u.AutoMemo.Val);
      for i := 0 to FSessions.Count - 1 do
        if TSession(FSessions.Objects[i]).Agent <> nil then
          TSession(FSessions.Objects[i]).Agent.SetAutoLog(u.AutoMemo.Val);
    end;
    if u.MemoOnDemand.Set_ then
    begin
      FCfg.MemoOnDemand := NewOptBool(u.MemoOnDemand.Val);
      FMemoOnDemand := u.MemoOnDemand.Val;
      { 每个会话的 agent 手里也存了一份，改完要立刻同步；
        下一轮 Run 开头的 RefreshSystemLocked 就会用新值重拼 system。 }
      for i := 0 to FSessions.Count - 1 do
        if TSession(FSessions.Objects[i]).Agent <> nil then
          TSession(FSessions.Objects[i]).Agent.SetMemoPromptInject(not FMemoOnDemand);
    end;
    if u.Approval.Set_ or u.ApprovalAuto.Set_ then
    begin
      if u.Approval.Set_ then
        FCfg.Approval := NewOptBool(u.Approval.Val);
      if u.ApprovalAuto.Set_ then
        FCfg.ApprovalAuto := NewOptBool(u.ApprovalAuto.Val);
      for i := 0 to FSessions.Count - 1 do
        if TSession(FSessions.Objects[i]).Agent <> nil then
          TSession(FSessions.Objects[i]).Agent.SetApproval(
            OptBoolOf(FCfg.Approval, True), OptBoolOf(FCfg.ApprovalAuto, False));
    end;
    if u.CheckPython.Set_ then
      FCfg.CheckPython := NewOptBool(u.CheckPython.Val);
    if u.CheckNode.Set_ then
      FCfg.CheckNode := NewOptBool(u.CheckNode.Val);
    if u.CheckBash.Set_ then
      FCfg.CheckBash := NewOptBool(u.CheckBash.Val);
    if u.KeepInTray.Set_ then
      FCfg.KeepInTray := NewOptBool(u.KeepInTray.Val);
    { 图片设置：落盘 + 立刻生效。VisionLimitBytes 一变，下一次压图就用新上限；
       VisionUploadOn 一关，Defs 下一步就不再注册截图/读图工具。 }
    if u.ImageEnabled.Set_ then
      FCfg.ImageEnabled := NewOptBool(u.ImageEnabled.Val);
    if u.ImageMaxKB > 0 then
      FCfg.ImageMaxKB := SanitizeVisionKB(u.ImageMaxKB);
    if TrimU(u.ImageVision) <> '' then
      FCfg.ImageVision := VisionModeKey(VisionModeOf(u.ImageVision));
    ApplyVisionConfig(OptBoolOf(FCfg.ImageEnabled, False), FCfg.ImageMaxKB,
      VisionModeOf(FCfg.ImageVision));
    ApplyToolImageDisplay(OptBoolOf(FCfg.ImageShowShot, False),
      OptBoolOf(FCfg.ImageShowRead, False));

    if u.MCPEnabled.Set_ and (FMCP <> nil) then
    begin
      FMCP.SetEnabled(u.MCPEnabled.Val);
      FCfg.MCPEnabled := NewOptBool(u.MCPEnabled.Val);
    end;

    guardChanged := (u.MaxSteps > 0) or (u.TurnWall > 0) or (u.RepeatStop > 0) or
      (u.StaleStop > 0) or (u.TokenPct > 0) or (u.TokenCap > 0) or guardSwitched or
      (u.TurnCap <> oldTurnCap);
    if guardChanged or (u.SystemText <> '') then
      for i := 0 to FSessions.Count - 1 do
      begin
        s := TSession(FSessions.Objects[i]);
        if guardChanged then
          s.Agent.SetGuardConfig(FGuard);
        if u.SystemText <> '' then
          s.Agent.SetSystem(FSystem);
      end;

    // 落盘
    ec.Name := FEngine;
    ec.Model := FProv.Model;
    ec.BaseURL := FProv.BaseURL;
    if setKey then
      ec.APIKey := key;
    ec.ContextWindow := win;
    EnginePut(FCfg, ec);
    FCfg.EngineType := FEngine;
    FCfg.Stream := NewOptBool(stream2);
    if FSystemCustom and (FSystem <> '') then
    begin
      if FSystemLangEn then
        FCfg.SystemEn := FSystem
      else
        FCfg.System := FSystem;
    end;
    FCfg.ReadOnly := NewOptBool(FReg.IsReadOnly);
    FCfg.MaxSteps := FGuard.MaxSteps;
    FCfg.TurnWall := FGuard.WallSeconds;
    FCfg.RepeatStop := FGuard.RepeatStop;
    FCfg.StaleStop := FGuard.StaleStop;
    FCfg.TokenPct := FGuard.TokenPct;
    FCfg.TurnCap := FGuard.TurnTokenCap;
    FCfg.TokenCap := FGuard.ConvTokenCap;
    FCfg.Guard := NewOptBool(not FGuard.Disabled);
    FCfg.GuardNoBudget := NewOptBool(FGuard.NoBudget);
    FCfg.GuardNoRepeat := NewOptBool(FGuard.NoRepeat);
    FCfg.GuardNoStale := NewOptBool(FGuard.NoStale);

    if FCfgPath <> '' then
      if not PersistLocked then
        err := Tr('已应用，但写配置失败', 'Applied, but writing the config failed');
    Result := True;
  finally
    FMu.Leave;
  end;
end;

end.
