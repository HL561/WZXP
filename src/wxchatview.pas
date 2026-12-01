unit wxchatview;
{ 对话流：对应网页版的 .transcript。
   网页靠 DOM + CSS 排版（气泡、工具卡、代码块、折叠的「后台操作」），
   LCL 里没有这些东西，所以这里用一个自绘控件把它们画出来：

     · 用户消息：右对齐蓝气泡
     · 助手消息：左对齐深气泡，内含分段渲染（正文 / ``` 代码块）
     · 工具调用：可折叠的卡片（头部橙名 + 状态，正文等宽输出）
     · 后台操作：默认收成一行「▸ 后台操作 · N 次工具调用」，点开看细节
     · 上下文折叠摘要：左侧竖线 + 黄色标题
     · 空会话：居中的欢迎页（logo + 标题 + 示例按钮）

   尺寸计算（Measure*）与绘制（Draw*）分开：宽度不变时只算一次，
   流式追加时只重算最后一块，避免每帧全量排版。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  { Windows 放最前面：它和 SysUtils/Graphics 有同名符号（GetEnvironmentVariable、
    TBitmap 等），FPC 以「uses 里靠后的单元」为准，所以让它先被后面这些覆盖 }
  Windows, SysUtils, Classes, Graphics, Controls, Forms, StdCtrls, Menus, Clipbrd,
  LCLType, LCLIntf, Types, wxutil, wxtheme, wxdraw, wxi18n;

type
  { 文本选区位置：块 → 分段 → 行 → 行内字符偏移。
    自绘控件没有原生选区，这里自己记一份，配合 CharXIn 做命中与高亮。 }
  TWxTextPos = record
    Block: Integer;
    Seg: Integer;
    Line: Integer;
    CharOff: Integer;
  end;

  TBlockKind = (bkUser, bkBot, bkTool, bkReason, bkNotice, bkErr, bkFold, bkDivider, bkSys);

  TSegKind = (skText, skCode);

  TSeg = record
    Kind: TSegKind;
    Lang: string;
    Body: string;
    Lay: TLayout;
    H: Integer;
  end;
  TSegArr = array of TSeg;

  { 回放历史用：与 wxagent.TChatItem 对齐，但这里不依赖 agent 单元 }
  THistItem = record
    Role: string;
    Text: string;
    Fold: Boolean;
    { 这条消息附了几张图。只用来在气泡末尾补一句「［附带 N 张图片］」——
      气泡里不画缩略图：聊天区的排版是纯文本流，插图片要把整个
      LayOutFrom 的高度估算改成「按块类型分别算」，代价远大于收益。 }
    ImageCount: Integer;
  end;
  THistArr = array of THistItem;

  TChatBlock = class
  public
    Kind: TBlockKind;
    Text: string;        // 正文（Markdown-lite）
    Title: string;       // 工具名 / 折叠标题
    Args: string;        // 工具入参
    Output: string;      // 工具输出
    Status: string;      // ok / bad
    DurationText: string; // 已格式化好的「本次用时」，画在标题后面
    Lang: string;
    Collapsed: Boolean;
    // 长正文折叠：内容高度超过 cBotFoldH 就先只显示开头一段，
    // 底部给一条「展开全文」，点开才铺满（免得一条长回答滚半页还没到底）
    Folded: Boolean;     // 内容超长、可以折叠
    Expanded: Boolean;   // 用户（或流式追加）要求铺开
    ClipH: Integer;      // 当前可见的正文高度（折叠时截断值 / 展开时封顶值）
    FullH: Integer;      // 正文总高度：ClipH 比它小就说明这块内部能滚
    ScrY: Integer;       // 块内滚动位置（只对 FullH > ClipH 的气泡有效）
    // 排版结果
    Y: Integer;          // 在内容坐标系里的纵坐标
    H: Integer;
    W: Integer;          // 气泡宽度
    MeasW: Integer;      // 上次排版用的可用宽度；宽度没变且 H>=0 就跳过重排
    GroupCount: Integer; // 工具组的第一块记这一组有几个
    Segs: TSegArr;
    Lay: TLayout;        // 通用排版（摘要、提示、思考正文）
    BodyH: Integer;
    // 工具卡：上次 LayoutSpans 时 Output 的长度。宽度没变、长度也没变就直接复用，
    // 收起再展开一次不必把几百 KB 的输出重新排一遍（-1 = 没有缓存）
    LayOutLen: Integer;
    { 工具卡标题行 / 入参行都是「超宽就省略号」的单行文本。Ellipsize 是 GDI
      逐字测量，几千字的 write_file 入参一次要几十毫秒 —— 排版时算一次存下来，
      绘制直接取，否则拖滚动条每帧重算，整页卡成幻灯片 }
    TitleLine: string;
    ArgsLine: string;
  end;

  TWxStrProc = procedure(const s: string) of object;

  TChatView = class(TCustomControl)
  private
    FBlocks: TList;
    FDetail: Boolean;
    FLastW: Integer;
    FContentH: Integer;
    FFollow: Boolean;
    FPills: array of TRect;
    FPillText: array of string;
    FOnPickExample: TWxStrProc;
    FOnAskDetail: TNotifyEvent;
    FLastBot: Integer;
    FNeedNewBot: Boolean;
    FTop: Integer;           // 滚动位置：自己滚，不用 TScrollBox 的原生滚动条
    FDragBar: Boolean;
    FDragY: Integer;
    FDragTop: Integer;
    FDragInner: Boolean;     // 正在拖某个气泡内部的滚动条
    FDragInnerBlk: Integer;
    FLastCap: Integer;       // 上次量过的气泡封顶高度
    FLastCW, FLastCH: Integer; // 上次排版的客户区尺寸：尺寸没变的 Resize 直接忽略
    FMeas: Graphics.TBitmap; // 离屏画布：只用来量字宽，不依赖窗口句柄

    { 后台缓冲 + 增量滚动。
      拖动整页滚动条时，一帧只是「内容整体上移几像素」，可界面以前每次都把整屏
      重新清一遍再从头画 —— 展开后台操作后一屏都是长卡片，拖起来就是一顿一顿的。
      现在：整帧先画进缓冲，滚动时用 ScrollDC 把缓冲里的像素搬走，只重画露出来
      的那一条，再把缓冲整块贴到窗口上（一次 BitBlt，比逐块重画便宜得多） }
    FBack: Graphics.TBitmap; // 客户区大小的后台缓冲
    FBackValid: Boolean;     // 缓冲里是不是一帧完整内容
    FDirtyAll: Boolean;      // 下次绘制要整屏重画
    FDirtyTop: Integer;      // 否则只重画 [FDirtyTop, FDirtyBot) 这一条（客户区坐标）
    FDirtyBot: Integer;
    FDirtyBand: Boolean;     // 有待重画的局部脏带（不是滚动也走这条：流式追加只脏下半屏）

    { 开发期帧耗时统计（WX_PERF=1 时开）：攒够一屏就把平均值写进 wxperf.log。
      「滚动/展开卡」这类主观反馈没有数字很难判断是重绘慢还是排版慢 }
    FPerfOn: Boolean;
    FPerfFreq: Int64;
    FPerfMs: Double;         // 累计绘制耗时
    FPerfMax: Double;        // 单帧最长
    FPerfMin: Double;        // 单帧最短
    FPerfDrawn: Integer;     // 这一批里平均画了几个块
    FPerfFill: Double;       // 其中「清背景」占的时间
    FPerfBlocks: Double;     // 其中「画块」占的时间
    FPerfN: Integer;         // 累计帧数

    // 选区（自绘控件没有原生选区，这里自己维护）
    FSelOn: Boolean;         // 有非空选区
    FSeling: Boolean;        // 正在拖拽
    FSelA, FSelB: TWxTextPos;
    FMenu: TPopupMenu;
    FMenuBlock: Integer;     // 右键时落点所在块

    procedure PerfFrame(t0: Int64);
    procedure PerfLog;
    { 一次性动作（切详情/重排）的耗时：直接写一行进 wxperf.log }
    procedure PerfNote(const s: string);
    function GetDrawCanvas: TCanvas;
    { 整屏标脏：内容 / 尺寸 / 悬停 / 选区变了都走这里（滚动除外） }
    procedure Refresh;
    procedure EnsureBack;
    { 缓冲内容整体上移 dy：把露出来的那一条标记成脏 }
    procedure ScrollBack(dy: Integer);
    { 只画 [y0, y1) 这一条到缓冲里（客户区坐标） }
    procedure RenderBand(y0, y1: Integer);
    procedure MakeMenu;
    procedure DoMenuCopySel(Sender: TObject);
    procedure DoMenuCopyBlock(Sender: TObject);
    procedure DoMenuCopyAll(Sender: TObject);
    procedure DoMenuSelectAll(Sender: TObject);
    function BubbleOrigin(b: TChatBlock; out bx, by: Integer): Boolean;
    function PosAt(X, Y: Integer; out p: TWxTextPos): Boolean;
    function PosStartOf(bi: Integer): TWxTextPos;
    function PosEndOf(bi: Integer): TWxTextPos;
    function LineText(const L: TLayout; li: Integer): string;
    function CharXIn(const L: TLayout; li, ci: Integer): Integer;
    function CharAtX(const L: TLayout; li, px: Integer): Integer;
    procedure DrawSegSel(b: TChatBlock; bi, seg, ox, oy: Integer);
    function TextInSel: string;
    function BlockText(b: TChatBlock): string;

    function GetBlock(i: Integer): TChatBlock;
    function Count: Integer;
    procedure Relayout;
    { 把所有块标脏：宽度没变但内容语义变了（展开/收起、切详情）时用 }
    procedure InvalidateLayout;
    procedure MeasureOne(b: TChatBlock; availW: Integer);
    procedure MeasureBubble(b: TChatBlock; availW: Integer);
    procedure MeasureTool(b: TChatBlock; availW: Integer);
    procedure MeasureReason(b: TChatBlock; availW: Integer);
    procedure MeasureFold(b: TChatBlock; availW: Integer);
    procedure SplitFences(const s: string; out segs: TSegArr);
    { 把过长的正文段按换行切小，便于流式时只重排最后一段 }
    procedure ChunkText(var segs: TSegArr; maxLen: Integer);
    { 折叠高度对齐到行边界：宁可少显示一行，也不要在字形中间切一刀 }
    function ClipToLine(b: TChatBlock; maxH: Integer): Integer;
    { 展开后单个气泡的可见高度上限（跟着窗口高度走） }
    function BodyCapH: Integer;
    procedure DumpBlocks;      // 开发期：WXD_DUMP=1 时把块几何写进 wxdump.txt
    procedure DrawBlock(b: TChatBlock; bi: Integer);
    procedure DrawBubble(b: TChatBlock; isUser: Boolean; bi: Integer);
    procedure DrawSegs(b: TChatBlock; bi, x, y, w, clipH: Integer; base: TColor);
    procedure DrawInnerBar(b: TChatBlock);
    { 块内滚动：b.FullH > b.ClipH 的气泡自己带一根滚动条 }
    function InnerScrollable(b: TChatBlock): Boolean;
    { 块内可滚动区域（内容坐标）：气泡正文区 / 工具卡正文区，滚动条就贴它的右边 }
    function InnerTrack(b: TChatBlock; out track: TRect): Boolean;
    function BubbleRectOf(b: TChatBlock): TRect;
    function InInnerBar(b: TChatBlock; X, Y: Integer): Boolean;
    procedure DragInnerTo(b: TChatBlock; Y: Integer);
    { 工具卡的正文是等宽代码，滚动位置对齐到整行：不这么做顶上会露出半截字 }
    procedure SnapScroll(b: TChatBlock);
    procedure DrawFoldBar(b: TChatBlock; const r: TRect);
    { 展开/收起时会改块高度，导致下面内容整体移动：见 ToggleFold 的实现 }
    function InFoldBar(b: TChatBlock; Y: Integer): Boolean;
    function StableAnchor(y: Integer): Integer;
    procedure DrawToolCard(b: TChatBlock);
    procedure DrawRunlogRow(b: TChatBlock);
    procedure DrawReason(b: TChatBlock);
    procedure DrawFold(b: TChatBlock);
    procedure DrawDivider(b: TChatBlock);
    procedure DrawInline(b: TChatBlock; AColor: TColor);
    procedure DrawWelcome;
    procedure DrawScrollBar;
    function HitBlock(Y: Integer): Integer;
    function Interactive(b: TChatBlock): Boolean;
    procedure SyncScroll(force: Boolean);
    procedure SetTop(v: Integer);
    procedure ClampTop;
    { 把 [y0,y1) 标成「下次要重画的一段」。整屏已经要重画时什么都不用做 }
    procedure MarkBand(y0, y1: Integer);
    { 只重排，不滚动、不刷屏。给流式追加用：追加只改最后一块，没必要整屏重来 }
    procedure RelayoutCore;
    { 从第 i 块往下重画：先按 FTop 的变化搬像素，再把这块到底部标脏 }
    procedure RepaintFromBlock(i, oldTop: Integer);
    { 重排 + 滚动 + 只重画第 i 块往下。mode: 1 = 强制贴底，2 = 不动滚动位置，
      0 = 按当前位置自己判断要不要贴底 }
    procedure LayOutFrom(i, mode: Integer);
  protected
    procedure Paint; override;
    { 每帧都自己整块 BitBlt 上屏，让 Windows 再擦一遍背景只会多闪一次 }
    procedure WMEraseBkgnd(var Msg: TWMEraseBkgnd); message WM_ERASEBKGND;
    procedure Resize; override;
    procedure MouseMove(Shift: TShiftState; X, Y: Integer); override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer); override;
    procedure MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Integer); override;
    function DoMouseWheel(Shift: TShiftState; WheelDelta: Integer; MousePos: TPoint): Boolean; override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;

    procedure Clear;
    function AddUser(const t: string): Integer;
    function StartBot: Integer;                 // 新建一个助手气泡
    procedure AppendBot(const t: string);       // 追加到最后一个助手气泡
    function AddTool(const aName, aArgs: string): Integer;
    procedure SetToolResult(idx: Integer; ok: Boolean; const output, err: string);
    procedure AddReason(const t: string);
    procedure AppendReason(const t: string);
    { 用时直接挂到对应标题后面，不另起一行 }
    procedure SetToolDuration(idx: Integer; const s: string);
    procedure SetReasonDuration(const s: string);
    procedure AddNotice(const t: string);
    procedure AddErr(const t: string);
    { 带正文的折叠块：摘要直接展开显示（用户要的是看见模型记住了什么），
      只保留 ▾ 标题作为「这不是普通回复」的壳 }
    procedure AddFoldBlock(const title, body: string);
    procedure AddDivider(const t: string);
    procedure AddSys(const t: string);
    procedure RenderHistory(const items: THistArr);
    procedure SetDetail(b: Boolean);
    procedure EndTurn;
    { 换字体 / 字号后整段对话要重新量字折行：宽度没变，但每行能放的字变了。
      对外暴露是因为字体设置在主窗体之外（设置对话框）改的。 }
    procedure RefreshLayout;
    { 整屏重画：平时滚动只重画露出的一条，外部改了绘制相关的全局状态
      （主题色、字体缓存）后要强制全画一遍 }
    procedure Redraw;
    { 展开/收起某一块的折叠；对外暴露是为了让主窗体（以及联调用的小程序）
      不必模拟鼠标点击就能驱动它 }
    procedure ToggleFold(bi: Integer);
    procedure ToggleCollapse(bi: Integer);

    { 选区 / 复制：自绘控件默认一个字符都选不了，这几个方法把「能选中、能复制」补上 }
    function HasSelection: Boolean;
    function CopySelection: Boolean;   // 有选区就复制到剪贴板，返回是否复制了
    procedure SelectAll;               // 选中整段对话
    procedure ClearSel;
    function AllTranscript: string;    // 整段对话的纯文本

    property Detail: Boolean read FDetail;
    property ContentHeight: Integer read FContentH;
    property ScrollTop: Integer read FTop write SetTop;
    property OnPickExample: TWxStrProc read FOnPickExample write FOnPickExample;
    property OnAskDetail: TNotifyEvent read FOnAskDetail write FOnAskDetail;
    { 遮蔽 TCustomControl.Canvas：本单元里所有绘制都落到后台缓冲上，
      Paint 最后把缓冲整块贴到窗口。这样滚动时才有机会「只重画一条」 }
    property Canvas: TCanvas read GetDrawCanvas;
  end;

implementation

const
  cPadX = 24;          // 对话区左右留白（网页是 24px）
  cPadTop = 14;
  cPadBottom = 16;
  cGap = 10;           // 块间距
  cBubPadX = 14;
  cBubPadY = 10;
  cCodePad = 9;
  cToolHeadH = 26;
  cMaxBubblePct = 80;  // 气泡最宽占可用宽度的百分比
  cToolMaxH = 300;     // 工具输出最高，超出靠截断
  cOutLimit = 2600;    // 输出字符上限
  { 单个正文段的最大字节数（UTF-8，中文约 3 字节/字）。超长回答会被切成多个
    可独立排版的段，流式追加时只需要重排最后一段，前面的段直接复用上次的排版结果 }
  cSegChunk = 1200;
  { 助手气泡的正文超过这个高度就先折叠：约 25 行，一屏能装下，
    再长就变成「滚动一整页还看不到结尾」 }
  cBotFoldH = 470;
  cFoldBarH = 26;      // 底部「展开全文 / 收起」那一条的高度
  { 展开后的单个气泡最高到这里：最多占满一屏（再高就内部滚动），
    矮窗口下也不低于「折叠态 + 80」，免得出现「点展开反而更矮」 }
  cBotMaxMinH = 550;
  cBotMaxMaxH = 900;
  cBotMaxSlack = 40;   // 给上下相邻内容留的余量

{ 只为了给长正文做矩形裁剪，直接绑 gdi32：LCL 的 TCanvas 没有可写的 ClipRect，
   而折叠必须把正文裁在半行上（不能把最后一行切一半） —— 交给 GDI 最省事 }
function GdiSaveDC(dc: Cardinal): Integer; stdcall; external 'gdi32' name 'SaveDC';
function GdiRestoreDC(dc: Cardinal; saved: Integer): BOOL; stdcall; external 'gdi32' name 'RestoreDC';
function GdiIntersectClipRect(dc: Cardinal; l, t, r, b: Integer): Integer;
  stdcall; external 'gdi32' name 'IntersectClipRect';

{ UTF-8 字符数（不是字节数），折叠条上显示「共 N 字」用 }
function Utf8Chars(const s: string): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 1 to Length(s) do
    if (Ord(s[i]) and $C0) <> $80 then
      Inc(Result);
end;

function Now_: string;
begin
  Result := '';
end;

constructor TChatView.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FMeas := Graphics.TBitmap.Create;
  FMeas.SetSize(8, 8);
  FBack := Graphics.TBitmap.Create;
  FBack.SetSize(8, 8);
  FBackValid := False;
  FDirtyAll := True;
  FDirtyTop := 0;
  FDirtyBot := 0;
  FDirtyBand := False;
  FBlocks := TList.Create;
  FLastW := 0;
  FDetail := False;
  FFollow := True;
  FLastBot := -1;
  FNeedNewBot := True;
  FSelOn := False;
  FSeling := False;
  FMenuBlock := -1;
  FDragInner := False;
  FDragInnerBlk := -1;
  FLastCap := 0;
  FLastCW := -1;
  FLastCH := -1;
  MakeMenu;
  ControlStyle := ControlStyle + [csOpaque];
  { 双缓冲自己做了（FBack）：交给 LCL 只会多一次全屏 BitBlt }
  DoubleBuffered := False;
  { 只有显式打开 WX_PERF 才统计，平时一行开销都没有 }
  FPerfOn := GetEnvironmentVariable('WX_PERF') <> '';
  Windows.QueryPerformanceFrequency(FPerfFreq);
  Color := clBg;
  Font.Name := uiFontName;
  Font.Size := 10;
  Font.Color := clText;
  Align := alTop;
  Height := 100;
end;

destructor TChatView.Destroy;
begin
  Clear;
  FBlocks.Free;
  FMeas.Free;
  FBack.Free;
  inherited Destroy;
end;

function TChatView.GetDrawCanvas: TCanvas;
begin
  EnsureBack;
  Result := FBack.Canvas;
end;

procedure TChatView.EnsureBack;
begin
  if FBack = nil then
  begin
    FBack := Graphics.TBitmap.Create;
    FBackValid := False;
  end;
  if (FBack.Width <> ClientWidth) or (FBack.Height <> ClientHeight) or
    (ClientWidth <= 0) or (ClientHeight <= 0) then
  begin
    if ClientWidth > 0 then
      FBack.SetSize(ClientWidth, ClientHeight)
    else
      FBack.SetSize(1, 1);
    FBackValid := False;
    FDirtyAll := True;
  end;
end;

procedure TChatView.Refresh;
begin
  FDirtyAll := True;
  FDirtyBand := False;
  Invalidate;
end;

procedure TChatView.ScrollBack(dy: Integer);
var
  h, n0, n1: Integer;
  r, clip: TRect;
begin
  if FBack = nil then
    Exit;
  h := ClientHeight;
  if (dy = 0) or (Abs(dy) >= h) then
  begin
    // 位移超过一屏，搬像素没意义：整屏重画
    FDirtyAll := True;
    FDirtyBand := False;
    Exit;
  end;
  { 上一次滚动可能还没重画（连着收到几个鼠标移动）：那一条脏带跟着内容一起挪了，
     得把它算进这一次，否则两帧之间的那条带永远没人补画 —— 表现为拖得快时
     屏幕上留下一条旧字 }
  n0 := High(Integer);
  n1 := -High(Integer);
  if FDirtyBand and (FDirtyBot > FDirtyTop) then
  begin
    n0 := FDirtyTop - dy;
    n1 := FDirtyBot - dy;
    if n0 < 0 then
      n0 := 0;
    if n1 > h then
      n1 := h;
  end;
  r := Rect(0, 0, ClientWidth, h);
  { 右侧那一条留给滚动条：它不跟内容滚，每帧都重画。不排除的话 ScrollDC 会把
    上一帧的滑块一起往上搬，搬出来的残影盖不掉 }
  clip := Rect(0, 0, ClientWidth - 12, h);
  ScrollDC(FBack.Canvas.Handle, 0, -dy, r, clip, 0, nil);
  if dy > 0 then
  begin
    // 内容往上走：底边露出来
    FDirtyTop := h - dy;
    FDirtyBot := h;
  end
  else
  begin
    FDirtyTop := 0;
    FDirtyBot := -dy;
  end;
  if n1 > n0 then
  begin
    if n0 < FDirtyTop then
      FDirtyTop := n0;
    if n1 > FDirtyBot then
      FDirtyBot := n1;
  end;
  FDirtyBand := True;
end;

function TChatView.GetBlock(i: Integer): TChatBlock;
begin
  Result := TChatBlock(FBlocks[i]);
end;

function TChatView.Count: Integer;
begin
  Result := FBlocks.Count;
end;

procedure TChatView.Clear;
var
  i: Integer;
begin
  for i := 0 to FBlocks.Count - 1 do
    TChatBlock(FBlocks[i]).Free;
  FBlocks.Clear;
  FLastBot := -1;
  FNeedNewBot := True;
  FContentH := 0;
  FSelOn := False;
  FSeling := False;
  FMenuBlock := -1;
  FTop := 0;
  SetLength(FPills, 0);
  SetLength(FPillText, 0);
  Height := 100;
  Refresh;
end;

{ ---------------------------------------------------------------- 追加内容 }

function TChatView.AddUser(const t: string): Integer;
var
  b: TChatBlock;
begin
  b := TChatBlock.Create;
  b.Kind := bkUser;
  b.Text := t;
  Result := FBlocks.Add(b);
  FNeedNewBot := True;
  FLastBot := -1;
  LayOutFrom(Result, 1);
end;

function TChatView.StartBot: Integer;
var
  b: TChatBlock;
begin
  if FLastBot >= 0 then
  begin
    // 已经有一段助手正文：工具之后的续写要新开气泡
    if not FNeedNewBot then
      Exit(FLastBot);
  end;
  b := TChatBlock.Create;
  b.Kind := bkBot;
  b.Text := '';
  Result := FBlocks.Add(b);
  FLastBot := Result;
  FNeedNewBot := False;
  LayOutFrom(Result, 0);
end;

procedure TChatView.AppendBot(const t: string);
var
  idx, keepScr, oldTop: Integer;
  wasBottom: Boolean;
  b: TChatBlock;
  atInnerBottom: Boolean;
begin
  if t = '' then
    Exit;
  idx := StartBot;
  b := GetBlock(idx);
  b.Text := b.Text + t;
  { 正在生成的这条不折叠：一旦超过阈值就把内容「停住不再增长」，
    看起来像卡死。等这一轮答完（EndTurn）再收回去 }
  b.Expanded := True;
  b.H := -1;          // 标记需要重排
  { 展开后封了顶，新内容会落到可见区之外：原本贴在块内底部的就继续贴底，
    否则用户正在往回翻，别抢位置 }
  atInnerBottom := b.ScrY >= b.FullH - b.ClipH - 8;
  keepScr := b.ScrY;
  { 「要不要跟着滚」取决于**追加之前**用户是不是贴着底。以前是追加完再看
    FTop >= maxTop - 40 —— 一次刷新如果长高超过 40px，这一条就判成「用户往上
    翻了」，从此不再跟随，回答在屏幕上往下跑、用户在原地看（像卡住） }
  wasBottom := FFollow or (FTop >= FContentH - ClientHeight - 40);
  oldTop := FTop;
  RelayoutCore;
  if atInnerBottom and (b.FullH > b.ClipH) then
    b.ScrY := b.FullH - b.ClipH
  else
    b.ScrY := keepScr;
  SyncScroll(wasBottom);
  { 只有这一个气泡变了：它上面那些历史块一个像素都没动，别整屏重画 }
  RepaintFromBlock(idx, oldTop);
end;

function TChatView.AddTool(const aName, aArgs: string): Integer;
var
  b: TChatBlock;
begin
  b := TChatBlock.Create;
  b.Kind := bkTool;
  b.Title := aName;
  b.Args := aArgs;
  b.Collapsed := True;
  b.Status := 'run';
  Result := FBlocks.Add(b);
  FNeedNewBot := True;   // 工具之后的正文另起气泡
  FLastBot := -1;
  LayOutFrom(Result, 0);
end;

procedure TChatView.SetToolResult(idx: Integer; ok: Boolean; const output, err: string);
var
  b: TChatBlock;
  s: string;
begin
  if (idx < 0) or (idx >= FBlocks.Count) then
    Exit;
  b := GetBlock(idx);
  s := output;
  if err <> '' then
  begin
    if s <> '' then
      s := s + #10;
    s := s + '[err] ' + err;
  end;
  if Length(s) > cOutLimit then
    s := Copy(s, 1, cOutLimit) + #10 + Tr('…（输出过长，已截断）', '… (output truncated)');
  b.Output := s;
  b.LayOutLen := -1;       // 输出换了，排版缓存作废
  if ok then
    b.Status := 'ok'
  else
    b.Status := 'bad';
  b.H := -1;
  LayOutFrom(idx, 0);
end;

procedure TChatView.AddReason(const t: string);
var
  b: TChatBlock;
begin
  if Trim(t) = '' then
    Exit;
  b := TChatBlock.Create;
  b.Kind := bkReason;
  b.Text := t;
  b.Collapsed := True;
  LayOutFrom(FBlocks.Add(b), 0);
end;

procedure TChatView.AppendReason(const t: string);
var
  b: TChatBlock;
begin
  if t = '' then
    Exit;
  if (FBlocks.Count > 0) and (GetBlock(FBlocks.Count - 1).Kind = bkReason) then
    b := GetBlock(FBlocks.Count - 1)
  else
  begin
    b := TChatBlock.Create;
    b.Kind := bkReason;
    b.Collapsed := True;
    FBlocks.Add(b);
  end;
  b.Text := b.Text + t;
  b.H := -1;
  LayOutFrom(FBlocks.Count - 1, 0);
end;

procedure TChatView.SetToolDuration(idx: Integer; const s: string);
var
  b: TChatBlock;
begin
  if (idx < 0) or (idx >= FBlocks.Count) then
    Exit;
  b := GetBlock(idx);
  if b.Kind <> bkTool then
    Exit;
  b.DurationText := s;
  b.TitleLine := '';      // 标题串变了，省略号缓存作废
  b.H := -1;
  LayOutFrom(idx, 0);
end;

procedure TChatView.SetReasonDuration(const s: string);
var
  i: Integer;
  b: TChatBlock;
begin
  for i := FBlocks.Count - 1 downto 0 do
    if GetBlock(i).Kind = bkReason then
    begin
      b := GetBlock(i);
      b.DurationText := s;
      b.H := -1;
      LayOutFrom(i, 0);
      Exit;
    end;
end;

procedure TChatView.AddNotice(const t: string);
var
  b: TChatBlock;
begin
  b := TChatBlock.Create;
  b.Kind := bkNotice;
  b.Text := t;
  FBlocks.Add(b);
  Relayout;
  SyncScroll(False);
end;

procedure TChatView.AddErr(const t: string);
var
  b: TChatBlock;
begin
  b := TChatBlock.Create;
  b.Kind := bkErr;
  b.Text := t;
  FBlocks.Add(b);
  Relayout;
  SyncScroll(False);
end;

procedure TChatView.AddFoldBlock(const title, body: string);
var
  b: TChatBlock;
begin
  b := TChatBlock.Create;
  b.Kind := bkFold;
  b.Title := title;
  b.Text := body;
  { 摘要默认展开：用户要的是「看见模型记住了什么」，不是一个还要再点一下的
    折叠条。内容太长时气泡内的滚动条照样能翻。 }
  b.Collapsed := False;
  FBlocks.Add(b);
  Relayout;
  SyncScroll(False);
end;

procedure TChatView.AddDivider(const t: string);
var
  b: TChatBlock;
begin
  b := TChatBlock.Create;
  b.Kind := bkDivider;
  b.Text := t;
  FBlocks.Add(b);
  Relayout;
  SyncScroll(False);
end;

procedure TChatView.AddSys(const t: string);
var
  b: TChatBlock;
begin
  b := TChatBlock.Create;
  b.Kind := bkSys;
  b.Text := t;
  FBlocks.Add(b);
  Relayout;
  SyncScroll(False);
end;

procedure TChatView.EndTurn;
var
  i: Integer;
  b: TChatBlock;
  didFold, atBottom: Boolean;
begin
  FNeedNewBot := True;
  FLastBot := -1;
  { 刚答完的这一段如果很长，就收回折叠条。Expanded=True 的助手气泡只可能是
    这一轮流式写出来的（历史回放和切换会话的块默认都是收起的） }
  atBottom := FTop >= FContentH - ClientHeight - 40;
  didFold := False;
  for i := 0 to FBlocks.Count - 1 do
  begin
    b := GetBlock(i);
    if (b.Kind = bkBot) and b.Expanded then
    begin
      b.Expanded := False;
      b.ScrY := 0;         // 收回折叠条时块内滚动也归零，下次展开从头看
      b.H := -1;
      didFold := True;
    end;
  end;
  if not didFold then
    Exit;
  FFollow := atBottom;
  Relayout;
  Refresh;
end;

procedure TChatView.SetDetail(b: Boolean);
var
  atBottom: Boolean;
  anchor, dy, i: Integer;
  bb: TChatBlock;
  pt0, pt1: Int64;
begin
  if FDetail = b then
    Exit;
  FDetail := b;
  { 切换「后台操作」会让一大批块增高/归零。以前这里无条件 SyncScroll(True)，
     正在往上翻历史时一按就弹回底部 —— 这就是「卡位」的来源。
     现在：原本贴着底就继续贴底，否则找一个高度不受这次切换影响的块当锚点，
     重排后把它摆回原来的位置。 }
  atBottom := FTop >= FContentH - ClientHeight - 40;
  anchor := StableAnchor(FTop);
  if anchor >= 0 then
    dy := GetBlock(anchor).Y - FTop
  else
    dy := 0;
  { 只有工具卡和「思考」块的高度跟 FDetail 有关：气泡的排版结果与它无关，
    整盘标脏会让每条历史消息都重新 SplitFences + ParseMd + LayoutSpans，
    几十条消息就是半秒的卡顿（实测 37 块 = 609ms） }
  for i := 0 to FBlocks.Count - 1 do
  begin
    bb := GetBlock(i);
    if bb.Kind in [bkTool, bkReason] then
    begin
      { 收起「后台操作」时把每张卡片也折回去。以前只把整组收成一行，
        下次展开时上一次摊开的一堆长卡片原样回来 —— 页面又长又费，而且
        用户根本分不清哪些是自己点开的。收起 = 全部折回初始状态 }
      if not b then
      begin
        bb.Collapsed := True;
        bb.ScrY := 0;
      end;
      bb.H := -1;
      bb.MeasW := 0;
      bb.LayOutLen := -1;
    end;
  end;
  FFollow := atBottom;
  if FPerfOn then
    Windows.QueryPerformanceCounter(pt0);
  Relayout;
  if FPerfOn then
  begin
    Windows.QueryPerformanceCounter(pt1);
    PerfNote(Format('SetDetail(%d) 重排+贴底 %.1f ms | blocks=%d',
      [Ord(b), (pt1 - pt0) * 1000.0 / FPerfFreq, FBlocks.Count]));
  end;
  if (not atBottom) and (anchor >= 0) then
  begin
    FFollow := False;
    SetTop(GetBlock(anchor).Y - dy);
  end;
  Refresh;
end;

{ 挑一个「高度不受展开/收起影响」的块当滚动锚点：
  气泡、提示、错误、分隔线的高度只跟宽度和内容有关 }
function TChatView.StableAnchor(y: Integer): Integer;
var
  i: Integer;
  b: TChatBlock;
begin
  Result := -1;
  for i := 0 to FBlocks.Count - 1 do
  begin
    b := GetBlock(i);
    if (b.H > 0) and (b.Y + b.H > y) and
      (b.Kind in [bkUser, bkBot, bkNotice, bkErr, bkSys, bkDivider]) then
      Exit(i);
  end;
end;

procedure TChatView.ToggleCollapse(bi: Integer);
var
  b: TChatBlock;
  atBottom: Boolean;
  dy: Integer;
begin
  if (bi < 0) or (bi >= FBlocks.Count) then
    Exit;
  b := GetBlock(bi);
  atBottom := FTop >= FContentH - ClientHeight - 40;
  dy := b.Y - FTop;
  b.Collapsed := not b.Collapsed;
  b.H := -1;                 // 展开/收起会改高度，必须重排这一块
  FFollow := atBottom;
  Relayout;
  if not atBottom then
  begin
    FFollow := False;
    SetTop(b.Y - dy);        // 被点的这一块停在原地，上下内容再流动
  end;
  Refresh;
end;

procedure TChatView.ToggleFold(bi: Integer);
var
  b: TChatBlock;
  atBottom: Boolean;
  dy: Integer;
begin
  if (bi < 0) or (bi >= FBlocks.Count) then
    Exit;
  b := GetBlock(bi);
  if not b.Folded then
    Exit;
  atBottom := FTop >= FContentH - ClientHeight - 40;
  dy := b.Y - FTop;
  b.Expanded := not b.Expanded;
  b.ScrY := 0;               // 展开从头看，收起也归零
  b.H := -1;
  FFollow := atBottom;
  Relayout;
  if not atBottom then
  begin
    FFollow := False;
    SetTop(b.Y - dy);
  end;
  Refresh;
end;

function TChatView.InFoldBar(b: TChatBlock; Y: Integer): Boolean;
begin
  Result := (b.Kind in [bkUser, bkBot]) and b.Folded and (b.H > 0) and
    ((Y + FTop) >= b.Y + b.H - cBubPadY - cFoldBarH);
end;

procedure TChatView.RenderHistory(const items: THistArr);
var
  i: Integer;
  b: TChatBlock;
begin
  Clear;
  for i := 0 to High(items) do
  begin
    if items[i].Fold then
    begin
      { 历史摘要本身就该是一块折叠条：以前把它当用户气泡摊在正文里，
        一进来先看到几千字的「[历史摘要]…」，正常对话反而被顶到屏幕外。 }
      b := TChatBlock.Create;
      b.Kind := bkFold;
      b.Title := Tr('早期对话的摘要（模型压缩 / 本地折叠）',
        'Summary of earlier messages (model-compressed / local fold)');
      b.Text := items[i].Text;
      { 展开显示：折叠条只是给摘要一个「这不是普通回复」的壳，内容直接看得见 }
      b.Collapsed := False;
      FBlocks.Add(b);
    end
    else if items[i].Role = 'user' then
    begin
      b := TChatBlock.Create;
      b.Kind := bkUser;
      b.Text := items[i].Text;
      if items[i].ImageCount > 0 then
        b.Text := b.Text + #10 + Format(Tr('［附带 %d 张图片］', '[%d image(s) attached]'),
          [items[i].ImageCount]);
      FBlocks.Add(b);
    end
    else
    begin
      b := TChatBlock.Create;
      b.Kind := bkBot;
      b.Text := items[i].Text;
      FBlocks.Add(b);
    end;
  end;
  if FBlocks.Count > 0 then
  begin
    b := TChatBlock.Create;
    b.Kind := bkDivider;
    b.Text := Tr('以上是已保存的历史', 'Above is the saved history');
    FBlocks.Add(b);
  end;
  FNeedNewBot := True;
  FLastBot := -1;
  Relayout;
  SyncScroll(True);
end;

{ ---------------------------------------------------------------- 分段 }

{ 把正文按 ``` 围栏切成「普通文本」与「代码块」 }
procedure TChatView.SplitFences(const s: string; out segs: TSegArr);
var
  lines: TStringList;
  i: Integer;
  ln, body: string;
  inCode: Boolean;
  lang: string;

  procedure FlushText;
  begin
    if body = '' then
      Exit;
    SetLength(segs, Length(segs) + 1);
    segs[High(segs)].Kind := skText;
    segs[High(segs)].Body := body;
    body := '';
  end;

begin
  segs := nil;
  lines := TStringList.Create;
  try
    lines.Text := s;
    inCode := False;
    lang := '';
    body := '';
    for i := 0 to lines.Count - 1 do
    begin
      ln := lines[i];
      if (Length(ln) >= 3) and (Copy(ln, 1, 3) = '```') then
      begin
        if inCode then
        begin
          SetLength(segs, Length(segs) + 1);
          segs[High(segs)].Kind := skCode;
          segs[High(segs)].Lang := lang;
          segs[High(segs)].Body := body;
          body := '';
          inCode := False;
          lang := '';
        end
        else
        begin
          FlushText;
          inCode := True;
          lang := Trim(Copy(ln, 4, MaxInt));
        end;
        Continue;
      end;
      if body <> '' then
        body := body + #10;
      body := body + ln;
    end;
    if body <> '' then
    begin
      if inCode then
      begin
        SetLength(segs, Length(segs) + 1);
        segs[High(segs)].Kind := skCode;
        segs[High(segs)].Lang := lang;
        segs[High(segs)].Body := body;
      end
      else
        FlushText;
    end;
  finally
    lines.Free;
  end;
end;

{ 把过长的正文段切成若干「可独立排版」的小段。
  为什么要切：排版成本与段内字数成正比，而流式追加只影响最后一段；
  切小之后介面前缀段可以整段复用上次的 Lay，追加一个 token 的代价是常数。
  切点优先取换行（不破坏 Markdown 结构），没有换行才按 UTF-8 字符边界硬切。 }
procedure TChatView.ChunkText(var segs: TSegArr; maxLen: Integer);
var
  src: TSegArr;
  i, p, cut, n: Integer;
  body, head: string;
begin
  src := segs;
  segs := nil;
  for i := 0 to High(src) do
  begin
    if (src[i].Kind <> skText) or (Length(src[i].Body) <= maxLen) then
    begin
      n := Length(segs);
      SetLength(segs, n + 1);
      segs[n] := src[i];
      Continue;
    end;

    body := src[i].Body;
    p := 1;
    while p <= Length(body) do
    begin
      if Length(body) - p + 1 <= maxLen then
        cut := Length(body)
      else
      begin
        head := UTF8Cut(Copy(body, p, maxLen + 3), maxLen);
        if head = '' then
          head := Copy(body, p, 1);
        cut := p + Length(head) - 1;
        // 往回找最近的换行，避免把段落/列表从中间劈开
        n := cut;
        while (n > p) and (body[n] <> #10) do
          Dec(n);
        if n > p then
          cut := n;
      end;
      n := Length(segs);
      SetLength(segs, n + 1);
      segs[n] := src[i];
      segs[n].Body := Copy(body, p, cut - p + 1);
      SetLength(segs[n].Lay.Runs, 0);
      SetLength(segs[n].Lay.Lines, 0);
      segs[n].Lay.Height := 0;
      segs[n].Lay.Width := 0;
      segs[n].H := 0;
      p := cut + 1;
    end;
  end;
end;

{ ---------------------------------------------------------------- 测量 }

function TChatView.BodyCapH: Integer;
begin
  Result := ClientHeight - cBotMaxSlack;
  if Result < cBotMaxMinH then
    Result := cBotMaxMinH;
  if Result > cBotMaxMaxH then
    Result := cBotMaxMaxH;
end;

{ 找到「第 maxH 像素处」的整行边界。遍历会在超出的那一行立刻返回，
   所以哪怕正文几万字，这里也只走前二三十行。 }
function TChatView.ClipToLine(b: TChatBlock; maxH: Integer): Integer;
var
  i, li, cy, lnTop, bottom: Integer;
  L: TLayout;
begin
  Result := maxH;
  cy := 0;
  for i := 0 to High(b.Segs) do
  begin
    L := b.Segs[i].Lay;
    if b.Segs[i].Kind = skText then
    begin
      for li := 0 to High(L.Lines) do
      begin
        lnTop := cy + L.Lines[li].Top;
        bottom := lnTop + L.Lines[li].Height;
        if bottom > maxH then
        begin
          if lnTop > 40 then
            Exit(lnTop);
          Exit(maxH);
        end;
      end;
      Inc(cy, b.Segs[i].H);
    end
    else
    begin
      for li := 0 to High(L.Lines) do
      begin
        lnTop := cy + cCodePad + L.Lines[li].Top;
        bottom := lnTop + L.Lines[li].Height;
        if bottom > maxH then
        begin
          if lnTop > 40 then
            Exit(lnTop);
          Exit(maxH);
        end;
      end;
      Inc(cy, b.Segs[i].H + 6);
    end;
  end;
end;

procedure TChatView.MeasureBubble(b: TChatBlock; availW: Integer);
var
  maxW, innerW, i, total, widest, h: Integer;
  old: TSegArr;
  reuse: Boolean;
begin
  { 助手气泡就是「结果」框：宽度与工具调用卡（后台操作展开后那些卡）完全一致 ——
    两边都占满 cPadX .. ClientWidth-cPadX，上下叠在一起时左右边缘严丝合缝。
    用户气泡仍按内容自适应、最多 80%，留在右侧像一条消息，不然对话就分不出谁说的。 }
  if b.Kind = bkBot then
    maxW := availW
  else
  begin
    maxW := availW * cMaxBubblePct div 100;
    if maxW < 120 then
      maxW := availW;
  end;
  innerW := maxW - 2 * cBubPadX;

  // 宽度没变 = 纯内容增长，前面没动过的段可以直接沿用上次的排版结果。
  // 没有这一步的话，每个流式 token 都要把整段回答（哪怕已经上万字）重新排一次，
  // 长回答时主线程会被排版吃满，界面就不再响应任何操作。
  reuse := (b.MeasW = availW) and (b.Segs <> nil);
  old := b.Segs;
  SplitFences(b.Text, b.Segs);
  ChunkText(b.Segs, cSegChunk);

  total := 0;
  widest := 0;
  for i := 0 to High(b.Segs) do
  begin
    h := 0;
    if reuse and (i <= High(old)) and (old[i].Kind = b.Segs[i].Kind)
      and (old[i].Lang = b.Segs[i].Lang) and (old[i].Body = b.Segs[i].Body)
      and (old[i].H > 0) then
    begin
      b.Segs[i].Lay := old[i].Lay;
      b.Segs[i].H := old[i].H;
      h := old[i].H;
      if (b.Segs[i].Kind = skText) and (b.Segs[i].Lay.Width > widest) then
        widest := b.Segs[i].Lay.Width;
      if (b.Segs[i].Kind = skCode) and (b.Segs[i].Lay.Width + 2 * cCodePad > widest) then
        widest := b.Segs[i].Lay.Width + 2 * cCodePad;
      if b.Segs[i].Kind = skText then
        Inc(total, h)
      else
        Inc(total, h + 6);
      Continue;
    end;

    if b.Segs[i].Kind = skText then
    begin
      LayoutSpans(FMeas.Canvas, ParseMd(b.Segs[i].Body), innerW, b.Segs[i].Lay);
      h := b.Segs[i].Lay.Height;
      b.Segs[i].H := h;
      if b.Segs[i].Lay.Width > widest then
        widest := b.Segs[i].Lay.Width;
      Inc(total, h);
    end
    else
    begin
      LayoutSpans(FMeas.Canvas, PlainSpans(b.Segs[i].Body, ssCode), innerW - 2 * cCodePad, b.Segs[i].Lay);
      { 以前这里把代码块封顶在 420px，结果是长代码块被硬砍掉、后面几十行永远看不到，
        连「展开全文」都救不回来。现在不再砍：整段正文超高了由气泡内部滚动兜住 }
      h := b.Segs[i].Lay.Height + 2 * cCodePad;
      b.Segs[i].H := h;
      if b.Segs[i].Lay.Width + 2 * cCodePad > widest then
        widest := b.Segs[i].Lay.Width + 2 * cCodePad;
      Inc(total, h + 6);
    end;
  end;

  if total = 0 then
  begin
    b.H := 0;          // 只有工具调用、没有正文的助手消息不占位置
    b.W := 0;
    b.Folded := False;
    b.ClipH := 0;
    b.FullH := 0;
    b.ScrY := 0;
    Exit;
  end;
  { 超长正文先折叠：正文区按 cBotFoldH 截断，底部留一条「展开全文」。
    注意这里仍然把整段都排了版 —— 段落级复用依赖它，而且展开时不用重排文字，
    只改可见高度，切换是瞬间的。 }
  b.Folded := total > cBotFoldH;
  b.FullH := total;
  if b.Folded and (not b.Expanded) then
  begin
    b.ClipH := ClipToLine(b, cBotFoldH);
    b.H := b.ClipH + cFoldBarH + 2 * cBubPadY;
  end
  else if b.Folded then
  begin
    { 展开：正文全排好了，但气泡本身不能无限长 —— 封顶在 BodyCapH，
      超出的部分靠块内滚动条/滚轮看，免得一条回答把整屏占满 }
    b.ClipH := total;
    if b.ClipH > BodyCapH then
      b.ClipH := BodyCapH;
    b.H := b.ClipH + cFoldBarH + 2 * cBubPadY;
  end
  else
  begin
    b.ClipH := total;
    b.H := total + 2 * cBubPadY;
  end;
  // 块内滚动位置随重排夹紧（内容变短、或从展开切回收起时归零）
  if (b.FullH <= b.ClipH) or (not b.Expanded) then
    b.ScrY := 0
  else
  begin
    if b.ScrY > b.FullH - b.ClipH then
      b.ScrY := b.FullH - b.ClipH;
    if b.ScrY < 0 then
      b.ScrY := 0;
  end;
  { 助手气泡固定满宽（哪怕只有一句话），否则短回答还是一小条、跟下面的工具卡对不齐；
    用户气泡按内容宽走，超了才砍到 maxW }
  if b.Kind = bkBot then
    b.W := maxW
  else
  begin
    b.W := widest + 2 * cBubPadX;
    if b.W > maxW then
      b.W := maxW;
  end;
  if b.W < 70 then
    b.W := 70;
end;

procedure TChatView.MeasureTool(b: TChatBlock; availW: Integer);
var
  innerW, argsH, lh, n: Integer;
  titleText: string;
begin
  if not FDetail then
  begin
    // 收起状态：只剩一行汇总，高度由组头统一给
    b.H := 0;
    b.FullH := 0;
    b.ClipH := 0;
    b.ScrY := 0;
    Exit;
  end;
  b.H := cToolHeadH;
  b.FullH := 0;
  b.ClipH := 0;
  { 标题行（含 ▸/▾ 前缀）只在这里按当前宽度量一次省略号：
    绘制时每帧都算的话，长标题/长入参就是每帧几十毫秒 }
  SetMonoFont(FMeas.Canvas.Font, 9);
  titleText := IfThenStr(b.Collapsed, '▸ ', '▾ ') + b.Title;
  if b.DurationText <> '' then
    titleText := titleText + '  ' + b.DurationText;
  b.TitleLine := Ellipsize(FMeas.Canvas, titleText, availW - 90);
  if b.Collapsed then
  begin
    b.ScrY := 0;          // 收回卡片时块内滚动归零，下次展开从头看
    Exit;
  end;
  // 入参由 DrawToolCard 单独画成一行（超长省略号），这里只排版输出。
  // 之前把入参也塞进 Lay，结果 DrawSpans 又画一遍，界面上出现两份 JSON。
  SetMonoFont(FMeas.Canvas.Font, 8);
  argsH := 0;
  if b.Args <> '' then
  begin
    argsH := FMeas.Canvas.TextHeight('国Ag') + 4;
    b.ArgsLine := Ellipsize(FMeas.Canvas, b.Args, availW - 26);
  end
  else
    b.ArgsLine := '';
  if (b.Args = '') and (b.Output = '') then
    Exit;                 // 只有标题的卡片，正文高度为 0
  innerW := availW - 2 * 12;
  if innerW < 60 then
    innerW := 60;
  if b.Output <> '' then
  begin
    { 同一宽度、同样的输出长度 = 排版结果还能用。切「后台操作」时几十张卡片
      都要重新量，不缓存的话每次都要把所有输出重新走一遍 SplitLong/TextWidth }
    if (b.MeasW <> availW) or (b.LayOutLen <> Length(b.Output)) or
      (Length(b.Lay.Lines) = 0) then
    begin
      LayoutSpans(FMeas.Canvas, PlainSpans(b.Output, ssCode), innerW, b.Lay);
      b.LayOutLen := Length(b.Output);
    end;
  end
  else
    b.LayOutLen := 0;
  { 入参那一行钉在卡片里不跟着滚（BodyH = 顶部 6px 空白 + 入参行）：
    全部塞进滚动区的话，第一行代码会落在「非整行」的偏移上，滚到哪都露半行 }
  b.BodyH := 6 + argsH;
  b.FullH := b.Lay.Height;
  b.ClipH := b.FullH;
  if b.ClipH > cToolMaxH - b.BodyH then
  begin
    { 输出封顶后靠卡片内的滚动条看。可见高度取整行：滚动按行步进，
      滚到底正好停在最后一行的下沿，也不会在顶部露出半行字 }
    lh := 0;
    if Length(b.Lay.Lines) > 0 then
      lh := b.Lay.Lines[0].Height;
    if lh <= 0 then
      b.ClipH := cToolMaxH - b.BodyH
    else
    begin
      n := (cToolMaxH - b.BodyH) div lh;
      if n < 1 then
        n := 1;
      b.ClipH := n * lh;
    end;
    if b.ClipH > b.FullH then
      b.ClipH := b.FullH;
  end;
  Inc(b.H, b.BodyH);
  Inc(b.H, b.ClipH);
  // 块内滚动位置随内容变短夹紧（和气泡同一套规则）
  if b.FullH <= b.ClipH then
    b.ScrY := 0
  else
  begin
    if b.ScrY > b.FullH - b.ClipH then
      b.ScrY := b.FullH - b.ClipH;
    if b.ScrY < 0 then
      b.ScrY := 0;
  end;
end;

procedure TChatView.MeasureReason(b: TChatBlock; availW: Integer);
begin
  if not FDetail then
  begin
    b.H := 0;
    Exit;
  end;
  b.H := 22;
  if b.Collapsed then
    Exit;
  LayoutSpans(FMeas.Canvas, PlainSpans(b.Text, ssDim), availW - 40, b.Lay);
  Inc(b.H, b.Lay.Height + 6);
end;

procedure TChatView.MeasureFold(b: TChatBlock; availW: Integer);
begin
  b.H := 24;
  if b.Collapsed then
    Exit;
  LayoutSpans(FMeas.Canvas, ParseMd(b.Text), availW - 40, b.Lay);
  Inc(b.H, b.Lay.Height + 6);
end;

procedure TChatView.MeasureOne(b: TChatBlock; availW: Integer);
begin
  case b.Kind of
    bkUser, bkBot: MeasureBubble(b, availW);
    bkTool: MeasureTool(b, availW);
    bkReason: MeasureReason(b, availW);
    bkFold: MeasureFold(b, availW);
    bkDivider: b.H := 30;
    bkNotice, bkErr, bkSys:
      begin
        LayoutSpans(FMeas.Canvas, ParseMd(b.Text), availW, b.Lay);
        b.H := b.Lay.Height + 4;
      end;
  end;
end;

procedure TChatView.DumpBlocks;
var
  i, k: Integer;
  b: TChatBlock;
  sl: TStringList;
  s: string;
begin
  if GetEnvironmentVariable('WXD_DUMP') = '' then
    Exit;
  sl := TStringList.Create;
  sl.Add(Format('client=%dx%d contentH=%d blocks=%d', [ClientWidth, ClientHeight, FContentH, FBlocks.Count]));
  for i := 0 to FBlocks.Count - 1 do
  begin
    b := GetBlock(i);
    s := Format('%d kind=%d Y=%d H=%d W=%d segs=%d len=%d grp=%d exp=%d fold=%d clip=%d full=%d scr=%d body=%d',
      [i, Ord(b.Kind), b.Y, b.H, b.W, Length(b.Segs), Length(b.Text), b.GroupCount,
       Ord(b.Expanded), Ord(b.Folded), b.ClipH, b.FullH, b.ScrY, b.BodyH]);
    for k := 0 to High(b.Segs) do
      s := s + Format(' {seg%d k=%d H=%d layH=%d layW=%d ln=%d}',
        [k, Ord(b.Segs[k].Kind), b.Segs[k].H, b.Segs[k].Lay.Height,
         b.Segs[k].Lay.Width, Length(b.Segs[k].Lay.Lines)]);
    s := s + ' txt=' + StringReplace(Copy(b.Text, 1, 50), #10, '\n', [rfReplaceAll]);
    sl.Add(s);
  end;
  try
    sl.SaveToFile(ExtractFilePath(ParamStr(0)) + 'wxdump.txt');
  except
  end;
  sl.Free;
end;

procedure TChatView.InvalidateLayout;
var
  i: Integer;
  b: TChatBlock;
begin
  for i := 0 to FBlocks.Count - 1 do
  begin
    b := GetBlock(i);
    b.H := -1;
    b.MeasW := 0;
  end;
end;

procedure TChatView.RefreshLayout;
begin
  InvalidateLayout;
  Relayout;
  // 光标位置、选区坐标都按旧排版算的，换字之后一律作废
  ClearSel;
  Refresh;
end;

procedure TChatView.Redraw;
begin
  Refresh;
  Update;                  // 立刻画，调用方紧接着要看结果
end;

procedure TChatView.RelayoutCore;
var
  availW, i, j, y, cnt: Integer;
  b: TChatBlock;
begin
  { 欢迎页示例按钮的热区是绘制时顺手记下的；一旦开始对话，
    欢迎页不再画，旧热区必须作废，否则点空白处也会触发示例提问 }
  if FBlocks.Count > 0 then
  begin
    SetLength(FPills, 0);
    SetLength(FPillText, 0);
  end;
  availW := ClientWidth - 2 * cPadX;
  if availW < 120 then
    availW := 120;
  y := cPadTop;

  i := 0;
  while i < FBlocks.Count do
  begin
    b := GetBlock(i);
    if b.Kind = bkTool then
    begin
      // 连续的若干个工具调用算一组
      j := i;
      cnt := 0;
      while (j < FBlocks.Count) and (GetBlock(j).Kind = bkTool) do
      begin
        Inc(cnt);
        Inc(j);
      end;
      if FDetail then
      begin
        for j := i to i + cnt - 1 do
        begin
          b := GetBlock(j);
          b.GroupCount := 0;
          // 只重排真正脏了的块：流式追加时其余块高度可以直接复用，
          // 否则每来一个 token 就把整段历史重新解析一遍（长对话直接卡死）
          if (b.H < 0) or (b.MeasW <> availW) then
          begin
            MeasureOne(b, availW);
            b.MeasW := availW;
          end;
          b.Y := y;
          if b.H > 0 then
            Inc(y, b.H + 6);
        end;
      end
      else
      begin
        // 组头占一行，其余高度清零
        for j := i to i + cnt - 1 do
        begin
          b := GetBlock(j);
          b.GroupCount := 0;
          b.H := 0;
        end;
        b := GetBlock(i);
        b.GroupCount := cnt;
        b.H := 24;
        b.Y := y;
        Inc(y, b.H + cGap);
      end;
      i := i + cnt;
      Continue;
    end;

    if (b.H < 0) or (b.MeasW <> availW) then
    begin
      MeasureOne(b, availW);
      b.MeasW := availW;
    end;
    b.Y := y;
    if b.H > 0 then
      Inc(y, b.H + cGap);
    Inc(i);
  end;

    FContentH := y + cPadBottom;
    if FContentH < ClientHeight then
      FContentH := ClientHeight;
    FLastW := availW;
    DumpBlocks;
end;

procedure TChatView.Relayout;
begin
  RelayoutCore;
  // 流式追加时：原本就贴在底部就继续贴底，用户往上翻过就别抢位置
  if FFollow then
    SyncScroll(True)
  else
    ClampTop;
  Refresh;
end;

{ 标记 [y0,y1) 这一段下次要重画。
  刚整屏画过（FDirtyBand = False）就以这一段为起点，否则并进已有的脏带 }
procedure TChatView.MarkBand(y0, y1: Integer);
begin
  if FDirtyAll or (not FBackValid) then
  begin
    Invalidate;          // 反正要整屏，不用收窄
    Exit;
  end;
  if y0 < 0 then
    y0 := 0;
  if y1 > ClientHeight then
    y1 := ClientHeight;
  if y0 >= y1 then
    Exit;
  if not FDirtyBand then
  begin
    FDirtyTop := y0;
    FDirtyBot := y1;
    FDirtyBand := True;
  end
  else
  begin
    if y0 < FDirtyTop then
      FDirtyTop := y0;
    if y1 > FDirtyBot then
      FDirtyBot := y1;
  end;
  Invalidate;
end;

{ 从第 i 块往下重画。
   流式追加只改最后一块，上面的历史一个像素都没动 —— 以前这里走 Refresh，
   整屏重排 + 整屏重画，11 次/秒的刷新把界面闪成一片。
   FTop 变了（贴底跟随时内容整体上移）就先 ScrollDC 把像素搬走，再补脏带 }
procedure TChatView.RepaintFromBlock(i, oldTop: Integer);
var
  d, yc: Integer;
begin
  d := FTop - oldTop;
  if (d <> 0) and FBackValid and (not FDirtyAll) then
    ScrollBack(d);
  if (i < 0) or (i >= FBlocks.Count) then
  begin
    Refresh;
    Exit;
  end;
  yc := GetBlock(i).Y - FTop;
  MarkBand(yc, ClientHeight);
end;

{ 追加类操作的统一入口：只重排、只重画受影响的那一段。
   以前每个 Append/Add 都走 Relayout（整屏重排 + 整屏重画），流式回答
   11 次/秒的刷新全按最贵的路子走 }
procedure TChatView.LayOutFrom(i, mode: Integer);
var
  oldTop: Integer;
begin
  oldTop := FTop;
  RelayoutCore;
  case mode of
    1: SyncScroll(True);
    2: ClampTop;
  else
    if FFollow then
      SyncScroll(True)
    else
      ClampTop;
  end;
  RepaintFromBlock(i, oldTop);
end;

{ ---------------------------------------------------------------- 绘制 }

procedure TChatView.DrawSegs(b: TChatBlock; bi, x, y, w, clipH: Integer; base: TColor);
var
  i, cy: Integer;
  r: TRect;
  saved: Integer;
  dc: Cardinal;
begin
  { 折叠时把整块正文裁到 clipH 高度内；块内滚动时整段正文上移 ScrY。
    用 GDI 裁剪而不是逐行判断：最后一行可能被切在字中间，硬裁会留下半截笔画 }
  dc := Cardinal(Canvas.Handle);
  if clipH > 0 then
    saved := GdiSaveDC(dc)
  else
    saved := 0;
  if clipH > 0 then
    GdiIntersectClipRect(dc, x - cBubPadX, y, x + w + cBubPadX, y + clipH);
  try
    cy := y - b.ScrY;
    for i := 0 to High(b.Segs) do
    begin
      if b.Segs[i].Kind = skText then
      begin
        if FSelOn then
          DrawSegSel(b, bi, i, x, cy);
        // 文字必须透明背景画，否则会把下面的选区高亮刷掉（FillRound 留下的是实心画刷）
        Canvas.Brush.Style := bsClear;
        { 只画落在裁剪区里的行：长回答正文可能上千行，可见的只有十几行 }
        if clipH > 0 then
          DrawSpansRange(Canvas, b.Segs[i].Lay, x, cy, y, y + clipH, base)
        else
          DrawSpans(Canvas, b.Segs[i].Lay, x, cy, base);
        Inc(cy, b.Segs[i].H);
      end
      else
      begin
        r := Rect(x, cy, x + w, cy + b.Segs[i].H);
        FillRound(Canvas, r, 6, clCodeBg);
        StrokeRound(Canvas, r, 6, clBorder);
        if FSelOn then
          DrawSegSel(b, bi, i, r.Left + cCodePad, r.Top + cCodePad);
        if b.Segs[i].Lang <> '' then
        begin
          SetMonoFont(Canvas.Font, 7);
          Canvas.Font.Color := clMuted;
          Canvas.Brush.Style := bsClear;
          Canvas.TextOut(r.Right - 8 - Canvas.TextWidth(b.Segs[i].Lang), r.Top + 3,
            b.Segs[i].Lang);
        end;
        Canvas.Brush.Style := bsClear;
        if clipH > 0 then
          DrawSpansRange(Canvas, b.Segs[i].Lay, r.Left + cCodePad, r.Top + cCodePad,
            y, y + clipH, clText2)
        else
          DrawSpans(Canvas, b.Segs[i].Lay, r.Left + cCodePad, r.Top + cCodePad, clText2);
        Inc(cy, b.Segs[i].H + 6);
      end;
    end;
  finally
    if saved <> 0 then
      GdiRestoreDC(dc, saved);
  end;
end;

{ 长正文底部的「展开全文 / 收起」条：一条分隔线 + 一行文字 }
procedure TChatView.DrawFoldBar(b: TChatBlock; const r: TRect);
var
  y: Integer;
  s: string;
begin
  y := r.Top + cBubPadY + b.ClipH;
  HLine(Canvas, r.Left + cBubPadX, r.Right - cBubPadX, y,
    MixColor(clBorder, clPanel2, 40));
  SetUiFont(Canvas.Font, 9);
  Canvas.Brush.Style := bsClear;
  if b.Expanded then
  begin
    Canvas.Font.Color := clMuted;
    s := Tr('▴ 收起', '▴ Collapse');
  end
  else
  begin
    Canvas.Font.Color := clAccent;
    s := Format(Tr('▾ 展开全文（共 %s 字）', '▾ Show all (%s chars)'),
      [GroupDigits(Utf8Chars(b.Text))]);
  end;
  Canvas.TextOut(r.Left + cBubPadX, y + (cFoldBarH - Canvas.TextHeight('国Ag')) div 2, s);
end;

{ 展开后仍然超高的气泡：在气泡内部的右留白里画一根细滚动条，
   提示「这块自己还能滚」，同时给拖拽一个看得见的把手 }
procedure TChatView.DrawInnerBar(b: TChatBlock);
var
  track, rr: TRect;
  trackH, barH, y: Integer;
begin
  if not InnerTrack(b, track) then
    Exit;
  trackH := track.Bottom - track.Top;
  barH := trackH * b.ClipH div b.FullH;
  if barH < 24 then
    barH := 24;
  if barH > trackH then
    barH := trackH;
  if b.FullH > b.ClipH then
    y := track.Top + (trackH - barH) * b.ScrY div (b.FullH - b.ClipH)
  else
    y := track.Top;
  { 6px 宽、clMuted：深色卡片底上 4px 的 clBorder2 太淡，用户根本看不出
    「这里还能滚」，而滚动条存在的意义就是让人看见 }
  rr := Rect(track.Right - 10, y, track.Right - 4, y + barH);
  if FDragInner and (FDragInnerBlk >= 0) and (FDragInnerBlk < FBlocks.Count)
    and (GetBlock(FDragInnerBlk) = b) then
    FillRound(Canvas, rr, 3, clAccent)
  else
    FillRound(Canvas, rr, 3, clMuted);
end;

function TChatView.InnerTrack(b: TChatBlock; out track: TRect): Boolean;
var
  r: TRect;
  t: Integer;
begin
  Result := InnerScrollable(b);
  if not Result then
    Exit;
  r := BubbleRectOf(b);
  if b.Kind = bkTool then
    t := r.Top + cToolHeadH + b.BodyH   // 工具卡：标题栏和入参行不滚
  else
    t := r.Top + cBubPadY;
  track := Rect(r.Left, t, r.Right, t + b.ClipH);
end;

function TChatView.InnerScrollable(b: TChatBlock): Boolean;
begin
  { 气泡：只有「展开态 + 正文被封顶」的内部才滚 —— 折叠态是预览，靠底下那条
    「展开全文」铺开更直观，一个巴掌大的窗口里拖 4px 细条反而难用。
    工具卡：没有折叠条，正文一律封顶在 cToolMaxH，超出的部分只能靠内部滚动。 }
  if b.Kind = bkTool then
    Exit(FDetail and (not b.Collapsed) and (b.ClipH > 0) and (b.FullH > b.ClipH));
  Result := (b.Kind in [bkUser, bkBot]) and b.Folded and b.Expanded and
    (b.FullH > b.ClipH) and (b.ClipH > 0);
end;

function TChatView.BubbleRectOf(b: TChatBlock): TRect;
var
  x: Integer;
begin
  if b.Kind = bkTool then
  begin
    // 工具卡整行铺开，左边距和气泡一致
    Result := Rect(cPadX, b.Y, ClientWidth - cPadX, b.Y + b.H);
    Exit;
  end;
  if b.Kind = bkUser then
    x := ClientWidth - cPadX - b.W
  else
    x := cPadX;
  Result := Rect(x, b.Y, x + b.W, b.Y + b.H);
end;

function TChatView.InInnerBar(b: TChatBlock; X, Y: Integer): Boolean;
var
  track: TRect;
  cy: Integer;
begin
  Result := False;
  if not InnerTrack(b, track) then
    Exit;
  cy := Y + FTop;        // 视口坐标 → 内容坐标
  Result := (X >= track.Right - 12) and (X <= track.Right) and
    (cy >= track.Top) and (cy <= track.Bottom);
end;

procedure TChatView.DragInnerTo(b: TChatBlock; Y: Integer);
var
  track: TRect;
  p: Integer;
begin
  if not InnerTrack(b, track) then
    Exit;
  p := (Y + FTop) - track.Top;
  if p < 0 then
    p := 0;
  if p > b.ClipH then
    p := b.ClipH;
  b.ScrY := p * (b.FullH - b.ClipH) div b.ClipH;
  if b.ScrY > b.FullH - b.ClipH then
    b.ScrY := b.FullH - b.ClipH;
  if b.ScrY < 0 then
    b.ScrY := 0;
  SnapScroll(b);
  Refresh;
end;

procedure TChatView.SnapScroll(b: TChatBlock);
var
  lh: Integer;
begin
  if b.Kind <> bkTool then
    Exit;
  if Length(b.Lay.Lines) = 0 then
    Exit;
  lh := b.Lay.Lines[0].Height;
  if lh <= 0 then
    Exit;
  b.ScrY := (b.ScrY div lh) * lh;
  if b.ScrY > b.FullH - b.ClipH then
    b.ScrY := b.FullH - b.ClipH;
  if b.ScrY < 0 then
    b.ScrY := 0;
end;

procedure TChatView.DrawBubble(b: TChatBlock; isUser: Boolean; bi: Integer);
var
  r: TRect;
  x: Integer;
begin
  if b.H <= 0 then
    Exit;
  if isUser then
    x := ClientWidth - cPadX - b.W
  else
    x := cPadX;
  r := Rect(x, b.Y, x + b.W, b.Y + b.H);
  if isUser then
    FillRound(Canvas, r, 10, clUser)
  else
  begin
    FillRound(Canvas, r, 10, clPanel2);
    StrokeRound(Canvas, r, 10, MixColor(clBorder, clBg, 30));
  end;
  // 用户气泡的底色和助手气泡不一样，正文字色要分开给：
  // 深色主题是深藏蓝底配浅字，浅色主题是浅橙底配深字，同一个 clText 两边都对不了
  if isUser then
    DrawSegs(b, bi, r.Left + cBubPadX, r.Top + cBubPadY, b.W - 2 * cBubPadX, b.ClipH, clOnUser)
  else
    DrawSegs(b, bi, r.Left + cBubPadX, r.Top + cBubPadY, b.W - 2 * cBubPadX, b.ClipH, clText);
  DrawInnerBar(b);
  if b.Folded then
    DrawFoldBar(b, r);
end;

procedure TChatView.DrawRunlogRow(b: TChatBlock);
var
  s: string;
  y: Integer;
begin
  s := Format(Tr('▸ 后台操作 · %d 次工具调用（点击展开）', '▸ Tool calls · %d (click to expand)'),
    [b.GroupCount]);
  SetMonoFont(Canvas.Font, 9);
  Canvas.Font.Color := clDim;
  Canvas.Brush.Style := bsClear;
  y := b.Y + (b.H - Canvas.TextHeight('国Ag')) div 2;
  // 左侧竖线，呼应网页 .runlog 的 border-left
  VLine(Canvas, cPadX, b.Y + 3, b.Y + b.H - 3, clBorder2);
  Canvas.TextOut(cPadX + 10, y, Ellipsize(Canvas, s, ClientWidth - 2 * cPadX - 20));
end;

procedure TChatView.DrawToolCard(b: TChatBlock);
var
  r, hr: TRect;
  x, y, hh, saved: Integer;
  dc: Cardinal;
  chev: string;
begin
  if b.H <= 0 then
    Exit;
  x := cPadX;
  r := Rect(x, b.Y, ClientWidth - cPadX, b.Y + b.H);
  FillRound(Canvas, r, 8, clCodeBg);
  StrokeRound(Canvas, r, 8, clBorder);

  // 头部：圆角矩形 + 补平下沿，做出「只有上面两个圆角」的效果
  hh := cToolHeadH;
  hr := Rect(r.Left, r.Top, r.Right, r.Top + hh);
  FillRound(Canvas, hr, 8, clPanel3);
  FillBox(Canvas, Rect(r.Left + 1, r.Top + hh - 8, r.Right - 1, r.Top + hh), clPanel3);
  HLine(Canvas, r.Left + 1, r.Right - 1, r.Top + hh - 1, clBorder);

  chev := IfThenStr(b.Collapsed, '▸ ', '▾ ');
  SetMonoFont(Canvas.Font, 9);
  Canvas.Font.Color := clToolName;
  Canvas.Brush.Style := bsClear;
  // 标题行排版时就算好了省略号（见 MeasureTool）：每帧重算长标题太贵
  if b.TitleLine <> '' then
    Canvas.TextOut(r.Left + 10, r.Top + (hh - Canvas.TextHeight('国Ag')) div 2, b.TitleLine)
  else
    Canvas.TextOut(r.Left + 10, r.Top + (hh - Canvas.TextHeight('国Ag')) div 2,
      Ellipsize(Canvas, chev + b.Title, r.Right - r.Left - 90));

  // 右侧状态
  if b.Status = 'ok' then
  begin
    Canvas.Font.Color := clOk;
    Canvas.TextOut(r.Right - 10 - Canvas.TextWidth(Tr('完成', 'done')),
      r.Top + (hh - Canvas.TextHeight(Tr('完成', 'done'))) div 2, Tr('完成', 'done'));
  end
  else if b.Status = 'bad' then
  begin
    Canvas.Font.Color := clErr;
    Canvas.TextOut(r.Right - 10 - Canvas.TextWidth(Tr('失败', 'failed')),
      r.Top + (hh - Canvas.TextHeight(Tr('失败', 'failed'))) div 2, Tr('失败', 'failed'));
  end
  else
  begin
    Canvas.Font.Color := clMuted;
    Canvas.TextOut(r.Right - 10 - Canvas.TextWidth(Tr('运行中', 'running')),
      r.Top + (hh - Canvas.TextHeight(Tr('运行中', 'running'))) div 2, Tr('运行中', 'running'));
  end;

  if b.Collapsed or (b.Output = '') and (b.Args = '') then
    Exit;

  SetMonoFont(Canvas.Font, 8);
  // 工具入参：一行等宽，太长截断；它钉在标题下面，不跟着正文滚
  if b.Args <> '' then
  begin
    Canvas.Font.Color := clDim;
    if b.ArgsLine <> '' then
      Canvas.TextOut(r.Left + 10, r.Top + hh + 6, b.ArgsLine)
    else
      Canvas.TextOut(r.Left + 10, r.Top + hh + 6,
        Ellipsize(Canvas, b.Args, r.Right - r.Left - 26));
  end;
  if (b.Output = '') or (b.ClipH <= 0) then
    Exit;

  y := r.Top + hh + b.BodyH - b.ScrY;   // 块内滚动：正文整段上移 ScrY
  { 输出必须裁在卡片里：以前完全不裁，长代码会直接画到下一张卡片上去。
    跟气泡一样用 GDI 裁剪，滚动条拖到哪里都对齐得上 }
  dc := Cardinal(Canvas.Handle);
  saved := GdiSaveDC(dc);
  GdiIntersectClipRect(dc, r.Left + 1, r.Top + hh + b.BodyH, r.Right - 1,
    r.Top + hh + b.BodyH + b.ClipH);
  try
    if b.Status = 'bad' then
      Canvas.Font.Color := clErr
    else
      Canvas.Font.Color := clOutText;
    { 只画裁进卡片里的那几行：输出可能有上千行，以前每帧都整段 TextOut 一遍，
      160 行就要 8~9 ms，滚动直接掉到 50fps 以下 }
    DrawSpansRange(Canvas, b.Lay, r.Left + 10, y,
      r.Top + hh + b.BodyH, r.Top + hh + b.BodyH + b.ClipH, Canvas.Font.Color);
  finally
    if saved <> 0 then
      GdiRestoreDC(dc, saved);
  end;
  DrawInnerBar(b);
end;

procedure TChatView.DrawReason(b: TChatBlock);
var
  s: string;
  y: Integer;
begin
  if b.H <= 0 then
    Exit;
  SetUiFont(Canvas.Font, 9);
  Canvas.Font.Color := clDim;
  Canvas.Brush.Style := bsClear;
  s := IfThenStr(b.Collapsed, Tr('▸ 思考', '▸ Thinking'), Tr('▾ 思考', '▾ Thinking'));
  if b.DurationText <> '' then
    s := s + '  ' + b.DurationText;
  y := b.Y + (22 - Canvas.TextHeight('国Ag')) div 2;
  Canvas.TextOut(cPadX + 10, y, s);
  if not b.Collapsed then
  begin
    VLine(Canvas, cPadX + 10, b.Y + 22, b.Y + b.H - 2, clBorder2);
    { 只画视口内的行：思考正文可能几千字、上百行，整段 TextOut 一遍
      每帧都是白扔的（展开后台时更明显） }
    DrawSpansRange(Canvas, b.Lay, cPadX + 22, b.Y + 24,
      FTop, FTop + ClientHeight, clDim);
  end;
end;

procedure TChatView.DrawFold(b: TChatBlock);
var
  s: string;
  y: Integer;
begin
  if b.H <= 0 then
    Exit;
  VLine(Canvas, cPadX, b.Y, b.Y + b.H, clBorder2);
  SetUiFont(Canvas.Font, 9);
  Canvas.Font.Color := clWarn;
  Canvas.Brush.Style := bsClear;
  s := IfThenStr(b.Collapsed, '▸ ', '▾ ') + b.Title;
  y := b.Y + 3;
  Canvas.TextOut(cPadX + 10, y, Ellipsize(Canvas, s, ClientWidth - 2 * cPadX - 20));
  if not b.Collapsed then
    DrawSpans(Canvas, b.Lay, cPadX + 10, b.Y + 24, clDim);
end;

procedure TChatView.DrawDivider(b: TChatBlock);
var
  tw, cy: Integer;
begin
  SetUiFont(Canvas.Font, 8);
  Canvas.Font.Color := clMuted;
  Canvas.Brush.Style := bsClear;
  tw := Canvas.TextWidth(b.Text);
  cy := b.Y + b.H div 2;
  HLine(Canvas, cPadX, (ClientWidth - tw) div 2 - 10, cy, clBorder);
  HLine(Canvas, (ClientWidth + tw) div 2 + 10, ClientWidth - cPadX, cy, clBorder);
  Canvas.TextOut((ClientWidth - tw) div 2, cy - Canvas.TextHeight('国Ag') div 2, b.Text);
end;

procedure TChatView.DrawInline(b: TChatBlock; AColor: TColor);
begin
  if b.H <= 0 then
    Exit;
  DrawSpans(Canvas, b.Lay, cPadX, b.Y + 2, AColor);
end;

procedure TChatView.DrawBlock(b: TChatBlock; bi: Integer);
begin
  case b.Kind of
    bkUser: DrawBubble(b, True, bi);
    bkBot: DrawBubble(b, False, bi);
    bkTool:
      if b.GroupCount > 0 then
        DrawRunlogRow(b)
      else
        DrawToolCard(b);
    bkReason: DrawReason(b);
    bkFold: DrawFold(b);
    bkDivider: DrawDivider(b);
    bkNotice: DrawInline(b, clWarn);
    bkErr: DrawInline(b, clErr);
    bkSys: DrawInline(b, clDim);
  end;
end;

procedure TChatView.DrawWelcome;
var
  cx, y, i, totalW, tw: Integer;
  r: TRect;
  pills: array[0..3] of string;
  widths: array[0..3] of Integer;
  x: Integer;

  { 免责声明：示例按钮下方两行居中，跟随界面语言。
     y 传入时指向按钮区底部，这里再加间距。 }
  procedure DrawDisclaimer;
  var
    d1, d2: string;
  begin
    d1 := Tr('本工具拥有自主编程、调试、操作电脑的能力，',
      'This tool can program, debug and operate your computer.');
    d2 := Tr('使用本工具造成的一切后果自负，如不同意请勿使用！',
      'Use at your own risk - do not use it if you disagree!');
    SetUiFont(Canvas.Font, 9);
    Canvas.Font.Color := clDim;
    Canvas.TextOut(cx - Canvas.TextWidth(d1) div 2, y + 18, d1);
    Canvas.TextOut(cx - Canvas.TextWidth(d2) div 2, y + 36, d2);
  end;
begin
  pills[0] := Tr('列一下当前目录的文件', 'List the files in this folder');
  pills[1] := Tr('看看磁盘还剩多少', 'How much disk space is left');
  pills[2] := Tr('用 VBS 弹个输入框', 'Pop an input box with VBS');
  pills[3] := Tr('打开网页抓标题', 'Open a page and grab its title');

  cx := ClientWidth div 2;
  y := ClientHeight div 5;
  if y < 30 then
    y := 30;

  // logo：W 用矢量画（跟 icon.ico 同比例），避免小字号粗体糊成一团
  r := Rect(cx - 24, y, cx + 24, y + 48);
  FillRound(Canvas, r, 13, clAccent);
  DrawBrandW(Canvas, r, clWhite);
  Inc(y, 62);

  SetMonoFont(Canvas.Font, 16, True);
  Canvas.Font.Color := clText;
  tw := Canvas.TextWidth('WZXP');
  Canvas.TextOut(cx - tw div 2, y, 'WZXP');
  Inc(y, Canvas.TextHeight('WZXP') + 6);

  SetUiFont(Canvas.Font, 9);
  Canvas.Font.Color := clDim;
  tw := Canvas.TextWidth(Tr('DOS · VBS · 网页 · 原生复刻版', 'DOS · VBS · Web · native rebuild'));
  Canvas.TextOut(cx - tw div 2, y, Tr('DOS · VBS · 网页 · 原生复刻版', 'DOS · VBS · Web · native rebuild'));
  Inc(y, 34);

  // 示例按钮：先量宽再居中排一行
  SetUiFont(Canvas.Font, 9);
  totalW := 0;
  for i := 0 to 3 do
  begin
    widths[i] := Canvas.TextWidth(pills[i]) + 28;
    Inc(totalW, widths[i]);
    if i > 0 then
      Inc(totalW, 8);
  end;
  SetLength(FPills, 4);
  SetLength(FPillText, 4);
  if totalW > ClientWidth - 40 then
  begin
    // 太窄就竖排
    x := cx;
    for i := 0 to 3 do
    begin
      r := Rect(cx - widths[i] div 2, y, cx + widths[i] div 2, y + 30);
      FPills[i] := r;
      FPillText[i] := pills[i];
      FillRound(Canvas, r, 15, clHover);
      StrokeRound(Canvas, r, 15, clBorder2);
      Canvas.Font.Color := clText2;
      Canvas.TextOut(r.Left + 14, r.Top + (30 - Canvas.TextHeight('国Ag')) div 2, pills[i]);
      Inc(y, 38);
    end;
    Dec(y, 8);            // 最后一次 Inc 多走了 8，退回去才是按钮底
    DrawDisclaimer;
    Exit;
  end;
  x := cx - totalW div 2;
  for i := 0 to 3 do
  begin
    r := Rect(x, y, x + widths[i], y + 30);
    FPills[i] := r;
    FPillText[i] := pills[i];
    FillRound(Canvas, r, 15, clHover);
    StrokeRound(Canvas, r, 15, clBorder2);
    Canvas.Font.Color := clText2;
    Canvas.TextOut(r.Left + 14, r.Top + (30 - Canvas.TextHeight('国Ag')) div 2, pills[i]);
    Inc(x, widths[i] + 8);
  end;
  Inc(y, 30);            // 让 y 落到横排按钮底，再画免责声明
  DrawDisclaimer;
end;

procedure TChatView.PerfFrame(t0: Int64);
var
  t: Int64;
  d: Double;
begin
  { 分项统计由 Paint 里累加，这里只负责收尾 }
  Windows.QueryPerformanceCounter(t);
  d := (t - t0) * 1000.0 / FPerfFreq;
  FPerfMs := FPerfMs + d;
  if d > FPerfMax then
    FPerfMax := d;
  if (FPerfMin < 0) or (d < FPerfMin) then
    FPerfMin := d;
  Inc(FPerfN);
  { WX_FRAME=1 时一帧一行，用来查「谁在不停地重画」；平时只在攒够 60 帧后记一行 }
  if (FPerfN >= 60) or (GetEnvironmentVariable('WX_FRAME') <> '') then
    PerfLog;
end;

procedure TChatView.PerfNote(const s: string);
var
  sl: TStringList;
  p: string;
begin
  if not FPerfOn then
    Exit;
  p := ExtractFilePath(ParamStr(0)) + 'wxperf.log';
  sl := TStringList.Create;
  try
    if FileExists(p) then
      sl.LoadFromFile(p);
    sl.Add(FormatDateTime('hh:nn:ss', Now) + ' ' + s);
    sl.SaveToFile(p);
  except
  end;
  sl.Free;
end;

procedure TChatView.PerfLog;
var
  sl: TStringList;
  p: string;
begin
  p := ExtractFilePath(ParamStr(0)) + 'wxperf.log';
  sl := TStringList.Create;
  try
    if FileExists(p) then
      sl.LoadFromFile(p);
    sl.Add(Format('%s frames=%d avg=%.2f min=%.2f max=%.2f ms (fill %.2f / blocks %.2f) | drawn~%d client=%dx%d blocks=%d contentH=%d top=%d detail=%d',
      [FormatDateTime('hh:nn:ss', Now), FPerfN, FPerfMs / FPerfN, FPerfMin, FPerfMax,
       FPerfFill / FPerfN, FPerfBlocks / FPerfN,
       FPerfDrawn div FPerfN, ClientWidth, ClientHeight, FBlocks.Count, FContentH,
       FTop, Ord(FDetail)]));
    sl.SaveToFile(p);
  except
  end;
  sl.Free;
  FPerfMs := 0;
  FPerfMax := 0;
  FPerfMin := -1;
  FPerfDrawn := 0;
  FPerfFill := 0;
  FPerfBlocks := 0;
  FPerfN := 0;
end;

procedure TChatView.RenderBand(y0, y1: Integer);
var
  i: Integer;
  b: TChatBlock;
  dc: Cardinal;
  saved: Integer;
  cv: TCanvas;
begin
  if y1 > ClientHeight then
    y1 := ClientHeight;
  if y0 < 0 then
    y0 := 0;
  if (y0 >= y1) or (ClientWidth <= 0) then
    Exit;
  EnsureBack;
  cv := FBack.Canvas;
  // 1) 先把这一条刷成底色（客户区坐标，此时原点还没挪）
  FillBox(cv, Rect(0, y0, ClientWidth, y1), clBg);
  // 2) 只在这条带子里画块：GDI 裁剪设备坐标、块坐标用「原点 = FTop」的内容坐标
  dc := Cardinal(cv.Handle);
  saved := GdiSaveDC(dc);
  try
    GdiIntersectClipRect(dc, 0, y0, ClientWidth, y1);
    SetWindowOrgEx(dc, 0, FTop, nil);
    try
      if FBlocks.Count = 0 then
        DrawWelcome
      else
        for i := 0 to FBlocks.Count - 1 do
        begin
          b := GetBlock(i);
          // 只有视口内的块才画：长对话每次重绘都从第一条画到最后一条，
          // 在 XP 的慢速软绘上会明显掉帧
          if b.H <= 0 then
            Continue;
          if b.Y + b.H < FTop + y0 - 8 then
            Continue;
          if b.Y > FTop + y1 + 8 then
            Break;
          DrawBlock(b, i);
          if FPerfOn then
            Inc(FPerfDrawn);
        end;
    finally
      SetWindowOrgEx(dc, 0, 0, nil);
    end;
  finally
    GdiRestoreDC(dc, saved);
  end;
  DrawScrollBar;
end;

{ 背景擦除：我们自己每帧都把整块缓冲 BitBlt 上去，Windows 再擦一遍纯属多余 ——
  擦完到贴图之间那一瞬间露出的底色，就是满屏刷新时那一下「闪」 }
procedure TChatView.WMEraseBkgnd(var Msg: TWMEraseBkgnd);
begin
  Msg.Result := 1;
end;

procedure TChatView.Paint;
var
  dc: HDC;
  pt0, pt1, pt2: Int64;
  y0, y1: Integer;
begin
  if FPerfOn then
    Windows.QueryPerformanceCounter(pt0);
  EnsureBack;
  { 整屏重画只有三种情况：内容/尺寸变了（Refresh）、缓冲还不完整、或者这次
    失效落在脏带之外（窗口被别的窗口盖住再露出来）。其余都是「滚动」——
    只补画露出来的那一条，剩下的像素是上一帧搬过来的 }
  if FDirtyAll or (not FBackValid) or (not FDirtyBand) then
  begin
    y0 := 0;
    y1 := ClientHeight;
  end
  else
  begin
    y0 := FDirtyTop;
    y1 := FDirtyBot;
  end;
  if FPerfOn then
    Windows.QueryPerformanceCounter(pt1);
  RenderBand(y0, y1);
  if FPerfOn then
  begin
    Windows.QueryPerformanceCounter(pt2);
    FPerfBlocks := FPerfBlocks + (pt2 - pt1) * 1000.0 / FPerfFreq;
  end;
  { 整块贴上去：一帧一次 BitBlt。哪怕只重画了一条也整块贴 —— 这样窗口被
    遮挡后重新露出来时，缓冲里的内容天然是对的，不用再区分更新区 }
  dc := TCustomControl(Self).Canvas.Handle;
  if (dc <> 0) and (FBack.Width = ClientWidth) and (FBack.Height = ClientHeight) then
  begin
    BitBlt(dc, 0, 0, ClientWidth, ClientHeight, FBack.Canvas.Handle, 0, 0, SRCCOPY);
  end;
  FDirtyAll := False;
  FDirtyBand := False;
  FBackValid := True;
  if FPerfOn then
  begin
    Windows.QueryPerformanceCounter(pt1);   // 贴图耗时记进 fill 分项
    FPerfFill := FPerfFill + (pt1 - pt2) * 1000.0 / FPerfFreq;
    PerfFrame(pt0);
  end;
end;

{ 自绘细滚动条：原生 TScrollBox 的滚动条在深色界面上是一条刺眼的亮白条 }
procedure TChatView.DrawScrollBar;
var
  maxTop, trackH, barH, y: Integer;
  r: TRect;
begin
  { 右边这一条不跟着内容滚动（ScrollBack 里把它排除在搬移区之外），
    所以每帧先刷回底色：否则滑块移动后会在原位留下一条残影 }
  FillBox(Canvas, Rect(ClientWidth - 12, 0, ClientWidth, ClientHeight), clBg);
  maxTop := FContentH - ClientHeight;
  if maxTop <= 0 then
    Exit;
  trackH := ClientHeight - 8;
  barH := trackH * ClientHeight div FContentH;
  if barH < 30 then
    barH := 30;
  y := 4 + (trackH - barH) * FTop div maxTop;
  r := Rect(ClientWidth - 7, y, ClientWidth - 3, y + barH);
  FillRound(Canvas, r, 2, clBorder2);
end;

procedure TChatView.Resize;
begin
  inherited Resize;
  if ClientWidth <= 0 then
    Exit;
  { 尺寸真的变了才重排。LCL 里任何 TLabel 改一次 Caption 都会走
    AdjustSize → 根窗口 DoAllAutoSize → 对本窗口里每一个可见控件调一遍 Resize，
    哪怕尺寸一点没变。以前这里无条件 Relayout + Refresh，于是状态栏的「已运行
    ×分×秒」每两秒跳一下，整块对话区就跟着重排、重刷一屏 —— 看上去就是界面在闪。 }
  if (ClientWidth = FLastCW) and (ClientHeight = FLastCH) then
    Exit;
  FLastCW := ClientWidth;
  FLastCH := ClientHeight;
  { 气泡封顶高度是按窗口高算的：窗口拉高拉矮都得重新量一遍，
    否则「能不能滚」的判断还停在旧值上 }
  if BodyCapH <> FLastCap then
  begin
    FLastCap := BodyCapH;
    InvalidateLayout;
  end;
  Relayout;
end;

{ ---------------------------------------------------------------- 交互 }

function TChatView.HitBlock(Y: Integer): Integer;
var
  i: Integer;
  b: TChatBlock;
begin
  Result := -1;
  Inc(Y, FTop);          // 视口坐标 → 内容坐标
  for i := 0 to FBlocks.Count - 1 do
  begin
    b := GetBlock(i);
    if (b.H > 0) and (Y >= b.Y) and (Y < b.Y + b.H) then
      Exit(i);
  end;
end;

function TChatView.Interactive(b: TChatBlock): Boolean;
begin
  Result := b.Kind in [bkTool, bkReason, bkFold];
end;

procedure TChatView.MouseMove(Shift: TShiftState; X, Y: Integer);
var
  i, maxTop: Integer;
  cur: TCursor;
  p: TWxTextPos;
  b: TChatBlock;
begin
  inherited MouseMove(Shift, X, Y);

  // 拖拽选区：拖到上下边缘时自动滚动，长消息也能一路选过去
  if FSeling and (ssLeft in Shift) then
  begin
    if Y < 2 then
      SetTop(FTop - 12)
    else if Y > ClientHeight - 2 then
      SetTop(FTop + 12);
    if PosAt(X, Y, p) then
    begin
      FSelB := p;
      FSelOn := not ((FSelA.Block = FSelB.Block) and (FSelA.Seg = FSelB.Seg) and
        (FSelA.Line = FSelB.Line) and (FSelA.CharOff = FSelB.CharOff));
      Refresh;
    end;
    Exit;
  end;

  if FDragBar then
  begin
    maxTop := FContentH - ClientHeight;
    FFollow := False;
    SetTop(FDragTop + (Y - FDragY) * maxTop div (ClientHeight - 8));
    Exit;
  end;

  if FDragInner then
  begin
    if (FDragInnerBlk >= 0) and (FDragInnerBlk < FBlocks.Count) then
      DragInnerTo(GetBlock(FDragInnerBlk), Y);
    Exit;
  end;

  i := HitBlock(Y);
  cur := crDefault;
  if i >= 0 then
  begin
    b := GetBlock(i);
    if InInnerBar(b, X, Y) then
      cur := crArrow
    else if Interactive(b) or InFoldBar(b, Y) then
      cur := crHandPoint
    else if (X >= ClientWidth - 10) and (FContentH > ClientHeight) then
      cur := crArrow;
  end
  else if (X >= ClientWidth - 10) and (FContentH > ClientHeight) then
    cur := crArrow;
  { 移动只改光标，不重画。以前这里还记了一个「当前悬停块」，一变就 Refresh ——
    可 FHover 从没参与过绘制（Draw 系列一次都没读过它），等于鼠标每跨过一个
    块边界就让整块对话区重排 + 重画一遍。块挨着块，跨起来很频繁，看上去就是
    「鼠标一动，界面跟着闪」。以后真要给卡片加悬停高亮，记得只失效那一块，
    别整屏 Refresh }
  if Cursor <> cur then
    Cursor := cur;
end;

procedure TChatView.MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Integer);
begin
  inherited MouseUp(Button, Shift, X, Y);
  FDragBar := False;
  FDragInner := False;
  FSeling := False;
end;

procedure TChatView.MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer);
var
  i: Integer;
  b: TChatBlock;
  p: Integer;
  pos: TWxTextPos;
begin
  inherited MouseDown(Button, Shift, X, Y);
  i := HitBlock(Y);
  FMenuBlock := i;        // 右键菜单要知道落在哪个块上

  if Button = mbRight then
  begin
    Refresh;              // 菜单由控件的 PopupMenu 自动弹出
    Exit;
  end;
  if Button <> mbLeft then
    Exit;

  // 滚动条拖拽
  if (X >= ClientWidth - 10) and (FContentH > ClientHeight) then
  begin
    FDragBar := True;
    FDragY := Y;
    FDragTop := FTop;
    Exit;
  end;

  // 欢迎页示例：只有当前确实在画欢迎页（无对话块、未滚动）时热区才有效
  if (FBlocks.Count = 0) and (FTop = 0) then
    for p := 0 to High(FPills) do
      if PtInRect(FPills[p], Point(X, Y)) then
      begin
        if Assigned(FOnPickExample) then
          FOnPickExample(FPillText[p]);
        Exit;
      end;

  if i < 0 then
    Exit;
  b := GetBlock(i);

  // 气泡内部的滚动条：按下就跳到对应位置，拖动由 MouseMove 跟手
  if InInnerBar(b, X, Y) then
  begin
    FDragInner := True;
    FDragInnerBlk := i;
    DragInnerTo(b, Y);
    Exit;
  end;

  // 长回答底部的「展开全文 / 收起」条
  if InFoldBar(b, Y) then
  begin
    ToggleFold(i);
    Exit;
  end;

  // 气泡里的正文：按下就起一个选区，拖动由 MouseMove 更新，双击选中整条
  if b.Kind in [bkUser, bkBot] then
    if PosAt(X, Y, pos) then
    begin
      FSelA := pos;
      FSelB := pos;
      if ssDouble in Shift then
      begin
        FSelA := PosStartOf(i);
        FSelB := PosEndOf(i);
        FSelOn := True;
      end
      else
      begin
        FSelOn := False;
        FSeling := True;
      end;
      Refresh;
      Exit;
    end;

  if b.Kind = bkTool then
  begin
    if (b.GroupCount > 0) or (not FDetail) then
    begin
      // 收起状态点整行 = 展开后台操作
      if Assigned(FOnAskDetail) then
        FOnAskDetail(Self);
      Exit;
    end;
    { 只有标题栏（带 ▾ / ▸ 的那一行）能收起卡片。正文区留给滚动条和滚轮，
      不然想拖着看长代码，手一抖落在正文上整张卡片就缩回去了。 }
    if Y + FTop <= b.Y + cToolHeadH then
      ToggleCollapse(i);
    Exit;
  end;
  if (b.Kind = bkReason) or (b.Kind = bkFold) then
    ToggleCollapse(i);
end;


procedure TChatView.ClampTop;
var
  maxTop: Integer;
begin
  maxTop := FContentH - ClientHeight;
  if maxTop < 0 then
    maxTop := 0;
  if FTop > maxTop then
    FTop := maxTop;
  if FTop < 0 then
    FTop := 0;
end;

procedure TChatView.SetTop(v: Integer);
var
  old, d: Integer;
begin
  old := FTop;
  FTop := v;
  ClampTop;
  d := FTop - old;
  { 位置没变（比如已经在底部还在往下滚）就什么都不用重画 }
  if d = 0 then
    Exit;
  { 位置变了就试着「搬像素」：只把露出来的那一条重画 }
  if FBackValid and (not FDirtyAll) then
    ScrollBack(d);
  Invalidate;      // 只让窗口失效：重画范围由 ScrollBack 标的脏带来决定
end;

procedure TChatView.SyncScroll(force: Boolean);
var
  atBottom: Boolean;
  maxTop: Integer;
begin
  maxTop := FContentH - ClientHeight;
  if maxTop < 0 then
    maxTop := 0;
  if force then
    FFollow := True
  else
  begin
    // 用户往上翻着看的时候不要抢滚动位置
    atBottom := FTop >= maxTop - 40;
    FFollow := atBottom;
  end;
  if FFollow then
    FTop := maxTop
  else
    ClampTop;
end;

function TChatView.DoMouseWheel(Shift: TShiftState; WheelDelta: Integer;
  MousePos: TPoint): Boolean;
var
  step, bi, mx, old: Integer;
  b: TChatBlock;
  inner: Boolean;
begin
  step := WheelDelta div 120 * 64;
  { 鼠标压在「自己还能滚」的气泡上时先滚块内：展开后的长回答封顶在 BodyCapH，
    剩下的部分只能靠块内滚动看。滚到块的尽头再交还给整页，不会「滚不动」 }
  bi := HitBlock(MousePos.Y);
  if bi >= 0 then
  begin
    b := GetBlock(bi);
    if InnerScrollable(b) then
    begin
      inner := True;
      if (step < 0) and (b.ScrY >= b.FullH - b.ClipH) then
        inner := False        // 块内已到底 → 整页往下
      else if (step > 0) and (b.ScrY <= 0) then
        inner := False;       // 块内已到顶 → 整页往上
      if inner then
      begin
        mx := b.ScrY - step;
        if mx < 0 then
          mx := 0;
        if mx > b.FullH - b.ClipH then
          mx := b.FullH - b.ClipH;
        old := b.ScrY;
        b.ScrY := mx;
        SnapScroll(b);        // 工具卡按整行滚，避免顶上露出半截字
        if (step < 0) and (b.ScrY = old) then
          inner := False      // 整行对齐后可能差几个像素滚不动，交还整页
        else
        begin
          Refresh;
          Exit(True);
        end;
      end;
    end;
  end;
  FFollow := False;
  SetTop(FTop - step);
  // 滚到底了就恢复「跟随」，下一条流式内容才会自动贴底
  if FTop >= FContentH - ClientHeight - 40 then
    FFollow := True;
  Result := True;
end;

{ ================================================================
  选区与复制
  自绘控件里没有「原生可选中文字」，所以这里补一套：拖动选字、双击选整条、
  右键菜单、Ctrl+C（由主窗体的键盘预处理转过来）。高亮直接画在气泡底色上、
  文字之前，视觉上和网页选中一致。
  ================================================================ }

{ UTF-8 里把字节偏移对齐到字符边界：鼠标可能落在半个汉字上 }
function SnapUtf8(const s: string; i: Integer): Integer;
begin
  Result := i;
  if Result < 0 then
    Result := 0;
  if Result > Length(s) then
    Result := Length(s);
  while (Result > 0) and (Result < Length(s)) and
    ((Ord(s[Result + 1]) and $C0) = $80) do
    Dec(Result);
end;

{ 视觉顺序：块 → 分段 → 行 → 行内字符 }
function CmpPos(const a, b: TWxTextPos): Integer;
begin
  if a.Block <> b.Block then
    Exit(a.Block - b.Block);
  if a.Seg <> b.Seg then
    Exit(a.Seg - b.Seg);
  if a.Line <> b.Line then
    Exit(a.Line - b.Line);
  Result := a.CharOff - b.CharOff;
end;

{ 块的可复制文本。
  气泡块从排版结果里取，等于「屏幕上看到的样子」（不带 ** ` # 这些标记）；
  其余块（提示/错误/思考/工具）没有分段，直接用原文。 }
function TChatView.BlockText(b: TChatBlock): string;
var
  i, li: Integer;
  L: TLayout;
  s: string;
begin
  if Length(b.Segs) = 0 then
  begin
    case b.Kind of
      bkTool:
        begin
          Result := b.Title;
          if b.Args <> '' then
            Result := Result + ' ' + b.Args;
          if b.Output <> '' then
            Result := Result + #13#10 + b.Output;
        end;
    else
      Result := b.Text;
    end;
    Exit;
  end;

  Result := '';
  for i := 0 to High(b.Segs) do
  begin
    if (i > 0) and (Result <> '') then
      Result := Result + #13#10;      // 正文与代码块之间空一行
    L := b.Segs[i].Lay;
    for li := 0 to High(L.Lines) do
    begin
      s := LineText(L, li);
      if (li > 0) then
        Result := Result + #13#10;
      Result := Result + s;
    end;
  end;
end;

function TChatView.BubbleOrigin(b: TChatBlock; out bx, by: Integer): Boolean;
begin
  Result := b.Kind in [bkUser, bkBot];
  if not Result then
    Exit;
  if b.Kind = bkUser then
    bx := ClientWidth - cPadX - b.W + cBubPadX
  else
    bx := cPadX + cBubPadX;
  by := b.Y + cBubPadY;
end;

function TChatView.LineText(const L: TLayout; li: Integer): string;
var
  ri: Integer;
begin
  Result := '';
  if (li < 0) or (li > High(L.Lines)) then
    Exit;
  for ri := L.Lines[li].First to L.Lines[li].First + L.Lines[li].Count - 1 do
    if (ri >= 0) and (ri <= High(L.Runs)) then
      Result := Result + L.Runs[ri].Text;
end;

{ 行内第 ci 个字符的左边 x（相对排版原点） }
function TChatView.CharXIn(const L: TLayout; li, ci: Integer): Integer;
var
  ri, n, k: Integer;
  s: string;
begin
  Result := 0;
  if (li < 0) or (li > High(L.Lines)) then
    Exit;
  if ci <= 0 then
    Exit;
  n := 0;
  for ri := L.Lines[li].First to L.Lines[li].First + L.Lines[li].Count - 1 do
  begin
    if (ri < 0) or (ri > High(L.Runs)) then
      Continue;
    s := L.Runs[ri].Text;
    if n + Length(s) <= ci then
      Inc(n, Length(s))
    else
    begin
      k := ci - n;
      if k <= 0 then
        Exit(L.Runs[ri].X);
      if k > Length(s) then
        k := Length(s);
      FMeas.Canvas.Font := StyleFont(L.Runs[ri].Style);
      Exit(L.Runs[ri].X + FMeas.Canvas.TextWidth(Copy(s, 1, k)));
    end;
  end;
  Result := L.Lines[li].Width;
end;

{ x → 行内字符位置。CharXIn 单调，二分即可（长行也不会卡） }
function TChatView.CharAtX(const L: TLayout; li, px: Integer): Integer;
var
  s: string;
  lo, hi, mid: Integer;
begin
  Result := 0;
  s := LineText(L, li);
  if s = '' then
    Exit;
  if px <= 0 then
    Exit;
  lo := 0;
  hi := Length(s);
  while lo < hi do
  begin
    mid := (lo + hi + 1) div 2;
    if CharXIn(L, li, mid) <= px then
      lo := mid
    else
      hi := mid - 1;
  end;
  Result := SnapUtf8(s, lo);
end;

function TChatView.PosAt(X, Y: Integer; out p: TWxTextPos): Boolean;
var
  bi, i, cy, cyy, seg, lastSeg: Integer;
  ox, oy, lx, ly, bx, by, li: Integer;
  b: TChatBlock;
  L: TLayout;
begin
  Result := False;
  bi := HitBlock(Y);
  if bi < 0 then
    Exit;
  b := GetBlock(bi);
  if not BubbleOrigin(b, bx, by) then
    Exit;
  if Length(b.Segs) = 0 then
    Exit;

  cyy := Y + FTop + b.ScrY;   // 视口 → 内容；块内滚动过就把命中点往下推
  cy := by;
  seg := -1;
  lastSeg := 0;
  lx := bx;
  ly := by;
  ox := bx;
  oy := by;
  for i := 0 to High(b.Segs) do
  begin
    if b.Segs[i].Kind = skText then
    begin
      if (cyy >= cy) and (cyy < cy + b.Segs[i].H) then
      begin
        seg := i;
        ox := bx;
        oy := cy;
        Break;
      end;
      lastSeg := i;
      lx := bx;
      ly := cy;
      Inc(cy, b.Segs[i].H);
    end
    else
    begin
      if (cyy >= cy) and (cyy < cy + b.Segs[i].H + 6) then
      begin
        seg := i;
        ox := bx + cCodePad;
        oy := cy + cCodePad;
        Break;
      end;
      lastSeg := i;
      lx := bx + cCodePad;
      ly := cy + cCodePad;
      Inc(cy, b.Segs[i].H + 6);
    end;
  end;
  if seg < 0 then
  begin
    seg := lastSeg;
    ox := lx;
    oy := ly;
  end;

  L := b.Segs[seg].Lay;
  li := High(L.Lines);
  for i := 0 to High(L.Lines) do
    if cyy < oy + L.Lines[i].Top + L.Lines[i].Height then
    begin
      li := i;
      Break;
    end;
  if li < 0 then
    li := 0;

  p.Block := bi;
  p.Seg := seg;
  p.Line := li;
  p.CharOff := CharAtX(L, li, X - ox);
  Result := True;
end;

function TChatView.PosStartOf(bi: Integer): TWxTextPos;
var
  b: TChatBlock;
  seg: Integer;
begin
  Result.Block := bi;
  Result.Seg := 0;
  Result.Line := 0;
  Result.CharOff := 0;
  if (bi < 0) or (bi >= FBlocks.Count) then
    Exit;
  b := GetBlock(bi);
  if Length(b.Segs) = 0 then
    Exit;
  seg := 0;
  while (seg < High(b.Segs)) and (Length(b.Segs[seg].Lay.Lines) = 0) do
    Inc(seg);
  Result.Seg := seg;
end;

function TChatView.PosEndOf(bi: Integer): TWxTextPos;
var
  b: TChatBlock;
  seg, li: Integer;
begin
  Result.Block := bi;
  Result.Seg := 0;
  Result.Line := 0;
  Result.CharOff := 0;
  if (bi < 0) or (bi >= FBlocks.Count) then
    Exit;
  b := GetBlock(bi);
  if Length(b.Segs) = 0 then
    Exit;
  seg := High(b.Segs);
  while (seg > 0) and (Length(b.Segs[seg].Lay.Lines) = 0) do
    Dec(seg);
  Result.Seg := seg;
  li := High(b.Segs[seg].Lay.Lines);
  if li < 0 then
    li := 0;
  Result.Line := li;
  Result.CharOff := Length(LineText(b.Segs[seg].Lay, li));
end;

procedure TChatView.DrawSegSel(b: TChatBlock; bi, seg, ox, oy: Integer);
var
  lo, hi, ls, le: TWxTextPos;
  li, c1, c2, x1, x2: Integer;
  s: string;
  col: TColor;
  L: TLayout;
begin
  if not FSelOn then
    Exit;
  if (bi < 0) or (bi >= FBlocks.Count) then
    Exit;
  if (seg < 0) or (seg > High(b.Segs)) then
    Exit;
  lo := FSelA;
  hi := FSelB;
  if CmpPos(lo, hi) > 0 then
  begin
    lo := FSelB;
    hi := FSelA;
  end;

  if b.Kind = bkUser then
    // 往「正文色」方向混，深浅两套主题下都是一个能看出差别的色阶：
    // 深色主题提亮，浅色主题压暗（往白色混在浅色气泡上等于没选）
    col := MixColor(clUser, clText2, 22)
  else
    col := MixColor(clPanel2, clAccent, 40);

  L := b.Segs[seg].Lay;
  for li := 0 to High(L.Lines) do
  begin
    s := LineText(L, li);
    ls.Block := bi;
    ls.Seg := seg;
    ls.Line := li;
    ls.CharOff := 0;
    le := ls;
    le.CharOff := Length(s);

    if CmpPos(ls, hi) >= 0 then
      Continue;                       // 整行在选区终点之后
    if CmpPos(le, lo) <= 0 then
      Continue;                       // 整行在选区起点之前

    c1 := 0;
    c2 := Length(s);
    if (lo.Block = bi) and (lo.Seg = seg) and (lo.Line = li) then
      c1 := lo.CharOff;
    if (hi.Block = bi) and (hi.Seg = seg) and (hi.Line = li) then
      c2 := hi.CharOff;
    if c2 < c1 then
      c2 := c1;
    c1 := SnapUtf8(s, c1);
    c2 := SnapUtf8(s, c2);
    if c2 = c1 then
      Continue;

    x1 := CharXIn(L, li, c1);
    x2 := CharXIn(L, li, c2);
    if (c2 >= Length(s)) and (x2 - x1 < 5) then
      Inc(x2, 5);                     // 行尾补一点宽度，选中空行也看得见
    FillBox(Canvas, Rect(ox + x1, oy + L.Lines[li].Top,
      ox + x2, oy + L.Lines[li].Top + L.Lines[li].Height), col);
  end;
end;

function TChatView.TextInSel: string;
var
  lo, hi, ls, le: TWxTextPos;
  bi, seg, li, segFrom, segTo, liFrom, liTo, c1, c2: Integer;
  b: TChatBlock;
  s: string;
  L: TLayout;
begin
  Result := '';
  if not FSelOn then
    Exit;
  lo := FSelA;
  hi := FSelB;
  if CmpPos(lo, hi) > 0 then
  begin
    lo := FSelB;
    hi := FSelA;
  end;

  for bi := lo.Block to hi.Block do
  begin
    if (bi < 0) or (bi >= FBlocks.Count) then
      Continue;
    b := GetBlock(bi);
    if not (b.Kind in [bkUser, bkBot]) then
      Continue;
    if Length(b.Segs) = 0 then
      Continue;

    segFrom := 0;
    segTo := High(b.Segs);
    if bi = lo.Block then
      segFrom := lo.Seg;
    if bi = hi.Block then
      segTo := hi.Seg;
    if segFrom < 0 then
      segFrom := 0;
    if segTo > High(b.Segs) then
      segTo := High(b.Segs);

    for seg := segFrom to segTo do
    begin
      L := b.Segs[seg].Lay;
      if Length(L.Lines) = 0 then
        Continue;
      liFrom := 0;
      liTo := High(L.Lines);
      if (bi = lo.Block) and (seg = lo.Seg) then
        liFrom := lo.Line;
      if (bi = hi.Block) and (seg = hi.Seg) then
        liTo := hi.Line;
      if liFrom < 0 then
        liFrom := 0;
      if liTo > High(L.Lines) then
        liTo := High(L.Lines);

      for li := liFrom to liTo do
      begin
        s := LineText(L, li);
        ls.Block := bi;
        ls.Seg := seg;
        ls.Line := li;
        ls.CharOff := 0;
        le := ls;
        le.CharOff := Length(s);

        if CmpPos(ls, hi) >= 0 then
          Continue;
        if CmpPos(le, lo) <= 0 then
          Continue;

        c1 := 0;
        c2 := Length(s);
        if (lo.Block = bi) and (lo.Seg = seg) and (lo.Line = li) then
          c1 := lo.CharOff;
        if (hi.Block = bi) and (hi.Seg = seg) and (hi.Line = li) then
          c2 := hi.CharOff;
        if c2 < c1 then
          c2 := c1;
        c1 := SnapUtf8(s, c1);
        c2 := SnapUtf8(s, c2);
        if Result <> '' then
          Result := Result + sLineBreak;
        Result := Result + Copy(s, c1 + 1, c2 - c1);
      end;
    end;
  end;
end;

function TChatView.HasSelection: Boolean;
begin
  Result := FSelOn;
end;

function TChatView.CopySelection: Boolean;
var
  s: string;
begin
  Result := False;
  if not FSelOn then
    Exit;
  s := TextInSel;
  if s = '' then
    Exit;
  Clipboard.AsText := s;
  Result := True;
end;

procedure TChatView.ClearSel;
begin
  if not FSelOn and not FSeling then
    Exit;
  FSelOn := False;
  FSeling := False;
  Refresh;
end;

procedure TChatView.SelectAll;
var
  i, first, last: Integer;
begin
  first := -1;
  last := -1;
  for i := 0 to FBlocks.Count - 1 do
    if GetBlock(i).Kind in [bkUser, bkBot] then
    begin
      if first < 0 then
        first := i;
      last := i;
    end;
  if first < 0 then
    Exit;
  FSelA := PosStartOf(first);
  FSelB := PosEndOf(last);
  FSelOn := True;
  Refresh;
end;

function TChatView.AllTranscript: string;
var
  i: Integer;
  b: TChatBlock;
  s, part: string;
begin
  Result := '';
  for i := 0 to FBlocks.Count - 1 do
  begin
    b := GetBlock(i);
    if b.Kind in [bkDivider] then
      Continue;
    part := BlockText(b);
    if Trim(part) = '' then
      Continue;
    case b.Kind of
      bkUser: s := Tr('我：', 'Me: ') + part;
      bkBot: s := 'WZXP：' + part;
      bkTool: s := Tr('［工具］', '[tool] ') + part;
      bkReason: s := Tr('［思考］', '[thinking] ') + part;
    else
      s := part;
    end;
    if Result <> '' then
      Result := Result + #13#10#13#10;
    Result := Result + s;
  end;
end;

procedure TChatView.MakeMenu;
var
  mi: TMenuItem;
begin
  FMenu := TPopupMenu.Create(Self);
  mi := TMenuItem.Create(FMenu);
  mi.Caption := Tr('复制选中文字', 'Copy selection') + #9'Ctrl+C';
  mi.OnClick := @DoMenuCopySel;
  FMenu.Items.Add(mi);

  mi := TMenuItem.Create(FMenu);
  mi.Caption := Tr('复制这一条', 'Copy this message');
  mi.OnClick := @DoMenuCopyBlock;
  FMenu.Items.Add(mi);

  mi := TMenuItem.Create(FMenu);
  mi.Caption := '-';
  FMenu.Items.Add(mi);

  mi := TMenuItem.Create(FMenu);
  mi.Caption := Tr('全选对话', 'Select all');
  mi.OnClick := @DoMenuSelectAll;
  FMenu.Items.Add(mi);

  mi := TMenuItem.Create(FMenu);
  mi.Caption := Tr('复制整段对话', 'Copy whole conversation');
  mi.OnClick := @DoMenuCopyAll;
  FMenu.Items.Add(mi);

  PopupMenu := FMenu;
end;

procedure TChatView.DoMenuCopySel(Sender: TObject);
begin
  if not CopySelection then
    Beep;
end;

procedure TChatView.DoMenuCopyBlock(Sender: TObject);
var
  s: string;
begin
  if (FMenuBlock < 0) or (FMenuBlock >= FBlocks.Count) then
    Exit;
  s := BlockText(GetBlock(FMenuBlock));
  if s = '' then
    Exit;
  Clipboard.AsText := s;
end;

procedure TChatView.DoMenuCopyAll(Sender: TObject);
var
  s: string;
begin
  s := AllTranscript;
  if s = '' then
    Exit;
  Clipboard.AsText := s;
end;

procedure TChatView.DoMenuSelectAll(Sender: TObject);
begin
  SelectAll;
end;

end.
