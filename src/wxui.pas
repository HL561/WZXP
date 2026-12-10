unit wxui;
{ 主界面：左侧会话栏 + 右侧对话流 + 顶部状态条 + 底部输入区。
   事件靠 Agent 的回调推送：Agent 跑在后台线程里，
   事件先塞进队列，再用 QueueAsyncCall 搬回主线程，避免跨线程碰控件。

   界面按下面的结构摆放：
     aside.side  → FSide（品牌 / 六个 nav / 会话列表 / 底部状态）
     header.top  → FTop（模型 chip、只读 chip、目录 chip、工作目的、状态）
     .transcript → FChatView（自绘气泡与工具卡）
     .toolbar    → FToolRow（只读 / 展开后台操作 / 清空 / ＋）
     .composer   → FInputBox + 发送按钮
   原生控件（TMemo/TListBox）只在真的需要「编辑 / 滚动」的地方用。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  Windows, Math, SysUtils, Classes, SyncObjs, Graphics, Controls, Forms, StdCtrls, ExtCtrls,
  ComCtrls, Dialogs, Menus, Clipbrd, LCLType, LCLIntf, LMessages, Types, shellapi,
  wxutil, wxtypes, wxconfig, wxguard, wxcontext, wxprovider, wxtools, wxmemory,
  wxmemo, wxskills, wxsysenv, wxmcp, wxagent, wxprompt, wxworkdir, wxbrowser,
  wxhub, wxmain, wxtheme, wxdraw, wxchatview, wxdialogs, wxi18n,
  wxschedule, wxwintools, wxsingle, wxvision, wxsnip;

const
  { 输入法开着时按键会以 VK_PROCESSKEY(229) 上报，回车也拿不到真实键值。
    两个手段配合：问输入法当前组合串（判断是不是正在打字），
    再用 GetKeyState 看物理回车键是不是真按着。 }
  cVK_PROCESSKEY = 229;
  cGCS_COMPSTR = $0008;

function ImmGetContext(hWnd_: HWND): Cardinal; stdcall; external 'imm32' name 'ImmGetContext';
function ImmReleaseContext(hWnd_: HWND; ctx: Cardinal): BOOL; stdcall; external 'imm32' name 'ImmReleaseContext';
function ImmGetCompositionStringW(ctx: Cardinal; index: Cardinal; buf: Pointer;
  bufLen: Integer): Integer; stdcall; external 'imm32' name 'ImmGetCompositionStringW';

{ 图标资源在 exe 里（MAINICON，见 appicon.rc），这里只是取它的句柄。
  直接声明比拉 Windows 单元干净：本程序只用这一个 Win32 图标 API。 }
function LoadIconW(hinst: THandle; name: PWideChar): THandle;
  stdcall; external 'user32' name 'LoadIconW';

{ 输入法正在组合（屏幕上有一串候选/拼音）时不能把回车当发送，
  否则用户按回车选词会直接把消息发出去。 }
function ImeComposing(hWnd_: HWND): Boolean;

type
  PWxEvent = ^TWxEvent;

  TRunThread = class;
  TSchedCmdThread = class;
  TSchedPromptThread = class;

  { 会话项右键：把会话 ID 与屏幕坐标交给主窗口去弹「重命名 / 归档 / 删除」。
    菜单本身用 LCL 的 TPopupMenu（下拉选择器也是这么做的），不在这里画。 }
  TSessMenuEvent = procedure(const id: string; const ScreenPt: TPoint) of object;

  { 品牌区：橙色圆角 logo + 名字 + 一句话说明（对应 .brand） }
  TSideBrand = class(TCustomControl)
  private
    FTag: string;
  protected
    procedure Paint; override;
  public
    constructor Create(AOwner: TComponent); override;
    property Tag_: string read FTag write FTag;
  end;

  { 输入框外壳：画圆角底 + 焦点描边，里面装一个无边框 TMemo }
  TInputBox = class(TCustomControl)
  private
    FMemo: TMemo;
    FFocused: Boolean;
    procedure MemoEnter(Sender: TObject);
    procedure MemoExit(Sender: TObject);
  protected
    procedure Paint; override;
  public
    constructor Create(AOwner: TComponent); override;
    property Memo: TMemo read FMemo;
  end;

  { 会话列表底部的状态区：模型 / 系统 / token 用量条 / 上下文条 / 技能记忆 }
  TSideFoot = class(TCustomControl)
  private
    FModel, FOs, FSkills, FMemo: string;
    FTokUsed, FTokCap: Integer;
    FCtxUsed, FCtxUsable, FCtxPct: Integer;
    { 缓存命中率：FCachePct < 0 表示接口根本没给缓存字段 }
    FCachePct, FCacheHit, FCachePrompt: Integer;
    { 行距按当前字号量出来的。原来写死 17/15/10，界面字号调到 12 时
      8pt 被放大成 11pt（字高 20px），相邻两行就叠在一起，末行还被顶出面板。 }
    FModelH, FRowH, FBarAdv: Integer;
  protected
    procedure Paint; override;
  public
    constructor Create(AOwner: TComponent); override;
    procedure SetData(const aModel, aOs: string; const aUsage: TUsage;
      aTokCap: Integer; aCtxUsed, aCtxUsable, aCtxPct: Integer;
      const aSkills, aMemo: string);
    { 换字号后调用：重量行距并按内容改自身高度（面板是 alBottom，改高度即重排） }
    procedure SyncMetrics;
  end;

  { 会话列表：TListBox 一拿焦点系统就会补一圈虚线框，盖在自绘的圆角选中底上很难看。
    这里干脆自己画，顺带把悬停、滚轮和「切会话后自动滚到可见」一起做了。
    对应网页的 .slist / .sitem。 }
  TSessionList = class(TCustomControl)
  private
    FItems: TSessionInfoArr;
    FHover: Integer;
    FTop: Integer;
    FOnPick: TWxStrProc;
    FOnMenu: TSessMenuEvent;
    { 正在跑任务的那个会话（不一定是当前高亮的那个）：画一个回转的忙标志 }
    FRunID: string;
    FSpin: Integer;
    FSpinTimer: TTimer;
    { 行高、标题字高按当前字号量出来的（46 只是下限）。字号调到 12 时
      9pt 变 12pt，写死 46 会让标题和副行叠在一起。 }
    FItemH, FTitleH: Integer;
    procedure SpinTick(Sender: TObject);
    function ContentH: Integer;
    function IndexAt(Y: Integer): Integer;
    procedure SetTop(v: Integer);
    procedure ScrollToActive;
  protected
    procedure Paint; override;
    procedure Resize; override;
    procedure MouseMove(Shift: TShiftState; X, Y: Integer); override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer); override;
    function DoMouseWheel(Shift: TShiftState; WheelDelta: Integer;
      MousePos: TPoint): Boolean; override;
  public
    constructor Create(AOwner: TComponent); override;
    procedure SetData(const a: TSessionInfoArr);
    { 运行中标记：传空串表示没有任务在跑 }
    procedure SetBusyID(const id: string);
    { 换字号后调用：重量行高并重新滚动定位 }
    procedure SyncMetrics;
    property ItemH: Integer read FItemH;
    property OnPick: TWxStrProc read FOnPick write FOnPick;
    { 右键某一项（只在确实点在项上时才触发） }
    property OnMenu: TSessMenuEvent read FOnMenu write FOnMenu;
  end;

  { 侧栏「关于」那行小字。常态是 8pt 灰色 —— 看着像一句注释；鼠标移上去变正文色，
    点一下弹关于窗口。TWxText 没有 hover 事件（这个 LCL 版本 TControl 也没公开
    OnMouseEnter/OnMouseLeave），继承重载 MouseEnter/MouseLeave 最省事。 }
  TAboutLink = class(TWxText)
  protected
    procedure MouseEnter; override;
    procedure MouseLeave; override;
  end;

  TMainForm = class(TForm)
  private
    FApp: TWxApp;
    // 侧栏
    FSide: TPanel;
    { 右侧工作区容器（alClient）：包住对话流与底部输入区。
      LCL 的 alBottom 会横跨整个父容器宽度；把输入区直接挂在窗体上会盖住
      侧栏下方那一截，侧栏就到不了窗口底。加这层容器后，输入区的 alBottom
      只占工作区宽度（侧栏右侧），FSide(alLeft) 就能从顶栏一路贯通到底边。 }
    FWorkArea: TPanel;
    FSideHead: TPanel;
    FSideFoot: TSideFoot;
    FSideBrand: TSideBrand;
    FSessionList: TSessionList;
    FNavNew, FNavSet: TWxButton;
    { 「关于」只是一行 8pt 小字，压在「设置」下面右侧 —— 找得到，但不抢眼 }
    FAboutLink: TAboutLink;
    { 归档开关：会话列表底部那行 8pt 小字（「已归档 N」/「隐藏归档」）。
      没有任何归档项时整条隐藏，列表自动长高。 }
    FArchBar: TPanel;
    FArchLink: TAboutLink;
    FShowArchived: Boolean;
    // 顶栏
    FTop: TPanel;
    { 侧栏折叠按钮。放在顶栏而不是侧栏里 —— 收起来之后侧栏整个不可见，
      按钮只能待在永远看得到的地方 }
    FTbSide: TWxButton;
    FChipModel, FChipRO, FChipDir: TWxChip;
    FPurpose: TWxSelect;
    FPurposeLbl: TLabel;
    FTopStatus: TWxText;
    // 对话流
    FChat: TChatView;
    // 底部
    FBottom, FComposer, FToolRow, FComposerBtns: TPanel;
    FTbRO, FTbDetail, FTbClear, FTbPlus: TWxButton;
    { 「+」：添加文件 / 截图 / 添加图片 三项收进一个弹出菜单。
      菜单对象常驻、菜单项每次弹出前重建（菜单命令要等 TrackPopupMenu 返回才分发，
      回调里动菜单项会让点击落空）；「截图」「添加图片」只在模型能看图时才列出。 }
    FPlusMenu: TPopupMenu;
    FTurnInfo, FTimingInfo: TWxText;
    { 本回合计时：整轮起点、当前思考段起点（工具返回后重新起算）、
      汇总用时（状态条），以及每一步是否已记过 }
    FTurnStart, FPhaseStart: DWORD;
    FThinkMs, FToolMs: Integer;
    FThinkFixed: Boolean;
    { 当前会话累计用量：整个会话所有回合的总值，每秒从 Hub 取一次，
      不用本轮累加（工具循环每步都会重送整段上下文，方向上是重复的） }
    FSessionIn, FSessionOut: Integer;
    { 当前显示的会话 ID：切会话时用它判断要不要清掉上一轮的用时 }
    FShownSessionID: string;
    { 实时速度：1 秒采样，速度 = 本次累计 token - 上次累计 token，
      再按两次采样的实际间隔折成每秒。空闲时也照常算，自然归 0 }
    FPrevTokTotal: Integer;
    FPrevTokTick: DWORD;
    FLastSpeed: Integer;
    { 回合结束后用时定格，免得空闲时「本轮用时」一直涨 }
    FTurnEndMs: Integer;
    { 顶栏「思考中」：本轮开始 / 工具返回后为真，首段正文或工具调用时清除 }
    FThinking: Boolean;
    FInputBox: TInputBox;
    { 0.53：待发图片不再往输入框里塞路径（一串 C:/... 很难看），单独存一份，
      用输入框上方的一条提示代替；发送时才和输入框里手写的路径合并 }
    FAttachedImgs: TStrArr;
    { 附件提示放在工具行里（跟「只读模式 / 清空对话 / ＋」同一行）：
      以前它是输入框上面的一条 24px 横条，一显示就把输入框压矮，
      发送键也得跟着变矮 —— 为了一个提示改动整个输入区，不划算。 }
    FAttachLbl: TLabel;
    FInput: TMemo;
    FSendBtn, FStopBtn: TWxButton;
    { 停止键的两段式：第一次「停止」= 让模型在下一步收尾；
      第二次（键名已变「强制退出」）= 立刻放开界面，不等这一轮。 }
    FStopHard: Boolean;
    { 强制退出时记下被放弃的那条线程 id：它后来的事件一律丢掉，别再往
      对话区里塞半截内容。只认这个 id，别的会话 / 定时任务的事件照常处理。 }
    FAbortedTid: TThreadID;
    { 已经画进对话区、还在排队等工具收尾的插话：Objects 是气泡的块下标，
      Strings 是原文。事件（evInterject）回来时把「排队中」那行去掉 ——
      插话是在**工具执行完、下一步开始前**才真正进上下文的，界面上要看得懂这一点。 }
    FInterjectBlocks: TStringList;
    FStatusPanel: TPanel;
    FStatusLabel: TWxText;
    FTimer: TTimer;
    { 挂 WindowProc 用的旧回调：LCL 的 WndProc 不是虚方法，只能存旧的再串回去 }
    FOldWndProc: TWndMethod;

    { 任务栏托盘：关窗不退出，最小化到托盘继续跑。
      FTray 在关窗时显示，右键菜单给「显示主窗口」和「退出」。
      是否缩托盘由设置页的开关决定（FApp.Hub.IsKeepInTray），不在这个菜单里切。 }
    FTray: TTrayIcon;
    FTrayMenu: TPopupMenu;
    FTrayRestore, FTrayExit: TMenuItem;
    FTrayForceExit: Boolean;  // 托盘「退出」置位：这次关窗绕过缩托盘、走真退出

    // 流式合并：token 先攒在缓冲里，每 90ms 才排一次版。
    // 否则每个 token 都要重新解析整段 Markdown 并重绘，长回答时主线程 100% 忙在排版上，
    // 鼠标点击、滚动、停止按钮全部没反应（表现就是「UI 锁死」）。
    FStreamText: string;
    FStreamReason: string;
    FFlushTimer: TTimer;
    { 模态对话框（设置/风格/工具……）打开期间，主线程被对话框自己的消息循环占着，
      却还要逐条处理流式事件，每来一批就得排版重绘一次主窗口 —— 表现就是
      「任务进行中点侧边按钮，界面卡住」。冻结期间事件按顺序攒在 FDeferred 里，
      连续的文字块就地合并成一条（几千个 token 只留一条），关窗后一次性补上。 }
    FDeferred: TList;
    FUIFrozen: Boolean;

    // 运行态
    FRunThread: TRunThread;
    FOrphanThread: TRunThread;   // 回合结束后仍在收尾（存盘）的线程，由定时器回收
    FEvents: TList;
    FLock: SyncObjs.TCriticalSection;
    FPending: Integer;
    FDetail: Boolean;
    { 上次刷新时的「模型名 + 能不能看图」：任意一个变了就重算截图/加图按钮的
      显隐。带上可用性本身，否则「同一个模型下把图片上传打开」不会触发刷新。
      只在变化时算，不是每次刷新都算 —— RefreshState 每来一个事件就跑一遍。 }
    FLastVisionKey: string;
    FSessionIDs: TStrArr;
    { 会话右键菜单：菜单对象长期留着，每次弹出前重建菜单项。
      LCL 的菜单命令是 TrackPopupMenu 返回后才分发的，回调里再动菜单会崩，
      所以回调只读 FMenuID，绝不碰 FMenu。 }
    FMenu: TPopupMenu;
    FMenuID: string;
    FBusy: Boolean;
    { 非空 = 正在「只读旁看」另一个会话：运行中的那一轮照跑，它的输出先用
      FreezeUi 攒着，界面上显示的是被点开的那个会话的历史，输入禁用 }
    FPeekID: string;
    FLastTool: Integer;
    FReasonIdx: Integer;
    FThemeAtOpen: TThemeId;   // 打开设置窗口前的主题，关掉后比对是否需要换肤
    FShownTheme: TThemeId;    // 界面此刻实际用的是哪套色板（换肤时当映射基准）
    FMeas: TBitmap;          // 离屏画布：RefreshState 里量 chip 宽度用

    // 定时任务（表存在 <memory-root>/schedule.json，只在程序运行时生效）
    FSched: TScheduleStore;
    FSchedTimer: TTimer;
    FSchedCmd: TSchedCmdThread;       // 正在跑的命令任务，没有就是 nil
    FSchedPrompt: TSchedPromptThread; // 正在跑的提示词任务，没有就是 nil

    procedure InitWith(app: TWxApp);
    { 单实例守卫的另一个进程投递 WzxRestoreMessage：走 LCL 的 RestoreFromTray，
      不能让外部进程直接 ShowWindow 改 HWND（会让 LCL 的 Visible 状态失配）。 }
    procedure RestoreMessageProc(var Message: TLMessage);
    procedure FitToWorkArea;
    procedure BuildUI;
    procedure BuildTray;
    procedure RestoreFromTray;
    procedure DoTrayClick(Sender: TObject);
    procedure DoTrayDblClick(Sender: TObject);
    procedure DoTrayExit(Sender: TObject);
    procedure BuildSidebar;
    procedure BuildTopbar;
    procedure BuildTranscript;
    procedure BuildComposer;
    { 状态条高度跟着字号走（字号变大后重排一次，别让最后一行被底边切掉） }
    procedure SyncStatusBar;
    procedure BuildStatusbar;

    procedure RefreshSessions;
    procedure RefreshState;
    procedure RefreshPurpose;
    { 界面语言换过之后重取一遍静态文案（控件 Caption 是建的时候定的，不会自己变） }
    procedure Relocalize;
    procedure RenderHistory;
    { 渲染指定 agent 的历史（RenderHistory / 只读旁看共用） }
    procedure RenderAgentHistory(ag: TAgent);
    { 只读旁看另一个会话：不动活动会话、不碰运行中的 agent }
    procedure RenderPeek(const id: string);
    { 旁看结束时把攒着的事件丢掉（它们的画面已经不是当前会话了） }
    procedure DiscardPendingEvents;
    { 旁看状态下的输入/发送可用性 }
    procedure SyncPeekInput;
    procedure OpenPage(p: TDlgPage);

    procedure DoSend(Sender: TObject);
    { 模型给的选项被点中：等于用户发了这句话，走同一条发送流程 }
    procedure DoChatChoice(bi: Integer; const pick: string);
    { 选了「其他」：不发送，把输入区放回来让用户自己写 }
    procedure DoChatChoiceOther(Sender: TObject);
    { 0.53：把文件拖进窗口 / 直接 Ctrl+V 粘贴截图 —— 这两条路以前都没有，
      用户把图拖进来时什么都没发生，看起来就像「缩略图功能坏了」。
      拖放走 Application.OnMessage 接 WM_DROPFILES；粘贴拦输入框的 Ctrl+V。 }
    procedure DoDropFiles(Sender: TObject; const FileNames: array of String);
    procedure AppendPaths(const paths: TStrArr);
    function TryPasteImage: Boolean;
    { 气泡上只显示用户说的话，图片路径行去掉（缩略图已经表达了这件事） }
    function RemoveImagePaths(const txt: string): string;
    procedure AddAttachedImages(const paths: TStrArr);
    procedure ClearAttachedImages;
    procedure UpdateAttachBar;
    procedure DoClearAttach(Sender: TObject);
    function MergeImages(const a, b: TStrArr): TStrArr;
    { 有「摆着没选」的选项时把输入区收起来 —— 那一刻该先答题，不该让用户再打一段 }
    procedure ApplyChoiceMode;
    procedure DoStop(Sender: TObject);
    { 对话进行中把输入框内容当插话交给当前 agent }
    procedure DoInterject;
    { 发送/插话键的高度跟着输入框走（附件条出现时输入框会矮一截） }
    procedure LayoutComposerButtons;
    { 强制退出本轮：丢掉后续事件、立刻放开界面，线程交给孤儿回收 }
    procedure ForceQuitTurn;
    { 插话气泡的「排队中」标记：加 / 去掉（delivered=True 时换成正式正文） }
    function PendingInterjectHint: string;
    procedure MarkInterjectPending(bi: Integer; const txt: string);
    procedure ClearInterjectPending(deliverText: string);
    { 交付一条插话：纯图插话的正文为空，不能走 ClearInterjectPending 的
      「空串 = 全部退回」分支，这里只摘掉队首那条的「排队中」 }
    procedure DeliverInterjectPending(const deliverText: string);
    { 回合结束后，把没来得及消费的插话自动续成下一轮 }
    procedure StartPendingInterjects;
    { 发起一轮对话。返回 False 表示没发出去（上一轮还在收尾 / 没填 Key），
      调用方要据此把草稿留在输入框里 —— 先清空再调用会让人以为消息被吞了 }
    { DrawImages=False 时不画缩略图：插话那条路的图在点「插话」时已经画过 }
    function StartRun(const txt: string; ShowBubble: Boolean = True;
      DrawImages: Boolean = True): Boolean;
    { 定时任务：20 秒看一次表，到点的逐个执行 }
    procedure OnSchedTick(Sender: TObject);
    { 返回空串 = 已提交；否则是一句「为什么没跑」的原因（设置页「立即执行」要显示） }
    function RunSchedTask(i: Integer): string;
    { 所有任务共用的那个固定会话：没有就建一个（**不切换当前会话**），返回它的 ID }
    function EnsureSchedSession: string;
    { 一次定时任务收尾：刷侧栏；只有当用户正看着那个会话、自己也没在跑时才重画对话区 }
    procedure AfterSchedRun;
    procedure DoInputKey(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure DoInputChar(Sender: TObject; var Key: Char);
    procedure DoFormKey(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure DoNewSession(Sender: TObject);
    procedure DoPickSession(const id: string);
    { 会话右键菜单：重命名 / 归档（取消归档）/ 删除 }
    procedure DoSessMenu(const id: string; const ScreenPt: TPoint);
    procedure DoRenameSession(Sender: TObject);
    procedure DoArchiveSession(Sender: TObject);
    procedure DoDeleteSession(Sender: TObject);
    procedure DoToggleArchived(Sender: TObject);
    { 从 Hub 里取一条会话信息（右键菜单要知道当前标题与归档状态） }
    function SessInfoOf(const id: string; out info: TSessionInfo): Boolean;
    { 归档开关那行小字：有多少条归档、现在是不是展开 }
    procedure SyncArchLink(nArch: Integer);
    { 归档条高度按当前字号量（8pt 在 12pt 界面上会被放大成 11pt，18px 装不下） }
    procedure SyncArchBar;
    procedure DoToggleRO(Sender: TObject);
    procedure DoToggleDetail(Sender: TObject);
    { 侧栏隐藏/显示：只改界面，落盘由调用方决定（启动时套用配置不该再写一遍） }
    procedure ApplySidebar(b: Boolean);
    procedure DoToggleSide(Sender: TObject);
    procedure DoClearChat(Sender: TObject);
    { 「+」菜单：添加文件 / 截图 / 添加图片 —— 三个入口都在这里选 }
    procedure DoPlusMenu(Sender: TObject);
    { 选一个/多个本地文件，把绝对路径插到输入框（模型用 read_file 读） }
    procedure DoAddFiles(Sender: TObject);
    { 选图片：同样把路径插到输入框，发送时再由 CollectImages 摘出来当附件 }
    procedure DoAddImages(Sender: TObject);
    { 框选截图 → 存到会话图片目录 → 路径插到输入框，随下一条消息发出去 }
    procedure DoShot(Sender: TObject);
    { 从输入框的文本里挑出「整行就是一个存在的图片文件」的行。
      用户手打、加图按钮、截图按钮三条路最后都汇到这里，
      不用另存一份「待发图片」状态 —— 那样一旦清空输入框就会对不上。 }
    procedure CollectImages(const txt: string; out imgs: TStrArr);
    { 模型能不能看图：决定两个按钮的显隐与提示语 }
    procedure RefreshVisionUI;
    procedure DoPurposePicked(Sender: TObject);
    procedure DoOpenSettings(Sender: TObject);
    { 关于窗口（侧栏底部那行小字） }
    procedure DoOpenAbout(Sender: TObject);
    procedure DoOpenTheme(Sender: TObject);
    { 换配色：改全局色板 → 就地给整棵控件树换色 → 重绘。
      不重建界面，聊天记录、输入框里的草稿都还在。 }
    procedure SetTheme(id: TThemeId);
    procedure SaveThemePref(id: TThemeId);
    procedure DoOpenTools(Sender: TObject);
    procedure DoOpenSkills(Sender: TObject);
    procedure DoOpenMemory(Sender: TObject);
    procedure DoOpenMCP(Sender: TObject);
    procedure DoOpenDir(Sender: TObject);
    procedure DoAskDetail(Sender: TObject);
    procedure DoPickExample(const s: string);
    procedure DoTimer(Sender: TObject);
    procedure DoFlushTimer(Sender: TObject);
    procedure QueueFlush;
    procedure FlushStream;
    { 打开/关闭模态窗口前后调用：冻住界面侧的事件消费，关窗后补播 }
    procedure FreezeUi;
    procedure ThawUi;
    procedure DoCloseForm(Sender: TObject; var CanClose: TCloseAction);
    procedure DoShowForm(Sender: TObject);
    { 工具审批：被 agent 工作线程调过来（内部自己 Synchronize 到主线程） }
    function DoApproveTool(const toolName, argsJSON: string): TApproveDecision;
    { 窗口出来后再查运行环境，别拖慢启动 }
    procedure DoStartupDeps(Data: PtrInt);
    procedure AsyncFlush(Data: PtrInt);
    procedure HandleEvent(const Ev: TWxEvent);
    procedure ResetTurnTiming;
    procedure LayoutStatusBar;
    procedure SampleTokenSpeed;
    procedure UpdateTopThinking;
    procedure UpdateTimingDisplay;
    procedure UpdateSendEnabled;
    procedure DoInputChange(Sender: TObject);
    procedure SetBusy(b: Boolean);
    procedure FitChip(c: TWxChip; const s: string);
  public
    constructor CreateNew(AOwner: TComponent; Dummy: Integer = 0); override;
    destructor Destroy; override;
    { 由后台线程调用：只入队，不碰控件 }
    procedure OnAgentEvent(const Ev: TWxEvent);
    { 设置页「立即执行」：两种任务都真的跑一次（提示词类在后台，设置窗照常用） }
    function RunSchedNow(const taskID: string): string;
  end;

  TRunThread = class(TThread)
  private
    FForm: TMainForm;
    FAgent: TAgent;
    FText: string;
    { 本轮随消息附上的图片路径（来自输入框里的图片行）}
    FImgs: TStrArr;
  protected
    procedure Execute; override;
  public
    constructor CreateRun(f: TMainForm; a: TAgent; const t: string;
      const imgs: TStrArr);
  end;

  { 命令类定时任务：跑一条本机命令。
     放线程里是因为 RunShellCommand 是同步的，遇到慢命令会把整个界面卡住 ——
     那正是这个项目一直在修的那类问题（见 README 37/40 两条）。 }
  TSchedCmdThread = class(TThread)
  private
    FForm: TMainForm;
    { 按任务 ID 定位，不存下标：跑的过程中用户可能在设置页删了 / 改了表，
      回来下标就未必还指同一条了。 }
    FTaskID: string;
    FTitle: string;
    FCmd: string;
    FWorkDir: string;
    FOut: string;
    FErr: string;
    FTimedOut: Boolean;
  protected
    procedure Execute; override;
    procedure Done;          // 回主线程：写进固定会话、落盘
  public
    constructor CreateRun(f: TMainForm; const taskID: string;
      const title, cmd, wd: string);
  end;

  { 提示词类定时任务：在**后台线程**里跑「固定会话」那个 agent。
     与手动发送的区别只有三点 —— 不切会话、不进 FBusy、审批不弹框（SetSilent）。
     流式正文一律丢掉，所以字不会窜进用户正在看的那个对话区；跑完由
     AfterSchedRun 决定要不要重画。 }
  TSchedPromptThread = class(TThread)
  private
    FForm: TMainForm;
    FTaskID: string;
    FAgent: TAgent;
    FText: string;
    FNote: string;
    FFailed: Boolean;
    FSolo: Boolean;                       // 只带本轮：不把该会话的历史一起发出去
  protected
    procedure Sink(const Ev: TWxEvent);   // 跑在后台线程，只写自己的字段
    procedure Execute; override;
    procedure Done;                       // 回主线程：记状态、刷界面
  public
    constructor CreateRun(f: TMainForm; const taskID: string; a: TAgent;
      const t: string; solo: Boolean);
  end;

procedure RunApp(const opt: TWxOptions);

implementation

{ 只取毫秒计数：直接绑 kernel32，避免 uses Windows 与 LCLType 的常量/类型打架 }
function WxTickCount: DWORD; stdcall; external 'kernel32' name 'GetTickCount';

function WxFmtDuration(ms: Integer): string;
begin
  if ms < 1000 then
    Result := IntToStr(ms) + Tr('毫秒', 'ms')
  else
    Result := Format('%.1f', [ms / 1000]) + Tr(' 秒', ' s');
end;

function WxFmtTokens(n: Integer): string;
begin
  if n < 1000 then
    Result := IntToStr(n)
  else
    Result := Format('%.1fK', [n / 1000]);
end;

const
  kText = 'text';
  kReasoning = 'reasoning';
  sideW = 245;         // 侧栏宽度（会话标题与按钮都要放得下；可整体隐藏，见 FTbSide）
  navH = 30;
  navGap = 4;
  footH = 124;
  topH = 42;
  toolbarH = 34;
  statusH = 22;

var
  GBootApp: TWxApp;

{ 开发期诊断：WXD_PERF=1 时把主线程的关键动作记到 exe 同目录 perf.log，
   用来定位「界面卡住」到底卡在哪一步。正式运行不设这个变量就没有开销。 }
procedure PerfNote(const s: string);
var
  f: TextFile;
  p: string;
begin
  if GetEnvironmentVariable('WXD_PERF') = '' then
    Exit;
  p := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'perf.log';
  try
    AssignFile(f, p);
    if FileExists(p) then
      Append(f)
    else
      Rewrite(f);
    WriteLn(f, FormatDateTime('hh:nn:ss.zzz', Now), ' ', s);
    CloseFile(f);
  except
  end;
end;

function ImeComposing(hWnd_: HWND): Boolean;
var
  ctx: Cardinal;
begin
  Result := False;
  ctx := ImmGetContext(hWnd_);
  if ctx = 0 then
    Exit;
  try
    Result := ImmGetCompositionStringW(ctx, cGCS_COMPSTR, nil, 0) > 0;
  finally
    ImmReleaseContext(hWnd_, ctx);
  end;
end;

{ =========================================================
   后台线程
   ========================================================= }

constructor TRunThread.CreateRun(f: TMainForm; a: TAgent; const t: string;
  const imgs: TStrArr);
begin
  FForm := f;
  FAgent := a;
  FText := t;
  FImgs := imgs;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TRunThread.Execute;
begin
  try
    FAgent.Run(FText, @FForm.OnAgentEvent, FImgs);
  except
    on E: Exception do
      FForm.OnAgentEvent(EventErr(Tr('后台线程异常：', 'Background thread error: ') + E.Message));
  end;
end;

{ =========================================================
   TAboutLink
   ========================================================= }

procedure TAboutLink.MouseEnter;
begin
  Font.Color := clText;
end;

procedure TAboutLink.MouseLeave;
begin
  Font.Color := clMuted;
end;

{ =========================================================
   TSideBrand
   ========================================================= }

constructor TSideBrand.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FTag := Tr('DOS · VBS · 网页', 'DOS · VBS · Web');
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := True;
  Height := 48;
end;

procedure TSideBrand.Paint;
var
  r: TRect;
begin
  FillBox(Canvas, ClientRect, clSide);
  r := Rect(12, 10, 40, 38);
  FillRound(Canvas, r, 8, clAccent);
  // 方块里放 W（跟 icon.ico 一致）：矢量画，28px 下也不会糊成一团
  DrawBrandW(Canvas, r, clWhite);

  SetUiFont(Canvas.Font, 10, True);
  Canvas.Font.Color := clText;
  Canvas.TextOut(48, 9, 'WZXP');

  SetUiFont(Canvas.Font, 8);
  Canvas.Font.Color := clMuted;
  Canvas.TextOut(48, 27, FTag);
end;

{ =========================================================
   TInputBox
   ========================================================= }

constructor TInputBox.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := True;
  FMemo := TMemo.Create(Self);
  FMemo.Parent := Self;
  FMemo.Align := alClient;
  FMemo.BorderSpacing.Left := 10;
  FMemo.BorderSpacing.Right := 10;
  FMemo.BorderSpacing.Top := 7;
  FMemo.BorderSpacing.Bottom := 7;
  FMemo.BorderStyle := bsNone;
  FMemo.Color := clPanel2;
  FMemo.Font.Color := clText;
  SetUiFont(FMemo.Font, 10);
  FMemo.ScrollBars := ssAutoVertical;
  FMemo.WordWrap := True;
  FMemo.OnEnter := @MemoEnter;
  FMemo.OnExit := @MemoExit;
end;

procedure TInputBox.MemoEnter(Sender: TObject);
begin
  FFocused := True;
  Invalidate;
end;

procedure TInputBox.MemoExit(Sender: TObject);
begin
  FFocused := False;
  Invalidate;
end;

procedure TInputBox.Paint;
var
  r: TRect;
  bd: TColor;
begin
  r := ClientRect;
  FillRound(Canvas, r, 9, clPanel2);
  if FFocused then
    bd := clAccent
  else
    bd := clBorder2;
  StrokeRound(Canvas, r, 9, bd);
end;

{ =========================================================
   TSideFoot
   ========================================================= }

constructor TSideFoot.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := True;
  FModel := '-';
  FOs := '-';
  FSkills := Tr('技能 0', 'Skills 0');
  FMemo := Tr('记忆 0', 'Mem 0');
  FTokUsed := 0;
  FTokCap := 0;
  FCtxUsed := 0;
  FCtxUsable := 0;
  FCtxPct := 0;
  FCachePct := UsageUnknown;
  FCacheHit := 0;
  FCachePrompt := 0;
  FModelH := 17;
  FRowH := 15;
  FBarAdv := 10;
end;

{ 行距跟着字号走：字高 + 2px 透气，比原来写死的 15 在 9pt 下只多 2px，
  到 12pt 就是 22px（字高 20），不会再压到一起。 }
procedure TSideFoot.SyncMetrics;
var
  hMono, hUI, need: Integer;
begin
  SetMonoFont(Canvas.Font, 9);
  hMono := Canvas.TextHeight('国Ag');
  SetUiFont(Canvas.Font, 8);
  hUI := Canvas.TextHeight('国Ag');
  FModelH := hMono + 3;
  FRowH := hUI + 2;
  FBarAdv := 4 + 5;
  { 6 上边距 + 模型行 + 五行文字（系统 / 用量 / 上下文 / 缓存 / 技能·记忆）
    + 两条进度条 + 6 底边距 }
  need := 6 + FModelH + FRowH * 5 + FBarAdv * 2 + 6;
  if Height <> need then
    Height := need;
  Invalidate;
end;

procedure TSideFoot.SetData(const aModel, aOs: string; const aUsage: TUsage;
  aTokCap: Integer; aCtxUsed, aCtxUsable, aCtxPct: Integer;
  const aSkills, aMemo: string);
begin
  FModel := aModel;
  FOs := aOs;
  FTokUsed := aUsage.TotalTokens;
  FTokCap := aTokCap;
  FCtxUsed := aCtxUsed;
  FCtxUsable := aCtxUsable;
  FCtxPct := aCtxPct;
  FCachePct := UsageCacheRate(aUsage, FCacheHit, FCachePrompt);
  FSkills := aSkills;
  FMemo := aMemo;
  Invalidate;
end;

procedure TSideFoot.Paint;
var
  y, barW: Integer;
  tp: Integer;

  { 4px 圆角进度条（网页是这么画的），画完把 y 往下推 }
  procedure Bar(pct: Integer);
  var
    f: Integer;
  begin
    FillRound(Canvas, Rect(12, y, 12 + barW, y + 4), 2, clBorder);
    f := barW * pct div 100;
    if f > barW then
      f := barW;
    if f > 0 then
    begin
      if pct >= 90 then
        FillRound(Canvas, Rect(12, y, 12 + f, y + 4), 2, clErr)
      else if pct >= 70 then
        FillRound(Canvas, Rect(12, y, 12 + f, y + 4), 2, clWarn)
      else
        FillRound(Canvas, Rect(12, y, 12 + f, y + 4), 2, clAccent);
    end;
    Inc(y, FBarAdv);
    // FillRound 会把 Brush 设成实心，不还原的话下一行文字带一块底色
    Canvas.Brush.Style := bsClear;
  end;

  { 左标签 + 右数值，同一行。侧栏收到 260 后，12pt 下这两段几乎要碰上，
    所以左标签按右数值的起点截断 —— 宁可少显示一个字，也不让两边糊在一起。 }
  procedure Row(const left, right: string);
  var
    w, lw, xr: Integer;
  begin
    Canvas.Brush.Style := bsClear;
    xr := -1;
    if right <> '' then
    begin
      w := Canvas.TextWidth(right);
      xr := sideW - 12 - w;
    end;
    Canvas.Font.Color := clMuted;
    if xr < 0 then
      Canvas.TextOut(12, y, left)
    else
    begin
      lw := xr - 12 - 6;
      if lw < 1 then
        lw := 1;                      // Ellipsize 对 <= 0 会原样返回，反而压字
      Canvas.TextOut(12, y, Ellipsize(Canvas, left, lw));
    end;
    if xr >= 0 then
    begin
      Canvas.Font.Color := clDim;
      Canvas.TextOut(xr, y, right);
    end;
    Inc(y, FRowH);
  end;

  function PctOf(used, cap: Integer): Integer;
  var
    q: Int64;
  begin
    Result := 0;
    if cap <= 0 then
      Exit;
    { used 是本会话累计 token，可达千万级：used*100 会溢出 32 位 Integer
      （如 21852155*100 = 2185215500 > 2147483647），算出负数百分比。先转 Int64。 }
    q := Int64(used) * 100 div cap;
    if q < 0 then
      q := 0;
    if q > High(Integer) then
      q := High(Integer);
    Result := Integer(q);   // 按实际比例显示，进度条本身画时再封顶
  end;

begin
  FillBox(Canvas, ClientRect, clSide);
  barW := sideW - 24;
  y := 6;

  SetMonoFont(Canvas.Font, 9);
  Canvas.Font.Color := clText2;
  Canvas.Brush.Style := bsClear;
  Canvas.TextOut(12, y, Ellipsize(Canvas, FModel, sideW - 24));
  Inc(y, FModelH);

  SetUiFont(Canvas.Font, 8);
  Canvas.Font.Color := clMuted;
  Canvas.TextOut(12, y, Ellipsize(Canvas, FOs, sideW - 24));
  Inc(y, FRowH);

  { token 用量：本会话累计 / 「对话 token 最大上限」 }
  SetUiFont(Canvas.Font, 8);
  tp := PctOf(FTokUsed, FTokCap);
  if FTokCap > 0 then
    Row(Format(Tr('用量 %d%%', 'Tokens %d%%'), [tp]),
      Format('%s / %s', [GroupDigits(FTokUsed), GroupDigits(FTokCap)]))
  else
    Row(Tr('用量', 'Tokens'), Format('%s tok', [GroupDigits(FTokUsed)]));
  Bar(tp);

  { 上下文占用：当前上下文 / 可用预算 }
  Row(Format(Tr('上下文 %d%%', 'Context %d%%'), [FCtxPct]),
    Format('%s / %s', [GroupDigits(FCtxUsed), GroupDigits(FCtxUsable)]));
  Bar(FCtxPct);

  { 缓存命中率：接口不给缓存字段时明确写「没提供」，别把它显示成 0% }
  if FCachePct < 0 then
    Row(Tr('缓存命中', 'Cache hit'), Tr('接口未提供', 'Not reported'))
  else
    Row(Format(Tr('缓存命中 %d%%', 'Cache hit %d%%'), [FCachePct]),
      Format('%s / %s', [GroupDigits(FCacheHit), GroupDigits(FCachePrompt)]));

  Canvas.Brush.Style := bsClear;
  Canvas.Font.Color := clMuted;
  Canvas.TextOut(12, y, Ellipsize(Canvas, FSkills + ' · ' + FMemo, sideW - 24));
end;

{ =========================================================
   TSessionList
   ========================================================= }

const
  cSessItemH = 46;
  cSessPadX = 6;

constructor TSessionList.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := True;
  TabStop := False;
  FHover := -1;
  FTop := 0;
  Color := clSide;
  FItemH := cSessItemH;
  FTitleH := 17;
  { 忙标志的转动：只在有任务时开 }
  FSpinTimer := TTimer.Create(Self);
  FSpinTimer.Interval := 90;
  FSpinTimer.Enabled := False;
  FSpinTimer.OnTimer := @SpinTick;
end;

{ 46 高、标题 5、副行 24 这套数是在 9pt 下量的；字号放大后按实测字高重算，
  不然两行会压在一起。46 留作下限，字号调小不会把行挤扁。 }
procedure TSessionList.SetBusyID(const id: string);
begin
  if FRunID = id then
    Exit;
  FRunID := id;
  { 只有真有任务时才转：空闲时不该有空转的定时器 }
  if FSpinTimer <> nil then
    FSpinTimer.Enabled := id <> '';
  Invalidate;
end;

{ 忙标志每 90ms 转 40 度：够顺，又不至于频繁重画整列 }
procedure TSessionList.SpinTick(Sender: TObject);
begin
  if FRunID = '' then
    Exit;
  { 顺时针转：角度递减。GDI 的 Arc 本身是逆时针画的，所以靠角度往回走来
    把「缺口」的移动方向转成顺时针 —— 看起来就是常见的加载转圈 }
  Dec(FSpin, 40);
  if FSpin < 0 then
    Inc(FSpin, 360);
  Invalidate;
end;

procedure TSessionList.SyncMetrics;
var
  hTitle, hMeta: Integer;
begin
  SetUiFont(Canvas.Font, 9, True);
  hTitle := Canvas.TextHeight('国Ag');
  SetUiFont(Canvas.Font, 8);
  hMeta := Canvas.TextHeight('国Ag');
  FTitleH := hTitle;
  FItemH := 5 + hTitle + 2 + hMeta + 4;
  if FItemH < cSessItemH then
    FItemH := cSessItemH;
  SetTop(FTop);
  ScrollToActive;
  Invalidate;
end;

function TSessionList.ContentH: Integer;
begin
  Result := Length(FItems) * FItemH;
end;

procedure TSessionList.SetTop(v: Integer);
var
  maxTop: Integer;
begin
  maxTop := ContentH - ClientHeight;
  if maxTop < 0 then
    maxTop := 0;
  if v > maxTop then
    v := maxTop;
  if v < 0 then
    v := 0;
  if v <> FTop then
  begin
    FTop := v;
    Invalidate;
  end;
end;

function TSessionList.IndexAt(Y: Integer): Integer;
begin
  Result := (Y + FTop) div FItemH;
  if (Result < 0) or (Result > High(FItems)) then
    Result := -1;
end;

procedure TSessionList.SetData(const a: TSessionInfoArr);
begin
  FItems := a;
  if FHover > High(FItems) then
    FHover := -1;
  SetTop(FTop);
  ScrollToActive;
  Invalidate;
end;

{ 切到别的会话时，把它滚进可见范围（网页版也是这样） }
procedure TSessionList.ScrollToActive;
var
  i, y: Integer;
begin
  for i := 0 to High(FItems) do
    if FItems[i].Active then
    begin
      y := i * FItemH;
      if y < FTop then
        SetTop(y)
      else if y + FItemH > FTop + ClientHeight then
        SetTop(y + FItemH - ClientHeight);
      Exit;
    end;
end;

procedure TSessionList.Paint;
var
  i, y, x0, x1, cy, barH: Integer;
  spx, spy, spr: Integer;
  ang: Double;
  r: TRect;
  t1, meta: string;
  act: Boolean;
  ink: TColor;
begin
  FillBox(Canvas, ClientRect, clSide);

  if Length(FItems) = 0 then
  begin
    SetUiFont(Canvas.Font, 9);
    Canvas.Font.Color := clMuted;
    Canvas.Brush.Style := bsClear;
    Canvas.TextOut(cSessPadX + 4, 10, Tr('还没有会话', 'No conversations yet'));
    Exit;
  end;

  x0 := cSessPadX;
  x1 := ClientWidth - cSessPadX;
  for i := 0 to High(FItems) do
  begin
    y := i * FItemH - FTop;
    if (y > ClientHeight) or (y + FItemH < 0) then
      Continue;
    act := FItems[i].Active;
    r := Rect(x0, y + 2, x1, y + FItemH - 2);

    // 选中项：圆角底 + 左侧强调色竖条（对应 .sitem.on）
    if act then
      FillRound(Canvas, r, 7, clSel)
    else if i = FHover then
      FillRound(Canvas, r, 7, clHover);

    if act then
      FillRound(Canvas, Rect(r.Left + 3, r.Top + 9, r.Left + 6, r.Bottom - 9), 2, clSelBar);

    { 选中底是主题色兑出来的：浅主题是淡紫（#EAE6FE），深主题是深灰（#242A33）。
      原来标题写死白色，浅主题下就是白字贴淡紫底，基本看不见。改成按底色算墨色。 }
    ink := InkOn(clSel);

    // 标题
    t1 := FItems[i].Title;
    if Trim(t1) = '' then
      t1 := Tr('（新对话）', '(new chat)');
    SetUiFont(Canvas.Font, 9, True);
    if act then
      Canvas.Font.Color := ink
    else if FItems[i].Archived then
      Canvas.Font.Color := clMuted      // 归档项退一档，跟活动会话一眼分得开
    else
      Canvas.Font.Color := clText;
    Canvas.Brush.Style := bsClear;
    Canvas.TextOut(r.Left + 13, r.Top + 5,
      Ellipsize(Canvas, t1, r.Right - r.Left - 40));

    { 运行中标记：右上角一个回转的忙标志（3/4 圆弧，每 90ms 转 40 度）。
      高亮项与运行项可能不是同一个（旁看别的会话时），所以它跟着 FRunID 走。 }
    if (FRunID <> '') and (FItems[i].ID = FRunID) then
    begin
      spx := r.Right - 11;
      spy := r.Top + 14;
      spr := 5;
      ang := DegToRad(FSpin);
      Canvas.Brush.Style := bsClear;
      Canvas.Pen.Style := psSolid;
      Canvas.Pen.Color := clAccent;
      Canvas.Pen.Width := 2;
      Canvas.Arc(spx - spr, spy - spr, spx + spr, spy + spr,
        spx + Round(spr * Cos(ang)), spy - Round(spr * Sin(ang)),
        spx + Round(spr * Cos(ang + 1.5 * Pi)), spy - Round(spr * Sin(ang + 1.5 * Pi)));
      Canvas.Pen.Width := 1;
      Canvas.Brush.Style := bsClear;
    end;

    // 副行：目录 · N 轮 · 摘要
    meta := Format(Tr('%s · %d 轮', '%s · %d turns'), [FItems[i].WorkDirName, FItems[i].Turns]);
    if FItems[i].Memos > 0 then
      meta := meta + Format(Tr(' · 摘要 %d', ' · notes %d'), [FItems[i].Memos]);
    if FItems[i].Archived then
      meta := meta + Tr(' · 已归档', ' · archived');
    SetUiFont(Canvas.Font, 8);
    { 副行要比标题弱一档又不能糊：往选中底的方向兑 30%，
      浅主题 (34,34,43)→(94,93,106) 对淡紫底约 6.6:1，深主题 白→(190,191,194) 也够亮 }
    if act then
      Canvas.Font.Color := MixColor(ink, clSel, 30)
    else
      Canvas.Font.Color := clMuted;
    Canvas.Brush.Style := bsClear;
    Canvas.TextOut(r.Left + 13, r.Top + 5 + FTitleH + 2,
      Ellipsize(Canvas, meta, r.Right - r.Left - 24));
  end;

  // 内容超长时右侧画一根细滚动条（原生 ListBox 的滚动条在深色底上太扎眼）
  if ContentH > ClientHeight then
  begin
    barH := ClientHeight * ClientHeight div ContentH;
    if barH < 24 then
      barH := 24;
    cy := FTop * (ClientHeight - barH) div (ContentH - ClientHeight) + 0;
    FillRound(Canvas, Rect(ClientWidth - 4, cy, ClientWidth - 2, cy + barH), 1, clBorder2);
  end;
end;

procedure TSessionList.Resize;
begin
  inherited Resize;
  SetTop(FTop);
  ScrollToActive;
end;

procedure TSessionList.MouseMove(Shift: TShiftState; X, Y: Integer);
var
  i: Integer;
begin
  inherited MouseMove(Shift, X, Y);
  i := IndexAt(Y);
  if i <> FHover then
  begin
    FHover := i;
    Invalidate;
  end;
end;

procedure TSessionList.MouseDown(Button: TMouseButton; Shift: TShiftState;
  X, Y: Integer);
var
  i: Integer;
begin
  inherited MouseDown(Button, Shift, X, Y);
  i := IndexAt(Y);
  if (i < 0) or (i > High(FItems)) then
    Exit;
  { 右键只弹菜单、不切会话：删/改名/归档别的会话时，当前正在看的那个
    不该被顺手切走 }
  if Button = mbRight then
  begin
    FHover := i;
    Invalidate;
    if Assigned(FOnMenu) then
      FOnMenu(FItems[i].ID, ClientToScreen(Point(X, Y)));
    Exit;
  end;
  if Button <> mbLeft then
    Exit;
  if FItems[i].Active then
    Exit;
  if Assigned(FOnPick) then
    FOnPick(FItems[i].ID);
end;

function TSessionList.DoMouseWheel(Shift: TShiftState; WheelDelta: Integer;
  MousePos: TPoint): Boolean;
var
  step: Integer;
begin
  Result := inherited DoMouseWheel(Shift, WheelDelta, MousePos);
  step := FItemH * 2;
  if WheelDelta > 0 then
    SetTop(FTop - step)
  else if WheelDelta < 0 then
    SetTop(FTop + step);
  Result := True;
end;

{ =========================================================
   构造与布局
   ========================================================= }

constructor TMainForm.CreateNew(AOwner: TComponent; Dummy: Integer);
begin
  inherited CreateNew(AOwner, Dummy);
  FOldWndProc := WindowProc;
  WindowProc := @RestoreMessageProc;
  if GBootApp = nil then
    raise Exception.Create('TMainForm 需要先设置 GBootApp');
  InitWith(GBootApp);
end;

destructor TMainForm.Destroy;
var
  i: Integer;
begin
  // 队列里可能还压着没处理的事件指针，关窗体时一并回收
  if FLock <> nil then
  begin
    FLock.Enter;
    try
      if FEvents <> nil then
      begin
        for i := 0 to FEvents.Count - 1 do
          Dispose(PWxEvent(FEvents[i]));
        FEvents.Clear;
      end;
      if FDeferred <> nil then
      begin
        for i := 0 to FDeferred.Count - 1 do
          Dispose(PWxEvent(FDeferred[i]));
        FDeferred.Clear;
      end;
    finally
      FLock.Leave;
    end;
    FreeAndNil(FEvents);
    FreeAndNil(FDeferred);
    FreeAndNil(FLock);
  end;
  FreeAndNil(FMeas);
  FreeAndNil(FInterjectBlocks);
  inherited Destroy;
end;

procedure TMainForm.InitWith(app: TWxApp);
var
  schedErr: string;
begin
  FApp := app;
  // 审批弹框的实现挂在 Hub 上，Hub 再转给每个会话的 agent
  FApp.Hub.OnApprove := @DoApproveTool;
  FLock := SyncObjs.TCriticalSection.Create;
  FEvents := TList.Create;
  FDeferred := TList.Create;
  FStopHard := False;
  FAbortedTid := 0;
  FInterjectBlocks := TStringList.Create;
  FUIFrozen := False;
  FPending := 0;
  FDetail := False;
  FBusy := False;
  FLastTool := -1;
  FReasonIdx := -1;
  FMeas := TBitmap.Create;
  FMeas.SetSize(8, 8);
  { 会话右键菜单：对象建一次就够，弹出前重建菜单项（见 DoSessMenu 的注释） }
  FShowArchived := False;
  FMenu := TPopupMenu.Create(Self);
  // 配置文件里记着上次用的风格，先把色板定下来再建控件，否则建出来还是默认色
  ApplyTheme(ThemeFromKey(FApp.Cfg.Theme));
  // 字体同理：先把字体名与基准字号写进 wxtheme 的全局变量，后面 SetUiFont
  // 建控件时才会用上；wxdraw 的排版字体也在这里一并重建
  ApplyFontSettings(FApp.Cfg.UiFont, FApp.Cfg.MonoFont,
    FApp.Cfg.UiFontSize, FApp.Cfg.ChatFontSize);
  FThemeAtOpen := CurrentThemeId;
  FShownTheme := CurrentThemeId;
  Name := 'MainForm';
  Caption := 'WZXP  ' + versionText;
  Constraints.MinWidth := 860;
  Constraints.MinHeight := 580;
  FitToWorkArea;
  StyleForm(Self);
  BuildUI;
  { 侧栏开合是记在配置里的界面偏好：上次收起的话，这次启动就还是收起的。
    这里只套用、不落盘（用户没动过就别去改写文件）。 }
  if FApp.Cfg.SidebarVisible.Set_ and (not FApp.Cfg.SidebarVisible.Val) then
    ApplySidebar(False);
  RefreshSessions;
  RefreshState;
  RefreshPurpose;
  // 欢迎页由 FChat 自己画，这里只把启动警告摆成一条提示
  if FApp.Warning <> '' then
    FChat.AddNotice('! ' + FApp.Warning);
  RenderHistory;
  { 定时任务：表存在 <memory-root>/schedule.json。读失败不弹框 ——
    坏文件原样留着让用户在设置页里修，这边退回空表继续跑，不影响其它功能。 }
  FSched := TScheduleStore.Create(FApp.Mem.Root);
  // 挂到 app 上，设置页借同一个对象（各拿一份副本会把 session_id 写回去覆盖）
  FApp.Sched := FSched;
  FApp.OnRunSched := @RunSchedNow;
  FSchedCmd := nil;
  FSchedPrompt := nil;
  if not FSched.Load(schedErr) then
    FChat.AddNotice('! ' + schedErr);
  FSchedTimer := TTimer.Create(Self);
  FSchedTimer.Interval := 20000;   // 20 秒；任务最细只支持到分钟，够用
  FSchedTimer.OnTimer := @OnSchedTick;
  FSchedTimer.Enabled := True;
  FApp.StartMCPAsync;
end;

procedure TMainForm.FitToWorkArea;
var
  wa: TRect;
  w, h: Integer;
begin
  wa := Screen.WorkAreaRect;
  w := 1120;
  h := 760;
  if w > wa.Right - wa.Left - 20 then
    w := wa.Right - wa.Left - 20;
  if h > wa.Bottom - wa.Top - 20 then
    h := wa.Bottom - wa.Top - 20;
  SetBounds(wa.Left + (wa.Right - wa.Left - w) div 2,
    wa.Top + (wa.Bottom - wa.Top - h) div 2, w, h);
end;

procedure TMainForm.BuildUI;
begin
  { 对齐顺序：alTop → alBottom → alLeft → alRight → alClient（LCL 固定）。
    FSide(alLeft) 直接挂窗体，高度贯通到窗口底边；对话流与输入区放进
    FWorkArea(alClient)，它天然被侧栏挤到右侧。这样输入区的 alBottom
    只占右侧宽度，不会再盖住侧栏下方那一截。 }
  FWorkArea := TPanel.Create(Self);
  FWorkArea.Parent := Self;
  FWorkArea.Align := alClient;
  FWorkArea.BevelOuter := bvNone;
  FWorkArea.Color := clBg;

  BuildSidebar;
  BuildComposer;
  BuildTopbar;
  BuildTranscript;
  BuildStatusbar;
  BuildTray;
  OnClose := @DoCloseForm;
  // 对话区是自绘控件，没有原生选区；Ctrl+C 交给窗体先看一眼有没有选中文字
  KeyPreview := True;
  OnKeyDown := @DoFormKey;
  // 窗口还没 Show 时 SetFocus 会抛「不能聚焦不可见控件」，放到 OnShow 里
  OnShow := @DoShowForm;
end;

{ 任务栏托盘：默认不显示，关窗且「关窗后继续运行」勾选时才现身。
  图标沿用 Application.Icon（RunApp 里已从 MAINICON 资源载入）。 }
procedure TMainForm.BuildTray;
begin
  FTrayMenu := TPopupMenu.Create(Self);

  FTrayRestore := TMenuItem.Create(FTrayMenu);
  FTrayRestore.Caption := Tr('显示主窗口', 'Show window');
  FTrayRestore.OnClick := @DoTrayClick;
  FTrayMenu.Items.Add(FTrayRestore);

  FTrayExit := TMenuItem.Create(FTrayMenu);
  FTrayExit.Caption := Tr('退出', 'Exit');
  FTrayExit.OnClick := @DoTrayExit;
  FTrayMenu.Items.Add(FTrayExit);

  FTray := TTrayIcon.Create(Self);
  if Application.Icon <> nil then
    FTray.Icon.Assign(Application.Icon);
  FTray.Hint := 'WZXP  ' + versionText;
  FTray.PopUpMenu := FTrayMenu;
  FTray.OnClick := @DoTrayClick;
  FTray.OnDblClick := @DoTrayDblClick;
  FTray.Visible := False;
end;

{ 从托盘恢复：显示并置于前台。关窗时 FTimer 没停、线程还在跑，直接显示即可。 }
procedure TMainForm.RestoreFromTray;
begin
  Show;
  WindowState := wsNormal;
  BringToFront;
  FTray.Visible := False;
end;

procedure TMainForm.RestoreMessageProc(var Message: TLMessage);
var
  mid: Cardinal;
begin
  mid := WzxRestoreMessage;
  if (mid <> 0) and (Message.Msg = mid) then
  begin
    RestoreFromTray;
    Message.Result := 1;
    Exit;
  end;
  FOldWndProc(Message);
end;

procedure TMainForm.DoTrayClick(Sender: TObject);
begin
  RestoreFromTray;
end;

procedure TMainForm.DoTrayDblClick(Sender: TObject);
begin
  RestoreFromTray;
end;

{ 托盘「退出」：这是真正的退出，绕过「关窗继续跑」设置。
  置 FTrayForceExit 让 DoCloseForm 这次走完整清理流程。 }
procedure TMainForm.DoTrayExit(Sender: TObject);
begin
  FTrayForceExit := True;
  if FTray <> nil then
    FTray.Visible := False;
  Close;
end;

procedure TMainForm.BuildSidebar;
var
  y: Integer;
begin
  FSide := TPanel.Create(Self);
  FSide.Parent := Self;
  FSide.Align := alLeft;
  FSide.Width := sideW;
  FSide.BevelOuter := bvNone;
  FSide.Color := clSide;

  // 右侧 1px 分隔线
  with TPanel.Create(FSide) do
  begin
    Parent := FSide;
    Align := alRight;
    Width := 1;
    BevelOuter := bvNone;
    Color := clBorder;
  end;

  // 底部状态区先建（alBottom），列表再 alClient 吃剩下的
  FSideFoot := TSideFoot.Create(FSide);
  FSideFoot.Parent := FSide;
  FSideFoot.Align := alBottom;
  FSideFoot.Height := footH;

  { 归档开关：紧贴状态区上方的一条 18px 细条，没有归档项时整条隐藏。
    在 FSideFoot 之后建，alBottom 就排在它上面（LCL 按创建顺序从底往上码）。 }
  FArchBar := TPanel.Create(FSide);
  FArchBar.Parent := FSide;
  FArchBar.Align := alBottom;
  FArchBar.Height := 18;
  FArchBar.BevelOuter := bvNone;
  FArchBar.Color := clSide;
  FArchBar.Visible := False;

  FArchLink := TAboutLink.Create(FArchBar);
  FArchLink.Parent := FArchBar;
  FArchLink.SetBounds(12, 0, sideW - 24, 18);
  SetUiFont(FArchLink.Font, 8);
  FArchLink.Font.Color := clDim;
  FArchLink.Caption := '';
  FArchLink.Cursor := crHandPoint;
  FArchLink.OnClick := @DoToggleArchived;
  FArchLink.Canvas.Font.Assign(FArchLink.Font);

  // 头部（品牌 + 入口）单独一条 alTop，否则会被 alClient 的列表盖住
  FSideHead := TPanel.Create(FSide);
  FSideHead.Parent := FSide;
  FSideHead.Align := alTop;
  FSideHead.Height := 132;          // 品牌 48 + 新对话 + 设置，底边 122 + 10 余量
  FSideHead.BevelOuter := bvNone;
  FSideHead.Color := clSide;

  FSideBrand := TSideBrand.Create(FSideHead);
  FSideBrand.Parent := FSideHead;
  FSideBrand.SetBounds(0, 4, sideW, 48);

  { 「关于」：8pt 灰字，右对齐，跟「DOS · VBS · 网页」同一行（品牌块第二行，y=27 起）。
    刻意不做成按钮 —— 它一天最多点一次，做成亮色按钮只会跟「新对话 / 设置」抢注意力。
    悬停时变成正文色，点一下弹关于窗口。 }
  FAboutLink := TAboutLink.Create(FSideHead);
  FAboutLink.Parent := FSideHead;
  { 对齐办法：TWxText 在控件内部把文字垂直居中（y = Top + (Height - 字高) div 2），
    所以把 **控件高度设成字高本身**，那个偏移就恒等于 0，文字顶正好落在 Top 上。
    品牌块是 SetBounds(0, 4, ...)，里面那行字是 Canvas.TextOut(48, 27)，换算到
    FSideHead 坐标就是 4+27 = 31 —— 所以 Top 取 31（少算那 4px 就会高一行字）。
    这样两者顶边严格对齐，字体度量或 DPI 变了也不会跑偏。 }
  FAboutLink.SetBounds(sideW - 12 - 52, 31, 52, 16);
  FAboutLink.Caption := Tr('关于', 'About');
  SetUiFont(FAboutLink.Font, 8);
  FAboutLink.Font.Color := clMuted;
  FAboutLink.Alignment := taRightJustify;
  FAboutLink.Cursor := crHandPoint;
  FAboutLink.ShowHint := True;
  FAboutLink.Hint := Tr('关于 WZXP：这个软件是干什么的', 'About WZXP');
  FAboutLink.OnClick := @DoOpenAbout;
  FAboutLink.Canvas.Font.Assign(FAboutLink.Font);
  FAboutLink.Height := FAboutLink.Canvas.TextHeight('国Ag');

  // 侧栏只留两个入口：新对话、设置。风格/工具/技能/记忆/MCP/工作目录
  // 都在设置对话框里的页签上（侧栏再排一遍纯属重复，还把会话列表挤没了）。
  y := 58;
  FNavNew := NewButton(FSideHead, Tr('+  新对话', '+  New chat'), 10, y, sideW - 20, navH, @DoNewSession);
  FNavNew.Accent := True;
  FNavNew.LeftAlign := True;
  Inc(y, navH + navGap);
  FNavSet := NewButton(FSideHead, Tr('设置', 'Settings'), 10, y, sideW - 20, navH, @DoOpenSettings);
  FNavSet.LeftAlign := True;

  FSessionList := TSessionList.Create(FSide);
  FSessionList.Parent := FSide;
  FSessionList.Align := alClient;
  FSessionList.BorderSpacing.Left := 4;
  FSessionList.BorderSpacing.Right := 4;
  FSessionList.BorderSpacing.Top := 4;
  FSessionList.OnPick := @DoPickSession;
  FSessionList.OnMenu := @DoSessMenu;
  { 行高按当前字号量一遍（此时控件已有画布，量的就是真字高）。
    界面上限 12pt 时 9pt 会放大成 12pt，写死 46 会把标题和副行压到一起。 }
  FSideFoot.SyncMetrics;
  FSessionList.SyncMetrics;
  SyncArchBar;
end;

procedure TMainForm.BuildTopbar;
begin
  FTop := TPanel.Create(Self);
  FTop.Parent := Self;
  FTop.Align := alTop;
  FTop.Height := topH;
  FTop.BevelOuter := bvNone;
  FTop.Color := clPanel;

  with TPanel.Create(FTop) do
  begin
    Parent := FTop;
    Align := alBottom;
    Height := 1;
    BevelOuter := bvNone;
    Color := clBorder;
  end;

  { 侧栏折叠按钮：最左边那 30px。侧栏一收，主区凭空多出 245px，
    看长回答、宽表格、工具输出时比拖窗口边方便。 }
  FTbSide := NewButton(FTop, '«', 8, 8, 30, 26, @DoToggleSide);
  FTbSide.ShowHint := True;
  FTbSide.Hint := Tr('隐藏侧栏（Ctrl+B）', 'Hide sidebar (Ctrl+B)');

  { 顶栏其余控件整体右移 34px，给折叠按钮让位 }
  FChipModel := NewChip(FTop, '-', 46, 9, 170, 24);
  SetMonoFont(FChipModel.Font, 8);

  FChipRO := NewChip(FTop, Tr('只读', 'RO'), 224, 9, 54, 24);
  FChipRO.Font.Color := clROText;
  FChipRO.TextColor := clROText;
  FChipRO.BgColor := clROBg;
  FChipRO.BorderColor := clROBorder;
  FChipRO.Visible := False;

  FChipDir := NewChip(FTop, Tr('目录 -', 'Folder -'), 284, 9, 250, 24);
  FChipDir.Clickable := True;
  FChipDir.OnClick := @DoOpenDir;

  FPurposeLbl := NewLabel(FTop, Tr('工作目的', 'Purpose'), 546, 14, clMuted);
  SetUiFont(FPurposeLbl.Font, 8);

  FPurpose := TWxSelect.Create(FTop);
  FPurpose.Parent := FTop;
  FPurpose.SetBounds(600, 9, 200, 24);
  FPurpose.OnPick := @DoPurposePicked;

  FTopStatus := NewText(FTop, Tr('就绪', 'Ready'), 814, 14, 200, 16, clDim);
  FTopStatus.Anchors := [akTop, akRight];
  FTopStatus.Alignment := taRightJustify;
end;

procedure TMainForm.BuildTranscript;
begin
  // 不再用 TScrollBox：Win32 原生滚动条在深色界面里是一条亮白条，
  // 而且没法改颜色。滚动交给 TChatView 自己做（滚轮 + 右侧细条拖拽）。
  FChat := TChatView.Create(FWorkArea);
  FChat.Parent := FWorkArea;
  FChat.Align := alClient;
  FChat.OnPickExample := @DoPickExample;
  FChat.OnAskDetail := @DoAskDetail;
  FChat.OnChoice := @DoChatChoice;   // 点了模型给的选项
  FChat.OnChoiceOther := @DoChatChoiceOther;   // 点了「其他（自己输入）」
end;

procedure TMainForm.SyncStatusBar;
var
  hTxt, need: Integer;
begin
  if FStatusLabel = nil then
    Exit;
  hTxt := FStatusLabel.Canvas.TextHeight('国Ag');
  need := hTxt + 6;
  if need < statusH then
    need := statusH;
  if FStatusPanel.Height = need then
    Exit;
  { 状态栏是窗体级 alBottom、横跨整宽，不再是输入区的子控件；
    高度变化由对齐自动把上面的侧栏/输入区顶上去，不用手动改 FBottom.Height }
  FStatusPanel.Height := need;
  FStatusLabel.Height := hTxt;
  FStatusLabel.Top := (need - hTxt) div 2;
  if FTimingInfo <> nil then
  begin
    FTimingInfo.Height := hTxt;
    FTimingInfo.Top := (need - hTxt) div 2;
  end;
end;

procedure TMainForm.BuildComposer;
begin
  FBottom := TPanel.Create(FWorkArea);
  FBottom.Parent := FWorkArea;
  FBottom.Align := alBottom;
  { 状态栏已拆到窗体层 alBottom，不能再算进 FBottom 高度，否则底部整体
    比原版高 22 像素。原版「工具行 + 输入区（含状态栏）」总高是
    toolbarH + 96 + statusH，现在状态栏独立，FBottom 只留 toolbarH + 96。 }
  FBottom.Height := toolbarH + 96;
  FBottom.BevelOuter := bvNone;
  FBottom.Color := clBg;

  { 状态条挂窗体最底（alBottom），横跨整宽 —— 不再塞进输入区容器。
    这样侧栏(alLeft)和输入区容器(alClient)都排在它上方，
    侧栏再高也只会顶到状态栏上沿，不会盖住最底部这一行状态文字。 }
  FStatusPanel := TPanel.Create(Self);
  FStatusPanel.Parent := Self;
  FStatusPanel.Align := alBottom;
  FStatusPanel.Height := statusH;
  FStatusPanel.BevelOuter := bvNone;
  FStatusPanel.Color := clBg;

  FStatusLabel := NewText(FStatusPanel, Tr('就绪', 'Ready'), 16, 4, 480, 15, clMuted);
  { 宽度由 LayoutStatusBar 按用时标签的左边界算，不挂 akRight：
    锚点会在窗口缩放时把宽度又拉回去，跟右边的用时标签打架 }
  FStatusLabel.Anchors := [akLeft, akTop];
  { 本回合计时放状态栏右侧：工具行只有 34 高，两行文字在 12pt 下会被裁掉 }
  FTimingInfo := NewText(FStatusPanel, '', 300, 4, 520, 15, clDim);
  FTimingInfo.Anchors := [akTop, akRight];
  FTimingInfo.Alignment := taRightJustify;
  { 状态条高度写死 22 只在 9pt 下够用：12pt 时 8pt 的字被放大成 11pt，
    最后一行的下半截会被面板底边切掉。按实测字高把面板和标签一起放高。 }
  SyncStatusBar;

  FComposer := TPanel.Create(FBottom);
  FComposer.Parent := FBottom;
  FComposer.Align := alClient;
  FComposer.BevelOuter := bvNone;
  FComposer.Color := clBg;

  // 工具行（对应 .toolbar）
  FToolRow := TPanel.Create(FComposer);
  FToolRow.Parent := FComposer;
  FToolRow.Align := alTop;
  FToolRow.Height := toolbarH;
  FToolRow.BevelOuter := bvNone;
  FToolRow.Color := clBg;

  FTbRO := NewButton(FToolRow, Tr('只读模式', 'Read-only'), 16, 4, 92, 26, @DoToggleRO);
  FTbDetail := NewButton(FToolRow, Tr('展开后台操作', 'Show tool calls'), 114, 4, 122, 26, @DoToggleDetail);
  FTbClear := NewButton(FToolRow, Tr('清空对话', 'Clear chat'), 242, 4, 92, 26, @DoClearChat);
  { 「+」：添加入口收成一个按钮，点开再选。三项做的都是「往输入框里放一个路径」，
    排成三个按钮占掉工具栏一半宽度，纯属浪费地方。
    选文件 → 把绝对路径插到输入框（一条一行），模型用 read_file 读：
    不把内容直接塞进上下文，大文件会一次吃掉半窗口，先给路径让它按需读。 }
  FTbPlus := NewButton(FToolRow, '+', 342, 4, 36, 26, @DoPlusMenu);
  FTbPlus.ShowHint := True;
  { 加号比按钮文字大一档：9pt 下这一竖一横只有几个像素，看着像个不起眼的小点。
    按层级字号走 ScaledPt，用户改界面字号时会跟着等比缩放，不会突然变小。 }
  FTbPlus.Font.Size := ScaledPt(13);

  { 菜单对象常驻、项不预建：能不能看图跟着模型走，建早了还得来回删，
    交给 DoPlusMenu 在每次弹出前按当时的判断重建。 }
  FPlusMenu := TPopupMenu.Create(Self);

  { 附件提示占住了 386 起的这段，回合信息从 575 起排，免得长文本撞上去 }
  FTurnInfo := NewText(FToolRow, '', 575, 9, 285, 16, clMuted);
  FTurnInfo.Anchors := [akLeft, akTop, akRight];
  FTurnInfo.Alignment := taRightJustify;

  { 右侧一条窄栏：空闲时「发送」撑满输入区高度；运行时它变「插话」，
    和「停止」各占一半（中间留 2 像素缝），合计仍等于输入区高度。 }
  FComposerBtns := TPanel.Create(FComposer);
  FComposerBtns.Parent := FComposer;
  FComposerBtns.Align := alRight;
  FComposerBtns.Width := 104;
  FComposerBtns.BevelOuter := bvNone;
  FComposerBtns.Color := clBg;
  FComposerBtns.BorderSpacing.Right := 16;
  FComposerBtns.BorderSpacing.Left := 8;
  FComposerBtns.BorderSpacing.Top := 2;
  FComposerBtns.BorderSpacing.Bottom := 8;

  FSendBtn := NewButton(FComposerBtns, Tr('发送', 'Send'), 0, 0, 96,
    FBottom.Height - toolbarH - 10, @DoSend);
  { 高度由 SetBusy 按状态切换：空闲撑满输入区，运行时两键各占一半 }
  FSendBtn.Align := alTop;
  FSendBtn.Width := 96;
  FSendBtn.BorderSpacing.Bottom := 2;
  FSendBtn.Accent := True;

  FStopBtn := NewButton(FComposerBtns, Tr('停止', 'Stop'), 0, 0, 96, 30, @DoStop);
  { 插话贴顶、停止贴底，中间自然留空，不会互相压到 }
  FStopBtn.Align := alBottom;
  FStopBtn.Width := 96;
  FStopBtn.Dark := True;
  FStopBtn.Visible := False;

  { 附件提示：挂在工具行里「＋」右边，有图才显示。
    放这儿的好处是**不占输入区高度** —— 输入框和发送键的高度永远不变，
    提示只是多一行小字，看着也不挤。 }
  FAttachLbl := NewLabel(FToolRow, '', 386, 9, clAccent);
  SetUiFont(FAttachLbl.Font, 8);
  FAttachLbl.Cursor := crHandPoint;
  FAttachLbl.ShowHint := True;
  FAttachLbl.Hint := Tr('点击移除全部图片', 'Click to remove all images');
  FAttachLbl.Visible := False;
  FAttachLbl.OnClick := @DoClearAttach;

  FInputBox := TInputBox.Create(FComposer);
  FInputBox.Parent := FComposer;
  FInputBox.Align := alClient;
  FInputBox.BorderSpacing.Left := 16;
  FInputBox.BorderSpacing.Top := 2;
  FInputBox.BorderSpacing.Bottom := 8;

  FInput := FInputBox.Memo;
  FInput.OnKeyDown := @DoInputKey;

  { 0.53：文件拖放。LCL 自己处理 WM_DROPFILES（会给相关窗口 DragAcceptFiles），
    这里只挂一个全局回调，拖到主窗、输入框还是对话区都能收到 }
  Application.AddOnDropFilesHandler(@DoDropFiles, True);
  FInput.OnKeyPress := @DoInputChar;
  FInput.OnChange := @DoInputChange;
  FInput.ScrollBars := ssNone;
end;

procedure TMainForm.BuildStatusbar;
begin
  FTimer := TTimer.Create(Self);
  { 1 秒一跳：token 速度按「这 1 秒的增量」换算，顶栏思考时长也跟着秒级刷新 }
  FTimer.Interval := 1000;
  FTimer.OnTimer := @DoTimer;
  FTimer.Enabled := True;

  FFlushTimer := TTimer.Create(Self);
  FFlushTimer.Interval := 90;
  FFlushTimer.OnTimer := @DoFlushTimer;
  FFlushTimer.Enabled := False;
end;

{ =========================================================
   刷新
   ========================================================= }

procedure TMainForm.FitChip(c: TWxChip; const s: string);
begin
  c.Caption := s;
  FMeas.Canvas.Font.Name := monoFontName;
  FMeas.Canvas.Font.Size := 8;
  c.Width := FMeas.Canvas.TextWidth(s) + 24;
end;

procedure TMainForm.RefreshSessions;
var
  a, shown: TSessionInfoArr;
  i, nArch: Integer;
begin
  a := FApp.Hub.Sessions;
  nArch := 0;
  SetLength(shown, 0);
  { 未归档的在上面（Hub 出来的顺序就是最新在前），归档项统一沉到末尾：
    清单一乱，「已归档」那行开关的语义就不清楚了。 }
  for i := 0 to High(a) do
    if a[i].Archived then
      Inc(nArch)
    else
    begin
      SetLength(shown, Length(shown) + 1);
      shown[High(shown)] := a[i];
    end;
  if FShowArchived then
    for i := 0 to High(a) do
      if a[i].Archived then
      begin
        SetLength(shown, Length(shown) + 1);
        shown[High(shown)] := a[i];
      end;

  { 旁看时：侧栏高亮跟着「正在查看」的那个会话，而不是仍在运行的那个。
    否则高亮停在运行中的会话上，用户点它时列表认为「已经是选中项」，
    不触发切换 —— 这就是「切不回去」的直接原因。 }
  if FPeekID <> '' then
    for i := 0 to High(shown) do
      shown[i].Active := (shown[i].ID = FPeekID);

  SetLength(FSessionIDs, Length(shown));
  for i := 0 to High(shown) do
    FSessionIDs[i] := shown[i].ID;
  FSessionList.SetData(shown);
  SyncArchLink(nArch);
end;

procedure TMainForm.SyncArchBar;
var
  hh: Integer;
begin
  if FArchBar = nil then
    Exit;
  SetUiFont(FArchLink.Font, 8);
  FArchLink.Canvas.Font.Assign(FArchLink.Font);
  hh := FArchLink.Canvas.TextHeight('国Ag') + 6;
  if hh < 18 then
    hh := 18;
  FArchBar.Height := hh;
  FArchLink.SetBounds(12, 0, sideW - 24, hh);
end;

procedure TMainForm.SyncArchLink(nArch: Integer);
begin
  if FArchBar = nil then
    Exit;
  FArchBar.Visible := nArch > 0;
  if nArch = 0 then
    Exit;
  if FShowArchived then
    FArchLink.Caption := Format(Tr('收起归档（%d）', 'Hide archived (%d)'), [nArch])
  else
    FArchLink.Caption := Format(Tr('已归档 %d · 点击查看', '%d archived · show'), [nArch]);
  FArchLink.Invalidate;
end;

function TMainForm.SessInfoOf(const id: string; out info: TSessionInfo): Boolean;
var
  a: TSessionInfoArr;
  i: Integer;
begin
  Result := False;
  a := FApp.Hub.Sessions;
  for i := 0 to High(a) do
    if a[i].ID = id then
    begin
      info := a[i];
      Result := True;
      Exit;
    end;
end;

{ 右键菜单在「点下去」这一刻重建。菜单对象是常驻的：LCL 的菜单命令要等
  TrackPopupMenu 返回后才分发，回调里要是把菜单项 Free 掉，点击就石沉大海。
  所以回调一律只用 FMenuID。 }
procedure TMainForm.DoSessMenu(const id: string; const ScreenPt: TPoint);
var
  inf: TSessionInfo;

  function AddItem(const cap: string; fn: TNotifyEvent): TMenuItem;
  begin
    Result := TMenuItem.Create(FMenu);
    Result.Caption := cap;
    if Assigned(fn) then
      Result.OnClick := fn;
    FMenu.Items.Add(Result);
  end;

begin
  if FMenu = nil then
    Exit;
  if not SessInfoOf(id, inf) then
    Exit;
  FMenuID := id;
  while FMenu.Items.Count > 0 do
    FMenu.Items[0].Free;

  AddItem(Tr('重命名', 'Rename'), @DoRenameSession);
  if inf.Archived then
    AddItem(Tr('取消归档', 'Unarchive'), @DoArchiveSession)
  else
    AddItem(Tr('归档', 'Archive'), @DoArchiveSession);
  AddItem('-', nil);
  AddItem(Tr('删除', 'Delete'), @DoDeleteSession);

  FMenu.PopUp(ScreenPt.X, ScreenPt.Y);
end;

procedure TMainForm.DoRenameSession(Sender: TObject);
var
  id, v, err: string;
  inf: TSessionInfo;
begin
  id := FMenuID;
  if not SessInfoOf(id, inf) then
    Exit;
  { 「定时任务」是固定会话，名字不参与改名：它是一堆任务共同的落脚处，
    名字飘了就找不到了（就算这里放行，下一次任务跑起来也会被写回原名）。 }
  if (FSched <> nil) and (FSched.SessionID <> '') and (id = FSched.SessionID) then
  begin
    FStatusLabel.Caption := Tr('定时任务会话的名字是固定的，不能改',
      'The scheduled-tasks conversation keeps its fixed name');
    Exit;
  end;
  if FBusy and (id = FApp.Hub.ActiveID) then
  begin
    MessageDlg(Tr('先等一下', 'One moment'),
      Tr('这一轮还在跑，等它结束或点「停止」再改名。',
         'This turn is still running; wait for it or press Stop, then rename.'),
      mtInformation, [mbOK], 0);
    Exit;
  end;
  if not AskText(Tr('重命名对话', 'Rename conversation'),
    Tr('留空 = 恢复按首条消息自动生成的标题。', 'Empty restores the auto title.'),
    inf.Title, Tr('确定', 'OK'), v) then
    Exit;
  if not FApp.Hub.RenameSession(id, v, err) then
  begin
    FStatusLabel.Caption := err;
    Exit;
  end;
  RefreshSessions;
  if TrimU(v) = '' then
    FStatusLabel.Caption := Tr('已恢复自动标题', 'Auto title restored')
  else
    FStatusLabel.Caption := Format(Tr('已重命名为「%s」', 'Renamed to "%s"'), [TrimU(v)]);
end;

procedure TMainForm.DoArchiveSession(Sender: TObject);
var
  id, err: string;
  inf: TSessionInfo;
  a: TSessionInfoArr;
  i: Integer;
  toArch: Boolean;
begin
  id := FMenuID;
  if not SessInfoOf(id, inf) then
    Exit;
  toArch := not inf.Archived;
  if toArch and FBusy and (id = FApp.Hub.ActiveID) then
  begin
    MessageDlg(Tr('先等一下', 'One moment'),
      Tr('这一轮还在跑，等它结束或点「停止」再归档。',
         'This turn is still running; wait for it or press Stop, then archive.'),
      mtInformation, [mbOK], 0);
    Exit;
  end;
  if not FApp.Hub.SetSessionArchived(id, toArch, err) then
  begin
    FStatusLabel.Caption := err;
    Exit;
  end;
  { 归档的正是当前会话、而归档项现在是收着的：主区就会显示一个清单里看不见的
    会话。这时换到第一条还看得见的会话上；全归档了就先开一个新的。 }
  if toArch and (not FShowArchived) and (FApp.Hub.ActiveID = id) then
  begin
    a := FApp.Hub.Sessions;
    for i := 0 to High(a) do
      if (not a[i].Archived) and (a[i].ID <> id) then
      begin
        FApp.Hub.Switch(a[i].ID);
        Break;
      end;
    if FApp.Hub.ActiveID = id then
      FApp.Hub.NewSession;
    RefreshState;
    RefreshPurpose;
    RenderHistory;
  end;
  RefreshSessions;
  if toArch then
    FStatusLabel.Caption := Format(Tr('已归档「%s」', 'Archived "%s"'), [inf.Title])
  else
    FStatusLabel.Caption := Format(Tr('已取消归档「%s」', 'Unarchived "%s"'), [inf.Title]);
end;

procedure TMainForm.DoDeleteSession(Sender: TObject);
var
  id, err: string;
  inf: TSessionInfo;
begin
  id := FMenuID;
  if not SessInfoOf(id, inf) then
    Exit;
  if FBusy and (id = FApp.Hub.ActiveID) then
  begin
    MessageDlg(Tr('先等一下', 'One moment'),
      Tr('这一轮还在跑，等它结束或点「停止」再删除。',
         'This turn is still running; wait for it or press Stop, then delete.'),
      mtInformation, [mbOK], 0);
    Exit;
  end;
  if not AskConfirm(Tr('删除这个对话？', 'Delete this conversation?'),
    Format(Tr('「%s」的消息记录会从磁盘删掉，不能撤销。归档则可以随时恢复。',
              '"%s" will be erased from disk. This cannot be undone; archiving can.'),
      [inf.Title]),
    Tr('删除', 'Delete'), Tr('取消', 'Cancel')) then
    Exit;
  if not FApp.Hub.DeleteSession(id, err) then
  begin
    FStatusLabel.Caption := err;
    Exit;
  end;
  { 删的若正是当前会话，Hub 已经把活动会话换成另一个了，得整块重画 }
  RefreshSessions;
  RefreshState;
  RefreshPurpose;
  RenderHistory;
  FStatusLabel.Caption := Format(Tr('已删除「%s」', 'Deleted "%s"'), [inf.Title]);
end;

procedure TMainForm.DoToggleArchived(Sender: TObject);
begin
  FShowArchived := not FShowArchived;
  RefreshSessions;
end;

procedure TMainForm.RefreshState;
var
  st: TStateSnapshot;
  ag: TAgent;
  vKey: string;
  title, priv: string;
  turns: Integer;
  us: TUsage;
begin
  st := FApp.Hub.StateSnapshot;

  FitChip(FChipModel, st.Engine + ' · ' + st.Model);

  FChipRO.Visible := st.ReadOnly;
  if st.ReadOnly then
    FChipDir.Left := FChipModel.Left + FChipModel.Width + 8 + FChipRO.Width + 8
  else
    FChipDir.Left := FChipModel.Left + FChipModel.Width + 8;

  FitChip(FChipDir, Tr('目录  ', 'Folder  ') + IfThenStr(st.WorkDir = '', '-', st.WorkDir));
  if FChipDir.Width > 300 then
    FChipDir.Width := 300;
  FChipDir.Hint := st.WorkDir;

  FPurposeLbl.Left := FChipDir.Left + FChipDir.Width + 14;
  FPurpose.Left := FPurposeLbl.Left + FPurposeLbl.Width + 8;

  FTbRO.Checked := st.ReadOnly;
  FTbRO.Caption := IfThenStr(st.ReadOnly, Tr('只读中', 'Read-only on'), Tr('只读模式', 'Read-only'));

  { 模型换了、或者图片开关变了 → 视觉可用性可能变，「+」菜单里能列几项要跟着走。
    键里带上 VisionUsable 本身，否则「同一个模型下打开图片上传」不会触发刷新。
    只在变化时算一次 —— RefreshState 每来一个事件就跑一遍。 }
  vKey := st.Model + '|' + IntToStr(Ord(VisionUsable));
  if (FTbPlus <> nil) and (vKey <> FLastVisionKey) then
  begin
    FLastVisionKey := vKey;
    RefreshVisionUI;
  end;

  ag := FApp.Hub.ActiveAgent;
  if ag <> nil then
  begin
    ag.Meta(title, turns, us);
    FSideFoot.SetData(st.Model, st.OsShort, us, st.TokenCap,
      st.Context.Used, st.Context.Usable, st.Context.Percent,
      Format(Tr('技能 %d', 'Skills %d'), [st.Skills]),
      Format(Tr('记忆 %d · 摘要 %d', 'Mem %d · notes %d'), [st.Memories, st.MemoCount]));
  end
  else
  begin
    us := EmptyUsage;
    FSideFoot.SetData(st.Model, st.OsShort, us, st.TokenCap, 0, 0, 0,
      Format(Tr('技能 %d', 'Skills %d'), [st.Skills]),
      Format(Tr('记忆 %d · 摘要 %d', 'Mem %d · notes %d'), [st.Memories, st.MemoCount]));
  end;

  FTopStatus.Left := FTop.ClientWidth - FTopStatus.Width - 14;
  { 切了会话：状态栏的「总值」换成新会话的，上一轮的「本轮用时」要清掉，
    否则会挂着别的会话的时长 }
  if st.ActiveID <> FShownSessionID then
  begin
    FShownSessionID := st.ActiveID;
    if not FBusy then
    begin
      FTurnStart := 0;
      FTurnEndMs := 0;
      FLastSpeed := 0;
      FPrevTokTick := 0;
      FPrevTokTotal := 0;
    end;
  end;
  FSessionIn := us.PromptTokens;
  FSessionOut := us.CompletionTokens;
  { 会话切换后立刻把状态栏换掉，不用等下一次定时器 }
  UpdateTimingDisplay;
  if FTimingInfo <> nil then
    LayoutStatusBar;
  FTurnInfo.Caption := Format(Tr('上下文 %d%%（%s / %s）· 窗口 %s',
    'Context %d%% (%s / %s) · window %s'),
    [st.Context.Percent, GroupDigits(st.Context.Used), GroupDigits(st.Context.Usable),
     GroupDigits(st.Context.Window)]);

  { 忙碌时顶栏归「思考中 / 执行 xxx」管，别被刷新重置成「就绪」 }
  if FBusy then
  begin
    if FThinking then
      UpdateTopThinking;
  end
  else if st.ReadOnly then
    FTopStatus.Caption := Tr('只读模式', 'Read-only')
  else
    FTopStatus.Caption := Tr('就绪', 'Ready');

  if st.IsAdmin then
    priv := Tr('管理员', 'Administrator')
  else
    priv := Tr('标准用户', 'Standard user');
  FStatusLabel.Caption := Format(Tr('%s ｜ %s ｜ 权限 %s ｜ 目录 %s ｜ 已运行 %s',
    '%s | %s | privilege %s | folder %s | up %s'),
    [st.Engine, st.Model, priv, st.WorkDir, st.Uptime]);
end;

{ 预设目的的另一种语言说法由 wxhub 提供（PurposeAltLang），
  这里只在列表里做一次匹配，不改写已存内容。 }
procedure TMainForm.RefreshPurpose;
var
  ps: TStrArr;
  i, n: Integer;
  cur, alt: string;
  m: TMemoStore;
  arr: array of string;
begin
  ps := FApp.Hub.Purposes;
  SetLength(arr, Length(ps));
  for i := 0 to High(ps) do
    arr[i] := ps[i];
  m := FApp.Hub.ActiveMemo;
  cur := '';
  if m <> nil then
    cur := m.Purpose;
  { 预设项有中英两套说法，存的是用户当初选的那一串。切过界面语言之后，
    把旧语言的说法对到本语言的同一项，否则下拉会显示成「自定义」原文。 }
  if cur <> '' then
  begin
    alt := PurposeAltLang(cur);
    if (alt <> '') and (m.Purpose <> alt) then
      for i := 0 to High(arr) do
        if arr[i] = alt then
        begin
          cur := alt;
          Break;
        end;
  end;
  n := Length(arr);
  SetLength(arr, n);
  FPurpose.Reload(arr, cur);
end;

{ 把当前会话的历史摊回对话区。原版网页每次打开会话都会拉一遍完整历史，
   这边同样处理，否则侧栏写着「3 轮」而正文一片空白，很容易以为丢了记录。 }
procedure TMainForm.RenderAgentHistory(ag: TAgent);
var
  h: TChatItemArr;
  i: Integer;
  items: THistArr;
begin
  // 切会话/清空时把没来得及落盘的流式缓冲丢掉，免得串到下一条消息里
  FStreamText := '';
  FStreamReason := '';
  if FFlushTimer <> nil then
    FFlushTimer.Enabled := False;
  FChat.Clear;
  FLastTool := -1;
  FReasonIdx := -1;
  if ag = nil then
    Exit;
  h := ag.History;
  SetLength(items, Length(h));
  for i := 0 to High(h) do
  begin
    items[i].Role := h[i].Role;
    items[i].Text := h[i].Content;
    items[i].Fold := h[i].Fold;
    { 0.53：把图片一起带过去 —— 少了这两行，重开会话就只剩文字，
      缩略图和「附带 N 张图片」全都消失，看着就像功能没做 }
    items[i].ImageCount := h[i].ImageCount;
    items[i].Images := h[i].Images;
  end;
  FChat.RenderHistory(items);
end;

procedure TMainForm.RenderHistory;
begin
  RenderAgentHistory(FApp.Hub.ActiveAgent);
end;

{ 只读旁看某个会话：只管画，不动 Hub 的活动会话，也不碰运行中的 agent }
procedure TMainForm.RenderPeek(const id: string);
var
  ag: TAgent;
  inf: TSessionInfo;
  t: string;
begin
  ag := FApp.Hub.AgentOf(id);
  if ag = nil then
  begin
    FChat.Clear;
    FChat.AddNotice(Tr('这个会话还没有载入，暂时只能看列表。',
      'This conversation is not loaded yet; only the list is available.'));
    Exit;
  end;
  RenderAgentHistory(ag);
  if not SessInfoOf(id, inf) then
    inf.Title := id;
  { 顶上留一条提示：这是只读视图，运行中的那一轮不在这里 }
  t := Format(Tr('只读查看「%s」——另一轮还在运行，结束后会自动切到这里，期间不能输入。',
    'Read-only view of "%s" - another turn is still running; it switches here when done, typing is disabled.'),
    [inf.Title]);
  FChat.AddNotice(t);
end;

procedure TMainForm.UpdateSendEnabled;
begin
  if FSendBtn <> nil then
    { 只有图片也可以发送 / 插话：附件条里有东西就算有内容 }
    FSendBtn.Enabled := (FPeekID = '') and
      ((TrimU(FInput.Lines.Text) <> '') or (Length(FAttachedImgs) > 0));
end;

procedure TMainForm.DoInputChange(Sender: TObject);
begin
  UpdateSendEnabled;
end;

procedure TMainForm.ResetTurnTiming;
begin
  FTurnStart := WxTickCount;
  FPhaseStart := FTurnStart;
  FThinkMs := 0;
  FToolMs := 0;
  FThinkFixed := False;
  { 速度基准接着会话总值走，不重置成 0：显示的是整个会话的累计量 }
  if FPrevTokTick = 0 then
    FPrevTokTotal := FSessionIn + FSessionOut;
  FPrevTokTick := FTurnStart;
  FLastSpeed := 0;
  FTurnEndMs := 0;
  FThinking := True;
  if FTimingInfo <> nil then
    FTimingInfo.Caption := '';
  { 点下发送就立刻进「思考中」，不用等定时器第一次跳 }
  if FTopStatus <> nil then
    FTopStatus.Caption := Tr('思考中 …', 'Thinking …');
end;

{ 每秒取一次会话累计用量；速度每 5 秒算一次：
  本次累计 - 上次累计 就是这 5 秒的增量，再按实际间隔折成每秒速率。
  不管回合是否在跑都照算，空闲时增量为 0，速度自然掉到 0。 }
procedure TMainForm.SampleTokenSpeed;
var
  nowTick: DWORD;
  total: Integer;
  dt: DWORD;
  u: TUsage;
begin
  nowTick := WxTickCount;
  { 入 / 出都用会话总值，不再拿本轮值 }
  FillChar(u, SizeOf(u), 0);
  if (FApp <> nil) and (FApp.Hub <> nil) then
    u := FApp.Hub.SessionUsage;
  FSessionIn := u.PromptTokens;
  FSessionOut := u.CompletionTokens;
  total := FSessionIn + FSessionOut;
  if FPrevTokTick = 0 then
  begin
    FPrevTokTotal := total;
    FPrevTokTick := nowTick;
    Exit;
  end;
  dt := nowTick - FPrevTokTick;
  { 5 秒采一次：窗口没满就接着攒，数字不会一秒一变 }
  if dt < 5000 then
    Exit;
  FLastSpeed := Integer(Int64(total - FPrevTokTotal) * 1000 div Int64(dt));
  if FLastSpeed < 0 then
    FLastSpeed := 0;
  FPrevTokTotal := total;
  FPrevTokTick := nowTick;
end;

{ 顶栏「思考中」：带上本段已等待的时长，由 1 秒定时器刷新 }
procedure TMainForm.UpdateTopThinking;
var
  ms: Integer;
begin
  if (FTopStatus = nil) or (not FBusy) or (not FThinking) then
    Exit;
  ms := Integer(WxTickCount - FPhaseStart);
  if ms < 500 then
    FTopStatus.Caption := Tr('思考中 …', 'Thinking …')
  else
    FTopStatus.Caption := Format(Tr('思考中 %s', 'Thinking %s'),
      [WxFmtDuration(ms)]);
end;

{ 状态栏左右两块分开算：用时标签贴右，状态文字只能占它左边剩下的宽度。
  两块一旦重叠，用时标签每帧填底色会把状态文字盖掉（只剩半截字）。 }
procedure TMainForm.LayoutStatusBar;
const
  { 用时标签的标准宽度：够放「本轮 183.4 秒 · 总入 3860.0K · 总出 472.1K · 3.9K tok/s」 }
  kTimingW = 520;
begin
  if (FTimingInfo = nil) or (FStatusPanel = nil) or (FStatusPanel.ClientWidth <= 0) then
    Exit;
  FTimingInfo.Width := kTimingW;
  { 窗口窄的时候两家各让一半，别让右边把整条状态栏吃掉 }
  if FTimingInfo.Width > FStatusPanel.ClientWidth div 2 then
    FTimingInfo.Width := FStatusPanel.ClientWidth div 2;
  FTimingInfo.Left := FStatusPanel.ClientWidth - FTimingInfo.Width - 16;
  if FStatusLabel <> nil then
  begin
    FStatusLabel.Width := FTimingInfo.Left - FStatusLabel.Left - 10;
    if FStatusLabel.Width < 80 then
      FStatusLabel.Width := 80;
  end;
end;

procedure TMainForm.UpdateTimingDisplay;
var
  elapsed: Integer;
begin
  if FTimingInfo = nil then
    Exit;
  if FTurnStart = 0 then
    elapsed := 0
  else if FTurnEndMs > 0 then
    elapsed := FTurnEndMs
  else
  begin
    elapsed := Integer(WxTickCount - FTurnStart);
    if elapsed < 1 then
      elapsed := 1;
  end;
  { 还没跑过回合时只报总量，别硬凑一个「本轮 0 秒」 }
  if (elapsed = 0) and (FSessionIn = 0) and (FSessionOut = 0) then
  begin
    FTimingInfo.Caption := '';
    Exit;
  end;
  if elapsed > 0 then
    FTimingInfo.Caption := Format(
      Tr('本轮 %s · 总入 %s · 总出 %s · %.1fK tok/s',
         'Turn %s · in %s · out %s · %.1fK tok/s'),
      [WxFmtDuration(elapsed), WxFmtTokens(FSessionIn),
       WxFmtTokens(FSessionOut), FLastSpeed / 1000])
  else
    FTimingInfo.Caption := Format(
      Tr('总入 %s · 总出 %s · %.1fK tok/s',
         'in %s · out %s · %.1fK tok/s'),
      [WxFmtTokens(FSessionIn), WxFmtTokens(FSessionOut),
       FLastSpeed / 1000]);
end;

{ 发送 / 插话 / 停止 三个键的高度都从输入框的实际高度来。
  以前是按「底部面板高度 - 工具行 - 留白」算的，可附件条（「已附加 N 张图片」）
  一出现，输入框矮了 24 像素、按钮却还是老高度 —— 右边一列比左边高出一截，
  看着就很怪。现在直接读 FInputBox.Height，附件条显隐都跟着走。 }
procedure TMainForm.LayoutComposerButtons;
var
  h, half: Integer;
begin
  if (FSendBtn = nil) or (FStopBtn = nil) then
    Exit;
  h := FInputBox.Height;
  if h < 52 then
    h := 52;
  { 运行时「插话」贴顶、「停止」贴底，各比半高再小 6 像素，
    中间留 12 像素空档，避免两个按钮边缘挤在一起。 }
  half := h div 2 - 6;
  if half < 22 then
    half := 22;
  if FBusy then
  begin
    FSendBtn.Height := half;
    FStopBtn.Height := half;
  end
  else
  begin
    FSendBtn.Height := h;
    FStopBtn.Height := half;
  end;
end;

procedure TMainForm.SetBusy(b: Boolean);
var
  pid: string;
begin
  FBusy := b;
  { 侧栏：把「正在跑」的圆点挂到这一轮的会话上（旁看时它也不是高亮项） }
  if FSessionList <> nil then
    if b then
      FSessionList.SetBusyID(FApp.Hub.ActiveID)
    else
      FSessionList.SetBusyID('');
  { 运行中不收输入框，也不藏发送键 —— 它变成「插话」，停止键还在旁边。
    这样用户中途发现问题可以直接补一句，模型下一步就能看到。 }
  FSendBtn.Visible := True;
  if b then
  begin
    FSendBtn.Caption := Tr('插话', 'Interject');
    FStopBtn.Caption := Tr('停止', 'Stop');
    FStopHard := False;
    FStatusLabel.Caption := Tr('正在处理…', 'Working…');
  end
  else
  begin
    FSendBtn.Caption := Tr('发送', 'Send');
    FStopBtn.Caption := Tr('停止', 'Stop');
    FStopHard := False;
  end;
  FSendBtn.BorderSpacing.Bottom := 0;
  FStopBtn.Visible := b;
  LayoutComposerButtons;
  UpdateSendEnabled;
  if not b then
  begin
    { 这一轮结束：如果刚才在旁看别的会话，现在正式落过去（期间攒的实时输出
      已经不适用于画面了，直接丢掉；那轮的记录 agent 已经落盘） }
    if FPeekID <> '' then
    begin
      pid := FPeekID;
      FPeekID := '';
      DiscardPendingEvents;
      { 旁看的会话可能在这一轮里被删掉了：切不过去就留在原会话 }
      if FApp.Hub.Switch(pid) then
      begin
        RefreshSessions;
        RefreshState;
        RefreshPurpose;
        RenderHistory;
        SyncPeekInput;
        FStatusLabel.Caption := Tr('那一轮已结束，已切换到当前查看的会话',
          'That turn finished; switched to the conversation you were viewing');
      end
      else
      begin
        RefreshState;
        SyncPeekInput;
      end;
      Exit;
    end;
    RefreshState;
  end;
end;

{ =========================================================
   交互
   ========================================================= }

procedure TMainForm.ApplyChoiceMode;
begin
  { 选项摆着没选的时候把底部输入区整块收起来：模型在等一个明确的答案，
    这时候还留着输入框，用户很容易又打一段话把选项晾在那儿。
    选择（或下一轮问答开始）之后自动恢复。 }
  if FBottom <> nil then
    FBottom.Visible := not FChat.HasPendingChoice;
end;

procedure TMainForm.DoChatChoice(bi: Integer; const pick: string);
begin
  { 点选项等于发这句话：塞进输入框只是借它的清空/禁用逻辑，紧接着就发 }
  if FBusy then
    Exit;
  FInput.Lines.Text := pick;
  DoSend(nil);
  ApplyChoiceMode;
end;

procedure TMainForm.DoDropFiles(Sender: TObject; const FileNames: array of String);
var
  i: Integer;
  imgs, others: TStrArr;
begin
  SetLength(imgs, 0);
  SetLength(others, 0);
  for i := 0 to High(FileNames) do
  begin
    if TrimU(FileNames[i]) = '' then
      Continue;
    if IsImageFile(FileNames[i]) and FileExistsU(FileNames[i]) then
    begin
      SetLength(imgs, Length(imgs) + 1);
      imgs[High(imgs)] := FileNames[i];
    end
    else
    begin
      SetLength(others, Length(others) + 1);
      others[High(others)] := FileNames[i];
    end;
  end;
  { 图片挂到附件条上（发送时才发给模型），其它文件还是插路径 —— 和「添加文件」一致 }
  if Length(imgs) > 0 then
  begin
    AddAttachedImages(imgs);
    FStatusLabel.Caption := Format(Tr('已拖入 %d 张图片，按 Enter 发给模型',
      '%d image(s) dropped — press Enter to send'), [Length(imgs)]);
  end;
  if Length(others) > 0 then
    AppendPaths(others);
end;

procedure TMainForm.AppendPaths(const paths: TStrArr);
var
  s: string;
  i: Integer;
begin
  if Length(paths) = 0 then
    Exit;
  s := TrimU(FInput.Lines.Text);
  for i := 0 to High(paths) do
  begin
    if s <> '' then
      s := s + #13#10;
    s := s + paths[i];
  end;
  FInput.Lines.Text := s;
  FInput.SelStart := Length(s);
  FInput.SetFocus;
  FStatusLabel.Caption := Format(Tr('已添加 %d 个文件，按 Enter 发送',
    '%d file(s) added — press Enter to send'), [Length(paths)]);
end;

function TMainForm.TryPasteImage: Boolean;
var
  bmp: Graphics.TBitmap;
  tmp: Graphics.TBitmap;
  png: TPortableNetworkGraphic;
  h: HBITMAP;
  dir, path: string;
  one: TStrArr;
begin
  Result := False;
  { LCL 的 TClipboard 只公开了文本读写（图像那几个方法是 protected），
    这里直接走 Win32：拿 CF_BITMAP 的句柄，复制像素后再放掉句柄（不释放系统资源） }
  if not OpenClipboard(0) then
    Exit;
  try
    h := HBITMAP(GetClipboardData(CF_BITMAP));
    if h = 0 then
      Exit;
    bmp := Graphics.TBitmap.Create;
    tmp := Graphics.TBitmap.Create;
    try
      try
        tmp.Handle := h;
        bmp.Assign(tmp);
      except
        Exit;
      end;
      tmp.Handle := 0;          // 句柄是系统的，别让 TBitmap 去 Destroy 它
      if (bmp.Width <= 0) or (bmp.Height <= 0) then
        Exit;
      dir := ImagesDirOf(FApp.Hub.SessionWorkDir(FApp.Hub.ActiveID));
      if not ForceDirectories(dir) then
        Exit;
      path := IncludeTrailingPathDelimiter(dir) + 'paste_' +
        FormatDateTime('yyyymmdd-hhnnsszzz', Now) + '.png';
      try
        { 注意：TBitmap.SaveToFile 不看扩展名，写出来永远是 BMP（文件头 42 4D）。
          以前直接把 `paste_xxx.png` 交给它，磁盘上就成了「叫 png 的 BMP」——
          后面 read_image / 缩略图按后缀解码就会报 Wrong image format。
          这里显式转成 TPortableNetworkGraphic 再存，才是真正的 PNG。 }
        png := TPortableNetworkGraphic.Create;
        try
          png.Assign(bmp);
          png.SaveToFile(path);
        finally
          png.Free;
        end;
      except
        Exit;
      end;
    finally
      tmp.Free;
      bmp.Free;
    end;
  finally
    CloseClipboard;
  end;
  SetLength(one, 1);
  one[0] := path;
  AddAttachedImages(one);
  FStatusLabel.Caption := Tr('已把截图存成本地图片，按 Enter 一起发出去',
    'Screenshot saved as a local image — press Enter to send');
  Result := True;
end;

function TMainForm.RemoveImagePaths(const txt: string): string;
var
  lines: TStringList;
  i: Integer;
begin
  lines := TStringList.Create;
  try
    lines.Text := txt;
    for i := lines.Count - 1 downto 0 do
      if IsImageFile(TrimU(lines[i])) and FileExistsU(TrimU(lines[i])) then
        lines.Delete(i);
    Result := TrimU(lines.Text);
  finally
    lines.Free;
  end;
  if Result = '' then
    Result := Tr('（图片）', '(image)');
end;

function TMainForm.MergeImages(const a, b: TStrArr): TStrArr;
var
  i, k, n: Integer;
  dup: Boolean;
begin
  SetLength(Result, 0);
  n := 0;
  for i := 0 to High(a) do
  begin
    if TrimU(a[i]) = '' then
      Continue;
    dup := False;
    for k := 0 to n - 1 do
      if SameText(Result[k], a[i]) then
      begin
        dup := True;
        Break;
      end;
    if dup then
      Continue;
    SetLength(Result, n + 1);
    Result[n] := a[i];
    Inc(n);
  end;
  for i := 0 to High(b) do
  begin
    if TrimU(b[i]) = '' then
      Continue;
    dup := False;
    for k := 0 to n - 1 do
      if SameText(Result[k], b[i]) then
      begin
        dup := True;
        Break;
      end;
    if dup then
      Continue;
    SetLength(Result, n + 1);
    Result[n] := b[i];
    Inc(n);
  end;
end;

procedure TMainForm.UpdateAttachBar;
begin
  if FAttachLbl = nil then
    Exit;
  { 只切标签的显隐：它挂在工具行里，不参与输入区的对齐，
    所以输入框和发送键的高度一点都不会变 }
  FAttachLbl.Visible := Length(FAttachedImgs) > 0;
  if FAttachLbl.Visible then
    FAttachLbl.Caption := Format(Tr('已附加 %d 张图片 · 点这里移除',
      '%d image(s) attached · click to remove'), [Length(FAttachedImgs)])
  else
    FAttachLbl.Caption := '';
  { 只挂了图、没打字时发送键也要亮：否则纯图插话/纯图发送根本点不了 }
  UpdateSendEnabled;
end;

procedure TMainForm.AddAttachedImages(const paths: TStrArr);
var
  i, j: Integer;
  dup: Boolean;
begin
  for i := 0 to High(paths) do
  begin
    if TrimU(paths[i]) = '' then
      Continue;
    dup := False;
    for j := 0 to High(FAttachedImgs) do
      if SameText(FAttachedImgs[j], paths[i]) then
      begin
        dup := True;
        Break;
      end;
    if dup then
      Continue;
    SetLength(FAttachedImgs, Length(FAttachedImgs) + 1);
    FAttachedImgs[High(FAttachedImgs)] := paths[i];
  end;
  UpdateAttachBar;
  if FInput.CanFocus then
    FInput.SetFocus;
end;

procedure TMainForm.ClearAttachedImages;
begin
  SetLength(FAttachedImgs, 0);
  UpdateAttachBar;
end;

procedure TMainForm.DoClearAttach(Sender: TObject);
begin
  ClearAttachedImages;
  FStatusLabel.Caption := Tr('已移除待发图片', 'Attached images cleared');
end;

procedure TMainForm.DoChatChoiceOther(Sender: TObject);
begin
  { 三个选项都不合适时给的那条出口：输入区回来，光标直接落在输入框里 }
  if FBottom <> nil then
    FBottom.Visible := True;
  if FInput.CanFocus then
    FInput.SetFocus;
end;

procedure TMainForm.DoSend(Sender: TObject);
var
  txt: string;
begin
  { 正在只读旁看别的会话：这时发出去的话会落到运行中的会话上，跟屏幕对不上 }
  if FPeekID <> '' then
    Exit;
  { 任务进行中：输入框照常写，回车即插话，不吞草稿也不另起线程 }
  if FBusy then
  begin
    DoInterject;
    Exit;
  end;
  txt := TrimU(FInput.Lines.Text);
  if txt = '' then
    Exit;
  { 先发、成功了再清空：没发出去（上一轮还在收尾 / 没填 Key）时草稿必须留着，
    否则用户看到的是「按了回车、字没了、对话里也没有」 }
  if StartRun(txt) then
  begin
    FInput.Lines.Clear;
    UpdateSendEnabled;
  end;
end;

{ 插话的「排队中」标记：插话不是立刻塞进模型的，而是等这一步的工具
  跑完、下一轮请求发出前才接进上下文。界面上得说清楚，否则用户会以为
  「点了插话、模型没理我」。 }
function TMainForm.PendingInterjectHint: string;
begin
  Result := Tr('（排队中：等这一步的工具执行完再交给模型）',
    '(queued: handed to the model once this step''s tools finish)');
end;

procedure TMainForm.MarkInterjectPending(bi: Integer; const txt: string);
begin
  if bi < 0 then
    Exit;
  FChat.SetBlockText(bi, txt + #10 + PendingInterjectHint);
  FInterjectBlocks.AddObject(txt, TObject(PtrInt(bi)));
end;

{ 插话真正进上下文了：把气泡换回正式正文。
  deliverText 为空表示「不再等交付」（强制退出 / 回合结束转下一轮），
  此时只把标记去掉，正文保留 —— 用户写的东西不能凭空消失。 }
procedure TMainForm.DeliverInterjectPending(const deliverText: string);
var
  bi: Integer;
begin
  if (FInterjectBlocks = nil) or (FInterjectBlocks.Count = 0) then
    Exit;
  bi := Integer(PtrInt(FInterjectBlocks.Objects[0]));
  if TrimU(deliverText) <> '' then
    FChat.SetBlockText(bi, deliverText)
  else
    { 纯图插话：恢复原来的显示文本（「〔图片〕」），只去掉「排队中」那行 }
    FChat.SetBlockText(bi, FInterjectBlocks[0]);
  FInterjectBlocks.Delete(0);
end;

procedure TMainForm.ClearInterjectPending(deliverText: string);
var
  i: Integer;
begin
  if (FInterjectBlocks = nil) or (FInterjectBlocks.Count = 0) then
  begin
    if TrimU(deliverText) <> '' then
      FChat.AddUser(deliverText);
    Exit;
  end;
  if TrimU(deliverText) <> '' then
  begin
    { 交付了一条：只有队首那条是最先被模型看到的 }
    FChat.SetBlockText(Integer(PtrInt(FInterjectBlocks.Objects[0])), deliverText);
    FInterjectBlocks.Delete(0);
  end
  else
  begin
    { 这一轮不会再有交付：全部退回正文，正文本身不能丢 }
    for i := 0 to FInterjectBlocks.Count - 1 do
      FChat.SetBlockText(Integer(PtrInt(FInterjectBlocks.Objects[i])), FInterjectBlocks[i]);
    FInterjectBlocks.Clear;
  end;
end;

procedure TMainForm.DoInterject;
var
  txt, shown: string;
  a: TAgent;
  imgs, extra: TStrArr;
begin
  txt := TrimU(FInput.Lines.Text);
  { 附件条里的图 + 输入框手写的路径，跟正式发送走同一套收集 }
  CollectImages(txt, extra);
  imgs := MergeImages(FAttachedImgs, extra);
  if (txt = '') and (Length(imgs) = 0) then
    Exit;
  if (Length(imgs) > 0) and (not VisionUsable) then
  begin
    SetLength(imgs, 0);
    if txt = '' then
    begin
      FStatusLabel.Caption := Tr('当前模型不支持看图，这张图没法发出去',
        'The model cannot see images; this one cannot be sent');
      Exit;
    end;
    FStatusLabel.Caption := Tr('当前模型不支持看图，图片没有随插话发出',
      'The model cannot see images; they were not sent with the interjection');
  end;
  a := FApp.Hub.ActiveAgent;
  if (a = nil) or (not a.Interject(txt, imgs)) then
  begin
    FStatusLabel.Caption := Tr('这一轮刚结束，按回车作为新消息发送',
      'This turn just finished; press Enter to send it as a new message');
    Exit;
  end;
  FInput.Lines.Clear;
  ClearAttachedImages;
  UpdateSendEnabled;
  { 用户自己发的图：跟自己的气泡一起靠右，画在气泡上方 }
  if Length(imgs) > 0 then
    FChat.AddImages(imgs, True);
  { 先画到对话区：工具还在跑的时候，用户点了插话、输入框空了、界面上却什么
    都没有 —— 看着就像内容被吞了。气泡带「排队中」一行，等这一步的工具
    跑完、插话真进了上下文（evInterject）再把那行去掉。 }
  { 纯图插话没有正文：气泡里放一个占位，否则是个空框 }
  if txt = '' then
    shown := Tr('〔图片〕', '[image]')
  else
    shown := txt;
  MarkInterjectPending(FChat.AddUser(shown + #10 + PendingInterjectHint), shown);
  FStatusLabel.Caption := Tr('插话已发出，等模型这一步收尾就会看到',
    'Interjection sent; the model will see it when this step finishes');
end;

function TMainForm.StartRun(const txt: string; ShowBubble: Boolean;
  DrawImages: Boolean = True): Boolean;
var
  a: TAgent;
  imgs, showImgs: TStrArr;
begin
  Result := False;
  { 纯图也能发：没有正文但有附件，就是让模型直接看图 }
  if (TrimU(txt) = '') and (Length(FAttachedImgs) = 0) then
    Exit;
  a := FApp.Hub.ActiveAgent;
  if a = nil then
    Exit;
  { 当前会话正被一个定时任务在后台跑着（就是那个固定的「定时任务」会话）：
    别让用户再发一条挤进去 —— 同一个 agent 上并行两个回合只会互相等锁，
    表现是「发了没反应」。草稿留在框里，等它跑完再按回车即可。 }
  if a.Running then
  begin
    if FAbortedTid <> 0 then
      FStatusLabel.Caption := Tr('上一轮刚强制退出，后台还在收尾；结束后再发',
        'The previous turn was force-quit and is still wrapping up; send again when it ends')
    else
      FStatusLabel.Caption := Tr('定时任务正在这个会话里跑，等它结束再发',
        'A scheduled task is running in this conversation; wait for it to finish');
    Exit;
  end;
  if FApp.Prov.APIKey = '' then
  begin
    MessageDlg(Tr('还没填 API Key', 'No API key yet'),
      Tr('打开「设置」把 ', 'Open Settings and fill in the key for ') + FApp.Engine +
      Tr(' 的 Key 填上再发消息。', ' before sending.'), mtWarning, [mbOK], 0);
    OpenPage(dpSettings);
    Exit;
  end;
  { 两次收集：附件条里挑的（选图 / 截图 / 粘贴 / 拖放），加上输入框里手写的路径 }
  CollectImages(txt, imgs);
  imgs := MergeImages(FAttachedImgs, imgs);
  showImgs := imgs;
  if (Length(imgs) > 0) and (not VisionUsable) then
  begin
    { 模型看不了图也照样把缩略图画出来：用户得确认自己发了什么 }
    SetLength(imgs, 0);
    FStatusLabel.Caption := Tr('当前模型不支持看图，图片没有发出去（缩略图仍保留）',
      'The model cannot see images; they were not sent (thumbnails kept)');
  end;
  if (Length(showImgs) > 0) and DrawImages then
    { 用户自己发的图：跟自己的气泡一起靠右 }
    FChat.AddImages(showImgs, True);
  { 气泡里只放用户自己写的话：图片路径行（不管是附件条来的还是手写的）都不显示。
    ShowBubble=False 的场合：这句话在点「插话」时就画过了（回合结束后补偿跑的那一轮）。 }
  if ShowBubble then
  begin
    if TrimU(txt) = '' then
      FChat.AddUser(Tr('〔图片〕', '[image]'))
    else
      FChat.AddUser(RemoveImagePaths(txt));
  end;
  ClearAttachedImages;
  FStreamText := '';
  FStreamReason := '';
  if FFlushTimer <> nil then
    FFlushTimer.Enabled := False;
  FLastTool := -1;
  FReasonIdx := -1;
  ResetTurnTiming;
  SetBusy(True);
  FRunThread := TRunThread.CreateRun(Self, a, txt, imgs);
  Result := True;
end;

procedure TMainForm.StartPendingInterjects;
var
  a: TAgent;
  items: TInterjectArr;
  s: string;
  i, k: Integer;
  imgs: TStrArr;
begin
  a := FApp.Hub.ActiveAgent;
  if a = nil then
    Exit;
  if not a.TakeInterjects(items) then
    Exit;
  s := '';
  imgs := nil;
  for i := 0 to High(items) do
  begin
    if s <> '' then
      s := s + #10;
    s := s + items[i].Text;
    for k := 0 to High(items[i].Images) do
    begin
      SetLength(imgs, Length(imgs) + 1);
      imgs[High(imgs)] := items[i].Images[k];
    end;
  end;
  { 没赶上的插话不丢，直接作为下一轮跑。气泡在点「插话」时就画过了
    （这里把「排队中」标记去掉），所以不再补气泡（ShowBubble=False） }
  if (TrimU(s) <> '') or (Length(imgs) > 0) then
  begin
    ClearInterjectPending('');
    if FInterjectBlocks <> nil then
      FInterjectBlocks.Clear;
    { 图片跟着这一轮走：塞进附件条，StartRun 会按正常流程合并、按能力决定发不发 }
    if Length(imgs) > 0 then
      AddAttachedImages(imgs);
    { 点「插话」时缩略图已经画过，这里只补发送，不再画第二遍 }
    StartRun(s, False, Length(imgs) = 0);
  end;
end;

{ 两段式停止：
  第一次点「停止」= 请模型在这一步收尾（工具还在跑的话得等它回来）；
  键名随即变成「强制退出」，再点一次就不等了 —— 立刻放开界面，
  这一轮后续事件全部丢弃，线程交给孤儿回收（它跑完自己消失）。
  为什么要两段：很多工具调用是「差一点就完了」，直接砍掉会白跑一遍；
  但真卡住（长命令 / 网络半死不活）时用户得有条立刻脱身的路。 }
procedure TMainForm.DoStop(Sender: TObject);
var
  a: TAgent;
begin
  if not FBusy then
    Exit;
  if FStopHard then
  begin
    ForceQuitTurn;
    Exit;
  end;
  a := FApp.Hub.ActiveAgent;
  if a <> nil then
    a.Stop;
  FStopHard := True;
  FStopBtn.Caption := Tr('强制退出', 'Force quit');
  FStopBtn.Hint := Tr('不再等这一步，立刻退出本轮（工具可能仍在后台收尾）',
    'Stop waiting for this step and leave the turn now (a tool may still finish in the background)');
  FStatusLabel.Caption := Tr('已请求停止，等当前这一步收尾…（再点一次强制退出）',
    'Stop requested; waiting for the current step… (click again to force quit)');
end;

procedure TMainForm.ForceQuitTurn;
var
  p: PWxEvent;
begin
  { 记下这条线程：它之后发来的事件全部丢掉（工具跑完还会发 tool_result / turn_done） }
  if FRunThread <> nil then
    FAbortedTid := FRunThread.ThreadID
  else
    FAbortedTid := 0;
  { 队列里已经排好的事件统统扔掉：这一轮不要了，再往对话区里补半截文字更乱 }
  if FLock <> nil then
  begin
    FLock.Enter;
    try
      if FEvents <> nil then
      begin
        while FEvents.Count > 0 do
        begin
          p := PWxEvent(FEvents[0]);
          FEvents.Delete(0);
          Dispose(p);
        end;
      end;
    finally
      FLock.Leave;
    end;
  end;
  { 攒着没落的流式文字也一并丢掉，定格用时 }
  FStreamText := '';
  FStreamReason := '';
  if FFlushTimer <> nil then
    FFlushTimer.Enabled := False;
  FThinking := False;
  if FTurnStart <> 0 then
  begin
    FTurnEndMs := Integer(WxTickCount - FTurnStart);
    if FTurnEndMs < 1 then
      FTurnEndMs := 1;
  end;
  FChat.EndTurn;
  { 线程还在跑（可能卡在工具里）：挂到孤儿上，由定时器在它真的结束后回收 }
  if FRunThread <> nil then
  begin
    if FRunThread.Finished then
      FreeAndNil(FRunThread)
    else
    begin
      FOrphanThread := FRunThread;
      FRunThread := nil;
    end;
  end;
  { 这一轮被丢掉了，插话不会再交付：只把「排队中」去掉，正文留着 }
  ClearInterjectPending('');
  if FInterjectBlocks <> nil then
    FInterjectBlocks.Clear;
  FStopHard := False;
  SetBusy(False);
  FChat.AddNotice(Tr('已强制退出本轮。工具如果还在后台跑，结束后会自动收掉；这一步的结果不会出现在对话里。',
    'Turn force-quit. If a tool is still running in the background it will finish and be discarded; its result will not appear here.'));
  UpdateTimingDisplay;
end;

{ =========================================================
   定时任务
   ========================================================= }

procedure TMainForm.OnSchedTick(Sender: TObject);
var
  idx: TSchedIdxArr;
  i: Integer;
begin
  if FSched = nil then
    Exit;
  // 这里只判断「有没有到点」，真正跑不跑由 RunSchedTask 里的忙碌检查决定。
  // 注意 DueIndexes 会因为 LastRun 没更新而每次都返回同一个索引 —— 正因如此，
  // 忙的时候跳过也不会丢：空闲后的下一次 tick 自然还会命中。
  idx := FSched.DueIndexes(Now);
  for i := 0 to High(idx) do
    RunSchedTask(idx[i]);
end;

{ 定时任务共用的那个会话：没有就建一个（标题固定「定时任务」）。
  只建、不切换 —— 用户正在看的那个对话不该被这个动作换掉。 }
function TMainForm.EnsureSchedSession: string;
var
  want, got, err: string;
begin
  Result := '';
  want := '';
  if FSched <> nil then
    want := FSched.SessionID;
  { 注意：第三个参数是 out，不能把 want 自己传进去 —— out 的字符串在调用入口
    就会被清空，方法里读到的 wantID 已经是空串，于是每次都当「找不到」而新建
    一个会话（这个坑实测踩过：每跑一个任务就多一个「定时任务」会话）。 }
  got := '';
  if not FApp.Hub.EnsureSession(want, Tr('定时任务', 'Scheduled tasks'), got) then
    Exit;
  if (FSched <> nil) and (FSched.SessionID <> got) then
  begin
    FSched.SessionID := got;
    { 记不住只是下次多建一个，不值得打断用户 }
    FSched.Save(err);
  end;
  Result := got;
  { 一个会话都没有的时候（全新安装第一次启动就是这样）：把它设成当前会话。
    否则界面停在「还没有对话」的空状态，而侧栏里明明有一条「定时任务」，
    用户按回车发消息却没反应 —— ActiveAgent 是 nil，DoSend 直接退出了。
    有别的会话时不碰：那种情况下切换才是干扰。 }
  if FApp.Hub.ActiveID = '' then
  begin
    FApp.Hub.Switch(got);
    RefreshSessions;
    RefreshPurpose;
    RenderHistory;
  end;
end;

procedure TMainForm.AfterSchedRun;
begin
  RefreshSessions;
  RefreshState;
  { 只有一种情况动对话区：用户此刻正看着「定时任务」那个会话，而且自己没在
    跑一轮。其它时候一个像素都不改 —— 定时任务的存在感就该这么低。 }
  if FBusy or (FSched = nil) or (FSched.SessionID = '') then
    Exit;
  if FApp.Hub.ActiveID <> FSched.SessionID then
    Exit;
  RefreshPurpose;
  RenderHistory;
end;

function TMainForm.RunSchedNow(const taskID: string): string;
var
  i: Integer;
begin
  i := -1;
  if FSched <> nil then
    i := FSched.IndexOfID(taskID);
  if i < 0 then
  begin
    Result := Tr('找不到这条任务', 'Task not found');
    Exit;
  end;
  { 设置页点「立即执行」：走和到点触发**完全同一条路**（所以提示词类也在后台
    跑，设置窗口照常能用）。到没到点由 DueIndexes 判断，这里不看时间。 }
  Result := RunSchedTask(i);
end;

function TMainForm.RunSchedTask(i: Integer): string;
var
  t: TSchedTask;
  err, sid: string;
  ag: TAgent;
begin
  Result := '';
  if (FSched = nil) or (i < 0) or (i >= FSched.Count) then
  begin
    Result := Tr('找不到这条任务', 'Task not found');
    Exit;
  end;
  t := FSched[i];
  if not t.Enabled then
  begin
    Result := Tr('这条任务是停用状态', 'This task is disabled');
    Exit;
  end;
  { 同一时刻只跑一个定时任务：它们都往同一个会话里写，串起来更省事，也免得
    两个后台线程抢同一个 agent。这一轮没跑成的，下个 tick 还会命中。 }
  if (FSchedCmd <> nil) or (FSchedPrompt <> nil) then
  begin
    Result := Tr('上一个定时任务还在跑，等它结束', 'Another scheduled task is still running');
    Exit;
  end;

  sid := EnsureSchedSession;
  if sid = '' then
  begin
    Result := Tr('建不出「定时任务」会话', 'Cannot create the scheduled-tasks conversation');
    Exit;
  end;

  if t.Kind = skPrompt then
  begin
    { 没 Key 就跑不了模型：**不记 LastRun**，等用户填上 Key 后下一次 tick 补，
      否则这一轮就被静默吃掉了 }
    if FApp.Prov.APIKey = '' then
    begin
      Result := Tr('还没填 API Key', 'No API key yet');
      Exit;
    end;
    ag := FApp.Hub.AgentOf(sid);
    { 那个会话里已经有一轮在跑（用户自己发的也算）：等它结束，别插队 ——
      同一个 agent 上并行两个 Run 只会互相抢锁 }
    if (ag = nil) or ag.Running then
    begin
      Result := Tr('「定时任务」会话里正有一轮在跑', 'The scheduled-tasks conversation is busy');
      Exit;
    end;
    { 先记「执行中」：钉住 LastRun，否则同一次 tick 后面再判一次还会把它捞出来。
      这里用 MarkStart 而不是 MarkRun —— 跑完才算一次，别把 RunCount 记成两倍 }
    FSched.MarkStart(i, Now, Tr('执行中', 'running'));
    FSched.Save(err);
    // 后台跑：不切会话、不进 FBusy、正文不往对话区灌
    FSchedPrompt := TSchedPromptThread.CreateRun(Self, t.ID, ag, t.Content, FSched.Solo);
  end
  else
    // 命令结果直接写进那个会话，工作目录用会话自己的
    FSchedCmd := TSchedCmdThread.CreateRun(Self, t.ID, t.Title, t.Content,
      FApp.Hub.SessionWorkDir(sid));

  { 侧栏的时间戳 / 轮次要跟着变，但不切会话、不进忙碌态 }
  RefreshSessions;
end;

constructor TSchedCmdThread.CreateRun(f: TMainForm; const taskID: string;
  const title, cmd, wd: string);
begin
  FForm := f;
  FTaskID := taskID;
  FTitle := title;
  FCmd := cmd;
  FWorkDir := wd;
  FTimedOut := False;
  FreeOnTerminate := True;   // Done 里已经把 FForm.FSchedCmd 置空，自毁是安全的
  inherited Create(False);
end;

procedure TSchedCmdThread.Execute;
begin
  try
    FOut := RunShellCommand(FCmd, FWorkDir, 120, FTimedOut, FErr);
  except
    on E: Exception do
    begin
      FOut := '';
      FErr := E.Message;
    end;
  end;
  if not Terminated then
    Synchronize(@Done);
end;

procedure TSchedCmdThread.Done;
var
  err, body, status, sid: string;
  t: TSchedTask;
  pair: TMessageArr;
  ag: TAgent;
  i: Integer;
begin
  if FForm = nil then
    Exit;

  body := Trim(FOut);
  if body = '' then
    body := Tr('（无输出）', '(no output)');
  if Length(body) > 20000 then
    body := Copy(body, 1, 20000) + sLineBreak + '…';
  if FTimedOut then
    body := body + sLineBreak + sLineBreak + Tr('（超过 120 秒，已终止）',
      '(killed after 120 s)');
  if Trim(FErr) <> '' then
    body := body + sLineBreak + Tr('错误输出：', 'stderr: ') + sLineBreak + Trim(FErr);

  { 命令任务不经过模型，但结果也得有个落脚处：写进「定时任务」那个**固定会话**
    —— 取它现有的消息，追加「命令 + 输出」两条再落盘。不新建会话、不切当前会话，
    用户看到的界面不会因为跑了一条后台命令而翻页。 }
  sid := FForm.EnsureSchedSession;
  if sid <> '' then
  begin
    ag := FForm.FApp.Hub.AgentOf(sid);
    if (ag <> nil) and (not ag.Running) then
    begin
      i := FForm.FSched.IndexOfID(FTaskID);
      if i >= 0 then
        t := FForm.FSched[i]
      else
        t := EmptyTask;
      SetLength(pair, 2);
      pair[0] := NewMessage(RoleUser, Tr('[定时任务] ', '[Scheduled] ') +
        Trim(t.Title) + sLineBreak + FCmd);
      pair[1] := NewMessage(RoleAssistant, body);
      ag.Restore(ConcatMsgs(ag.Snapshot, pair));
      ag.PersistNow;
    end;
  end;

  if FTimedOut then
    status := Tr('超时', 'timeout')
  else if Trim(FErr) = '' then
    status := Tr('成功', 'ok')
  else
    status := Tr('失败：', 'failed: ') + Copy(Trim(FErr), 1, 60);
  FForm.FSchedCmd := nil;
  i := FForm.FSched.IndexOfID(FTaskID);
  if i >= 0 then
  begin
    FForm.FSched.MarkRun(i, Now, status);
    FForm.FSched.Save(err);
  end;
  FForm.AfterSchedRun;
end;

{ =========================================================
   提示词类定时任务：后台跑固定会话的 agent
   ========================================================= }

constructor TSchedPromptThread.CreateRun(f: TMainForm; const taskID: string;
  a: TAgent; const t: string; solo: Boolean);
begin
  FForm := f;
  FTaskID := taskID;
  FAgent := a;
  FText := t;
  FSolo := solo;
  FFailed := False;
  FNote := '';
  FreeOnTerminate := True;   // Done 里已经把 FForm.FSchedPrompt 置空，自毁是安全的
  inherited Create(False);
end;

procedure TSchedPromptThread.Sink(const Ev: TWxEvent);
begin
  { 正文 / 思考 / 工具事件一律不接：那些是给对话区逐字渲染用的，定时任务在后台
    跑，不该往用户眼前那个会话里灌字。只留错误，好在「上次运行」里说清楚。 }
  if Ev.Kind = evErr then
  begin
    FFailed := True;
    if Trim(FNote) = '' then
      FNote := Trim(Ev.Text);
  end;
end;

procedure TSchedPromptThread.Execute;
begin
  try
    // 无人值守：跑这一轮的时候审批一律放行，不弹框（弹了就没人点，永久挂起）
    FAgent.SetSilent(True);
    // 「只带本轮」：这一轮不把那个会话的历史发出去（摘下来的历史跑完会自动接回）
    FAgent.SetSolo(FSolo);
    try
      FAgent.Run(FText, @Sink);
    finally
      FAgent.SetSilent(False);
      FAgent.SetSolo(False);
    end;
  except
    on E: Exception do
    begin
      FFailed := True;
      FNote := E.Message;
    end;
  end;
  if not Terminated then
    Synchronize(@Done);
end;

procedure TSchedPromptThread.Done;
var
  err, status, sid: string;
  i: Integer;
  ag: TAgent;
  note: TMessageArr;
begin
  if FForm = nil then
    Exit;
  FForm.FSchedPrompt := nil;

  if not FFailed then
    status := Tr('成功', 'ok')
  else if Trim(FNote) = '' then
    status := Tr('失败', 'failed')
  else
    status := Tr('失败：', 'failed: ') + Copy(FNote, 1, 60);

  i := FForm.FSched.IndexOfID(FTaskID);
  if i >= 0 then
  begin
    FForm.FSched.MarkRun(i, Now, status);
    FForm.FSched.Save(err);
  end;

  { 失败要在那个会话里留一句话：否则用户只看到「上次运行：失败」，不知道错在哪。
    成功时什么都不追加 —— 模型自己的回答已经在历史里了。 }
  if FFailed then
  begin
    sid := FForm.FSched.SessionID;
    ag := FForm.FApp.Hub.AgentOf(sid);
    if (ag <> nil) and (not ag.Running) then
    begin
      SetLength(note, 1);
      note[0] := NewMessage(RoleAssistant, Tr('[定时任务没跑成] ', '[Scheduled task failed] ') +
        Copy(Trim(FNote), 1, 300));
      ag.Restore(ConcatMsgs(ag.Snapshot, note));
      ag.PersistNow;
    end;
  end;
  FForm.AfterSchedRun;
end;

procedure TMainForm.DoInputKey(Sender: TObject; var Key: Word; Shift: TShiftState);
var
  isEnter, comp: Boolean;
begin
  { Ctrl+V：剪贴板里是图就先落成本地文件、路径插到输入框；
    不拦的话 Memo 什么都不会粘（它只处理文本） }
  if (Key = Ord('V')) and (ssCtrl in Shift) and (not (ssShift in Shift)) then
    if TryPasteImage then
    begin
      Key := 0;
      Exit;
    end;

  if Key = VK_RETURN then
    isEnter := True
  else if Key = cVK_PROCESSKEY then
    // 输入法接管了这次按键：只有「物理回车按着」且「没在组词」才当回车
    isEnter := (GetKeyState(VK_RETURN) and $8000) <> 0
  else
    isEnter := False;

  // 只查一次输入法状态：ImmGetContext 本身会建上下文，连查两次结果可能不一样
  if isEnter then
    comp := ImeComposing(FInput.Handle)
  else
    comp := False;

  if isEnter and (not (ssShift in Shift)) and (not comp) then
  begin
    Key := 0;
    DoSend(nil);
  end;
end;

{ 有些输入法连 VK_PROCESSKEY 都不给，回车只以字符 #13 出现；这里兜一层。
  正常路径下 DoSend 已经把输入框清空，重复调用会因文本为空直接返回。 }
procedure TMainForm.DoFormKey(Sender: TObject; var Key: Word; Shift: TShiftState);begin
  // 只有「对话区里选中了文字、且输入框自己没有选区」时才接管 Ctrl+C，
  // 免得抢走输入框、设置页这些原生控件的复制。
  if (Key = Ord('C')) and (Shift = [ssCtrl]) then
  begin
    if FInput.SelLength > 0 then
      Exit;
    if FChat.CopySelection then
      Key := 0;
  end;
  // Ctrl+B 收起/展开侧栏（和大多数编辑器一致）
  if (Key = Ord('B')) and (Shift = [ssCtrl]) then
  begin
    DoToggleSide(nil);
    Key := 0;
  end;
end;

procedure TMainForm.DoInputChar(Sender: TObject; var Key: Char);begin
  if Key = #13 then
  begin
    Key := #0;
    DoSend(nil);
  end;
end;

procedure TMainForm.DoNewSession(Sender: TObject);
begin
  // 与本轮并跑会有两个问题：历史要等 Agent 的锁（界面卡住），
  // 这一轮的结果也会落到一个看不见的会话里。和「切会话」保持同一套提示。
  if FBusy then
  begin
    MessageDlg(Tr('先等一下', 'One moment'),
      Tr('这一轮还在跑，等它结束或点「停止」再新建对话。',
         'This turn is still running; wait for it or press Stop, then start a new chat.'),
      mtInformation, [mbOK], 0);
    Exit;
  end;
  FApp.Hub.NewSession;
  RefreshSessions;
  RefreshState;
  RefreshPurpose;
  RenderHistory;
  FStatusLabel.Caption := Tr('新对话，目录 ', 'New chat, folder ') + FApp.Hub.ActiveWorkDir;
  FInput.SetFocus;
end;

{ 旁看时的输入状态：只读，不能打字、不能发送（插话按钮也停用） }
procedure TMainForm.SyncPeekInput;
begin
  if FPeekID <> '' then
  begin
    FInput.Enabled := False;
    FSendBtn.Enabled := False;
  end
  else
  begin
    FInput.Enabled := True;
    UpdateSendEnabled;
  end;
end;

procedure TMainForm.DiscardPendingEvents;
var
  i: Integer;
begin
  { 这些事件属于「刚才被旁看的那个会话」。旁看结束时不放出来，是因为
    画面已经换成另一个会话了，放出来就会画错地方；那轮的结果已经由
    agent 的 FPersist 落到磁盘，切回去会用 RenderHistory 重画。 }
  FLock.Enter;
  try
    for i := 0 to FEvents.Count - 1 do
      Dispose(PWxEvent(FEvents[i]));
    FEvents.Clear;
    for i := 0 to FDeferred.Count - 1 do
      Dispose(PWxEvent(FDeferred[i]));
    FDeferred.Clear;
    FUIFrozen := False;
    FPending := 0;
  finally
    FLock.Leave;
  end;
  FStreamText := '';
  FStreamReason := '';
end;

{ 切换会话。运行中允许「只读旁看」别的会话：运行的那一轮照跑，界面只显示
  被点开会话的历史，输入禁用；等那一轮结束后自动落到旁看的会话上。 }
procedure TMainForm.DoPickSession(const id: string);
var
  inf: TSessionInfo;
  tid: string;
begin
  if id = FApp.Hub.ActiveID then
  begin
    { 点回正在跑的会话：结束旁看，把攒着的输出放出来 }
    if FPeekID <> '' then
    begin
      FPeekID := '';
      ThawUi;
      RefreshSessions;
      RenderHistory;
      SyncPeekInput;
      RefreshState;
      FStatusLabel.Caption := Tr('回到运行中的对话', 'Back to the running conversation');
    end;
    Exit;
  end;

  if FBusy then
  begin
    if id = FPeekID then
      Exit;
    { 进入旁看：先冻结实时输出（免得画到这个会话上），再画对方历史 }
    if FPeekID = '' then
      FreezeUi;
    FPeekID := id;
    RefreshSessions;      // 让侧栏高亮落到「正在查看」的会话上
    RenderPeek(id);
    SyncPeekInput;
    RefreshPurpose;
    tid := FApp.Hub.ActiveID;
    if not SessInfoOf(tid, inf) then
      inf.Title := tid;
    FStatusLabel.Caption := Format(Tr(
      '「%s」仍在运行中：这里是只读查看，不能输入；那一轮结束后会自动切到这里',
      '"%s" is still running: this is a read-only view; it will switch here when that turn ends'),
      [inf.Title]);
    Exit;
  end;

  if FPeekID <> '' then
  begin
    FPeekID := '';
    ThawUi;
  end;
  FApp.Hub.Switch(id);
  RefreshSessions;
  RefreshState;
  RefreshPurpose;
  RenderHistory;
  SyncPeekInput;
  FInput.SetFocus;
end;

procedure TMainForm.DoToggleRO(Sender: TObject);
begin
  FApp.Hub.SetReadOnly(not FApp.Hub.IsReadOnly);
  RefreshState;
end;

procedure TMainForm.DoToggleDetail(Sender: TObject);
begin
  FDetail := not FDetail;
  FTbDetail.Checked := FDetail;
  FTbDetail.Caption := IfThenStr(FDetail, Tr('收起后台操作', 'Hide tool calls'),
    Tr('展开后台操作', 'Show tool calls'));
  FChat.SetDetail(FDetail);
  { 左侧只剩一个「+」，宽度不随状态变，提示行的位置不用再算 }
  RefreshVisionUI;
end;

procedure TMainForm.ApplySidebar(b: Boolean);
begin
  FSide.Visible := b;
  if b then
  begin
    FTbSide.Caption := '«';
    FTbSide.Hint := Tr('隐藏侧栏（Ctrl+B）', 'Hide sidebar (Ctrl+B)');
  end
  else
  begin
    FTbSide.Caption := '»';
    FTbSide.Hint := Tr('显示侧栏（Ctrl+B）', 'Show sidebar (Ctrl+B)');
  end;
  { 侧栏一收一放，对话区宽度跟着变。宽度变化理论上会触发 Resize 重排，
    但块级排版缓存是按客户区宽度比对的，这里显式刷一遍更稳：
    气泡与工具卡都要按新宽度重新折行，不能留着旧宽度算出来的行数 }
  if FChat <> nil then
    FChat.RefreshLayout;
end;

procedure TMainForm.DoToggleSide(Sender: TObject);
begin
  ApplySidebar(not FSide.Visible);
  // 只在这条路径落盘：启动时套用配置不该反写文件
  FApp.Hub.SetSidebarVisible(FSide.Visible);
end;

procedure TMainForm.DoAskDetail(Sender: TObject);
begin
  DoToggleDetail(nil);
end;

procedure TMainForm.DoPickExample(const s: string);
begin
  FInput.Lines.Text := s;
  FInput.SelStart := Length(FInput.Lines.Text);
  FInput.SetFocus;
end;

{ 「+」菜单：添加入口只剩下一个按钮，点开再选具体是哪种。
  菜单项在这里重建，晚一点也不行 —— LCL 的菜单命令要等 TrackPopupMenu 返回后
  才分发，在回调里重建/释放菜单项，那一下点击就石沉大海。 }
procedure TMainForm.DoPlusMenu(Sender: TObject);
var
  p: TPoint;

  procedure Add(const cap: string; fn: TNotifyEvent);
  var
    it: TMenuItem;
  begin
    it := TMenuItem.Create(FPlusMenu);
    it.Caption := cap;
    it.OnClick := fn;
    FPlusMenu.Items.Add(it);
  end;

begin
  if (FPlusMenu = nil) or (FTbPlus = nil) then
    Exit;
  while FPlusMenu.Items.Count > 0 do
    FPlusMenu.Items[0].Free;

  Add(Tr('添加文件…', 'Add files…'), @DoAddFiles);
  { 看图能力跟着模型走：纯文本会话里既没有 screenshot 工具、也发不了图片附件，
    这两项就干脆不列出来，免得点了只换来一句「当前模型看不了图」。
    判断和 RefreshVisionUI 共用 VisionUsable，两处不会说岔。 }
  if VisionUsable then
  begin
    Add(Tr('截图…', 'Screenshot…'), @DoShot);
    Add(Tr('添加图片…', 'Add image…'), @DoAddImages);
  end;

  { 贴在按钮左下角弹出，菜单不会压住按钮本身 }
  p := FTbPlus.ClientToScreen(Point(0, FTbPlus.Height + 2));
  FPlusMenu.PopUp(p.X, p.Y);
end;

{ 添加文件：只把路径插进输入框，不把正文塞进上下文。
  理由是大文件直接塞会一口吃掉半个窗口，而且用户可能只是想「问这个文件」；
  交给模型 read_file 按需读，路径就是它认识的参数。 }
procedure TMainForm.DoAddFiles(Sender: TObject);
var
  dlg: TOpenDialog;
  paths: TStrArr;
  i: Integer;
  oldText, newText: string;
begin
  dlg := TOpenDialog.Create(Self);
  try
    dlg.Title := Tr('添加文件到对话', 'Add files to the chat');
    dlg.Options := [ofFileMustExist, ofAllowMultiSelect, ofPathMustExist, ofEnableSizing];
    dlg.Filter := Tr('所有文件 (*.*)|*.*', 'All files (*.*)|*.*');
    if FApp.Hub.ActiveWorkDir <> '' then
      dlg.InitialDir := FApp.Hub.ActiveWorkDir;
    if not dlg.Execute then
      Exit;
    SetLength(paths, dlg.Files.Count);
    for i := 0 to dlg.Files.Count - 1 do
      paths[i] := dlg.Files[i];
    oldText := FInput.Lines.Text;
    newText := AppendFilePaths(oldText, paths);
    if newText = oldText then
    begin
      FStatusLabel.Caption := Tr('这些文件已经在输入框里了', 'Those files are already in the box');
      FInput.SetFocus;
      Exit;
    end;
    FInput.Lines.Text := newText;
    FInput.SelStart := Length(newText);
    FInput.SetFocus;
    FStatusLabel.Caption := Format(Tr('已添加 %d 个文件，按 Enter 发送',
      '%d file(s) added — press Enter to send'), [Length(paths)]);
  finally
    dlg.Free;
  end;
end;

procedure TMainForm.CollectImages(const txt: string; out imgs: TStrArr);
var
  i: Integer;
  ln: string;
  lines: TStringList;
begin
  SetLength(imgs, 0);
  if TrimU(txt) = '' then
    Exit;
  lines := TStringList.Create;
  try
    lines.Text := txt;
    for i := 0 to lines.Count - 1 do
    begin
      ln := TrimU(lines[i]);
      { 只认「整行就是一个图片路径」：正文里顺嘴提到 report.png 不该被当成附件 }
      if (ln <> '') and IsImageFile(ln) and FileExistsU(ln) then
      begin
        SetLength(imgs, Length(imgs) + 1);
        imgs[High(imgs)] := ln;
      end;
    end;
  finally
    lines.Free;
  end;
end;

procedure TMainForm.DoAddImages(Sender: TObject);
var
  dlg: TOpenDialog;
  paths: TStrArr;
  imgs: TStrArr;
  i: Integer;
  oldText, newText: string;
begin
  if not VisionUsable then
  begin
    FStatusLabel.Caption := Tr('当前模型不支持看图（或图片上传已关闭），先在设置里换模型或打开开关',
      'The model cannot see images (or upload is off); switch model or enable it in Settings');
    Exit;
  end;
  dlg := TOpenDialog.Create(Self);
  try
    dlg.Title := Tr('添加图片到对话', 'Add images to the chat');
    dlg.Options := [ofFileMustExist, ofAllowMultiSelect, ofPathMustExist, ofEnableSizing];
    dlg.Filter := Tr('图片 (*.png;*.jpg;*.jpeg;*.bmp;*.gif)|*.png;*.jpg;*.jpeg;*.bmp;*.gif|所有文件 (*.*)|*.*',
      'Images (*.png;*.jpg;*.jpeg;*.bmp;*.gif)|*.png;*.jpg;*.jpeg;*.bmp;*.gif|All files (*.*)|*.*');
    if FApp.Hub.ActiveWorkDir <> '' then
      dlg.InitialDir := FApp.Hub.ActiveWorkDir;
    if not dlg.Execute then
      Exit;
    SetLength(paths, dlg.Files.Count);
    for i := 0 to dlg.Files.Count - 1 do
      paths[i] := dlg.Files[i];
    { 0.53：不再把图片路径塞进输入框（一串 C://... 很难看，也容易被误当正文），
      改成挂到附件条上；发送时自动带上 }
    AddAttachedImages(paths);
    FStatusLabel.Caption := Format(Tr('已附加 %d 张图片，按 Enter 一起发给模型',
      '%d image(s) attached — press Enter to send them along'), [Length(FAttachedImgs)]);
  finally
    dlg.Free;
  end;
end;

procedure TMainForm.DoShot(Sender: TObject);
var
  path, err: string;
  res: TSnipResult;
  oldText, newText: string;
  one: TStrArr;
begin
  if not VisionUsable then
  begin
    FStatusLabel.Caption := Tr('当前模型不支持看图（或图片上传已关闭），先在设置里换模型或打开开关',
      'The model cannot see images (or upload is off); switch model or enable it in Settings');
    Exit;
  end;
  { 框选：遮罩上拖出哪块就截哪块。想整屏就双击（见 wxsnip 里的提示行），
    所以这里不再提供「不选区直接整屏」的另一条路 —— 两条路只会让人猜。
    WZXP 自己的窗口（主窗 + 可能的浮窗）由 SnipRegion 在抓屏前统一隐藏、
    截完恢复 —— 不要在这里再 Hide 主窗，会和那边的枚举隐藏打架。 }
  res := SnipRegion(FApp.Hub.ActiveWorkDir, path, err);
  case res of
    srCancelled:
      begin
        FStatusLabel.Caption := Tr('已取消截图', 'Screenshot cancelled');
        Exit;
      end;
    srFailed:
      begin
        FStatusLabel.Caption := Tr('截图失败：', 'Screenshot failed: ') + err;
        Exit;
      end;
  end;
  SetLength(one, 1);
  one[0] := path;
  AddAttachedImages(one);
  FStatusLabel.Caption := Format(
    Tr('已截取选区（%s），按 Enter 发给模型',
       'Selection captured (%s) — press Enter to send'),
    [ExtractFileName(path)]);
end;

procedure TMainForm.RefreshVisionUI;
var
  ok: Boolean;
begin
  ok := VisionUsable;
  if FTbPlus = nil then
    Exit;
  { 「+」按钮本身一直在（添加文件跟能不能看图没关系），变的是菜单里那两项，
    由 DoPlusMenu 每次弹出时按 VisionUsable 现判。这里只同步悬停提示，
    免得提示里写着「截图」、点开却没有。
    提示词那边同步处理（wxprompt.VisionPromptNote 只在能用时拼进 system），
    不然模型会去调一个没注册的工具。 }
  if ok then
    FTbPlus.Hint := Tr('添加文件 / 截图 / 添加图片', 'Add files / Screenshot / Add image')
  else
    FTbPlus.Hint := Tr('添加文件', 'Add files');
end;

procedure TMainForm.DoClearChat(Sender: TObject);
begin
  if FBusy then
    Exit;
  if MessageDlg(Tr('清空对话', 'Clear chat'),
    Tr('清空当前会话的历史（磁盘存档也会删掉，摘要与目录设置保留）。',
       'Clear the history of this conversation (the disk copy goes too; notes and folder settings stay).'),
    mtConfirmation, [mbYes, mbNo], 0) <> mrYes then
    Exit;
  FApp.Hub.ResetActive;
  FChat.Clear;
  FLastTool := -1;
  FReasonIdx := -1;
  RefreshSessions;
  RefreshState;
end;

procedure TMainForm.DoPurposePicked(Sender: TObject);
var
  m: TMemoStore;
  err, val: string;
begin
  m := FApp.Hub.ActiveMemo;
  if m = nil then
  begin
    FStatusLabel.Caption := Tr('记录目的失败：会话未就绪',
      'Could not save purpose: conversation not ready');
    Exit;
  end;
  if FPurpose.ItemIndex >= 0 then
    val := FPurpose.Items[FPurpose.ItemIndex]
  else
    val := FPurpose.CustomText;
  if TrimU(val) = m.Purpose then
    Exit;
  if m.SetPurpose(TrimU(val), err) then
    FStatusLabel.Caption := Tr('目的已记录：', 'Purpose saved: ') +
      IfThenStr(m.Purpose = '', Tr('(清空)', '(cleared)'), m.Purpose)
  else
    FStatusLabel.Caption := Tr('记录目的失败：', 'Could not save purpose: ') + err;
  RefreshPurpose;
end;

procedure TMainForm.OpenPage(p: TDlgPage);
var
  r: TDlgResult;
  e: string;
begin
  FThemeAtOpen := CurrentThemeId;
  { 模态窗口开着的时候，主线程要同时伺候两套消息循环：对话框的重绘，
    加上后台线程一直灌进来的流式事件。后者每条都要重排超长气泡，
    于是点一下侧边按钮，主窗口就连续几秒不响应（实测 WM_NULL 全部超时）。
    这里把界面侧的事件消费冻住，关窗后一次性补播。 }
  FreezeUi;
  try
    r := ShowHubDialog(FApp.Hub, FApp, p);
  finally
    ThawUi;
  end;
  // 设置窗口里可能换了配色，回来把主界面整体刷一遍
  if CurrentThemeId <> FThemeAtOpen then
  begin
    SetTheme(CurrentThemeId);
    FChat.Invalidate;
  end;
  // 换了字体/字号：原生控件在设置窗口里已经就地换好了，自绘的对话区要重排；
  // 侧栏那两块自绘区（底部状态、会话列表）的行距是量出来的，也得重量一遍
  if r.UiChanged then
  begin
    FChat.RefreshLayout;
    FSideFoot.SyncMetrics;
    FSessionList.SyncMetrics;
    SyncArchBar;      // 归档条高度也得跟着字号走，不然 12pt 时那行字被裁
    SyncStatusBar;
    FSide.Invalidate;
  end;
  // 换了界面语言：控件上的字是建的时候定的，得统一重取一遍。
  // 这里不看 LangChanged —— 那个标志依赖「保存前后全局语言状态」的对比，
  // 一旦有别的路径提前改过全局语言就会漏刷，表现成「切了英文界面还是中文」。
  // Relocalize 只是重取几个 Caption，没换语言时等于原地重设，代价可以忽略。
  Relocalize;
  RefreshSessions;
  RefreshState;
  RefreshPurpose;
  if r.DirChanged then
    FChat.AddNotice(Tr('工作目录已切换为 ', 'Working folder switched to ') + FApp.Hub.ActiveWorkDir);
  { 设置里的「定时任务」页是即时存盘的，关窗后内存里那份可能已经过期。
    重读一次；读坏了也不弹框，原来的表继续用。 }
  if FSched <> nil then
  begin
    e := '';
    if not FSched.Load(e) then
      FChat.AddNotice('! ' + Tr('定时任务表读取失败，仍在用上一份：', 'Cannot read the schedule, keeping the previous one: ') + e);
  end;
end;

{ 语言切换后重取静态文案。自绘的控件（侧栏状态、会话列表、对话区）
  在 Paint 里现取词，所以只要 Invalidate；只有 Caption 定死的这几个要重设。 }
procedure TMainForm.Relocalize;
begin
  FNavNew.Caption := Tr('+  新对话', '+  New chat');
  FNavSet.Caption := Tr('设置', 'Settings');
  FAboutLink.Caption := Tr('关于', 'About');
  FAboutLink.Hint := Tr('关于 WZXP：这个软件是干什么的', 'About WZXP');
  FTbSide.Hint := IfThenStr(FSide.Visible, Tr('隐藏侧栏（Ctrl+B）', 'Hide sidebar (Ctrl+B)'),
    Tr('显示侧栏（Ctrl+B）', 'Show sidebar (Ctrl+B)'));
  FChipRO.Caption := Tr('只读', 'RO');
  FPurposeLbl.Caption := Tr('工作目的', 'Purpose');
  RefreshPurpose;
  FTbRO.Caption := IfThenStr(FApp.Hub.IsReadOnly, Tr('只读中', 'Read-only on'),
    Tr('只读模式', 'Read-only'));
  FTbDetail.Caption := IfThenStr(FDetail, Tr('收起后台操作', 'Hide tool calls'),
    Tr('展开后台操作', 'Show tool calls'));
  FTbClear.Caption := Tr('清空对话', 'Clear chat');
  { 「+」的提示随能不能看图变（见 RefreshVisionUI），这里不写死 }
  RefreshVisionUI;
  FSendBtn.Caption := Tr('发送', 'Send');
  if FBusy then
    FSendBtn.Caption := Tr('插话', 'Interject');
  FStopBtn.Caption := Tr('停止', 'Stop');
  UpdateSendEnabled;
  FStatusLabel.Caption := Tr('就绪', 'Ready');
  if FBusy and FThinking then
    UpdateTopThinking
  else
    FTopStatus.Caption := Tr('就绪', 'Ready');
  if FTrayRestore <> nil then
  begin
    FTrayRestore.Caption := Tr('显示主窗口', 'Show window');
    FTrayExit.Caption := Tr('退出', 'Exit');
  end;
  FChat.Invalidate;
  FSideFoot.Invalidate;
  FSessionList.Invalidate;
  Invalidate;
end;

procedure TMainForm.DoOpenSettings(Sender: TObject); begin OpenPage(dpSettings); end;
procedure TMainForm.DoOpenTheme(Sender: TObject); begin OpenPage(dpTheme); end;

procedure TMainForm.DoOpenAbout(Sender: TObject);
begin
  ShowAboutDialog(Self);
end;

procedure TMainForm.SetTheme(id: TThemeId);
begin
  // 设置窗口里已经切过的话，全局色板就是新的，这里只补一次整窗换色
  if id <> CurrentThemeId then
    ApplyTheme(id);
  RestyleTree(Self, ThemeAt(Ord(FShownTheme)));
  FShownTheme := id;
  FChat.Invalidate;
  Invalidate;
  SaveThemePref(id);
end;

procedure TMainForm.SaveThemePref(id: TThemeId);
begin
  { 走 Hub 落盘：它拿着 FCfg 的内存副本，自己写文件会被下一次 PersistLocked 覆盖 }
  FApp.Hub.SaveThemeKey(ThemeAt(Ord(id)).Key);
end;
procedure TMainForm.DoOpenTools(Sender: TObject); begin OpenPage(dpTools); end;
procedure TMainForm.DoOpenSkills(Sender: TObject); begin OpenPage(dpSkills); end;
procedure TMainForm.DoOpenMemory(Sender: TObject); begin OpenPage(dpMemory); end;
procedure TMainForm.DoOpenMcp(Sender: TObject); begin OpenPage(dpMCP); end;
procedure TMainForm.DoOpenDir(Sender: TObject); begin OpenPage(dpDir); end;

procedure TMainForm.DoTimer(Sender: TObject);
var
  t0: DWORD;
begin
  // 回合结束后仍在写快照的线程：结束了就顺手释放
  if (FOrphanThread <> nil) and FOrphanThread.Finished then
    FreeAndNil(FOrphanThread);
  if FOrphanThread = nil then
    FAbortedTid := 0;
  { 速度每 5 秒采一次，忙不忙都算：空闲时增量为 0，速度自然归 0 }
  SampleTokenSpeed;
  { 窗口拖动后两家宽度要重算：忙的时候不走 RefreshState，这里补一手 }
  LayoutStatusBar;
  UpdateTimingDisplay;
  if FBusy then
    UpdateTopThinking
  else
  begin
    t0 := WxTickCount;
    RefreshState;
    if WxTickCount - t0 > 20 then
      PerfNote(Format('refreshstate cost=%d ms', [WxTickCount - t0]));
  end;
end;

procedure TMainForm.DoShowForm(Sender: TObject);
begin
  if CurrentTheme.Dark then
    DarkenWindow(Handle);    // 深色主题才配暗标题栏
  FInput.SetFocus;
  { 依赖检查放队列里：先让窗口画出来，再花那几百毫秒去起进程问版本 }
  Application.QueueAsyncCall(@DoStartupDeps, 0);
end;

function TMainForm.DoApproveTool(const toolName, argsJSON: string): TApproveDecision;
begin
  Result := AskToolApproval(toolName, argsJSON);
end;

procedure TMainForm.DoStartupDeps(Data: PtrInt);
var
  sn: TConfigSnapshot;
  missing: TStrArr;
  u: TConfigUpdate;
  fake, prompt, err: string;

  procedure AddMissing(const key: string);
  var
    k: Integer;
  begin
    for k := 0 to High(missing) do
      if missing[k] = key then
        Exit;
    SetLength(missing, Length(missing) + 1);
    missing[High(missing)] := key;
  end;

  { 这一项开着、而且确实找不到可执行文件，才算「缺」。
    找到的不做任何事 —— 程序从不升级 / 重装已有的运行环境。 }
  procedure Check(const key: string; enabled: Boolean);
  begin
    if enabled and (not DetectDep(key).Found) then
      AddMissing(key);
  end;

begin
  sn := FApp.Hub.ConfigSnapshot;
  // 开发期自检：WXD_FAKE_MISSING=python,node,bash 时跳过真实探测，假装这几样没装。
  // 本机通常都有，靠它验证「启动检测 → 确认框 → 发消息让模型装」这条链路。
  fake := LowerCase(Trim(GetEnvironmentVariable('WXD_FAKE_MISSING')));
  SetLength(missing, 0);
  if fake <> '' then
  begin
    if Pos('python', fake) > 0 then
      AddMissing('python');
    if Pos('node', fake) > 0 then
      AddMissing('node');
    if Pos('bash', fake) > 0 then
      AddMissing('bash');
  end
  else
  begin
    Check('python', sn.CheckPython);
    Check('node', sn.CheckNode);
    Check('bash', sn.CheckBash);
  end;
  if Length(missing) = 0 then
    Exit;

  if FBusy then
  begin
    // 正在跑就别插一句进去抢这一轮，也别在这时候弹模态框打断
    FStatusLabel.Caption := Tr('检测到缺少运行环境，等这一轮结束再让它装',
      'Missing runtimes detected; install them once this turn finishes');
    Exit;
  end;

  { 先问一句再动手。三个出口：稍后（这次什么都不做）、以后不再提示（关掉三个
    自检开关并落盘）、让模型安装（下面继续，把安装说明发进对话）。
    装环境的动作本身交给模型：它有 shell 工具，装完还能当场跑 --version 验。 }
  PerfNote('[自检] 缺少运行环境：' + JoinStr(missing, '、'));
  case AskMissingDeps(missing) of
    dcLater:
      Exit;
    dcNeverAsk:
      begin
        u := NewConfigUpdate;
        u.CheckPython := NewOptBool(False);
        u.CheckNode := NewOptBool(False);
        u.CheckBash := NewOptBool(False);
        if FApp.Hub.Apply(u, err) then
          FApp.Hub.PersistConfig;
        FStatusLabel.Caption := Tr('已关闭启动时的运行环境检查',
          'Startup runtime checks are now off');
        Exit;
      end;
  end;

  prompt := DepInstallPrompt(missing, FApp.Env);

  if TrimU(FInput.Lines.Text) <> '' then
  begin
    // 用户已经开始打字了：不覆盖、也不擅自发出去
    PerfNote('[自检] 输入框里有草稿，安装说明没有发出去');
    Exit;
  end;

  FInput.Lines.Text := prompt;
  FInput.SelStart := 0;

  if FApp.Prov.APIKey = '' then
  begin
    // 没有 key 发不出去（DoSend 会弹「还没填 API Key」），把话留在框里，
    // 填好 key 按一下回车就行
    PerfNote('[自检] 没有 API Key，安装说明留在输入框');
    FStatusLabel.Caption := Tr('缺少运行环境：填好 API Key 后按回车发送，让模型自己装',
      'Runtimes missing: fill in the API key, then press Enter to let the model install them');
    Exit;
  end;

  PerfNote('[自检] 已把安装说明发给模型');
  DoSend(nil);
  FStatusLabel.Caption := Tr('缺少运行环境，已让模型自己安装…',
    'Runtimes missing; asking the model to install them…');
end;

procedure TMainForm.DoCloseForm(Sender: TObject; var CanClose: TCloseAction);
var
  a: TAgent;
begin
  { 关窗先问设置页的「关窗后继续运行」开关：勾上就只隐藏窗口，定时器、agent
    线程、定时任务全部照常运行，托盘图标接手；取消勾选（或托盘点退出）才真退出。
    开关值从 Hub 读（设置保存后已更新），FTrayForceExit 只用于托盘「退出」。 }
  if (not FTrayForceExit) and FApp.Hub.IsKeepInTray and (FTray <> nil) then
  begin
    CanClose := caNone;              // 取消 LCL 的默认销毁
    Hide;
    FTray.Visible := True;
    Exit;
  end;

  // 真退出：收尾定时器/线程、落盘、关子系统
  FTimer.Enabled := False;
  if FFlushTimer <> nil then
    FFlushTimer.Enabled := False;
  a := FApp.Hub.ActiveAgent;
  if a <> nil then
    a.Stop;
  if FRunThread <> nil then
  begin
    FRunThread.WaitFor;
    FreeAndNil(FRunThread);
  end;
  // 仍在收尾的线程也要等：它还会回调 OnAgentEvent，窗体先释放就会踩空
  if FOrphanThread <> nil then
  begin
    FOrphanThread.WaitFor;
    FreeAndNil(FOrphanThread);
  end;
  FApp.Hub.PersistConfig;
  FApp.Shutdown;
  if FTray <> nil then
    FTray.Visible := False;
  CanClose := caFree;
end;

{ =========================================================
   事件回传
   ========================================================= }

procedure TMainForm.OnAgentEvent(const Ev: TWxEvent);
var
  p, last: PWxEvent;
  needPost: Boolean;
begin
  { 这一轮已经被强制退出：它的线程还在后台收尾，发回来的东西一律不要 }
  if (FAbortedTid <> 0) and (GetCurrentThreadId = FAbortedTid) then
    Exit;
  New(p);
  p^ := Ev;
  needPost := False;
  FLock.Enter;
  try
    if FUIFrozen then
    begin
      // 冻结中：连续的文字 / 思考块直接并进上一条，别攒成几千个事件
      if (FDeferred.Count > 0) and
         ((Ev.Kind = kText) or (Ev.Kind = kReasoning)) then
      begin
        last := PWxEvent(FDeferred[FDeferred.Count - 1]);
        if last^.Kind = Ev.Kind then
        begin
          if Ev.Kind = kText then
            last^.Text := last^.Text + Ev.Text
          else
            last^.Reasoning := last^.Reasoning + Ev.Reasoning;
          Dispose(p);
          Exit;
        end;
      end;
      FDeferred.Add(p);
      Exit;
    end;
    FEvents.Add(p);
    needPost := FPending = 0;
    FPending := 1;
  finally
    FLock.Leave;
  end;
  if needPost then
    Application.QueueAsyncCall(@AsyncFlush, 0);
end;

procedure TMainForm.AsyncFlush(Data: PtrInt);
var
  tmp: TList;
  i: Integer;
  p: PWxEvent;
  t0: DWORD;
begin
  tmp := TList.Create;
  t0 := WxTickCount;
  try
    FLock.Enter;
    try
      FPending := 0;
      for i := 0 to FEvents.Count - 1 do
        tmp.Add(FEvents[i]);
      FEvents.Clear;
    finally
      FLock.Leave;
    end;
    for i := 0 to tmp.Count - 1 do
    begin
      p := PWxEvent(tmp[i]);
      HandleEvent(p^);
      Dispose(p);
    end;
    PerfNote(Format('flush n=%d frozen=%d cost=%d ms',
      [tmp.Count, Ord(FUIFrozen), WxTickCount - t0]));
  finally
    tmp.Free;
  end;
end;

procedure TMainForm.HandleEvent(const Ev: TWxEvent);
var
  ok: Boolean;
  t0: DWORD;
  stepMs: Integer;
begin
  { 任何「非流式」事件之前，先把攒着的流式文字落到气泡里：
    否则工具卡会插到正文前面，回合结束时最后几个字也会丢 }
  if (Ev.Kind <> kText) and (Ev.Kind <> kReasoning) then
    FlushStream;

  if Ev.Kind = evTurnStarted then
  begin
    FThinking := True;
    SetBusy(True);
    UpdateTopThinking;
    Exit;
  end;

  if Ev.Kind = evInterject then
  begin
    { 先处理「用户插话」这一路：气泡和缩略图在点「插话」时就画过了，
      这里再画就是重影，只需把「排队中」那行去掉 }
    if Ev.FromUser then
    begin
      DeliverInterjectPending(Ev.Text);
      FStatusLabel.Caption := Tr('插话已交给模型', 'Interjection delivered to the model');
      Exit;
    end;
    { 两条来路：
      1) 工具给的图（read_image / screenshot 喂模型，show_image 只给用户看）
         —— 先摆缩略图；带说明文字的再补一个气泡；
      2) 用户插话 —— 气泡在点「插话」时已经画过了，这里不能再画一遍。 }
    if Length(Ev.Images) > 0 then
      FChat.AddImages(Ev.Images);
    if TrimU(Ev.Text) <> '' then
    begin
      { 插话现在才真正进上下文（工具已跑完）：把「排队中」换成正式正文 }
      if Length(Ev.Images) = 0 then
        ClearInterjectPending(Ev.Text)
      else if IsSystemCaption(Ev.Text) then
        { 系统注记（工具图说明 / 附带 N 张图片）：左对齐灰字，别伪装成用户说的话 }
        FChat.AddNotice(Trim(Ev.Text))
      else
        FChat.AddUser(Ev.Text);
    end;
    FStatusLabel.Caption := Tr('插话已交给模型', 'Interjection delivered to the model');
    Exit;
  end;

  if Ev.Kind = kText then
  begin
    if Ev.Text <> '' then
    begin
      { 每一段正文前的等待算一次「思考」，工具返回后会重新起算 }
      if not FThinkFixed then
      begin
        stepMs := Integer(WxTickCount - FPhaseStart);
        Inc(FThinkMs, stepMs);
        FThinkFixed := True;
        FChat.SetReasonDuration(WxFmtDuration(stepMs));
        UpdateTimingDisplay;
      end;
      { 开始吐正文 = 不再等模型，顶栏退出「思考中」 }
      FThinking := False;
      FTopStatus.Caption := Tr('输出中 …', 'Writing …');
      FStreamText := FStreamText + Ev.Text;
      QueueFlush;
    end;
    Exit;
  end;

  if Ev.Kind = kReasoning then
  begin
    if FDetail and (Ev.Reasoning <> '') then
    begin
      FStreamReason := FStreamReason + Ev.Reasoning;
      QueueFlush;
    end;
    Exit;
  end;

  if Ev.Kind = evToolDispatch then
  begin
    { 没吐正文直接调工具：这一段也算一次模型思考用时 }
    if not FThinkFixed then
    begin
      stepMs := Integer(WxTickCount - FPhaseStart);
      Inc(FThinkMs, stepMs);
      FThinkFixed := True;
      FChat.SetReasonDuration(WxFmtDuration(stepMs));
    end;
    FLastTool := FChat.AddTool(Ev.Tool.Name, Ev.Tool.Args);
    FThinking := False;
    FTopStatus.Caption := Tr('执行 ', 'Running ') + Ev.Tool.Name + ' …';
    Exit;
  end;

  if Ev.Kind = evToolResult then
  begin
    ok := Ev.Tool.Err = '';
    if FLastTool >= 0 then
      FChat.SetToolResult(FLastTool, ok, Ev.Tool.Output, Ev.Tool.Err);
    Inc(FToolMs, Ev.Tool.ElapsedMs);
    FChat.SetToolDuration(FLastTool, WxFmtDuration(Ev.Tool.ElapsedMs));
    { 工具返回后，模型重新思考，新的一段从这一刻开始计时 }
    FPhaseStart := WxTickCount;
    FThinkFixed := False;
    FThinking := True;
    UpdateTopThinking;
    UpdateTimingDisplay;
    Exit;
  end;

  if Ev.Kind = evNotice then
  begin
    if Ev.Text <> '' then
      FChat.AddNotice(Ev.Text);
    Exit;
  end;

  if Ev.Kind = evErr then
  begin
    FChat.AddErr(Ev.Err);
    FStatusLabel.Caption := Tr('出错：', 'Error: ') + Ev.Err;
    FThinking := False;
    FTopStatus.Caption := Tr('出错', 'Error');
    Exit;
  end;

  if Ev.Kind = evUsage then
  begin
    { 用量统一走会话总值（Hub 那边按整个 Agent 累计），这里只把新数字刷出来；
      不做本轮累加：工具循环每步都会重送整段上下文，累加出来的是重复量 }
    SampleTokenSpeed;
    UpdateTimingDisplay;
    RefreshState;
    Exit;
  end;
  if Ev.Kind = evFold then
  begin
    { 模型压缩折叠完成后把摘要摊在对话区（默认展开）。以前只留一条普通提示，
      用户根本看不到模型到底记住了什么；会话重新打开后这两条路径也统一了。 }
    FChat.AddFoldBlock(
      Tr('早期对话的摘要（模型压缩）', 'Summary of earlier messages (model-compressed)'),
      Ev.Text);
    Exit;
  end;

  if Ev.Kind = evContext then
  begin
    RefreshState;
    Exit;
  end;

  if Ev.Kind = evTurnDone then
  begin
    { 用时定格，之后空闲时的每秒刷新只动速度，不再让「本轮用时」继续涨 }
    FThinking := False;
    if FTurnStart <> 0 then
    begin
      FTurnEndMs := Integer(WxTickCount - FTurnStart);
      if FTurnEndMs < 1 then
        FTurnEndMs := 1;
    end;
    FChat.EndTurn;
    ApplyChoiceMode;
    // 后台线程此刻可能还在写会话快照（FPersist 在 turn_done 之后才跑）。
    // 最多等 150ms，超时就移交定时器回收：宁可晚一点释放内存，也不让界面僵住。
    if FRunThread <> nil then
    begin
      t0 := WxTickCount;
      while (not FRunThread.Finished) and (WxTickCount - t0 < 150) do
      begin
        CheckSynchronize(5);
        Sleep(1);
      end;
      if FRunThread.Finished then
        FreeAndNil(FRunThread)
      else
      begin
        FOrphanThread := FRunThread;
        FRunThread := nil;
      end;
    end;
    SetBusy(False);
    UpdateTimingDisplay;
    RefreshSessions;
    RefreshState;
    { 最后一步之后才到的插话，这里接着跑下一轮，别让用户再按一次 }
    StartPendingInterjects;
    { 兜底：还挂着「排队中」标记的，说明对应的插话没能交付，把标记去掉 }
    ClearInterjectPending('');
    Exit;
  end;
end;

procedure TMainForm.QueueFlush;
begin
  if (FFlushTimer <> nil) and (not FFlushTimer.Enabled) then
    FFlushTimer.Enabled := True;
end;

procedure TMainForm.FlushStream;
var
  t0: DWORD;
  n: Integer;
begin
  if FFlushTimer <> nil then
    FFlushTimer.Enabled := False;
  if FStreamText <> '' then
  begin
    t0 := WxTickCount;
    n := Length(FStreamText);
    FChat.AppendBot(FStreamText);
    FStreamText := '';
    if WxTickCount - t0 > 20 then
      PerfNote(Format('appendbot len=%d cost=%d ms', [n, WxTickCount - t0]));
  end;
  if FStreamReason <> '' then
  begin
    FChat.AppendReason(FStreamReason);
    FStreamReason := '';
  end;
end;

procedure TMainForm.FreezeUi;
begin
  // 先把已经攒着的文字落到气泡里，冻结期间的增量从这之后开始算
  FlushStream;
  if FFlushTimer <> nil then
    FFlushTimer.Enabled := False;
  FLock.Enter;
  try
    FUIFrozen := True;
  finally
    FLock.Leave;
  end;
  PerfNote('freeze');
end;

procedure TMainForm.ThawUi;
var
  i: Integer;
  needPost: Boolean;
begin
  needPost := False;
  FLock.Enter;
  try
    FUIFrozen := False;
    if FDeferred.Count > 0 then
    begin
      for i := 0 to FDeferred.Count - 1 do
        FEvents.Add(FDeferred[i]);
      FDeferred.Clear;
      // 已经有一次 AsyncFlush 排在队列里就不用再排：它会连新补的一起处理
      needPost := FPending = 0;
      FPending := 1;
    end;
  finally
    FLock.Leave;
  end;
  if needPost then
    Application.QueueAsyncCall(@AsyncFlush, 0);
  PerfNote(Format('thaw deferred_done/%d', [Ord(needPost)]));
end;

procedure TMainForm.DoFlushTimer(Sender: TObject);
begin
  FFlushTimer.Enabled := False;
  // 对话框开着的时候不要排版主窗口：这一段主线程本来就被模态循环占着
  if FUIFrozen then
    Exit;
  FlushStream;
end;

{ =========================================================
   入口
   ========================================================= }

{ 未捕获异常写进 crash.log：GUI 程序没有控制台，静默退出时最难查 }
type
  TCrashLog = class
    procedure Handle(Sender: TObject; E: Exception);
  end;

procedure TCrashLog.Handle(Sender: TObject; E: Exception);
var
  f: TStringList;
begin
  f := TStringList.Create;
  try
    f.Add(DateTimeToStr(Now) + '  ' + E.ClassName + ': ' + E.Message);
    try
      f.SaveToFile(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'crash.log');
    except
    end;
  finally
    f.Free;
  end;
end;

var
  GCrash: TCrashLog;

procedure RunApp(const opt: TWxOptions);
var
  app: TWxApp;
  f: TMainForm;
  ico: THandle;
begin
  Application.Title := 'WZXP';
  Application.Initialize;
  { 图标要在建窗体**之前**设到 Application.Icon：LCL 拿它去填窗口类的 hIcon，
    之后再改只会换标题栏那一处，任务栏/Alt-Tab 还是旧的。 }
  ico := LoadIconW(MainInstance, 'MAINICON');
  if (ico <> 0) and (Application.Icon <> nil) then
    Application.Icon.Handle := ico;
  GCrash := TCrashLog.Create;
  Application.OnException := @GCrash.Handle;
  try
    app := TWxApp.Create(opt);
  except
    on E: Exception do
    begin
      MessageDlg(Tr('启动失败', 'Startup failed'), E.Message, mtError, [mbOK], 0);
      Halt(1);
    end;
  end;
  GBootApp := app;
  // 必须在建窗口之前调，而且得等配置读出来才知道用户选的是深色还是浅色
  if ThemeFromKey(app.Cfg.Theme).In([thGraphite, thMidnight]) then
    EnableDarkMode;
  Application.CreateForm(TMainForm, f);
  Application.Run;
  GBootApp := nil;
  app.Free;
end;

end.
