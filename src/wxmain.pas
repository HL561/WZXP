unit wxmain;
{ 启动装配：
  找配置 → 建 Provider / 技能 / 记忆 / MCP / 注册表 → 探测系统环境 →
  建 Hub → 恢复会话 → 后台拉起 MCP 子进程。
  与 CLI 版的差别：这里不自带 HTTP 服务，装配好的对象直接交给 LCL 界面。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, SyncObjs, fpjson, wxutil, wxtypes, wxjson, wxconfig,
  wxguard, wxcontext, wxprovider, wxtools, wxwintools, wxmemory, wxmemo, wxskills,
  wxsysenv, wxmcp, wxagent, wxprompt, wxworkdir, wxbrowser, wxhub, wxi18n,
  wxschedule, wxvision, wxhttp;

type
  { 启动参数：只保留桌面版有意义的几项 }
  TWxOptions = record
    ConfigPath: string;
    Engine: string;
    WorkDir: string;
    System: string;
    APIKey: string;
    SkillsDir: string;
    MemoryDir: string;
    MCPPath: string;
    NoStream: Boolean;
    NoSkills: Boolean;
    NoMemory: Boolean;
    NoMCP: Boolean;
    NoGuard: Boolean;
    NoBudget: Boolean;
    NoRepeat: Boolean;
    NoStale: Boolean;
    CtxWindow: Integer;
    MaxSteps: Integer;
    TurnWall: Integer;
    RepeatStop: Integer;
    StaleStop: Integer;
    TokenPct: Integer;
    TokenCap: Integer;
    TlsRelaxed: Boolean;     // --tls-relaxed：放宽 TLS 证书校验（默认关）
  end;

  { 设置页「立即执行」要真的跑一次任务，而执行线程归主窗口管（它才知道
    界面、定时器、那两个线程字段）。对话框不该认识 TMainForm，所以这里挂个
    回调：返回空串 = 已提交，否则是「为什么没跑」。 }
  TSchedRunFn = function(const taskID: string): string of object;

  { 启动过程中攒下的提示行，界面上原样显示在「工具」面板顶部 }
  TWxApp = class
  private
    FOpts: TWxOptions;
    FCfg: TConfigFile;
    FCfgPath: string;
    FEngine: string;
    FModel: string;
    FProv: TProvider;
    FReg: TRegistry;
    FSkills: TSkillStore;
    FMem: TMemoryStore;
    FMcp: TMCPManager;
    FEnv: TSystemEnv;
    FHub: THub;
    FSystem: string;
    FNotes: TStringList;
    { 启动信息存中英两份：界面语言在同一进程里切过之后，
      下次打开设置页还能按新语言重取，不必重启程序。 }
    FNotesEn: TStringList;
    FWarning: string;
    FSkillsDir: string;
    FMemoryDir: string;
    FMcpPath: string;
    FSched: TScheduleStore;
    FOnRunSched: TSchedRunFn;
    procedure Note(const s: string);
    procedure Note2(const zh, en: string);
  public
    constructor Create(const opt: TWxOptions);
    destructor Destroy; override;

    property Cfg: TConfigFile read FCfg;
    property CfgPath: string read FCfgPath;
    property Engine: string read FEngine;
    property Model: string read FModel;
    property Prov: TProvider read FProv;
    property Reg: TRegistry read FReg;
    property Skills: TSkillStore read FSkills;
    property Mem: TMemoryStore read FMem;
    property Mcp: TMCPManager read FMcp;
    property Env: TSystemEnv read FEnv;
    property Hub: THub read FHub;
    property SystemText: string read FSystem;
    property Notes: TStringList read FNotes;
    { 按当前界面语言取第 i 条启动信息 }
    function NoteAt(i: Integer): string;
    property Warning: string read FWarning;
    property SkillsDir: string read FSkillsDir;
    property MemoryDir: string read FMemoryDir;
    property McpPath: string read FMcpPath;
    { 定时任务表。**只有一份**：主窗口建、设置页借去改，两边看到的是同一个
      对象 —— 各拿一份副本的话，对话框保存时会把主窗口刚写进去的 session_id
      覆盖成它打开那一刻的旧值，结果每开一次设置就多出一个「定时任务」会话。 }
    property Sched: TScheduleStore read FSched write FSched;
    { 由主窗口挂上：设置页「立即执行」转给它真跑（见 TSchedRunFn 注释） }
    property OnRunSched: TSchedRunFn read FOnRunSched write FOnRunSched;

    { 后台拉起 MCP 子进程：不阻塞界面可用 }
    procedure StartMCPAsync;
    { 退出前收拾：停 MCP、关浏览器 }
    procedure Shutdown;
  end;

function NewWxOptions: TWxOptions;
{ 显式指定 > exe 同目录 > 当前目录 > 用户目录；都没有就建在 exe 同目录 }
function ResolveDataDir(const explicit, sub: string): string;

implementation

type
  TMCPBootThread = class(TThread)
  private
    FMcp: TMCPManager;
  protected
    procedure Execute; override;
  public
    constructor Create(m: TMCPManager);
  end;

constructor TMCPBootThread.Create(m: TMCPManager);
begin
  FMcp := m;
  FreeOnTerminate := True;
  inherited Create(False);
end;

procedure TMCPBootThread.Execute;
begin
  try
    FMcp.StartAll;
  except
    // MCP 起不来只是没有那批工具，不该拖垮整个程序
  end;
end;

function NewWxOptions: TWxOptions;
begin
  Result.ConfigPath := '';
  Result.Engine := '';
  Result.WorkDir := '';
  Result.System := '';
  Result.APIKey := '';
  Result.SkillsDir := '';
  Result.MemoryDir := '';
  Result.MCPPath := '';
  Result.NoStream := False;
  Result.NoSkills := False;
  Result.NoMemory := False;
  Result.NoMCP := False;
  Result.NoGuard := False;
  Result.NoBudget := False;
  Result.NoRepeat := False;
  Result.NoStale := False;
  Result.CtxWindow := 0;
  Result.MaxSteps := 0;
  Result.TurnWall := 0;
  Result.RepeatStop := 0;
  Result.StaleStop := 0;
  Result.TokenPct := 0;
  Result.TokenCap := 0;
  Result.TlsRelaxed := False;
end;

function ResolveDataDir(const explicit, sub: string): string;
var
  cands: array[0..2] of string;
  home, root, newPath, legacy, err: string;
  i: Integer;
begin
  if TrimU(explicit) <> '' then
    Exit(explicit);
  { 数据目录统一放在 exe 目录的 .wzxp\ 下（skills / memory）。
    exe 同目录的老位置有一份就整棵搬进 .wzxp（一次性的，搬完用新位置，
    老目录留着不动当备份）；搬不动（磁盘满、只读）就退回老位置继续用。
    用户目录 .wzxp / .wzx 的老位置只读不迁。 }
  root := PathJoin(ExeDir, '.wzxp');
  newPath := PathJoin(root, sub);
  if DirExistsU(newPath) then
    Exit(newPath);
  legacy := PathJoin(ExeDir, sub);
  if DirExistsU(legacy) then
  begin
    if EnsureDir(root) and CopyTreeTo(legacy, newPath, err) then
      Exit(newPath);
    Exit(legacy);
  end;
  home := TrimU(GetEnvironmentVariable('USERPROFILE'));
  if home = '' then
    home := TrimU(GetEnvironmentVariable('HOME'));
  if home <> '' then
  begin
    cands[0] := PathJoin(PathJoin(home, '.wzxp'), sub);
    cands[1] := PathJoin(PathJoin(home, '.wzx'), sub);
  end
  else
  begin
    cands[0] := '';
    cands[1] := '';
  end;
  cands[2] := PathJoin(GetCurrentDir, sub);
  for i := 0 to High(cands) do
    if (cands[i] <> '') and DirExistsU(cands[i]) then
      Exit(cands[i]);
  // 一份都没有：建在 exe 目录的 .wzxp 下，保证「把 exe 拷过去就能用」
  Result := newPath;
  EnsureDir(Result);
end;

constructor TWxApp.Create(const opt: TWxOptions);
var
  err, wd, sys0, key: string;
  ec: TEngineCfg;
  g: TGuardConfig;
  engList: TStrArr;
  i: Integer;
  stream: Boolean;
  ctxWin: Integer;
begin
  inherited Create;
  FOpts := opt;
  FNotes := TStringList.Create;
  FNotes.WriteBOM := False;
  FNotesEn := TStringList.Create;
  FNotesEn.WriteBOM := False;
  FWarning := '';

  // ---- 配置文件 ----
  if TrimU(opt.ConfigPath) <> '' then
    FCfgPath := opt.ConfigPath
  else
    FCfgPath := FindConfigPath('');
  if FCfgPath <> '' then
  begin
    if LoadConfig(FCfgPath, FCfg, err) then
      Note2('[配置] ' + FCfgPath, '[Config] ' + FCfgPath)
    else
    begin
      Note2('[配置] 读取失败（按默认表重建）：' + err, '[Config] load failed (rebuilding from defaults): ' + err);
      FCfg := NewDefaultConfig;
    end;
  end
  else
  begin
    FCfg := NewDefaultConfig;
    FCfgPath := DefaultConfigPath;
    Note2('[配置] 未找到，首次保存时写入 ' + FCfgPath, '[Config] not found; will write ' + FCfgPath + ' on first save');
  end;
  FCfg.Path := FCfgPath;

  { TLS 证书校验：默认严格；仅配置 tls_relaxed=true 或命令行 --tls-relaxed 时放宽。
    必须在任何网络请求（环境探测/更新）之前设置。 }
  HttpsRelaxedFallback := opt.TlsRelaxed or OptBoolOf(FCfg.TlsRelaxed, False);
  if HttpsRelaxedFallback then
    Note2('[网络] 已开启放宽 TLS 证书校验（tls_relaxed）：证书错误将被忽略，仅建议排障时临时使用',
          '[Network] TLS certificate verification relaxed (tls_relaxed): cert errors are ignored, for troubleshooting only');

  { 界面语言先定下来：后面建窗口时控件文案就按它取词。
    这一步不碰配置内容，只是把 ui_lang（或系统语言）解析成「中文/英文」。 }
  ApplyLangFromConfig(FCfg.Lang);

  // ---- 引擎 ----
  FEngine := TrimU(opt.Engine);
  if FEngine = '' then
    FEngine := TrimU(FCfg.EngineType);
  if FEngine = '' then
    FEngine := 'deepseek';
  engList := EngineNames(FCfg);
  i := EngineIndex(FCfg, FEngine);
  if i < 0 then
  begin
    // 首次运行：用内置默认值起来，别让用户先去手写 JSON
    ec.Name := FEngine;
    ec.Model := DefaultModelFor(FEngine);
    ec.BaseURL := DefaultBaseURL(FEngine);
    ec.APIKey := '';
    ec.ContextWindow := 0;
    EnginePut(FCfg, ec);
    Note2('[配置] 新建引擎 "' + FEngine + '"（默认地址 ' + ec.BaseURL + '）', '[Config] created engine "' + FEngine + '" (default URL ' + ec.BaseURL + ')');
  end
  else
    ec := FCfg.Engines[i];
  Note2('[引擎] ' + FEngine + '  可用：' + JoinStr(engList, ', '), '[Engine] ' + FEngine + '  available: ' + JoinStr(engList, ', '));

  // ---- 接口地址 / Key / 模型 ----
  if TrimU(ec.BaseURL) = '' then
    ec.BaseURL := DefaultBaseURL(FEngine);
  key := TrimU(opt.APIKey);
  if key = '' then
    key := TrimU(GetEnvironmentVariable('DEEPSEEK_API_KEY'));
  if key = '' then
    key := TrimU(GetEnvironmentVariable('OPENAI_API_KEY'));
  if key = '' then
    key := TrimU(ec.APIKey);
  if key = '' then
  begin
    // CLI 版在这里直接退出。桌面版不能退出——用户得先能进设置页填 Key，
    // 所以只记一条警告，界面在状态栏显示，发送时再报错。
    FWarning := Tr('引擎 "' + FEngine + '" 还没填 API Key，打开「设置」填一个再发消息。', 'Engine "' + FEngine + '" has no API key. Open Settings and add one before sending.');
    Note2('[警告] ' + FWarning, '[Warning] ' + FWarning);
  end;

  FModel := TrimU(ec.Model);
  if FModel = '' then
    FModel := DefaultModelFor(FEngine);

  stream := True;
  if opt.NoStream then
    stream := False
  else
    stream := OptBoolOf(FCfg.Stream, True);

  { 系统提示词按界面语言分两槽保存：system（中文）/ system_en（英文）。
    切到英文时连发给模型的那份一起换，界面上看到的和模型收到的始终是同一份。 }
  sys0 := TrimU(opt.System);
  if sys0 <> '' then
    FSystem := sys0                 // 命令行 --system 优先级最高
  else
    FSystem := EffectiveSystemPrompt(FCfg.System, FCfg.SystemEn);

  // ---- 工作目录 ----
  // 默认是运行目录下的 WORK 子目录：双击 exe 时「当前目录」经常是 system32，
  // 而直接拿 exe 所在目录当工作目录又会让模型写的文件散在程序文件里。
  // 单独一个 WORK 目录，拷走整个文件夹时连同干过的活一起走。
  wd := TrimU(opt.WorkDir);
  if wd = '' then
    wd := PathJoin(ExeDir, cDefaultWorkDirName);
  wd := NormalizeWorkDir(wd, err);
  if wd = '' then
    // 建不出来（程序放在只读目录、盘符已满）：退回 exe 目录，至少能跑
    wd := ExeDir;

  // ---- 上下文窗口：配置显式值 > 命令行 > 默认 1M（ctxDefaultWindow）----
  // 不再按模型名猜：猜小了会提前折叠，长材料读一半就被摘要。
  ctxWin := ec.ContextWindow;
  if ctxWin <= 0 then
    ctxWin := ctxDefaultWindow;
  if opt.CtxWindow > 0 then
    ctxWin := opt.CtxWindow;

  FProv := TProvider.Create;
  FProv.BaseURL := ec.BaseURL;
  FProv.APIKey := key;
  FProv.Model := FModel;
  FProv.Stream := stream;
  FProv.ContextWindow := ctxWin;

  // ---- 环境自检：决定注册哪些工具，也进系统提示 ----
  FEnv := DetectSystemEnv;
  Note2('[环境] ' + EnvDescribe(FEnv), '[Environment] ' + EnvDescribe(FEnv));

  // ---- 技能 ----
  FSkillsDir := ResolveDataDir(opt.SkillsDir, 'skills');
  FSkills := TSkillStore.Create(FSkillsDir);
  if FCfg.SkillsEnabled.Set_ then
    FSkills.SetEnabled(FCfg.SkillsEnabled.Val)
  else
    { 配置里没写过：默认关闭，用户到设置页勾上才启用 }
    FSkills.SetEnabled(False);
  if Length(FCfg.SkillsDisabled) > 0 then
    FSkills.SetDisabled(FCfg.SkillsDisabled);
  if opt.NoSkills then
    FSkills.SetEnabled(False);
  Note2(Format('[技能] %d 个（%s）', [Length(FSkills.List), FSkillsDir]), Format('[Skills] %d (%s)', [Length(FSkills.List), FSkillsDir]));

  // ---- 记忆 ----
  FMemoryDir := ResolveDataDir(opt.MemoryDir, 'memory');
  FMem := TMemoryStore.Create(FMemoryDir);
  if FCfg.MemoryEnabled.Set_ then
    FMem.SetEnabled(FCfg.MemoryEnabled.Val)
  else
    FMem.SetEnabled(True);
  if opt.NoMemory then
    FMem.SetEnabled(False);
  Note2(Format('[记忆] %d 条（%s）', [FMem.Count, FMemoryDir]), Format('[Memory] %d entries (%s)', [FMem.Count, FMemoryDir]));

  // ---- MCP ----
  { 默认不启动：MCP 要拉起外部进程、配置写错还会拖慢启动，新装的人
    多半不知道自己配了什么。想用的人在设置里打开，或命令行加 --mcp。 }
  FMcpPath := FindMCPConfig(opt.MCPPath);
  FMcp := TMCPManager.Create;
  if FCfg.MCPEnabled.Set_ then
    FMcp.SetEnabled(FCfg.MCPEnabled.Val)
  else
    FMcp.SetEnabled(False);
  if opt.NoMCP then
    FMcp.SetEnabled(False);
  if FMcpPath <> '' then
  begin
    if not FMcp.Load(FMcpPath, nil) then
      Note2('[MCP] 配置有问题，已跳过：' + FMcpPath, '[MCP] bad config, skipped: ' + FMcpPath)
    else if FMcp.Enabled then
      Note2(Format('[MCP] %d 个服务器（%s）', [Length(FMcp.Statuses), FMcpPath]),
        Format('[MCP] %d servers (%s)', [Length(FMcp.Statuses), FMcpPath]))
    else
      Note2(Format('[MCP] 配置 %d 个服务器，未启用暂不起进程（%s）', [Length(FMcp.Statuses), FMcpPath]),
        Format('[MCP] %d servers configured, not started while disabled (%s)', [Length(FMcp.Statuses), FMcpPath]));
  end
  else
    Note2('[MCP] 未找到 .mcp.json（跳过）', '[MCP] .mcp.json not found (skipped)');

  // ---- 工具超时：配置文件可覆盖，界面不摆这项（高级参数） ----
  SetToolTimeouts(FCfg.ToolTimeoutSec, FCfg.DepTimeoutSec);

  // ---- 网络错误自动重试：只管对话任务里的请求失败，界面不摆这两项 ----
  SetNetRetry(FCfg.NetRetryDelaySec, FCfg.NetRetryTimes);

  { ---- 图片上传：开关 / 上限 / 当前模型的视觉能力 ----
    三件事必须在建注册表之前定下来：wxtools.Defs 一旦跑起来就会按
    VisionUsable 决定注册不注册截图与读图工具，晚一步第一轮就少两个工具。
    能力先按模型名猜，设置页拉到 /models 之后再按接口自报的覆盖。 }
  ApplyVisionConfig(OptBoolOf(FCfg.ImageEnabled, False), FCfg.ImageMaxKB,
    VisionModeOf(FCfg.ImageVision));
  { 工具图片要不要摆进对话区：默认都不摆，只影响界面 }
  ApplyToolImageDisplay(OptBoolOf(FCfg.ImageShowShot, False),
    OptBoolOf(FCfg.ImageShowRead, False));
  VisionModelFlag := ModelVisionFromName(FModel);

  // ---- 推理强度 / 开关：设置页可改，这里把上次的值透传给 Provider ----
  SetReasoningEffort(FCfg.ReasoningEffort);
  if FCfg.EnableThinking.Set_ then
  begin
    if FCfg.EnableThinking.Val then
      SetEnableThinking(1)
    else
      SetEnableThinking(0);
  end
  else
    SetEnableThinking(-1);

  // ---- 注册表 ----
  FReg := TRegistry.Create;
  FReg.Mem := FMem;
  FReg.Skills := FSkills;
  FReg.MCP := FMcp;
  FReg.Env := FEnv;
  FReg.SetWorkDirSafe(wd);
  if FCfg.ReadOnly.Set_ then
    FReg.SetReadOnly(FCfg.ReadOnly.Val);

  // ---- 防死循环参数：默认值 → 命令行 → 配置文件覆盖 ----
  { 这里**不要**再写 g.Disabled := False：总开关的默认值是「关」，
    由 DefaultGuardConfig 给（见 wxguard），这一行曾把它硬顶回「开」，
    于是新装的设置页里「启用限制」总是勾着的。 }
  g := GuardConfigFrom(FCfg);
  g.NoBudget := False;
  g.NoRepeat := False;
  g.NoStale := False;
  if FCfg.Guard.Set_ then
    g.Disabled := not FCfg.Guard.Val;
  if FCfg.GuardNoBudget.Set_ then
    g.NoBudget := FCfg.GuardNoBudget.Val;
  if FCfg.GuardNoRepeat.Set_ then
    g.NoRepeat := FCfg.GuardNoRepeat.Val;
  if FCfg.GuardNoStale.Set_ then
    g.NoStale := FCfg.GuardNoStale.Val;
  // 命令行是「我这次就要关掉」，不能被配置文件里的 true 顶回去
  if opt.NoGuard then
    g.Disabled := True;
  if opt.NoBudget then
    g.NoBudget := True;
  if opt.NoRepeat then
    g.NoRepeat := True;
  if opt.NoStale then
    g.NoStale := True;
  g := SanitizeGuard(g);
  Note2('[限制] ' + GuardNote(g), '[Guards] ' + GuardNote(g));
  Note2('[工作目录] 默认 ' + wd + '（每个会话可各自指定）', '[Workdir] default ' + wd + ' (each conversation can override it)');
  Note2(Format('[上下文] 窗口 %s tokens', [GroupDigits(ctxWin)]), Format('[Context] window %s tokens', [GroupDigits(ctxWin)]));

  // ---- 会话中枢 ----
  FHub := THub.Create(FCfg, FCfgPath, FEngine, FProv, FReg, FSkills, FMem, FMcp,
    FEnv, FSystem, g);
  FHub.RestoreSessions;
  i := Length(FHub.Sessions);
  if i = 0 then
  begin
    FHub.NewSession;
    Note2('[会话] 没有历史，已新建一个', '[Sessions] no history, created a new chat');
  end
  else
    Note2(Format('[会话] 恢复 %d 个', [i]), Format('[Sessions] restored %d', [i]));
end;

destructor TWxApp.Destroy;
begin
  if FHub <> nil then
    FHub.Free;
  if FReg <> nil then
    FReg.Free;
  if FMcp <> nil then
    FMcp.Free;
  if FSkills <> nil then
    FSkills.Free;
  if FMem <> nil then
    FMem.Free;
  if FProv <> nil then
    FProv.Free;
  FNotes.Free;
  FNotesEn.Free;
  inherited Destroy;
end;

procedure TWxApp.Note(const s: string);
begin
  FNotes.Add(s);
  FNotesEn.Add(s);
end;

procedure TWxApp.Note2(const zh, en: string);
begin
  FNotes.Add(zh);
  FNotesEn.Add(en);
end;

function TWxApp.NoteAt(i: Integer): string;
begin
  if (i < 0) or (i >= FNotes.Count) then
    Exit('');
  if (i < FNotesEn.Count) and (FNotesEn[i] <> '') then
    Result := Tr(FNotes[i], FNotesEn[i])
  else
    Result := FNotes[i];
end;

procedure TWxApp.StartMCPAsync;
begin
  if (FMcp <> nil) and FMcp.Enabled then
    TMCPBootThread.Create(FMcp);
end;

procedure TWxApp.Shutdown;
begin
  if FMcp <> nil then
    FMcp.StopAll;
  BrowserShutdown;
end;

end.
