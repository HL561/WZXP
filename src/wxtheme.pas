unit wxtheme;
{ 深色主题：配色 + 控件样式 + 三个扁平自绘控件。
   LCL 没有样式表，配色集中在一张语义色表里，再补几个自绘控件
   （TWxButton / TWxChip / TWxSelect）——
   系统原生按钮在深色底上是一块灰疙瘩，观感差太远。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  Classes, SysUtils, Graphics, Controls, StdCtrls, ExtCtrls, ComCtrls, Forms,
  Dialogs, Menus, LCLType, LMessages, Windows, wxdraw, wxi18n, wxutil;

type
  { 四套配色。原版网页版只有一套 CSS 变量，这里把「同一组语义色」做成表，
    切换主题就是换一整张表 —— 所有自绘控件都是 Paint 时现读这些变量，
    所以换表之后重绘一次就整体变色。 }
  TThemeId = (thGraphite, thSandstone, thPorcelain, thMidnight);

  TWxTheme = record
    Key: string;             // 写进配置文件的标识
    Name: string;            // Graphite
    Desc: string;            // 深色 / 浅色
    { 主题表是单元初始化时建的，那会儿界面语言还没读出来（配置在 wxmain 里才加载），
      所以这里两种语言都存着，画的时候再按当前语言挑。 }
    DescEn: string;
    Dark: Boolean;
    Swatch: array[0..2] of TColor;   // 风格列表里的三个小色块

    Bg, Side, Panel, Panel2, Panel3, Border, Border2: TColor;
    Text, Text2, Dim, Muted: TColor;
    Accent, Accent2, OnAccent: TColor;
    User, OnUser: TColor;
    Hover, Sel, SelBar: TColor;
    Ok, Warn, Err, ToolName: TColor;
    CodeBg, OutText, ROText, ROBg, ROBorder: TColor;
  end;

const
  cThemeCount = Ord(High(TThemeId)) + 1;

var
  { 语义色。原来是 const，现在换成运行期变量：ApplyTheme 一次性改写，
    其它单元里几百处 `Color := clBg` 的写法一个字都不用动。
    这里的初值与 Graphite 相同，保证初始化之前也不至于全黑。 }
  clBg:        TColor = $001A1614;   // #14161a 窗口底
  clSide:      TColor = $00161210;   // #101216 侧栏（比窗口更暗）
  clPanel:     TColor = $00211B18;   // #181b21 面板
  clPanel2:    TColor = $002E2622;   // #22262e 输入框 / 普通按钮
  clPanel3:    TColor = $002C2420;   // #20242c 工具卡头部
  clBorder:    TColor = $00382F2A;   // #2a2f38
  clBorder2:   TColor = $00463B34;   // #343b46
  clText:      TColor = $00ECE8E6;   // #e6e8ec
  clText2:     TColor = $00DED1C9;   // #c9d1de
  clDim:       TColor = $00A1938B;   // #8b93a1
  clMuted:     TColor = $0080726B;   // #6b7280
  clAccent:    TColor = $003C7AF0;   // #f07a3c 橙（主色）
  clAccent2:   TColor = $002C6AE0;   // #e06a2c 悬停
  clUser:      TColor = $007A4A2D;   // #2d4a7a 用户气泡
  clHover:     TColor = $0027201C;   // #1c2027 悬停底
  clSel:       TColor = $00332A24;   // #242a33 选中项
  clSelBar:    TColor = $003C7AF0;   // 选中项左侧竖条
  clOk:        TColor = $008AD17F;   // #7fd18a
  clWarn:      TColor = $004AB0D8;   // #d8b04a
  clErr:       TColor = $006B6BFF;   // #ff6b6b
  clToolName:  TColor = $005AA3F0;   // #f0a35a 工具名
  clCodeBg:    TColor = $00161210;   // #101216 代码块底
  clOutText:   TColor = $00B0E0A9;   // #a9e0b0 工具成功输出
  clROText:    TColor = $006BB8FF;   // #ffb86b 只读标记
  clROBg:      TColor = $0018212A;   // #2a2118
  clROBorder:  TColor = $002A5A7A;   // #7a5a2a
  { 这两条是深浅主题分开后新加的：强调色上的字、用户气泡上的字。
    深色主题里用户气泡是深藏蓝，得用白字；浅色主题里气泡是浅橙，得用深字。 }
  clOnAccent:  TColor = clWhite;
  clOnUser:    TColor = $00E8E4E6;

function ThemeAt(i: Integer): TWxTheme;
function ThemeIndexOf(const key: string): Integer;
function CurrentTheme: TWxTheme;
function CurrentThemeId: TThemeId;
{ 配置里存的是 'sandstone' 这样的键；认不出来就当 Graphite }
function ThemeFromKey(const key: string): TThemeId;
procedure ApplyTheme(id: TThemeId);
{ 换主题后把已有界面就地重新上色：按「旧主题色 → 新主题色」逐控件映射，
   原生 TPanel/TLabel/TEdit 与自绘控件缓存的 Font 都能覆盖到，不用重建窗口。
   必须显式告诉它「这棵树现在用的是哪套色板」（from），不能用「上一次 ApplyTheme
   的旧值」——设置窗口里连换两次主题时，主界面还停在第一套，两次之间又插了
   一次 ApplyTheme，靠全局旧值会映射错。 }
procedure RestyleTree(P: TWinControl; const from: TWxTheme);

var
  { 字体名原来是 const，改成运行期变量：设置页改完立刻生效，
    其它单元里几百处 SetUiFont(...) 一个字都不用动。 }
  uiFontName: string = 'Microsoft YaHei';
  monoFontName: string = 'Consolas';
  { 界面基准字号。所有 SetUiFont / SetMonoFont 传进来的尺寸（8/9/10/12 这些
    「层级」）都按 9 等比缩放，放大后层级关系保持不变。 }
  uiFontBase: Integer = 9;
  { 对话区正文字号：wxdraw 里那套排版字体按它建（默认 10，比界面正文大一档） }
  chatFontBase: Integer = 10;

const
  cDefaultUiFont = 'Microsoft YaHei';
  cDefaultMonoFont = 'Consolas';
  cDefaultUiSize = 9;
  cDefaultChatSize = 10;
  { 两档字号各自的可调范围。
    界面这一档收得紧：窗口里绝大多数控件是按像素摆的（28px 高的页签、
    30px 高的按钮、42px 高的顶栏），13pt 起按钮上的字就开始顶到边框。
    自绘的那几块（会话列表、侧栏底部状态区、底部状态条）行高是按实测字高
    算的（见 wxui 的 SyncMetrics / SyncStatusBar），放大不会叠字；剩下的
    固定高度控件才是 12 的天花板，所以停在 12。
    对话区是自绘 + 自己量字折行的，放大到 24 也不会错位，所以放得宽。 }
  cMinUiPt = 8;
  cMaxUiPt = 12;
  cMinChatPt = 8;
  cMaxChatPt = 24;

  { 设置页两个 token 量级下拉的档位。1K = 1000、1M = 1000000：
    跟配置文件里手写的数字一一对应（1000000 ↔ 1M），不用再看一串零。
    默认档单独给，配置里是 0（从没设过）时显示的就是它。 }
  cCtxWinOpts: array[0..2] of string = ('300K', '600K', '1M');
  cCtxWinDefault = 1000000;
  cConvCapOpts: array[0..5] of string = ('500K', '1M', '5M', '10M', '50M', '100M');
  { 默认 50M：跟 wxguard 的 guardTokenCapDefault 必须是同一个数，
    一个管「运行时实际闸值」、一个管「设置页下拉显示哪一档」，改一个漏一个
    就会出现「界面写着 50M、实际按 10M 停」这种对不上的事。 }
  cConvCapDefault = 50000000;

  { 其余数值项也一律改下拉：手敲一个 27 步、830 秒没有意义，档位按各自的有效范围
    取「常用值 + 上下界」，默认档就是 wxguard 里的缺省值。
    单轮 token 上限多一个 '0' 档 —— 0 = 取消绝对上限，回到上面那个百分比。 }
  cStepOpts: array[0..8] of string =
    ('20', '30', '40', '60', '80', '100', '150', '200', '300');
  cStepDefault = 100;
  cWallOpts: array[0..6] of string =
    ('300', '600', '900', '1800', '3600', '5400', '7200');
  cWallDefault = 1800;
  cRepeatOpts: array[0..7] of string = ('4', '6', '8', '10', '15', '20', '50', '100');
  cRepeatDefault = 8;
  cStaleOpts: array[0..7] of string = ('3', '4', '6', '8', '10', '15', '20', '50');
  cStaleDefault = 6;
  cPctOpts: array[0..6] of string = ('40', '50', '60', '70', '80', '90', '100');
  cPctDefault = 80;
  cTurnCapOpts: array[0..7] of string =
    ('0', '30K', '50K', '100K', '200K', '500K', '1M', '2M');
  cTurnCapDefault = 0;

  { 上下文折叠：一次性折掉多少比例。默认 50 —— 折一半，留下的那一半足够让
    模型接着知道刚才在干什么；低于 20 收不回首轮开销，高于 80 会把刚说过的话
    也一铲子铲掉。 }
  cFoldPctOpts: array[0..4] of string = ('30', '40', '50', '60', '70');
  cFoldPctDefault = 50;

{ 把「层级字号」换算成当前基准下的实际磅值 }
function ScaledPt(pt: Integer): Integer;
procedure SetUiFont(F: TFont; ASize: Integer = 9; ABold: Boolean = False);
procedure SetMonoFont(F: TFont; ASize: Integer = 9; ABold: Boolean = False);

{ 字体设置：改全局字体名与字号、重建 wxdraw 的排版字体，再把已经建出来的
  窗口就地换字（不重建控件）。空字符串 / 0 表示该项不改；
  字号超范围会被夹到 cMin*/cMax* 之间。 }
procedure ApplyFontSettings(const famUI, famMono: string; basePt, chatPt: Integer);
{ 把一棵控件树里的旧字体名换成当前字体名，字号按 oldBase → uiFontBase 等比缩放 }
procedure RestyleFonts(P: TWinControl; const oldUI, oldMono: string; oldBase: Integer);
{ 系统里装了的字体（风格页的下拉框用） }
procedure ListInstalledFonts(sl: TStrings);
function IfThenStr(c: Boolean; const a, b: string): string;

procedure StyleForm(F: TCustomForm);
procedure StyleLabel(l: TLabel; AColor: TColor);
procedure StyleMemo(m: TMemo; AReadOnly: Boolean = True);
procedure StyleInput(m: TMemo);
procedure StyleEdit(e: TEdit);
procedure StyleButton(b: TButton);
procedure StyleCheck(c: TCheckBox);
procedure StyleCombo(c: TComboBox);
procedure StyleList(l: TListBox);
procedure StyleScrollBox(sb: TScrollBox);

{ 「上下文窗口」「对话 token 最大上限」这类量级下拉框的填值。
  n <= 0 时退到 def 那一档；接口自报的特殊值（128000 这种）不在标准项里，
  临时插一项顶上，绝不把框留成空的 —— 空框看起来像「没设」，
  一保存就把真实值抹了。stdCount = 标准项个数，多出来的全是上次临时插的。 }
procedure SetAmountCombo(c: TComboBox; n, def, stdCount: Integer);
{ 文本档位下拉（步数 / 秒数 / 百分数 / 单轮上限那种）。want 为空或找不到时用
  fallback；老配置里存过档位外的值（27 步）就临时补一项，保证不显示空框。 }
procedure SetOptCombo(c: TComboBox; const want, fallback: string; stdCount: Integer);
{ 字号下拉：标准项是 minPt..maxPt，范围外的历史值同样补一项顶上 }
procedure SetFontSizeCombo(c: TComboBox; pt, minPt, maxPt: Integer);

{ 让 Win10 1809+ / Win11 的原生构件（滚动条、下拉箭头、复选框方框、标题栏）
  跟着走暗色。不调这个的话，深色界面上会突兀地出现亮白滚动条和白色勾选框。
  用的是 uxtheme 的两个未公开导出（序号 135/136），老系统上没有就自动跳过。 }
procedure EnableDarkMode;
procedure DarkenWindow(h: HWND);

{ ---------------------------------------------------------------- 自绘控件 }

type
  { 圆角扁平按钮：对应网页里的 .nav / .tbtn / #send / .mini }
  TWxButton = class(TCustomControl)
  private
    FCaption: string;
    FAccent: Boolean;
    FDark: Boolean;
    FChecked: Boolean;
    FLeftAlign: Boolean;
    FRadius: Integer;
    FDown: Boolean;
    FHover: Boolean;
    procedure SetCaption(const v: string);
    procedure SetAccent(v: Boolean);
    procedure SetDark(v: Boolean);
    procedure SetChecked(v: Boolean);
    procedure CMMouseEnter(var Msg: TLMessage); message CM_MOUSEENTER;
    procedure CMMouseLeave(var Msg: TLMessage); message CM_MOUSELEAVE;
  protected
    procedure Paint; override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer); override;
    procedure MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Integer); override;
  public
    constructor Create(AOwner: TComponent); override;
    property Caption: string read FCaption write SetCaption;
    property Accent: Boolean read FAccent write SetAccent;
    { 主题色按钮（停止键）：直接用当前主题强调色，不用固定黑、不额外加深 }
    property Dark: Boolean read FDark write SetDark;
    { 对应 .tbtn.on：开着时用橙色描边表示状态 }
    property Checked: Boolean read FChecked write SetChecked;
    property LeftAlign: Boolean read FLeftAlign write FLeftAlign;
    property Radius: Integer read FRadius write FRadius;
  end;

  { 胶囊标签：对应 .chip（模型名、只读、目录） }
  TWxChip = class(TCustomControl)
  private
    FCaption: string;
    FTextColor: TColor;
    FBgColor: TColor;
    FBorderColor: TColor;
    FHover: Boolean;
    FClickable: Boolean;
    procedure SetCaption(const v: string);
    procedure SetTextColor(v: TColor);
    procedure SetBgColor(v: TColor);
    procedure SetBorderColor(v: TColor);
    procedure CMMouseEnter(var Msg: TLMessage); message CM_MOUSEENTER;
    procedure CMMouseLeave(var Msg: TLMessage); message CM_MOUSELEAVE;
  protected
    procedure Paint; override;
  public
    constructor Create(AOwner: TComponent); override;
    property Caption: string read FCaption write SetCaption;
    property TextColor: TColor read FTextColor write SetTextColor;
    property BgColor: TColor read FBgColor write SetBgColor;
    property BorderColor: TColor read FBorderColor write SetBorderColor;
    property Clickable: Boolean read FClickable write FClickable;
  end;

  { 下拉选择器：把原生 TComboBox 换成一块可点的 chip + 弹出菜单 }
  TWxSelect = class(TCustomControl)
  private
    FItems: TStringList;
    FItemIndex: Integer;
    FHover: Boolean;
    FPlaceholder: string;
    FOnPick: TNotifyEvent;
    FCustomText: string;
    { 弹出菜单要活到点击回调之后：LCL 的菜单命令是 TrackPopupMenu 返回后才分发的，
      在 Popup 后立刻 Free 会把菜单项连同 OnClick 一起丢掉（点了没反应）。
      这里留一个句柄，下次弹出/控件销毁时再收。 }
    FMenu: TPopupMenu;
    procedure SetItems(v: TStringList);
    procedure SetItemIndex(v: Integer);
    procedure DoMenuPick(Sender: TObject);
    procedure DoCustom(Sender: TObject);
    procedure CMMouseEnter(var Msg: TLMessage); message CM_MOUSEENTER;
    procedure CMMouseLeave(var Msg: TLMessage); message CM_MOUSELEAVE;
    procedure WMLButtonDown(var Msg: TLMLButtonDown); message LM_LBUTTONDOWN;
    procedure SetPlaceholder(const v: string);
  protected
    procedure Paint; override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
    procedure Reload(const a: array of string; const cur: string);
    property Items: TStringList read FItems write SetItems;
    property ItemIndex: Integer read FItemIndex write SetItemIndex;
    property Placeholder: string read FPlaceholder write SetPlaceholder;
    property OnPick: TNotifyEvent read FOnPick write FOnPick;
    property CustomText: string read FCustomText;
  end;

  { 复选框：系统原生那个在深色底上是一块白方框，换成自绘的方框 + 橙色勾 }
  TWxCheck = class(TCustomControl)
  private
    FCaption: string;
    FChecked: Boolean;
    FHover: Boolean;
    procedure SetCaption(const v: string);
    procedure SetChecked(v: Boolean);
    procedure CMMouseEnter(var Msg: TLMessage); message CM_MOUSEENTER;
    procedure CMMouseLeave(var Msg: TLMessage); message CM_MOUSELEAVE;
  protected
    procedure Paint; override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer); override;
  public
    constructor Create(AOwner: TComponent); override;
    procedure Toggle;
    property Caption: string read FCaption write SetCaption;
    property Checked: Boolean read FChecked write SetChecked;
  end;

  { 风格选择列表：一行一套配色，左边三个色块做预览，右边名字 + 明暗，
    选中行右侧打勾。对应网页版设置里的「风格」面板。 }
  TWxThemePick = class(TCustomControl)
  private
    FHover: Integer;
    FOnPick: TNotifyEvent;
    function IndexAt(Y: Integer): Integer;
    procedure CMMouseEnter(var Msg: TLMessage); message CM_MOUSEENTER;
    procedure CMMouseLeave(var Msg: TLMessage); message CM_MOUSELEAVE;
  protected
    procedure Paint; override;
    procedure MouseMove(Shift: TShiftState; X, Y: Integer); override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer); override;
  public
    constructor Create(AOwner: TComponent); override;
    property OnPick: TNotifyEvent read FOnPick write FOnPick;
  end;

  { 一行静态文字，自绘。看起来「用 TLabel 不就行了」，但 TLabel 每改一次
    Caption 都会走 UpdateSize → AdjustSize → 根窗口 DoAllAutoSize →
    对整个窗口里每一个控件发一遍 Resize（control.inc 里那句 for Delphi
    compatibility，尺寸没变也发），连带把对话区重排、重刷一整屏。
    状态栏那句「已运行 ×分×秒」每两秒变一次，界面就跟着闪一次。
    这个控件改文字只 Invalidate 自己，不参与自动尺寸。 }
  TWxText = class(TCustomControl)
  private
    FCaption: string;
    FAlignment: TAlignment;
    procedure SetCaption(const v: string);
    procedure SetAlignment(v: TAlignment);
  protected
    procedure Paint; override;
    procedure FontChanged(Sender: TObject); override;
  public
    constructor Create(AOwner: TComponent); override;
    property Caption: string read FCaption write SetCaption;
    property Alignment: TAlignment read FAlignment write FAlignment;
  end;

function NewButton(P: TWinControl; const cap: string; x, y, w, h: Integer;
  AOnClick: TNotifyEvent): TWxButton;
function NewLabel(P: TWinControl; const cap: string; x, y: Integer;
  AColor: TColor = clDefault): TLabel;
function NewText(P: TWinControl; const cap: string; x, y, w, h: Integer;
  AColor: TColor): TWxText;
function NewEdit(P: TWinControl; x, y, w: Integer; const val: string): TEdit;
function NewChip(P: TWinControl; const cap: string; x, y, w, h: Integer): TWxChip;

{ 在给定底色上该用哪种墨色：底色亮 → 正文深色，底色暗 → 白。
  像「选中项」这种底色是主题色兑出来的（浅主题是淡紫，深主题是深灰），
  写死白字放到浅主题上就是白字白底，所以得按底色算。 }
function InkOn(bg: TColor): TColor;

implementation

{ 符号墨迹居中用的缓存（见 GlyphCenterShift）：按「字体 + 字号 + 字符」只算一次。
  声明必须紧跟 implementation —— objfpc 模式下实现段的 var 段不能夹在过程之间。 }
var
  InkKey: string = '';
  InkShift: Integer = 0;

{ ---------------------------------------------------------------- 主题表 }

{ #RRGGBB → TColor（$00BBGGRR）。源码里直接写 CSS 那套十六进制，看着对得上设计稿 }
function C(v: LongWord): TColor; inline;
begin
  Result := TColor(((v and $FF) shl 16) or (v and $FF00) or ((v shr 16) and $FF));
end;

var
  GThemes: array[TThemeId] of TWxTheme;
  { 默认外观：Sandstone（米白纸感）。配置里没有 ui_theme、或写的名字认不出来时，
    都落到这一套 —— 三处回落（这里 / ThemeAt 越界 / ThemeFromKey 未知）必须
    一致，否则「没配过」和「配错了」会显示成两种颜色。 }
  GCur: TThemeId = thSandstone;

procedure InitThemes;
begin
  { ---------------- Graphite：原版深色（橙） ---------------- }
  with GThemes[thGraphite] do
  begin
    Key := 'graphite'; Name := 'Graphite'; Desc := '深色'; DescEn := 'Dark'; Dark := True;
    Swatch[0] := C($20242C); Swatch[1] := C($2A2F38); Swatch[2] := C($F07A3C);
    Bg := C($14161A); Side := C($101216); Panel := C($181B21);
    Panel2 := C($22262E); Panel3 := C($20242C);
    Border := C($2A2F38); Border2 := C($343B46);
    Text := C($E6E8EC); Text2 := C($C9D1DE); Dim := C($8B93A1); Muted := C($6B7280);
    Accent := C($F07A3C); Accent2 := C($E06A2C); OnAccent := clWhite;
    User := C($2D4A7A); OnUser := C($EFF3FF);
    Hover := C($1C2027); Sel := C($242A33); SelBar := C($F07A3C);
    Ok := C($7FD18A); Warn := C($D8B04A); Err := C($FF6B6B); ToolName := C($F0A35A);
    CodeBg := C($101216); OutText := C($A9E0B0);
    ROText := C($FFB86B); ROBg := C($2A2118); ROBorder := C($7A5A2A);
  end;

  { ---------------- Sandstone：米白纸感（橙） ---------------- }
  with GThemes[thSandstone] do
  begin
    Key := 'sandstone'; Name := 'Sandstone'; Desc := '浅色'; DescEn := 'Light'; Dark := False;
    Swatch[0] := C($FFFDF8); Swatch[1] := C($F0E7D7); Swatch[2] := C($D9541F);
    Bg := C($F5F0E6); Side := C($EDE5D8); Panel := C($FAF6EE);
    Panel2 := C($FFFDF8); Panel3 := C($F1E9DB);
    Border := C($E3D8C4); Border2 := C($D2C4AC);
    Text := C($2A241C); Text2 := C($4A4236); Dim := C($7A7062); Muted := C($9C9181);
    Accent := C($D9541F); Accent2 := C($B94312); OnAccent := clWhite;
    User := C($FFE1C4); OnUser := C($3A2A18);
    Hover := C($EFE6D5); Sel := C($F8E7D3); SelBar := C($D9541F);
    Ok := C($2E8B50); Warn := C($9A6A05); Err := C($C0322A); ToolName := C($B45A18);
    CodeBg := C($EFE7D9); OutText := C($2C7A48);
    ROText := C($8A5A10); ROBg := C($FCEFD8); ROBorder := C($E0C089);
  end;

  { ---------------- Porcelain：冷白瓷（紫） ---------------- }
  with GThemes[thPorcelain] do
  begin
    Key := 'porcelain'; Name := 'Porcelain'; Desc := '浅色'; DescEn := 'Light'; Dark := False;
    Swatch[0] := C($FFFFFF); Swatch[1] := C($EDEDF6); Swatch[2] := C($6553D8);
    Bg := C($F6F6FA); Side := C($EDEDF4); Panel := C($FFFFFF);
    Panel2 := C($FFFFFF); Panel3 := C($F2F2F9);
    Border := C($E5E5EE); Border2 := C($D5D5E3);
    Text := C($22222B); Text2 := C($44444F); Dim := C($6F6F7E); Muted := C($91919F);
    Accent := C($6553D8); Accent2 := C($5340C4); OnAccent := clWhite;
    User := C($E7E3FF); OnUser := C($2A2350);
    Hover := C($ECECF7); Sel := C($EAE6FE); SelBar := C($6553D8);
    Ok := C($1F8A55); Warn := C($8F6605); Err := C($C0373B); ToolName := C($5B4ACF);
    CodeBg := C($F3F3FB); OutText := C($1E7A50);
    ROText := C($6A50C8); ROBg := C($EFEBFF); ROBorder := C($CFC6F6);
  end;

  { ---------------- Midnight：深蓝夜（紫） ---------------- }
  with GThemes[thMidnight] do
  begin
    Key := 'midnight'; Name := 'Midnight'; Desc := '深色'; DescEn := 'Dark'; Dark := True;
    Swatch[0] := C($15181F); Swatch[1] := C($0A0C11); Swatch[2] := C($7C6CF0);
    Bg := C($0F1117); Side := C($0A0C11); Panel := C($15181F);
    Panel2 := C($1C2029); Panel3 := C($191D25);
    Border := C($232833); Border2 := C($2F3644);
    Text := C($E5E9F0); Text2 := C($C2CAD7); Dim := C($8590A3); Muted := C($666F7E);
    Accent := C($7C6CF0); Accent2 := C($6A57E0); OnAccent := clWhite;
    User := C($2A2450); OnUser := C($E8E4FF);
    Hover := C($171B24); Sel := C($1F2632); SelBar := C($7C6CF0);
    Ok := C($79D18A); Warn := C($D9B04A); Err := C($FF6B6B); ToolName := C($A793F7);
    CodeBg := C($0A0C11); OutText := C($A9E0B0);
    ROText := C($B7A5FF); ROBg := C($201C33); ROBorder := C($4B3F7C);
  end;
end;

function ThemeAt(i: Integer): TWxTheme;
begin
  if (i < 0) or (i >= cThemeCount) then
    Result := GThemes[thSandstone]
  else
    Result := GThemes[TThemeId(i)];
end;

function ThemeIndexOf(const key: string): Integer;
var
  i: Integer;
  k: string;
begin
  k := LowerCase(Trim(key));
  for i := 0 to cThemeCount - 1 do
    if GThemes[TThemeId(i)].Key = k then
      Exit(i);
  Result := -1;
end;

function CurrentTheme: TWxTheme;
begin
  Result := GThemes[GCur];
end;

function CurrentThemeId: TThemeId;
begin
  Result := GCur;
end;

procedure ApplyTheme(id: TThemeId);
begin
  GCur := id;

  with GThemes[id] do
  begin
    clBg := Bg; clSide := Side; clPanel := Panel; clPanel2 := Panel2; clPanel3 := Panel3;
    clBorder := Border; clBorder2 := Border2;
    clText := Text; clText2 := Text2; clDim := Dim; clMuted := Muted;
    clAccent := Accent; clAccent2 := Accent2; clOnAccent := OnAccent;
    clUser := User; clOnUser := OnUser;
    clHover := Hover; clSel := Sel; clSelBar := SelBar;
    clOk := Ok; clWarn := Warn; clErr := Err; clToolName := ToolName;
    clCodeBg := CodeBg; clOutText := OutText;
    clROText := ROText; clROBg := ROBg; clROBorder := ROBorder;
  end;

  // wxdraw 里画 markdown 片段用的几个色（那个单元在最底层，不能反过来 uses 本单元）
  WxClrDim := clDim;
  WxClrAccent := clAccent;
  WxClrWarn := clWarn;
  WxClrErr := clErr;
end;

{ 把旧色板里的某个值翻译成当前色板的对应值；不在表里的（系统色、手填的色）原样返回 }
function MapColor(v: TColor; const old: TWxTheme): TColor;
begin
  Result := v;
  if      v = old.Bg then Result := clBg
  else if v = old.Side then Result := clSide
  else if v = old.Panel then Result := clPanel
  else if v = old.Panel2 then Result := clPanel2
  else if v = old.Panel3 then Result := clPanel3
  else if v = old.Border then Result := clBorder
  else if v = old.Border2 then Result := clBorder2
  else if v = old.Text then Result := clText
  else if v = old.Text2 then Result := clText2
  else if v = old.Dim then Result := clDim
  else if v = old.Muted then Result := clMuted
  else if v = old.Accent then Result := clAccent
  else if v = old.Accent2 then Result := clAccent2
  else if v = old.User then Result := clUser
  else if v = old.Hover then Result := clHover
  else if v = old.Sel then Result := clSel
  else if v = old.SelBar then Result := clSelBar
  else if v = old.Ok then Result := clOk
  else if v = old.Warn then Result := clWarn
  else if v = old.Err then Result := clErr
  else if v = old.ToolName then Result := clToolName
  else if v = old.CodeBg then Result := clCodeBg
  else if v = old.OutText then Result := clOutText
  else if v = old.ROText then Result := clROText
  else if v = old.ROBg then Result := clROBg
  else if v = old.ROBorder then Result := clROBorder;
end;

procedure RestyleTree(P: TWinControl; const from: TWxTheme);
var
  i: Integer;
  c: TControl;
begin
  // 容器自己也换：窗体的底色不在 ControlCount 里
  P.Color := MapColor(P.Color, from);
  for i := 0 to P.ControlCount - 1 do
  begin
    c := P.Controls[i];
    // 不区分 ParentColor：整棵树一起换肤，继承来的底色同样要换成新主题的对应色
    c.Color := MapColor(c.Color, from);
    c.Font.Color := MapColor(c.Font.Color, from);
    { 这个控件的底色是父面板的底色，换肤后仍要跟着父面板，别留一个旧主题的色块 }
    if c is TWxText then
      TWxText(c).ParentColor := True;
    if c is TWxChip then
      with TWxChip(c) do
      begin
        TextColor := MapColor(TextColor, from);
        BgColor := MapColor(BgColor, from);
        BorderColor := MapColor(BorderColor, from);
      end;
    if c is TWinControl then
      RestyleTree(TWinControl(c), from);
    c.Invalidate;
  end;
end;

function ThemeFromKey(const key: string): TThemeId;
var
  i: Integer;
begin
  i := ThemeIndexOf(key);
  if i < 0 then
    Result := thSandstone
  else
    Result := TThemeId(i);
end;

{ 用 BT.601 的感知亮度二选一：>=150 当亮底。阈值贴着两档主题的实际取值调过——
  Porcelain 的选中底 #EAE6FE 亮度 232，Graphite 的 #242A33 亮度 42，中间很空。 }
function InkOn(bg: TColor): TColor;
var
  r, g, b: Integer;
begin
  r := bg and $FF;
  g := (bg shr 8) and $FF;
  b := (bg shr 16) and $FF;
  if (r * 299 + g * 587 + b * 114) div 1000 >= 150 then
    Result := clText
  else
    Result := clWhite;
end;

function IfThenStr(c: Boolean; const a, b: string): string;
begin
  if c then
    Result := a
  else
    Result := b;
end;

function ScaledPt(pt: Integer): Integer;
begin
  Result := MulDiv(pt, uiFontBase, cDefaultUiSize);
  if Result < 6 then
    Result := 6;
end;

procedure SetUiFont(F: TFont; ASize: Integer; ABold: Boolean);
begin
  F.Name := uiFontName;
  F.Size := ScaledPt(ASize);
  if ABold then
    F.Style := [fsBold]
  else
    F.Style := [];
  F.Charset := GB2312_CHARSET;
end;

procedure SetMonoFont(F: TFont; ASize: Integer; ABold: Boolean);
begin
  F.Name := monoFontName;
  F.Size := ScaledPt(ASize);
  if ABold then
    F.Style := [fsBold]
  else
    F.Style := [];
  F.Charset := GB2312_CHARSET;
end;

{ ------------------------------------------------ 字体设置（风格页「字体」） }

{ 单个 TFont 换名 + 按比例换号。只认旧名的那些控件才换名：
  自绘控件里 Code 段用的是等宽字体，整片换成界面字体会让它不再等宽。 }
procedure SwapFont(f: TFont; const oldUI, oldMono: string; oldBase: Integer);
var
  nm: string;
begin
  if f = nil then
    Exit;
  nm := f.Name;
  if (nm = '') or SameText(nm, oldUI) then
  begin
    if not SameText(nm, uiFontName) then
      f.Name := uiFontName;
  end
  else if SameText(nm, oldMono) then
  begin
    if not SameText(nm, monoFontName) then
      f.Name := monoFontName;
  end;
  // 字号按「旧基准 → 新基准」等比缩放。基准没变就不动，
  // 免得反复保存时一点点漂移。
  if (oldBase > 0) and (oldBase <> uiFontBase) and (f.Size > 0) then
    f.Size := MulDiv(f.Size, uiFontBase, oldBase);
end;

procedure RestyleFonts(P: TWinControl; const oldUI, oldMono: string; oldBase: Integer);
var
  i: Integer;
  c: TControl;

  { 只动「自己管自己字体」的控件。ParentFont=True 的控件会在父容器换字时
    由 LCL 自动跟着换（CM_PARENTFONTCHANGED），这里再缩一次就会缩两遍 ——
    实测把 12pt 缩成了 2pt。 }
  procedure Once(f: TFont; parentFont: Boolean);
  begin
    if not parentFont then
      SwapFont(f, oldUI, oldMono, oldBase);
  end;

begin
  Once(P.Font, P.IsParentFont);
  for i := 0 to P.ControlCount - 1 do
  begin
    c := P.Controls[i];
    if c is TWinControl then
      RestyleFonts(TWinControl(c), oldUI, oldMono, oldBase)
    else
      Once(c.Font, c.IsParentFont);
  end;
end;

procedure ListInstalledFonts(sl: TStrings);
begin
  sl.Clear;
  if Screen <> nil then
    sl.Assign(Screen.Fonts);
end;

procedure ApplyFontSettings(const famUI, famMono: string; basePt, chatPt: Integer);
var
  oldUI, oldMono: string;
  oldBase, i: Integer;
  u, m: string;
begin
  oldUI := uiFontName;
  oldMono := monoFontName;
  oldBase := uiFontBase;

  u := Trim(famUI);
  if u = '' then
    u := cDefaultUiFont;
  m := Trim(famMono);
  if m = '' then
    m := cDefaultMonoFont;
  uiFontName := u;
  monoFontName := m;
  if basePt >= cMinUiPt then
    uiFontBase := Min(basePt, cMaxUiPt);
  if chatPt >= cMinChatPt then
    chatFontBase := Min(chatPt, cMaxChatPt);

  // 对话区排版用的那套字体（常规 / 粗体 / 等宽 / 标题 / 引用）
  InitWxFonts(uiFontName, monoFontName, ScaledPt(chatFontBase), 0);

  // 已经建出来的窗口就地换字；之后的控件建出来时 SetUiFont 自带新值
  if Screen <> nil then
    for i := 0 to Screen.FormCount - 1 do
      RestyleFonts(Screen.Forms[i], oldUI, oldMono, oldBase);
end;

procedure StyleForm(F: TCustomForm);
begin
  F.Color := clBg;
  SetUiFont(F.Font, 9);
  F.Font.Color := clText;
end;

procedure StyleLabel(l: TLabel; AColor: TColor);
begin
  l.Font.Color := AColor;
  l.Transparent := True;
end;

procedure StyleMemo(m: TMemo; AReadOnly: Boolean);
begin
  m.Color := clBg;
  m.Font.Color := clText;
  m.BorderStyle := bsNone;
  m.ReadOnly := AReadOnly;
  SetUiFont(m.Font, 10);
end;

procedure StyleInput(m: TMemo);
begin
  m.Color := clPanel2;
  m.Font.Color := clText;
  m.BorderStyle := bsSingle;
  SetUiFont(m.Font, 10);
end;

procedure StyleEdit(e: TEdit);
begin
  e.Color := clPanel2;
  e.Font.Color := clText;
  e.BorderStyle := bsSingle;
  SetUiFont(e.Font, 9);
end;

procedure StyleButton(b: TButton);
begin
  b.Font.Color := clText;
  SetUiFont(b.Font, 9);
end;

procedure StyleCheck(c: TCheckBox);
begin
  c.Font.Color := clText2;
  SetUiFont(c.Font, 9);
end;

procedure StyleCombo(c: TComboBox);
begin
  c.Font.Color := clText;
  c.Color := clPanel2;
  SetUiFont(c.Font, 9);
end;

procedure StyleList(l: TListBox);
begin
  l.Color := clPanel2;
  l.Font.Color := clText;
  // bsSingle 会用一个系统色的亮边框把列表框起来，深色底上很扎眼
  l.BorderStyle := bsNone;
  SetUiFont(l.Font, 10);
end;

procedure StyleScrollBox(sb: TScrollBox);
begin
  sb.Color := clBg;
  sb.BorderStyle := bsNone;
  sb.HorzScrollBar.Visible := False;
end;

procedure SetAmountCombo(c: TComboBox; n, def, stdCount: Integer);
var
  s: string;
  i: Integer;
begin
  if c = nil then
    Exit;
  // 上次临时插进来的项先清掉，免得读几次接口就攒出一串历史值
  while c.Items.Count > stdCount do
    c.Items.Delete(c.Items.Count - 1);
  if n <= 0 then
    n := def;
  if n <= 0 then
  begin
    c.ItemIndex := -1;
    Exit;
  end;
  s := TokenAmountText(n);
  i := c.Items.IndexOf(s);
  if i < 0 then
  begin
    c.Items.Add(s);
    i := c.Items.Count - 1;
  end;
  c.ItemIndex := i;
end;

procedure SetOptCombo(c: TComboBox; const want, fallback: string; stdCount: Integer);
var
  s: string;
  i: Integer;
begin
  if c = nil then
    Exit;
  // 上一次临时补的项（老配置的 27 步、接口报的 128K）先清掉
  while c.Items.Count > stdCount do
    c.Items.Delete(c.Items.Count - 1);
  s := TrimU(want);
  if s = '' then
    s := fallback;
  i := c.Items.IndexOf(s);
  if i < 0 then
  begin
    c.Items.Add(s);
    i := c.Items.Count - 1;
  end;
  c.ItemIndex := i;
end;

procedure SetFontSizeCombo(c: TComboBox; pt, minPt, maxPt: Integer);
var
  i: Integer;
begin
  if c = nil then
    Exit;
  while c.Items.Count > (maxPt - minPt + 1) do
    c.Items.Delete(c.Items.Count - 1);
  i := pt - minPt;
  if (i < 0) or (i >= c.Items.Count) then
  begin
    c.Items.Add(IntToStr(pt));
    i := c.Items.Count - 1;
  end;
  c.ItemIndex := i;
end;

{ ---------------------------------------------------------------- 暗色原生 }

type
  TSetPreferredAppMode = function(mode: Integer): Integer; stdcall;
  TFlushMenuThemes = procedure; stdcall;
  TAllowDarkModeForWindow = function(h: HWND; allow: BOOL): BOOL; stdcall;

function SetWindowTheme(h: HWND; sub1, sub2: PWideChar): Integer; stdcall;
  external 'uxtheme';

var
  GSetPreferredAppMode: TSetPreferredAppMode = nil;
  GFlushMenuThemes: TFlushMenuThemes = nil;
  GAllowDark: TAllowDarkModeForWindow = nil;

procedure EnableDarkMode;
var
  lib: THandle;
begin
  if Assigned(GSetPreferredAppMode) then
    Exit;
  lib := LoadLibrary('uxtheme.dll');
  if lib = 0 then
    Exit;
  // 133 = AllowDarkModeForWindow, 135 = SetPreferredAppMode, 136 = FlushMenuThemes
  GAllowDark := TAllowDarkModeForWindow(GetProcAddress(lib, PChar(PtrUInt(133))));
  GSetPreferredAppMode := TSetPreferredAppMode(GetProcAddress(lib, PChar(PtrUInt(135))));
  GFlushMenuThemes := TFlushMenuThemes(GetProcAddress(lib, PChar(PtrUInt(136))));
  if Assigned(GSetPreferredAppMode) then
  begin
    GSetPreferredAppMode(2);          // 2 = ForceDark
    if Assigned(GFlushMenuThemes) then
      GFlushMenuThemes();
  end;
end;

procedure DarkenWindow(h: HWND);
begin
  if h = 0 then
    Exit;
  if Assigned(GAllowDark) then
    GAllowDark(h, True);
  SetWindowTheme(h, 'DarkMode_Explorer', nil);
end;

{ ---------------------------------------------------------------- TWxButton }

constructor TWxButton.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FRadius := 7;
  FAccent := False;
  FDark := False;
  FChecked := False;
  FLeftAlign := False;
  FDown := False;
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := True;
  Cursor := crHandPoint;
  SetUiFont(Font, 9);
  Width := 90;
  Height := 26;
end;

procedure TWxButton.SetCaption(const v: string);
begin
  if FCaption = v then
    Exit;
  FCaption := v;
  Invalidate;
end;

procedure TWxButton.SetAccent(v: Boolean);
begin
  FAccent := v;
  Invalidate;
end;

procedure TWxButton.SetDark(v: Boolean);
begin
  if FDark = v then
    Exit;
  FDark := v;
  Invalidate;
end;

procedure TWxButton.SetChecked(v: Boolean);
begin
  FChecked := v;
  Invalidate;
end;

procedure TWxButton.CMMouseEnter(var Msg: TLMessage);
begin
  FHover := True;
  Invalidate;
end;

procedure TWxButton.CMMouseLeave(var Msg: TLMessage);
begin
  FHover := False;
  FDown := False;
  Invalidate;
end;

{ 单个符号（「+」）在按钮里怎么才算「居中」：
  TextHeight 量的是整行（ascent+descent），而 '+' 的墨迹挂在数学轴上、并不在行框正中，
  按行框居中肉眼看就是偏上，字号越大越明显。这里把符号真画一遍、量出墨迹包围盒，
  算出「墨迹中心比行框中心高多少」，Paint 时补回来。结果走单元级缓存（InkKey），
  每个字号只算一次。 }
function GlyphCenterShift(F: TFont; const s: string): Integer;
const
  Box = 96;
var
  bmp: Graphics.TBitmap;   // 限定单元名：本单元作用域里 TBitmap 被别的标识符遮住了
  x, y, x0, y0, x1, y1, h: Integer;
  p: PRGBQuad;
  k: string;
begin
  k := F.Name + '|' + IntToStr(F.Height) + '|' + s;
  if k = InkKey then
  begin
    Result := InkShift;
    Exit;
  end;
  Result := 0;
  bmp := Graphics.TBitmap.Create;
  try
    bmp.PixelFormat := pf32bit;
    bmp.SetSize(Box, Box);
    bmp.Canvas.Brush.Style := bsSolid;
    bmp.Canvas.Brush.Color := clWhite;
    bmp.Canvas.FillRect(0, 0, Box, Box);
    bmp.Canvas.Font := F;
    bmp.Canvas.Font.Color := clBlack;
    bmp.Canvas.Brush.Style := bsClear;
    bmp.Canvas.TextOut(8, 8, s);
    h := bmp.Canvas.TextHeight('国Ag');
    x0 := Box; y0 := Box; x1 := -1; y1 := -1;
    for y := 0 to Box - 1 do
    begin
      p := PRGBQuad(bmp.RawImage.GetLineStart(y));
      for x := 0 to Box - 1 do
        if (p[x].rgbRed < 200) or (p[x].rgbGreen < 200) or (p[x].rgbBlue < 200) then
        begin
          if x < x0 then x0 := x;
          if x > x1 then x1 := x;
          if y < y0 then y0 := y;
          if y > y1 then y1 := y;
        end;
    end;
    if x1 >= x0 then
      { 行顶在 TextOut 的 y=8 处：行框中心 = 8 + h/2，墨迹中心 = (y0+y1)/2 }
      Result := (8 + h div 2) - (y0 + y1) div 2;
  finally
    bmp.Free;
  end;
  InkKey := k;
  InkShift := Result;
end;

procedure TWxButton.MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer);
begin
  inherited MouseDown(Button, Shift, X, Y);
  FDown := True;
  Invalidate;
end;

procedure TWxButton.MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Integer);
begin
  FDown := False;
  Invalidate;
  inherited MouseUp(Button, Shift, X, Y);
end;

procedure TWxButton.Paint;
var
  r: TRect;
  bg, fg, bd: TColor;
  h, x, y: Integer;
  hot: Boolean;
begin
  r := ClientRect;
  hot := Enabled and FHover;
  bd := clNone;

  if not Enabled then
  begin
    { 禁用态一律灰掉，不保留橙色 / 深色底，跟可用状态明显区分 }
    bg := MixColor(clPanel2, clBg, 55);
    fg := clMuted;
    bd := clBorder2;
  end
  else if FDark then
  begin
    { 停止键直接用当前主题的强调色，不做加深；跟发送键用同一套主题色 }
    if FDown then bg := clAccent2
    else if hot then bg := clAccent2
    else bg := clAccent;
    fg := clOnAccent;
  end
  else if FAccent then
  begin
    if FDown then bg := MixColor(clAccent2, clBg, 18)
    else if hot then bg := clAccent2
    else bg := clAccent;
    fg := clWhite;
  end
  else if FChecked then
  begin
    bg := clROBg;
    bd := clROBorder;
    fg := clROText;
  end
  else
  begin
    if FDown then bg := MixColor(clPanel2, clBg, 45)
    else if hot then bg := MixColor(clPanel2, clWhite, 8)
    else bg := clPanel2;
    fg := clText2;
    bd := clBorder2;
  end;

  FillRound(Canvas, r, FRadius, bg);
  if bd <> clNone then
    StrokeRound(Canvas, r, FRadius, bd);

  Canvas.Font := Font;
  Canvas.Font.Color := fg;
  Canvas.Brush.Style := bsClear;
  h := Canvas.TextHeight('国Ag');
  y := r.Top + (r.Bottom - r.Top - h) div 2;
  { 纯符号按钮（「+」）：按墨迹中心对齐按钮中心，不按行框 ——
    理由见 GlyphCenterShift 的注释（行框居中会让加号看着偏上）。 }
  if FCaption = '+' then
    y := y + GlyphCenterShift(Font, FCaption);
  if FLeftAlign then
    x := r.Left + 12
  else
    x := r.Left + (r.Right - r.Left - Canvas.TextWidth(FCaption)) div 2;
  Canvas.TextOut(x, y, FCaption);
end;

{ ---------------------------------------------------------------- TWxChip }

{ ---------------------------------------------------------------- TWxText }

constructor TWxText.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FAlignment := taLeftJustify;
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := False;       // 只画一行字，再套一层离屏位图纯属浪费
  { 底色跟着父面板走：顶栏是 clPanel、状态条是 clBg，写死一个会在另一处露一块 }
  ParentColor := True;
  SetUiFont(Font, 8);
  Height := 16;
  Width := 200;
end;

procedure TWxText.SetCaption(const v: string);
begin
  { 文案没变就别动：状态栏每秒刷新一次，多数时候文字是一样的 }
  if FCaption = v then
    Exit;
  FCaption := v;
  Invalidate;
end;

procedure TWxText.SetAlignment(v: TAlignment);
begin
  if FAlignment = v then
    Exit;
  FAlignment := v;
  Invalidate;
end;

procedure TWxText.FontChanged(Sender: TObject);
begin
  inherited FontChanged(Sender);
  Invalidate;
end;

procedure TWxText.Paint;
var
  s: string;
  x, y, tw: Integer;
  r: TRect;
begin
  r := ClientRect;
  Canvas.Brush.Style := bsSolid;
  if ParentColor and (Parent <> nil) then
    Canvas.Brush.Color := Parent.Color
  else
    Canvas.Brush.Color := Color;
  Canvas.FillRect(r);
  s := FCaption;
  if s = '' then
    Exit;
  Canvas.Font.Assign(Font);
  Canvas.Brush.Style := bsClear;
  tw := Canvas.TextWidth(s);
  if tw > r.Right - r.Left then
  begin
    s := Ellipsize(Canvas, s, r.Right - r.Left);
    tw := Canvas.TextWidth(s);
  end;
  case FAlignment of
    taCenter:       x := r.Left + (r.Right - r.Left - tw) div 2;
    taRightJustify: x := r.Right - tw;
  else
    x := r.Left;
  end;
  if x < r.Left then
    x := r.Left;
  y := r.Top + (r.Bottom - r.Top - Canvas.TextHeight('国Ag')) div 2;
  if y < r.Top then
    y := r.Top;
  Canvas.TextOut(x, y, s);
end;

constructor TWxChip.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FTextColor := clText2;
  FBgColor := clPanel2;
  FBorderColor := clBorder2;
  FClickable := False;
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := True;
  SetUiFont(Font, 8);
  SetMonoFont(Font, 8);
  Height := 24;
  Width := 80;
end;

procedure TWxChip.SetCaption(const v: string);
begin
  FCaption := v;
  Invalidate;
end;

procedure TWxChip.SetTextColor(v: TColor);
begin
  FTextColor := v;
  Invalidate;
end;

procedure TWxChip.SetBgColor(v: TColor);
begin
  FBgColor := v;
  Invalidate;
end;

procedure TWxChip.SetBorderColor(v: TColor);
begin
  FBorderColor := v;
  Invalidate;
end;

procedure TWxChip.CMMouseEnter(var Msg: TLMessage);
begin
  FHover := True;
  if FClickable then
    Invalidate;
end;

procedure TWxChip.CMMouseLeave(var Msg: TLMessage);
begin
  FHover := False;
  if FClickable then
    Invalidate;
end;

procedure TWxChip.Paint;
var
  r: TRect;
  bd: TColor;
begin
  r := ClientRect;
  bd := FBorderColor;
  if FClickable and FHover then
    bd := clAccent;
  FillRound(Canvas, r, (r.Bottom - r.Top) div 2, FBgColor);
  StrokeRound(Canvas, r, (r.Bottom - r.Top) div 2, bd);
  Canvas.Font := Font;
  Canvas.Font.Color := FTextColor;
  Canvas.Brush.Style := bsClear;
  Canvas.TextOut(r.Left + 10,
    r.Top + (r.Bottom - r.Top - Canvas.TextHeight('国Ag')) div 2,
    Ellipsize(Canvas, FCaption, r.Right - r.Left - 18));
end;

{ ---------------------------------------------------------------- TWxCheck }

constructor TWxCheck.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := True;
  SetUiFont(Font, 9);
  Height := 20;
  Width := 160;
  Cursor := crHandPoint;
end;

procedure TWxCheck.SetCaption(const v: string);
begin
  FCaption := v;
  Invalidate;
end;

procedure TWxCheck.SetChecked(v: Boolean);
begin
  if FChecked = v then
    Exit;
  FChecked := v;
  Invalidate;
end;

procedure TWxCheck.CMMouseEnter(var Msg: TLMessage);
begin
  FHover := True;
  Invalidate;
end;

procedure TWxCheck.CMMouseLeave(var Msg: TLMessage);
begin
  FHover := False;
  Invalidate;
end;

procedure TWxCheck.Toggle;
begin
  FChecked := not FChecked;
  Invalidate;
  if Assigned(OnClick) then
    OnClick(Self);
end;

procedure TWxCheck.MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer);
begin
  inherited MouseDown(Button, Shift, X, Y);
  if (Button = mbLeft) and Enabled then
    Toggle;
end;

procedure TWxCheck.Paint;
var
  bx, by, bs: Integer;
  r: TRect;
  tc: TColor;
begin
  FillBox(Canvas, ClientRect, Parent.Color);
  bs := 14;
  bx := 1;
  by := (ClientHeight - bs) div 2;

  // 注意：本单元的 uses 顺序让 LCLType 的 Rect 记录类型盖住了 Types.Rect 函数，
  // 直接写 Rect(a,b,c,d) 会被当成类型转换报错，所以逐字段赋值。
  r.Left := bx;
  r.Top := by;
  r.Right := bx + bs;
  r.Bottom := by + bs;
  if FChecked then
  begin
    if Enabled then
      FillRound(Canvas, r, 3, clAccent)
    else
      FillRound(Canvas, r, 3, clPanel3);
    // 勾：两段折线，用细笔描
    Canvas.Pen.Style := psSolid;
    Canvas.Pen.Width := 2;
    Canvas.Pen.Color := clWhite;
    Canvas.MoveTo(bx + 3, by + 7);
    Canvas.LineTo(bx + 6, by + 10);
    Canvas.LineTo(bx + 11, by + 4);
  end
  else
  begin
    FillRound(Canvas, r, 3, clPanel2);
    if FHover and Enabled then
      StrokeRound(Canvas, r, 3, clAccent2)
    else
      StrokeRound(Canvas, r, 3, clBorder2);
  end;

  if not Enabled then
    tc := clMuted
  else if FChecked then
    tc := clText
  else
    tc := clText2;
  SetUiFont(Canvas.Font, 9);
  Canvas.Font.Color := tc;
  Canvas.Brush.Style := bsClear;
  Canvas.TextOut(bx + bs + 7, (ClientHeight - Canvas.TextHeight('国Ag')) div 2, FCaption);
end;

{ ---------------------------------------------------------------- TWxSelect }

constructor TWxSelect.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FItems := TStringList.Create;
  FItemIndex := -1;
  FPlaceholder := Tr('（未设置）', '(not set)');
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := True;
  Cursor := crHandPoint;
  SetUiFont(Font, 8);
  Height := 24;
  Width := 180;
end;

destructor TWxSelect.Destroy;
begin
  FMenu.Free;
  FItems.Free;
  inherited Destroy;
end;

procedure TWxSelect.SetItems(v: TStringList);
begin
  FItems.Assign(v);
  Invalidate;
end;

procedure TWxSelect.SetItemIndex(v: Integer);
begin
  FItemIndex := v;
  Invalidate;
end;

procedure TWxSelect.SetPlaceholder(const v: string);
begin
  FPlaceholder := v;
  Invalidate;
end;

procedure TWxSelect.Reload(const a: array of string; const cur: string);
var
  i: Integer;
begin
  FItems.Clear;
  for i := Low(a) to High(a) do
    FItems.Add(a[i]);
  FItemIndex := FItems.IndexOf(cur);
  FCustomText := '';
  if (FItemIndex < 0) and (cur <> '') then
    FCustomText := cur;
  Invalidate;
end;

procedure TWxSelect.CMMouseEnter(var Msg: TLMessage);
begin
  FHover := True;
  Invalidate;
end;

procedure TWxSelect.CMMouseLeave(var Msg: TLMessage);
begin
  FHover := False;
  Invalidate;
end;

procedure TWxSelect.DoMenuPick(Sender: TObject);
begin
  FItemIndex := TMenuItem(Sender).Tag;
  FCustomText := '';
  Invalidate;
  if Assigned(FOnPick) then
    FOnPick(Self);
end;

procedure TWxSelect.DoCustom(Sender: TObject);
var
  s: string;
begin
  s := FCustomText;
  if not InputQuery(Tr('工作目的', 'Purpose'),
    Tr('这个对话要干什么？会写进系统提示。', 'What is this conversation for? It goes into the system prompt.'), s) then
    Exit;
  FCustomText := Trim(s);
  FItemIndex := -1;
  Invalidate;
  if Assigned(FOnPick) then
    FOnPick(Self);
end;

procedure TWxSelect.WMLButtonDown(var Msg: TLMLButtonDown);
var
  mi: TMenuItem;
  i: Integer;
begin
  { 上一次的菜单要等到这次点击之后才收：它的命令可能还在队列里 }
  FreeAndNil(FMenu);
  FMenu := TPopupMenu.Create(Self);
  for i := 0 to FItems.Count - 1 do
  begin
    mi := TMenuItem.Create(FMenu);
    mi.Caption := FItems[i];
    mi.Tag := i;
    mi.OnClick := @DoMenuPick;
    FMenu.Items.Add(mi);
  end;
  if FItems.Count > 0 then
    FMenu.Items.AddSeparator;
  mi := TMenuItem.Create(FMenu);
  mi.Caption := Tr('自定义…', 'Custom…');
  mi.OnClick := @DoCustom;
  FMenu.Items.Add(mi);
  FMenu.Popup(Mouse.CursorPos.X, Mouse.CursorPos.Y);
end;

procedure TWxSelect.Paint;
var
  r: TRect;
  txt: string;
  bd: TColor;
begin
  r := ClientRect;
  bd := clBorder2;
  if FHover then
    bd := clAccent;
  FillRound(Canvas, r, 6, clPanel2);
  StrokeRound(Canvas, r, 6, bd);

  Canvas.Font := Font;
  if FItemIndex >= 0 then
    txt := FItems[FItemIndex]
  else if FCustomText <> '' then
    txt := FCustomText
  else
    txt := FPlaceholder;
  if (FItemIndex >= 0) or (FCustomText <> '') then
    Canvas.Font.Color := clText2
  else
    Canvas.Font.Color := clMuted;
  Canvas.Brush.Style := bsClear;
  Canvas.TextOut(r.Left + 9,
    r.Top + (r.Bottom - r.Top - Canvas.TextHeight('国Ag')) div 2,
    Ellipsize(Canvas, txt, r.Right - r.Left - 30));

  Canvas.Font.Color := clMuted;
  Canvas.TextOut(r.Right - 15, r.Top + (r.Bottom - r.Top - Canvas.TextHeight('▾')) div 2, '▾');
end;

{ ---------------------------------------------------------------- TWxThemePick }

const
  cPickRowH = 64;

constructor TWxThemePick.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FHover := -1;
  ControlStyle := ControlStyle + [csOpaque];
  DoubleBuffered := True;
  Cursor := crHandPoint;
  SetUiFont(Font, 9);
  Width := 420;
  Height := cThemeCount * cPickRowH;
end;

function TWxThemePick.IndexAt(Y: Integer): Integer;
begin
  Result := Y div cPickRowH;
  if (Result < 0) or (Result >= cThemeCount) then
    Result := -1;
end;

procedure TWxThemePick.CMMouseEnter(var Msg: TLMessage);
begin
  FHover := IndexAt(ScreenToClient(Mouse.CursorPos).Y);
  Invalidate;
end;

procedure TWxThemePick.CMMouseLeave(var Msg: TLMessage);
begin
  FHover := -1;
  Invalidate;
end;

procedure TWxThemePick.MouseMove(Shift: TShiftState; X, Y: Integer);
var
  i: Integer;
begin
  i := IndexAt(Y);
  if i <> FHover then
  begin
    FHover := i;
    Invalidate;
  end;
end;

procedure TWxThemePick.MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Integer);
var
  i: Integer;
begin
  inherited MouseDown(Button, Shift, X, Y);
  if Button <> mbLeft then
    Exit;
  i := IndexAt(Y);
  if i < 0 then
    Exit;
  ApplyTheme(TThemeId(i));
  Invalidate;
  if Assigned(FOnPick) then
    FOnPick(Self);
end;

procedure TWxThemePick.Paint;
var
  i, y, x, hh: Integer;
  r, q: TRect;
  t: TWxTheme;
begin
  FillBox(Canvas, ClientRect, clBg);

  for i := 0 to cThemeCount - 1 do
  begin
    y := i * cPickRowH + 4;
    r.Left := 4;
    r.Top := y;
    r.Right := ClientWidth - 4;
    r.Bottom := y + cPickRowH - 8;

    if i = Ord(CurrentThemeId) then
    begin
      FillRound(Canvas, r, 8, clSel);
      StrokeRound(Canvas, r, 8, clBorder2);
    end
    else if i = FHover then
      FillRound(Canvas, r, 8, clHover);

    t := ThemeAt(i);

    // 三个色块：两块主底 + 一根强调色胶囊（和设计稿一致）
    hh := (r.Bottom - r.Top - 24) div 2;
    q.Left := r.Left + 14; q.Top := r.Top + hh;
    q.Right := q.Left + 24; q.Bottom := q.Top + 24;
    FillRound(Canvas, q, 5, t.Swatch[0]);
    StrokeRound(Canvas, q, 5, clBorder2);

    q.Offset(26, 0);
    FillRound(Canvas, q, 5, t.Swatch[1]);
    StrokeRound(Canvas, q, 5, clBorder2);

    q.Offset(28, -1);
    q.Bottom := q.Top + 26;
    q.Right := q.Left + 14;
    FillRound(Canvas, q, 7, t.Swatch[2]);

    x := r.Left + 96;
    SetUiFont(Canvas.Font, 10, True);
    Canvas.Font.Color := clText;
    Canvas.Brush.Style := bsClear;
    Canvas.TextOut(x, r.Top + 10, t.Name);

    SetUiFont(Canvas.Font, 8);
    Canvas.Font.Color := clDim;
    Canvas.TextOut(x, r.Top + 32, Tr(t.Desc, t.DescEn));

    if i = Ord(CurrentThemeId) then
    begin
      // 勾：两段折线，细笔描（抄 TWxCheck 的画法）
      Canvas.Pen.Style := psSolid;
      Canvas.Pen.Width := 2;
      Canvas.Pen.Color := clAccent;
      Canvas.MoveTo(r.Right - 30, r.Top + hh + 12);
      Canvas.LineTo(r.Right - 26, r.Top + hh + 16);
      Canvas.LineTo(r.Right - 18, r.Top + hh + 7);
    end;
  end;
end;

{ ---------------------------------------------------------------- 便捷构造 }

function NewButton(P: TWinControl; const cap: string; x, y, w, h: Integer;
  AOnClick: TNotifyEvent): TWxButton;
begin
  Result := TWxButton.Create(P);
  Result.Parent := P;
  Result.Caption := cap;
  Result.SetBounds(x, y, w, h);
  Result.OnClick := AOnClick;
end;

function NewChip(P: TWinControl; const cap: string; x, y, w, h: Integer): TWxChip;
begin
  Result := TWxChip.Create(P);
  Result.Parent := P;
  Result.Caption := cap;
  Result.SetBounds(x, y, w, h);
end;

function NewLabel(P: TWinControl; const cap: string; x, y: Integer;
  AColor: TColor): TLabel;
begin
  Result := TLabel.Create(P);
  Result.Parent := P;
  Result.Caption := cap;
  Result.Left := x;
  Result.Top := y;
  Result.AutoSize := True;
  if AColor = clDefault then
    AColor := clText;
  StyleLabel(Result, AColor);
end;

function NewText(P: TWinControl; const cap: string; x, y, w, h: Integer;
  AColor: TColor): TWxText;
begin
  Result := TWxText.Create(P);
  Result.Parent := P;
  Result.SetBounds(x, y, w, h);
  if AColor <> clDefault then
    Result.Font.Color := AColor;
  Result.Caption := cap;
end;

function NewEdit(P: TWinControl; x, y, w: Integer; const val: string): TEdit;
begin
  Result := TEdit.Create(P);
  Result.Parent := P;
  Result.SetBounds(x, y, w, 24);
  Result.Text := val;
  StyleEdit(Result);
end;

initialization
  InitThemes;
  ApplyTheme(thGraphite);
  InitWxFonts(uiFontName, monoFontName, ScaledPt(chatFontBase), 0);

end.
