unit wxsnip;
{ 框选截图：点「截图」后铺一层遮罩（就是整屏截图变暗），拖出矩形，
  松手把那一块存成 PNG。

  为什么单独开一个单元：
    1) 它必须是 LCL 窗口，而 wxvision 是纯 Win32/FCL 的（被 wxtools 这类
       非界面单元引用），不能碰 LCL；
    2) wxui 已经三千多行，再塞一个全屏交互窗口进去不好找。

  做法上没走「分层透明窗口 + 实时截屏」，而是先把整屏抓成两份 fcl-image：
    原图（FShot）和变暗版（FDim）。遮罩上画 FDim，选中的那块再从 FShot
    贴回来 —— 效果就是「选区外变暗、选区内保持原样」，跟常见的截图工具
    一致，而且不需要 per-pixel alpha（XP 上也能跑，这点对本项目是硬要求）。

  2026-11-26 重写：不再用 LCL 的 TBitmap 存这两张图，改用 TFPMemoryImage
  （wxvision 那套 fcl-image + 裸 DIB）。原因是本机实测 LCL TBitmap 有两套
  互不同步的存储 —— 内部字节缓冲（ScanLine 读）和 GDI 表面（Canvas.Handle
  用），导致「抓对了、算对了、画出来是黑的」。详见下面的 CopyToCanvasRect
  和 tests/tprobe5..8.pas。
}

{$mode objfpc}{$H+}{$codepage utf8}

interface

uses
  { Windows 必须排在 Graphics 前面：FPC 的 Windows 单元里有个 TBitmap
    记录别名（= BITMAP），排在后面会把 Graphics.TBitmap 顶掉，报
    「identifier idents no member Create」。 }
  Classes, SysUtils, Windows, Types, Math, Graphics, Forms, Controls,
  LCLIntf, LCLType, fpimage, IntfGraphics,
  wxutil, wxvision, wxi18n;

type
  { srCancelled：用户按了 Esc / 右键，或者框得太小当误触 —— 都不算错误，
    调用方不要弹「截图失败」。 }
  TSnipResult = (srOk, srCancelled, srFailed);

{ 让用户在屏幕上框一块区域，存成 <workDir>\.wzxp\images\shot_<时间>.jpg。 }
function SnipRegion(const workDir: string; out path, err: string): TSnipResult;

implementation

{ 调试用：用 -dDEBUG_SNIP 编译、并把环境变量 WXD_SNIP_LOG 指向一个文件时，
  把遮罩上的交互事件逐条追加进去 —— 「鼠标事件到底有没有到窗口、最终选了
  多大一块」这类问题看日志一目了然。不加宏时整个函数是空的，发布版没有开销。 }
{ 日志开关。调用点一律写成 `if SnipLogOn then SnipLog(Format(...))`：
  只有这样才能保证发布版连参数都不求值 —— 光把 SnipLog 本身编译成空函数
  是不够的，Format(...) 会照常执行（曾经因为格式串里写 %d 却传了布尔值，
  发布版每次显示遮罩都抛 EConvertError 并写 crash.log）。 }
function SnipLogOn: Boolean;
begin
  {$ifdef DEBUG_SNIP}
  Result := Trim(SysUtils.GetEnvironmentVariable('WXD_SNIP_LOG')) <> '';
  {$else}
  Result := False;
  {$endif}
end;

procedure SnipLog(const s: string);
{$ifdef DEBUG_SNIP}
var
  fn: string;
  f: Text;
{$endif}
begin
  {$ifdef DEBUG_SNIP}
  { Windows 单元里也有个三参数的 GetEnvironmentVariable，会遮蔽 SysUtils 的 }
  fn := Trim(SysUtils.GetEnvironmentVariable('WXD_SNIP_LOG'));
  if fn = '' then
    Exit;
  try
    AssignFile(f, fn);
    if FileExists(fn) then
      Append(f)
    else
      Rewrite(f);
    WriteLn(f, FormatDateTime('hh:nn:ss.zzz', Now), ' ', s);
    CloseFile(f);
  except
  end;
  {$endif}
end;

type
  THwndArray = array of HWND;
  PHwndArray = ^THwndArray;

{ 枚举回调：按进程 ID 认领本进程所有可见的顶层窗口，把它们移到屏幕外，
  并记下原位置，返回句柄数组供事后移回。

  为什么用「移出屏幕」而不是 Hide 或最小化：
    · 最小化：SW_RESTORE 会把原本最大化的窗恢复成普通大小并挪到任务栏附近
      （用户报过「截完位置不对」）；而且主窗最小化后模态遮罩拿不到焦点，
      鼠标键盘到不了遮罩，截不出图。
    · Hide：不改变位置/大小，恢复也简单，但窗口会从任务栏消失一下，
      用户会觉得「程序没了」。
    · 移到屏幕外（本方案）：尺寸、最大化状态、任务栏条目全都不变，
      只是坐标挪走；截完按记下的原坐标移回，视觉上最干净。

  新坐标取 (虚拟屏左边界 - 宽度 - 100, 0)：整窗落在虚拟屏左侧外面，
  不与任何显示器区域重叠。

  跳过不可见窗口和 0×0 的隐藏辅助窗（移它没意义）。
  原坐标借 SetProp 挂在窗口上，避免再加一个并行数组。 }
function MoveOffEnumProc(hwnd: HWND; lParam: LPARAM): BOOL; stdcall;
var
  pid: DWORD;
  arr: PHwndArray;
  wr: TRect;
  w, h, offX: Integer;
  pack: PtrInt;
begin
  Result := True;              // 继续枚举
  GetWindowThreadProcessId(hwnd, @pid);
  if pid <> GetCurrentProcessId then
    Exit;
  if not IsWindowVisible(hwnd) then
    Exit;
  if not Windows.GetWindowRect(hwnd, wr) then
    Exit;
  w := wr.Right - wr.Left;
  h := wr.Bottom - wr.Top;
  if (w <= 0) or (h <= 0) then
    Exit;

  { 原坐标压成 32 位挂在窗口属性上（负数按 16 位补码存，取回时还原） }
  pack := PtrInt((wr.Left and $FFFF) or ((wr.Top and $FFFF) shl 16));
  SetProp(hwnd, 'WXSNIPOLDPOS', Pointer(pack));

  arr := PHwndArray(Pointer(PtrInt(lParam)));
  SetLength(arr^, Length(arr^) + 1);
  arr^[High(arr^)] := hwnd;

  offX := GetSystemMetrics(SM_XVIRTUALSCREEN) - w - 100;
  SetWindowPos(hwnd, 0, offX, 0, 0, 0, SWP_NOSIZE or SWP_NOZORDER or SWP_NOACTIVATE);
  if SnipLogOn then
    SnipLog(Format('moved off hwnd=%d from %d,%d (%dx%d)',
      [PtrInt(hwnd), wr.Left, wr.Top, w, h]));
end;

{ 抓屏前把 WZXP 自己的窗口全移出屏幕，返回句柄供事后移回。 }
function MoveOwnTopWindowsOffScreen: THwndArray;
begin
  SetLength(Result, 0);
  EnumWindows(@MoveOffEnumProc, LPARAM(PtrInt(@Result)));
end;

{ 框选结束后移回原位。坐标取自 SetProp 存的值。 }
procedure RestoreOwnTopWindows(const moved: THwndArray);
var
  i: Integer;
  h: HWND;
  pack: PtrInt;
  ox, oy: Integer;
begin
  for i := High(moved) downto 0 do
  begin
    h := moved[i];
    if not IsWindow(h) then
      Continue;
    pack := PtrInt(GetProp(h, 'WXSNIPOLDPOS'));
    RemoveProp(h, 'WXSNIPOLDPOS');
    ox := Integer(pack and $FFFF);
    oy := Integer((pack shr 16) and $FFFF);
    if ox > 32767 then
      Dec(ox, 65536);       { 16 位补码还原成负数 }
    if oy > 32767 then
      Dec(oy, 65536);
    { 只挪位置：尺寸 / 层序 / 焦点全不动，与原状态完全一致 }
    SetWindowPos(h, 0, ox, oy, 0, 0, SWP_NOSIZE or SWP_NOZORDER or SWP_NOACTIVATE);
    if SnipLogOn then
      SnipLog(Format('restored hwnd=%d to %d,%d', [PtrInt(h), ox, oy]));
  end;
end;

const
  { 比这个小就认为不是有意框选（手抖点了一下），当作取消 }
  snipMinSide = 8;
  { 遮罩压暗到原亮度的百分比 }
  snipDimPct = 55;
  { 最小化后等窗口动画 / DWM 把屏幕擦干净的时间 }
  snipHideSettleMs = 180;

type
  TSnipForm = class(TForm)
  private
    { 事件处理器统一叫 OnXxxH，不叫 DoXxx：TForm/TControl 上本来就有
      DoShow / DoClose / DoMouseDown 这些虚方法，用同名（签名不同）只会
      把它们遮蔽掉，编译器会发 "An inherited method is hidden" —— 现在没事，
      以后谁在这个类里调 DoShow 就会莫名其妙跑到基类去。 }
    { 用 fcl-image 而不是 TBitmap 存这两张图：本机实测 LCL TBitmap 的内部
      字节缓冲（ScanLine）和 GDI 表面（Canvas.Handle）互不同步，
      「抓对了、算对了、画出来却是黑的」。TFPMemoryImage 只有一份内存，
      读写一致，绘制时自己 BitBlt 上去。详见 CopyToCanvasRect。 }
    FShot: TFPMemoryImage;   // 整虚拟屏原图（**物理像素**）
    FDim: TFPMemoryImage;    // 压暗版，当遮罩用
    { 抓图是物理像素（200% 缩放下 2880×1800），窗口和鼠标是逻辑像素
      （1440×900）。两套坐标混着用，就是「一截图屏幕就被放大」的根源：
      拿逻辑尺寸去 BitBlt 只抓到左上角四分之一，再被 DWM 铺满整个窗口。
      FScaleX/FScaleY 是两者之比；切进 per-monitor 感知后恒为 1。 }
    FVX, FVY: Integer;       // 物理坐标下的虚拟屏原点（可能为负，多显示器）
    FScaleX, FScaleY: Double;
    FUiScale: Double;        // 系统 DPI / 96：提示文字按它放大，两种模式下一样大
    FDragging: Boolean;
    FHasSel: Boolean;
    FStart: TPoint;
    FCur: TPoint;
    FCancelled: Boolean;
    procedure GrabScreen;
    procedure BuildDim;
    { 把 img 的 sr 矩形贴到窗口 DC 的 dx,dy 处。自己建裸 DIB + BitBlt，
      不走 LCL Canvas —— 那是本机截图全黑的根源。 }
    procedure BitmapToCanvas(img: TFPMemoryImage; const sr: TRect;
      dx, dy, dw, dh: Integer);
    { 客户区逻辑矩形 → FShot 里的物理矩形。缩放过一次就在这一步，别处不再乘。 }
    function PhysRectOf(const r: TRect): TRect;
    procedure OnPaintH(Sender: TObject);
    procedure OnMouseDownH(Sender: TObject; Button: TMouseButton;
      Shift: TShiftState; X, Y: Integer);
    procedure OnMouseMoveH(Sender: TObject; Shift: TShiftState; X, Y: Integer);
    procedure OnMouseUpH(Sender: TObject; Button: TMouseButton;
      Shift: TShiftState; X, Y: Integer);
    procedure OnKeyDownH(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure OnDblClickH(Sender: TObject);
    procedure OnShowH(Sender: TObject);
    procedure OnCloseH(Sender: TObject; var CloseAction: TCloseAction);
    function SelRect: TRect;
  public
    FSavedPath: string;
    constructor CreateNew(AOwner: TComponent; Num: Integer = 0); override;
    destructor Destroy; override;
    { 把选中的那块存成 PNG；返回 False 时 err 有原因 }
    function SaveSelection(const workDir: string; out err: string): Boolean;
    property Cancelled: Boolean read FCancelled;
  end;

{ 虚拟屏（所有显示器合起来的矩形）。Screen.Width 只算主屏，多屏会漏。 }
procedure VirtualScreenRect(out x, y, w, h: Integer);
begin
  x := GetSystemMetrics(SM_XVIRTUALSCREEN);
  y := GetSystemMetrics(SM_YVIRTUALSCREEN);
  w := GetSystemMetrics(SM_CXVIRTUALSCREEN);
  h := GetSystemMetrics(SM_CYVIRTUALSCREEN);
  if (w <= 0) or (h <= 0) then
  begin
    { 极老的系统上 SM_*VIRTUALSCREEN 可能返回 0，退回主屏 }
    x := 0;
    y := 0;
    w := GetSystemMetrics(SM_CXSCREEN);
    h := GetSystemMetrics(SM_CYSCREEN);
  end;
end;

constructor TSnipForm.CreateNew(AOwner: TComponent; Num: Integer);
begin
  inherited CreateNew(AOwner, Num);
  BorderStyle := bsNone;
  BorderIcons := [];
  FormStyle := fsStayOnTop;
  Position := poDesigned;      // 别让 LCL 自己摆位置，坐标由 GrabScreen 定
  Caption := '';
  Color := clBlack;
  DoubleBuffered := True;
  KeyPreview := True;
  Cursor := crCross;
  FShot := TFPMemoryImage.Create(1, 1);
  FDim := TFPMemoryImage.Create(1, 1);
  OnPaint := @OnPaintH;
  OnMouseDown := @OnMouseDownH;
  OnMouseMove := @OnMouseMoveH;
  OnMouseUp := @OnMouseUpH;
  OnKeyDown := @OnKeyDownH;
  OnDblClick := @OnDblClickH;
  OnShow := @OnShowH;
  OnClose := @OnCloseH;
  if SnipLogOn then
    SnipLog('ctor begin');
  GrabScreen;
  if SnipLogOn then
    SnipLog(Format('grabbed %dx%d', [FShot.Width, FShot.Height]));
  BuildDim;
  if SnipLogOn then
    SnipLog('dim built');
end;

destructor TSnipForm.Destroy;
begin
  FShot.Free;
  FDim.Free;
  inherited Destroy;
end;

procedure TSnipForm.GrabScreen;
var
  lx, ly, lw, lh, pw, ph: Integer;
  dc: HDC;
  img: TFPMemoryImage;
  e: string;
begin
  { 窗口按**逻辑**坐标铺满（这样在用户看来正好盖住全屏），图按**物理**像素抓满。
    200% 缩放下这两个尺寸差一倍；只用一套就必然错（放大 + 只截到一角）。 }
  VirtualScreenRect(lx, ly, lw, lh);
  wxvision.PhysicalDesktopSize(pw, ph);
  FScaleX := 1;
  FScaleY := 1;
  if (lw > 0) and (lh > 0) then
  begin
    FScaleX := pw / lw;
    FScaleY := ph / lh;
  end;
  FVX := Round(lx * FScaleX);
  FVY := Round(ly * FScaleY);
  if FScaleX <= 0 then FScaleX := 1;
  if FScaleY <= 0 then FScaleY := 1;

  { 提示文字的画布字号：per-monitor 感知下窗口是物理尺寸，字要按 DPI 放大；
    不感知时窗口被 DWM 放大，这里反而应该用原字号 —— 两者相抵，视觉一致。 }
  dc := GetDC(0);
  if dc <> 0 then
  begin
    FUiScale := GetDeviceCaps(dc, LOGPIXELSX) / 96;
    ReleaseDC(0, dc);
  end;
  if FUiScale < 1 then
    FUiScale := 1;

  { 先抓图再把窗口摆上去：窗口一旦可见，它自己就会被抓进来（黑底一块），
    用户会看到一个黑框嵌在截图里。

    抓屏走 wxvision.CaptureDCToImage：内部是裸 CreateDIBSection + StretchBlt，
    再把像素读成 TFPMemoryImage。不要再用
      BitBlt(FShot.Canvas.Handle, ...)
    或
      FShot.Canvas.CopyRect(..., src, ...)
    这两条路在本机（XP + 虚拟显卡）都会得到「ScanLine 正确但画不出来」的
    位图，表现就是截图全黑。实测数据见 tests/tprobe5..8.pas。 }
  dc := GetDC(0);
  if dc = 0 then
  begin
    if SnipLogOn then
      SnipLog('GrabScreen: GetDC(0) 失败');
    Exit;
  end;
  img := nil;
  try
    { maxSide 传 0 表示不缩放：这是遮罩用的原尺寸底图，缩放会错位。
      CaptureDCToImage 在 maxSide<=0 时按原尺寸抓。 }
    if not wxvision.CaptureDCToImage(dc, FVX, FVY, pw, ph, 0, img, e) then
    begin
      if SnipLogOn then
        SnipLog('GrabScreen 失败: ' + e);
      Exit;
    end;
    FreeAndNil(FShot);
    FShot := img;
    img := nil;
  finally
    img.Free;
    ReleaseDC(0, dc);
  end;

  if SnipLogOn then
    SnipLog(Format('grabbed %dx%d phys, window %dx%d at %d,%d scale=%.3f',
      [FShot.Width, FShot.Height, lw, lh, lx, ly, FScaleX]));
  SetBounds(lx, ly, lw, lh);
end;

function TSnipForm.PhysRectOf(const r: TRect): TRect;
begin
  Result.Left := Round(r.Left * FScaleX);
  Result.Top := Round(r.Top * FScaleY);
  Result.Right := Round(r.Right * FScaleX);
  Result.Bottom := Round(r.Bottom * FScaleY);
  { 剪到图内：四舍五入偶尔会多出一个像素，落在图外会读越界 }
  if Result.Left < 0 then Result.Left := 0;
  if Result.Top < 0 then Result.Top := 0;
  if Result.Right > FShot.Width then Result.Right := FShot.Width;
  if Result.Bottom > FShot.Height then Result.Bottom := FShot.Height;
end;

procedure TSnipForm.BuildDim;
var
  x, y, w, h: Integer;
  c: TFPColor;
  src: TFPMemoryImage;
begin
  w := FShot.Width;
  h := FShot.Height;
  src := FShot;
  FreeAndNil(FDim);
  FDim := TFPMemoryImage.Create(w, h);
  { 逐像素复制并压暗。fcl-image 的 Colors[] 是唯一存储，没有第二份需要同步。 }
  for y := 0 to h - 1 do
    for x := 0 to w - 1 do
    begin
      c := src.Colors[x, y];
      c.Red := c.Red * snipDimPct div 100;
      c.Green := c.Green * snipDimPct div 100;
      c.Blue := c.Blue * snipDimPct div 100;
      FDim.Colors[x, y] := c;
    end;
end;

{ 把 fcl-image 的一块区域贴到本窗口的 DC 上。

  为什么不用 Canvas.Draw / Canvas.CopyRect：本机实测 LCL 的 TBitmap 有
  内部字节缓冲和 GDI 表面两套存储，经过 Canvas 的传输会得到「ScanLine
  读着对、画到屏幕全黑」的位图（tests/tprobe5..8.pas 有完整数据）。
  这里改成自己建 CreateDIBSection、把像素填进去、再 BitBlt 到窗口 DC，
  全程只有一份数据，绕开 LCL 的画布层。

  sr 是 img 里的源矩形（-1 之类越界值会被裁到边界）。 }
procedure TSnipForm.BitmapToCanvas(img: TFPMemoryImage; const sr: TRect;
  dx, dy, dw, dh: Integer);
var
  sw, sh: Integer;
  bi: BITMAPINFO;
  bits: Pointer;
  hbmp, old: HBITMAP;
  mdc: HDC;
  x, y: Integer;
  c: TFPColor;
  p: PByte;
  stride: Integer;
begin
  if img = nil then
    Exit;
  sw := sr.Right - sr.Left;
  sh := sr.Bottom - sr.Top;
  if (sw <= 0) or (sh <= 0) or (dw <= 0) or (dh <= 0) then
    Exit;

  ZeroMemory(@bi, SizeOf(bi));
  bi.bmiHeader.biSize := SizeOf(BITMAPINFOHEADER);
  bi.bmiHeader.biWidth := sw;
  bi.bmiHeader.biHeight := -sh;        { 负数 = 自顶向下 }
  bi.bmiHeader.biPlanes := 1;
  bi.bmiHeader.biBitCount := 32;
  bi.bmiHeader.biCompression := BI_RGB;

  mdc := CreateCompatibleDC(Canvas.Handle);
  if mdc = 0 then
    Exit;
  bits := nil;
  hbmp := CreateDIBSection(Canvas.Handle, bi, DIB_RGB_COLORS, bits, 0, 0);
  if (hbmp = 0) or (bits = nil) then
  begin
    if hbmp <> 0 then
      DeleteObject(hbmp);
    DeleteDC(mdc);
    Exit;
  end;
  try
    { 把像素填进 DIB。fcl-image 的 TFPColor 每通道 16 位，>>8 取高字节。 }
    stride := sw * 4;
    for y := 0 to sh - 1 do
    begin
      p := PByte(bits) + y * stride;
      for x := 0 to sw - 1 do
      begin
        c := img.Colors[sr.Left + x, sr.Top + y];
        p[0] := c.Blue shr 8;
        p[1] := c.Green shr 8;
        p[2] := c.Red shr 8;
        p[3] := 0;
        Inc(p, 4);
      end;
    end;
    old := SelectObject(mdc, hbmp);
    try
      if (dw = sw) and (dh = sh) then
        BitBlt(Canvas.Handle, dx, dy, sw, sh, mdc, 0, 0, SRCCOPY)
      else
      begin
        { 尺寸不同就是「物理图 → 逻辑客户区」的缩放。HALFTONE 让文字边缘
          在缩小时不至于抖成一片；这一层只在没能切进 per-monitor 感知时走到。 }
        SetStretchBltMode(Canvas.Handle, HALFTONE);
        SetBrushOrgEx(Canvas.Handle, 0, 0, nil);
        StretchBlt(Canvas.Handle, dx, dy, dw, dh, mdc, 0, 0, sw, sh, SRCCOPY);
      end;
    finally
      SelectObject(mdc, old);
    end;
  finally
    DeleteObject(hbmp);
    DeleteDC(mdc);
  end;
end;

function TSnipForm.SelRect: TRect;
begin
  Result.Left := MinIntValue([FStart.X, FCur.X]);
  Result.Top := MinIntValue([FStart.Y, FCur.Y]);
  Result.Right := MaxIntValue([FStart.X, FCur.X]);
  Result.Bottom := MaxIntValue([FStart.Y, FCur.Y]);
  if Result.Left < 0 then Result.Left := 0;
  if Result.Top < 0 then Result.Top := 0;
  if Result.Right > ClientWidth then Result.Right := ClientWidth;
  if Result.Bottom > ClientHeight then Result.Bottom := ClientHeight;
end;

procedure TSnipForm.OnShowH(Sender: TObject);
begin
  if SnipLogOn then
    SnipLog(Format('show %dx%d at %d,%d focused=%s', [Width, Height, Left, Top,
    BoolToStr(PtrInt(GetForegroundWindow) = PtrInt(Handle), True)]));
  { 键盘（Esc / A / 回车）要能收到，窗口必须拿到焦点。全屏遮罩没有可聚焦的
    子控件，直接 SetFocus 即可。 }
  SetFocus;
  Screen.Cursor := crCross;
end;

procedure TSnipForm.OnCloseH(Sender: TObject; var CloseAction: TCloseAction);
begin
  Screen.Cursor := crDefault;
end;

procedure TSnipForm.OnPaintH(Sender: TObject);
var
  r: TRect;
  txt: string;
  tw, th, tx, ty: Integer;
  full: TRect;
begin
  { 提示文字按 DPI 放大：per-monitor 感知时窗口是物理像素，不放大就会小得看不清；
    不感知时窗口被 DWM 放大，这里用原字号正好抵掉。 }
  Canvas.Font.Height := -Round(13 * FUiScale);

  { 底图：整屏压暗版，贴满客户区。图是物理像素、客户区是逻辑像素，
    尺寸不同时由 BitmapToCanvas 缩放（DPI 感知模式下两者相等，等于 1:1 直贴）。 }
  full.Left := 0; full.Top := 0;
  full.Right := FDim.Width; full.Bottom := FDim.Height;
  BitmapToCanvas(FDim, full, 0, 0, ClientWidth, ClientHeight);

  r := SelRect;
  if FHasSel and (r.Right > r.Left) and (r.Bottom > r.Top) then
  begin
    { 选区内恢复原亮度：从 FShot 取对应的**物理**块，贴回**逻辑**选区 }
    BitmapToCanvas(FShot, PhysRectOf(r), r.Left, r.Top,
      r.Right - r.Left, r.Bottom - r.Top);

    { 双线边框：白线贴内、黑线在外，浅色和深色背景上都看得见 }
    Canvas.Brush.Style := bsClear;
    Canvas.Pen.Width := 1;
    Canvas.Pen.Color := clWhite;
    Canvas.Rectangle(r.Left, r.Top, r.Right, r.Bottom);
    Canvas.Pen.Color := clBlack;
    Canvas.Rectangle(r.Left - 1, r.Top - 1, r.Right + 1, r.Bottom + 1);
    { 尺寸提示贴在选区左上角的外侧，选到屏幕顶端时翻到内侧 }
    { 显示物理像素：用户看到 2 倍屏上一半宽，说 1440 才对得上最终图片的宽度 }
    txt := Format('%d × %d', [Round((r.Right - r.Left) * FScaleX),
      Round((r.Bottom - r.Top) * FScaleY)]);
    th := Canvas.TextHeight('0');
    tw := Canvas.TextWidth(txt) + 10;
    tx := r.Left;
    ty := r.Top - th - 6;
    if ty < 0 then
      ty := r.Top + 4;
    if tx + tw > ClientWidth then
      tx := ClientWidth - tw;
    Canvas.Brush.Style := bsSolid;
    Canvas.Brush.Color := clBlack;
    Canvas.FillRect(tx, ty, tx + tw, ty + th + 6);
    Canvas.Font.Color := clWhite;
    Canvas.TextOut(tx + 5, ty + 3, txt);
    Canvas.Brush.Style := bsClear;
  end;

  { 底部操作提示：只在还没开始拖的时候显示，免得挡着看内容 }
  if not FHasSel and not FDragging then
  begin
    txt := Tr('拖动鼠标框选区域　·　双击选整屏　·　Esc 取消',
      'Drag to select an area  ·  double-click for the whole screen  ·  Esc to cancel');
    th := Canvas.TextHeight('0');
    tw := Canvas.TextWidth(txt) + 24;
    tx := (ClientWidth - tw) div 2;
    ty := ClientHeight - th - 60;
    if ty < 0 then
      ty := 8;
    Canvas.Brush.Style := bsSolid;
    Canvas.Brush.Color := clBlack;
    Canvas.FillRect(tx, ty, tx + tw, ty + th + 14);
    Canvas.Font.Color := clWhite;
    Canvas.TextOut(tx + 12, ty + 7, txt);
    Canvas.Brush.Style := bsClear;
  end;
end;

procedure TSnipForm.OnMouseDownH(Sender: TObject; Button: TMouseButton;
  Shift: TShiftState; X, Y: Integer);
begin
  if Button = mbRight then
  begin
    { 右键退出是截图工具的通用习惯，比只认 Esc 宽容 }
    FCancelled := True;
    ModalResult := mrCancel;
    Exit;
  end;
  if Button <> mbLeft then
    Exit;
  FDragging := True;
  FHasSel := True;
  FStart.X := X;
  FStart.Y := Y;
  FCur := FStart;
  if SnipLogOn then
    SnipLog(Format('down %d,%d', [X, Y]));
  Invalidate;
end;

procedure TSnipForm.OnMouseMoveH(Sender: TObject; Shift: TShiftState;
  X, Y: Integer);
begin
  if not FDragging then
    Exit;
  FCur.X := X;
  FCur.Y := Y;
  Invalidate;
end;

procedure TSnipForm.OnMouseUpH(Sender: TObject; Button: TMouseButton;
  Shift: TShiftState; X, Y: Integer);
var
  r: TRect;
begin
  if (Button <> mbLeft) or (not FDragging) then
    Exit;
  FDragging := False;
  FCur.X := X;
  FCur.Y := Y;
  r := SelRect;
  if SnipLogOn then
    SnipLog(Format('up %d,%d sel=%dx%d', [X, Y, r.Right - r.Left, r.Bottom - r.Top]));
  if (r.Right - r.Left < snipMinSide) or (r.Bottom - r.Top < snipMinSide) then
  begin
    { 框得太小：当误触，清掉重来（不退出，用户可能只是想重新拖） }
    FHasSel := False;
    Invalidate;
    Exit;
  end;
  { 只设 ModalResult，别调 Close：LCL 的 TCustomForm.Close 在模态状态下
    会无条件把 ModalResult 改成 mrCancel，把这里的 mrOk 覆盖掉 ——
    表现就是「框好了、图也裁了，但调用方收到 mrCancel 当没做」。 }
  ModalResult := mrOk;
end;

procedure TSnipForm.OnDblClickH(Sender: TObject);
begin
  if SnipLogOn then
    SnipLog('dblclick -> whole screen');
  { 双击 = 整屏。想截全屏又不想从角落拖到角落时用这个 }
  FHasSel := True;
  FDragging := False;
  FStart.X := 0;
  FStart.Y := 0;
  FCur.X := ClientWidth;
  FCur.Y := ClientHeight;
  Invalidate;
  Update;
  Sleep(60);          // 让用户看见「选中了整屏」再关，否则像没反应
  ModalResult := mrOk;
end;

procedure TSnipForm.OnKeyDownH(Sender: TObject; var Key: Word;
  Shift: TShiftState);
begin
  if SnipLogOn then
    SnipLog(Format('key %d', [Key]));
  case Key of
    VK_ESCAPE:
      begin
        FCancelled := True;
        ModalResult := mrCancel;
      end;
    VK_RETURN, VK_SPACE:
      { 已有选区时回车确认；没有就什么都不做 }
      if FHasSel then
        ModalResult := mrOk;
    Ord('A'):
      begin
        FHasSel := True;
        FDragging := False;
        FStart.X := 0;
        FStart.Y := 0;
        FCur.X := ClientWidth;
        FCur.Y := ClientHeight;
        Invalidate;
      end;
  end;
end;

function TSnipForm.SaveSelection(const workDir: string; out err: string): Boolean;
var
  r, lr: TRect;
  w, h, x, y: Integer;
  sel: TFPMemoryImage;
  c: TFPColor;
  dir: string;
begin
  Result := False;
  err := '';
  lr := SelRect;
  if (lr.Right - lr.Left < snipMinSide) or (lr.Bottom - lr.Top < snipMinSide) then
  begin
    err := Tr('选区太小', 'The selection is too small');
    Exit;
  end;
  { 逻辑选区 → 物理矩形：存出来的是真正的屏幕像素，不是被缩小的半边图 }
  r := PhysRectOf(lr);
  w := r.Right - r.Left;
  h := r.Bottom - r.Top;
  if (w < 1) or (h < 1) then
  begin
    err := Tr('选区太小', 'The selection is too small');
    Exit;
  end;

  { 从 FShot（fcl-image，唯一一份内存）裁出选区，交给 wxvision.SaveImageFile
    存盘。不走 TBitmap / TJPEGImage —— 本机实测那条路会丢像素（见
    tests/tprobe5..8.pas）。SaveImageFile 本来就有「按扩展名选编码器 +
    按 KB 上限压档」的逻辑，和 screenshot 工具共用一套。 }
  sel := TFPMemoryImage.Create(w, h);
  try
    for y := 0 to h - 1 do
      for x := 0 to w - 1 do
      begin
        c := FShot.Colors[r.Left + x, r.Top + y];
        sel.Colors[x, y] := c;
      end;

    FSavedPath := NewShotPath(workDir);
    dir := ExtractFileDir(FSavedPath);
    if not EnsureDir(dir) then
    begin
      err := Tr('创建目录失败：', 'Cannot create folder: ') + dir;
      Exit;
    end;
    Result := wxvision.SaveImageFile(sel, FSavedPath, err);
  finally
    sel.Free;
  end;
end;

function SnipRegion(const workDir: string; out path, err: string): TSnipResult;
var
  f: TSnipForm;
  moved: THwndArray;
  nMoved: Integer;
  oldDpi: THandle;
begin
  Result := srCancelled;
  path := '';
  err := '';
  { 抓屏前把 WZXP 自己的顶层窗口移到屏幕外。进程里不止一个顶层窗
    （本项目本来就有两个 + 可能的浮窗），只处理主窗会漏，
    它们会原样出现在抓屏里 —— 用户看到的就是「截图里有 WZXP」。
    按进程 ID 枚举，一个不漏。遮罩此时还没 CreateNew，不会被自己搬走。

    用「移出屏幕」而非 Hide/最小化：尺寸、最大化状态、任务栏条目全不变，
    截完按原坐标移回，不触发 SW_RESTORE 的那些副作用（见 MoveOffEnumProc）。 }
  moved := MoveOwnTopWindowsOffScreen;
  nMoved := Length(moved);
  if SnipLogOn then
    SnipLog(Format('moved %d own windows off screen', [nMoved]));

  { 临时把**当前线程**切成 per-monitor 感知：这样 GetSystemMetrics、窗口坐标、
    遮罩客户区都变成物理像素，抓图和显示 1:1，既不放大也不发糊。
    本进程整体仍是 DPI 不感知的（主界面那套自绘坐标不能被改），所以只切线程、
    而且必须在这个 finally 里切回去 —— 忘掉还原，主窗移回原位时坐标就全错了。

    XP / Vista / 7 没有这个 API，返回 0，此时 TSnipForm 会按「物理/逻辑」的比例
    换算（抓满物理屏、窗口铺满逻辑屏、显示时缩放），结果同样正确，只是遮罩
    上的底图会软一点。 }
  oldDpi := wxvision.EnterPhysicalDpi;
  if SnipLogOn then
    SnipLog(Format('dpi ctx old=%d', [PtrInt(oldDpi)]));

  { 让屏幕真正重绘出「没有 WZXP」的样子再抓 }
  Application.ProcessMessages;
  Sleep(snipHideSettleMs);

  f := TSnipForm.CreateNew(nil);
  try
    if SnipLogOn then
      SnipLog('about to ShowModal');
    if f.ShowModal <> mrOk then
    begin
      if SnipLogOn then
        SnipLog(Format('modal cancelled, mr=%d', [f.ModalResult]));
      Exit;
    end;
    if SnipLogOn then
      SnipLog('modal ok');
    if f.Cancelled then
      Exit;
    if not f.SaveSelection(workDir, err) then
    begin
      Result := srFailed;
      Exit;
    end;
    path := f.FSavedPath;
    Result := srOk;
  finally
    f.Free;
    { 先还原 DPI 上下文，再按逻辑坐标把主窗搬回去：顺序反了就会用物理坐标
      去设置一个逻辑坐标的窗口，窗口直接飞到屏幕外。 }
    wxvision.LeavePhysicalDpi(oldDpi);
    { 遮罩销毁后再把窗口移回原位，不抢焦点 }
    RestoreOwnTopWindows(moved);
  end;
end;

end.
