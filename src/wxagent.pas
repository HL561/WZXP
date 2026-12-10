unit wxagent;
{ 多轮 tools 循环。
  每个会话一个 Agent，持有自己的历史；Provider / Registry 全局共享。
  事件（Event）供界面实时消费，kind 与原版对齐。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, SyncObjs, fpjson, wxtypes, wxutil, wxjson, wxprovider,
  wxtools, wxguard, wxcontext, wxmemo, wxi18n, wxvision, wxprompt;

const
  evTurnStarted  = 'turn_started';
  evTurnDone     = 'turn_done';
  { 对话进行中用户插的话。界面收到后单独插一个用户气泡 }
  evInterject    = 'interject';
  evNotice       = 'notice';
  evErr          = 'err';
  evUsage        = 'usage';
  evContext      = 'context';
  evToolDispatch = 'tool_dispatch';
  evToolResult   = 'tool_result';
  { 模型压缩折叠完成后，把摘要正文丢给界面（显示成一块可展开的折叠条） }
  evFold         = 'fold';

type
  { 工具卡片信息 }
  TWireTool = record
    ID: string;
    Name: string;
    Args: string;
    Output: string;
    Err: string;
    ReadOnly: Boolean;
    { 工具实际执行耗时（毫秒），由 Agent 在 FTools.Execute 前后实测；
      界面用它累计「工具用时」，不含审批弹窗等待。 }
    ElapsedMs: Integer;
  end;

  { 一条插话：用户在工具还在跑的时候发的话，可以带图片 }
  TInterjectMsg = record
    Text: string;
    Images: TStrArr;
  end;
  TInterjectArr = array of TInterjectMsg;
  PInterjectMsg = ^TInterjectMsg;

  TWxEvent = record
    Kind: string;
    Text: string;
    Reasoning: string;
    HasTool: Boolean;
    Tool: TWireTool;
    HasUsage: Boolean;
    Usage: TUsage;
    HasCtx: Boolean;
    Ctx: TContextStats;
    Err: string;
    { 0.53：工具刚拿到的图片（读图 / 截图工具），界面据此摆缩略图 }
    Images: TStrArr;
    { 这条 evInterject 其实是用户插话（不是工具给的图）。界面据此决定：
      缩略图与气泡在点「插话」时已经画过了，这里只把「排队中」去掉 }
    FromUser: Boolean;
  end;

  { 回放历史用的精简消息 }
  TChatItem = record
    Role: string;
    Content: string;
    Fold: Boolean;    // 真 = 历史摘要（早期对话被折叠后的占位）
    { 用户气泡上的图片。0.53 起连路径一起带出去 —— 对话区要画缩略图，
      只给张数画不出来。图片本来就落在工作目录的 images/ 下，路径不会过期。 }
    ImageCount: Integer;
    Images: TStrArr;
  end;
  TChatItemArr = array of TChatItem;

  TWxEmit = procedure(const Ev: TWxEvent) of object;
  TCtxFn = function: string of object;
  TMsgsProc = procedure(const id: string; const msgs: TMessageArr) of object;

  { 工具审批。回调在**工作线程**里被调（不是主线程），实现方要自己 Synchronize
    回主线程弹对话框 —— 否则 LCL 会在非主线程里建窗口，直接崩。 }
  TApproveDecision = (adAllow, adAllowAll, adDeny);
  TApproveFn = function(const toolName, argsJSON: string): TApproveDecision of object;

  TAgent = class
  private
    FProv: TProvider;
    FTools: TRegistry;
    FMu: SyncObjs.TCriticalSection;

    FMsgs: TMessageArr;
    FSystem: string;
    FUsage: TUsage;
    FTitle: string;
    FCreated: TDateTime;
    FUpdated: TDateTime;

    // ---- 上下文窗口 ----
    FContextWindow: Integer;
    FUsedTokens: Integer;
    FFoldedCount: Integer;
    FFoldTimes: Integer;
    FTrimmedCount: Integer;
    FTrimNotices: Integer;
    { 本地 EstimateTokens 和服务端分词器不是一个尺子（中文正文实测差 1.5~2 倍）。
      如果折叠按本地估算算、进度条却显示服务端 prompt_tokens，就会出现
      「明明折叠了，比例就是不掉」：两个数根本不在同一量级。这里按最近一次
      响应的实际用量算一个校准系数，估算 / 折叠 / 显示统一用它换算。 }
    FCalib: Double;
    { 上一次真正发出去的请求体（折叠之后）的估算值，用来算校准系数 }
    FLastEst: Integer;
    { 折叠方式：本地摘要 / 先让模型压缩再一次性折叠（见 wxcontext.TFoldMode）。
      FFoldPct 是一次性折叠掉的比例（百分比）。 }
    FFoldMode: TFoldMode;
    FFoldPct: Integer;

    // ---- 防死循环 ----
    FGuardCfg: TGuardConfig;
    FRunMu: SyncObjs.TCriticalSection;
    FRunning: Boolean;
    FCancelling: Boolean;
    { 插话队列：界面线程随时写，Run 线程在每一步开头取。
      不能复用 FMu —— 一轮全程被 Run 持着，界面插话会直接卡死。 }
    FInterjectMu: SyncObjs.TCriticalSection;
    { 插话队列：元素是 PInterjectMsg（文字 + 图片），由本对象负责释放 }
    FInterjects: TList;

    FMemo: TMemoStore;
    { 每轮结束自动往本会话摘要里追加一行「问了什么 / 答了什么」。
      默认开：重启或上下文折叠后，模型能靠它回忆起之前聊到哪；
      不想要可以在「记忆」页关掉。 }
    FAutoLog: Boolean;
    { 本轮自动流水：提问进来先写一条，模型吐字过程中节流更新同一条，
      收尾再定稿。FLiveLogIndex=-1 表示本轮没开（关掉了或写失败）。 }
    FLiveLogIndex: Integer;
    FLiveLogQuestion: string;
    FLiveAnswer: string;
    FLiveLogMemoRoot: string;
    FLiveLogStamp: TDateTime;
    FLiveLogChars: Integer;
    { false（按需模式）= 不把 FMemo.Prompt（SESSION PURPOSE / MEMO / LOG）
      拼进 messages[0]。AutoLog 仍照常写盘，模型需要时用 memo_list 查。
      关掉这个注入才能让 system 逐轮字节一致，前缀缓存不被每轮流水打断。
      全局记忆不在这里拼 —— 它由 THub.CtxPromptFor 每轮无条件注入。 }
    FMemoPromptInject: Boolean;
    { ---- 工具审批 ----
      只读工具（读文件、列目录、查记忆…）永远直接放行；会改系统的（shell / write_file /
      MCP 写操作）在执行前过一道确认。三种状态：
        ApprovalOn=False     → 功能关掉，谁都不问（老版本行为）
        ApprovalOn + Auto    → 不问，直接执行
        ApprovalOn + 非 Auto → 调 FApproveFn 问用户（可以选「本会话一律允许」）
    }
    FApprovalOn: Boolean;
    FAutoApprove: Boolean;
    FApproveAll: Boolean;      // 本会话点过「一律允许」
    FApproveFn: TApproveFn;
    FCtxFn: TCtxFn;
    FPersist: TMsgsProc;
    FArchive: TMsgsProc;
    FEmit: TWxEmit;
    { 本轮是否已经收过尾。正常结束、软着陆、中止、出错这四条路都要从这里过一遍，
      保证 evTurnDone 有且只有一次 —— 界面靠它把「停止」按钮复位、把输入框解锁；
      少发一次就会一直停在运行中（网络错误那条路以前正是这样）。 }
    FTurnDone: Boolean;
    FID: string;

    { 读侧快照。Run 全程持着 FMu（一轮可能几分钟），界面线程若跟着 Enter
      就会一直等到整轮结束 —— 打开设置窗口时 StateSnapshot 要读 ContextStats，
      表现就是「任务进行中点侧边按钮，整个界面卡死」。
      所以读方法改用 TryEnter：拿不到锁就给上一份快照，绝不阻塞界面。 }
    FSnapTitle: string;
    FSnapTurns: Integer;
    FSnapUsage: TUsage;
    FSnapCtx: TContextStats;
    FSnapUpdated: TDateTime;
    FSnapMsgs: Integer;
    { History 的上一次结果：TryEnter 失败时拿它顶一下（只供显示） }
    FSnapChat: TChatItemArr;
    { 无人值守模式：定时任务在后台跑这一轮时置上。审批一律放行、不弹框 ——
      没人看着屏幕，弹出「需要确认」等于把这一轮永久挂起。 }
    FSilent: Boolean;
    { 「只带本轮」（定时任务用）：这一轮只把 system + 本条提问发出去，会话历史
      先摘下来、跑完再拼回去（见 Run 里的 soloOld 与 MergeSoloHistoryLocked）。
      记录不丢，只是模型看不到之前的轮次。 }
    FSoloTurn: Boolean;

    { 写侧延迟槽。上面那段说的是读；写也一样：Run 全程持着 FMu，
      设置窗口按「保存并应用」时 Apply 会挨个调 SetContextWindow /
      SetGuardConfig / SetSystem，这些方法若跟着 Enter，主线程就被整轮
      任务钉住 —— 更糟的是 agent 此刻可能正等审批（Synchronize 回主线程），
      两边互等就是真死锁：界面不动，点停止也没反应。
      所以写方法也改 TryEnter，拿不到锁就先记在这儿，下一轮开始（以及
      每一步开始）由 ConsumePending 合并进去。 }
    FPendMu: SyncObjs.TCriticalSection;
    FPendGuardSet: Boolean;
    FPendGuard: TGuardConfig;
    FPendWinSet: Boolean;
    FPendWin: Integer;
    FPendSysSet: Boolean;
    FPendSys: string;
    FPendMemoSet: Boolean;
    FPendMemoNew: TMemoStore;
    FPendFoldSet: Boolean;
    FPendFoldMode: TFoldMode;
    FPendFoldPct: Integer;
    { 同一回合里最多折几次：只折摘要的空转会被前面的判断拦住，但「每折一次
      只掉一点」的长回合仍可能折很多次，留个上限免得一轮里烧掉几十次压缩请求 }
    FFoldsThisTurn: Integer;

    { 必须在持着 FMu 的时候调 }
    procedure ConsumePending;
    { 在持 FMu 的 Run 线程里调：把界面插的话接进本轮消息、发事件、落盘 }
    procedure ConsumeInterjectsLocked(soloOn: Boolean);
    { 释放插话队列里的记录（调用方持有 FInterjectMu） }
    procedure FreeInterjectsLocked;
    { 把 screenshot / read_image 攒下的图片补成一条带图的 user 消息。
      为什么要另起一条消息：OpenAI 协议里图片只能出现在 user 消息的 content
      数组里，tool 消息的 content 必须是纯文本 —— 直接塞给 tool 消息，
      轻则网关忽略、重则 400。补在工具结果后面，位置也刚好：
      模型读到「截图已就绪」这句工具输出，紧接着就看到那张图。 }
    procedure ConsumeToolImagesLocked(soloOn: Boolean);
    { show_image 攒下的图：只发事件给界面画缩略图，不进 FMsgs }
    procedure ConsumeShownImagesLocked(soloOn: Boolean);
    procedure SetSystemLocked(const s: string);
    procedure SnapLocked;
    function SnapshotLocked: TMessageArr;
    { 本轮最后一条有内容的助手回复，自动流水用（以工具调用收尾时可能为空） }
    function LastAnswerLocked: string;
    { 自动流水过程中落盘（都在持 FMu 的 Run 线程里调） }
    procedure LiveLogBegin(const q: string);
    procedure LiveLogFeed(const s: string);
    procedure LiveLogEnd;
    { 回合进行中的消息落盘。soloOn 时内存里是裁过的历史，交给 finally 合并后写 }
    procedure PersistStepLocked(soloOn: Boolean);
    procedure RefreshSystemLocked;
    procedure ProvEmit(const kind, text: string);
    function ShouldCancel: Boolean;
    { 对话任务进行中的请求：网络错误按配置自动等待并重发「继续」。
      只包 Run 主循环那一次 Chat，不碰压缩折叠 / 软着陆 / 余额 / 模型列表。
      返回 True 表示拿到可用 res；返回 False 时 errText 已设好且事件已发。 }
    function ChatWithNetRetry(defs: TJSONArray; out res: TProviderResult;
      out errText: string): Boolean;
    procedure SendEvent(const Ev: TWxEvent);
    { 幂等收尾：本轮第一次调才真的发 evTurnDone }
    procedure SendTurnDone;
    procedure EmitCtxOf(const st: TContextStats);
    function ContextStatsLocked: TContextStats;
    { 本地估算 → 真实 token 的换算（乘校准系数） }
    function PTok(n: Integer): Integer;
    function EstimateAllLocked(toolTokens: Integer): Integer;
    function PreflightLocked(toolTokens: Integer): TStrArr;
    function HardTrimLocked(toolTokens, limit: Integer;
      out dropped, before, after: Integer): Boolean;
    { floorTok：上一轮服务端报的实际 prompt（下限）。估算偏低时按它判阈值，
      折叠后的余量自然就落在真实尺度上。 }
    function CompactLocked(toolTokens, floorTok: Integer;
      out dropped, before, after: Integer): Boolean;
    { 模型压缩折叠：先把要折掉的那段交给模型汇总，拿到摘要后再一次性折掉
      FFoldPct。失败（没网 / 模型没吐字 / 用户点了停止）返回 False，调用方
      回落到本地的 CompactLocked —— 窗口该保还是要保。 }
    function CompactByModelLocked(toolTokens, floorTok: Integer;
      out dropped, before, after: Integer; out err: string): Boolean;
    { 摘要请求的流式回调：只放行 notice（TLS 桥之类的提示），正文一律丢掉 ——
      摘要是一次内部工序，逐字灌进当前气泡会把正常回答搅乱。 }
    procedure SilentEmit(const kind, text: string);
    procedure RestoreFoldStatsLocked;
    { 「只带本轮」收尾：把这一轮新产生的消息接回原来那段历史后面（system /
      旧历史 / 本轮）。顺序靠 firstNew 区分，因为 system 始终在 [0]。 }
    procedure MergeSoloHistoryLocked(const old: TMessageArr);
    procedure SoftLandLocked(const reason, reasonEn: string);
    procedure EmitStop;
  public
    constructor Create(p: TProvider; t: TRegistry; const systemText: string;
      const cfg: TGuardConfig);
    destructor Destroy; override;

    property ID: string read FID write FID;
    property Memo: TMemoStore read FMemo;
    property Tools: TRegistry read FTools;
    property Prov: TProvider read FProv;

    procedure SetArchive(fn: TMsgsProc);
    procedure SetContextFn(fn: TCtxFn);
    procedure SetPersist(fn: TMsgsProc);
    { 换摘要存储。返回 False 表示 agent 正在跑（拿不到锁），已记在待应用槽里，
      旧对象得等 ConsumePending 时由 agent 释放，调用方不要自己 Free。 }
    function SetMemo(m: TMemoStore): Boolean;
    { 自动记录每轮对话流水（默认开，可在「记忆」页关掉） }
    procedure SetAutoLog(b: Boolean);
    function AutoLog: Boolean;
    { 是否每轮把会话摘要 / 流水注入 system。Hub 按 memory.on_demand 设置。 }
    procedure SetMemoPromptInject(b: Boolean);
    function MemoPromptInject: Boolean;
    { 工具审批：on_ = 是否启用；auto_ = 自动批准（不弹框） }
    procedure SetApproval(on_, auto_: Boolean);
    procedure SetApproveFn(fn: TApproveFn);
    { 无人值守：置上之后这一轮的工具审批直接放行、不弹框。只给「定时任务」
      后台跑用 —— 那时没有人在屏幕前，弹出来的确认框会一直挂着。 }
    procedure SetSilent(b: Boolean);
    { 只影响「下一轮怎么拼上下文」：True = 不把会话历史发出去（定时任务用）。
      历史本身照旧保留并追加，只是这一轮模型看不到 —— 跑完再拼回去。 }
    procedure SetSolo(b: Boolean);
    { 清掉「本会话一律允许」：改审批设置、切会话时调 }
    procedure ResetApproveAll;
    function ApprovalOn: Boolean;
    function Purpose: string;
    procedure Restore(const msgs: TMessageArr);
    procedure SetSystem(const s: string);
    procedure SetGuardConfig(const cfg: TGuardConfig);
    function GuardConfig: TGuardConfig;
    procedure SetContextWindow(n: Integer);
    { 折叠方式：modeKey 是配置里的字符串（'local' / 'model'），pct 是
      一次性折叠的比例（百分比，20~80，<=0 用默认 50）。 }
    procedure SetFoldPolicy(const modeKey: string; pct: Integer);
    function FoldModeNow: TFoldMode;
    function FoldPctNow: Integer;
    procedure Clear;
    { 把当前消息立即落盘。正常回合由 Run 的 finally 负责保存，但「命令类定时任务」
      这类不经过模型的路径写完历史后得自己叫一次 —— 否则重启就丢。 }
    procedure PersistNow;
    function History: TChatItemArr;
    procedure Meta(out title: string; out turns: Integer; out usage: TUsage);
    { 当前自动标题（Meta 用的是 out 参数，这里给一个直接取值的形式） }
    function TitleText: string;
    { 把落盘的自动标题续回来（只在还没算过标题时生效） }
    procedure SeedTitle(const t: string);
    function UpdatedAt: TDateTime;
    function ContextStats: TContextStats;
    function MessageCount: Integer;
    function Snapshot: TMessageArr;
    { 本会话累计 token（重启后从 session.json 恢复，侧栏进度条要用） }
    function UsageTotal: Integer;
    procedure SetUsageTotal(n: Integer);
    { 完整用量快照 / 恢复：缓存命中数也要落盘，否则重启后侧栏又变回「未提供」 }
    function UsageSnapshot: TUsage;
    procedure SetUsage(const u: TUsage);

    function Stop: Boolean;
    function Running: Boolean;
    function Stopped: Boolean;

    { 对话任务进行中插话。返回 False = 这一轮已经结束（调用方按普通新消息处理） }
    { 插话：text 里的图片路径会跟着这条 user 消息一起进上下文；
      images 为空就是纯文字插话 }
    function Interject(const text: string; const images: TStrArr): Boolean;
    { 取走没来得及在当前轮消费的插话，交给界面续成下一轮 }
    function TakeInterjects(out items: TInterjectArr): Boolean;

    { images 是界面附上来的图片本地路径（可为空）。空数组就是老行为。 }
    procedure Run(const userText: string; Emit: TWxEmit; const images: TStrArr = nil);
  end;

function MakeTitle(const text: string): string;
function EmptyEvent(const kind: string): TWxEvent;
function EventNotice(const text: string): TWxEvent;
function EventErr(const text: string): TWxEvent;
function SliceMsgs(const a: TMessageArr; from_, to_: Integer): TMessageArr;
function ConcatMsgs(const a, b: TMessageArr): TMessageArr;

implementation

{ 工具执行耗时：直接绑 kernel32，跟 wxui 里那份各编各的，避免为计时引 Windows 单元 }
function AgentTickCount: DWORD; stdcall; external 'kernel32' name 'GetTickCount';

function MakeTitle(const text: string): string;
var
  t: string;
  n: Integer;
begin
  t := TrimU(ReplaceStr(text, #10, ' '));
  n := UTF8Len(t);
  // 按字符数截断（ClipRunes 自己会补省略号，别再加一个）
  if n > 22 then
    Result := ClipRunes(t, 22)
  else
    Result := t;
end;

function EmptyEvent(const kind: string): TWxEvent;
begin
  Result.Kind := kind;
  Result.Text := '';
  Result.Reasoning := '';
  Result.HasTool := False;
  Result.Tool.ID := '';
  Result.Tool.Name := '';
  Result.Tool.Args := '';
  Result.Tool.Output := '';
  Result.Tool.Err := '';
  Result.Tool.ReadOnly := False;
  Result.Tool.ElapsedMs := 0;
  Result.HasUsage := False;
  Result.Usage := EmptyUsage;
  Result.HasCtx := False;
  Result.Ctx.Window := 0;
  Result.Ctx.Usable := 0;
  Result.Ctx.Reserve := 0;
  Result.Ctx.Used := 0;
  Result.Ctx.Messages := 0;
  Result.Ctx.Folded := 0;
  Result.Ctx.Folds := 0;
  Result.Ctx.Trimmed := 0;
  Result.Ctx.Percent := 0;
  Result.Err := '';
  { 动态数组字段不清会带着栈上的垃圾，界面 Length(Ev.Images) 就会乱跳 }
  Result.Images := nil;
  Result.FromUser := False;
end;

function EventNotice(const text: string): TWxEvent;
begin
  Result := EmptyEvent(evNotice);
  Result.Text := text;
end;

function EventErr(const text: string): TWxEvent;
begin
  Result := EmptyEvent(evErr);
  Result.Err := text;
end;

function SliceMsgs(const a: TMessageArr; from_, to_: Integer): TMessageArr;
var
  i, n: Integer;
begin
  n := to_ - from_;
  if n <= 0 then
    Exit(nil);
  SetLength(Result, n);
  for i := 0 to n - 1 do
    Result[i] := a[from_ + i];
end;

function ConcatMsgs(const a, b: TMessageArr): TMessageArr;
var
  i, na: Integer;
begin
  na := Length(a);
  SetLength(Result, na + Length(b));
  for i := 0 to na - 1 do
    Result[i] := a[i];
  for i := 0 to Length(b) - 1 do
    Result[na + i] := b[i];
end;

{ =========================================================
   构造 / 生命周期
  ========================================================= }

constructor TAgent.Create(p: TProvider; t: TRegistry; const systemText: string;
  const cfg: TGuardConfig);
begin
  inherited Create;
  FProv := p;
  FTools := t;
  FSystem := systemText;
  FGuardCfg := SanitizeGuard(cfg);
  FCreated := Now;
  FUpdated := FCreated;
  FMu := SyncObjs.TCriticalSection.Create;
  FRunMu := SyncObjs.TCriticalSection.Create;
  FInterjectMu := SyncObjs.TCriticalSection.Create;
  FInterjects := TList.Create;
  FPendMu := SyncObjs.TCriticalSection.Create;
  FRunning := False;
  FCancelling := False;
  FSilent := False;
  FSoloTurn := False;
  FCalib := 1.0;
  FLastEst := 0;
  { 默认本地摘要：不额外发请求、不花钱。Hub 按配置覆盖（fold_mode=model）。 }
  FFoldMode := fmLocal;
  FFoldPct := ctxFoldPctDef;
  FFoldsThisTurn := 0;
  FUsage := EmptyUsage;
  FSnapUsage := EmptyUsage;
  SetLength(FMsgs, 0);
  FAutoLog := True;
  FLiveLogIndex := -1;
  FLiveLogQuestion := '';
  FLiveAnswer := '';
  FLiveLogMemoRoot := '';
  FLiveLogStamp := 0;
  FLiveLogChars := 0;
  { Hub 会在 AttachSessionLocked 里按配置覆盖；这里先给旧行为兜底，
    免得无界面直接构造 agent 的测试/工具突然少了上下文。 }
  FMemoPromptInject := True;
  if p <> nil then
    FContextWindow := p.ContextWindow;
  if systemText <> '' then
    AddMessage(FMsgs, NewMessage(RoleSystem, systemText));
end;

destructor TAgent.Destroy;
begin
  // 排队中的摘要存储没人领了，归自己清掉（正常路径下由 ConsumePending 换走）
  if FPendMemoNew <> nil then
  begin
    FPendMemoNew.Free;
    FPendMemoNew := nil;
  end;
  FPendMu.Free;
  FreeInterjectsLocked;
  FInterjects.Free;
  FInterjectMu.Free;
  FMu.Free;
  FRunMu.Free;
  inherited Destroy;
end;

procedure TAgent.SetArchive(fn: TMsgsProc);
begin
  FMu.Enter;
  try
    FArchive := fn;
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.SetContextFn(fn: TCtxFn);
begin
  FMu.Enter;
  try
    FCtxFn := fn;
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.SetPersist(fn: TMsgsProc);
begin
  FMu.Enter;
  try
    FPersist := fn;
  finally
    FMu.Leave;
  end;
end;

function TAgent.SetMemo(m: TMemoStore): Boolean;
begin
  Result := False;
  if not FMu.TryEnter then
  begin
    // 任务正在跑：先记着，等这一轮结束再换
    FPendMu.Enter;
    try
      if FPendMemoNew <> nil then
        // 运行中连着改两次目录：前一个还没被用上就作废了，TSession 也已经指向
        // 后一个，这里 Free 不会留下悬空指针
        FPendMemoNew.Free;
      FPendMemoNew := m;
      FPendMemoSet := True;
    finally
      FPendMu.Leave;
    end;
    Exit;
  end;
  try
    FMemo := m;
    RefreshSystemLocked;
    Result := True;
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.SetAutoLog(b: Boolean);
begin
  FAutoLog := b;
end;

function TAgent.AutoLog: Boolean;
begin
  Result := FAutoLog;
end;

procedure TAgent.SetMemoPromptInject(b: Boolean);
begin
  FMemoPromptInject := b;
end;

function TAgent.MemoPromptInject: Boolean;
begin
  Result := FMemoPromptInject;
end;

procedure TAgent.SetApproval(on_, auto_: Boolean);
begin
  if (FApprovalOn <> on_) or (FAutoApprove <> auto_) then
    FApproveAll := False;      // 改了设置就别再沿用上一次的「一律允许」
  FApprovalOn := on_;
  FAutoApprove := auto_;
end;

procedure TAgent.SetApproveFn(fn: TApproveFn);
begin
  FApproveFn := fn;
end;

procedure TAgent.SetSilent(b: Boolean);
begin
  FSilent := b;
end;

procedure TAgent.SetSolo(b: Boolean);
begin
  FSoloTurn := b;
end;

procedure TAgent.ResetApproveAll;
begin
  FApproveAll := False;
end;

function TAgent.ApprovalOn: Boolean;
begin
  Result := FApprovalOn;
end;

function TAgent.Purpose: string;
var
  m: TMemoStore;
begin
  FMu.Enter;
  try
    m := FMemo;
  finally
    FMu.Leave;
  end;
  if m = nil then
    Result := ''
  else
    Result := m.Purpose;
end;

procedure TAgent.Restore(const msgs: TMessageArr);
var
  i, n: Integer;
  tmp: TMessageArr;
begin
  FMu.Enter;
  try
    if Length(msgs) = 0 then
      Exit;
    FMsgs := Copy(msgs, 0, Length(msgs));
    if FSystem <> '' then
    begin
      if (Length(FMsgs) > 0) and (FMsgs[0].Role = RoleSystem) then
        FMsgs[0].Content := FSystem
      else
      begin
        SetLength(tmp, Length(FMsgs) + 1);
        tmp[0] := NewMessage(RoleSystem, FSystem);
        for i := 0 to High(FMsgs) do
          tmp[i + 1] := FMsgs[i];
        FMsgs := tmp;
      end;
    end;
    for i := 0 to High(FMsgs) do
      if (FMsgs[i].Role = RoleUser) and (FTitle = '') and
        (not IsFoldSummary(FMsgs[i].Content)) then
        FTitle := MakeTitle(FMsgs[i].Content);
    n := 0;
    RestoreFoldStatsLocked;
    { 重启 / 切会话回来时把上下文占用算出来。以前这里不重算，侧栏就是
      「上下文 0%、0 tok」，看着像没恢复历史，其实消息都在。 }
    FUsedTokens := EstimateAllLocked(0);
    FLastEst := FUsedTokens;
    { 老版本没存累计用量（session.json 里没有 tokens 键）。这时拿当前上下文规模
      当个下限，总比显示「用量 0%」强；Hub 随后会用存下来的真实值覆盖它。 }
    if FUsage.TotalTokens <= 0 then
    begin
      FUsage.TotalTokens := FUsedTokens;
      FSnapUsage := FUsage;
    end;
  finally
    FMu.Leave;
  end;
end;

function TAgent.SnapshotLocked: TMessageArr;
begin
  Result := Copy(FMsgs, 0, Length(FMsgs));
end;

procedure TAgent.MergeSoloHistoryLocked(const old: TMessageArr);
var
  merged: TMessageArr;
  i, n, firstNew: Integer;
begin
  firstNew := 0;
  if (Length(FMsgs) > 0) and (FMsgs[0].Role = RoleSystem) then
    firstNew := 1;
  SetLength(merged, firstNew + Length(old) + (Length(FMsgs) - firstNew));
  n := 0;
  for i := 0 to firstNew - 1 do
  begin
    merged[n] := FMsgs[i];
    Inc(n);
  end;
  for i := 0 to High(old) do
  begin
    merged[n] := old[i];
    Inc(n);
  end;
  for i := firstNew to High(FMsgs) do
  begin
    merged[n] := FMsgs[i];
    Inc(n);
  end;
  FMsgs := merged;
  { 长度变了：折叠计数与会话占用都得重算，否则侧栏 / 折叠阈值还按「只有本轮」
    那个小数字算，等于把一次长会话当成刚开的新会话。 }
  RestoreFoldStatsLocked;
  FUsedTokens := EstimateAllLocked(0);
  FLastEst := FUsedTokens;
  FUpdated := Now;
end;

function TAgent.LastAnswerLocked: string;
var
  i: Integer;
begin
  Result := '';
  for i := High(FMsgs) downto 0 do
    if (FMsgs[i].Role = RoleAssistant) and (TrimU(FMsgs[i].Content) <> '') then
      Exit(FMsgs[i].Content);
end;

procedure TAgent.LiveLogBegin(const q: string);
var
  idx: Integer;
begin
  FLiveLogIndex := -1;
  FLiveLogQuestion := q;
  FLiveAnswer := '';
  FLiveLogStamp := Now;
  FLiveLogChars := 0;
  if (not FAutoLog) or (FMemo = nil) then
    Exit;
  { 运行途中换过记忆目录时，旧条目留在旧文件里，别错写到新目录的同号条目上 }
  FLiveLogMemoRoot := FMemo.Root;
  if FMemo.AddLogEntry('问：' + q + ' ｜ 答：', idx) then
    FLiveLogIndex := idx;
end;

procedure TAgent.LiveLogFeed(const s: string);
var
  full: string;
begin
  if s = '' then
    Exit;
  FLiveAnswer := FLiveAnswer + s;
  Inc(FLiveLogChars, UTF8Len(s));
  if FLiveLogIndex < 0 then
    Exit;
  { 每来一段就整份重写太费盘：攒够 120 字或过了 1 秒再刷一次。
    磁盘上始终有当前这一条，只是不一定逐字同步。 }
  if (FLiveLogChars < 120) and ((Now - FLiveLogStamp) < 1 / 86400) then
    Exit;
  if (FMemo = nil) or (FMemo.Root <> FLiveLogMemoRoot) then
    Exit;
  full := '问：' + FLiveLogQuestion + ' ｜ 答：' + MemoClip(FLiveAnswer, 200);
  FMemo.UpdateLogEntry(FLiveLogIndex, full);
  FLiveLogStamp := Now;
  FLiveLogChars := 0;
end;

procedure TAgent.LiveLogEnd;
var
  answer, full: string;
begin
  if FLiveLogIndex < 0 then
    Exit;
  try
    if (FMemo <> nil) and (FMemo.Root = FLiveLogMemoRoot) then
    begin
      answer := LastAnswerLocked;
      if answer = '' then
        answer := FLiveAnswer;
      full := '问：' + FLiveLogQuestion + ' ｜ 答：' + MemoClip(answer, 200);
      FMemo.UpdateLogEntry(FLiveLogIndex, full);
    end;
  finally
    FLiveLogIndex := -1;
    FLiveLogQuestion := '';
    FLiveAnswer := '';
    FLiveLogMemoRoot := '';
  end;
end;

procedure TAgent.PersistStepLocked(soloOn: Boolean);
begin
  if (not Assigned(FPersist)) or soloOn then
    Exit;
  try
    FPersist(FID, SnapshotLocked);
  except
    // 中途写盘失败不打断这一轮，finally 里还会再写一次
  end;
end;

procedure TAgent.FreeInterjectsLocked;
var
  i: Integer;
  p: PInterjectMsg;
begin
  for i := 0 to FInterjects.Count - 1 do
  begin
    p := PInterjectMsg(FInterjects[i]);
    { 记录里带 string / 动态数组，Dispose 会走终结表；对 nil 走终结表会解引用，
      取队列时已经把指针置空，这里必须判空，否则后台线程直接 Access violation }
    if p <> nil then
      Dispose(p);
    FInterjects[i] := nil;
  end;
  FInterjects.Clear;
end;

function TAgent.Interject(const text: string; const images: TStrArr): Boolean;
var
  t: string;
  p: PInterjectMsg;
  i: Integer;
begin
  Result := False;
  t := TrimU(text);
  FRunMu.Enter;
  try
    if not FRunning then
      Exit;
  finally
    FRunMu.Leave;
  end;
  New(p);
  p^.Text := t;
  p^.Images := nil;
  for i := 0 to High(images) do
    if TrimU(images[i]) <> '' then
    begin
      SetLength(p^.Images, Length(p^.Images) + 1);
      p^.Images[High(p^.Images)] := images[i];
    end;
  { 纯图插话是允许的：只要带了图就能进队列；两样都空才丢 }
  if (t = '') and (Length(p^.Images) = 0) then
  begin
    Dispose(p);
    Exit;
  end;
  FInterjectMu.Enter;
  try
    FInterjects.Add(p);
    Result := True;
  finally
    FInterjectMu.Leave;
  end;
end;

function TAgent.TakeInterjects(out items: TInterjectArr): Boolean;
var
  i: Integer;
  p: PInterjectMsg;
begin
  items := nil;
  FInterjectMu.Enter;
  try
    Result := FInterjects.Count > 0;
    if not Result then
      Exit;
    SetLength(items, FInterjects.Count);
    for i := 0 to FInterjects.Count - 1 do
    begin
      p := PInterjectMsg(FInterjects[i]);
      if p = nil then
        Continue;
      items[i] := p^;          // 记录按值拷走（数组/字符串引用计数 +1）
      Dispose(p);              // 队列那份立刻释放，items 手里还有引用
      FInterjects[i] := nil;
    end;
    FInterjects.Clear;
  finally
    FInterjectMu.Leave;
  end;
end;

procedure TAgent.ConsumeInterjectsLocked(soloOn: Boolean);
var
  items: TInterjectArr;
  i, k: Integer;
  ev: TWxEvent;
  m: TMessage;
begin
  if not TakeInterjects(items) then
    Exit;
  for i := 0 to High(items) do
  begin
    { 图片跟文字同一条 user 消息：模型看到的顺序和用户发的一致 }
    m := NewMessage(RoleUser, items[i].Text);
    for k := 0 to High(items[i].Images) do
      AttachImage(m, items[i].Images[k]);
    AddMessage(FMsgs, m);
    ev := EmptyEvent(evInterject);
    ev.Text := items[i].Text;
    ev.FromUser := True;
    if Length(items[i].Images) > 0 then
      ev.Images := items[i].Images;
    SendEvent(ev);
  end;
  PersistStepLocked(soloOn);
end;

{ show_image：模型跑脚本画了张图、想摆给用户看时走这条。
  跟 ConsumeToolImagesLocked 的区别是**不进 FMsgs** —— 用户看得到就行，
  再塞回上下文只是白烧 token（何况文本模型根本吃不了图）。 }
procedure TAgent.ConsumeShownImagesLocked(soloOn: Boolean);
var
  imgs: TStrArr;
  ev: TWxEvent;
  i: Integer;
begin
  if FTools = nil then
    Exit;
  imgs := FTools.TakeShownImages;
  if Length(imgs) = 0 then
    Exit;
  { 路径挂到最后一条消息（就是刚加进来的那条 tool 结果）上，随 messages.jsonl 落盘：
    show_image 的图不进上下文，但重开会话时还要能看见缩略图，只能这么存。 }
  if Length(FMsgs) > 0 then
  begin
    for i := 0 to High(imgs) do
      AttachShownImage(FMsgs[High(FMsgs)], imgs[i]);
    PersistStepLocked(soloOn);
  end;
  ev := EmptyEvent(evInterject);
  ev.Text := '';          // 没有气泡文字：只有缩略图
  ev.Images := imgs;
  SendEvent(ev);
end;

procedure TAgent.ConsumeToolImagesLocked(soloOn: Boolean);
var
  imgs, kinds, shown: TStrArr;
  i: Integer;
  m: TMessage;
  ev: TWxEvent;
begin
  if FTools = nil then
    Exit;
  imgs := FTools.TakePendingImagesEx(kinds);
  if Length(imgs) = 0 then
    Exit;
  { 一条消息最多带 visionMaxPerMessage 张，多的留到下一轮：
    单条消息里堆六七张图，token 会炸，而且多数网关有硬上限。 }
  if Length(imgs) > visionMaxPerMessage then
    SetLength(imgs, visionMaxPerMessage);
  m := NewMessage(RoleUser, Tr('（这是刚才调用工具拿到的图片）',
    '(Image from the tool call above)'));
  for i := 0 to High(imgs) do
    AttachImage(m, imgs[i]);
  AddMessage(FMsgs, m);

  { 界面要不要把这几张摆出来，按用户的两个开关分别判断（默认都不摆）。
    模型该看的照看不误 —— 这里只决定对话区画不画。 }
  SetLength(shown, 0);
  for i := 0 to High(imgs) do
  begin
    if ((i <= High(kinds)) and (kinds[i] = 'screenshot') and VisionShowScreenshot) or
       ((i <= High(kinds)) and (kinds[i] = 'read_image') and VisionShowReadImage) or
       ((i > High(kinds)) or (kinds[i] = '')) then
    begin
      SetLength(shown, Length(shown) + 1);
      shown[High(shown)] := imgs[i];
    end;
  end;

  if Length(shown) > 0 then
  begin
    ev := EmptyEvent(evInterject);
    ev.Text := MessageImageNote(m);
    ev.Images := shown;
    SendEvent(ev);
  end;
  PersistStepLocked(soloOn);
end;

function TAgent.Snapshot: TMessageArr;
begin
  FMu.Enter;
  try
    Result := SnapshotLocked;
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.RefreshSystemLocked;
var
  full: string;
  tmp: TMessageArr;
  i: Integer;
begin
  full := FSystem;
  { 看图那一条只在 screenshot / read_image 真的注册时才拼进去。
    工具不在还留着说明，模型会去调一个不存在的工具，白费一轮还让用户看见
    「工具不存在」。每轮现算，所以切模型 / 开关图片上传之后自动跟着变。
    它接在 FSystem 之后、动态段之前，同一状态下逐轮字节一致，不影响缓存。 }
  if VisionUsable then
    full := full + VisionPromptNote;
  if Assigned(FCtxFn) then
    full := full + FCtxFn();
  { 按需模式下不注入会话摘要 / 流水：它们每轮都在变，放在 messages[0]
    会把后面所有历史消息挤出可缓存前缀。模型需要时用 memo_list 查。 }
  if FMemoPromptInject and (FMemo <> nil) then
    full := full + FMemo.Prompt;
  if (Length(FMsgs) > 0) and (FMsgs[0].Role = RoleSystem) then
    FMsgs[0].Content := full
  else
  begin
    SetLength(tmp, Length(FMsgs) + 1);
    tmp[0] := NewMessage(RoleSystem, full);
    for i := 0 to High(FMsgs) do
      tmp[i + 1] := FMsgs[i];
    FMsgs := tmp;
  end;
end;

procedure TAgent.SetSystem(const s: string);
begin
  if TrimU(s) = '' then
    Exit;
  if not FMu.TryEnter then
  begin
    FPendMu.Enter;
    try
      FPendSys := s;
      FPendSysSet := True;
    finally
      FPendMu.Leave;
    end;
    Exit;
  end;
  try
    SetSystemLocked(s);
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.SetSystemLocked(const s: string);
var
  tmp: TMessageArr;
  i: Integer;
begin
  FSystem := s;
  if (Length(FMsgs) > 0) and (FMsgs[0].Role = RoleSystem) then
    FMsgs[0].Content := s
  else
  begin
    SetLength(tmp, Length(FMsgs) + 1);
    tmp[0] := NewMessage(RoleSystem, s);
    for i := 0 to High(FMsgs) do
      tmp[i + 1] := FMsgs[i];
    FMsgs := tmp;
  end;
end;

procedure TAgent.SetGuardConfig(const cfg: TGuardConfig);
begin
  if not FMu.TryEnter then
  begin
    FPendMu.Enter;
    try
      FPendGuard := cfg;
      FPendGuardSet := True;
    finally
      FPendMu.Leave;
    end;
    Exit;
  end;
  try
    FGuardCfg := SanitizeGuard(cfg);
  finally
    FMu.Leave;
  end;
end;

function TAgent.GuardConfig: TGuardConfig;
begin
  FMu.Enter;
  try
    Result := FGuardCfg;
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.SetContextWindow(n: Integer);
begin
  if not FMu.TryEnter then
  begin
    FPendMu.Enter;
    try
      FPendWin := n;
      FPendWinSet := True;
    finally
      FPendMu.Leave;
    end;
    Exit;
  end;
  try
    FContextWindow := n;
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.SetFoldPolicy(const modeKey: string; pct: Integer);
begin
  { 跟 SetContextWindow 同一个套路：拿不到锁（agent 正在跑）就记进待应用槽，
    下一轮 / 下一步开头由 ConsumePending 合并。同步改会跟整轮任务互等。 }
  if not FMu.TryEnter then
  begin
    FPendMu.Enter;
    try
      FPendFoldMode := FoldModeOf(modeKey);
      FPendFoldPct := SanitizeFoldPct(pct);
      FPendFoldSet := True;
    finally
      FPendMu.Leave;
    end;
    Exit;
  end;
  try
    FFoldMode := FoldModeOf(modeKey);
    FFoldPct := SanitizeFoldPct(pct);
  finally
    FMu.Leave;
  end;
end;

function TAgent.FoldModeNow: TFoldMode;
begin
  if FMu.TryEnter then
    try
      Result := FFoldMode;
    finally
      FMu.Leave;
    end
  else
    Result := FFoldMode;
end;

function TAgent.FoldPctNow: Integer;
begin
  if FMu.TryEnter then
    try
      Result := SanitizeFoldPct(FFoldPct);
    finally
      FMu.Leave;
    end
  else
    Result := SanitizeFoldPct(FFoldPct);
end;

{ 把待应用槽里的东西合并进正在跑的这轮。调用方必须已经持着 FMu。 }
procedure TAgent.ConsumePending;
var
  hasGuard, hasWin, hasSys, hasMemo, hasFold: Boolean;
  g: TGuardConfig;
  w, foldPct: Integer;
  foldMode: TFoldMode;
  sysText: string;
  mNew, mOld: TMemoStore;
begin
  hasGuard := False;
  hasWin := False;
  hasSys := False;
  hasMemo := False;
  hasFold := False;
  w := 0;
  foldPct := 0;
  foldMode := fmLocal;
  sysText := '';
  mNew := nil;

  FPendMu.Enter;
  try
    if FPendGuardSet then
    begin
      g := FPendGuard;
      hasGuard := True;
      FPendGuardSet := False;
    end;
    if FPendWinSet then
    begin
      w := FPendWin;
      hasWin := True;
      FPendWinSet := False;
    end;
    if FPendSysSet then
    begin
      sysText := FPendSys;
      hasSys := True;
      FPendSysSet := False;
    end;
    if FPendMemoSet then
    begin
      mNew := FPendMemoNew;
      FPendMemoNew := nil;
      hasMemo := True;
      FPendMemoSet := False;
    end;
    if FPendFoldSet then
    begin
      foldMode := FPendFoldMode;
      foldPct := FPendFoldPct;
      hasFold := True;
      FPendFoldSet := False;
    end;
  finally
    FPendMu.Leave;
  end;

  if hasGuard then
    FGuardCfg := SanitizeGuard(g);
  if hasWin and (w > 0) then
    FContextWindow := w;
  if hasFold then
  begin
    FFoldMode := foldMode;
    FFoldPct := SanitizeFoldPct(foldPct);
  end;
  if hasSys then
    SetSystemLocked(sysText);
  if hasMemo and (mNew <> nil) then
  begin
    mOld := FMemo;
    FMemo := mNew;
    RefreshSystemLocked;
    // 换目录时 Hub 没敢 Free 旧对象（agent 手里还指着它），归这儿收尾
    if mOld <> nil then
      mOld.Free;
  end;
end;

procedure TAgent.Clear;
var
  kept: TMessageArr;
  i: Integer;
begin
  FMu.Enter;
  try
    SetLength(kept, 0);
    for i := 0 to High(FMsgs) do
      if FMsgs[i].Role = RoleSystem then
      begin
        SetLength(kept, Length(kept) + 1);
        kept[High(kept)] := FMsgs[i];
      end;
    FMsgs := kept;
    FUsage := EmptyUsage;
    // 清空后上下文只剩 system：占用得跟着回落，否则侧栏还挂着清空前的百分比
    FUsedTokens := EstimateAllLocked(0);
    FLastEst := FUsedTokens;
    FTitle := '';
    FUpdated := Now;
  finally
    FMu.Leave;
  end;
end;

function TAgent.History: TChatItemArr;
var
  i, n: Integer;
begin
  { 定时任务在后台跑这一轮时会一直握着 FMu（整轮都可能几分钟）。界面这时
    若刚好切到那个会话、要重画历史，Enter 会把主线程钉在这儿 —— 看起来就是
    「程序卡死」。所以这里和 Meta / MessageCount 一样用 TryEnter：拿不到锁就
    给上一次的快照，等这一轮结束后的刷新再补上。History 只供显示，不参与落盘。 }
  if not FMu.TryEnter then
  begin
    Result := FSnapChat;
    Exit;
  end;
  try
    SetLength(Result, 0);
    n := 0;
    for i := 0 to High(FMsgs) do
    begin
      { show_image 的图只挂在某条 tool 消息上：单独导一条「只有图、没有文字」的
        助手项，回放时摆一排缩略图，顺序也正好在工具调用之后、正文之前 }
      if Length(FMsgs[i].ShownImages) > 0 then
      begin
        SetLength(Result, n + 1);
        Result[n].Role := RoleAssistant;
        Result[n].Content := '';
        Result[n].Fold := False;
        Result[n].ImageCount := Length(FMsgs[i].ShownImages);
        Result[n].Images := FMsgs[i].ShownImages;
        Inc(n);
      end;
      if FMsgs[i].Role = RoleUser then
      begin
        SetLength(Result, n + 1);
        Result[n].Role := RoleUser;
        Result[n].Content := FMsgs[i].Content;
        Result[n].Fold := IsFoldSummary(FMsgs[i].Content);
        Result[n].ImageCount := Length(FMsgs[i].Images);
        Result[n].Images := FMsgs[i].Images;
        Inc(n);
        Continue;
      end;
      if (FMsgs[i].Role = RoleAssistant) and (TrimU(FMsgs[i].Content) <> '') then
      begin
        SetLength(Result, n + 1);
        Result[n].Role := RoleAssistant;
        Result[n].Content := FMsgs[i].Content;
        Result[n].Fold := False;
        Result[n].ImageCount := 0;
        Inc(n);
      end;
    end;
    FSnapChat := Result;
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.Meta(out title: string; out turns: Integer; out usage: TUsage);
begin
  if FMu.TryEnter then
  try
    SnapLocked;
    title := FTitle;
    turns := FSnapTurns;
    usage := FUsage;
  finally
    FMu.Leave;
  end
  else
  begin
    title := FSnapTitle;
    turns := FSnapTurns;
    usage := FSnapUsage;
  end;
end;

function TAgent.TitleText: string;
begin
  if FMu.TryEnter then
  try
    Result := FTitle;
    FSnapTitle := FTitle;
  finally
    FMu.Leave;
  end
  else
    Result := FSnapTitle;
end;

{ 把落盘存下的自动标题续回来：只在还没算过标题时生效。
  折叠过的会话重新加载时，消息里第一条提问已经不在了，靠扫描会把标题
  换成后来某一轮 —— 这个种子就是用来顶住它的。 }
procedure TAgent.SeedTitle(const t: string);
begin
  if Trim(t) = '' then
    Exit;
  FMu.Enter;
  try
    if FTitle = '' then
    begin
      FTitle := t;
      FSnapTitle := t;
    end;
  finally
    FMu.Leave;
  end;
end;

function TAgent.UsageTotal: Integer;
begin
  if FMu.TryEnter then
  try
    Result := FUsage.TotalTokens;
    FSnapUsage := FUsage;
  finally
    FMu.Leave;
  end
  else
    Result := FSnapUsage.TotalTokens;
end;

procedure TAgent.SetUsageTotal(n: Integer);
begin
  if n <= 0 then
    Exit;
  if not FMu.TryEnter then
    Exit;
  try
    // 只恢复总量：prompt / completion 的拆分对界面没用，别造两个假数
    FUsage.TotalTokens := n;
    FSnapUsage := FUsage;
  finally
    FMu.Leave;
  end;
end;

function TAgent.UsageSnapshot: TUsage;
begin
  if FMu.TryEnter then
  try
    Result := FUsage;
    FSnapUsage := FUsage;
  finally
    FMu.Leave;
  end
  else
    Result := FSnapUsage;
end;

procedure TAgent.SetUsage(const u: TUsage);
begin
  if not FMu.TryEnter then
    Exit;
  try
    { 老版本 session.json 没有 tokens 键：别把 Restore 估算出来的上下文规模抹成 0 }
    if u.TotalTokens > 0 then
      FUsage.TotalTokens := u.TotalTokens;
    { 入 / 出拆分也一并恢复：老 session.json 没这两个键，读到 0 就别覆盖 }
    if u.PromptTokens > 0 then
      FUsage.PromptTokens := u.PromptTokens;
    if u.CompletionTokens > 0 then
      FUsage.CompletionTokens := u.CompletionTokens;
    { 命中率只有新算法这一条路径。老 session.json 没存 cache_prompt，
      逐轮分母已经丢了，拿累计命中硬凑分母只会又显示成误导性的 100%：
      这段历史按「接口未提供」处理，之后的新轮次从 0 开始逐轮重新累计。 }
    if u.CachePromptTokens > 0 then
    begin
      FUsage.CacheHitTokens := u.CacheHitTokens;
      FUsage.CacheMissTokens := u.CacheMissTokens;
      FUsage.CachedTokens := u.CachedTokens;
      FUsage.CachePromptTokens := u.CachePromptTokens;
    end
    else
    begin
      FUsage.CacheHitTokens := UsageUnknown;
      FUsage.CacheMissTokens := UsageUnknown;
      FUsage.CachedTokens := UsageUnknown;
      FUsage.CachePromptTokens := 0;
    end;
    FSnapUsage := FUsage;
  finally
    FMu.Leave;
  end;
end;

function TAgent.UpdatedAt: TDateTime;
begin
  if FMu.TryEnter then
  try
    Result := FUpdated;
    FSnapUpdated := FUpdated;
  finally
    FMu.Leave;
  end
  else
    Result := FSnapUpdated;
end;

function TAgent.MessageCount: Integer;
begin
  if FMu.TryEnter then
  try
    Result := Length(FMsgs);
    FSnapMsgs := Result;
  finally
    FMu.Leave;
  end
  else
    Result := FSnapMsgs;
end;

{ =========================================================
   停止
  ========================================================= }

function TAgent.Stop: Boolean;
begin
  FRunMu.Enter;
  try
    Result := FRunning;
    if FRunning then
      FCancelling := True;
  finally
    FRunMu.Leave;
  end;
end;

function TAgent.Running: Boolean;
begin
  FRunMu.Enter;
  try
    Result := FRunning;
  finally
    FRunMu.Leave;
  end;
end;

function TAgent.Stopped: Boolean;
begin
  FRunMu.Enter;
  try
    Result := FCancelling;
  finally
    FRunMu.Leave;
  end;
end;

function TAgent.ShouldCancel: Boolean;
begin
  Result := Stopped;
end;

{ =========================================================
   上下文窗口
  ========================================================= }

function TAgent.ContextStatsLocked: TContextStats;
var
  usable, reserve: Integer;
  q: Int64;
begin
  UsableWindowFor(FContextWindow, usable, reserve);
  Result.Window := FContextWindow;
  Result.Usable := usable;
  Result.Reserve := reserve;
  Result.Used := FUsedTokens;
  Result.Messages := Length(FMsgs);
  Result.Folded := FFoldedCount;
  Result.Folds := FFoldTimes;
  Result.Trimmed := FTrimmedCount;
  Result.Percent := 0;
  if usable > 0 then
  begin
    { FUsedTokens 是服务端实测 prompt_tokens，可达千万级；
      *100 会溢出 32 位 Integer（如 21852155*100），先转 Int64。
      按实际比例显示，不再夹到 100%；只在极端值上夹到 Integer 上限。 }
    q := Int64(FUsedTokens) * 100 div usable;
    if q < 0 then q := 0;
    if q > High(Integer) then q := High(Integer);
    Result.Percent := Integer(q);
  end;
end;

function TAgent.ContextStats: TContextStats;
begin
  if FMu.TryEnter then
  try
    Result := ContextStatsLocked;
    FSnapCtx := Result;
  finally
    FMu.Leave;
  end
  else
    Result := FSnapCtx;
end;

{ 折叠循环用的目标值是「折完保留多少 token」，不是折掉多少：循环从尾巴
  往前攒，攒到这个数就切，剩下的 [1..cut) 全部折掉。所以比例 pct 表示
  「折掉 pct%」，保留的就是 (100-pct)%。

  以前这里写的是 total×pct，等于「保留 70%」——设 70% 实际只折 30%，
  和设置的本意正好相反。另外超过可用预算（>100%）时，按比例折完可能还超，
  此时把保留量压到「预算的一半」以下，一次折到位，不必再走硬裁剪。 }
function FoldKeepBudgetOf(total, usable: Integer; pct: Integer): Int64;
var
  cap: Int64;
begin
  if pct < 0 then pct := 0;
  if pct > 100 then pct := 100;
  Result := Int64(total) * (100 - pct) div 100;
  if (usable > 0) and (Int64(total) > Int64(usable)) then
  begin
    cap := Int64(usable) div 2;
    if Result > cap then
      Result := cap;
  end;
  if Result < 0 then
    Result := 0;
end;

function TAgent.PTok(n: Integer): Integer;
begin
  if n <= 0 then
    Exit(0);
  Result := Round(n * FCalib);
  if Result < 1 then
    Result := 1;
end;

function TAgent.EstimateAllLocked(toolTokens: Integer): Integer;
var
  i: Integer;
begin
  Result := PTok(toolTokens + 8);
  for i := 0 to High(FMsgs) do
    Inc(Result, PTok(MsgTokens(FMsgs[i])));
end;

function TAgent.PreflightLocked(toolTokens: Integer): TStrArr;
var
  win, total, usable, reserve, n, before, after: Integer;
  notes: TStrArr;
  dropped: Integer;
  ok: Boolean;
  foldErr: string;
begin
  win := FContextWindow;
  total := EstimateAllLocked(toolTokens);
  { 上一轮服务端报的实际 prompt 拿它当下限：本地估算偏低时（分词器差异），
    折叠阈值不能跟着偏低，否则会一直停在「八成多」把折叠按钮永远按住不响。 }
  if FUsedTokens > total then
    total := FUsedTokens;
  FUsedTokens := total;
  SetLength(notes, 0);
  dropped := 0;
  foldErr := '';
  if win <= 0 then
  begin
    FLastEst := FUsedTokens;      // 未配置窗口：只统计，不动手
    Exit(nil);
  end;
  UsableWindowFor(win, usable, reserve);

  { total 可达千万级，total*100 会溢出 32 位 Integer，先转 Int64 再比。
    同轮最多折 ctxFoldPerTurn 次，超了就不再试（剩下的交给硬裁剪 / 提示） }
  if (Int64(total) * 100 > Int64(usable) * ctxFoldAt) and
     (FFoldsThisTurn < ctxFoldPerTurn) then
  begin
    ok := False;
    if FFoldMode = fmModel then
    begin
      { 新的折叠方式：不立刻折，先让模型把早期对话压成摘要，拿到之后再一次性
        折掉 FFoldPct。摘要失败就回落到本地摘要 —— 窗口该保还是要保。 }
      ok := CompactByModelLocked(toolTokens, total, dropped, before, after, foldErr);
      if ok and (dropped > 0) then
      begin
        Inc(FFoldsThisTurn);
        SetLength(notes, Length(notes) + 1);
        notes[High(notes)] := Format(
          Tr('上下文接近上限，已请模型把最早的 %d 条消息压缩成摘要（约 %d → %d tokens），摘要已拼在本轮上下文开头；原文仍保存在本机 archive.jsonl 中。',
            'Context was near the limit: asked the model to compress the earliest %d messages into a summary (~%d -> %d tokens). The summary leads the context from this turn on; originals stay in archive.jsonl.'),
          [dropped, before, after]);
        total := after;
      end;
    end;
    if (not ok) or (dropped = 0) then
    begin
      ok := CompactLocked(toolTokens, total, dropped, before, after) and (dropped > 0);
      if ok then
      begin
        Inc(FFoldsThisTurn);
        SetLength(notes, Length(notes) + 1);
        if foldErr <> '' then
          notes[High(notes)] := Format(
            Tr('模型压缩没成功（%s），已改用本地摘要：把最早的 %d 条消息折叠为摘要（约 %d → %d tokens），原文仍保存在本机 archive.jsonl 中。',
              'Model compression failed (%s); fell back to a local summary of the earliest %d messages (~%d -> %d tokens). Originals are kept locally in archive.jsonl.'),
            [foldErr, dropped, before, after])
        else
          notes[High(notes)] := Format(
            Tr('上下文接近上限，已把最早的 %d 条消息折叠为摘要（约 %d → %d tokens），原文仍保存在本机 archive.jsonl 中。', 'Context is near the limit: folded the earliest %d messages into a summary (~%d -> %d tokens). The originals are kept locally in archive.jsonl.'),
            [dropped, before, after]);
        total := after;
      end;
    end;
  end;

  if total > usable then
  begin
    if HardTrimLocked(toolTokens, usable, dropped, before, after) and (dropped > 0) then
    begin
      Inc(FTrimmedCount, dropped);
      case FTrimNotices of
        0:
          begin
            SetLength(notes, Length(notes) + 1);
            notes[High(notes)] := Format(
              Tr('折叠后仍超出窗口，为避免请求被服务端拒绝，已丢弃最早的 %d 条消息（约 %d → %d tokens），原文已存入 archive.jsonl。', 'Still over the window after folding: dropped the earliest %d messages (~%d -> %d tokens) to avoid a server rejection. Originals are in archive.jsonl.'),
              [dropped, before, after]);
          end;
        1:
          begin
            SetLength(notes, Length(notes) + 1);
            notes[High(notes)] := Format(
              Tr('为维持窗口仍在丢弃更早的历史（本会话累计 %d 条）。窗口 %d 对当前配置偏小：', 'Still dropping older history to stay within the window (%d messages in this conversation). The window %d is too small for this setup: ') +
              Tr('system 提示加最近一轮对话已占满预算，建议在「设置 → 上下文窗口」调大，或开新对话。', 'the system prompt plus the latest turn already fill the budget; increase Settings > Context window, or start a new chat.'),
              [FTrimmedCount, win]);
          end;
      end;
      Inc(FTrimNotices);
      total := after;
    end;
  end;

  if total > usable then
  begin
    SetLength(notes, Length(notes) + 1);
    notes[High(notes)] := Format(
      Tr('当前上下文约 %d tokens，已超出可用预算 %d（窗口 %d − 预留输出 %d），本次请求仍可能被服务端拒绝：', 'Current context is about %d tokens, over the usable budget %d (window %d - reserved output %d). The server may still reject this request: ') +
      Tr('请在「设置 → 上下文窗口」核对模型真实窗口，或开新对话、调小单条工具输出。', 'check the real window under Settings > Context window, start a new chat, or shrink individual tool output.'),
      [total, usable, win, reserve]);
    { 折叠和裁剪都没能减少任何消息（只剩摘要 + 最近几条）：把原因说清楚，
      免得用户看到「一直在折却没效果」 }
    if dropped = 0 then
      notes[High(notes)] := notes[High(notes)] +
        Tr('（这次没有可折叠/可丢弃的普通消息：剩下的只有摘要和最近几条，折叠不会再有收益。）',
          ' (Nothing left to fold or drop: only the summary and the last few messages remain, so folding again would not help.)');
  end;
  FLastEst := FUsedTokens;
  Result := notes;
end;

function TAgent.HardTrimLocked(toolTokens, limit: Integer;
  out dropped, before, after: Integer): Boolean;
var
  i, cut, base, n, startIdx, keepCnt, k: Integer;
  suffix: array of Integer;
  trimmed, newMsgs: TMessageArr;
  keepSummary: Boolean;
begin
  Result := False;
  dropped := 0;
  before := 0;
  after := 0;
  n := Length(FMsgs);
  if (limit <= 0) or (n <= 2) then
    Exit;

  base := PTok(toolTokens + 8) + PTok(MsgTokens(FMsgs[0]));
  SetLength(suffix, n + 1);
  for i := n - 1 downto 1 do
    suffix[i] := suffix[i + 1] + PTok(MsgTokens(FMsgs[i]));
  before := base + suffix[1];
  if before <= limit then
  begin
    after := before;
    Exit;
  end;

  { 折叠摘要（FMsgs[1]）绝不能当普通旧消息裁掉：它是长期记忆，裁掉之后
    模型忘了任务要点，摘要里的累计条数也会跟着归零，下次折叠就从本批条数
    重新数（表现是「已折叠 84 条」→「4 条」这种往回缩）。所以裁剪从 2 开始。 }
  keepSummary := (n > 1) and (FMsgs[1].Role = RoleUser) and
    IsFoldSummary(FMsgs[1].Content);
  if keepSummary then
    startIdx := 2
  else
    startIdx := 1;

  cut := 0;
  for i := startIdx to n - 1 do
  begin
    if FMsgs[i].Role <> RoleUser then
      Continue;
    if n - i < 2 then
      Break;                       // 至少留一条 user 与一条 assistant
    cut := i;
    if base + suffix[i] <= limit then
      Break;
  end;
  if (cut <= startIdx) or (cut >= n) then
  begin
    after := before;
    Exit;
  end;

  trimmed := SliceMsgs(FMsgs, startIdx, cut);
  if Length(trimmed) = 0 then
  begin
    after := before;
    Exit;
  end;
  if Assigned(FArchive) and (FID <> '') then
    FArchive(FID, trimmed);

  keepCnt := 0;
  if keepSummary then
    keepCnt := 1;
  SetLength(newMsgs, 1 + keepCnt + (n - cut));
  newMsgs[0] := FMsgs[0];
  k := 1;
  if keepSummary then
  begin
    newMsgs[k] := FMsgs[1];
    Inc(k);
  end;
  for i := cut to n - 1 do
  begin
    newMsgs[k] := FMsgs[i];
    Inc(k);
  end;
  FMsgs := newMsgs;
  after := base + suffix[cut];
  if keepSummary then
    Inc(after, PTok(MsgTokens(FMsgs[1])));
  FUsedTokens := after;
  { 裁完重新数一遍：万一历史上摘要已经被裁过，界面上的累计条数也得跟事实一致 }
  RestoreFoldStatsLocked;
  dropped := Length(trimmed);
  Result := True;
end;

function TAgent.CompactLocked(toolTokens, floorTok: Integer;
  out dropped, before, after: Integer): Boolean;
var
  usable, reserve, base, total, cut, keep, i, n, localTotal: Integer;
  target, sum, msgBudget: Int64;
  broke: Boolean;
  foldedMsgs, kept, newMsgs: TMessageArr;
  summary: string;
  foldMsg: TMessage;
begin
  Result := False;
  dropped := 0;
  UsableWindowFor(FContextWindow, usable, reserve);
  n := Length(FMsgs);
  base := PTok(toolTokens + 8);
  if n > 0 then
    Inc(base, PTok(MsgTokens(FMsgs[0])));
  total := base;
  for i := 1 to n - 1 do
    Inc(total, PTok(MsgTokens(FMsgs[i])));
  { 本地口径单独留一份：增益判断要同口径比，不能拿服务端的 before 减本地的 after }
  localTotal := total;
  if floorTok > total then
    total := floorTok;            // 本地估算偏低：按服务端实测值判阈值
  before := total;
  FUsedTokens := total;
  if (usable <= 0) or (n <= 2) then
  begin
    after := total;
    Exit;
  end;
  if Int64(total) * 100 <= Int64(usable) * ctxFoldAt then
  begin
    after := total;
    Exit;
  end;

  { 保留量 = 当前用量 × (100−pct)%；折掉的正好是 pct%（以前按窗口算，
    设 70% 会把 80% 的上下文一刀切到 10%，看着像折多了） }
  target := FoldKeepBudgetOf(total, usable, SanitizeFoldPct(FFoldPct));
  { 保留预算里先扣掉固定开销（system + 工具定义），剩下的才是留给消息的部分。
    以前 sum 直接从 base 起算，等于把固定开销重复算一遍保留量，base 一大就
    折过头（系统提示 + 一堆工具定义能吃掉一半预算）。 }
  msgBudget := target - base;
  if msgBudget < 0 then
    msgBudget := 0;
  cut := 0;
  keep := 0;
  sum := 0;
  broke := False;
  for i := n - 1 downto 1 do
  begin
    if (sum + PTok(MsgTokens(FMsgs[i])) > msgBudget) and (keep >= ctxMinKeep) then
    begin
      broke := True;
      Break;
    end;
    Inc(sum, PTok(MsgTokens(FMsgs[i])));
    Inc(keep);
    cut := i;
  end;
  { 没触发 break = 所有消息都塞得进保留预算：本来就不用折。以前这里会退回
    「留 4 条」的兜底，把好好的上下文一次性折光。 }
  if not broke then
  begin
    after := total;
    Exit;
  end;
  { 切点只要求「不要落在 tool 上」：kept 以工具结果开头，接口会把它当成
    无主调用直接拒掉。以前要求必须落在 user 上，可长工具循环里 user 极稀疏
    （这个会话 676 条只有 36 条 user），切点会一路退到 2，只剩摘要可折 ——
    表现就是「明明能折掉一大半，却怎么也折不动」。assistant 或 user 都能收。 }
  while (cut > 1) and (cut < n) and (FMsgs[cut].Role = RoleTool) do
    Dec(cut);
  if (cut <= 1) or (cut >= n) then
  begin
    after := total;
    Exit;
  end;

  foldedMsgs := SliceMsgs(FMsgs, 1, cut);
  if Length(foldedMsgs) = 0 then
  begin
    after := total;
    Exit;
  end;
  { 只剩摘要能折：折了等于没折（同一份摘要再压一遍），这种空转一次都不该发 }
  if (Length(foldedMsgs) = 1) and IsFoldSummary(foldedMsgs[0].Content) then
  begin
    after := total;
    Exit;
  end;
  summary := FoldSummary(foldedMsgs);

  kept := SliceMsgs(FMsgs, cut, n);
  after := PTok(toolTokens + 8) + PTok(MsgTokens(FMsgs[0])) +
    PTok(MsgTokens(NewMessage(RoleUser, summary)));
  for i := 0 to High(kept) do
    Inc(after, PTok(MsgTokens(kept[i])));
  if after >= localTotal - Int64(localTotal) * ctxFoldMinGain div 100 then
  begin
    after := total;
    Exit;
  end;

  if Assigned(FArchive) and (FID <> '') then
    FArchive(FID, foldedMsgs);

  SetLength(newMsgs, Length(kept) + 2);
  newMsgs[0] := FMsgs[0];
  foldMsg := NewMessage(RoleUser, summary);
  newMsgs[1] := foldMsg;
  for i := 0 to High(kept) do
    newMsgs[2 + i] := kept[i];
  FMsgs := newMsgs;
  FFoldedCount := FoldedCountOf(summary);
  Inc(FFoldTimes);
  FUsedTokens := after;
  dropped := Length(foldedMsgs);
  Result := True;
end;

procedure TAgent.SilentEmit(const kind, text: string);
begin
  { 摘要请求也是一次 Chat 调用，流式开关一开就会一路回调。
    这边只放行 notice（TLS 桥 / 证书之类的提示），正文和思维链一律丢掉。 }
  if kind = 'notice' then
    ProvEmit(kind, text);
end;

{ 先让模型压缩、再一次性折叠。
  跟 CompactLocked 的区别只在摘要从哪来：切点（折掉哪几条）、保底条数、
  归档、拼回消息数组全都一样 —— 两种方式折掉的段落必须一致，否则用户换
  一种方式会发现「怎么折得更多/更少」。 }
function TAgent.CompactByModelLocked(toolTokens, floorTok: Integer;
  out dropped, before, after: Integer; out err: string): Boolean;
var
  usable, reserve, base, total, cut, keep, i, n, totalMsg, localTotal: Integer;
  target, sum, msgBudget: Int64;
  broke: Boolean;
  foldedMsgs, kept, newMsgs, req: TMessageArr;
  summary, body, transcript, sysPrompt, ask: string;
  res: TProviderResult;
  foldMsg: TMessage;
  ev: TWxEvent;
  retryableIgnore: Boolean;
begin
  Result := False;
  err := '';
  dropped := 0;
  before := 0;
  after := 0;
  if FProv = nil then
  begin
    err := Tr('没有可用的模型连接', 'No model connection');
    Exit;
  end;

  UsableWindowFor(FContextWindow, usable, reserve);
  n := Length(FMsgs);
  base := PTok(toolTokens + 8);
  if n > 0 then
    Inc(base, PTok(MsgTokens(FMsgs[0])));
  total := base;
  for i := 1 to n - 1 do
    Inc(total, PTok(MsgTokens(FMsgs[i])));
  localTotal := total;
  if floorTok > total then
    total := floorTok;            // 服务端实测更大时只用于判触发，不参与增益比较
  before := total;
  FUsedTokens := total;
  if (usable <= 0) or (n <= 2) then
  begin
    after := total;
    Exit;
  end;
  if Int64(total) * 100 <= Int64(usable) * ctxFoldAt then
  begin
    after := total;
    Exit;
  end;

  { 折掉哪一段：从尾巴往前攒够 FFoldPct，至少留 ctxMinKeep 条 }
  { 与本地摘要同一条公式（保留 (100−pct)%），两条路的切点必须一致 }
  target := FoldKeepBudgetOf(total, usable, SanitizeFoldPct(FFoldPct));
  { 保留预算里先扣掉固定开销（system + 工具定义），剩下的才是留给消息的部分。
    以前 sum 直接从 base 起算，等于把固定开销重复算一遍保留量，base 一大就
    折过头（系统提示 + 一堆工具定义能吃掉一半预算）。 }
  msgBudget := target - base;
  if msgBudget < 0 then
    msgBudget := 0;
  cut := 0;
  keep := 0;
  sum := 0;
  broke := False;
  for i := n - 1 downto 1 do
  begin
    if (sum + PTok(MsgTokens(FMsgs[i])) > msgBudget) and (keep >= ctxMinKeep) then
    begin
      broke := True;
      Break;
    end;
    Inc(sum, PTok(MsgTokens(FMsgs[i])));
    Inc(keep);
    cut := i;
  end;
  { 没触发 break = 所有消息都塞得进保留预算：本来就不用折。以前这里会退回
    「留 4 条」的兜底，把好好的上下文一次性折光。 }
  if not broke then
  begin
    after := total;
    Exit;
  end;
  { 切点只要求「不要落在 tool 上」：kept 以工具结果开头，接口会把它当成
    无主调用直接拒掉。以前要求必须落在 user 上，可长工具循环里 user 极稀疏
    （这个会话 676 条只有 36 条 user），切点会一路退到 2，只剩摘要可折 ——
    表现就是「明明能折掉一大半，却怎么也折不动」。assistant 或 user 都能收。 }
  while (cut > 1) and (cut < n) and (FMsgs[cut].Role = RoleTool) do
    Dec(cut);
  if (cut <= 1) or (cut >= n) then
  begin
    after := total;
    Exit;
  end;

  foldedMsgs := SliceMsgs(FMsgs, 1, cut);
  if Length(foldedMsgs) = 0 then
  begin
    after := total;
    Exit;
  end;
  { 只剩摘要能折：模型只是把同一份摘要重写一遍，白花一次请求 —— 直接放弃，
    交给上层去提示「窗口偏小」或做硬裁剪 }
  if (Length(foldedMsgs) = 1) and IsFoldSummary(foldedMsgs[0].Content) then
  begin
    after := total;
    Exit;
  end;
  transcript := FoldTranscript(foldedMsgs, foldMsgClip);
  if transcript = '' then
  begin
    after := total;
    Exit;
  end;
  dropped := Length(foldedMsgs);

  SendEvent(EventNotice(Format(
    Tr('上下文已用到 %d%%，先请模型把最早的 %d 条消息压缩成摘要（会多花一次请求，跑完再一次性折叠 %d%%）…',
      'Context is at %d%%. Asking the model to compress the earliest %d messages first ' +
      '(one extra request); the %d%% fold happens right after…'),
    [Int64(total) * 100 div usable, dropped, SanitizeFoldPct(FFoldPct)])));

  sysPrompt := Tr(
    '你是对话压缩助手。用户正在一段长对话里，为了腾出上下文窗口，需要把较早的一批消息折叠掉。' +
    '请把给你的记录压缩成一份能让人接着干活的摘要。要求：'#10 +
    '1) 必须保留：任务目标、已确认的事实与数据、做出的决定及理由、用户的偏好与约束、' +
    '涉及的文件/目录/命令/函数名、尚未完成的事项与下一步；'#10 +
    '2) 可以丢弃：寒暄、重复、试错过程、与结论无关的长篇工具输出（只留关键结果）；'#10 +
    '3) 用简体中文，Markdown 列表，按「目标 / 已完成 / 关键事实 / 待办」四块组织；'#10 +
    '4) 只写记录里确实有的内容，拿不准的标「未确认」，不许编造；'#10 +
    '5) 不要写「以上是摘要」「已压缩」这类话，直接给内容。',
    'You compress conversations. The user is in a long chat and the earliest messages must be ' +
    'folded away to free context. Compress the transcript below into a summary someone can keep ' +
    'working from. Requirements:'#10 +
    '1) Keep: the goal, confirmed facts and numbers, decisions and why, user preferences and ' +
    'constraints, file/folder/command/function names involved, unfinished work and next steps;'#10 +
    '2) Drop: pleasantries, repetition, dead ends, long tool output unrelated to the conclusions ' +
    '(keep only the key results);'#10 +
    '3) Use Markdown lists under four headings: Goal / Done / Key facts / TODO;'#10 +
    '4) Only state what the transcript actually contains; mark uncertain items as "unconfirmed"; ' +
    'never invent;'#10 +
    '5) Do not say "here is a summary" or mention compression — output the content directly.');

  ask := Format(Tr('下面是本会话最早的 %d 条消息（按轮次编号）。请按要求压缩成一份摘要，不超过 %d 字。'#10#10,
    'Below are the earliest %d messages of this conversation (numbered by round). ' +
    'Compress them into a summary of at most %d characters.'#10#10),
    [dropped, foldSummaryMax]) + transcript;

  SetLength(req, 2);
  req[0] := NewMessage(RoleSystem, sysPrompt);
  req[1] := NewMessage(RoleUser, ask);
  res := FProv.Chat(req, nil, @SilentEmit, @ShouldCancel, err, retryableIgnore);
  if Stopped then
  begin
    err := Tr('已停止', 'Stopped');
    Exit;
  end;

  { 这一次请求是真花了钱的，用量记到本会话账上 —— 侧栏数字与对话上限都按它算 }
  if res.HasUsage then
  begin
    Inc(FUsage.PromptTokens, res.Usage.PromptTokens);
    Inc(FUsage.CompletionTokens, res.Usage.CompletionTokens);
    Inc(FUsage.TotalTokens, res.Usage.TotalTokens);
    MergeUsageCache(FUsage, res.Usage);
    ev := EmptyEvent(evUsage);
    ev.HasUsage := True;
    ev.Usage := FUsage;
    SendEvent(ev);
  end;

  body := TrimU(res.Text);
  if (err <> '') or (body = '') then
  begin
    if err = '' then
      err := Tr('模型没有返回摘要内容', 'The model returned no summary');
    Exit;                        // 调用方回落到本地摘要
  end;
  if UTF8Len(body) > foldSummaryMax then
    body := ClipRunes(body, foldSummaryMax);

  { 折叠条数要把「之前折过的那段」算进去，否则侧栏的累计数会往回缩 }
  totalMsg := Length(foldedMsgs);
  for i := 0 to High(foldedMsgs) do
    if (foldedMsgs[i].Role = RoleUser) and IsFoldSummary(foldedMsgs[i].Content) then
      totalMsg := totalMsg + FoldedCountOf(foldedMsgs[i].Content) - 1;
  summary := FoldHeadFor(totalMsg, True) + body;

  kept := SliceMsgs(FMsgs, cut, n);
  after := PTok(toolTokens + 8) + PTok(MsgTokens(FMsgs[0])) +
    PTok(MsgTokens(NewMessage(RoleUser, summary)));
  for i := 0 to High(kept) do
    Inc(after, PTok(MsgTokens(kept[i])));
  if after >= localTotal then
  begin
    { 摘要比原文还长（窗口极小或模型不听话）：这次折叠没有意义，交回本地摘要 }
    err := Tr('模型摘要没有比原文更短', 'The model summary was not shorter than the original');
    Exit;
  end;

  if Assigned(FArchive) and (FID <> '') then
    FArchive(FID, foldedMsgs);

  SetLength(newMsgs, Length(kept) + 2);
  newMsgs[0] := FMsgs[0];
  foldMsg := NewMessage(RoleUser, summary);
  newMsgs[1] := foldMsg;
  for i := 0 to High(kept) do
    newMsgs[2 + i] := kept[i];
  FMsgs := newMsgs;
  FFoldedCount := FoldedCountOf(summary);
  Inc(FFoldTimes);
  FUsedTokens := after;
  Result := True;

  { 把摘要交给界面显示成一块可展开的折叠条：用户能看见模型到底记下了什么 }
  ev := EmptyEvent(evFold);
  ev.Text := summary;
  SendEvent(ev);
end;

procedure TAgent.PersistNow;
begin
  FMu.Enter;
  try
    if Assigned(FPersist) then
      FPersist(FID, SnapshotLocked);
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.RestoreFoldStatsLocked;
var
  i: Integer;
begin
  FFoldedCount := 0;
  FFoldTimes := 0;
  for i := 0 to High(FMsgs) do
  begin
    if FMsgs[i].Role <> RoleUser then
      Continue;
    if not IsFoldSummary(FMsgs[i].Content) then
      Continue;
    Inc(FFoldTimes);
    Inc(FFoldedCount, FoldedCountOf(FMsgs[i].Content));
  end;
end;

{ =========================================================
   事件
  ========================================================= }

procedure TAgent.SendEvent(const Ev: TWxEvent);
begin
  { Run 里每次抛事件都顺手刷一遍读侧快照：界面线程 TryEnter 失败时至少能看到
    到这一步为止的进度（轮数 / token / 上下文百分比），而不是一直显示 0。
    只有 Run 期间（FRunning，且一定持着 FMu）才刷，其它路径不碰 FMsgs。 }
  if FRunning then
    SnapLocked;
  if Assigned(FEmit) then
    FEmit(Ev);
end;

procedure TAgent.SendTurnDone;
begin
  if FTurnDone then
    Exit;
  FTurnDone := True;
  SendEvent(EmptyEvent(evTurnDone));
end;

{ 以下都在持锁状态下调用 }
procedure TAgent.SnapLocked;
var
  i: Integer;
begin
  FSnapTitle := FTitle;
  FSnapUsage := FUsage;
  FSnapUpdated := FUpdated;
  FSnapMsgs := Length(FMsgs);
  FSnapCtx := ContextStatsLocked;
  FSnapTurns := 0;
  for i := 0 to High(FMsgs) do
    if FMsgs[i].Role = RoleUser then
      Inc(FSnapTurns);
end;

procedure TAgent.EmitCtxOf(const st: TContextStats);
var
  ev: TWxEvent;
begin
  ev := EmptyEvent(evContext);
  ev.HasCtx := True;
  ev.Ctx := st;
  SendEvent(ev);
end;

procedure TAgent.ProvEmit(const kind, text: string);
var
  ev: TWxEvent;
begin
  { 正文片段顺手喂给本轮流水：回答还在流式吐字时就已经在盘上了 }
  if kind = 'text' then
    LiveLogFeed(text);
  ev := EmptyEvent(kind);
  { Provider 把思考片段作为 'reasoning' 事件的 text 参数传过来；界面读的是
    Ev.Reasoning。以前只填 Ev.Text，字段对不上，展开后台操作也看不到思考。 }
  if kind = 'reasoning' then
    ev.Reasoning := text
  else
    ev.Text := text;
  SendEvent(ev);
end;

function TAgent.ChatWithNetRetry(defs: TJSONArray; out res: TProviderResult;
  out errText: string): Boolean;
var
  retryable: Boolean;
  tries, waitTick: Integer;
begin
  Result := False;
  errText := '';
  tries := 0;
  while True do
  begin
    res := FProv.Chat(FMsgs, defs, @ProvEmit, @ShouldCancel, errText, retryable);
    if errText = '' then
      Exit(True);                     { 拿到结果（含 Chat 内部识别到「已停止」的情况） }
    if Stopped then
      Exit(False);                    { 用户点停止：交给调用方 EmitStop，不报成网络错误 }
    if (not retryable) or (NetRetryTimes < 0) then
      Exit(False);                    { 4xx / 500 / 解析失败，或用户关掉了重试 }
    if tries >= NetRetryTimes then
    begin
      { 次数用尽：这次才算失败，红色提示，并把重试次数告诉用户 }
      errText := Format(
        Tr('连续 %d 次网络错误：%s', 'Consecutive network errors (%d): %s'),
        [NetRetryTimes, errText]);
      Exit(False);
    end;
    Inc(tries);
    { 黄色通知：本轮还没失败，只是在等一下继续 }
    SendEvent(EventNotice(Format(
      Tr('网络错误，%d 秒后自动重试（第 %d/%d 次）：%s',
         'Network error, retrying in %d s (attempt %d/%d): %s'),
      [NetRetryDelaySec, tries, NetRetryTimes, errText])));
    { 可中断等待：每 100ms 看一次「停止」，用户不必干等满延时 }
    waitTick := NetRetryDelaySec * 10;
    while waitTick > 0 do
    begin
      if Stopped then
        Exit(False);
      Sleep(100);
      Dec(waitTick);
    end;
  end;
end;

{ =========================================================
   主循环
  ========================================================= }

procedure TAgent.Run(const userText: string; Emit: TWxEmit; const images: TStrArr);
var
  cfg: TGuardConfig;
  g: TTurnGuard;
  maxSteps, step, blocked, i: Integer;
  { blocked 有两种来源：参数不是合法 JSON、重复调用被闸掉。
    以前都按“重复”处理，界面就出现“检测到同一工具被反复调用”这种误导提示 }
  nBadArgs, nRepeat, argsFailSteps: Integer;
  defs: TJSONArray;
  res: TProviderResult;
  notes: TStrArr;
  tc: TToolCall;
  fp, why, note, outText, content, toolErr, errText: string;
  verdict: TGuardVerdict;
  decision: TApproveDecision;
  stale, n2: Boolean;
  badArgs: array of Boolean;   // 这一批里哪些调用的参数不是合法 JSON
  badRaw: TStrArr;             // 对应的原始参数（已经换成 '{}'，报错时给模型看原文）
  staleN: Integer;
  elapsed: Integer;
  toolTick: DWORD;
  ratio: Double;
  ev: TWxEvent;
  assistantMsg: TMessage;
  toolMsg: TMessage;
  userMsg: TMessage;
  soloOld: TMessageArr;
  soloOn: Boolean;
begin
  FMu.Enter;
  try
    FEmit := Emit;
    FTurnDone := False;
    FFoldsThisTurn := 0;
    // 上一轮还没跑起来的时候改的设置（见 FPend* 注释）在这一轮开头生效
    ConsumePending;
    FRunMu.Enter;
    FCancelling := False;
    FRunning := True;
    FRunMu.Leave;
    soloOld := nil;
    soloOn := False;
    try
      if TrimU(userText) = '' then
      begin
        SendEvent(EventErr(Tr('消息为空', 'Empty message')));
        Exit;
      end;

      if FTitle = '' then
        FTitle := MakeTitle(userText);
      FUpdated := Now;
      RefreshSystemLocked;

      { 「只带本轮」：把 [1..] 那段旧历史先摘下来，这一轮只发 system + 本条提问。
        定时任务里同一个会话会反复跑，默认会把前几十轮的问答一起带上 —— 上下文
        越滚越长、钱越来越贵，模型还容易顺着上文跑题。摘下来的历史在 finally 里
        接回去，所以会话记录一字不少，只是模型这一轮看不到。 }
      soloOld := nil;
      soloOn := FSoloTurn;
      if soloOn then
      begin
        if (Length(FMsgs) > 0) and (FMsgs[0].Role = RoleSystem) then
        begin
          soloOld := Copy(FMsgs, 1, Length(FMsgs) - 1);
          SetLength(FMsgs, 1);
        end
        else
        begin
          soloOld := Copy(FMsgs, 0, Length(FMsgs));
          SetLength(FMsgs, 0);
        end;
        RestoreFoldStatsLocked;
        FUsedTokens := EstimateAllLocked(0);
        FLastEst := FUsedTokens;
      end;

      SendEvent(EmptyEvent(evTurnStarted));
      userMsg := NewMessage(RoleUser, userText);
      { 用户自己附的图挂在这条 user 消息上。超过单条上限的张数直接截断：
        与其让整轮请求被网关按体积拒掉，不如先发前几张、在文字里说清。 }
      if Length(images) > 0 then
      begin
        for i := 0 to High(images) do
        begin
          if Length(userMsg.Images) >= visionMaxPerMessage then
            Break;
          AttachImage(userMsg, images[i]);
        end;
        if Length(images) > visionMaxPerMessage then
          userMsg.Content := userMsg.Content + #10 + Format(
            Tr('（共选了 %d 张图，本次只发送前 %d 张）',
               '(%d images selected, only the first %d are sent)'),
            [Length(images), visionMaxPerMessage]);
      end;
      AddMessage(FMsgs, userMsg);
      { 提问一进来就落盘：流水先建一条、消息先存一份，模型还没吐字也能看见 }
      LiveLogBegin(MemoClip(userText, 100));
      PersistStepLocked(soloOn);

      cfg := FGuardCfg;
      g := TTurnGuard.Create(cfg, FContextWindow);
      try
        g.BaseTokens := FUsage.TotalTokens;
        if g.Off then
          SendEvent(EventNotice(Tr('限制已关闭：不再限制步数 / 时长 / token，不拦重复调用，也不判停滞。需要中断请点停止。', 'Guards are off: no limits on steps / time / tokens, no repeat blocking, no stall detection. Use Stop to interrupt.')));

        maxSteps := g.EffectiveSteps(cfg);
        step := 0;
        while step < maxSteps do
        begin
          // 任务进行中按了「保存并应用」：窗口 / 系统提示词从这一步起换新的。
          // 步数、时长这些上限是这一轮开头定下的，本轮不重算（要等下一轮）。
          ConsumePending;
          { 用户在这期间插的话，下一步开始之前接进消息里 —— 模型这轮就能看到。
            来不及消费的（比如最后一条回答已吐完）留给界面续成下一轮。 }
          ConsumeInterjectsLocked(soloOn);
          try
            why := g.Budget(step, FUsage.TotalTokens);
            if why <> '' then
            begin
              SoftLandLocked(why, why);
              Exit;
            end;

            defs := FTools.Defs;
            try
              notes := PreflightLocked(ToolsTokens(defs));
              if Length(notes) > 0 then
              begin
                for i := 0 to High(notes) do
                  SendEvent(EventNotice(notes[i]));
                EmitCtxOf(ContextStatsLocked);
              end;
              { 对话任务进行中的请求：网络错误按配置自动等待重发「继续」。
                只有这一个调用点走重试；压缩折叠 / 软着陆 / 余额 / 模型列表都不走。
                返回 False 时 errText 已设好：停止走下面的 EmitStop，最终失败走 EventErr。 }
              ChatWithNetRetry(defs, res, errText);
            finally
              defs.Free;
            end;

            if errText <> '' then
            begin
              if Stopped then
              begin
                EmitStop;
                Exit;
              end;
              SendEvent(EventErr(ContextHint(errText, FContextWindow)));
              if (Length(FMsgs) > 0) and (FMsgs[High(FMsgs)].Role = RoleUser) then
                SetLength(FMsgs, Length(FMsgs) - 1);
              Exit;
            end;

            { 参数兜底：不合法的统一换成 '{}' 再存历史，同时记下是哪几条。
              存原样会让下一次请求 400（Assistant tool call arguments must be
              valid JSON），整个回合就断在这里了。 }
            SetLength(badArgs, Length(res.ToolCalls));
            SetLength(badRaw, Length(res.ToolCalls));
            for i := 0 to High(res.ToolCalls) do
            begin
              badArgs[i] := not IsJSONObjectText(res.ToolCalls[i].Arguments);
              if badArgs[i] then
              begin
                badRaw[i] := res.ToolCalls[i].Arguments;
                res.ToolCalls[i].Arguments := '{}';
              end;
            end;

            assistantMsg := NewMessage(RoleAssistant, res.Text);
            assistantMsg.ToolCalls := res.ToolCalls;
            AddMessage(FMsgs, assistantMsg);
            PersistStepLocked(soloOn);

            if res.HasUsage then
            begin
              Inc(FUsage.PromptTokens, res.Usage.PromptTokens);
              Inc(FUsage.CompletionTokens, res.Usage.CompletionTokens);
              Inc(FUsage.TotalTokens, res.Usage.TotalTokens);
              MergeUsageCache(FUsage, res.Usage);
              { 用服务端给的 prompt_tokens 校准本地估算：本地估算和服务端分词器
                不在一把尺上，各算各的就会出现「折叠了但比例不掉」——折叠按估算
                决定，进度条显示的却是服务端数字。校准后两边同尺，折叠多少掉多少。 }
              if (res.Usage.PromptTokens > 0) and (FLastEst > 0) then
              begin
                ratio := res.Usage.PromptTokens / FLastEst;
                if ratio < 0.5 then
                  ratio := 0.5;
                if ratio > 4 then
                  ratio := 4;
                if FCalib <= 0 then
                  FCalib := ratio
                else
                  FCalib := FCalib * 0.5 + ratio * 0.5;
                if FCalib < 0.5 then
                  FCalib := 0.5;
                if FCalib > 4 then
                  FCalib := 4;
                FUsedTokens := res.Usage.PromptTokens;
              end;
              ev := EmptyEvent(evUsage);
              ev.HasUsage := True;
              ev.Usage := FUsage;
              SendEvent(ev);
              EmitCtxOf(ContextStatsLocked);
            end;

            if Length(res.ToolCalls) = 0 then
            begin
              EmitCtxOf(ContextStatsLocked);
              SendTurnDone;
              FUpdated := Now;
              Exit;
            end;

            blocked := 0;
            nBadArgs := 0;
            nRepeat := 0;
            for i := 0 to High(res.ToolCalls) do
            begin
              tc := res.ToolCalls[i];
              ev := EmptyEvent(evToolDispatch);
              ev.HasTool := True;
              ev.Tool.ID := tc.ID;
              ev.Tool.Name := tc.Name;
              ev.Tool.Args := tc.Arguments;
              ev.Tool.ReadOnly := FTools.IsReadOnlyTool(tc.Name);
              SendEvent(ev);

              { 参数不合法：别拿去执行（工具只会回一句「path 不能为空」，
                模型看不出是 JSON 坏了），直接告诉它原因，让它重来一次 }
              if badArgs[i] then
              begin
                Inc(blocked);
                Inc(nBadArgs);
                note := Format(Tr('这次调用的参数不是合法 JSON（收到的是：%s）。' +
                  '请重新调用 %s，把参数写成完整的 JSON 对象，例如 {"path":"..."}。',
                  'The arguments were not valid JSON (received: %s). ' +
                  'Call %s again with a complete JSON object, e.g. {"path":"..."}.'),
                  [Copy(badRaw[i], 1, 160), tc.Name]);
                ev := EmptyEvent(evToolResult);
                ev.HasTool := True;
                ev.Tool.ID := tc.ID;
                ev.Tool.Name := tc.Name;
                ev.Tool.Err := Tr('参数不是合法 JSON', 'Arguments were not valid JSON');
                ev.Tool.ElapsedMs := 0;
                SendEvent(ev);
                toolMsg := NewMessage(RoleTool, note);
                toolMsg.ToolCallID := tc.ID;
                toolMsg.Name := tc.Name;
                AddMessage(FMsgs, toolMsg);
                PersistStepLocked(soloOn);
                Continue;
              end;

              // 重复闸
              verdict := g.Before(tc.Name, tc.Arguments, fp, note);
              if verdict = gvBlock then
              begin
                Inc(blocked);
                Inc(nRepeat);
                ev := EmptyEvent(evToolResult);
                ev.HasTool := True;
                ev.Tool.ID := tc.ID;
                ev.Tool.Name := tc.Name;
                ev.Tool.Err := note;
                ev.Tool.ElapsedMs := 0;
                SendEvent(ev);
                if g.MarkNotice('repeat-block') then
                  SendEvent(EventNotice(note));
                toolMsg := NewMessage(RoleTool, note);
                toolMsg.ToolCallID := tc.ID;
                toolMsg.Name := tc.Name;
                AddMessage(FMsgs, toolMsg);
                PersistStepLocked(soloOn);
                Continue;
              end;
              if (verdict = gvWarn) and g.MarkNotice('repeat-warn') then
                SendEvent(EventNotice(note));

              { ---- 工具审批 ----
                只读工具不问（读文件、列目录、查记忆本来就无害），
                会动系统的（shell / write_file / MCP 写）在执行前过一道。
                回调跑在工作线程里，实现方负责 Synchronize 到主线程弹框。 }
              if FApprovalOn and (not ev.Tool.ReadOnly) and (not FApproveAll) then
              begin
                decision := adAllow;
                if FSilent then
                  decision := adAllow        // 定时任务后台跑：没人看着，别弹框
                else if FAutoApprove then
                  decision := adAllow
                else if Assigned(FApproveFn) then
                  decision := FApproveFn(tc.Name, tc.Arguments)
                else
                  decision := adAllow;      // 没人接管（比如无界面）就当放行

                if decision = adAllowAll then
                  FApproveAll := True;

                if decision = adDeny then
                begin
                  note := '用户拒绝执行该工具调用（' + tc.Name + '）。' +
                    '请不要重复尝试同一个调用，改用别的办法或直接说明情况。';
                  ev := EmptyEvent(evToolResult);
                  ev.HasTool := True;
                  ev.Tool.ID := tc.ID;
                  ev.Tool.Name := tc.Name;
                  ev.Tool.Err := Tr('用户拒绝执行', 'User declined execution');
                  ev.Tool.ElapsedMs := 0;
                  SendEvent(ev);
                  SendEvent(EventNotice(Tr('已拒绝执行 ', 'Declined ') + tc.Name));
                  toolMsg := NewMessage(RoleTool, note);
                  toolMsg.ToolCallID := tc.ID;
                  toolMsg.Name := tc.Name;
                  AddMessage(FMsgs, toolMsg);
                  PersistStepLocked(soloOn);
                  Continue;
                end;
              end;

              toolTick := AgentTickCount;
              outText := FTools.Execute(tc.Name, tc.Arguments, toolErr);
              elapsed := Integer(AgentTickCount - toolTick);
              content := outText;
              if toolErr <> '' then
              begin
                if TrimU(content) = '' then
                  content := 'ERROR: ' + toolErr
                else
                  content := content + #10 + 'ERROR: ' + toolErr;
              end;

              // 停滞闸
              stale := g.After(fp, outText, staleN);
              if stale then
              begin
                content := content + Format(#10#10 +
                  '[系统] 该调用已经返回完全相同的内容 %d 次，继续调用不会得到新信息。' +
                  '请改用其他工具或不同参数，或者直接基于已有信息作答。', [staleN]);
                if g.MarkNotice('stale') then
                  SendEvent(EventNotice(Tr('检测到同一调用反复返回相同结果，已提示模型换方法', 'The same call kept returning identical results; told the model to try another approach')));
              end;

              ev := EmptyEvent(evToolResult);
              ev.HasTool := True;
              ev.Tool.ID := tc.ID;
              ev.Tool.Name := tc.Name;
              ev.Tool.Output := outText;
              ev.Tool.Err := toolErr;
              ev.Tool.ElapsedMs := elapsed;
              SendEvent(ev);

              toolMsg := NewMessage(RoleTool, content);
              toolMsg.ToolCallID := tc.ID;
              toolMsg.Name := tc.Name;
              AddMessage(FMsgs, toolMsg);
              PersistStepLocked(soloOn);
            end;

            { 工具结果已经都进 FMsgs 了，紧接着把这一批工具要来的图片补上 }
            ConsumeToolImagesLocked(soloOn);
            { 再通知界面「这几张图是要给用户看的」 }
            ConsumeShownImagesLocked(soloOn);

            if (Length(res.ToolCalls) > 0) and (blocked = Length(res.ToolCalls)) then
            begin
              { 全是「参数不是合法 JSON」：这不是重复调用，也不该立刻结束整轮 ——
                模型多半只是没把大段内容转义好，给它一次改正的机会 }
              if (nBadArgs > 0) and (nRepeat = 0) then
              begin
                Inc(argsFailSteps);
                if argsFailSteps < 2 then
                begin
                  SendEvent(EventNotice(Tr('工具参数不是合法 JSON，已请模型重新组织参数',
                    'Tool arguments were not valid JSON; asked the model to retry')));
                  Inc(step);
                  Continue;
                end;
                SoftLandLocked('工具参数连续两次不是合法 JSON，没法执行',
                  'Tool arguments were not valid JSON twice in a row');
                Exit;
              end;
              SoftLandLocked('检测到同一工具被反复调用', 'The same tool was called repeatedly');
              Exit;
            end;
            argsFailSteps := 0;

            if Stopped then
            begin
              EmitStop;
              Exit;
            end;
            Inc(step);
          except
            on E: Exception do
            begin
              SendEvent(EventErr(Tr('本轮出错: ', 'Turn failed: ') + E.Message));
              Exit;
            end;
          end;
        end;

        SoftLandLocked(Format('已达到最大步数 %d', [maxSteps]), Format('Reached the maximum of %d steps', [maxSteps]));
      finally
        g.Free;
      end;
    finally
      { 「只带本轮」：先把摘下来的历史接回去，再做收尾和落盘 —— 顺序不能反，
        否则 FPersist 写下去的就是「只剩本轮」的那一版，重启后记录真丢了。 }
      if soloOn then
        MergeSoloHistoryLocked(soloOld);
      { 兜底收尾：出错、消息为空、异常这些中途退出的路径不会自己发 turn_done，
        界面就永远停在「运行中」。这里补一次，且只会发一次。 }
      SendTurnDone;
      { 自动流水定稿：这一轮问了什么、答了什么。开头已经建好同一条，过程中
        按流式正文更新过；这里只把最后那份答案写完整。正常结束 / 软着陆 /
        中途出错都会走到，写失败不影响结果。问只留开头 100 字，答留 200 字
        （结论通常在后半段，留太短就只剩「让我看看…」这种开场白）。
        注入时 wxmemo.memoLogClip 还有一道上限，那边按「问 + 答 + 前缀」的
        总长留了余量，不会把这里写下的答案再切一刀。 }
      LiveLogEnd;
      if Assigned(FPersist) then
        FPersist(FID, SnapshotLocked);
      FRunMu.Enter;
      FRunning := False;
      FCancelling := False;
      FRunMu.Leave;
      FEmit := nil;
    end;
  finally
    FMu.Leave;
  end;
end;

procedure TAgent.SoftLandLocked(const reason, reasonEn: string);
var
  saved: string;
  res: TProviderResult;
  errText: string;
  ev: TWxEvent;
  retryableIgnore: Boolean;
begin
  SendEvent(EventNotice(Tr(reason, reasonEn) + #10 + Tr('已停止调用工具，正在用现有信息作答…', 'Stopped calling tools, answering with what we have…')));
  if Stopped then
  begin
    EmitStop;
    Exit;
  end;

  saved := '';
  if (Length(FMsgs) > 0) and (FMsgs[0].Role = RoleSystem) then
  begin
    saved := FMsgs[0].Content;
    FMsgs[0].Content := saved + #10#10 + '[本轮工具调用已终止]' + #10 + reason +
      '。不要再请求任何工具，直接基于对话里已经拿到的信息给出最终答案；' +
      '如果确实缺少关键信息，就说明缺什么，以及用户下一步可以怎么做。';
  end;

  res := FProv.Chat(FMsgs, nil, @ProvEmit, @ShouldCancel, errText, retryableIgnore);
  if saved <> '' then
    FMsgs[0].Content := saved;

  if errText <> '' then
  begin
    if Stopped then
    begin
      EmitStop;
      Exit;
    end;
    SendEvent(EventErr(ContextHint(errText, FContextWindow)));
    SendTurnDone;
    FUpdated := Now;
    Exit;
  end;

  AddMessage(FMsgs, NewMessage(RoleAssistant, res.Text));
  if res.HasUsage then
  begin
    Inc(FUsage.PromptTokens, res.Usage.PromptTokens);
    Inc(FUsage.CompletionTokens, res.Usage.CompletionTokens);
    Inc(FUsage.TotalTokens, res.Usage.TotalTokens);
    MergeUsageCache(FUsage, res.Usage);
    ev := EmptyEvent(evUsage);
    ev.HasUsage := True;
    ev.Usage := FUsage;
    SendEvent(ev);
  end;
  EmitCtxOf(ContextStatsLocked);
  SendTurnDone;
  FUpdated := Now;
end;

procedure TAgent.EmitStop;
begin
  SendEvent(EventNotice(Tr('已停止。本轮已产生的工具结果保留在对话里，可以继续追问。', 'Stopped. Tool results from this turn are kept in the conversation; you can keep asking.')));
  SendTurnDone;
  FUpdated := Now;
end;

end.
