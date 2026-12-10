unit wxdialogs;
{ 对应原版网页上的六个弹窗：设置 / 工具 / 技能 / 记忆 / MCP / 工作目录。
   LCL 里没必要开六个窗体，合成一个多页签对话框，侧栏哪个按钮进来就定位到哪一页。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, Graphics, Controls, Forms, StdCtrls, ExtCtrls, ComCtrls,
  Dialogs, LCLType, LCLIntf, Clipbrd,
  wxutil, wxjson, fpjson, wxtypes, wxconfig, wxguard, wxcontext, wxtools, wxmemory, wxmemo,
  wxskills, wxmcp, wxsysenv, wxagent, wxprovider, wxhub, wxtheme, wxmain, wxi18n,
  wxprompt, wxschedule, wxvision, wxupdate, wxsingle, wxmarketui;

type
  TDlgPage = (dpSettings, dpTheme, dpTools, dpSkills, dpMemory, dpMCP, dpSchedule, dpDir);

  TDlgResult = record
    ConfigChanged: Boolean;
    DirChanged: Boolean;
    { 字体/字号改过：主界面的自绘对话区得重新折行（原生控件那边已经就地换好字了） }
    UiChanged: Boolean;
    { 界面语言改过：主界面所有看得见的字要重新取一遍 }
    LangChanged: Boolean;
  end;

  TDepsChoice = (dcLater, dcInstall, dcNeverAsk);

function ShowHubDialog(hub: THub; app: TWxApp; page: TDlgPage): TDlgResult;

{ 关于窗口：软件是干什么的、有哪些特点、打赏二维码、联系方式（海外 PayPal）。
   入口是侧栏「设置」下面那行不显眼的小字（wxui 的 FAboutLink）。
   二维码来自 exe 资源 WXQR —— 打包前做过简单加密，见 tools/wxpack.py。 }
procedure ShowAboutDialog(AOwner: TComponent);

{ 工具审批确认框。
  注意：这个函数会在**工作线程**里被调用（agent 执行工具前回头问界面），
  所以内部必须自己 Synchronize 到主线程 —— LCL 不许在别的线程里建窗口。 }
function AskToolApproval(const toolName, argsJSON: string): TApproveDecision;

{ 启动自检发现缺运行环境时的确认框。三个出口：
    dcInstall  = 让模型自己装（随后把说明发进对话）
    dcLater    = 稍后（这一次不管，下次启动还查）
    dcNeverAsk = 以后不再提示（三个自检开关一起关掉并落盘）
  missing 里放 'python' / 'node' / 'bash'。 }
function AskMissingDeps(const missing: TStrArr): TDepsChoice;

{ 启动自检发现缺运行环境（Python / Node.js / bash）时，把这段说明发进对话，
  让模型自己去装 —— 不用程序自己拉 winget，装完还能当场验证。
  missing 里放 'python' / 'node' / 'bash'；返回的文本按当前界面语言写。 }
function DepInstallPrompt(const missing: TStrArr; const env: TSystemEnv): string;

{ 一个自绘的是/否确认小窗（技能装同名目录时问「要不要覆盖」）。

  不用 LCL 的 MessageDlg：那是系统灰框，中文界面里配一对英文 Yes/No，
   跟这套 Porcelain 主题完全不搭。head 是一句话结论，body 是补充说明。 }
function AskConfirm(const head, body, yesCap, noCap: string): Boolean;

{ 单行输入小窗（会话重命名用）。确认返回 True 并把输入写进 value；
   与 AskConfirm 同一套自绘按钮/主题，回车 = 确定、ESC = 取消。
   body 可以传空串（不要那行说明），init 是预填的当前名字。 }
function AskText(const head, body, init, okCap: string; out value: string): Boolean;

{ 历史会话窗口：只读浏览 <记忆目录>\sessions 下每个会话的摘要与完整内容。
  root = 记忆根目录（...\.wzxp\memory）。 }
procedure ShowSessionHistory(const root: string);

implementation

uses
  // 品牌方块与分隔线用 wxdraw 那套原语画，跟侧栏 TSideBrand 走同一份几何。
  // 二维码字节从 exe 资源里取，走 wxwintools.ReadRcDataResource（它管着 Win32 那层）。
  wxdraw, wxwintools;

{ 视觉能力下拉（索引 0 自动 / 1 支持 / 2 不支持）与 TVisionFlag 的互转。
  刻意不用 Ord(TVisionFlag) 直接当下标：枚举顺序变一下就静默错位，而这里
  错了的表现是「选了支持却仍被判不支持」，很难查。
  这两个函数的实现在后面（跟 RefreshImageHint 放一起），但 LoadSettings
  在它们之前就要用，所以先声明。 }
function VisionModeAt(index: Integer): TVisionFlag; forward;
function VisionModeIndexOf(f: TVisionFlag): Integer; forward;

type
  { 拉模型列表要联网：DNS 卡住、TLS 握手超时的时候能有几十秒（WinInet 的连接
    超时是 30 秒）。放主线程点一下就能把设置框冻住，所以丢给工作线程，
    界面这边用定时器轮询结果。 }
  TModelFetch = class;
  TBalanceFetch = class;

  { LCL 的 TListBox 建窗口时不带 WS_HSCROLL（stdctrls 里根本没这个词），
    所以只设 ScrollWidth 只会得到「可以横向滚动但没有滚动条」；
    记忆列表里的条目又长又不断行，必须让滚动条真的露出来，
    否则用户只能盲滚。CreateParams 里补上样式，滚动条常驻（用不上时置灰）。 }
  TWxListBox = class(TListBox)
  protected
    procedure CreateParams(var Params: TCreateParams); override;
  end;

  THubDialog = class(TForm)
  private
    FHub: THub;
    FApp: TWxApp;
    FStart: TDlgPage;
    FRes: TDlgResult;
    FTabs: TPanel;                      // 页面宿主（不用 TPageControl，见 BuildUI）
    FPages: array[TDlgPage] of TPanel;
    FCur: TDlgPage;
    FMsg: TLabel;
    FFootBar: TPanel;
    FBtnClose, FBtnSave: TWxButton;
    FTabBtns: array[TDlgPage] of TWxButton;
    FThemePick: TWxThemePick;
    FShownTheme: TThemeId;    // 本窗口此刻用的色板，换肤时当映射基准

    // 设置页
    FEngine: TComboBox;
    // 模型是可编辑下拉框：既可以从接口拉回来的列表里挑，也能自己敲一个
    FModel: TComboBox;
    FBase, FKey, FWorkDir: TEdit;
    FBtnModels: TWxButton;           // 「读取模型」
    FModelMsg: TLabel;               // 读取状态（读取中… / 共 N 个 / 读取失败）
    FFetch: TModelFetch;             // 正在跑的模型列表请求（没有就是 nil）
    FFetchTimer: TTimer;
    FBtnBalance: TWxButton;          // 「查余额」（引擎行）
    FBalanceMsg: TLabel;             // 引擎行右侧的余额短标签
    FBalFetch: TBalanceFetch;        // 正在跑的余额查询（没有就是 nil）
    FBalTimer: TTimer;
    { 最近一次「读取模型」拿回来的元信息。选模型时据此把上下文窗口填上 ——
      接口自报的比按模型名猜的准，读不到就留 0 不动用户填的值 }
    FModelInfos: TModelInfoArr;
    FModelLoading: Boolean;          // 程序在改 FModel.Text，别当成用户选择
    { 载入设置时会程序化地设 FEngine.ItemIndex，那会触发 OnChange；
      这个标志用来区分「用户在换引擎」和「界面在填数据」 }
    FEngineLoading: Boolean;
    FClearKey, FStream, FReadOnly: TWxCheck;
    { 技能 / 记忆 / MCP 的总开关只在各自的页上有，见 BuildSkills/BuildMemory/BuildMCP。
      工具页不再放同义复选框（两处同义、保存只读一处，勾了会被刷回去）。 }
    FApproval, FApprovalAuto, FCheckPy, FCheckNode, FCheckBash: TWxCheck;
    FKeepInTray: TWxCheck;     // 关窗缩到托盘继续运行（原托盘右键菜单的复选框）
    { 图片上传：总开关 + 单张图片上限（KB）。
      上限做成下拉而不是数字框：能用的范围就那么几档，手敲一个 137K
      既不常见也容易和网关的真实限制对不上。 }
    FImageUpload: TWxCheck;
    FImageKB: TComboBox;
    { 视觉能力手动指派：自动判断 / 支持 / 不支持。自动判断再好也会错，
      这是给用户的一句话覆盖（写 image.vision）。索引与 VisionModeAt 对应。 }
    FImageVision: TComboBox;
    { 框里那个模型的自动判断结果。只用于界面提示，不写进运行状态 ——
      没点「保存并应用」之前，当前模型并没有换。 }
    FImageAuto: TVisionFlag;
    FImageHint: TLabel;        // 「当前模型的看图能力」提示行
    FDepsInfo: TLabel;
    FDepScanned: Boolean;
    FMaxSteps, FWall, FRepeat, FStale, FTokenPct, FTurnCap: TComboBox;
    { 这两个改下拉选量级（300K/600K/1M、500K…100M），见 SetAmountCombo }
    FTokenCap, FCtxWin, FReasoningEffort, FEnableThinking: TComboBox;
    { 上下文折叠方式（本地摘要 / 模型压缩）与一次性折叠的比例 }
    FFoldMode, FFoldPct: TComboBox;
    FTokenHint: TLabel;              // 「实际生效值」提示行
    FGuard, FNoBudget, FNoRepeat, FNoStale: TWxCheck;
    FSys: TMemo;
    FSysLangLbl: TLabel;
    { 提示词按界面语言分槽：FSysLangEn 记录框里现在装的是哪一槽，
      切语言时先把手上的草稿存进 FSysOther 再换另一槽的内容。 }
    FSysLangEn: Boolean;
    FSysOther: string;
    FSysOtherEn: Boolean;
    FSysHasOther: Boolean;
    { 设置页的滚动宿主：系统提示词那栏要跟着窗口宽度长，得知道可用宽度 }
    FSettingsBox: TScrollBox;

    // 字体与语言（「外观与语言」页下半部分）
    FFontUI, FFontMono: TComboBox;
    FFontUISize, FFontChatSize: TComboBox;
    FFontPreview: TLabel;
    FFontDirty: Boolean;      // 用户动过字体控件：保存时才真去换字
    FLang: TComboBox;         // 自动（跟随系统）/ 中文 / English
    FLangHint: TLabel;        // 当前生效语言提示
    { 打开窗口时的语言档位。保存时与它比，才知道用户到底改没改 ——
      比「保存前后的全局状态」可靠：那条路径中间可能被别处提前改过。 }
    FLangAtOpen: TLangMode;

    // 目录页
    FDirPath: TEdit;
    FDirList: TListBox;
    FDirCur, FDirMsg, FDirDefault: TLabel;

    // 技能页
    FSkAll: TWxCheck;
    FSkDir: TLabel;
    FSkList: TListBox;
    FSkPreview: TMemo;
    FSkMsg: TLabel;
    FSkNote: TLabel;      // 装完 / 打开目录之后的一行回执（装在按钮右边）
    FBrowserEdit: TEdit;  // 工具页：浏览器 exe 路径
    FSkFrom: string;      // 上次装技能用的源目录 / ZIP 所在目录，下次从这里开

    // 记忆页
    FMemAll: TWxCheck;
    FMemDir: TLabel;
    FMemInput: TMemo;
    FMemList: TWxListBox;
    FMemMsg: TLabel;
    FMemoDir: TLabel;
    FMemoInput: TMemo;
    FMemoList: TWxListBox;
    FMemoMsg: TLabel;
    FMemoAuto: TWxCheck;   // 每轮结束自动记一条对话流水
    // 记忆页：TabBox（会话摘要 + 完整内容 / 全局记忆）
    FMemPages: TPageControl;

    // 定时任务页
    FSchedStore: TScheduleStore;
    FScAll: TWxCheck;
    FScSolo: TWxCheck;     // 提示词任务只带本轮、不拼会话历史
    FScDir: TLabel;
    FScList: TListBox;
    FScTitle, FScTime, FScWeek, FScInterval: TEdit;
    FScKind, FScRepeat: TComboBox;
    FScContent: TMemo;
    FScMsg: TLabel;
    FScLast: TMemo;        // 上次运行的状态（只读）
    FScSel: Integer;       // 当前选中项，-1 = 没选
    FScLoading: Boolean;   // 程序在填控件，别当成用户编辑

    // MCP 页
    FMcpAll: TWxCheck;
    FMcpPath: TLabel;
    FMcpList: TListBox;
    FMcpMsg: TLabel;

    // 工具页
    FToolsMemo: TMemo;

    procedure BuildUI;
    procedure BuildSettings(P: TWinControl);
    procedure LayoutSettings(Sender: TObject);
    procedure BuildTheme(P: TWinControl);
    procedure OnThemePick(Sender: TObject);
    procedure SaveUiPrefs;
    procedure OnFontPick(Sender: TObject);
    procedure OnFontReset(Sender: TObject);
    procedure OnLangPick(Sender: TObject);
    procedure OnSysDefault(Sender: TObject);
    function SysSlotText(wantEn: Boolean): string;
    procedure UpdateSysLangLbl;
    procedure UpdateLangHint;
    procedure UpdateFontPreview;
    procedure ApplyUiPrefs;
    procedure BuildTools(P: TWinControl);
    procedure BuildSkills(P: TWinControl);
    procedure BuildMemory(P: TWinControl);
    procedure BuildMCP(P: TWinControl);
    procedure BuildSchedule(P: TWinControl);
    { 定时任务页：读表 → 刷列表；选中项 → 灌进右侧控件 }
    procedure RefreshSchedule;
    procedure LoadSchedTask(i: Integer);
    procedure SyncSchedFields;
    procedure SchedMsg(const s: string; warn: Boolean);
    function SchedFromFields(const base: TSchedTask; out err: string): TSchedTask;
    procedure OnScSel(Sender: TObject);
    procedure OnScToggle(Sender: TObject);
    procedure OnScSoloToggle(Sender: TObject);
    procedure OnScKindChange(Sender: TObject);
    procedure OnScRepeatChange(Sender: TObject);
    procedure OnScNew(Sender: TObject);
    procedure OnScSaveTask(Sender: TObject);
    procedure OnScDel(Sender: TObject);
    procedure OnScRunNow(Sender: TObject);
    procedure OnScToggleTask(Sender: TObject);
    procedure BuildDir(P: TWinControl);
    procedure BuildFooter;

    procedure LoadSettings;
    { token 三个输入框的「实际生效值」提示：上限 / 单轮预算 / 可用窗口 }
    procedure UpdateTokenHint;
    procedure OnTokenEditChange(Sender: TObject);
    { 换引擎：把这个引擎自己存着的模型 / 接口 / Key 掩码 / 窗口带进框里 }
    procedure OnEngineChange(Sender: TObject);
    procedure OnFetchModels(Sender: TObject);
    procedure OnFetchPoll(Sender: TObject);
    procedure OnBalance(Sender: TObject);
    procedure OnBalancePoll(Sender: TObject);
    function BalanceText(const info: TBalanceInfo): string;
    procedure OnModelPick(Sender: TObject);
    function CtxOfModel(const aName: string): Integer;
    { 这个名字在接口刚返回的列表里有没有（判断「接口没报长度」还是「根本没这个模型」） }
    function HasModel(const aName: string): Boolean;
    procedure LoadTools;
    procedure RefreshSkills;
    procedure RefreshMemory;
    procedure RefreshMCP;
    { 「当前模型能不能看图」那一行提示。切模型 / 拉到 /models 之后都要刷一次 }
    procedure RefreshImageHint;
    procedure OnImageVisionChange(Sender: TObject);
    procedure RefreshDir(const path: string);

    procedure OnSave(Sender: TObject);
    procedure OnClose(Sender: TObject);
    procedure OnBrowseDir(Sender: TObject);
    procedure OnDepsScan(Sender: TObject);
    procedure RefreshDeps;
    procedure OnSkReload(Sender: TObject);
    { 从技能市场安装：开市场窗口，关掉后重扫一遍 }
    procedure OnSkMarket(Sender: TObject);
    procedure OnSkToggle(Sender: TObject);
    { 工具页：浏览器 exe 路径（留空 = 自动探测） }
    procedure OnPickBrowser(Sender: TObject);
    procedure OnAutoBrowser(Sender: TObject);
    procedure OnBrowserPathDone(Sender: TObject);
    procedure ApplyBrowserPath;
    procedure OnSkSel(Sender: TObject);
    procedure OnSkInstallDir(Sender: TObject);
    procedure OnSkInstallZip(Sender: TObject);
    procedure OnSkOpenDir(Sender: TObject);
    { 「从目录 / 从 ZIP 安装」装完后的回执：装了几个、跳过了哪些同名、为什么没装成 }
    procedure ShowSkillInstallResult(const inst, conf: TStrArr; const err: string);
    procedure OnMemAdd(Sender: TObject);
    procedure OnMemDel(Sender: TObject);
    procedure OnMemoAdd(Sender: TObject);
    procedure OnMemoDel(Sender: TObject);

    // 记忆页 → 打开独立的历史会话窗口
    procedure OnOpenHistory(Sender: TObject);
    procedure OnMCPRefresh(Sender: TObject);
    procedure OnMCPStart(Sender: TObject);
    procedure OnDirUp(Sender: TObject);
    procedure OnDirPick(Sender: TObject);
    procedure OnDirApply(Sender: TObject);
    procedure OnDirDefault(Sender: TObject);
    procedure OnDirDblClick(Sender: TObject);
    procedure PageShown;
    function PageTitle(p: TDlgPage): string;
    procedure ShowPage(p: TDlgPage);
    procedure OnTabButton(Sender: TObject);
    procedure SyncTabButtons;
    procedure OnShowDlg(Sender: TObject);
    procedure LayoutFooter(Sender: TObject);
  public
    constructor CreateDlg(hub: THub; app: TWxApp; page: TDlgPage);
    destructor Destroy; override;
    property Res: TDlgResult read FRes;
  end;

  TModelFetch = class(TThread)
  private
    FHub: THub;
    FEngine, FBase, FKey: string;
    FOk: Boolean;
    FModels: TModelInfoArr;
    FErr: string;
  protected
    procedure Execute; override;
  public
    constructor Create(hub: THub; const engine, base, key: string);
    property Ok: Boolean read FOk;
    property Models: TModelInfoArr read FModels;
    property Err: string read FErr;
  end;

  { 余额查询同样要联网，且未知网关可能连试三个端点，绝不能放主线程。
    只碰 Hub（与应用同寿命）和自带的字符串，不回头访问窗口。 }
  TBalanceFetch = class(TThread)
  private
    FHub: THub;
    FEngine, FBase, FKey: string;
    FOk: Boolean;
    FInfo: TBalanceInfo;
    FErr: string;
  protected
    procedure Execute; override;
  public
    constructor Create(hub: THub; const engine, base, key: string);
    property Ok: Boolean read FOk;
    property Info: TBalanceInfo read FInfo;
    property Err: string read FErr;
  end;

{ ---- 带水平滚动条的列表框 ---------------------------------------------- }

procedure TWxListBox.CreateParams(var Params: TCreateParams);
begin
  inherited CreateParams(Params);
  { WS_HSCROLL：让系统真的建出水平滚动条本体（LCL 自己不带）；
    LBS_DISABLENOSCROLL：用不上时把滚动条置灰，而不是抽走 ——
    否则同一页里有没有滚动条会改变可视行数，看起来像列表在跳。 }
  Params.Style := Params.Style or WS_HSCROLL or LBS_DISABLENOSCROLL;
end;

{ 按最长一行算出横向可滚动宽度。不先算这一步，LB_SETHORIZONTALEXTENT
  不知道内容有多宽，滚动条拖到头也只看得到开头几个字。 }
procedure FitListScrollWidth(l: TListBox);
var
  bmp: TBitmap;
  i, w, tw: Integer;
begin
  if l = nil then
    Exit;
  if l.Items.Count = 0 then
  begin
    l.ScrollWidth := 0;
    Exit;
  end;
  bmp := TBitmap.Create;
  try
    bmp.Canvas.Font.Assign(l.Font);
    w := 0;
    for i := 0 to l.Items.Count - 1 do
    begin
      tw := bmp.Canvas.TextWidth(l.Items[i]);
      if tw > w then
        w := tw;
    end;
  finally
    bmp.Free;
  end;
  { 左右各留点余量，再补上竖滚动条的宽度，否则末一个字会贴在边上 }
  Inc(w, 20);
  l.ScrollWidth := w;
end;

const
  dlgH = 640;
  fldW = 320;
  rowH = 34;

var
  { 窗口尺寸和两列起点。原先是 const（780 / 16 / 132），那是 9pt 下量的：
    界面字号调到 12 时左边一列标签会把右边的输入框压住。
    建窗口之前由 SyncDlgMetrics 按当前字号重算一次。 }
  dlgW: Integer = 780;
  lblX: Integer = 16;
  fldX: Integer = 132;

{ 按当前字高量出标签列该多宽，字段列跟着右移，窗口也加宽同样的量。
  以前两列写死 16 / 132：9pt 时「token 预算（窗口 %）」就已经探进输入框里，
  12pt 时整排标签都被输入框压住。这里把各页最长的几个标签量一遍。 }
procedure SyncDlgMetrics;
const
  { 换语言也不影响量级，中英各取最长的几条即可 }
  Samples: array[0..5] of string = ('默认工作目录', '相同结果上限', 'token 预算（窗口 %）',
    '单轮 token 上限', '对话 token 最大上限', '单轮时长（秒）');
  { 字段右边那一列说明，写死 780 窗口时 12pt 会被右边缘截掉半句 }
  Hints: array[0..3] of string = (
    '绝对值。选了就按这个数算，不再看上面的百分比；0 = 取消，回到百分比',
    'Absolute. If set, the percentage above is ignored; 0 = back to the percentage',
    'tokens。留 20%（最多 16384）给回答，用到 80% 折叠早期消息',
    'tokens. 20% (max 16384) is reserved for the answer; early messages fold at 80%');
var
  bmp: TBitmap;
  w, i, tw, hw: Integer;
begin
  lblX := 16;
  bmp := TBitmap.Create;
  try
    bmp.SetSize(8, 8);
    SetUiFont(bmp.Canvas.Font, 9);
    w := 0;
    for i := Low(Samples) to High(Samples) do
    begin
      tw := bmp.Canvas.TextWidth(Samples[i]);
      if tw > w then
        w := tw;
    end;
    hw := 0;
    for i := Low(Hints) to High(Hints) do
    begin
      tw := bmp.Canvas.TextWidth(Hints[i]);
      if tw > hw then
        hw := tw;
    end;
  finally
    bmp.Free;
  end;
  fldX := lblX + w + 10;
  if fldX < 132 then
    fldX := 132;
  dlgW := 780 + (fldX - 132);
  { 说明文字从 fldX+150 起，加上它自身的宽度才是这页真正需要的宽度 }
  if fldX + 150 + hw + 16 > dlgW then
    dlgW := fldX + 150 + hw + 16;
end;

{ 页签宽度定义在 PageTitle 旁边，BuildUI 先用上了，这里前置声明一下 }
function DlgPageTabWidth(p: TDlgPage): Integer; forward;

{ 把系统原生构件（页签、滚动条、下拉框、编辑框）逐个切成暗色主题。
   窗口一建出来就调，晚了对已经画过一次的滚动条不生效。 }
procedure DarkenTree(P: TWinControl);
var
  i: Integer;
  c: TControl;
begin
  for i := 0 to P.ControlCount - 1 do
  begin
    c := P.Controls[i];
    if c is TWinControl then
      DarkenWindow(TWinControl(c).Handle);
    if c is TWinControl then
      DarkenTree(TWinControl(c));
  end;
end;

{ =========================================================
   构造
  ========================================================= }

constructor THubDialog.CreateDlg(hub: THub; app: TWxApp; page: TDlgPage);
begin
  inherited CreateNew(nil);
  FHub := hub;
  FApp := app;
  FStart := page;
  FRes.ConfigChanged := False;
  FRes.DirChanged := False;
  FRes.UiChanged := False;   // 记录型字段不会自动清零，必须逐个置 False
  FRes.LangChanged := False;
  SetLength(FModelInfos, 0);
  FModelLoading := False;
  { 定时任务表**借主窗口那一份**，不自己读：两边各拿一份副本的话，这里保存
    会把主窗口刚写进去的 session_id（固定会话的 ID）覆盖成打开窗口那一刻的
    旧值，于是每开一次设置就多出一个「定时任务」会话。生命周期也归主窗口，
    这里只读不释放。 }
  FSchedStore := FApp.Sched;
  FScSel := -1;
  FScLoading := False;
  Caption := 'WZXP — ' + versionText;
  { 界面上限 12pt：标签比 9pt 时宽三成，先把两列位置和窗口宽度重量一遍 }
  SyncDlgMetrics;
  SetBounds(0, 0, dlgW, dlgH);
  Position := poScreenCenter;
  { 页面里是按固定坐标排的，拉大只会留白；锁死尺寸，不给最大化/拉伸 }
  BorderStyle := bsSingle;
  BorderIcons := [biSystemMenu, biMinimize];
  StyleForm(Self);
  FShownTheme := CurrentThemeId;
  FFetch := nil;
  FBalFetch := nil;
  FEngineLoading := False;
  BuildUI;
  { 模型列表和余额查询都跑在工作线程里，各用一个定时器看结果回来没有 }
  FFetchTimer := TTimer.Create(Self);
  FFetchTimer.Interval := 250;
  FFetchTimer.Enabled := False;
  FFetchTimer.OnTimer := @OnFetchPoll;
  FBalTimer := TTimer.Create(Self);
  FBalTimer.Interval := 250;
  FBalTimer.Enabled := False;
  FBalTimer.OnTimer := @OnBalancePoll;
  LoadSettings;
  RefreshDeps;          // 只在建窗时扫一次：要起两个进程问版本，别每次保存都来一遍
  LoadTools;
  RefreshSkills;
  RefreshMemory;
  RefreshMCP;
  RefreshSchedule;
  RefreshDir(FHub.ActiveWorkDir);
  ShowPage(FStart);
  SyncTabButtons;
  OnShow := @OnShowDlg;
end;

destructor THubDialog.Destroy;
begin
  if FFetchTimer <> nil then
    FFetchTimer.Enabled := False;
  if FFetch <> nil then
  begin
    if FFetch.Finished then
    begin
      FFetch.WaitFor;
      FreeAndNil(FFetch);
    end
    else
    begin
      { 等它跑完自己释放：它可能正卡在 WinInet 的 30 秒连接超时上，
        关窗口不该陪着一起等。线程只碰 Hub（与应用同寿命）和自带的字符串，
        不会回头访问这个已经销毁的窗口。 }
      FFetch.FreeOnTerminate := True;
      FFetch := nil;
    end;
  end;
  { FSchedStore 是主窗口的表，不在这里释放 }
  if FBalTimer <> nil then
    FBalTimer.Enabled := False;
  if FBalFetch <> nil then
  begin
    if FBalFetch.Finished then
    begin
      FBalFetch.WaitFor;
      FreeAndNil(FBalFetch);
    end
    else
    begin
      FBalFetch.FreeOnTerminate := True;
      FBalFetch := nil;
    end;
  end;
  inherited Destroy;
end;

procedure THubDialog.OnShowDlg(Sender: TObject);
begin
  // 浅色主题下把原生滚动条也涂暗，只会变成一根黑条
  if CurrentTheme.Dark then
  begin
    DarkenWindow(Handle);
    DarkenTree(Self);
  end;
  LayoutFooter(nil);
end;

procedure THubDialog.BuildUI;
var
  p: TDlgPage;
  bar: TPanel;
  x, i: Integer;
begin
  // 原生 TPageControl 的页签是 SysTabControl32，深色主题下仍然一片亮灰；
  // 所以把页签条藏掉，自己用一排扁平按钮当分段选择器。
  bar := TPanel.Create(Self);
  bar.Parent := Self;
  bar.Align := alTop;
  bar.Height := 44;
  bar.BevelOuter := bvNone;
  bar.Color := clSide;

  // 页面宿主：TPageControl 底层是 SysTabControl32，就算藏掉页签，
  // 它仍会在右侧留一道系统色边框。干脆只用普通面板 + Visible 切换。
  FTabs := TPanel.Create(Self);
  FTabs.Parent := Self;
  FTabs.Align := alClient;
  FTabs.BorderSpacing.Around := 8;
  FTabs.BevelOuter := bvNone;
  FTabs.Color := clBg;

  for p := Low(TDlgPage) to High(TDlgPage) do
  begin
    FPages[p] := TPanel.Create(FTabs);
    FPages[p].Parent := FTabs;
    FPages[p].Align := alClient;
    FPages[p].BevelOuter := bvNone;
    FPages[p].Color := clBg;
    FPages[p].Visible := False;
    case p of
      dpSettings: FPages[p].Tag := 0;
      dpTools:    FPages[p].Tag := 0;
    end;
  end;

  // 分段按钮：宽度按标题的文字量给（中英文各一组，见 DlgPageTabWidth）
  x := 14;
  for p := Low(TDlgPage) to High(TDlgPage) do
  begin
    i := DlgPageTabWidth(p);
    FTabBtns[p] := NewButton(bar, PageTitle(p), x, 8, i, 28, nil);
    FTabBtns[p].Tag := PtrInt(p);
    FTabBtns[p].OnClick := @OnTabButton;
    x := x + i + 6;
  end;

  BuildFooter;
  BuildSettings(FPages[dpSettings]);
  BuildTheme(FPages[dpTheme]);
  BuildTools(FPages[dpTools]);
  BuildSkills(FPages[dpSkills]);
  BuildMemory(FPages[dpMemory]);
  BuildMCP(FPages[dpMCP]);
  BuildSchedule(FPages[dpSchedule]);
  BuildDir(FPages[dpDir]);
end;

procedure THubDialog.OnTabButton(Sender: TObject);
var
  b: TWxButton;
begin
  b := TWxButton(Sender);
  ShowPage(TDlgPage(b.Tag));
  SyncTabButtons;
end;

function THubDialog.PageTitle(p: TDlgPage): string;
begin
  case p of
    dpSettings: Result := Tr('设置', 'Settings');
    dpTheme:    Result := Tr('外观与语言', 'Appearance');
    dpTools:    Result := Tr('工具', 'Tools');
    dpSkills:   Result := Tr('技能', 'Skills');
    dpMemory:   Result := Tr('记忆', 'Memory');
    dpMCP:      Result := 'MCP';
    dpSchedule: Result := Tr('定时任务', 'Schedules');
    dpDir:      Result := Tr('工作目录', 'Folder');
    else        Result := '';
  end;
end;

{ 页签按钮的宽度。中文两个字和英文七八个字母差得远，写死 64 会把
  「Appearance」截成「Appear…」。这里按两种语言各给一组，
  窗口 780 宽、七个页签加起来仍有余量（中文 502，英文 622）。 }
function DlgPageTabWidth(p: TDlgPage): Integer;
begin
  Result := 64;
  if gLangEn then
  begin
    case p of
      dpSettings: Result := 82;
      dpTheme:    Result := 108;
      dpTools:    Result := 66;
      dpSkills:   Result := 66;
      dpMemory:   Result := 76;
      dpMCP:      Result := 58;
      dpSchedule: Result := 80;
      dpDir:      Result := 76;
    end;
  end
  else
  begin
    case p of
      dpSettings: Result := 64;
      dpTheme:    Result := 100;
      dpTools:    Result := 58;
      dpSkills:   Result := 58;
      dpMemory:   Result := 58;
      dpMCP:      Result := 58;
      dpSchedule: Result := 86;
      dpDir:      Result := 86;
    end;
  end;
end;

procedure THubDialog.ShowPage(p: TDlgPage);
var
  q: TDlgPage;
begin
  FCur := p;
  for q := Low(TDlgPage) to High(TDlgPage) do
    FPages[q].Visible := q = p;
  PageShown;
end;

procedure THubDialog.SyncTabButtons;
var
  p: TDlgPage;
begin
  for p := Low(TDlgPage) to High(TDlgPage) do
    if FTabBtns[p] <> nil then
      FTabBtns[p].Checked := FCur = p;
end;

procedure THubDialog.BuildFooter;
begin
  FFootBar := TPanel.Create(Self);
  FFootBar.Parent := Self;
  FFootBar.Align := alBottom;
  FFootBar.Height := 48;
  FFootBar.BevelOuter := bvNone;
  FFootBar.Color := clSide;
  FFootBar.ParentBackground := False;

  FMsg := NewLabel(FFootBar, Tr('就绪', 'Ready'), 16, 16, clDim);
  FMsg.AutoSize := False;
  FMsg.Width := 420;
  FMsg.Height := 18;

  // 不用 Anchors：控件建在还没定宽的父容器里，akRight 会把按钮推到窗口外面。
  // 统一在 LayoutFooter 里按当前宽度摆。
  FBtnSave := NewButton(FFootBar, Tr('保存并应用', 'Save & apply'), 0, 12, 108, 26, @OnSave);
  FBtnSave.Accent := True;
  FBtnClose := NewButton(FFootBar, Tr('关闭', 'Close'), 0, 12, 76, 26, @OnClose);
  FFootBar.OnResize := @LayoutFooter;
  LayoutFooter(nil);
end;

procedure THubDialog.LayoutFooter(Sender: TObject);
var
  w: Integer;
begin
  if (FFootBar = nil) or (FBtnSave = nil) then
    Exit;
  w := FFootBar.ClientWidth;
  if w < 200 then
    w := dlgW;
  FBtnSave.SetBounds(w - 16 - 108, 12, 108, 26);
  FBtnClose.SetBounds(FBtnSave.Left - 8 - 76, 12, 76, 26);
  // 状态文字要能放下一整句（「已保存；任务仍在跑……」这种），否则被裁掉
  if FMsg <> nil then
    FMsg.SetBounds(16, 16, FBtnClose.Left - 16 - 8, 20);
end;

{ ---------------- 设置页 ---------------- }

{ 「上下文窗口」「对话 token 最大上限」改成下拉选量级（档位见 wxtheme 的
  cCtxWinOpts / cConvCapOpts）。数值 → 文本、文本 → 数值都在 wxutil
  （TokenAmountText / ParseTokenAmount），配置存整数、界面显示 1M，
  两边必须一一对应。 }

{ 数值 → 下拉文本：<= 0 返回空串，交给 SetOptCombo 退回缺省档 }
function OptNumText(n: Integer): string;
begin
  if n <= 0 then
    Result := ''
  else
    Result := IntToStr(n);
end;

{ 「单轮 token 上限」的 0 是「不设」，要显示成 '0'，不能退回缺省档。
   '0' 的解析见 wxutil.ParseCapAmount。 }
function OptCapText(n: Integer): string;
begin
  if n <= 0 then
    Result := '0'
  else
    Result := TokenAmountText(n);
end;

{ 折叠方式：配置里是 'local' / 'model'，下拉里第 0 项是本地摘要、第 1 项是模型压缩 }
function FoldModeIndex(const key: string): Integer;
begin
  if FoldModeOf(key) = fmModel then
    Result := 1
  else
    Result := 0;
end;

function YOf(i: Integer): Integer;
begin
  Result := 12 + i * rowH;
end;

procedure THubDialog.BuildSettings(P: TWinControl);
var
  sb: TScrollBox;
  i, j: Integer;

  { 设置页的数值项一律下拉：档位固定，省得手敲出范围外的值（27 步、830 秒）。
    每一项的缺省档见 wxtheme 的 c*Default，配置里是 0 时显示的就是它。 }
  procedure MakeOptCombo(var c: TComboBox; const opts: array of string;
    w: Integer; withHint: Boolean);
  var
    k: Integer;
  begin
    c := TComboBox.Create(sb);
    c.Parent := sb;
    c.Style := csDropDownList;
    c.SetBounds(fldX, YOf(i), w, 24);
    StyleCombo(c);
    for k := 0 to High(opts) do
      c.Items.Add(opts[k]);
    if withHint then
      c.OnChange := @OnTokenEditChange;
  end;

begin
  sb := TScrollBox.Create(P);
  sb.Parent := P;
  sb.Align := alClient;
  sb.BorderStyle := bsNone;
  sb.Color := clBg;
  { 这一页所有控件都在左边 132 + 320 以内，唯一撑到右边的是系统提示词框，
    它由 LayoutSettings 按客户宽度算，不会溢出。关掉横条：
    留着的话它会因为「宽度刚好卡边」反复出现，把内容整体顶掉一截。 }
  sb.HorzScrollBar.Visible := False;
  FSettingsBox := sb;

  i := 0;
  NewLabel(sb, Tr('引擎', 'Engine'), lblX, YOf(i) + 4, clDim);
  FEngine := TComboBox.Create(sb);
  FEngine.Parent := sb;
  FEngine.Style := csDropDownList;   // 只能选已有的，别让人敲出一个不存在的引擎名
  FEngine.SetBounds(fldX, YOf(i), fldW, 24);
  StyleCombo(FEngine);
  FEngine.OnChange := @OnEngineChange;
  FBtnBalance := NewButton(sb, Tr('查余额', 'Balance'), fldX + fldW + 8, YOf(i) - 1, 92, 26,
    @OnBalance);
  FBalanceMsg := NewLabel(sb, '', fldX + fldW + 108, YOf(i) + 4, clDim);
  Inc(i);

  NewLabel(sb, Tr('模型', 'Model'), lblX, YOf(i) + 4, clDim);
  FModel := TComboBox.Create(sb);
  FModel.Parent := sb;
  FModel.Style := csDropDown;        // 可编辑：列表里没有的模型名也能直接敲
  FModel.SetBounds(fldX, YOf(i), fldW, 24);
  StyleCombo(FModel);
  { 换选到一个接口报过窗口的模型，就把上下文窗口跟着填上 }
  FModel.OnChange := @OnModelPick;
  FBtnModels := NewButton(sb, Tr('读取模型', 'Fetch'), fldX + fldW + 8, YOf(i) - 1, 92, 26,
    @OnFetchModels);
  FModelMsg := NewLabel(sb, '', fldX + fldW + 108, YOf(i) + 4, clDim);
  Inc(i);

  NewLabel(sb, Tr('接口地址', 'Base URL'), lblX, YOf(i) + 4, clDim);
  FBase := NewEdit(sb, fldX, YOf(i), fldW, '');
  Inc(i);

  NewLabel(sb, 'API Key', lblX, YOf(i) + 4, clDim);
  FKey := NewEdit(sb, fldX, YOf(i), fldW, '');
  FKey.PasswordChar := '*';
  Inc(i);

  FClearKey := TWxCheck.Create(sb);
  FClearKey.Parent := sb;
  FClearKey.SetBounds(fldX, YOf(i), 240, 20);
  FClearKey.Caption := Tr('清除已保存的 Key', 'Clear saved key');
  Inc(i);

  NewLabel(sb, Tr('默认工作目录', 'Default folder'), lblX, YOf(i) + 4, clDim);
  FWorkDir := NewEdit(sb, fldX, YOf(i), fldW - 70, '');
  NewButton(sb, Tr('浏览', 'Browse'), fldX + fldW - 60, YOf(i) - 1, 60, 26, @OnBrowseDir);
  Inc(i);

  NewLabel(sb, Tr('最大步数', 'Max steps'), lblX, YOf(i) + 4, clDim);
  MakeOptCombo(FMaxSteps, cStepOpts, 100, False);
  Inc(i);

  NewLabel(sb, Tr('单轮时长（秒）', 'Turn time (s)'), lblX, YOf(i) + 4, clDim);
  MakeOptCombo(FWall, cWallOpts, 100, False);
  Inc(i);

  NewLabel(sb, Tr('同一调用上限', 'Same call limit'), lblX, YOf(i) + 4, clDim);
  MakeOptCombo(FRepeat, cRepeatOpts, 100, False);
  Inc(i);

  NewLabel(sb, Tr('相同结果上限', 'Same result limit'), lblX, YOf(i) + 4, clDim);
  MakeOptCombo(FStale, cStaleOpts, 100, False);
  Inc(i);

  NewLabel(sb, Tr('token 预算（窗口 %）', 'Token budget (window %)'), lblX, YOf(i) + 4, clDim);
  MakeOptCombo(FTokenPct, cPctOpts, 100, True);
  NewLabel(sb, Tr('单轮里最多花掉上下文窗口的百分之几',
    'How much of the context window one turn may spend'),
    fldX + 110, YOf(i) + 4, clDim);
  Inc(i);

  NewLabel(sb, Tr('单轮 token 上限', 'Turn token cap'), lblX, YOf(i) + 4, clDim);
  MakeOptCombo(FTurnCap, cTurnCapOpts, 140, True);
  NewLabel(sb, Tr('绝对值。选了就按这个数算，不再看上面的百分比；0 = 取消，回到百分比',
    'Absolute. If set, the percentage above is ignored; 0 = back to the percentage'),
    fldX + 150, YOf(i) + 4, clDim);
  Inc(i);

  NewLabel(sb, Tr('对话 token 最大上限', 'Conversation token cap'), lblX, YOf(i) + 4, clDim);
  FTokenCap := TComboBox.Create(sb);
  FTokenCap.Parent := sb;
  FTokenCap.Style := csDropDownList;   // 量级固定几档，手敲一个 12345678 没有意义
  FTokenCap.SetBounds(fldX, YOf(i), 140, 24);
  StyleCombo(FTokenCap);
  for j := 0 to High(cConvCapOpts) do
    FTokenCap.Items.Add(cConvCapOpts[j]);
  FTokenCap.OnChange := @OnTokenEditChange;
  NewLabel(sb, Tr('整段对话累计，超了提示开新对话；侧栏进度条按它算比例',
    'Cumulative for the whole conversation; the sidebar bar is based on it'),
    fldX + 150, YOf(i) + 4, clDim);
  Inc(i);

  NewLabel(sb, Tr('上下文窗口', 'Context window'), lblX, YOf(i) + 4, clDim);
  FCtxWin := TComboBox.Create(sb);
  FCtxWin.Parent := sb;
  FCtxWin.Style := csDropDownList;     // 常用量级；接口自报的特殊值由 SetAmountCombo 补项
  FCtxWin.SetBounds(fldX, YOf(i), 140, 24);
  StyleCombo(FCtxWin);
  for j := 0 to High(cCtxWinOpts) do
    FCtxWin.Items.Add(cCtxWinOpts[j]);
  FCtxWin.OnChange := @OnTokenEditChange;
  NewLabel(sb, Tr('tokens。留 20%（最多 16384）给回答，用到 80% 折叠早期消息',
    'tokens. 20% (max 16384) is reserved for the answer; early messages fold at 80%'),
    fldX + 150, YOf(i) + 4, clDim);
  Inc(i);

  { 思考模式：默认 / 开启 / 关闭，对应请求体里的 enable_thinking。
    索引顺序 0 / 1 / 2，见 ApplyConfig 里的映射。 }
  NewLabel(sb, Tr('思考模式', 'Thinking mode'), lblX, YOf(i) + 4, clDim);
  FEnableThinking := TComboBox.Create(sb);
  FEnableThinking.Parent := sb;
  FEnableThinking.Style := csDropDownList;
  FEnableThinking.SetBounds(fldX, YOf(i), 140, 24);
  StyleCombo(FEnableThinking);
  FEnableThinking.Items.Add(Tr('默认', 'Default'));
  FEnableThinking.Items.Add(Tr('开启', 'On'));
  FEnableThinking.Items.Add(Tr('关闭', 'Off'));
  NewLabel(sb, Tr('「默认」= 不发字段，走模型/网关自己的设置',
    'Default = field not sent; the model/gateway decides'),
    fldX + 150, YOf(i) + 4, clDim);
  Inc(i);

  { 推理强度：可编辑下拉，「默认」= 请求里不发 reasoning_effort；
    非 OpenAI 系网关要传别的值也能手敲。 }
  NewLabel(sb, Tr('推理强度', 'Reasoning effort'), lblX, YOf(i) + 4, clDim);
  FReasoningEffort := TComboBox.Create(sb);
  FReasoningEffort.Parent := sb;
  FReasoningEffort.Style := csDropDown;
  FReasoningEffort.SetBounds(fldX, YOf(i), 140, 24);
  StyleCombo(FReasoningEffort);
  FReasoningEffort.Items.Add(Tr('默认', 'Default'));
  FReasoningEffort.Items.Add('low');
  FReasoningEffort.Items.Add('medium');
  FReasoningEffort.Items.Add('high');
  NewLabel(sb, Tr('「默认」= 不发字段；其它值原样透传，是否认得看网关',
    'Default = field not sent; other values passed through as-is'),
    fldX + 150, YOf(i) + 4, clDim);
  Inc(i);

  { 折叠方式：老行为是就地截要点（本地摘要），新加的是「先让模型汇总再折」。
    索引顺序 = 0 本地 / 1 模型，见 FoldModeIndex / FoldModeKeyOfIndex }
  NewLabel(sb, Tr('上下文折叠', 'Context fold'), lblX, YOf(i) + 4, clDim);
  FFoldMode := TComboBox.Create(sb);
  FFoldMode.Parent := sb;
  FFoldMode.Style := csDropDownList;
  FFoldMode.SetBounds(fldX, YOf(i), 140, 24);
  StyleCombo(FFoldMode);
  FFoldMode.Items.Add(Tr('本地摘要', 'Local summary'));
  FFoldMode.Items.Add(Tr('模型压缩', 'Model compression'));
  FFoldMode.OnChange := @OnTokenEditChange;
  NewLabel(sb, Tr('模型压缩：先让模型把早期对话汇总成摘要，拿到后再一次性折叠（会多一次请求）',
    'Model compression: the model summarizes the early messages first, then they are folded at once (one extra request)'),
    fldX + 150, YOf(i) + 4, clDim);
  Inc(i);

  NewLabel(sb, Tr('折叠比例（%）', 'Fold ratio (%)'), lblX, YOf(i) + 4, clDim);
  MakeOptCombo(FFoldPct, cFoldPctOpts, 100, True);
  NewLabel(sb, Tr('触发时折掉当前上下文的百分之多少；摘要会拼在折叠后第一轮的上下文开头',
    'Share of the current context folded at once; the summary leads the context right after the fold'),
    fldX + 110, YOf(i) + 4, clDim);
  Inc(i);

  { 上面三个数互相牵连（上限 ÷ 用量 = 侧栏百分比，窗口 × 百分比 = 单轮预算），
    直接按当前输入框算出「实际生效值」，填完就能核对，不用等跑一轮才知道。 }
  FTokenHint := NewLabel(sb, '', lblX, YOf(i) + 4, clDim);
  Inc(i);

  FGuard := TWxCheck.Create(sb);
  FGuard.Parent := sb;
  FGuard.SetBounds(lblX, YOf(i), 640, 20);
  FGuard.Caption := Tr('启用限制（总开关，关掉后下面三项与上排阈值全部不生效）',
    'Enable limits (master switch; off disables the three below and the numbers above)');
  Inc(i);

  FNoBudget := TWxCheck.Create(sb);
  FNoBudget.Parent := sb;
  FNoBudget.SetBounds(fldX, YOf(i), 640, 20);
  FNoBudget.Caption := Tr('关闭额度限制（步数 / 单轮时长 / token 都不限）',
    'Disable budget limits (steps, turn time and tokens unlimited)');
  Inc(i);

  FNoRepeat := TWxCheck.Create(sb);
  FNoRepeat.Parent := sb;
  FNoRepeat.SetBounds(fldX, YOf(i), 640, 20);
  FNoRepeat.Caption := Tr('关闭重复闸（同一调用不限次数）',
    'Disable repeat guard (a call may repeat without limit)');
  Inc(i);

  FNoStale := TWxCheck.Create(sb);
  FNoStale.Parent := sb;
  FNoStale.SetBounds(fldX, YOf(i), 640, 20);
  FNoStale.Caption := Tr('关闭停滞闸（返回相同内容不再判停滞）',
    'Disable stale guard (identical results no longer count as stale)');
  Inc(i);

  FStream := TWxCheck.Create(sb);
  FStream.Parent := sb;
  FStream.SetBounds(lblX, YOf(i), 400, 20);
  FStream.Caption := Tr('流式输出（逐字显示）', 'Stream output (typewriter)');
  Inc(i);

  FReadOnly := TWxCheck.Create(sb);
  FReadOnly.Parent := sb;
  FReadOnly.SetBounds(lblX, YOf(i), 480, 20);
  FReadOnly.Caption := Tr('只读模式（禁止执行命令与写文件）',
    'Read-only mode (no commands, no file writes)');
  Inc(i);

  FApproval := TWxCheck.Create(sb);
  FApproval.Parent := sb;
  FApproval.SetBounds(lblX, YOf(i), 640, 20);
  FApproval.Caption := Tr('启用工具审批（执行命令 / 写文件前先问我一声；取消勾选即跳过此功能）',
    'Ask before running commands or writing files');
  Inc(i);

  FApprovalAuto := TWxCheck.Create(sb);
  FApprovalAuto.Parent := sb;
  FApprovalAuto.SetBounds(fldX, YOf(i), 640, 20);
  FApprovalAuto.Caption := Tr('自动审批（不弹框，危险操作直接放行）',
    'Auto-approve (no dialog; dangerous operations go through)');
  Inc(i);

  FCheckPy := TWxCheck.Create(sb);
  FCheckPy.Parent := sb;
  FCheckPy.SetBounds(lblX, YOf(i), 640, 20);
  FCheckPy.Caption := Tr('启动时检查 Python（缺失时让模型自动安装）',
    'Check Python at startup (the model installs it if missing)');
  Inc(i);

  FCheckNode := TWxCheck.Create(sb);
  FCheckNode.Parent := sb;
  FCheckNode.SetBounds(lblX, YOf(i), 640, 20);
  FCheckNode.Caption := Tr('启动时检查 Node.js（缺失时让模型自动安装）',
    'Check Node.js at startup (the model installs it if missing)');
  Inc(i);

  FCheckBash := TWxCheck.Create(sb);
  FCheckBash.Parent := sb;
  FCheckBash.SetBounds(lblX, YOf(i), 640, 20);
  FCheckBash.Caption := Tr('启动时检查 bash（缺失时让模型自动安装 Git for Windows）',
    'Check bash at startup (the model installs Git for Windows if missing)');
  Inc(i);

  FKeepInTray := TWxCheck.Create(sb);
  FKeepInTray.Parent := sb;
  FKeepInTray.SetBounds(lblX, YOf(i), 640, 20);
  FKeepInTray.Caption := Tr('关窗后缩到托盘继续运行（取消勾选则关窗直接退出）',
    'Minimize to tray after closing the window (uncheck to exit on close)');
  Inc(i);

  { 图片上传：放在托盘开关后面，属于同一类「界面行为」设置 }
  FImageUpload := TWxCheck.Create(sb);
  FImageUpload.Parent := sb;
  FImageUpload.SetBounds(lblX, YOf(i), 640, 20);
  FImageUpload.Caption := Tr('允许上传图片（截图 / 读取本地图片，需要模型支持视觉理解）',
    'Allow image upload (screenshot / read local images; the model must be vision-capable)');
  Inc(i);

  NewLabel(sb, Tr('单张图片上限', 'Max size per image'), lblX, YOf(i) + 4, clDim);
  FImageKB := TComboBox.Create(sb);
  FImageKB.Parent := sb;
  FImageKB.Style := csDropDownList;    // 档位固定，见 wxvision.visionKBOpts
  FImageKB.SetBounds(fldX, YOf(i), 140, 24);
  StyleCombo(FImageKB);
  for j := 0 to High(visionKBOpts) do
    FImageKB.Items.Add(VisionKBText(visionKBOpts[j]));
  NewLabel(sb, Tr('超过就在本地缩尺寸、降质量压到上限以内再发，原图不动',
    'Anything larger is downscaled and re-encoded before sending; the file itself is untouched'),
    fldX + 150, YOf(i) + 4, clDim);
  Inc(i);

  { 视觉能力：自动判断经常判不准（新模型、私有部署改名、自建网关），
    所以给一个手动档。放在下拉里而不是藏进配置文件，是因为用户遇到
    「明明能看图却说不行」时就在这一页，看不到就等于没有。 }
  NewLabel(sb, Tr('视觉能力', 'Vision'), lblX, YOf(i) + 4, clDim);
  FImageVision := TComboBox.Create(sb);
  FImageVision.Parent := sb;
  FImageVision.Style := csDropDownList;
  FImageVision.SetBounds(fldX, YOf(i), 140, 24);
  StyleCombo(FImageVision);
  FImageVision.Items.Add(Tr('自动判断', 'Detect automatically'));
  FImageVision.Items.Add(Tr('支持看图', 'Vision-capable'));
  FImageVision.Items.Add(Tr('不支持看图', 'No vision'));
  FImageVision.OnChange := @OnImageVisionChange;
  FImageHint := NewLabel(sb, '', fldX + 150, YOf(i) + 4, clDim);
  Inc(i);

  NewLabel(sb, Tr('运行环境', 'Runtime'), lblX, YOf(i) + 4, clDim);
  FDepsInfo := NewLabel(sb, Tr('未检测', 'not checked'), fldX, YOf(i) + 4, clDim);
  NewButton(sb, Tr('重新检测', 'Rescan'), fldX + 380, YOf(i) - 2, 90, 26, @OnDepsScan);
  Inc(i);

  { 技能 / 记忆 / MCP 三个总开关只在各自的页上有（技能页、记忆页、MCP 页），
    这里原来还各有一个同义复选框：两处都能勾，保存时只读这一处，
    在专页上勾完保存就被刷回去。重复的已经删掉，别再搬回来。
    「按需查询会话流水/结论」（配置键 memo_notes.on_demand，默认 true）已经
    从界面上撤掉了：这个开关几乎没人会去关，留在界面里只会增加误解，
    需要改的话直接改配置文件。 }

  NewLabel(sb, Tr('系统提示词', 'System prompt'), lblX, YOf(i) + 4, clDim);
  { 提示词跟随界面语言分两份保存；按钮用当前语言的内置默认重置这一份 }
  NewButton(sb, Tr('恢复默认', 'Use default'), lblX + 150, YOf(i), 110, 24, @OnSysDefault);
  FSysLangLbl := NewLabel(sb, '', lblX + 270, YOf(i) + 4, clDim);
  SetUiFont(FSysLangLbl.Font, 8);
  FSys := TMemo.Create(sb);
  FSys.Parent := sb;
  // 宽度先按窗口给一个够用的，真正对齐交给 LayoutSettings：
  // 这个框是整页唯一需要「有多宽就用多宽」的控件，写死数字会在拉大窗口后留一条空
  FSys.SetBounds(lblX, YOf(i) + 22, dlgW - lblX - 30, 190);
  FSys.ScrollBars := ssAutoVertical;
  StyleInput(FSys);
  sb.OnResize := @LayoutSettings;
  Inc(i, 6);
  LayoutSettings(nil);
end;

{ 系统提示词框占满整行：左边距固定，右边留 12px 给滚动条。
  对话框是 bsSizeable，用户拉宽窗口后这一栏要跟着长。 }
procedure THubDialog.LayoutSettings(Sender: TObject);
var
  w: Integer;
begin
  if (FSettingsBox = nil) or (FSys = nil) then
    Exit;
  // 右边留 24px：垂直滚动条 17px + 一点呼吸空间。
  // 留 14 的时候正好卡在边界上，横条一会儿有一会儿没有，界面会抖
  w := FSettingsBox.ClientWidth - FSys.Left - 24;
  if w < 360 then
    w := 360;
  if FSys.Width <> w then
    FSys.Width := w;
end;

{ ---------------- 风格页 ---------------- }

procedure THubDialog.BuildTheme(P: TWinControl);
var
  l: TLabel;
  y, lx, k: Integer;
begin
  l := NewLabel(P, Tr('外观与语言', 'Appearance and language'), lblX, 14, clText);
  SetUiFont(l.Font, 12, True);

  l := NewLabel(P,
    Tr('点一下立即换色；选中的风格会记进配置文件的 ui_theme，下次启动沿用。',
       'Click to switch colors instantly; the choice goes into ui_theme and is reused next launch.'),
    lblX, 46, clDim);
  SetUiFont(l.Font, 9);

  FThemePick := TWxThemePick.Create(P);
  FThemePick.Parent := P;
  y := 78;
  // 留出右侧一列给「语言」：主题是竖排列表，右边本来就是一整条空白
  FThemePick.SetBounds(lblX, y, 470, cThemeCount * 64);
  FThemePick.OnPick := @OnThemePick;

  l := NewLabel(P, Tr('深色更省眼，浅色在投屏、户外或打印截图时更清楚。',
    'Dark is easier on the eyes; light reads better when projecting or printing.'),
    lblX, y + cThemeCount * 64 + 14, clMuted);
  SetUiFont(l.Font, 8);

  { ---- 语言 ----
    和主题放同一页。语言除了界面文案，还决定用哪一槽系统提示词。 }
  lx := lblX + 470 + 24;
  l := NewLabel(P, Tr('语言', 'Language'), lx, y - 4, clText);
  SetUiFont(l.Font, 10, True);

  FLang := TComboBox.Create(P);
  FLang.Parent := P;
  FLang.Style := csDropDownList;   // 三档就三个，别让人敲第四个出来
  FLang.SetBounds(lx, y + 24, 216, 24);
  StyleCombo(FLang);
  FLang.Items.Add(LangModeName(lmAuto));
  FLang.Items.Add(LangModeName(lmZh));
  FLang.Items.Add(LangModeName(lmEn));
  FLang.OnChange := @OnLangPick;

  FLangHint := NewLabel(P, '', lx, y + 56, clDim);
  SetUiFont(FLangHint.Font, 8);

  l := NewLabel(P,
    Tr('只改界面上的字与系统提示词的语言版本。' + LineEnding +
       '提示词中英文各存一份，互不覆盖；对话内容不变。' + LineEnding +
       '主界面保存后立刻换；本窗口下次打开时是新语言。',
       'Switches the interface text and the prompt language.' + LineEnding +
       'Prompts are kept per language; chats stay as is.' + LineEnding +
       'Main window updates on save; this dialog next open.'),
    lx, y + 80, clMuted);
  l.AutoSize := False;
  l.WordWrap := True;
  { 这段英文折成 6 行，原来 90 的高度会把最后一行切掉（显示到 "open" 就断）}
  l.SetBounds(lx, y + 80, 216, 118);
  SetUiFont(l.Font, 8);

  { ---- 字体：界面字体 / 等宽字体 / 两档字号 ----
    网页版没有这一块，字体是桌面版才有的东西。下拉框列出系统字体，也允许手敲。
    改完按「保存并应用」才真换字：换字要让所有窗口重新量字折行，
    边打字边换会一顿一顿的。 }
  y := y + cThemeCount * 64 + 42;
  l := NewLabel(P, Tr('字体', 'Fonts'), lblX, y, clText);
  SetUiFont(l.Font, 10, True);
  Inc(y, 26);

  NewLabel(P, Tr('界面字体', 'UI font'), lblX, y + 4, clDim);
  FFontUI := TComboBox.Create(P);
  FFontUI.Parent := P;
  FFontUI.SetBounds(fldX, y, 200, 24);
  FFontUI.Sorted := True;
  FFontUI.Style := csDropDown;
  StyleCombo(FFontUI);
  ListInstalledFonts(FFontUI.Items);
  FFontUI.OnChange := @OnFontPick;
  NewLabel(P, Tr('字号', 'Size'), fldX + 212, y + 4, clDim);
  FFontUISize := TComboBox.Create(P);
  FFontUISize.Parent := P;
  FFontUISize.Style := csDropDownList;   // 可调范围就 8–11，用下拉省得敲出超范围的值
  FFontUISize.SetBounds(fldX + 300, y, 64, 24);
  StyleCombo(FFontUISize);
  for k := cMinUiPt to cMaxUiPt do
    FFontUISize.Items.Add(IntToStr(k));
  FFontUISize.OnChange := @OnFontPick;
  Inc(y, 34);

  NewLabel(P, Tr('等宽字体', 'Monospace'), lblX, y + 4, clDim);
  FFontMono := TComboBox.Create(P);
  FFontMono.Parent := P;
  FFontMono.SetBounds(fldX, y, 200, 24);
  FFontMono.Sorted := True;
  FFontMono.Style := csDropDown;
  StyleCombo(FFontMono);
  ListInstalledFonts(FFontMono.Items);
  FFontMono.OnChange := @OnFontPick;
  NewLabel(P, Tr('对话字号', 'Chat size'), fldX + 212, y + 4, clDim);
  FFontChatSize := TComboBox.Create(P);
  FFontChatSize.Parent := P;
  FFontChatSize.Style := csDropDownList;   // 8–20，见 cMinChatPt / cMaxChatPt
  FFontChatSize.SetBounds(fldX + 300, y, 64, 24);
  StyleCombo(FFontChatSize);
  for k := cMinChatPt to cMaxChatPt do
    FFontChatSize.Items.Add(IntToStr(k));
  FFontChatSize.OnChange := @OnFontPick;
  NewButton(P, Tr('恢复默认', 'Reset'), fldX + 372, y - 1, 80, 26, @OnFontReset);
  Inc(y, 34);

  FFontPreview := NewLabel(P, '', lblX, y, clText);
  FFontPreview.AutoSize := False;
  FFontPreview.SetBounds(lblX, y, 660, 26);
  Inc(y, 30);

  NewLabel(P,
    Tr('界面字号 8–12；对话字号 8–24。侧栏的状态区、会话行与底部状态条会按字号重新量行高，不会叠字。',
       'UI size 8–12; chat size 8–24. The sidebar footer, session rows and status line re-measure their line heights, so nothing overlaps.'),
    lblX, y, clMuted);
end;

{ 取某一语言槽里的提示词：优先同一窗口里刚存下的草稿，
  其次配置文件里的那一槽，都没有就用该语言的内置默认。 }
function THubDialog.SysSlotText(wantEn: Boolean): string;
begin
  if FSysHasOther and (FSysOtherEn = wantEn) then
    Exit(FSysOther);
  if FHub = nil then
  begin
    if wantEn then
      Exit(DefaultSystemPromptEn);
    Exit(DefaultSystemPrompt);
  end;
  if wantEn then
  begin
    Result := FHub.Cfg.SystemEn;
    if TrimU(Result) = '' then
      Result := DefaultSystemPromptEn;
  end
  else
  begin
    Result := FHub.Cfg.System;
    if TrimU(Result) = '' then
      Result := DefaultSystemPrompt;
  end;
end;

procedure THubDialog.UpdateSysLangLbl;
begin
  if FSysLangLbl = nil then
    Exit;
  if FSysLangEn then
    FSysLangLbl.Caption := Tr('英文版提示词', 'Editing the English prompt')
  else
    FSysLangLbl.Caption := Tr('中文版提示词', 'Editing the Chinese prompt');
end;

procedure THubDialog.OnSysDefault(Sender: TObject);
begin
  if FSys = nil then
    Exit;
  if FSysLangEn then
    FSys.Lines.Text := DefaultSystemPromptEn
  else
    FSys.Lines.Text := DefaultSystemPrompt;
  FMsg.Font.Color := clDim;
  FMsg.Caption := Tr('已填入默认提示词，按「保存并应用」写入配置',
    'Default prompt loaded; press Save & apply to store it');
end;

procedure THubDialog.UpdateLangHint;
var
  m: TLangMode;
  eff, lead: string;
begin
  if FLangHint = nil then
    Exit;
  m := lmAuto;
  if (FLang <> nil) and (FLang.ItemIndex >= 0) then
    m := TLangMode(FLang.ItemIndex);
  if LangEnOf(m) then
    eff := 'English'
  else
    eff := Tr('中文', 'Chinese');
  // 下拉框里选的和已经生效的不一样时，说清楚「还没保存」
  if (FLang <> nil) and (FLang.ItemIndex = Ord(gLangMode)) then
    lead := Tr('当前生效：%s', 'In effect: %s')
  else
    lead := Tr('保存后生效：%s', 'After save: %s');
  FLangHint.Caption := Format(lead, [eff]);
end;

procedure THubDialog.OnLangPick(Sender: TObject);
var
  wantEn: Boolean;
begin
  // 不在这里改全局语言：用户可能只是翻一翻，没点保存就关窗。
  // 保存时 ApplyUiPrefs 才真正切，并通知主界面重刷。
  { 但提示词框要跟着翻：两槽分开存，切语言时先把框里的草稿留好再换内容，
    否则英文界面底下仍是一大段中文（或反过来）。 }
  if (FLang <> nil) and (FSys <> nil) and (FLang.ItemIndex >= 0) then
  begin
    wantEn := LangEnOf(TLangMode(FLang.ItemIndex));
    if wantEn <> FSysLangEn then
    begin
      FSysOther := FSys.Lines.Text;
      FSysOtherEn := FSysLangEn;
      FSysHasOther := True;
      FSys.Lines.Text := SysSlotText(wantEn);
      FSysLangEn := wantEn;
      UpdateSysLangLbl;
    end;
  end;
  UpdateLangHint;
end;

procedure THubDialog.OnThemePick(Sender: TObject);
begin
  // TWxThemePick 里已经把全局色板换掉了，这里把本窗口已有的控件逐个映射成新色
  RestyleTree(Self, ThemeAt(Ord(FShownTheme)));
  FShownTheme := CurrentThemeId;
  Color := clBg;
  Invalidate;
  if FMsg <> nil then
  begin
    FMsg.Font.Color := clDim;
    FMsg.Caption := Tr('已切换到 ', 'Switched to ') + CurrentTheme.Name +
      Tr('，按「保存并应用」写入配置', '; press Save and apply to store it');
  end;
end;

{ ---------------- 字体 ---------------- }

procedure THubDialog.UpdateFontPreview;
var
  n: string;
  s: Integer;
begin
  if FFontPreview = nil then
    Exit;
  n := TrimU(FFontUI.Text);
  if n = '' then
    n := cDefaultUiFont;
  s := PositiveInt(FFontUISize.Text, cDefaultUiSize);
  if s < cMinUiPt then
    s := cMinUiPt;
  if s > cMaxUiPt then
    s := cMaxUiPt;
  FFontPreview.Font.Name := n;
  FFontPreview.Font.Size := s;
  FFontPreview.Caption := Format(
    Tr('预览 · %s %dpt · 中文 AaBb 0123456789 函数名()',
       'Preview · %s %dpt · AaBb 0123456789 myFunc() 中文'),
    [n, s]);
end;

procedure THubDialog.OnFontPick(Sender: TObject);
begin
  FFontDirty := True;
  UpdateFontPreview;
end;

procedure THubDialog.OnFontReset(Sender: TObject);
begin
  FFontUI.Text := cDefaultUiFont;
  FFontMono.Text := cDefaultMonoFont;
  SetFontSizeCombo(FFontUISize, cDefaultUiSize, cMinUiPt, cMaxUiPt);
  SetFontSizeCombo(FFontChatSize, cDefaultChatSize, cMinChatPt, cMaxChatPt);
  FFontDirty := True;
  UpdateFontPreview;
end;

procedure THubDialog.SaveUiPrefs;
begin
  { 主题和字体都交给 Hub 落盘。这里以前是自己「读文件 - 改 - 写」，而 Hub 手里
    还攥着启动时读进来的 FCfg，下一次 PersistLocked（切会话、关窗…）就把文件按
    旧值重写一遍 —— 表现就是设置里换了主题/字体，重启又变回原样。
    语言不用写：PersistLocked 每次都从全局 gLangMode 重新取一遍。 }
  FHub.SaveThemeKey(CurrentTheme.Key);
  FHub.SaveFontPrefs(uiFontName, monoFontName, uiFontBase, chatFontBase);
end;

procedure THubDialog.ApplyUiPrefs;
var
  chatPt: Integer;
  oldEn: Boolean;
  oldMode: TLangMode;
begin
  if FFontDirty then
  begin
    chatPt := PositiveInt(FFontChatSize.Text, cDefaultChatSize);
    ApplyFontSettings(TrimU(FFontUI.Text), TrimU(FFontMono.Text),
      PositiveInt(FFontUISize.Text, cDefaultUiSize), chatPt);
    FFontDirty := False;
    FRes.UiChanged := True;
    // 换完字本窗口自己也被改过一轮字号，预览行按当前设置重新点一遍
    UpdateFontPreview;
  end;

  { 语言：下拉框是三档固定项，ItemIndex 和 TLangMode 的枚举顺序一致（见 BuildTheme）。
    改了才切；切了要告诉主界面重新取词 —— 本窗口的字不重建，
    下次打开设置时自然是新语言。 }
  oldMode := gLangMode;
  oldEn := gLangEn;
  if (FLang <> nil) and (FLang.ItemIndex >= 0) then
  begin
    if TLangMode(FLang.ItemIndex) <> FLangAtOpen then
      FRes.LangChanged := True;
    SetLangMode(TLangMode(FLang.ItemIndex));
  end;
  if (gLangMode <> oldMode) or (gLangEn <> oldEn) then
    FRes.LangChanged := True;

  { 语言变了就把系统提示词也切到对应那一槽，并推给所有会话的 agent。
    Apply 已经把这一槽的新文字写进 FCfg，这里只是重新取一次。 }
  FHub.SwitchLangSystem;

  SaveUiPrefs;
  UpdateLangHint;
end;

{ ---------------- 工具页 ---------------- }

procedure THubDialog.BuildTools(P: TWinControl);
var
  bar: TPanel;
begin
  { 顶栏一行：浏览器路径（留空 = 自动探测：固定目录 → 注册表 App Paths）。
    表单式排布，和下面的工具清单分开，改完立即生效、写进配置 }
  bar := TPanel.Create(P);
  bar.Parent := P;
  bar.Align := alTop;
  bar.Height := 40;
  bar.BevelOuter := bvNone;
  bar.Color := clBg;

  NewLabel(bar, Tr('浏览器路径', 'Browser exe'), 6, 12, clDim);
  FBrowserEdit := TEdit.Create(bar);
  FBrowserEdit.Parent := bar;
  FBrowserEdit.SetBounds(96, 6, 500, 26);
  StyleEdit(FBrowserEdit);
  FBrowserEdit.TextHint := Tr('留空 = 自动探测 Chrome / Edge',
    'Empty = auto-detect Chrome / Edge');
  if FHub <> nil then
    FBrowserEdit.Text := FHub.Cfg.BrowserExe;
  FBrowserEdit.OnEditingDone := @OnBrowserPathDone;
  NewButton(bar, Tr('浏览…', 'Browse…'), 606, 4, 90, 28, @OnPickBrowser);
  NewButton(bar, Tr('自动', 'Auto'), 702, 4, 70, 28, @OnAutoBrowser);

  FToolsMemo := TMemo.Create(P);
  FToolsMemo.Parent := P;
  FToolsMemo.Align := alClient;
  FToolsMemo.BorderSpacing.Around := 6;
  // 关掉横向滚动条：原生横条在深色底上是一条亮灰，而正文本来也不需要横滚
  FToolsMemo.ScrollBars := ssAutoVertical;
  FToolsMemo.WordWrap := True;
  StyleMemo(FToolsMemo, True);
end;

{ ---------------- 技能页 ---------------- }

procedure THubDialog.BuildSkills(P: TWinControl);
begin
  FSkAll := TWxCheck.Create(P);
  FSkAll.Parent := P;
  FSkAll.SetBounds(lblX, 12, 160, 20);
  FSkAll.Caption := Tr('启用技能系统', 'Skills enabled');
  FSkAll.OnClick := @OnSkToggle;

  FSkDir := NewLabel(P, '', 190, 15, clDim);
  NewButton(P, Tr('重新扫描', 'Rescan'), 480, 9, 90, 26, @OnSkReload);
  NewButton(P, Tr('启用/禁用所选', 'Toggle'), 578, 9, 110, 26, @OnSkToggle);

  { 去掉知识图谱后两栏铺满整页：列表窄一点、正文宽一点，两个框继续往下
    拉高；安装按钮和提示跟着压到页面底部，不留空白也不越出可视区。 }
  NewLabel(P, Tr('技能列表', 'Skills'), lblX, 40, clDim);
  NewLabel(P, Tr('技能正文（选中后显示）', 'Skill body (select a skill)'), 358, 40, clDim);
  FSkList := TListBox.Create(P);
  FSkList.Parent := P;
  { 按钮行只往下挪到 500：页签可视高约 533，再往下（试过 520）按钮下沿
    就被页签底边切掉了。列表/正文顺势长到 436，跟按钮留 6px }
  FSkList.SetBounds(lblX, 58, 330, 436);
  StyleList(FSkList);
  FSkList.OnClick := @OnSkSel;

  FSkPreview := TMemo.Create(P);
  FSkPreview.Parent := P;
  FSkPreview.SetBounds(358, 58, 398, 436);
  FSkPreview.ScrollBars := ssAutoVertical;
  StyleMemo(FSkPreview, True);

  NewButton(P, Tr('从目录安装', 'From folder'), 16, 500, 104, 26, @OnSkInstallDir);
  NewButton(P, Tr('从 ZIP 安装', 'From ZIP'), 126, 500, 104, 26, @OnSkInstallZip);
  NewButton(P, Tr('从市场安装', 'From market'), 236, 500, 110, 26, @OnSkMarket);
  NewButton(P, Tr('打开技能目录', 'Open folder'), 352, 500, 112, 26, @OnSkOpenDir);
  { 提示跟在「打开技能目录」右边，和按钮同一行：单独占一行会压到页面底部
    的状态栏上 }
  FSkNote := NewLabel(P, Tr('ZIP/目录要有 skill.md', 'ZIP/folder must contain skill.md'),
    472, 492, clDim);
  FSkNote.AutoSize := False;
  FSkNote.SetBounds(472, 506, 300, 18);

  { 「N 个技能」跟着「技能列表」一起看更顺：原来钉在页面底部，
    容易和状态栏/按钮挤在一起 }
  FSkMsg := NewLabel(P, '', lblX + 62, 40, clWarn);
end;

{ ---------------- 记忆页 ---------------- }

procedure THubDialog.BuildMemory(P: TWinControl);
var
  sh: TTabSheet;
  sb: TScrollBox;
begin
  { 记忆页用 TabBox 分两块：
      「会话摘要 + 完整内容」——本会话摘要（可手填）+ 打开历史会话窗口
      「全局记忆」        ——跨会话的长期记忆
    其它设置页保持原样。 }
  FMemPages := TPageControl.Create(P);
  FMemPages.Parent := P;
  FMemPages.Align := alClient;

  sh := TTabSheet.Create(FMemPages);
  sh.PageControl := FMemPages;
  sh.Caption := Tr('会话摘要 + 完整内容', 'Summaries + full content');

  NewButton(sh, Tr('历史会话窗口…', 'History window…'), 590, 8, 150, 26, @OnOpenHistory);

  NewLabel(sh, Tr('摘要按会话存：<工作目录>\.wzxp\memo\<会话 id>.jsonl；完整对话在「历史会话窗口」里按会话浏览。',
    'Notes are stored per conversation; full transcripts are browsed in the History window.'),
    16, 14, clDim);

  FMemoDir := NewLabel(sh, '', 16, 42, clDim);

  FMemoInput := TMemo.Create(sh);
  FMemoInput.Parent := sh;
  FMemoInput.SetBounds(16, 62, 720, 120);
  FMemoInput.ScrollBars := ssAutoVertical;
  StyleInput(FMemoInput);

  NewButton(sh, Tr('记一条摘要', 'Add note'), 16, 190, 110, 26, @OnMemoAdd);
  NewButton(sh, Tr('删除所选', 'Delete'), 134, 190, 110, 26, @OnMemoDel);
  FMemoAuto := TWxCheck.Create(sh);
  FMemoAuto.Parent := sh;
  FMemoAuto.SetBounds(260, 194, 480, 20);
  FMemoAuto.Caption := Tr('每轮对话自动记一条流水（重启也能接上）',
    'Auto-log one line per turn (survives restarts)');

  FMemoList := TWxListBox.Create(sh);
  FMemoList.Parent := sh;
  FMemoList.SetBounds(16, 226, 720, 240);
  StyleList(FMemoList);
  FMemoMsg := NewLabel(sh, '', 16, 474, clWarn);

  sh := TTabSheet.Create(FMemPages);
  sh.PageControl := FMemPages;
  sh.Caption := Tr('全局记忆', 'Global memory');

  sb := TScrollBox.Create(sh);
  sb.Parent := sh;
  sb.Align := alClient;
  sb.BorderStyle := bsNone;
  sb.Color := clBg;
  sb.HorzScrollBar.Visible := False;

  FMemAll := TWxCheck.Create(sb);
  FMemAll.Parent := sb;
  FMemAll.SetBounds(lblX, 12, 160, 20);
  FMemAll.Caption := Tr('启用记忆', 'Memory enabled');
  FMemAll.OnClick := @OnSkToggle;

  FMemDir := NewLabel(sb, '', 190, 15, clDim);
  FMemDir.AutoSize := False;
  FMemDir.SetBounds(190, 15, 520, 18);

  NewLabel(sb, Tr('生成：模型判断值得长期记住时调 memory_add 写入；也可以在上面手填一条。',
    'Made by: the model calls memory_add for facts worth keeping; you can also type one below.'),
    lblX, 40, clDim);
  NewLabel(sb, Tr('注入：以下条目每轮都拼进系统提示的 [GLOBAL MEMORY] 段，模型不必再查。',
    'Injected: these entries go into [GLOBAL MEMORY] in the system prompt every turn, no lookup needed.'),
    lblX, 58, clDim);
  NewLabel(sb, Tr('会话流水/结论另存，默认按需（memo_list 查）；取消设置页那一项就每轮注入。',
    'Session log/notes are on demand (memo_list); clear that option in Settings to inject them too.'),
    lblX, 76, clDim);

  NewLabel(sb, Tr('全局记忆（跨会话，长期成立的事实与偏好）', 'Global memory (facts and preferences that hold across conversations)'),
    lblX, 100, clDim);
  FMemInput := TMemo.Create(sb);
  FMemInput.Parent := sb;
  FMemInput.SetBounds(lblX, 120, 720, 90);
  FMemInput.ScrollBars := ssAutoVertical;
  StyleInput(FMemInput);
  NewButton(sb, Tr('保存到记忆', 'Remember'), lblX, 216, 110, 26, @OnMemAdd);
  NewButton(sb, Tr('删除所选', 'Delete'), lblX + 118, 216, 110, 26, @OnMemDel);

  FMemList := TWxListBox.Create(sb);
  FMemList.Parent := sb;
  FMemList.SetBounds(lblX, 248, 720, 240);
  StyleList(FMemList);
  FMemMsg := NewLabel(sb, '', lblX, 496, clWarn);

  FMemPages.ActivePageIndex := 0;
end;

{ ---------------- MCP 页 ---------------- }

procedure THubDialog.BuildMCP(P: TWinControl);
begin
  FMcpAll := TWxCheck.Create(P);
  FMcpAll.Parent := P;
  FMcpAll.SetBounds(lblX, 12, 160, 20);
  FMcpAll.Caption := Tr('启用 MCP', 'MCP enabled');
  FMcpAll.OnClick := @OnSkToggle;

  FMcpPath := NewLabel(P, '', 190, 15, clDim);
  NewButton(P, Tr('刷新状态', 'Refresh'), 520, 9, 90, 26, @OnMCPRefresh);
  NewButton(P, Tr('启动全部', 'Start all'), 618, 9, 90, 26, @OnMCPStart);

  FMcpList := TListBox.Create(P);
  FMcpList.Parent := P;
  FMcpList.SetBounds(lblX, 44, 738, 300);
  StyleList(FMcpList);

  FMcpMsg := NewLabel(P, '', lblX, 352, clDim);
  NewLabel(P, Tr('工具名形如 mcp__<server>__<tool>，由各服务器在 tools/list 里自报。',
    'Tool names look like mcp__<server>__<tool>; each server reports them in tools/list.'),
    lblX, 376, clDim);
end;

{ ---------------- 定时任务页 ---------------- }

procedure THubDialog.BuildSchedule(P: TWinControl);
const
  x0 = 276;    // 右栏起点（左栏列表 246 宽 + 14 间隔）
  wR = 462;    // 右栏可用宽度
begin
  FScAll := TWxCheck.Create(P);
  FScAll.Parent := P;
  FScAll.SetBounds(lblX, 12, 300, 20);
  FScAll.Caption := Tr('启用定时任务', 'Schedules enabled');
  FScAll.OnClick := @OnScToggle;

  FScDir := NewLabel(P, '', 322, 15, clDim);

  // 只影响提示词任务的「怎么拼上下文」，与总开关分两行，下面两行小字解释
  FScSolo := TWxCheck.Create(P);
  FScSolo.Parent := P;
  FScSolo.SetBounds(lblX, 36, 460, 20);
  FScSolo.Caption := Tr('提示词任务只带本轮（不拼该会话的历史）',
    'Prompt tasks: this turn only (no history)');
  FScSolo.OnClick := @OnScSoloToggle;

  NewLabel(P, Tr('结果都写进固定的「定时任务」那个会话：提示词任务交给模型跑，命令任务直接执行、输出也存进去。',
    'Everything lands in one fixed "Scheduled tasks" conversation: prompt tasks go to the model, command tasks run locally and keep their output there.'),
    lblX, 58, clDim);
  NewLabel(P, Tr('只在 WZXP 运行时检查（每 20 秒一次）；程序没开不会执行，也不会事后补跑。跑的时候不切会话、不打断当前对话。',
    'Only checked while WZXP runs (every 20 s); nothing runs while it is closed, and nothing is replayed later. Runs never switch or interrupt your current conversation.'),
    lblX, 76, clDim);

  NewLabel(P, Tr('任务（● 启用 / ○ 停用）', 'Tasks (● on / ○ off)'), lblX, 98, clDim);
  FScList := TListBox.Create(P);
  FScList.Parent := P;
  FScList.SetBounds(lblX, 118, 246, 278);
  StyleList(FScList);
  FScList.OnClick := @OnScSel;

  // ---- 右栏：选中任务的设置 ----
  // 右栏整体下移 40：左栏多了「只带本轮」那一行加两行说明，不能让它压到输入框
  NewLabel(P, Tr('名称', 'Name'), x0, 119, clDim);
  FScTitle := NewEdit(P, x0 + 44, 116, wR - 44, '');

  NewLabel(P, Tr('类型', 'Kind'), x0, 149, clDim);
  FScKind := TComboBox.Create(P);
  FScKind.Parent := P;
  FScKind.Style := csDropDownList;
  FScKind.SetBounds(x0 + 44, 146, 150, 24);
  StyleCombo(FScKind);
  FScKind.Items.Add(Tr('AI 提示词', 'AI prompt'));
  FScKind.Items.Add(Tr('本机命令', 'Local command'));
  FScKind.OnChange := @OnScKindChange;

  NewLabel(P, Tr('重复', 'Repeat'), x0 + 206, 149, clDim);
  FScRepeat := TComboBox.Create(P);
  FScRepeat.Parent := P;
  FScRepeat.Style := csDropDownList;
  FScRepeat.SetBounds(x0 + 250, 146, wR - 250, 24);
  StyleCombo(FScRepeat);
  FScRepeat.Items.Add(Tr('一次性', 'Once'));
  FScRepeat.Items.Add(Tr('每天', 'Daily'));
  FScRepeat.Items.Add(Tr('工作日', 'Weekdays'));
  FScRepeat.Items.Add(Tr('每周', 'Weekly'));
  FScRepeat.Items.Add(Tr('间隔', 'Interval'));
  FScRepeat.OnChange := @OnScRepeatChange;

  NewLabel(P, Tr('时间', 'Time'), x0, 179, clDim);
  FScTime := NewEdit(P, x0 + 44, 176, 74, '09:00');
  NewLabel(P, Tr('每周 1-7', 'Weekly 1-7'), x0 + 128, 179, clDim);
  FScWeek := NewEdit(P, x0 + 196, 176, 66, '1');
  NewLabel(P, Tr('间隔（分钟）', 'Every (min)'), x0 + 272, 179, clDim);
  FScInterval := NewEdit(P, x0 + 350, 176, 60, '60');

  NewLabel(P, Tr('内容（提示词或命令行）', 'Content (prompt or command)'), x0, 209, clDim);
  FScContent := TMemo.Create(P);
  FScContent.Parent := P;
  FScContent.SetBounds(x0, 228, wR, 96);
  FScContent.ScrollBars := ssAutoVertical;
  StyleInput(FScContent);

  NewButton(P, Tr('新建', 'New'), x0, 332, 82, 26, @OnScNew);
  NewButton(P, Tr('保存', 'Save'), x0 + 88, 332, 82, 26, @OnScSaveTask);
  NewButton(P, Tr('删除', 'Delete'), x0 + 176, 332, 82, 26, @OnScDel);
  NewButton(P, Tr('立即执行', 'Run now'), x0 + 264, 332, 100, 26, @OnScRunNow);
  NewButton(P, Tr('启用/停用', 'Toggle on'), x0 + 370, 332, 92, 26, @OnScToggleTask);

  FScMsg := NewLabel(P, '', x0, 362, clDim);

  NewLabel(P, Tr('上次运行（命令类任务会在这里留下输出）', 'Last run (command tasks leave their output here)'),
    x0, 382, clDim);
  FScLast := TMemo.Create(P);
  FScLast.Parent := P;
  FScLast.SetBounds(x0, 402, wR, 68);
  FScLast.ScrollBars := ssAutoVertical;
  FScLast.ReadOnly := True;
  StyleInput(FScLast);
end;

procedure THubDialog.SchedMsg(const s: string; warn: Boolean);
begin
  FScMsg.Caption := s;
  if warn then
    FScMsg.Font.Color := clErr
  else
    FScMsg.Font.Color := clDim;
end;

procedure THubDialog.SyncSchedFields;
var
  r: TSchedRepeat;
begin
  if FScRepeat.ItemIndex < 0 then
    r := srDaily
  else
    r := TSchedRepeat(FScRepeat.ItemIndex);
  FScTime.Enabled := r <> srInterval;
  FScWeek.Enabled := r = srWeekly;
  FScInterval.Enabled := r = srInterval;
end;

procedure THubDialog.RefreshSchedule;
var
  i, keep: Integer;
begin
  if FSchedStore = nil then
    Exit;
  keep := FScSel;
  FScLoading := True;
  try
    FScList.Items.BeginUpdate;
    try
      FScList.Items.Clear;
      for i := 0 to FSchedStore.Count - 1 do
        FScList.Items.Add(SchedLineText(FSchedStore[i]));
    finally
      FScList.Items.EndUpdate;
    end;
    FScAll.Checked := FSchedStore.Enabled;
    FScSolo.Checked := FSchedStore.Solo;
    FScDir.Caption := Tr('表：', 'File: ') + PathJoin(FSchedStore.Root, 'schedule.json');
  finally
    FScLoading := False;
  end;
  if (keep >= 0) and (keep < FScList.Items.Count) then
  begin
    FScSel := keep;
    FScList.ItemIndex := keep;
    LoadSchedTask(keep);
  end
  else
  begin
    FScSel := -1;
    FScList.ItemIndex := -1;
    FScTitle.Text := '';
    FScTime.Text := '09:00';
    FScWeek.Text := '1';
    FScInterval.Text := '60';
    FScContent.Lines.Clear;
    FScKind.ItemIndex := 0;
    FScRepeat.ItemIndex := 1;
    SyncSchedFields;
    FScLast.Lines.Clear;
    SchedMsg('', False);
  end;
end;

procedure THubDialog.LoadSchedTask(i: Integer);
var
  t: TSchedTask;
  s: string;
begin
  if (FSchedStore = nil) or (i < 0) or (i >= FSchedStore.Count) then
    Exit;
  t := FSchedStore[i];
  FScLoading := True;
  try
    FScSel := i;
    FScList.ItemIndex := i;
    FScTitle.Text := t.Title;
    FScKind.ItemIndex := Ord(t.Kind);
    FScRepeat.ItemIndex := Ord(t.RepeatMode);
    FScTime.Text := t.TimeOfDay;
    if t.WeekMask <> 0 then
      FScWeek.Text := WeekMaskInput(t.WeekMask);
    FScInterval.Text := IntToStr(t.IntervalMin);
    FScContent.Lines.Text := t.Content;
  finally
    FScLoading := False;
  end;
  SyncSchedFields;
  if t.LastRun > 0 then
    s := FormatDateTime('yyyy-mm-dd hh:nn', t.LastRun)
  else
    s := Tr('从未运行', 'never');
  SchedMsg(Tr('上次运行：', 'Last run: ') + s + '   ' +
    Tr('共 ', 'total ') + IntToStr(t.RunCount) + Tr(' 次', '') +
    '   ' + t.LastStatus, False);
  if t.LastStatus <> '' then
    FScLast.Lines.Text := t.LastStatus;
end;

procedure THubDialog.OnScSel(Sender: TObject);
begin
  if FScLoading then
    Exit;
  if FScList.ItemIndex >= 0 then
    LoadSchedTask(FScList.ItemIndex);
end;

procedure THubDialog.OnScToggle(Sender: TObject);
var
  err: string;
begin
  if (FSchedStore = nil) or FScLoading then
    Exit;
  FSchedStore.Enabled := FScAll.Checked;
  if not FSchedStore.Save(err) then
    SchedMsg(err, True)
  else if FSchedStore.Enabled then
    SchedMsg(Tr('已启用，20 秒内生效', 'Enabled, effective within 20 s'), False)
  else
    SchedMsg(Tr('已停用，到点也不会执行', 'Disabled; nothing will run'), False);
end;

procedure THubDialog.OnScSoloToggle(Sender: TObject);
var
  err: string;
begin
  if (FSchedStore = nil) or FScLoading then
    Exit;
  FSchedStore.Solo := FScSolo.Checked;
  if not FSchedStore.Save(err) then
    SchedMsg(err, True)
  else if FSchedStore.Solo then
    SchedMsg(Tr('已开启：提示词任务每次只发这一条提示词，不带该会话之前的对话（记录照旧保留）',
      'On: each prompt task sends only its prompt, without the earlier conversation (history is still kept)'), False)
  else
    SchedMsg(Tr('已关闭：提示词任务会把该会话的历史一起带上（默认行为）',
      'Off: prompt tasks carry the earlier conversation too (the default)'), False);
end;

procedure THubDialog.OnScKindChange(Sender: TObject);
begin
  if FScLoading then
    Exit;
  if FScKind.ItemIndex = Ord(skCommand) then
    SchedMsg(Tr('命令类：到点直接用 cmd /c 执行，输出也写进「定时任务」那个会话',
      'Command tasks run via cmd /c; the output lands in the same "Scheduled tasks" conversation'), False)
  else
    SchedMsg(Tr('提示词类：到点在后台把这段话发给模型，结果写进「定时任务」那个会话',
      'Prompt tasks send this text to the model in the background; the answer lands in the same conversation'), False);
end;

procedure THubDialog.OnScRepeatChange(Sender: TObject);
begin
  if FScLoading then
    Exit;
  SyncSchedFields;
end;

procedure THubDialog.OnScNew(Sender: TObject);
var
  t: TSchedTask;
  err: string;
begin
  if FSchedStore = nil then
    Exit;
  t := FSchedStore.NewTask;
  FScSel := FSchedStore.Add(t);
  if not FSchedStore.Save(err) then
  begin
    SchedMsg(err, True);
    Exit;
  end;
  RefreshSchedule;
  SchedMsg(Tr('已新建一条（每天 09:00）。填好内容和时间后点「保存」。',
    'Added a daily 09:00 task. Fill in the content and time, then press Save.'), False);
  FScContent.SetFocus;
end;

function THubDialog.SchedFromFields(const base: TSchedTask; out err: string): TSchedTask;
var
  hh, mm, mask, iv: Integer;
begin
  Result := base;
  err := '';
  Result.Title := Trim(FScTitle.Text);
  Result.Kind := TSchedKind(FScKind.ItemIndex);
  Result.RepeatMode := TSchedRepeat(FScRepeat.ItemIndex);
  Result.TimeOfDay := Trim(FScTime.Text);
  Result.Content := Trim(FScContent.Lines.Text);
  if Result.Content = '' then
  begin
    if Result.Kind = skPrompt then
      err := Tr('提示词不能为空', 'Prompt cannot be empty')
    else
      err := Tr('命令行不能为空', 'Command cannot be empty');
    Exit;
  end;
  if Result.RepeatMode <> srInterval then
  begin
    if not ParseHHMM(Result.TimeOfDay, hh, mm) then
    begin
      err := Tr('时间要写成 HH:MM，例如 09:30', 'Time must look like HH:MM, e.g. 09:30');
      Exit;
    end;
    Result.TimeOfDay := Format('%.2d:%.2d', [hh, mm]);
  end;
  if Result.RepeatMode = srWeekly then
  begin
    if (not ParseWeekMask(FScWeek.Text, mask)) or (mask = 0) then
    begin
      err := Tr('「每周」要填 1-7 的数字，逗号分隔，例如 1,3,5', 'Weekly needs digits 1-7, comma separated, e.g. 1,3,5');
      Exit;
    end;
    Result.WeekMask := mask;
  end;
  if Result.RepeatMode = srInterval then
  begin
    if (not TryStrToInt(Trim(FScInterval.Text), iv)) or (iv <= 0) then
    begin
      err := Tr('间隔要填正整数（分钟）', 'Interval must be a positive number of minutes');
      Exit;
    end;
    Result.IntervalMin := iv;
  end;
  if Result.Title = '' then
    Result.Title := SchedWhenText(Result);
end;

procedure THubDialog.OnScSaveTask(Sender: TObject);
var
  t: TSchedTask;
  err: string;
begin
  if (FSchedStore = nil) or (FScSel < 0) then
  begin
    SchedMsg(Tr('先在左边选一条任务，或点「新建」', 'Pick a task on the left, or press New'), True);
    Exit;
  end;
  t := SchedFromFields(FSchedStore[FScSel], err);
  if err <> '' then
  begin
    SchedMsg(err, True);
    Exit;
  end;
  FSchedStore.Update(FScSel, t);
  if not FSchedStore.Save(err) then
  begin
    SchedMsg(err, True);
    Exit;
  end;
  RefreshSchedule;
  SchedMsg(Tr('已保存', 'Saved'), False);
end;

procedure THubDialog.OnScDel(Sender: TObject);
var
  err: string;
begin
  if (FSchedStore = nil) or (FScSel < 0) then
    Exit;
  if not AskConfirm(Tr('删除这条定时任务？', 'Delete this scheduled task?'),
    FSchedStore[FScSel].Title, Tr('删除', 'Delete'), Tr('取消', 'Cancel')) then
    Exit;
  FSchedStore.Delete(FScSel);
  FScSel := -1;
  if not FSchedStore.Save(err) then
    SchedMsg(err, True);
  RefreshSchedule;
  SchedMsg(Tr('已删除', 'Deleted'), False);
end;

procedure THubDialog.OnScToggleTask(Sender: TObject);
var
  t: TSchedTask;
  err: string;
begin
  if (FSchedStore = nil) or (FScSel < 0) then
    Exit;
  t := FSchedStore[FScSel];
  t.Enabled := not t.Enabled;
  FSchedStore.Update(FScSel, t);
  if not FSchedStore.Save(err) then
  begin
    SchedMsg(err, True);
    Exit;
  end;
  RefreshSchedule;
  if t.Enabled then
    SchedMsg(Tr('已启用这条任务', 'Task enabled'), False)
  else
    SchedMsg(Tr('已停用这条任务', 'Task disabled'), False);
end;

procedure THubDialog.OnScRunNow(Sender: TObject);
var
  t: TSchedTask;
  why: string;
begin
  if (FSchedStore = nil) or (FScSel < 0) then
  begin
    SchedMsg(Tr('先在左边选一条任务', 'Pick a task first'), True);
    Exit;
  end;
  t := FSchedStore[FScSel];
  if Trim(t.Content) = '' then
  begin
    SchedMsg(Tr('这条任务还没有内容', 'This task has no content yet'), True);
    Exit;
  end;
  { 两类任务走的都是主窗口那条路：命令类在后台线程里跑，提示词类直接在后台
    起一轮模型 —— 都不弹框、不切会话，设置窗口照常能用。结果统一写进固定的
    「定时任务」会话，这里只回一句「提交了没、没提交是为什么」。 }
  why := '';
  if Assigned(FApp.OnRunSched) then
    why := FApp.OnRunSched(t.ID)
  else
    why := Tr('主窗口没接上执行入口', 'The scheduler is not wired to the main window');
  if why = '' then
    SchedMsg(Tr('已提交，结果写进「定时任务」那个会话（跑完这里的状态要重开本页才刷新）',
      'Submitted; the result goes to the "Scheduled tasks" conversation (reopen this page to refresh the status)'), False)
  else
    SchedMsg(why, True);
end;

{ ---------------- 目录页 ---------------- }

procedure THubDialog.BuildDir(P: TWinControl);
begin
  NewLabel(P, Tr('本会话工作目录', 'Session folder'), lblX, 14, clDim);
  FDirPath := NewEdit(P, lblX, 34, 620, '');
  // 原来这里是「上一级」：逐级点太慢，改成直接调系统的目录选择框，
  // 选完就切过去（这个页签本来就是干这件事的）
  NewButton(P, Tr('选择目录…', 'Choose…'), lblX + 628, 33, 110, 26, @OnDirPick);

  NewButton(P, Tr('用这个目录', 'Use this'), lblX, 66, 110, 26, @OnDirApply);
  NewButton(P, Tr('跟随默认', 'Use default'), lblX + 118, 66, 100, 26, @OnDirDefault);
  FDirMsg := NewLabel(P, '', lblX + 230, 72, clWarn);

  FDirCur := NewLabel(P, '', lblX, 102, clDim);

  FDirList := TListBox.Create(P);
  FDirList.Parent := P;
  FDirList.SetBounds(lblX, 124, 738, 300);
  StyleList(FDirList);
  FDirList.OnDblClick := @OnDirDblClick;

  FDirDefault := NewLabel(P, '', lblX, 432, clDim);
  NewLabel(P, Tr('双击目录逐级浏览，输入框可粘贴路径。「跟随默认」只影响本会话；改全局默认去「设置」页的默认工作目录。',
    'Double-click to browse; you can paste a path into the box. Use default affects this conversation only; change the global one under Settings.'),
    lblX, 458, clDim);
end;

{ =========================================================
   载入
   ========================================================= }

procedure THubDialog.LoadSettings;
var
  sn: TConfigSnapshot;
  i: Integer;
  v: TStrArr;
begin
  sn := FHub.ConfigSnapshot;
  { 下面设 ItemIndex 会触发 OnChange。那是「填数据」，不是用户在换引擎 ——
    不加这道闸，每次载入都会把框里的模型/接口重刷一遍目标引擎的值，
    刚读回来的窗口和 Key 提示会被盖掉。 }
  FEngineLoading := True;
  try
    FEngine.Items.Clear;
    v := sn.Engines;
    for i := 0 to High(v) do
      FEngine.Items.Add(v[i]);
    i := FEngine.Items.IndexOf(sn.Engine);
    if i < 0 then
    begin
      FEngine.Items.Add(sn.Engine);
      i := FEngine.Items.Count - 1;
    end;
    FEngine.ItemIndex := i;
  finally
    FEngineLoading := False;
  end;

  FModel.Text := sn.Model;
  FBase.Text := sn.BaseURL;
  FKey.Text := '';
  if sn.HasKey then
    FKey.TextHint := sn.KeyMask
  else
    FKey.TextHint := Tr('（还没保存 Key）', '(no key stored yet)');
  FClearKey.Checked := False;
  FWorkDir.Text := sn.WorkDir;
  { 配置里是 0（从没设过）就显示各自的缺省档；档位外的老值（27 步）临时补一项 }
  SetOptCombo(FMaxSteps, OptNumText(sn.MaxSteps), IntToStr(cStepDefault),
    Length(cStepOpts));
  SetOptCombo(FWall, OptNumText(sn.TurnWall), IntToStr(cWallDefault),
    Length(cWallOpts));
  SetOptCombo(FRepeat, OptNumText(sn.RepeatStop), IntToStr(cRepeatDefault),
    Length(cRepeatOpts));
  SetOptCombo(FStale, OptNumText(sn.StaleStop), IntToStr(cStaleDefault),
    Length(cStaleOpts));
  SetOptCombo(FTokenPct, OptNumText(sn.TokenPct), IntToStr(cPctDefault),
    Length(cPctOpts));
  SetOptCombo(FTurnCap, OptCapText(sn.TurnCap), '0', Length(cTurnCapOpts));
  { 0 = 没设，显示各自的默认档（10M / 1M）；接口报过的特殊值会补成临时项 }
  SetAmountCombo(FTokenCap, sn.TokenCap, cConvCapDefault, Length(cConvCapOpts));
  SetAmountCombo(FCtxWin, sn.ContextWindow, cCtxWinDefault, Length(cCtxWinOpts));
  if not sn.EnableThinking.Set_ then
    FEnableThinking.ItemIndex := 0
  else if sn.EnableThinking.Val then
    FEnableThinking.ItemIndex := 1
  else
    FEnableThinking.ItemIndex := 2;
  if sn.ReasoningEffort = '' then
    FReasoningEffort.Text := Tr('默认', 'Default')
  else
    FReasoningEffort.Text := sn.ReasoningEffort;
  { 配置里没写过折叠方式就是本地摘要（老行为），比例默认 50% }
  FFoldMode.ItemIndex := FoldModeIndex(sn.FoldMode);
  SetOptCombo(FFoldPct, IntToStr(SanitizeFoldPct(sn.FoldPct)),
    IntToStr(cFoldPctDefault), Length(cFoldPctOpts));
  FGuard.Checked := sn.Guard;
  FNoBudget.Checked := sn.GuardNoBudget;
  FNoRepeat.Checked := sn.GuardNoRepeat;
  FNoStale.Checked := sn.GuardNoStale;
  FStream.Checked := sn.Stream;
  FReadOnly.Checked := sn.ReadOnly;
  FApproval.Checked := sn.Approval;
  FApprovalAuto.Checked := sn.ApprovalAuto;
  FCheckPy.Checked := sn.CheckPython;
  FCheckNode.Checked := sn.CheckNode;
  FCheckBash.Checked := sn.CheckBash;
  FKeepInTray.Checked := sn.KeepInTray;
  FImageUpload.Checked := sn.ImageEnabled;
  FImageKB.ItemIndex := VisionKBIndex(sn.ImageMaxKB);
  FImageVision.ItemIndex := VisionModeIndexOf(sn.ImageVision);
  FImageAuto := FHub.VisionFlagFor(TrimU(FModel.Text));
  RefreshImageHint;
  { 技能 / 记忆 / MCP 的总开关在各自页上，由 RefreshSkills / RefreshMemory / RefreshMCP
    从运行期状态回填（勾选后立刻生效，所以以运行期为准，而不是配置快照） }
  FSys.Lines.Text := sn.SystemText;
  FSysLangEn := gLangEn;
  FSysHasOther := False;
  FSysOther := '';
  UpdateSysLangLbl;

  // 字体：读运行期全局值（用户刚换过但还没重启，这里也要显示当前生效值）
  FFontUI.Text := uiFontName;
  FFontMono.Text := monoFontName;
  SetFontSizeCombo(FFontUISize, uiFontBase, cMinUiPt, cMaxUiPt);
  SetFontSizeCombo(FFontChatSize, chatFontBase, cMinChatPt, cMaxChatPt);
  FFontDirty := False;         // 上面几次赋值会触发 OnChange，别当成用户改动
  UpdateFontPreview;

  // 语言下拉：三档固定项，枚举顺序 = 项目顺序
  if FLang <> nil then
  begin
    FLang.ItemIndex := Ord(gLangMode);
    FLangAtOpen := gLangMode;
    UpdateLangHint;
  end;
  UpdateTokenHint;
end;

{ 让「对话 token 最大上限」这类数字一填就能核对。
  单轮预算直接问 wxguard.EffectiveTurnLimitOf，别在这里再算一遍：
  以前这里按「可用窗口 × 百分比」算、闸门按「窗口 × 百分比」算，
  提示写 32,000、实际按 40,000 停，两个数对不上。 }
procedure THubDialog.UpdateTokenHint;
var
  win, pct, cap, usable, reserve, foldPct: Integer;
  g: TGuardConfig;
  turn: Int64;
  src, line: string;
begin
  if FTokenHint = nil then
    Exit;
  win := ParseTokenAmount(FCtxWin.Text, 0);
  pct := PositiveInt(FTokenPct.Text, 0);
  cap := ParseTokenAmount(FTokenCap.Text, 0);
  g := DefaultGuardConfig;
  if pct > 0 then
    g.TokenPct := pct;
  g.TurnTokenCap := ParseCapAmount(FTurnCap.Text, 0);
  if cap > 0 then
    g.ConvTokenCap := cap;
  g := SanitizeGuard(g);

  turn := EffectiveTurnLimitOf(g, win);
  if g.TurnTokenCap > 0 then
    src := Tr('单轮上限绝对值', 'turn cap, absolute')
  else
    src := Format(Tr('窗口 %d%%', 'window %d%%'), [g.TokenPct]);
  if turn > 0 then
    line := Format(Tr('单轮预算 %s（%s）／对话上限 %s', 'turn budget %s (%s) / conversation cap %s'),
      [GroupDigits(turn), src, GroupDigits(g.ConvTokenCap)])
  else
    line := Format(Tr('单轮预算不设（窗口没填、单轮上限也是 0）／对话上限 %s',
      'no turn budget (window empty, cap 0) / conversation cap %s'),
      [GroupDigits(g.ConvTokenCap)]);

  UsableWindowFor(win, usable, reserve);
  if win <= 0 then
    FTokenHint.Caption := Tr('当前生效：', 'In effect: ') + line +
      Tr('；窗口没填，折叠阈值按模型名推断', '; window empty, the fold threshold follows the model name')
  else
    FTokenHint.Caption := Format(Tr('当前生效：可用窗口 %s（%s−预留 %s）／',
      'In effect: usable %s (window %s - reserve %s) / '),
      [GroupDigits(usable), GroupDigits(win), GroupDigits(reserve)]) + line;
  { 折叠方式与比例也说清楚：换成模型压缩会多花一次请求，用户有权在保存前就知道。
    这一行是 AutoSize 的单行标签，放不下就被页面右缘切掉 —— 12pt 字号下余量只有
    十几个像素，所以只用最短的写法：「用到 80% 时」「多一次请求」上面两行的说明
    里已经有了，这里只留结论。 }
  if FFoldPct <> nil then
  begin
    foldPct := SanitizeFoldPct(PositiveInt(FFoldPct.Text, 0));
    if (FFoldMode <> nil) and (FFoldMode.ItemIndex = 1) then
      FTokenHint.Caption := FTokenHint.Caption +
        Format(Tr('／折叠 模型 %d%%', ' / fold: model %d%%'), [foldPct])
    else
      FTokenHint.Caption := FTokenHint.Caption +
        Format(Tr('／折叠 本地 %d%%', ' / fold: local %d%%'), [foldPct]);
  end;
end;

procedure THubDialog.OnTokenEditChange(Sender: TObject);
begin
  UpdateTokenHint;
end;

{ =========================================================
   引擎切换 / 读取模型
   ========================================================= }

{ 换引擎时把这个引擎**自己**的模型、接口、Key、窗口带进框里。
  以前这里什么都不做：切到 openai 之后「模型」还写着 deepseek-chat，
  「接口地址」还是 api.deepseek.com，一保存就把 deepseek 的模型名
  写进 openai 那格，请求自然打不通。 }
procedure THubDialog.OnEngineChange(Sender: TObject);
var
  p: TEngineProfile;
begin
  if FEngineLoading then
    Exit;
  p := FHub.EngineProfile(TrimU(FEngine.Text));

  FModel.Items.Clear;        // 上一个引擎拉回来的模型列表跟这里没关系
  SetLength(FModelInfos, 0); // 元信息也是上一个引擎的，别拿来填窗口
  { 视觉能力的那张表同样是按引擎拉的（同一个模型名在不同网关后面能力可能不同），
    切引擎就一起丢掉，避免拿 A 家的「支持」去配 B 家的模型 }
  FHub.SetVisionHints(nil);
  FImageAuto := FHub.VisionFlagFor(p.Model);
  RefreshImageHint;
  FModel.Text := p.Model;
  FBase.Text := p.BaseURL;
  { Key 只回掩码，明文不落到界面。切换后这个框留空 = 不动已存的 Key，
    保存时 Hub 会把目标引擎自己的 Key 装回去。 }
  FKey.Text := '';
  if p.HasKey then
    FKey.TextHint := p.KeyMask
  else
    FKey.TextHint := Tr('（这个引擎还没存 Key）', '(no key stored for this engine)');
  FClearKey.Checked := False;

  { 窗口同理：目标引擎没设过就回到默认档，让 Hub 按模型名推断。
    留着上一个引擎的 128000 去配一个 8k 的模型，会把服务端顶爆。 }
  SetAmountCombo(FCtxWin, p.ContextWindow, cCtxWinDefault, Length(cCtxWinOpts));

  FModelMsg.Caption := '';
  FModelMsg.Font.Color := clDim;
  { 换引擎后旧余额不能留在这一行：那是上一个账号的钱 }
  FBalanceMsg.Caption := '';
  FBalanceMsg.Font.Color := clDim;
  UpdateTokenHint;
end;

procedure THubDialog.OnFetchModels(Sender: TObject);
begin
  if FFetch <> nil then
    Exit;                    // 上一次还没回来，别叠着发
  FModelMsg.Caption := Tr('读取中…', 'loading…');
  FModelMsg.Font.Color := clDim;
  FBtnModels.Enabled := False;
  FMsg.Font.Color := clDim;
  FMsg.Caption := Tr('正在向 ', 'Fetching models from ') + TrimU(FBase.Text) + Tr(' 读取模型列表…', '…');
  FFetch := TModelFetch.Create(FHub, TrimU(FEngine.Text),
    TrimU(FBase.Text), TrimU(FKey.Text));
  FFetchTimer.Enabled := True;
end;

function THubDialog.CtxOfModel(const aName: string): Integer;
var
  i: Integer;
begin
  Result := 0;
  if aName = '' then
    Exit;
  for i := 0 to High(FModelInfos) do
    if FModelInfos[i].Name = aName then
      Exit(FModelInfos[i].ContextLen);
end;

function THubDialog.HasModel(const aName: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(FModelInfos) do
    if FModelInfos[i].Name = aName then
      Exit(True);
end;

procedure THubDialog.OnModelPick(Sender: TObject);
var
  ctx, old: Integer;
begin
  if FModelLoading then
    Exit;
  { 换选模型：提示行跟着变，但**不改**运行状态 —— 还没点「保存并应用」，
    当前模型并没有变。这里只算给界面看，真正生效在 Hub.Apply 那一刻。 }
  FImageAuto := FHub.VisionFlagFor(TrimU(FModel.Text));
  RefreshImageHint;
  { 接口没报长度（0）就什么都不做：用户手填的窗口不能被抹掉 }
  ctx := CtxOfModel(TrimU(FModel.Text));
  if ctx <= 0 then
    Exit;
  old := ParseTokenAmount(FCtxWin.Text, 0);
  if old = ctx then
    Exit;
  SetAmountCombo(FCtxWin, ctx, cCtxWinDefault, Length(cCtxWinOpts));
  UpdateTokenHint;
  FMsg.Font.Color := clDim;
  FMsg.Caption := Format(Tr('已按接口返回值把上下文窗口填成 %s（改之前是 %s）',
    'Context window set to %s from the API (was %s)'),
    [GroupDigits(ctx), IfThenStr(old > 0, GroupDigits(old), Tr('空', 'empty'))]);
end;

procedure THubDialog.OnFetchPoll(Sender: TObject);
var
  ok: Boolean;
  models: TModelInfoArr;
  err, cur: string;
  i, withCtx, ctx, oldCtx: Integer;
begin
  if (FFetch = nil) or (not FFetch.Finished) then
    Exit;
  FFetchTimer.Enabled := False;
  FFetch.WaitFor;
  ok := FFetch.Ok;
  models := FFetch.Models;
  err := FFetch.Err;
  FreeAndNil(FFetch);
  FBtnModels.Enabled := True;

  if not ok then
  begin
    { 按钮旁边只放得下四个字，完整原因写到下面那行状态里 }
    FModelMsg.Caption := Tr('读取失败', 'failed');
    FModelMsg.Font.Color := clErr;
    FMsg.Font.Color := clErr;
    FMsg.Caption := Tr('读取模型失败：', 'Could not fetch models: ') + err +
      Tr('（也可以直接在框里手敲模型名）', ' (you can also type a model name by hand)');
    Exit;
  end;

  FModelInfos := models;       // 之后换选模型时据此填窗口
  cur := TrimU(FModel.Text);
  { 拉列表是**只读**动作：把接口自报的视觉能力交给 Hub 存起来就完事，
    这里不改任何运行状态 —— 用户还没选、没保存，当前模型并没有变。
    判定统一在「切换模型」那一刻做（Hub.Apply → VisionFlagFor），
    界面这一行的提示按框里的模型名现算，跟真正生效的口径是同一个函数。 }
  FHub.SetVisionHints(models);
  FImageAuto := FHub.VisionFlagFor(cur);
  RefreshImageHint;
  withCtx := 0;
  FModelLoading := True;
  try
    FModel.Items.Clear;
    for i := 0 to High(models) do
    begin
      FModel.Items.Add(models[i].Name);
      if models[i].ContextLen > 0 then
        Inc(withCtx);
    end;
    FModel.Text := cur;        // 手敲的名字别因为刷新列表被冲掉
  finally
    FModelLoading := False;
  end;

  { 接口自报的窗口比按模型名猜的准，读到就填上；读不到一个字都不改 }
  ctx := CtxOfModel(cur);
  oldCtx := ParseTokenAmount(FCtxWin.Text, 0);
  FModelMsg.Font.Color := clOk;
  FMsg.Font.Color := clOk;
  if ctx > 0 then
  begin
    SetAmountCombo(FCtxWin, ctx, cCtxWinDefault, Length(cCtxWinOpts));
    UpdateTokenHint;
    FModelMsg.Caption := Format(Tr('共 %d 个 · %d 个带窗口', '%d found, %d with window'),
      [Length(models), withCtx]);
    if oldCtx = ctx then
      FMsg.Caption := Format(Tr('已读取 %d 个模型（%d 个带上下文长度）；%s 的窗口本来就是 %s，和接口一致',
        'Loaded %d models (%d with a context length); %s already matches the API at %s'),
        [Length(models), withCtx, cur, GroupDigits(ctx)])
    else
      FMsg.Caption := Format(Tr('已读取 %d 个模型（%d 个带上下文长度）；窗口已按接口返回值从 %s 改成 %s',
        'Loaded %d models (%d with a context length); window updated from %s to %s'),
        [Length(models), withCtx,
         IfThenStr(oldCtx > 0, GroupDigits(oldCtx), Tr('空', 'empty')), GroupDigits(ctx)]);
  end
  else
  begin
    FModelMsg.Caption := Format(Tr('共 %d 个', '%d found'), [Length(models)]);
    if not HasModel(cur) then
      { 配置里留着的名字接口已经不提供了（改过名）。不点明这一点的话，
        用户会以为「接口没报长度」，其实这个模型根本不在列表里 }
      FMsg.Caption := Format(Tr('已读取 %d 个模型，但列表里没有 %s 这个名字（下拉框里是接口现在给的名字）；窗口沿用 %s',
        'Loaded %d models, but none is called %s (the dropdown lists what the API serves now). Keeping window %s'),
        [Length(models), cur,
         IfThenStr(oldCtx > 0, GroupDigits(oldCtx), Tr('空', 'empty'))])
    else if withCtx > 0 then
      FMsg.Caption := Format(Tr('已读取 %d 个模型（%d 个带上下文长度），但 %s 这个接口没报，窗口沿用 %s；可以手填',
        'Loaded %d models (%d with a context length), but not for %s. Keeping window %s; you can type the real value'),
        [Length(models), withCtx, cur,
         IfThenStr(oldCtx > 0, GroupDigits(oldCtx), Tr('空', 'empty'))])
    else
      FMsg.Caption := Format(Tr('已读取 %d 个模型；这家接口的 /models 不带上下文长度，窗口沿用 %s，可手填',
        'Loaded %d models; this API does not report context length. Keeping window %s; you can type the real value'),
        [Length(models), IfThenStr(oldCtx > 0, GroupDigits(oldCtx), Tr('空', 'empty'))]);
  end;
end;

{ =========================================================
   模型列表请求（工作线程）
   ========================================================= }

constructor TModelFetch.Create(hub: THub; const engine, base, key: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;   // 由窗口在轮询到结果后释放，避免读结果时对象已经没了
  FHub := hub;
  FEngine := engine;
  FBase := base;
  FKey := key;
  FOk := False;
  FErr := '';
  SetLength(FModels, 0);
  Start;
end;

procedure TModelFetch.Execute;
begin
  try
    FOk := FHub.FetchModelInfos(FEngine, FBase, FKey, FModels, FErr);
  except
    on E: Exception do
    begin
      FOk := False;
      FErr := E.Message;
    end;
  end;
end;

{ 余额数字按币种加符号；币种未知就只显示数字，别瞎猜是人民币还是美元 }
function BalanceMoney(const cur, amount: string): string;
begin
  Result := amount;
  if amount = '' then
    Exit;
  if cur = 'CNY' then
    Result := '¥' + amount
  else if cur = 'USD' then
    Result := '$' + amount
  else if cur <> '' then
    Result := cur + ' ' + amount;
end;

{ =========================================================
   余额查询（工作线程）
   ========================================================= }

constructor TBalanceFetch.Create(hub: THub; const engine, base, key: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FHub := hub;
  FEngine := engine;
  FBase := base;
  FKey := key;
  FOk := False;
  FInfo := EmptyBalanceInfo;
  FErr := '';
  Start;
end;

procedure TBalanceFetch.Execute;
begin
  try
    FOk := FHub.FetchBalance(FEngine, FBase, FKey, FInfo, FErr);
  except
    on E: Exception do
    begin
      FOk := False;
      FErr := E.Message;
    end;
  end;
end;

procedure THubDialog.OnBalance(Sender: TObject);
begin
  if FBalFetch <> nil then
    Exit;                    // 上一次还没回来，别叠着发
  FBalanceMsg.Caption := Tr('查询中…', 'loading…');
  FBalanceMsg.Font.Color := clDim;
  FBtnBalance.Enabled := False;
  FMsg.Font.Color := clDim;
  FMsg.Caption := Tr('正在查询 ', 'Checking balance at ') + TrimU(FBase.Text) + '…';
  FBalFetch := TBalanceFetch.Create(FHub, TrimU(FEngine.Text),
    TrimU(FBase.Text), TrimU(FKey.Text));
  FBalTimer.Enabled := True;
end;

function THubDialog.BalanceText(const info: TBalanceInfo): string;
begin
  Result := Tr('服务商：', 'Provider: ') +
    IfThenStr(info.Provider <> '', info.Provider,
      Tr('自定义接口', 'Custom endpoint')) + #10;
  Result := Result + Format(Tr('可用余额：%s', 'Available: %s'),
    [BalanceMoney(info.Currency, info.Available)]) + #10;
  if info.Granted <> '' then
    Result := Result + Format(Tr('赠金 / 代金券：%s', 'Granted / voucher: %s'),
      [BalanceMoney(info.Currency, info.Granted)]) + #10;
  if info.ToppedUp <> '' then
    Result := Result + Format(Tr('充值 / 现金：%s', 'Topped up / cash: %s'),
      [BalanceMoney(info.Currency, info.ToppedUp)]) + #10;
  if info.Frozen <> '' then
    Result := Result + Format(Tr('冻结：%s', 'Frozen: %s'),
      [BalanceMoney(info.Currency, info.Frozen)]) + #10;
  if info.Credit <> '' then
    Result := Result + Format(Tr('可用授信：%s', 'Available credit: %s'),
      [BalanceMoney(info.Currency, info.Credit)]) + #10;
  if info.Used <> '' then
    Result := Result + Format(Tr('已用：%s', 'Used: %s'),
      [BalanceMoney(info.Currency, info.Used)]) + #10;
  if info.Limit <> '' then
    Result := Result + Format(Tr('额度上限：%s', 'Credit limit: %s'),
      [BalanceMoney(info.Currency, info.Limit)]) + #10;
  if info.HasAvailableFlag then
    Result := Result + Tr('账户状态：', 'Account status: ') +
      IfThenStr(info.IsAvailable, Tr('可调用', 'usable'),
        Tr('余额不足 / 不可用', 'insufficient')) + #10;
  Result := Result + #10 + Tr('查询地址：', 'Endpoint: ') + info.URL;
end;

procedure THubDialog.OnBalancePoll(Sender: TObject);
var
  ok: Boolean;
  info: TBalanceInfo;
  err: string;
begin
  if (FBalFetch = nil) or (not FBalFetch.Finished) then
    Exit;
  FBalTimer.Enabled := False;
  FBalFetch.WaitFor;
  ok := FBalFetch.Ok;
  info := FBalFetch.Info;
  err := FBalFetch.Err;
  FreeAndNil(FBalFetch);
  FBtnBalance.Enabled := True;

  if not ok then
  begin
    FBalanceMsg.Caption := Tr('查询失败', 'failed');
    FBalanceMsg.Font.Color := clErr;
    FMsg.Font.Color := clErr;
    FMsg.Caption := Tr('查询余额失败：', 'Balance query failed: ') + err;
    ShowMessage(Tr('查询余额失败', 'Balance query failed') + #10#10 + err);
    Exit;
  end;

  FBalanceMsg.Caption := BalanceMoney(info.Currency, info.Available);
  FBalanceMsg.Font.Color := clOk;
  FMsg.Font.Color := clDim;
  FMsg.Caption := Format(Tr('%s 可用余额 %s', '%s available: %s'),
    [IfThenStr(info.Provider <> '', info.Provider,
      Tr('自定义接口', 'Custom endpoint')),
     BalanceMoney(info.Currency, info.Available)]);
  ShowMessage(BalanceText(info));
end;

procedure THubDialog.LoadTools;
var
  sb: TStringList;
  st: TStateSnapshot;
  ti: TToolInfoArr;
  ag: TAgent;
  us: TUsage;
  ttl, src: string;
  g: TGuardConfig;
  tn, i: Integer;
  turn: Int64;

  function TokPct(used, cap: Integer): Integer;
  var
    q: Int64;
  begin
    Result := 0;
    if cap <= 0 then
      Exit;
    { 累计 token 可达千万级，used*100 会溢出 32 位 Integer 变成负数，先转 Int64 }
    q := Int64(used) * 100 div cap;
    if q < 0 then q := 0;
    if q > 100 then q := 100;
    Result := Integer(q);
  end;

begin
  us.TotalTokens := 0;
  ag := FHub.ActiveAgent;
  if ag <> nil then
    ag.Meta(ttl, tn, us);
  sb := TStringList.Create;
  try
    st := FHub.StateSnapshot;
    turn := 0;
    if st.Guard then
    begin
      g := DefaultGuardConfig;
      g.TokenPct := st.TokenPct;
      g.TurnTokenCap := st.TurnCap;
      turn := EffectiveTurnLimitOf(g, st.ContextWindow);
    end;
    sb.Add(Tr('启动信息', 'Startup'));
    sb.Add('--------');
    for i := 0 to FApp.Notes.Count - 1 do
      sb.Add('  ' + FApp.NoteAt(i));
    sb.Add('');

    sb.Add(Tr('运行状态', 'Runtime'));
    sb.Add('--------');
    sb.Add(Format(Tr('  引擎 %s  模型 %s  流式 %s  只读 %s', '  Engine %s  Model %s  Stream %s  Read-only %s'),
      [st.Engine, st.Model, BoolStr(st.Stream), BoolStr(st.ReadOnly)]));
    sb.Add(Format(Tr('  工作目录 %s（默认 %s）', '  Folder %s (default %s)'), [st.WorkDir, st.DefaultWorkDir]));
    sb.Add(Format(Tr('  已运行 %s   会话 %s', '  Uptime %s   Session %s'), [st.Uptime, Copy(st.ActiveID, 1, 12)]));
    sb.Add(Format(Tr('  技能 %d   记忆 %d   MCP %d/%d 服务器、%d 个工具', '  Skills %d   Memories %d   MCP %d/%d servers, %d tools'),
      [st.Skills, st.Memories, st.MCPReady, st.MCPServers, st.MCPTools]));
    sb.Add(Format(Tr('  上下文 窗口 %s / 可用 %s / 已用 %s（%d%%） 消息 %d 条，折叠 %d 次、丢弃 %d 条', '  Context window %s / usable %s / used %s (%d%%)  %d messages, folded %d times, dropped %d'),
      [GroupDigits(st.Context.Window), GroupDigits(st.Context.Usable),
       GroupDigits(st.Context.Used), st.Context.Percent, st.Context.Messages,
       st.Context.Folds, st.Context.Trimmed]));
    sb.Add(Format(Tr('  token 用量 %s / 对话上限 %s（%d%%）', '  Tokens used %s / conversation cap %s (%d%%)'),
      [GroupDigits(us.TotalTokens), GroupDigits(st.TokenCap),
       TokPct(us.TotalTokens, st.TokenCap)]));
    if turn > 0 then
    begin
      if st.TurnCap > 0 then
        src := Tr('单轮上限绝对值', 'turn cap, absolute')
      else
        src := Format(Tr('窗口 %d%%', 'window %d%%'), [st.TokenPct]);
      sb.Add(Format(Tr('  单轮预算 %s（%s）', '  Turn budget %s (%s)'), [GroupDigits(turn), src]));
    end;
    sb.Add(Tr('  限制 ', '  Guards ') + st.GuardNote);
    sb.Add('');

    sb.Add(Tr('系统环境', 'System environment'));
    sb.Add('--------');
    sb.Add('  ' + EnvDescribe(FApp.Env));
    sb.Add(Format('  cmd        %s', [BoolStr(FApp.Env.Caps.Cmd)]));
    sb.Add(Format('  cscript    %s  %s', [BoolStr(FApp.Env.Caps.CScript),
      FApp.Env.Caps.CScriptPath]));
    sb.Add(Format('  PowerShell %s  %s  %s', [BoolStr(FApp.Env.Caps.PowerShell),
      FApp.Env.Caps.PowerShellVersion, FApp.Env.Caps.PowerShellPath]));
    sb.Add(Format('  bash       %s  %s', [BoolStr(FApp.Env.Caps.Bash),
      FApp.Env.Caps.BashPath]));
    sb.Add(Format('  python     %s  %s  %s', [BoolStr(FApp.Env.Caps.Python),
      FApp.Env.Caps.PythonVersion, FApp.Env.Caps.PythonPath]));
    sb.Add(Format('  node       %s  %s  %s', [BoolStr(FApp.Env.Caps.Node),
      FApp.Env.Caps.NodeVersion, FApp.Env.Caps.NodePath]));
    sb.Add('');

    ti := FHub.ToolsInfo;
    sb.Add(Format(Tr('可用工具（%d 个）', 'Available tools (%d)'), [Length(ti)]));
    sb.Add('--------');
    for i := 0 to High(ti) do
      sb.Add(Format('  %-14s %-4s %s', [ti[i].Name,
        IfThenStr(ti[i].ReadOnly, Tr('只读', 'RO'), ''), ti[i].Description]));

    FToolsMemo.Lines.Assign(sb);
  finally
    sb.Free;
  end;
end;

procedure THubDialog.RefreshSkills;
var
  ls: TSkillEntryArr;
  i: Integer;
begin
  FSkAll.Checked := FHub.Skills.Enabled;
  FSkDir.Caption := FHub.Skills.SkillsDir;
  FSkList.Items.Clear;
  ls := FHub.Skills.List;
  for i := 0 to High(ls) do
    FSkList.Items.Add(Format('%s  %s', [ls[i].Name,
      IfThenStr(ls[i].Enabled, '', Tr('（已禁用）', '(disabled)'))]));
  FSkMsg.Caption := Format(Tr('%d 个技能', '%d skills'), [Length(ls)]);
end;

procedure THubDialog.RefreshMemory;
var
  me: TMemoryEntryArr;
  mo: TMemoEntryArr;
  m: TMemoStore;
  i: Integer;
begin
  FMemAll.Checked := FHub.Mem.Enabled;
  FMemoAuto.Checked := FHub.ConfigSnapshot.AutoMemo;
  FMemDir.Caption := FHub.Mem.Root;
  FMemList.Items.Clear;
  me := FHub.Mem.List;
  for i := 0 to High(me) do
    FMemList.Items.Add(Format('%d. [%s] %s', [i + 1, me[i].Date, me[i].Memory]));
  FMemMsg.Caption := Format(Tr('共 %d 条', '%d entries'), [Length(me)]);
  FitListScrollWidth(FMemList);

  m := FHub.ActiveMemo;
  FMemoList.Items.Clear;
  if m = nil then
  begin
    FMemoDir.Caption := Tr('（本会话暂无摘要目录）', '(no notes folder for this conversation yet)');
    FMemoMsg.Caption := '';
    FitListScrollWidth(FMemoList);
    Exit;
  end;
  FMemoDir.Caption := m.Dir;
  // 用 List（含第 0 条 goal）而不是 Notes：删摘要走的是同一个索引，
  // 两个列表混用会差一位，删掉的不是用户点的那条
  mo := m.List;
  for i := 0 to High(mo) do
    FMemoList.Items.Add(Format('%d. %s[%s] %s',
      [i + 1, IfThenStr(mo[i].Kind = memoKindGoal, Tr('【目的】', '[Goal] '), ''), mo[i].Date, mo[i].Memory]));
  if Length(mo) = 0 then
    FMemoList.Items.Add(Tr('（还没有摘要。模型干活时用 memo_add 记结论，也可以在上面手填一条）', '(No notes yet. The model records findings with memo_add; you can also type one above.)'));
  if FHub.ActiveAgent <> nil then
    FMemoMsg.Caption := Format(Tr('本会话 %d 条消息 · 摘要 %d 条（含工作目的）', '%d messages in this conversation - %d notes (goal included)'),
      [FHub.ActiveAgent.MessageCount, Length(mo)])
  else
    FMemoMsg.Caption := Format(Tr('摘要 %d 条（含工作目的）', '%d notes (goal included)'), [Length(mo)]);
  FitListScrollWidth(FMemoList);
end;

{ 视觉能力下拉：索引 0 自动 / 1 支持 / 2 不支持。和 TVisionFlag 互转。
  刻意不用 Ord(TVisionFlag) 直接当下标：枚举顺序变一下就会静默错位，
  而这里错了的表现是「选了支持却仍被判不支持」，很难查。 }
function VisionModeAt(index: Integer): TVisionFlag;
begin
  case index of
    1: Result := vfYes;
    2: Result := vfNo;
  else
    Result := vfUnknown;
  end;
end;

function VisionModeIndexOf(f: TVisionFlag): Integer;
begin
  case f of
    vfYes: Result := 1;
    vfNo: Result := 2;
  else
    Result := 0;
  end;
end;

procedure THubDialog.RefreshImageHint;
var
  auto: TVisionFlag;
  ovr: TVisionFlag;
  s: string;
begin
  if FImageHint = nil then
    Exit;
  { 下拉框里选的是「保存后会生效的」，提示行要说清哪个是手动、哪个是自动 }
  if FImageVision <> nil then
    ovr := VisionModeAt(FImageVision.ItemIndex)
  else
    ovr := VisionOverride;
  auto := FImageAuto;

  if ovr = vfYes then
  begin
    s := Tr('● 已手动设为「支持看图」', '● Manually set to vision-capable');
    FImageHint.Font.Color := clAccent;
  end
  else if ovr = vfNo then
  begin
    s := Tr('○ 已手动设为「不支持看图」，截图与读图工具不会注册',
      '○ Manually set to "no vision": screenshot and read-image tools are not registered');
    FImageHint.Font.Color := clWarn;
  end
  else if auto = vfYes then
  begin
    s := Tr('● 自动判断：支持视觉理解', '● Detected: vision-capable');
    FImageHint.Font.Color := clAccent;
  end
  else if auto = vfNo then
  begin
    s := Tr('○ 自动判断：不支持看图（判错了就上面改成「支持看图」）',
      '○ Detected: no vision (switch to "Vision-capable" above if that is wrong)');
    FImageHint.Font.Color := clWarn;
  end
  else
  begin
    s := Tr('？ 自动判断不出来，按「可以试」处理：工具照常注册',
      '? Could not detect; treated as "try it": tools stay registered');
    FImageHint.Font.Color := clDim;
  end;
  FImageHint.Caption := s;
end;

procedure THubDialog.OnImageVisionChange(Sender: TObject);
begin
  RefreshImageHint;
end;

procedure THubDialog.RefreshMCP;
var
  sts: TMCPStatusArr;
  i: Integer;
  s: string;
begin
  FMcpAll.Checked := FHub.MCP.Enabled;
  if FApp.McpPath = '' then
    FMcpPath.Caption := Tr('未找到 .mcp.json', '.mcp.json not found')
  else
    FMcpPath.Caption := FApp.McpPath;
  FMcpList.Items.Clear;
  sts := FHub.MCP.Statuses;
  for i := 0 to High(sts) do
  begin
    if sts[i].Ready then
      s := Format(Tr('● %s — 就绪，%d 个工具', '● %s — ready, %d tools'),
        [sts[i].Name, sts[i].ToolCount])
    else if sts[i].Error <> '' then
      s := Format(Tr('○ %s — 未就绪：%s', '○ %s — not ready: %s'), [sts[i].Name, sts[i].Error])
    else
      s := Format(Tr('○ %s — 未启动', '○ %s — not started'), [sts[i].Name]);
    FMcpList.Items.Add(s);
    FMcpList.Items.Add('    ' + sts[i].Command);
  end;
  if Length(sts) = 0 then
    FMcpMsg.Caption := Tr('没有可用的 MCP 服务器', 'No MCP servers available')
  else
    FMcpMsg.Caption := Format(Tr('%d 个服务器', '%d servers'), [Length(sts)]);
end;

procedure THubDialog.RefreshDir(const path: string);
var
  st: TStateSnapshot;
  dirs: TStrArr;
  i: Integer;
begin
  FDirPath.Text := path;
  FDirCur.Caption := Tr('目录内容：', 'Contents: ') + path;
  FDirList.Items.Clear;
  FDirList.Items.Add('  ..');
  dirs := SortedDirNames(path, True);
  for i := 0 to High(dirs) do
    FDirList.Items.Add('  ' + dirs[i]);
  st := FHub.StateSnapshot;
  FDirDefault.Caption := Tr('默认目录：', 'Default folder: ') + st.DefaultWorkDir +
    Tr('（= 启动参数 --workdir，未指定就是 exe 所在目录；本会话', ' (= --workdir; defaults to the exe folder; this conversation ') +
    IfThenStr(st.WorkDirDefault, Tr('跟随默认', 'follows the default'), Tr('已单独指定', 'has its own')) + '）';
end;

{ =========================================================
   事件
   ========================================================= }

procedure THubDialog.PageShown;
begin
  case FCur of
    dpDir: RefreshDir(FHub.ActiveWorkDir);
    dpMemory: RefreshMemory;
    dpSkills: RefreshSkills;
    dpMCP: RefreshMCP;
    dpTools: LoadTools;
  end;
end;

procedure THubDialog.OnSave(Sender: TObject);
var
  u: TConfigUpdate;
  err: string;
begin
  u := NewConfigUpdate;
  if FEngine.ItemIndex >= 0 then
    u.Engine := FEngine.Text;
  u.Model := TrimU(FModel.Text);
  u.BaseURL := TrimU(FBase.Text);
  if TrimU(FKey.Text) <> '' then
    u.APIKey := TrimU(FKey.Text);
  u.ClearKey := FClearKey.Checked;
  u.WorkDir := TrimU(FWorkDir.Text);
  u.MaxSteps := PositiveInt(FMaxSteps.Text, 0);
  u.TurnWall := PositiveInt(FWall.Text, 0);
  u.RepeatStop := PositiveInt(FRepeat.Text, 0);
  u.StaleStop := PositiveInt(FStale.Text, 0);
  u.TokenPct := PositiveInt(FTokenPct.Text, 0);
  u.TurnCap := ParseCapAmount(FTurnCap.Text, 0);
  u.TokenCap := ParseTokenAmount(FTokenCap.Text, 0);
  u.ContextWindow := ParseTokenAmount(FCtxWin.Text, 0);
  if FFoldMode.ItemIndex = 1 then
    u.FoldMode := FoldModeKey(fmModel)
  else
    u.FoldMode := FoldModeKey(fmLocal);
  u.FoldPct := PositiveInt(FFoldPct.Text, 0);
  { 「默认」/空 = 显式清掉旧值；'-' 是 Hub 那边约定的清空哨兵 }
  u.ReasoningEffort := TrimU(FReasoningEffort.Text);
  if (u.ReasoningEffort = '') or (u.ReasoningEffort = '默认') or
     (u.ReasoningEffort = 'Default') or (FReasoningEffort.ItemIndex = 0) then
    u.ReasoningEffort := '-';
  case FEnableThinking.ItemIndex of
    1: u.EnableThinking := 1;   // 开启
    2: u.EnableThinking := 0;   // 关闭
  else
    u.EnableThinking := -1;     // 默认：删键、不发字段
  end;
  u.Stream := NewOptBool(FStream.Checked);
  u.ReadOnly := NewOptBool(FReadOnly.Checked);
  u.Approval := NewOptBool(FApproval.Checked);
  u.ApprovalAuto := NewOptBool(FApprovalAuto.Checked);
  u.CheckPython := NewOptBool(FCheckPy.Checked);
  u.CheckNode := NewOptBool(FCheckNode.Checked);
  u.CheckBash := NewOptBool(FCheckBash.Checked);
  u.ImageEnabled := NewOptBool(FImageUpload.Checked);
  u.ImageMaxKB := VisionKBAt(FImageKB.ItemIndex);
  u.ImageVision := VisionModeKey(VisionModeAt(FImageVision.ItemIndex));
  u.KeepInTray := NewOptBool(FKeepInTray.Checked);
  { 总开关取各自页上的那个（工具页的重复复选框已删）。
    点复选框时已经立刻作用到运行期对象了，这里把它一并落到配置里；
    否则保存会被当成「用户关掉了」，勾选当场被刷回去。 }
  u.SkillsEnabled := NewOptBool(FSkAll.Checked);
  { 逐个技能的开关是「点了就改内存」，落盘靠这里：不带名单的话
    重开软件会按配置里的旧值（多为空）重新全部启用。 }
  u.SkillsDisabled := FHub.Skills.DisabledList;
  u.SkillsDisabledSet := True;
  u.MemoryEnabled := NewOptBool(FMemAll.Checked);
  u.AutoMemo := NewOptBool(FMemoAuto.Checked);
  // 按需查询会话流水/结论（memo_notes.on_demand）只在配置文件里设，界面不再改它
  u.MCPEnabled := NewOptBool(FMcpAll.Checked);
  u.Guard := NewOptBool(FGuard.Checked);
  u.GuardNoBudget := NewOptBool(FNoBudget.Checked);
  u.GuardNoRepeat := NewOptBool(FNoRepeat.Checked);
  u.GuardNoStale := NewOptBool(FNoStale.Checked);
  u.SystemText := FSys.Lines.Text;
  u.SystemLangEn := FSysLangEn;
  if FSysHasOther then
    u.SystemTextOther := FSysOther;

  if FHub.Apply(u, err) then
  begin
    ApplyUiPrefs;       // Hub 不管界面：主题与字体在这边单独落盘并生效
    FRes.ConfigChanged := True;
    FMsg.Font.Color := clOk;
    if err <> '' then
    begin
      FMsg.Font.Color := clWarn;
      FMsg.Caption := err;
    end
    else if (FHub.ActiveAgent <> nil) and FHub.ActiveAgent.Running then
      // 任务跑着的时候，这些值是排队进去的：窗口 / 提示词下一步就换，
      // 步数、时长这些上限是轮次开头算好的，得等下一轮。说明白，别让人以为没生效
      FMsg.Caption := Tr('已保存；任务仍在跑，窗口和提示词下一步生效，上限下一轮生效',
        'Saved. The turn is still running: window and prompt apply at the next step, limits at the next turn')
    else
      FMsg.Caption := Tr('已保存并生效', 'Saved and applied');
    if FRes.LangChanged then
      // 本窗口的字是构建时取的，这一句之后不再重建；说清楚免得以为换了个寂寞
      FMsg.Caption := FMsg.Caption + Tr(
        '；界面语言已切换，主界面立即生效，本窗口下次打开时更新',
        '; interface language switched — the main window updates now, this dialog on next open');
    LoadSettings;
    RefreshSkills;
    RefreshMemory;
    RefreshMCP;
    LoadTools;
  end
  else
  begin
    FMsg.Font.Color := clErr;
    FMsg.Caption := Tr('保存失败：', 'Save failed: ') + err;
  end;
end;

procedure THubDialog.OnClose(Sender: TObject);
begin
  ModalResult := mrOk;
end;

procedure THubDialog.OnBrowseDir(Sender: TObject);
begin
  // 侧栏的目录页有完整的浏览逻辑；这里给个简单的系统对话框就够了
  with TSelectDirectoryDialog.Create(Self) do
    try
      if TrimU(FWorkDir.Text) <> '' then
        InitialDir := TrimU(FWorkDir.Text);
      if Execute then
        FWorkDir.Text := FileName;
    finally
      Free;
    end;
end;

procedure THubDialog.RefreshDeps;
var
  py, nd, bs: TDepInfo;
  t, htip: string;

  { 不在 PATH 里的加个星号。

    为什么不直接把来源写全：这一行右边 380px 就到「重新检测」按钮了，
    「Python 3.13.9〔注册表 PATH〕｜Node.js v20.12.0〔注册表 PATH〕」这种
    长度会被按钮压住。星号 + 悬停提示既省地方又不丢信息。 }
  function Mark(const d: TDepInfo): string;
  begin
    if d.Found and (d.Source <> 'PATH') then
      Result := '*'
    else
      Result := '';
  end;

  function Describe(const d: TDepInfo): string;
  begin
    if not d.Found then
      Result := d.Title + Tr('：未找到', ': not found')
    else
      Result := d.Title + '：' + d.Exe + Tr('（来源：', ' (source: ') + d.Source + '）';
  end;

begin
  if FDepsInfo = nil then
    Exit;
  FDepScanned := True;
  py := DetectDep('python');
  nd := DetectDep('node');
  bs := DetectDep('bash');

  if py.Found then
    t := 'Python ' + ReplaceStr(py.Version, 'Python ', '') + Mark(py)
  else
    t := Tr('Python 未安装', 'Python not installed');
  t := t + '　｜　';
  if nd.Found then
    t := t + 'Node.js ' + nd.Version + Mark(nd)
  else
    t := t + Tr('Node.js 未安装', 'Node.js not installed');
  t := t + '　｜　bash ';
  if bs.Found then
    t := t + Tr('已装', 'ok') + Mark(bs)
  else
    t := t + Tr('未安装', 'not installed');
  FDepsInfo.Caption := t;

  htip := Describe(py) + #13#10 + Describe(nd) + #13#10 + Describe(bs);
  if (py.Found and (py.Source <> 'PATH')) or (nd.Found and (nd.Source <> 'PATH')) or
     (bs.Found and (bs.Source <> 'PATH')) then
    htip := htip + #13#10#13#10 +
      Tr('* 不是从系统 PATH 找到的。在 shell 里直接敲 python / node 可能提示「不是内部或外部命令」，', '* Not found on the system PATH. Typing python / node in a shell may fail; ') +
      Tr('建议按上面的完整路径调用，或把所在目录加进 PATH。', 'use the full paths above, or add their folders to PATH.');
  FDepsInfo.Hint := htip;
  FDepsInfo.ShowHint := True;

  if py.Found and nd.Found and bs.Found then
    FDepsInfo.Font.Color := clDim
  else
    FDepsInfo.Font.Color := clWarn;
end;

procedure THubDialog.OnDepsScan(Sender: TObject);
begin
  FDepsInfo.Caption := Tr('检测中…', 'Checking...');
  FDepsInfo.Font.Color := clDim;
  FDepsInfo.Update;
  RefreshDeps;
  if FCheckPy.Checked or FCheckNode.Checked or FCheckBash.Checked then
    FMsg.Caption := Tr('已重新检测运行环境', 'Runtime rechecked')
  else
    FMsg.Caption := Tr('已检测（三项「启动时检查」都没开，启动时不会自动装）', 'Checked (all startup checks are off, so nothing is auto-installed)');
end;

procedure THubDialog.OnSkReload(Sender: TObject);
begin
  FHub.Skills.Reload;
  RefreshSkills;
  FSkMsg.Caption := Tr('已重新扫描', 'Rescanned');
end;

{ 浏览器路径：只写配置 + 交给 wxbrowser（下次启动浏览器时按它找；
  文件不存在会自动退回探测，不会卡死） }
procedure THubDialog.ApplyBrowserPath;
begin
  if (FHub = nil) or (FBrowserEdit = nil) then
    Exit;
  FHub.SetBrowserExe(TrimU(FBrowserEdit.Text));
  FBrowserEdit.Text := FHub.Cfg.BrowserExe;
end;

procedure THubDialog.OnBrowserPathDone(Sender: TObject);
begin
  ApplyBrowserPath;
end;

procedure THubDialog.OnAutoBrowser(Sender: TObject);
begin
  if FBrowserEdit <> nil then
    FBrowserEdit.Text := '';
  ApplyBrowserPath;
end;

procedure THubDialog.OnPickBrowser(Sender: TObject);
var
  d: TOpenDialog;
begin
  d := TOpenDialog.Create(nil);
  try
    d.Title := Tr('选择浏览器（chrome.exe / msedge.exe）', 'Pick a browser exe');
    d.Filter := Tr('浏览器|chrome.exe;msedge.exe;chromium.exe|所有程序 (*.exe)|*.exe',
      'Browser|chrome.exe;msedge.exe;chromium.exe|Programs (*.exe)|*.exe');
    if d.Execute then
    begin
      FBrowserEdit.Text := d.FileName;
      ApplyBrowserPath;
    end;
  finally
    d.Free;
  end;
end;

procedure THubDialog.OnSkToggle(Sender: TObject);
var
  ls: TSkillEntryArr;
begin
  if Sender = FSkAll then
    FHub.Skills.SetEnabled(FSkAll.Checked)
  else if Sender = FMemAll then
    FHub.Mem.SetEnabled(FMemAll.Checked)
  else if Sender = FMcpAll then
    FHub.MCP.SetEnabled(FMcpAll.Checked)
  else
  begin
    // 「启用/禁用所选」按钮
    ls := FHub.Skills.List;
    if (FSkList.ItemIndex >= 0) and (FSkList.ItemIndex <= High(ls)) then
    begin
      FHub.Skills.Toggle(ls[FSkList.ItemIndex].Name, not ls[FSkList.ItemIndex].Enabled);
      RefreshSkills;
    end;
  end;
  FRes.ConfigChanged := True;
end;

procedure THubDialog.OnSkSel(Sender: TObject);
var
  err, body: string;
  ls: TSkillEntryArr;
begin
  ls := FHub.Skills.List;
  if (FSkList.ItemIndex < 0) or (FSkList.ItemIndex > High(ls)) then
    Exit;
  body := FHub.Skills.Activate(ls[FSkList.ItemIndex].Name, err);
  if err <> '' then
    FSkPreview.Lines.Text := Tr('打开失败：', 'Open failed: ') + err
  else
    FSkPreview.Lines.Text := body;
end;

{ 装完之后的回执：装了几个 / 跳过哪些同名 / 为什么一个都没装成。
  装在按钮右边那行小字里，不弹窗（装成功没必要打断，「打开技能目录」还能自己去看）。 }
procedure THubDialog.ShowSkillInstallResult(const inst, conf: TStrArr; const err: string);
var
  s: string;
begin
  if FSkNote = nil then
    Exit;
  if Length(inst) > 0 then
  begin
    s := Format(Tr('已安装 %d 个：', 'Installed %d: '), [Length(inst)]) + JoinStr(inst, ', ');
    if Length(conf) > 0 then
      s := s + Tr('（同名已跳过：', ' (skipped: ') + JoinStr(conf, ', ') + '）';
    FSkNote.Font.Color := clOk;
    FSkNote.Caption := s;
    // 列表和「N 个技能」都跟着重取一遍，否则装完还得手动点「重新扫描」
    RefreshSkills;
    Exit;
  end;
  FSkNote.Font.Color := clErr;
  if (Length(inst) = 0) and (Length(conf) > 0) then
  begin
    // 用户点了「跳过」：这不算失败，只是没装，用警告色而不是错误色
    FSkNote.Font.Color := clWarn;
    FSkNote.Caption := Tr('同名已跳过：', 'Skipped (already installed): ') + JoinStr(conf, ', ');
    Exit;
  end;
  if err <> '' then
    FSkNote.Caption := Tr('没有安装：', 'Nothing installed: ') + err
  else
    FSkNote.Caption := Tr('没有安装（已取消）', 'Nothing installed (cancelled)');
end;

{ 从目录安装：选一个含 skill.md 的目录，也可以选装着好几个技能的上一级目录。
   同名默认不装，问一句再决定要不要覆盖 —— 覆盖会整棵删掉旧目录。 }
procedure THubDialog.OnSkInstallDir(Sender: TObject);
var
  src, err: string;
  inst, conf: TStrArr;
  d: TSelectDirectoryDialog;
begin
  d := TSelectDirectoryDialog.Create(Self);
  try
    d.Title := Tr('选择技能目录（里面要有 skill.md）', 'Pick a skill folder (must contain skill.md)');
    if DirExistsU(FSkFrom) then
      d.InitialDir := FSkFrom
    else if DirExistsU(FHub.Skills.SkillsDir) then
      // 默认开在技能目录的上一级：多数人的技能包就放在那儿
      d.InitialDir := ExtractFileDir(ExcludeTrailingPathDelimiter(FHub.Skills.SkillsDir));
    if not d.Execute then
      Exit;
    src := d.FileName;
  finally
    d.Free;
  end;
  FSkFrom := src;

  inst := nil;
  conf := nil;
  err := '';
  FHub.Skills.InstallFromDir(src, False, inst, conf, err);
  if Length(conf) > 0 then
    if AskConfirm(Format(Tr('技能目录里已经有同名的：%s', 'These skills already exist: %s'),
        [JoinStr(conf, ', ')]),
        Tr('覆盖会先删掉旧目录，再把这次选的装进去。同名的那几个都会被替换。',
          'Overwriting deletes the old folders first, then installs these.'),
        Tr('覆盖', 'Overwrite'), Tr('跳过', 'Skip')) then
      FHub.Skills.InstallFromDir(src, True, inst, conf, err);
  ShowSkillInstallResult(inst, conf, err);
end;

{ 从 ZIP 安装：解压到临时目录后再走「从目录安装」那套识别逻辑，
   所以单技能包（foo/skill.md）和整包（skills/foo/skill.md）都能装。 }
{ 技能市场：独立窗口（wxmarketui），装完由它自己调 store 落盘，
  关掉后这里重扫一遍列表与计数，省得用户再点「重新扫描」 }
procedure THubDialog.OnSkMarket(Sender: TObject);
begin
  if FHub = nil then
    Exit;
  ShowMarketDialog(FHub.Skills, False);
  RefreshSkills;
end;

procedure THubDialog.OnSkInstallZip(Sender: TObject);
var
  src, err: string;
  inst, conf: TStrArr;
  d: TOpenDialog;
begin
  d := TOpenDialog.Create(Self);
  try
    d.Title := Tr('选择技能压缩包', 'Pick a skill ZIP');
    d.Filter := Tr('ZIP 压缩包', 'ZIP archive') + ' (*.zip)|*.zip|' +
      Tr('所有文件', 'All files') + '|*.*';
    if DirExistsU(FSkFrom) then
      d.InitialDir := FSkFrom;
    if not d.Execute then
      Exit;
    src := d.FileName;
  finally
    d.Free;
  end;
  FSkFrom := ExtractFileDir(src);

  inst := nil;
  conf := nil;
  err := '';
  FHub.Skills.InstallFromZip(src, False, inst, conf, err);
  if Length(conf) > 0 then
    if AskConfirm(Format(Tr('技能目录里已经有同名的：%s', 'These skills already exist: %s'),
        [JoinStr(conf, ', ')]),
        Tr('覆盖会先删掉旧目录，再把这次选的装进去。同名的那几个都会被替换。',
          'Overwriting deletes the old folders first, then installs these.'),
        Tr('覆盖', 'Overwrite'), Tr('跳过', 'Skip')) then
      FHub.Skills.InstallFromZip(src, True, inst, conf, err);
  ShowSkillInstallResult(inst, conf, err);
end;

{ 打开技能目录：先确保目录存在（用户可能把它删了），再交给资源管理器。 }
procedure THubDialog.OnSkOpenDir(Sender: TObject);
var
  d: string;
begin
  d := FHub.Skills.SkillsDir;
  if d = '' then
  begin
    FSkNote.Font.Color := clErr;
    FSkNote.Caption := Tr('技能目录未配置', 'No skills folder configured');
    Exit;
  end;
  if not DirExistsU(d) then
    EnsureDir(d);
  if OpenFolderWin(d) then
  begin
    FSkNote.Font.Color := clDim;
    FSkNote.Caption := Tr('已在资源管理器中打开', 'Opened in Explorer');
  end
  else
  begin
    FSkNote.Font.Color := clErr;
    FSkNote.Caption := Tr('打不开：', 'Cannot open: ') + d;
  end;
end;

procedure THubDialog.OnMemAdd(Sender: TObject);
var
  err: string;
begin
  if TrimU(FMemInput.Text) = '' then
    Exit;
  if FHub.Mem.Add(FMemInput.Lines.Text, err) <> '' then
  begin
    FMemInput.Lines.Clear;
    FMemMsg.Caption := Tr('已保存', 'Saved');
    FRes.ConfigChanged := True;
    RefreshMemory;
  end
  else
    FMemMsg.Caption := Tr('保存失败：', 'Save failed: ') + err;
end;

procedure THubDialog.OnMemDel(Sender: TObject);
var
  err: string;
begin
  if FMemList.ItemIndex < 0 then
    Exit;
  FHub.Mem.DeleteEntry([FMemList.ItemIndex], err);
  FMemMsg.Caption := err;
  FRes.ConfigChanged := True;
  RefreshMemory;
end;

procedure THubDialog.OnMemoAdd(Sender: TObject);
var
  err: string;
  m: TMemoStore;
begin
  m := FHub.ActiveMemo;
  if m = nil then
  begin
    FMemoMsg.Caption := Tr('本会话还没有摘要目录', 'No notes folder for this conversation yet');
    Exit;
  end;
  if TrimU(FMemoInput.Text) = '' then
    Exit;
  if m.Add(FMemoInput.Lines.Text, 'note', err) <> '' then
  begin
    FMemoInput.Lines.Clear;
    FMemoMsg.Caption := Tr('已记下', 'Note added');
    RefreshMemory;
  end
  else
    FMemoMsg.Caption := Tr('记录失败：', 'Add note failed: ') + err;
end;

procedure THubDialog.OnMemoDel(Sender: TObject);
var
  err, msg: string;
  m: TMemoStore;
begin
  m := FHub.ActiveMemo;
  if m = nil then
  begin
    FMemoMsg.Caption := Tr('本会话还没有摘要目录', 'No notes folder for this conversation yet');
    Exit;
  end;
  if FMemoList.ItemIndex < 0 then
  begin
    FMemoMsg.Caption := Tr('先在列表里选一条', 'Select an entry first');
    Exit;
  end;
  msg := m.Delete([FMemoList.ItemIndex], err);
  if err <> '' then
    FMemoMsg.Caption := Tr('删除失败：', 'Delete failed: ') + err
  else
    FMemoMsg.Caption := msg;
  RefreshMemory;
end;

procedure THubDialog.OnMCPRefresh(Sender: TObject);
begin
  RefreshMCP;
  FMcpMsg.Caption := Tr('已刷新', 'Refreshed');
end;

procedure THubDialog.OnMCPStart(Sender: TObject);
begin
  FMcpMsg.Caption := Tr('正在后台启动…', 'Starting in background...');
  FApp.StartMCPAsync;
end;

procedure THubDialog.OnDirUp(Sender: TObject);
var
  p: string;
begin
  p := TrimU(FDirPath.Text);
  p := ExtractFileDir(p);
  if p <> '' then
    RefreshDir(p);
end;

{ 系统目录选择框：选完直接切到该目录（等价于「用这个目录」，
   省掉「先浏览再点应用」两步；想撤销就点「跟随默认」） }
procedure THubDialog.OnDirPick(Sender: TObject);
var
  p, err: string;
  inf: TSessionInfo;
begin
  p := TrimU(FDirPath.Text);
  if not DirectoryExists(p) then
    p := FHub.ActiveWorkDir;
  if not DirectoryExists(p) then
    p := GetCurrentDir;
  if not SelectDirectory(Tr('选择本会话的工作目录', 'Choose the folder for this conversation'), p, p) then
    Exit;
  if not DirectoryExists(p) then
  begin
    FDirMsg.Font.Color := clErr;
    FDirMsg.Caption := Tr('这个目录不存在：', 'Folder does not exist: ') + p;
    Exit;
  end;
  if FHub.SetSessionWorkDir(FHub.ActiveID, p, inf, err) then
  begin
    FRes.DirChanged := True;
    FRes.ConfigChanged := True;
    RefreshDir(inf.WorkDir);
    RefreshMemory;
    FDirMsg.Font.Color := clOk;
    FDirMsg.Caption := Tr('已切换', 'Switched');
  end
  else
  begin
    FDirMsg.Font.Color := clErr;
    FDirMsg.Caption := Tr('切换失败：', 'Switch failed: ') + err;
  end;
end;

procedure THubDialog.OnDirDblClick(Sender: TObject);
var
  s, p: string;
begin
  if FDirList.ItemIndex < 0 then
    Exit;
  s := TrimU(FDirList.Items[FDirList.ItemIndex]);
  if s = '..' then
  begin
    OnDirUp(nil);
    Exit;
  end;
  if (Length(s) = 2) and (s[2] = ':') then
    p := s + '\'
  else
    p := PathJoin(TrimU(FDirPath.Text), s);
  RefreshDir(p);
end;

procedure THubDialog.OnDirApply(Sender: TObject);
var
  inf: TSessionInfo;
  err: string;
begin
  if FHub.SetSessionWorkDir(FHub.ActiveID, TrimU(FDirPath.Text), inf, err) then
  begin
    FDirMsg.Font.Color := clOk;
    FDirMsg.Caption := Tr('已切换', 'Switched');
    FRes.DirChanged := True;
    FRes.ConfigChanged := True;
    RefreshDir(inf.WorkDir);
    RefreshMemory;
  end
  else
  begin
    FDirMsg.Font.Color := clErr;
    FDirMsg.Caption := Tr('切换失败：', 'Switch failed: ') + err;
  end;
end;

procedure THubDialog.OnDirDefault(Sender: TObject);
var
  inf: TSessionInfo;
  err: string;
begin
  { 「跟随默认」= 本会话取消单独指定，重新跟着全局默认目录走。
    路径传空串就是「跟随默认」的意思（THub.SetSessionWorkDir 里的约定）。
    改全局默认值是设置页「默认工作目录」那一栏的事，不是这个按钮 —— 
    以前这里错调了 SetDefaultWorkDir，点一下会把全局默认改掉、
    顺带把别的跟随默认的会话一起搬走，跟按钮名对不上。 }
  if FHub.SetSessionWorkDir(FHub.ActiveID, '', inf, err) then
  begin
    FDirMsg.Font.Color := clOk;
    FDirMsg.Caption := Tr('已跟随默认', 'Following the default');
    FRes.DirChanged := True;
    FRes.ConfigChanged := True;
    RefreshDir(inf.WorkDir);
    RefreshMemory;
  end
  else
  begin
    FDirMsg.Font.Color := clErr;
    FDirMsg.Caption := Tr('设置失败：', 'Setting failed: ') + err;
  end;
end;

{ =========================================================
   入口
   ========================================================= }

function ShowHubDialog(hub: THub; app: TWxApp; page: TDlgPage): TDlgResult;
var
  d: THubDialog;
begin
  d := THubDialog.CreateDlg(hub, app, page);
  try
    d.ShowModal;
    Result := d.Res;
  finally
    d.Free;
  end;
end;

{ =========================================================
   工具审批确认框
   ========================================================= }

function FormatArgs(const argsJSON: string): string;
var
  d: TJSONData;
  o: TJSONObject;
  i: Integer;
  v, k: string;
begin
  Result := TrimU(argsJSON);
  if (Result = '') or (Result = '{}') then
  begin
    Result := Tr('（没有参数）', '(no arguments)');
    Exit;
  end;
  d := JSONTryParse(argsJSON);
  if d = nil then
    Exit;
  try
    if d.JSONType <> jtObject then
    begin
      Result := Copy(d.AsJSON, 1, 1200);
      Exit;
    end;
    o := TJSONObject(d);
    Result := '';
    for i := 0 to o.Count - 1 do
    begin
      k := o.Names[i];
      if o.Items[i].JSONType in [jtObject, jtArray] then
        v := o.Items[i].AsJSON
      else
        v := o.Items[i].AsString;
      // 写文件的内容可能几千字，只留开头给人看
      if UTF8Len(v) > 600 then
        v := UTF8Cut(v, 600) + Tr(' …（共 ', ' ... (') + IntToStr(UTF8Len(v)) + Tr(' 字节）', ' bytes)');
      if Result <> '' then
        Result := Result + #10;
      Result := Result + k + Tr('：', ': ') + v;
    end;
    if Result = '' then
      Result := Tr('（没有参数）', '(no arguments)');
  finally
    d.Free;
  end;
end;

type
  TApproveForm = class(TForm)
  private
    FDecision: TApproveDecision;
    procedure OnAllow(Sender: TObject);
    procedure OnAllowAll(Sender: TObject);
    procedure OnDeny(Sender: TObject);
    procedure OnKey(Sender: TObject; var Key: Word; Shift: TShiftState);
  public
    constructor CreateDlg(const toolName, argsJSON: string);
    property Decision: TApproveDecision read FDecision;
  end;

constructor TApproveForm.CreateDlg(const toolName, argsJSON: string);
var
  m: TMemo;
  b: TWxButton;
  txt: string;
  i, p, rows, perLine, mh, hintY, btnY: Integer;
begin
  inherited CreateNew(nil);
  FDecision := adDeny;
  Caption := Tr('需要确认 — ', 'Confirm — ') + versionText;
  BorderStyle := bsDialog;
  Position := poScreenCenter;
  ClientWidth := 560;
  ClientHeight := 344;
  StyleForm(Self);
  KeyPreview := True;
  OnKeyDown := @OnKey;

  NewLabel(Self, Tr('助手想执行一个会改动系统的工具，确认后才动手：',
    'The assistant wants to run a tool that changes something. It waits for your OK:'), 20, 16, clDim);
  with NewLabel(Self, toolName, 20, 42, clAccent) do
  begin
    Font.Name := 'Consolas';
    Font.Size := 12;
    Font.Style := [fsBold];
  end;
  NewLabel(Self, Tr('参数', 'Arguments'), 20, 76, clDim);

  txt := FormatArgs(argsJSON);
  // 参数区高度跟着内容走：一条短命令就占三行，长参数最多 158（超出在框内滚），
  // 免得永远挂着一个半空的大白框。
  perLine := 46;                       // 520px 宽、10pt 等宽字，粗算一行装得下多少字符
  rows := 0;
  p := 1;
  while p <= Length(txt) + 1 do
  begin
    i := p;
    while (i <= Length(txt)) and (txt[i] <> #10) do
      Inc(i);
    if i - p <= 0 then
      Inc(rows)                        // 空行也算一行
    else
      Inc(rows, ((i - p) + perLine - 1) div perLine);
    p := i + 1;
  end;
  if rows < 1 then
    rows := 1;
  mh := rows * 17 + 10;
  if mh < 44 then
    mh := 44;
  if mh > 158 then
    mh := 158;

  m := TMemo.Create(Self);
  m.Parent := Self;
  m.SetBounds(20, 98, 520, mh);
  m.ReadOnly := True;
  // 只有真被 158 封顶（内容装不下）才挂滚动条，短命令挂一根灰条很碍眼
  if rows * 17 + 10 > 158 then
    m.ScrollBars := ssAutoVertical
  else
    m.ScrollBars := ssNone;
  m.WordWrap := True;
  StyleInput(m);
  m.Lines.Text := txt;

  hintY := 98 + mh + 8;
  btnY := hintY + 32;
  ClientHeight := btnY + 30 + 18;

  NewLabel(Self, Tr('只读工具（读文件、列目录、查记忆）不会询问。整个关掉：设置 → 取消「启用工具审批」。',
    'Read-only tools (read file, list folder, search memory) never ask. To turn this off: Settings → uncheck tool approval.'),
    20, hintY, clDim);

  NewButton(Self, Tr('拒绝', 'Deny'), 118, btnY, 110, 30, @OnDeny);
  NewButton(Self, Tr('本会话一律允许', 'Always allow'), 238, btnY, 150, 30, @OnAllowAll);
  b := NewButton(Self, Tr('允许一次', 'Allow once'), 398, btnY, 144, 30, @OnAllow);
  b.Accent := True;
  ActiveControl := b;
end;

procedure TApproveForm.OnAllow(Sender: TObject);
begin
  FDecision := adAllow;
  ModalResult := mrOk;
end;

procedure TApproveForm.OnAllowAll(Sender: TObject);
begin
  FDecision := adAllowAll;
  ModalResult := mrOk;
end;

procedure TApproveForm.OnDeny(Sender: TObject);
begin
  FDecision := adDeny;
  ModalResult := mrCancel;
end;

procedure TApproveForm.OnKey(Sender: TObject; var Key: Word; Shift: TShiftState);
begin
  if Key = VK_ESCAPE then
  begin
    FDecision := adDeny;
    ModalResult := mrCancel;
  end;
end;

type
  { 把「弹框」包成对象方法：TThread.Synchronize 只收 method，不收普通过程 }
  TApproveRequest = class
  public
    ToolName: string;
    Args: string;
    Decision: TApproveDecision;
    procedure Run;
  end;

procedure TApproveRequest.Run;
var
  f: TApproveForm;
begin
  f := TApproveForm.CreateDlg(ToolName, Args);
  try
    f.ShowModal;
    Decision := f.Decision;
  finally
    f.Free;
  end;
end;

function AskToolApproval(const toolName, argsJSON: string): TApproveDecision;
var
  req: TApproveRequest;
begin
  req := TApproveRequest.Create;
  try
    req.ToolName := toolName;
    req.Args := argsJSON;
    req.Decision := adAllow;
    if GetCurrentThreadId = MainThreadID then
      req.Run
    else
      // 工作线程里调过来的：切到主线程弹框，等用户点完再回去执行工具
      TThread.Synchronize(nil, @req.Run);
    Result := req.Decision;
  finally
    req.Free;
  end;
end;

{ =========================================================
   启动自检：缺运行环境，先问一句再动手
   ========================================================= }

{ 只有一个问题：这次要不要让模型去装。真正执行的是模型（走 shell 工具、装完
  当场 --version 验证），所以这里不再保留以前那个「现在安装」按钮 —— 那套是
  程序自己拉 winget，装没装成、版本多少还得回设置页点「重新检测」，绕一圈。

  「已经装好的不会升级或重装」这句必须写在框里：检测只判断「能不能找到可执行
  文件」，找到就根本不进这个分支，但用户看到「Python」三个字第一反应是怕被
  顺手升个版本，先说清楚比事后解释便宜。 }
{ LCL 的 TLabel.AutoSize 不认识换行：三行字也只报一行的高度和第一行的宽度
  （实测 9pt 下 h=17、w=65），照它摆就会把后两行裁掉。多行正文一律自己量：
  先按字体取一行的高度，再乘行数；宽度由调用方给定。 }
function TextBlockHeight(f: TFont; const s: string): Integer;
var
  bm: Graphics.TBitmap;
  n, i: Integer;
begin
  n := 1;
  for i := 1 to Length(s) do
    if s[i] = #10 then
      Inc(n);
  bm := Graphics.TBitmap.Create;
  try
    bm.Canvas.Font.Assign(f);
    Result := bm.Canvas.TextHeight('国Ag') * n;
  finally
    bm.Free;
  end;
end;

type
  TDepsForm = class(TForm)
  private
    FChoice: TDepsChoice;
    procedure OnInstall(Sender: TObject);
    procedure OnLater(Sender: TObject);
    procedure OnNever(Sender: TObject);
    procedure OnKey(Sender: TObject; var Key: Word; Shift: TShiftState);
  public
    constructor CreateDlg(const missing: TStrArr);
    property Choice: TDepsChoice read FChoice;
  end;

constructor TDepsForm.CreateDlg(const missing: TStrArr);
var
  names, sep, head, body, note: string;
  i, bodyH, noteY, btnY: Integer;
  lb: TLabel;
  b: TWxButton;
begin
  inherited CreateNew(nil);
  FChoice := dcLater;
  Caption := Tr('运行环境 — ', 'Runtimes — ') + versionText;
  BorderStyle := bsDialog;
  Position := poScreenCenter;
  ClientWidth := 560;
  StyleForm(Self);
  KeyPreview := True;
  OnKeyDown := @OnKey;

  if gLangEn then
    sep := ', '
  else
    sep := '、';
  names := '';
  for i := 0 to High(missing) do
  begin
    if names <> '' then
      names := names + sep;
    names := names + DepTitle(missing[i]);
  end;

  head := Tr('检测到本机缺少运行环境：', 'Missing runtimes: ') + names;

  { 正文按句断好再交给标签：AutoSize 只管宽高、不会替我们折行，
    自己断行比按字数估行数可靠 —— 估少了就是把最后一行裁掉。 }
  body := Tr(
    '可以让模型自己装：确认后这段话直接发进当前对话，' + LineEnding +
    '模型用 shell 工具装好，再跑一次 --version 把版本号报回来。' + LineEnding +
    '已经装好的不会升级、不会重装。',
    'The model can install it for you: confirm and this' + LineEnding +
    'instruction goes into the conversation; it installs' + LineEnding +
    'with its shell tool and reports the version back.' + LineEnding +
    'Existing installs are never upgraded or reinstalled.');

  note := Tr('「以后不再提示」会关掉设置页的三个「启动时检查」。',
    '"Never ask" turns off the three startup checks on the Settings page.');

  NewLabel(Self, head, 20, 16, clAccent);

  bodyH := TextBlockHeight(Font, body) + 4;
  lb := NewLabel(Self, body, 20, 48, clText);
  lb.AutoSize := False;
  lb.SetBounds(20, 48, 520, bodyH);
  noteY := 48 + bodyH + 12;
  NewLabel(Self, note, 20, noteY, clDim);

  btnY := noteY + 30;
  ClientHeight := btnY + 30 + 16;

  NewButton(Self, Tr('稍后', 'Later'), 118, btnY, 90, 30, @OnLater);
  NewButton(Self, Tr('以后不再提示', 'Never ask'), 216, btnY, 124, 30, @OnNever);
  b := NewButton(Self, Tr('让模型安装', 'Let the model install'), 348, btnY, 172, 30, @OnInstall);
  b.Accent := True;
  ActiveControl := b;
end;

procedure TDepsForm.OnInstall(Sender: TObject);
begin
  FChoice := dcInstall;
  ModalResult := mrOk;
end;

procedure TDepsForm.OnLater(Sender: TObject);
begin
  FChoice := dcLater;
  ModalResult := mrCancel;
end;

procedure TDepsForm.OnNever(Sender: TObject);
begin
  FChoice := dcNeverAsk;
  ModalResult := mrOk;
end;

procedure TDepsForm.OnKey(Sender: TObject; var Key: Word; Shift: TShiftState);
begin
  if Key = VK_ESCAPE then
  begin
    FChoice := dcLater;
    ModalResult := mrCancel;
  end;
end;

function AskMissingDeps(const missing: TStrArr): TDepsChoice;
var
  f: TDepsForm;
begin
  Result := dcLater;
  if Length(missing) = 0 then
    Exit;
  f := TDepsForm.CreateDlg(missing);
  try
    f.ShowModal;
    Result := f.Choice;
  finally
    f.Free;
  end;
end;

{ =========================================================
   通用的是/否确认小窗
   ========================================================= }

type
  TConfirmForm = class(TForm)
  private
    FYes: Boolean;
    procedure OnYes(Sender: TObject);
    procedure OnNo(Sender: TObject);
    procedure OnKey(Sender: TObject; var Key: Word; Shift: TShiftState);
  public
    constructor CreateDlg(const head, body, yesCap, noCap: string);
    property Yes: Boolean read FYes;
  end;

constructor TConfirmForm.CreateDlg(const head, body, yesCap, noCap: string);
const
  pad = 20;
  w = 470;
  btnH = 30;
  btnW = 112;
var
  bodyH, btnY: Integer;
  lb: TLabel;
  b: TWxButton;
begin
  inherited CreateNew(nil);
  FYes := False;
  Caption := Tr('请确认', 'Please confirm');
  BorderStyle := bsDialog;
  Position := poScreenCenter;
  ClientWidth := w;
  StyleForm(Self);
  KeyPreview := True;
  OnKeyDown := @OnKey;

  lb := NewLabel(Self, head, pad, 16, clText);
  lb.AutoSize := False;
  lb.SetBounds(pad, 16, w - pad * 2, 18);

  // 正文可能是两行，LCL 的 AutoSize 不认换行，高度自己量（见 TextBlockHeight）
  bodyH := TextBlockHeight(Font, body) + 4;
  lb := NewLabel(Self, body, pad, 42, clDim);
  lb.AutoSize := False;
  lb.SetBounds(pad, 42, w - pad * 2, bodyH);

  btnY := 42 + bodyH + 16;
  ClientHeight := btnY + btnH + 16;

  // 右边是「确认」，跟 Windows 惯例一致：回车 = 确认、ESC = 取消
  b := NewButton(Self, noCap, w - pad - btnW, btnY, btnW, btnH, @OnNo);
  b := NewButton(Self, yesCap, w - pad - btnW * 2 - 8, btnY, btnW, btnH, @OnYes);
  b.Accent := True;
  ActiveControl := b;
end;

procedure TConfirmForm.OnYes(Sender: TObject);
begin
  FYes := True;
  ModalResult := mrYes;
end;

procedure TConfirmForm.OnNo(Sender: TObject);
begin
  FYes := False;
  ModalResult := mrNo;
end;

procedure TConfirmForm.OnKey(Sender: TObject; var Key: Word; Shift: TShiftState);
begin
  if Key = VK_ESCAPE then
  begin
    FYes := False;
    ModalResult := mrNo;
  end
  else if Key = VK_RETURN then
  begin
    FYes := True;
    ModalResult := mrYes;
  end;
end;

function AskConfirm(const head, body, yesCap, noCap: string): Boolean;
var
  f: TConfirmForm;
begin
  f := TConfirmForm.CreateDlg(head, body, yesCap, noCap);
  try
    f.ShowModal;
    Result := f.Yes;
  finally
    f.Free;
  end;
end;

{ =========================================================
   单行输入小窗（会话重命名）
   ========================================================= }

type
  TPromptForm = class(TForm)
  private
    FEdit: TEdit;
    FValue: string;
    FOK: Boolean;
    procedure OnOK(Sender: TObject);
    procedure OnCancel(Sender: TObject);
    procedure OnKey(Sender: TObject; var Key: Word; Shift: TShiftState);
  public
    constructor CreateDlg(const head, body, init, okCap: string);
    property Value: string read FValue;
    property OK: Boolean read FOK;
  end;

constructor TPromptForm.CreateDlg(const head, body, init, okCap: string);
const
  pad = 20;
  w = 470;
  btnH = 30;
  btnW = 112;
var
  bodyH, editY, btnY: Integer;
  lb: TLabel;
  b: TWxButton;
begin
  inherited CreateNew(nil);
  FOK := False;
  FValue := init;
  Caption := Tr('重命名对话', 'Rename conversation');
  BorderStyle := bsDialog;
  Position := poScreenCenter;
  ClientWidth := w;
  StyleForm(Self);
  KeyPreview := True;
  OnKeyDown := @OnKey;

  lb := NewLabel(Self, head, pad, 16, clText);
  lb.AutoSize := False;
  lb.SetBounds(pad, 16, w - pad * 2, 18);

  editY := 42;
  if body <> '' then
  begin
    // 说明可能换行，高度自己量（LCL 的 AutoSize 不认换行）
    bodyH := TextBlockHeight(Font, body) + 4;
    lb := NewLabel(Self, body, pad, 42, clDim);
    lb.AutoSize := False;
    lb.SetBounds(pad, 42, w - pad * 2, bodyH);
    editY := 42 + bodyH + 10;
  end;

  FEdit := NewEdit(Self, pad, editY, w - pad * 2, init);
  FEdit.SetBounds(pad, editY, w - pad * 2, 26);
  FEdit.MaxLength := 180;      // 与 THub.RenameSession 的截断长度对齐

  btnY := editY + 26 + 18;
  ClientHeight := btnY + btnH + 16;

  b := NewButton(Self, Tr('取消', 'Cancel'), w - pad - btnW, btnY, btnW, btnH, @OnCancel);
  b := NewButton(Self, okCap, w - pad - btnW * 2 - 8, btnY, btnW, btnH, @OnOK);
  b.Accent := True;
  ActiveControl := FEdit;
end;

procedure TPromptForm.OnOK(Sender: TObject);
begin
  FValue := FEdit.Text;
  FOK := True;
  ModalResult := mrOk;
end;

procedure TPromptForm.OnCancel(Sender: TObject);
begin
  FOK := False;
  ModalResult := mrCancel;
end;

procedure TPromptForm.OnKey(Sender: TObject; var Key: Word; Shift: TShiftState);
begin
  if Key = VK_ESCAPE then
  begin
    FOK := False;
    ModalResult := mrCancel;
  end
  else if Key = VK_RETURN then
  begin
    // 输入框里回车就是「确定」，别让它漏给主窗口去发消息
    Key := 0;
    OnOK(nil);
  end;
end;

function AskText(const head, body, init, okCap: string; out value: string): Boolean;
var
  f: TPromptForm;
begin
  value := init;
  f := TPromptForm.CreateDlg(head, body, init, okCap);
  try
    f.ShowModal;
    Result := f.OK;
    if Result then
      value := f.Value;
  finally
    f.Free;
  end;
end;

{ =========================================================
   启动自检发现缺运行环境：把说明直接发给模型，让它自己装
   ========================================================= }

{ 确认框点「让模型安装」之后，就把这段说明塞进输入框发出去。模型自己有 shell
  工具，装完能当场验证 —— 省掉了「点按钮 → 盯一个 cmd 窗口 → 回设置页点
  重新检测」这一串动作。

  文案里反复强调「只装缺的、不要升级」是刻意的：检测只看「能不能找到可执行文件」，
  找到就根本不进这个分支，本来不该出现「顺手把 3.11 升成 3.12」的事；但模型看到
  python 三个字很容易自作主张 update 一下，写清楚更省事。

  步骤号是累加出来的：有 winget 时是「winget → 官网兜底」两步，没有时只剩官网
  那一步 —— 否则会出现「第 2 步：用 winget 安装」下面列着一堆下载网址的鬼话。 }
function DepInstallPrompt(const missing: TStrArr; const env: TSystemEnv): string;
var
  names, steps, fallback, links, head, tail: string;
  i, n: Integer;
  hasWinget: Boolean;

  procedure AddLine(var s: string; const v: string);
  begin
    if s <> '' then
      s := s + LineEnding;
    s := s + v;
  end;

  procedure AddStep(const s: string);
  begin
    Inc(n);
    AddLine(steps, IntToStr(n) + '. ' + s);
  end;

begin
  hasWinget := WingetAvailable;

  // 缺哪几样、各自的安装命令 / 下载页，两种语言共用
  names := '';
  steps := '';
  fallback := '';
  links := '';
  for i := 0 to High(missing) do
  begin
    if names <> '' then
      names := names + '、';
    names := names + DepTitle(missing[i]);
    if hasWinget then
      AddLine(fallback, '  - ' + DepTitle(missing[i]) + ': ' + DepDownloadURL(missing[i]))
    else
      AddLine(links, '  - ' + DepTitle(missing[i]) + ': ' + DepDownloadURL(missing[i]));
  end;
  n := 0;

  if gLangEn then
  begin
    AddStep('Install only what is missing. If python / node / bash already answers ' +
      '--version, do NOT upgrade it, do NOT reinstall it, and do not touch its PATH entry.');
    if hasWinget then
    begin
      AddStep('Install with winget, one command at a time:');
      for i := 0 to High(missing) do
        AddLine(steps, '  - ' + DepTitle(missing[i]) + ': ' + DepInstallCommand(missing[i]));
      AddStep('If winget cannot install it, download from the vendor page and run the ' +
        'installer silently:' + LineEnding + fallback);
    end
    else
      AddStep('winget is not available on this machine; download from the vendor page ' +
        'and run the installer silently:' + LineEnding + links);
    AddLine(steps, '   Python: /quiet InstallAllUsers=0 PrependPath=1');
    AddLine(steps, '   Node.js: msiexec /i <msi> /qn');
    AddLine(steps, '   Git for Windows: /VERYSILENT /NORESTART');
    AddStep('Verify each one by full path, e.g. "<exe> --version", and paste the version ' +
      'line. PATH in this process is a snapshot taken at startup and will not refresh this ' +
      'turn, so call everything by absolute path (%LOCALAPPDATA%\Programs\Python\Python3xx' +
      '\python.exe, C:\Program Files\Git\bin\bash.exe, C:\Program Files\nodejs\node.exe).');
    AddStep('Do not retry a failing step more than twice. If it still fails, say exactly ' +
      'which step failed and what is missing (admin rights, network, winget source), and ' +
      'give the manual download link.');
    AddStep('Do not ask me to confirm and do not change any app setting. Finish with one ' +
      'short summary: what got installed, versions, what is still missing.');

    head := '[Startup self-check] These runtimes are missing on this machine: ' +
      names + '.';
    tail := 'Machine: ' + env.OSName + ' ' + env.Version + ' ' + env.Arch + '. The app ' +
      'only re-checks runtimes at startup, so remind me to restart it afterwards.';
    Result := head + LineEnding + LineEnding +
      'Please install them yourself now, then report back. Rules:' + LineEnding +
      steps + LineEnding + LineEnding + tail;
    Exit;
  end;

  AddStep('只装缺的那几样。python / node / bash 只要有一个能正常回 --version，就不要升级、' +
    '不要重装，也不要去动它的 PATH。');
  if hasWinget then
  begin
    AddStep('优先用 winget 静默安装，一条一条执行：');
    for i := 0 to High(missing) do
      AddLine(steps, '  - ' + DepTitle(missing[i]) + ': ' + DepInstallCommand(missing[i]));
    AddStep('winget 装不上（没有管理员权限、源被墙、包 id 找不到）时，去官网下载安装包，' +
      '按下面的参数静默安装：' + LineEnding + fallback);
  end
  else
    AddStep('本机没有检测到 winget（Win7/XP，或应用安装程序被移除），直接去官网下载' +
      '安装包，按下面的参数静默安装：' + LineEnding + links);
  AddLine(steps, '   Python 安装包参数：/quiet InstallAllUsers=0 PrependPath=1');
  AddLine(steps, '   Node.js 安装包：msiexec /i <msi> /qn');
  AddLine(steps, '   Git for Windows 安装包：/VERYSILENT /NORESTART');
  AddStep('装完逐个验证：用完整路径跑「<exe> --version」，把版本号原样贴出来。本进程的 ' +
    'PATH 是启动那一刻的快照，这一轮不会刷新，所以验证和后续调用一律走绝对路径' +
    '（%LOCALAPPDATA%\Programs\Python\Python3xx\python.exe、' +
    'C:\Program Files\Git\bin\bash.exe、C:\Program Files\nodejs\node.exe）。');
  AddStep('某一步失败不要反复重试（最多两次）。装不上就直说卡在哪一步、缺什么' +
    '（管理员权限 / 网络 / winget 源），并给出手动下载地址。');
  AddStep('这一步不用问我确认，也不要改程序里的任何设置。最后用一句话总结：' +
    '装了什么、版本多少、还缺什么。');

  head := '【启动自检】本机缺少这些运行环境：' + names + '。';
  tail := '本机：' + env.OSName + ' ' + env.Version + ' ' + env.Arch + '。' +
    '程序只在启动时检测一次，装完请提醒我重启程序。';
  Result := head + LineEnding + LineEnding +
    '请你自己动手装好，装完再汇报。要求：' + LineEnding +
    steps + LineEnding + LineEnding + tail;
end;

{ =========================================================
   关于：软件是干什么的 + 特点清单 + 打赏二维码
   ========================================================= }

{ 资源里那张二维码在打包前做过「中间对调 + 逆序」的简单加密（tools/wxpack.py）。
   这里是逆运算：先整体逆序拿回 C|A，再把前 n-mid 字节（C）挪到后面接成 A|C。
   两个函数是一对，改脚本就得同步改这里；万一解错了也不用慌 —— LoadWxQr 里
   PNG 解码失败只当「没这张图」，窗口照开。 }
function DecodeWxBytes(const src: RawByteString): RawByteString;
var
  i, n, mid, k: Integer;
  t: RawByteString;
begin
  n := Length(src);
  if n < 2 then
    Exit(src);
  SetLength(t, n);
  for i := 1 to n do
    t[i] := src[n - i + 1];          // 逆序回来：C|A
  mid := n div 2;
  k := n - mid;                      // C 的长度
  SetLength(Result, n);
  Move(t[k + 1], Result[1], mid);    // A
  Move(t[1], Result[mid + 1], k);    // C
end;

function LoadWxQr: TPortableNetworkGraphic;
var
  raw, dec: RawByteString;
  ms: TMemoryStream;
  png: TPortableNetworkGraphic;
begin
  Result := nil;
  // 资源没编进去 / 读不出来时只当「没这张图」，其余内容照常显示
  if not ReadRcDataResource('WXQR', raw) then
    Exit;

  dec := DecodeWxBytes(raw);
  if dec = '' then
    Exit;
  png := TPortableNetworkGraphic.Create;
  ms := TMemoryStream.Create;
  try
    ms.WriteBuffer(dec[1], Length(dec));
    ms.Position := 0;
    try
      png.LoadFromStream(ms);
      Result := png;
      png := nil;                    // 所有权交给调用方
    except
      // 解不出来就当没有这张图（不弹错，不影响关于窗口的其它内容）
    end;
  finally
    ms.Free;
    png.Free;
  end;
end;

{ =========================================================
   使用说明窗口：把 exe 里的 WXHELP（纯文本，UTF-8）读出来，只读展示。
   内容是「使用说明 + 设置窗口参数说明」，不含上下文拼接/折叠那两份机制文档。
   ========================================================= }

function LoadHelpText: string;
var
  raw: RawByteString;
begin
  Result := '';
  // 按当前界面语言选资源：英文界面读 WXHELP_EN，否则读中文 WXHELP。
  // 英文资源缺失时回退中文，不至于给出一片空白。
  if gLangEn and ReadRcDataResource('WXHELP_EN', raw) then
    Result := string(raw)
  else if ReadRcDataResource('WXHELP', raw) then
    Result := string(raw);
  // 两个都读不到时由调用方给一句提示，不弹错、不影响关于窗口
end;

type
  THelpForm = class(TForm)
  private
    FMemo: TMemo;
    procedure DoKey(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure DoCloseClick(Sender: TObject);
  public
    constructor CreateDlg;
  end;

constructor THelpForm.CreateDlg;
var
  b: TWxButton;
  s: string;
begin
  inherited CreateNew(nil);
  Caption := Tr('使用说明 — ', 'User Guide — ') + 'WZXP';
  BorderStyle := bsSizeable;
  Position := poScreenCenter;
  ClientWidth := 760;
  ClientHeight := 564;
  StyleForm(Self);
  KeyPreview := True;
  OnKeyDown := @DoKey;

  s := LoadHelpText;
  if s = '' then
    s := Tr('（使用说明资源缺失，请重新构建程序）',
      '(Help resource missing — please rebuild the program)');

  FMemo := TMemo.Create(Self);
  FMemo.Parent := Self;
  FMemo.SetBounds(16, 12, 728, 500);
  FMemo.ReadOnly := True;
  FMemo.ScrollBars := ssBoth;
  FMemo.WordWrap := False;         // 表格靠空格对齐，折行会散架
  StyleInput(FMemo);
  // 等宽字体，读表格与配置结构更清楚；StyleInput 已设好配色，这里只改字形
  FMemo.Font.Name := 'Consolas';
  FMemo.Font.Size := 9;
  FMemo.Lines.Text := s;
  FMemo.Anchors := [akLeft, akTop, akRight, akBottom];

  b := NewButton(Self, Tr('关闭', 'Close'), 644, 524, 100, 28, @DoCloseClick);
  b.Accent := True;
  b.Anchors := [akRight, akBottom];
  ActiveControl := b;
end;

procedure THelpForm.DoKey(Sender: TObject; var Key: Word; Shift: TShiftState);
begin
  if Key = VK_ESCAPE then
    ModalResult := mrCancel;
end;

procedure THelpForm.DoCloseClick(Sender: TObject);
begin
  ModalResult := mrOk;
end;

procedure ShowHelpDialog(AOwner: TComponent);
var
  f: THelpForm;
begin
  f := THelpForm.CreateDlg;
  try
    if AOwner is TForm then
      f.Position := poMainFormCenter;
    f.ShowModal;
  finally
    f.Free;
  end;
end;

type
  { 检查更新跑在后台线程：网络慢的时候不能把关于窗口冻住。
    结果放在线程自己身上，主线程用定时器轮询 FDone —— 不用 Synchronize，
    是因为窗口可能已经被用户关掉（对象已销毁），排队过去的回调会踩空。 }
  TUpdThread = class(TThread)
  private
    FLocal: string;
    FRes: TUpdateCheck;
    FDone: Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(const ALocal: string);
    property Done: Boolean read FDone;
    property Res: TUpdateCheck read FRes;
  end;

  { 下载线程：下载 → 解压 → 摆到程序目录。进度写在自己字段上，
    主线程按定时器读（同样是「不跨线程碰 UI」那套）。 }
  TDlThread = class(TThread)
  private
    FLatest: string;
    FDir: string;
    FPct: Integer;
    FKb: Integer;
    FNewExe: string;
    FErr: string;
    FOK: Boolean;
    FDone: Boolean;
    procedure OnP(Percent, Kb: Integer);
  protected
    procedure Execute; override;
  public
    constructor Create(const ALatest, ADir: string);
    property Pct: Integer read FPct;
    property Kb: Integer read FKb;
    property Done: Boolean read FDone;
    property OK: Boolean read FOK;
    property NewExe: string read FNewExe;
    property Err: string read FErr;
  end;

  TAboutForm = class(TForm)
  private
    FQr: TPortableNetworkGraphic;
    FQrRect: TRect;                  // 二维码画在哪（空矩形 = 不画）
    FDiv1, FDiv2: Integer;           // 两条分隔线的 y
    FBtnUpd: TWxButton;              // 「检查更新」
    FLblUpd: TLabel;                 // 结果显示在按钮下面一行
    FTmrUpd: TTimer;                 // 轮询后台线程有没有结果
    FUpdTh: TUpdThread;              // 正在跑的检查线程
    FDlTh: TDlThread;                // 正在跑的下载线程
    FLatestVer: string;              // 查到的新版本号，下载完要用
    procedure DoPaint(Sender: TObject);
    procedure DoKey(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure DoCloseClick(Sender: TObject);
    procedure DoHelpClick(Sender: TObject);  // 打开「使用说明」窗口（资源里的 WXHELP）
    { 点联系方式那行 → 邮箱进剪贴板，并把该行换成「已复制」的确认文案 }
    procedure DoCopyMail(Sender: TObject);
    { 检查更新：起线程 → 定时器轮询 → 有新版本就问要不要打开发布页 }
    procedure DoCheckUpdate(Sender: TObject);
    procedure DoUpdTimer(Sender: TObject);
  public
    constructor CreateDlg;
    destructor Destroy; override;
  end;

const
  { 二维码显示宽度。原图 385×387，摆在 520 宽的窗里占了四分之三，太抢眼；
     240 宽在这个尺寸下模块仍有 7px 上下，手机照样扫得出。 }
  cQrMaxW = 240;

  { 海外收款/联系方式。这是纯文本常量，只在这一处出现：
     改地址就改这里，文案里那条「点一下复制」跟着一起变。 }
  cPayPalMail = 'yuyico123@outlook.com';

constructor TUpdThread.Create(const ALocal: string);
begin
  inherited Create(True);
  { 不能 FreeOnTerminate：Execute 一返回对象就没了，主线程再读 Res 就是
    在读一块已经释放的内存 —— 表现为 Latest 变成空串、HasNew 还是旧值。
    正常路径由 DoUpdTimer 读完再 Free；窗口先被关掉时改由 Destroy 交接。 }
  FreeOnTerminate := False;
  FLocal := ALocal;
  FDone := False;
  Start;
end;

procedure TUpdThread.Execute;
begin
  try
    FRes := CheckUpdate(FLocal);
  except
    on E: Exception do
    begin
      FRes.OK := False;
      FRes.Error := E.Message;
    end;
  end;
  { 最后一步才置位：主线程看到 Done 时，Res 已经写完了 }
  FDone := True;
end;

constructor TDlThread.Create(const ALatest, ADir: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;   // 同上：结果要等主线程读完再释放
  FLatest := ALatest;
  FDir := ADir;
  FPct := 0;
  FKb := 0;
  FDone := False;
  Start;
end;

procedure TDlThread.OnP(Percent, Kb: Integer);
begin
  FPct := Percent;
  FKb := Kb;
end;

procedure TDlThread.Execute;
begin
  try
    FOK := DownloadUpdate(FLatest, FDir, @OnP, FNewExe, FErr);
  except
    on E: Exception do
    begin
      FOK := False;
      FErr := E.Message;
    end;
  end;
  FDone := True;
end;

constructor TAboutForm.CreateDlg;
var
  lb: TLabel;
  b: TWxButton;
  desc, bullets, tips, note, s: string;
  y, qrW, qrH, noteY, btnY: Integer;
begin
  inherited CreateNew(nil);
  Caption := Tr('关于 — ', 'About — ') + 'WZXP';
  BorderStyle := bsDialog;
  Position := poScreenCenter;
  ClientWidth := 520;
  StyleForm(Self);
  OnPaint := @DoPaint;
  KeyPreview := True;
  OnKeyDown := @DoKey;

  FQr := LoadWxQr;
  FQrRect := Rect(0, 0, 0, 0);

  // 标题区：左边的品牌方块在 DoPaint 里画，文字从这里起
  lb := NewLabel(Self, 'WZXP', 70, 8, clText);
  SetUiFont(lb.Font, 15, True);

  s := versionText + '   ·   ' + Tr('Lazarus 原生桌面版 · 单文件 · XP 起可跑',
    'Lazarus desktop port · one exe · XP and up');
  lb := NewLabel(Self, s, 71, 38, clMuted);
  SetUiFont(lb.Font, 8);

  { 一句话定位。TLabel 的 AutoSize 不认换行、也不会自己折行，所以按句断好再量高：
    断点在这里是手写的，中英文各一套，别指望「自动折行」—— 那样右边会被裁掉。 }
  desc := Tr(
    '把大模型装进 Windows 桌面：不用浏览器，一个 exe 就是一个' + LineEnding +
    '能动手干活的 AI 助手 —— 不只会聊，还能改文件、跑命令、上网、开浏览器。',
    'A large model on your Windows desktop: no browser, one exe, and an' + LineEnding +
    'assistant that actually does the work — files, shell, web, browsers.');
  lb := NewLabel(Self, desc, 20, 66, clText2);
  lb.AutoSize := False;
  lb.SetBounds(20, 66, 480, TextBlockHeight(lb.Font, desc) + 2);
  y := 66 + lb.Height;
  FDiv1 := y + 8;

  { 特点清单：一条一行，行首统一一个点。每条都控制在「480px 放得下、不折行」的
    长度内（9pt 下中文约 40 字、英文约 85 字符），超了就是右边被切。 }
  bullets := Tr(
    '· 多引擎：DeepSeek / OpenAI 或任意兼容接口，填 Key 即用' + LineEnding +
    '· 真能干活：读写文件、跑命令、抓网页、驱动 Chrome/Edge' + LineEnding +
    '· 技能与记忆：3 个内置技能；跨会话记忆，重启能接上' + LineEnding +
    '· 有刹车：工具审批、只读模式、四道熔断、上下文自动折叠' + LineEnding +
    '· 轻装：单个 exe，无 WebView、无运行时；XP SP3 起可跑' + LineEnding +
    '· 桌面级小应用：为老旧系统与不同系统维护而生，免安装、方便接入 AI',
    '· Multi-engine: DeepSeek / OpenAI or any compatible endpoint' + LineEnding +
    '· Real work: files, shell, web pages, Chrome/Edge automation' + LineEnding +
    '· Skills & memory: 3 built-in skills, cross-session memory' + LineEnding +
    '· Guard rails: tool approval, read-only, four circuit breakers' + LineEnding +
    '· Light: one exe, no WebView, no runtime; XP SP3 and up' + LineEnding +
    '· Desktop app: made for legacy & mixed-system maintenance — no install, AI-ready');
  lb := NewLabel(Self, bullets, 20, FDiv1 + 8, clText);
  lb.AutoSize := False;
  lb.SetBounds(20, FDiv1 + 8, 480, TextBlockHeight(lb.Font, bullets) + 2);
  y := lb.Top + lb.Height;
  FDiv2 := y + 8;

  tips := Tr('如果它帮你省了时间，可以扫码请作者喝杯咖啡；不打赏也照样能用。',
    'If it saved you some time, you can buy the author a coffee — everything works either way.');
  NewLabel(Self, tips, 20, FDiv2 + 8, clMuted);

  qrW := 0;
  qrH := 0;
  if FQr <> nil then
  begin
    { 先缩到 cQrMaxW 宽（等比），原图 385 宽在 520 的窗里太大。 }
    qrW := FQr.Width;
    qrH := FQr.Height;
    if qrW > cQrMaxW then
    begin
      qrH := (qrH * cQrMaxW) div qrW;
      qrW := cQrMaxW;
    end;
    { 1024×768 的机器还可能放不下整窗：再缩一半。二维码缩小一半仍然能扫，
      比让窗口下半截看不见强。 }
    if Screen.WorkAreaHeight < qrH + 430 then
    begin
      qrW := qrW div 2;
      qrH := qrH div 2;
    end;
    FQrRect := Rect((520 - qrW) div 2, FDiv2 + 26, (520 - qrW) div 2 + qrW,
      FDiv2 + 26 + qrH);
  end;

  if FQr <> nil then
  begin
    noteY := FQrRect.Bottom + 8;
    note := Tr('微信扫码 · 金额随意 · 纯属自愿', 'WeChat scan · any amount · entirely optional');
  end
  else
  begin
    noteY := FDiv2 + 30;
    note := Tr('（打赏二维码资源缺失）', '(reward QR resource missing)');
  end;
  lb := NewLabel(Self, note, 20, noteY, clDim);
  SetUiFont(lb.Font, 8);

  btnY := noteY + 22;
  ClientHeight := btnY + 30 + 16;

  { 联系方式：摆在左下角，跟「关闭」按钮同一行 —— 那块本来就是空白，
     不必为它加高窗口。8pt 灰字，跟上面的打赏说明同一层级；
     点一下整串邮箱进剪贴板（TLabel 本身选不中文字，所以给个点击复制）。 }
  lb := NewLabel(Self, Tr('联系方式及海外-PayPal:',
    'Contact & overseas - PayPal: ') + cPayPalMail, 20, btnY + 8, clDim);
  SetUiFont(lb.Font, 8);
  lb.Cursor := crHandPoint;
  lb.ShowHint := True;
  lb.Hint := Tr('点一下复制邮箱地址', 'Click to copy the address');
  lb.OnClick := @DoCopyMail;

  { 「使用说明」按钮：打开资源里的那份纯文本（使用说明 + 设置项说明）。
    摆在「关闭」左边，和左下角那行联系方式刚好错开。 }
  NewButton(Self, Tr('使用说明', 'User Guide'), 286, btnY, 112, 30, @DoHelpClick);
  b := NewButton(Self, Tr('关闭', 'Close'), 404, btnY, 96, 30, @DoCloseClick);
  b.Accent := True;

  { 检查更新：摆在标题行右侧那块空白，跟版本号同一屏，找得到也不碍事。
    结果写在按钮下面一行的小字里（不改按钮文字宽度，也不会把窗口撑开）。 }
  FBtnUpd := NewButton(Self, Tr('检查更新', 'Check update'), 404, 8, 96, 26, @DoCheckUpdate);
  FBtnUpd.ShowHint := True;
  FBtnUpd.Hint := Tr('问一下 Gitee / GitHub 上有没有比当前更新的版本',
    'Ask Gitee / GitHub whether a newer release exists');

  FLblUpd := NewLabel(Self, '', 404, 38, clDim);
  SetUiFont(FLblUpd.Font, 8);
  FLblUpd.AutoSize := False;
  { 与按钮同宽同左（x=404、宽 96）且居中：文字的水平中心正好落在按钮中心上，
    文案长短变化时两边一起收放，不会像左/右对齐那样总有一头飘出去。 }
  FLblUpd.SetBounds(404, 38, 96, 16);
  FLblUpd.Alignment := taCenter;
  FLblUpd.ShowHint := True;

  { 200ms 轮询一次后台线程。TTimer 只在检查期间开着，平时不占消息循环。 }
  FTmrUpd := TTimer.Create(Self);
  FTmrUpd.Interval := 200;
  FTmrUpd.Enabled := False;
  FTmrUpd.OnTimer := @DoUpdTimer;

  ActiveControl := b;
end;

destructor TAboutForm.Destroy;
begin
  { 停掉轮询。线程只读写自己的字段，窗口关掉不会碰已销毁的控件；
    已经跑完的直接释放，还在跑的交给 FreeOnTerminate 自己收尾。 }
  if FTmrUpd <> nil then
    FTmrUpd.Enabled := False;
  if FUpdTh <> nil then
  begin
    if FUpdTh.Done then
      FUpdTh.Free
    else
      FUpdTh.FreeOnTerminate := True;
    FUpdTh := nil;
  end;
  if FDlTh <> nil then
  begin
    if FDlTh.Done then
      FDlTh.Free
    else
      FDlTh.FreeOnTerminate := True;
    FDlTh := nil;
  end;
  inherited Destroy;
  // 控件都销毁完再放图：DoPaint 在销毁过程中不会再被调
  FQr.Free;
end;

procedure TAboutForm.DoPaint(Sender: TObject);
var
  r: TRect;
begin
  // 品牌方块：跟侧栏 TSideBrand 同一套参数（圆角 8、白 W、矢量画）
  r := Rect(20, 12, 58, 50);
  FillRound(Canvas, r, 8, clAccent);
  DrawBrandW(Canvas, r, clWhite);

  HLine(Canvas, 20, 500, FDiv1, clBorder);
  HLine(Canvas, 20, 500, FDiv2, clBorder);

  if (FQr <> nil) and (FQrRect.Right > FQrRect.Left) then
  begin
    Canvas.Brush.Style := bsClear;
    { 显示尺寸和原图不一致就 StretchDraw。这里走默认的 COLORONCOLOR（删行删列），
      对二维码反而比 HALFTONE 的灰度边缘更好扫。 }
    if ((FQrRect.Right - FQrRect.Left) <> FQr.Width) or
       ((FQrRect.Bottom - FQrRect.Top) <> FQr.Height) then
      Canvas.StretchDraw(FQrRect, FQr)
    else
      Canvas.Draw(FQrRect.Left, FQrRect.Top, FQr);
  end;
end;

procedure TAboutForm.DoKey(Sender: TObject; var Key: Word; Shift: TShiftState);
begin
  if Key = VK_ESCAPE then
    ModalResult := mrCancel;
end;

procedure TAboutForm.DoCloseClick(Sender: TObject);
begin
  ModalResult := mrOk;
end;

procedure TAboutForm.DoHelpClick(Sender: TObject);
begin
  // 不关关于窗口，模态叠开「使用说明」，关掉它还能回到关于框
  ShowHelpDialog(Self);
end;

{ 复制邮箱。成功后把那行的文案换成「已复制：…」——这个窗口没有别的地方
   能反馈，光复制不吭声，用户会以为没点到。再点一次就是再复制一次，
   窗口关掉即还原（下次从 CreateDlg 重建）。 }
procedure TAboutForm.DoCopyMail(Sender: TObject);
begin
  Clipboard.AsText := cPayPalMail;
  if Sender is TLabel then
    TLabel(Sender).Caption := Tr('已复制到剪贴板：', 'Copied: ') + cPayPalMail;
end;

{ 检查更新：起线程 → 定时器轮询 → 有新版就问问要不要打开发布页。
   全程不能阻塞关于窗口：网络差的时候用户还得能点「关闭」。 }
procedure TAboutForm.DoCheckUpdate(Sender: TObject);
begin
  { 已经有一次在跑：连点不该起第二个线程 }
  if FUpdTh <> nil then
    Exit;
  FBtnUpd.Enabled := False;
  FBtnUpd.Caption := Tr('检查中…', 'Checking…');
  FLblUpd.Caption := '';
  FLblUpd.Hint := '';
  FLatestVer := '';
  FUpdTh := TUpdThread.Create(versionText);
  FTmrUpd.Enabled := True;
end;

procedure TAboutForm.DoUpdTimer(Sender: TObject);
var
  th: TUpdThread;
  dl: TDlThread;
  r: TUpdateCheck;
  okFlg: Boolean;
  errMsg, dir: string;
begin
  { 下载阶段：进度刷在按钮下面那一行。Pct < 0 表示服务端没给长度，
    只能显示已经拉回来多少 KB。 }
  if FDlTh <> nil then
  begin
    dl := FDlTh;
    if not dl.Done then
    begin
      if dl.Pct >= 0 then
        FLblUpd.Caption := Format(Tr('下载中 %d%%', '%d%%'), [dl.Pct])
      else
        FLblUpd.Caption := Format(Tr('已下载 %d KB', '%d KB'), [dl.Kb]);
      Exit;
    end;
    FTmrUpd.Enabled := False;
    FDlTh := nil;
    { 先把结果拷出来再放线程，顺序反了就是读已释放对象 }
    okFlg := dl.OK;
    errMsg := dl.Err;
    dl.Free;

    FBtnUpd.Enabled := True;
    FBtnUpd.Caption := Tr('检查更新', 'Check update');

    if not okFlg then
    begin
      FLblUpd.Caption := Tr('下载失败', 'Download failed');
      FLblUpd.Hint := errMsg;
      MessageDlg(Tr('下载更新失败', 'Update download failed'), errMsg, mtWarning, [mbOK], 0);
      Exit;
    end;

    FLblUpd.Caption := Format(Tr('已下载 %s', '%s ready'), [FLatestVer]);
    if MessageDlg(Tr('更新已就绪', 'Update ready'),
      Format(Tr('新版本 %s 已下载完成。' + LineEnding + LineEnding +
        '现在重启并完成更新吗？重启只要几秒，配置和会话都不受影响。',
        'Version %s has been downloaded.' + LineEnding + LineEnding +
        'Restart now to finish updating? It takes a few seconds; config and chats are untouched.'),
        [FLatestVer]),
      mtConfirmation, [mbYes, mbNo], 0) <> mrYes then
    begin
      FLblUpd.Caption := Format(Tr('%s 已下载，重启生效', '%s ready'), [FLatestVer]);
      Exit;
    end;

    { 先把单实例互斥体放掉：ApplyUpdate 会立刻启动新进程，那时旧进程还活着，
      互斥体不放新进程会以为「已经有一个在跑」而自己退出。
      配置项在改动时就已落盘，最后 Halt 不会丢设置。 }
    dir := ExtractFileDir(ExpandFileName(ParamStr(0)));
    ReleaseSingleInstance;
    if ApplyUpdate(dir, errMsg) then
      Halt(0);
    { 没换成：把互斥体重新拿回来，程序照常继续用旧版本 }
    AcquireSingleInstance;
    FLblUpd.Caption := Tr('更新失败', 'Update failed');
    FLblUpd.Hint := errMsg;
    MessageDlg(Tr('更新失败', 'Update failed'), errMsg, mtWarning, [mbOK], 0);
    Exit;
  end;

  { 检查阶段 }
  th := FUpdTh;
  if (th = nil) or (not th.Done) then
    Exit;
  FTmrUpd.Enabled := False;
  FUpdTh := nil;
  r := th.Res;
  th.Free;

  FBtnUpd.Enabled := True;
  FBtnUpd.Caption := Tr('检查更新', 'Check update');

  if not r.OK then
  begin
    FLblUpd.Caption := Tr('检查失败', 'Check failed');
    FLblUpd.Hint := r.Error;
    { 失败原因（超时 / DNS / 证书）藏在悬停提示里没人看得到，直接说出来：
      检查更新本来就是个「我点了、它得给个说法」的动作。 }
    MessageDlg(Tr('检查更新失败', 'Update check failed'), r.Error, mtWarning, [mbOK], 0);
    Exit;
  end;

  if not r.HasNew then
  begin
    FLblUpd.Caption := Tr('已是最新', 'Up to date');
    FLblUpd.Hint := Format(Tr('当前 %s，远端 %s', 'Local %s, remote %s'),
      [versionText, r.Latest]);
    Exit;
  end;

  FLblUpd.Caption := Format(Tr('有新版本 %s', 'New: %s'), [r.Latest]);
  FLatestVer := r.Latest;
  if MessageDlg(Tr('发现新版本', 'Update available'),
    Format(Tr('当前版本 %s，远端最新 %s。' + LineEnding + LineEnding +
      '现在下载并自动更新吗？下载完成后需要重启一次程序。',
      'You have %s; the latest is %s.' + LineEnding + LineEnding +
      'Download and update now? The program restarts once when it is done.'),
      [versionText, r.Latest]),
    mtConfirmation, [mbYes, mbNo], 0) = mrYes then
  begin
    FBtnUpd.Enabled := False;
    FBtnUpd.Caption := Tr('下载中…', 'Downloading…');
    FLblUpd.Caption := Tr('准备下载…', 'Preparing…');
    FDlTh := TDlThread.Create(r.Latest, ExtractFileDir(ExpandFileName(ParamStr(0))));
    FTmrUpd.Enabled := True;
  end;
end;

procedure ShowAboutDialog(AOwner: TComponent);
var
  f: TAboutForm;
begin
  f := TAboutForm.CreateDlg;
  try
    if AOwner is TForm then
      f.Position := poMainFormCenter;
    f.ShowModal;
  finally
    f.Free;
  end;
end;






{ ================== 历史会话窗口 ================== }

type
  { 按截图做的独立窗口：顶部工具条 + 两个页签（会话摘要 + 完整内容 / 全局记忆）。
    页一左边是「会话列表」（底下还有一颗打开会话目录的按钮），右边是阅读视图 /
    原始 JSONL 两种模式加一条会话信息行；页二显示全局记忆条目。 }
  TSessionHistoryForm = class(TForm)
  private
    FRoot: string;
    FPages: TPageControl;
    FList: TListBox;
    FIds: TStringList;
    FText: TMemo;
    FMemText: TMemo;
    FSum, FInfo: TLabel;
    FSearch: TEdit;
    FShowSys: TWxCheck;
    FRbRead, FRbRaw: TRadioButton;
    FBtnSummary: TWxButton;
    FRaw: Boolean;
    FShowSummary: Boolean;   // True = 正文区显示的是摘要（再点一次回到完整内容）
    procedure LoadList;
    procedure FillText;
    procedure FillGlobal;
    procedure OnSel(Sender: TObject);
    procedure OnRefresh(Sender: TObject);
    procedure OnOpenDir(Sender: TObject);
    procedure OnOpenSessionDir(Sender: TObject);
    procedure OnCopy(Sender: TObject);
    procedure OnExport(Sender: TObject);
    procedure OnFind(Sender: TObject);
    procedure OnClear(Sender: TObject);
    procedure OnShowSys(Sender: TObject);
    procedure OnMode(Sender: TObject);
    procedure OnSummary(Sender: TObject);
    procedure OnPageChange(Sender: TObject);
  public
    constructor CreateDlg(const root: string);
  end;

constructor TSessionHistoryForm.CreateDlg(const root: string);
var
  sh, sh2: TTabSheet;
  pnlLeft, pnlRight, pnlTools, pnlInfo, pnlActions: TPanel;
  lbl: TLabel;
  b: TWxButton;
begin
  inherited CreateNew(nil);
  FRoot := root;
  Caption := Tr('历史会话 — ', 'History — ') + versionText;
  BorderStyle := bsSizeable;
  Position := poScreenCenter;
  ClientWidth := 900;
  ClientHeight := 640;
  StyleForm(Self);
  FIds := TStringList.Create;

  // ---- 顶部工具条（页签外面，两页共用） ----
  b := NewButton(Self, Tr('刷新', 'Refresh'), 12, 8, 68, 26, @OnRefresh);
  b := NewButton(Self, Tr('打开记忆目录', 'Open folder'), 84, 8, 108, 26, @OnOpenDir);
  NewLabel(Self, Tr('搜索', 'Find'), 202, 13, clDim);
  FSearch := NewEdit(Self, 238, 10, 160, '');
  NewButton(Self, Tr('查找', 'Find'), 404, 8, 60, 26, @OnFind);
  NewButton(Self, Tr('清除', 'Clear'), 468, 8, 60, 26, @OnClear);
  { 统计行靠右对齐：原来跟着文字自动变宽、又只锚了右边，文字一长就顶着
    「清除」按钮往左长，压成一团。改成固定宽度的右对齐标签，永远不会越界。 }
  FSum := NewLabel(Self, '', 590, 13, clDim);
  FSum.AutoSize := False;
  FSum.SetBounds(590, 13, 296, 18);
  FSum.Alignment := taRightJustify;
  FSum.Anchors := [akTop, akRight];

  FPages := TPageControl.Create(Self);
  FPages.Parent := Self;
  FPages.SetBounds(8, 42, 884, 590);
  FPages.Anchors := [akLeft, akTop, akRight, akBottom];
  FPages.OnChange := @OnPageChange;

  // ---- 页一：会话摘要 + 完整内容 ----
  sh := TTabSheet.Create(FPages);
  sh.PageControl := FPages;
  sh.Caption := Tr('会话摘要 + 完整内容', 'Summaries + full content');

  { 用面板 + Align 切分，而不是一堆 Anchors：窗口拉大时左栏固定、右栏自己长，
    中间的正文（TMemo）永远填满剩余空间 —— 锚点那套在页签里不太靠谱。 }
  pnlLeft := TPanel.Create(sh);
  pnlLeft.Parent := sh;
  pnlLeft.Align := alLeft;
  pnlLeft.Width := 262;
  pnlLeft.BevelOuter := bvNone;
  pnlLeft.Color := clBg;

  lbl := NewLabel(pnlLeft, Tr('会话列表', 'Conversations'), 6, 4, clDim);

  b := NewButton(pnlLeft, Tr('打开会话目录', 'Open conversation folder'), 6, 500, 250, 26, @OnOpenSessionDir);
  b.Align := alBottom;

  FList := TListBox.Create(pnlLeft);
  FList.Parent := pnlLeft;
  FList.Align := alClient;
  FList.BorderSpacing.Top := 24;      // 给上面那行「会话列表」让位
  FList.BorderSpacing.Left := 6;
  FList.BorderSpacing.Right := 6;
  StyleList(FList);
  FList.OnClick := @OnSel;

  pnlRight := TPanel.Create(sh);
  pnlRight.Parent := sh;
  pnlRight.Align := alClient;
  pnlRight.BevelOuter := bvNone;
  pnlRight.Color := clBg;

  pnlTools := TPanel.Create(pnlRight);
  pnlTools.Parent := pnlRight;
  pnlTools.Align := alTop;
  pnlTools.Height := 34;
  pnlTools.BevelOuter := bvNone;
  pnlTools.Color := clBg;

  FRbRead := TRadioButton.Create(pnlTools);
  FRbRead.Parent := pnlTools;
  FRbRead.SetBounds(4, 6, 88, 20);
  FRbRead.Caption := Tr('阅读视图', 'Reading view');
  FRbRead.Checked := True;
  FRbRead.OnClick := @OnMode;

  FRbRaw := TRadioButton.Create(pnlTools);
  FRbRaw.Parent := pnlTools;
  FRbRaw.SetBounds(96, 6, 96, 20);
  FRbRaw.Caption := Tr('原始 JSONL', 'Raw JSONL');
  FRbRaw.OnClick := @OnMode;

  FShowSys := TWxCheck.Create(pnlTools);
  FShowSys.Parent := pnlTools;
  FShowSys.SetBounds(200, 6, 210, 20);
  FShowSys.Caption := Tr('显示系统提示词', 'Show system prompt');
  FShowSys.OnClick := @OnShowSys;

  { 三个动作按钮放在一个靠右的面板里、用固定坐标排：
    原来直接给按钮挂 akRight 锚点，面板还没定宽时算出来的偏移量是错的，
    结果按钮被推到可视区外面（看着就像「按钮不见了」）。 }
  pnlActions := TPanel.Create(pnlTools);
  pnlActions.Parent := pnlTools;
  pnlActions.Align := alRight;
  pnlActions.Width := 280;
  pnlActions.BevelOuter := bvNone;
  pnlActions.Color := clBg;

  FBtnSummary := NewButton(pnlActions, Tr('查看摘要', 'Summary'), 4, 4, 82, 24, @OnSummary);
  b := NewButton(pnlActions, Tr('复制', 'Copy'), 90, 4, 58, 24, @OnCopy);
  b := NewButton(pnlActions, Tr('导出为文本', 'Export'), 152, 4, 120, 24, @OnExport);

  pnlInfo := TPanel.Create(pnlRight);
  pnlInfo.Parent := pnlRight;
  pnlInfo.Align := alTop;
  pnlInfo.Height := 20;
  pnlInfo.BevelOuter := bvNone;
  pnlInfo.Color := clBg;
  FInfo := NewLabel(pnlInfo, '', 4, 2, clDim);

  FText := TMemo.Create(pnlRight);
  FText.Parent := pnlRight;
  FText.Align := alClient;
  FText.ReadOnly := True;
  { 不要横向滚动条：长行直接折行显示，否则一条长命令/长 JSON 得一直往右拖 }
  FText.ScrollBars := ssAutoVertical;
  FText.WordWrap := True;
  StyleInput(FText);

  // ---- 页二：全局记忆 ----
  sh2 := TTabSheet.Create(FPages);
  sh2.PageControl := FPages;
  sh2.Caption := Tr('全局记忆', 'Global memory');

  FMemText := TMemo.Create(sh2);
  FMemText.Parent := sh2;
  FMemText.Align := alClient;
  FMemText.ReadOnly := True;
  FMemText.ScrollBars := ssAutoVertical;
  FMemText.WordWrap := True;
  StyleInput(FMemText);

  FPages.ActivePage := sh;
  LoadList;
  FillGlobal;
end;

function HistDeriveTitle(const jsonl: string): string; forward;

{ 列 sessions 下的会话目录，按 messages.jsonl 最后修改时间倒序；
  标题优先用会话标题（session.json 的 title，没有就用首条用户消息）。 }
procedure TSessionHistoryForm.LoadList;
type
  TItem = record
    id, title: string;
    mt: TDateTime;
    size: Int64;
    cnt: Integer;
  end;
var
  arr: array of TItem;
  sr: TSearchRec;
  i, j, n, totalMsgs: Integer;
  base, mp, sp, txt: string;
  d: TJSONData;
  tmp: TItem;
begin
  SetLength(arr, 0);
  totalMsgs := 0;
  base := PathJoin(FRoot, 'sessions');
  if FindFirst(PathJoin(base, '*'), faDirectory, sr) = 0 then
  try
    repeat
      if ((sr.Attr and faDirectory) <> 0) and (sr.Name <> '.') and (sr.Name <> '..') then
      begin
        mp := PathJoin(PathJoin(base, sr.Name), 'messages.jsonl');
        if FileExistsU(mp) then
        begin
          n := Length(arr);
          SetLength(arr, n + 1);
          arr[n].id := sr.Name;
          arr[n].mt := FileDateToDateTime(FileAge(mp));
          arr[n].size := FileSizeU(mp);
          arr[n].title := '';
          // messages.jsonl 一行一条消息：数行就是数消息
          txt := ReadFileText(mp);
          arr[n].cnt := Length(txt.Split([#10])) - 1;
          if arr[n].cnt < 0 then
            arr[n].cnt := 0;
          // 先按首条用户消息给个标题，下面 session.json 里有 title 会覆盖掉
          arr[n].title := HistDeriveTitle(txt);
          Inc(totalMsgs, arr[n].cnt);
          sp := PathJoin(PathJoin(base, sr.Name), 'session.json');
          if FileExistsU(sp) then
            try
              d := GetJSON(ReadFileText(sp));
              try
                if d.JSONType = jtObject then
                  if Trim(TJSONObject(d).Get('title', '')) <> '' then
                    arr[n].title := Trim(TJSONObject(d).Get('title', ''));
              finally
                d.Free;
              end;
            except
              // 配置坏了不影响看消息
            end;
        end;
      end;
    until FindNext(sr) <> 0;
  finally
    FindClose(sr);
  end;

  for i := 1 to High(arr) do
  begin
    tmp := arr[i];
    j := i - 1;
    while (j >= 0) and (arr[j].mt < tmp.mt) do
    begin
      arr[j + 1] := arr[j];
      Dec(j);
    end;
    arr[j + 1] := tmp;
  end;

  FList.Items.BeginUpdate;
  try
    FList.Items.Clear;
    FIds.Clear;
    for i := 0 to High(arr) do
    begin
      if arr[i].title = '' then
        FList.Items.Add(FormatDateTime('mm-dd hh:nn', arr[i].mt) + '  ' +
          Format('%.0fKB', [arr[i].size / 1024]) + '  ' + arr[i].id)
      else
        FList.Items.Add(FormatDateTime('mm-dd hh:nn', arr[i].mt) + '  ' +
          Format('%.0fKB', [arr[i].size / 1024]) + '  ' + arr[i].title);
      FIds.Add(arr[i].id);
    end;
  finally
    FList.Items.EndUpdate;
  end;

  FSum.Caption := Format(Tr('共 %d 个会话 · %d 条消息', '%d conversations · %d messages'),
    [FList.Items.Count, totalMsgs]);
  if FList.Items.Count > 0 then
  begin
    FList.ItemIndex := 0;
    FillText;
  end
  else
  begin
    FText.Lines.Clear;
    FInfo.Caption := Tr('记忆目录里还没有会话存档。', 'No conversation archives yet.');
  end;
end;

{ 会话标题：优先 session.json 里的 title（用户改过名才有），
  没有就用第一条用户消息当标题 —— 与侧栏的自动标题观感一致。 }
function HistDeriveTitle(const jsonl: string): string;
var
  ln, ln2, c, line: string;
  d: TJSONData;
begin
  Result := '';
  for ln in jsonl.Split([#10]) do
  begin
    if (ln = '') or (Pos('"role":"user"', ln) = 0) then
      Continue;
    try
      d := GetJSON(ln);
    except
      Continue;
    end;
    try
      if d.JSONType <> jtObject then
        Continue;
      c := TJSONObject(d).Get('content', '');
    finally
      d.Free;
    end;
    // 内容里可能整行都是图片路径，那种行不算标题
    for ln2 in c.Split([#10]) do
    begin
      line := Trim(ln2);
      if (line = '') or (Pos(':\', line) = 2) or (Pos(':/', line) = 2) then
        Continue;
      Result := line;
      Break;
    end;
    if Result <> '' then
      Break;
  end;
  if Length(Result) > 40 then
    Result := Copy(Result, 1, 40) + '…';
end;

function HistSessionFile(const root, id: string): string;
begin
  Result := PathJoin(PathJoin(PathJoin(root, 'sessions'), id), 'messages.jsonl');
end;

{ 页二：把全局记忆读出来（只读展示，编辑在设置页的记忆页里） }
procedure TSessionHistoryForm.FillGlobal;
var
  mp, ln: string;
  d: TJSONData;
  t: TStringList;
  cnt: Integer;
begin
  mp := PathJoin(PathJoin(FRoot, 'global'), 'memory.jsonl');
  t := TStringList.Create;
  try
    t.Add(Tr('全局记忆（跨会话，长期成立的事实与偏好）', 'Global memory (facts that hold across conversations)'));
    t.Add(Tr('文件：', 'File: ') + mp);
    t.Add('');
    cnt := 0;
    if FileExistsU(mp) then
      for ln in ReadFileText(mp).Split([#10]) do
      begin
        if Trim(ln) = '' then
          Continue;
        try
          d := GetJSON(ln);
        except
          Continue;
        end;
        try
          if d.JSONType = jtObject then
          begin
            Inc(cnt);
            t.Add('• [' + TJSONObject(d).Get('date', '') + '] ' + TJSONObject(d).Get('memory', ''));
          end;
        finally
          d.Free;
        end;
      end;
    if cnt = 0 then
      t.Add(Tr('（还没有全局记忆条目）', '(no global memory entries yet)'));
    FMemText.Lines.Assign(t);
    FMemText.SelStart := 0;
  finally
    t.Free;
  end;
end;

procedure TSessionHistoryForm.FillText;
var
  k, i, n: Integer;
  id, path, txt: string;
  msgs: TMessageArr;
  t: TStringList;
  chars: Int64;
begin
  k := FList.ItemIndex;
  if (k < 0) or (k >= FIds.Count) then
    Exit;
  // 只要重新渲染完整内容，就把「正在看摘要」的状态复位
  FShowSummary := False;
  if FBtnSummary <> nil then
    FBtnSummary.Caption := Tr('查看摘要', 'Summary');
  id := FIds[k];
  path := HistSessionFile(FRoot, id);

  FText.Lines.BeginUpdate;
  try
    if FRaw then
    begin
      FText.Lines.Text := ReadFileText(path);
      FInfo.Caption := Format(Tr('session %s    原始 JSONL：%d 行 · %.1f KB',
        'session %s    raw JSONL: %d lines, %.1f KB'),
        [id, FText.Lines.Count, FileSizeU(path) / 1024]);
    end
    else
    begin
      msgs := MessagesFromJSONL(ReadFileText(path));
      t := TStringList.Create;
      try
        t.Add('──── session ' + id + ' ────');
        t.Add(Tr('会话文件：', 'File: ') + path);
        t.Add(Format(Tr('消息数 %d    字符数 %d    文件大小 %.1f KB',
          'Messages %d    chars %d    size %.1f KB'),
          [Length(msgs), Length(ReadFileText(path)), FileSizeU(path) / 1024]));
        t.Add('');
        n := 0;
        chars := 0;
        for i := 0 to High(msgs) do
        begin
          if (msgs[i].Role = 'system') and (not FShowSys.Checked) then
            Continue;
          Inc(n);
          if msgs[i].Name <> '' then
            t.Add('—— [' + IntToStr(n) + '] ' + msgs[i].Role + ' · ' + msgs[i].Name + ' ——')
          else
            t.Add('—— [' + IntToStr(n) + '] ' + msgs[i].Role + ' ——');
          txt := msgs[i].Content;
          Inc(chars, Length(txt));
          if Trim(txt) = '' then
            txt := Tr('（空）', '(empty)');
          if Length(txt) > 20000 then
            txt := Copy(txt, 1, 20000) + #10 +
              Format(Tr('……（已截断，原文 %d 字符）', '... (truncated, %d chars)'),
                [Length(msgs[i].Content)]);
          t.Add(txt);
          if Length(msgs[i].Images) > 0 then
            t.Add(Format(Tr('［附带 %d 张图片］', '[%d image(s) attached]'), [Length(msgs[i].Images)]));
          t.Add('');
        end;
        FText.Lines.Assign(t);
        FInfo.Caption := Format(Tr('session %s    消息数 %d    %.1f KB',
          'session %s    %d messages    %.1f KB'),
          [id, n, FileSizeU(path) / 1024]);
      finally
        t.Free;
      end;
    end;
    FText.SelStart := 0;
    FText.SelLength := 0;
  finally
    FText.Lines.EndUpdate;
  end;
end;

procedure TSessionHistoryForm.OnSel(Sender: TObject);
begin
  FillText;
end;

procedure TSessionHistoryForm.OnPageChange(Sender: TObject);
begin
  if (FPages.ActivePageIndex = 1) and (Trim(FMemText.Lines.Text) = '') then
    FillGlobal;
end;

procedure TSessionHistoryForm.OnRefresh(Sender: TObject);
begin
  LoadList;
  FillGlobal;
end;

procedure TSessionHistoryForm.OnOpenDir(Sender: TObject);
begin
  OpenFolderWin(PathJoin(FRoot, 'sessions'));
end;

procedure TSessionHistoryForm.OnOpenSessionDir(Sender: TObject);
var
  k: Integer;
begin
  k := FList.ItemIndex;
  if (k < 0) or (k >= FIds.Count) then
    Exit;
  OpenFolderWin(PathJoin(PathJoin(FRoot, 'sessions'), FIds[k]));
end;

procedure TSessionHistoryForm.OnCopy(Sender: TObject);
begin
  if FText.SelLength > 0 then
    Clipboard.AsText := FText.SelText
  else
    Clipboard.AsText := FText.Lines.Text;
  FInfo.Caption := Tr('已复制到剪贴板', 'Copied to clipboard');
end;

procedure TSessionHistoryForm.OnExport(Sender: TObject);
var
  dlg: TSaveDialog;
  k: Integer;
begin
  k := FList.ItemIndex;
  if (k < 0) or (k >= FIds.Count) then
    Exit;
  dlg := TSaveDialog.Create(nil);
  try
    dlg.Title := Tr('导出会话为文本', 'Export conversation as text');
    dlg.Filter := Tr('文本文件|*.txt|所有文件|*.*', 'Text files|*.txt|All files|*.*');
    if FRaw then
      dlg.FileName := FIds[k] + '.jsonl'
    else
      dlg.FileName := FIds[k] + '.txt';
    dlg.Options := dlg.Options + [ofOverwritePrompt];
    if dlg.Execute then
    begin
      if WriteFileText(dlg.FileName, FText.Lines.Text) then
        FInfo.Caption := Tr('已导出：', 'Exported: ') + dlg.FileName
      else
        FInfo.Caption := Tr('导出失败：', 'Export failed: ') + dlg.FileName;
    end;
  finally
    dlg.Free;
  end;
end;

procedure TSessionHistoryForm.OnFind(Sender: TObject);
var
  needle, hay: string;
  p: Integer;
begin
  needle := LowerCase(Trim(FSearch.Text));
  if needle = '' then
    Exit;
  hay := LowerCase(FText.Lines.Text);
  p := Pos(needle, hay);
  if p = 0 then
  begin
    FInfo.Caption := Tr('没找到：', 'Not found: ') + Trim(FSearch.Text);
    Exit;
  end;
  FText.SelStart := p - 1;
  FText.SelLength := Length(needle);
  FText.SetFocus;
  FInfo.Caption := Format(Tr('已定位到第 %d 个字符', 'Found at char %d'), [p]);
end;

procedure TSessionHistoryForm.OnClear(Sender: TObject);
begin
  FSearch.Text := '';
  FText.SelStart := 0;
  FText.SelLength := 0;
  FInfo.Caption := '';
end;

procedure TSessionHistoryForm.OnShowSys(Sender: TObject);
begin
  if not FRaw then
    FillText;
end;

procedure TSessionHistoryForm.OnMode(Sender: TObject);
begin
  FRaw := FRbRaw.Checked;
  FShowSys.Enabled := not FRaw;
  FillText;
end;

{ 查看摘要：读 <该会话的工作目录>\.wzxp\memo\<会话 id>.jsonl，渲染到正文区 }
{ 「查看摘要 / 查看完整内容」是一个开关：正文区在摘要与完整对话之间来回切，
  按钮文字跟着变 —— 只切换一次、回不去的话，用户会以为它坏了。 }
procedure TSessionHistoryForm.OnSummary(Sender: TObject);
var
  k, cnt: Integer;
  id, sjson, wd, mp, ln: string;
  d, it: TJSONData;
  t: TStringList;
  o: TJSONObject;
begin
  k := FList.ItemIndex;
  if (k < 0) or (k >= FIds.Count) then
    Exit;
  if FShowSummary then
  begin
    // 第二次点：回到完整内容
    FShowSummary := False;
    FBtnSummary.Caption := Tr('查看摘要', 'Summary');
    FillText;
    Exit;
  end;

  id := FIds[k];
  sjson := PathJoin(PathJoin(PathJoin(FRoot, 'sessions'), id), 'session.json');
  wd := '';
  if FileExistsU(sjson) then
    try
      d := GetJSON(ReadFileText(sjson));
      try
        if d.JSONType = jtObject then
          wd := TJSONObject(d).Get('workdir', '');
      finally
        d.Free;
      end;
    except
      wd := '';
    end;
  if wd = '' then
  begin
    { 正文区必须跟着变：以前只改进度行那行小灰字，用户会以为按钮没反应 }
    FText.Lines.Text := Tr('读不到该会话的工作目录，所以找不到它的摘要。',
      'Cannot read this conversation workspace, so its notes cannot be found.') + #10#10 +
      Tr('会话配置：', 'Session config: ') + sjson;
    FShowSummary := True;
    FBtnSummary.Caption := Tr('查看完整内容', 'Full content');
    FInfo.Caption := Tr('没有找到摘要', 'No notes found');
    Exit;
  end;
  mp := PathJoin(PathJoin(PathJoin(wd, '.wzxp'), 'memo'), id + '.jsonl');
  if not FileExistsU(mp) then
  begin
    FText.Lines.Text := Tr('这个会话还没有摘要文件。', 'No notes file for this conversation yet.') + #10#10 +
      Tr('摘要文件位置：', 'Expected notes file: ') + mp;
    FShowSummary := True;
    FBtnSummary.Caption := Tr('查看完整内容', 'Full content');
    FInfo.Caption := Tr('没有找到摘要', 'No notes found');
    Exit;
  end;

  t := TStringList.Create;
  try
    t.Add(Tr('会话摘要：', 'Notes: ') + id);
    t.Add(Tr('文件：', 'File: ') + mp);
    t.Add('');
    cnt := 0;
    for ln in ReadFileText(mp).Split([#10]) do
    begin
      if Trim(ln) = '' then
        Continue;
      try
        it := GetJSON(ln);
      except
        Continue;
      end;
      try
        if it.JSONType = jtObject then
        begin
          o := TJSONObject(it);
          Inc(cnt);
          t.Add('• [' + o.Get('date', '') + '] ' + o.Get('memory', ''));
        end;
      finally
        it.Free;
      end;
    end;
    if cnt = 0 then
      t.Add(Tr('（这个会话还没有摘要）', '(no notes yet)'));
    FText.Lines.Assign(t);
    FText.SelStart := 0;
    FRaw := False;
    FRbRead.Checked := True;
    FShowSys.Enabled := True;
    FShowSummary := True;
    FBtnSummary.Caption := Tr('查看完整内容', 'Full content');
    FInfo.Caption := Format(Tr('摘要 %d 条（再点一次按钮回到完整内容）',
      '%d notes (click again for full content)'), [cnt]);
  finally
    t.Free;
  end;
end;

procedure ShowSessionHistory(const root: string);
var
  f: TSessionHistoryForm;
begin
  f := TSessionHistoryForm.CreateDlg(root);
  try
    f.ShowModal;
  finally
    f.Free;
  end;
end;

procedure THubDialog.OnOpenHistory(Sender: TObject);
begin
  ShowSessionHistory(FHub.Mem.Root);
end;


end.
