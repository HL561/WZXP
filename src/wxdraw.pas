unit wxdraw;
{ 界面绘制的底层工具：圆角矩形、颜色混合、省略号截断，
  以及一套「行内样式」富文本排版（粗体 / 行内代码 / 标题 / 引用 / 提示色）。

  网页版靠 CSS 排版，LCL 没有样式表，只能自己量字宽、自己折行 —— 这个单元
  就是为了把这件事做得像浏览器：先按空白与 CJK 字边界切词，再逐词贪心填充，
  超宽的拉丁单词按字符硬切（等价于 CSS 的 overflow-wrap:break-word）。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, Graphics, contnrs, Types, LCLType;

type
  TSpanStyle = (ssNormal, ssBold, ssCode, ssHead, ssQuote, ssDim, ssAccent, ssWarn, ssErr);

  TSpan = record
    Text: string;
    Style: TSpanStyle;
  end;
  TSpanArr = array of TSpan;

  TSplitArr = array of string;

  TRunRec = record
    Text: string;
    Style: TSpanStyle;
    X: Integer;
  end;

  TLineRec = record
    First: Integer;
    Count: Integer;
    Top: Integer;
    Height: Integer;
    Width: Integer;
  end;

  TLayout = record
    Runs: array of TRunRec;
    Lines: array of TLineRec;
    Height: Integer;
    Width: Integer;    // 最宽一行
  end;

{ 字体只建一次：常规 / 粗体 / 等宽 / 标题 / 引用，各档样式共用这几份 }
procedure InitWxFonts(const famUI, famMono: string; baseSize: Integer; basePx: Integer = 0);
function StyleFont(st: TSpanStyle): TFont;
{ Markdown 片段着色。主题切换时由 wxtheme.ApplyTheme 改写这四个变量：
  本单元在最底层，反过来 uses wxtheme 会成环，所以只能把色值推进来。 }
var
  WxClrDim: TColor = $00918B8B;
  WxClrAccent: TColor = $003C7AF0;
  WxClrWarn: TColor = $004AB0D8;
  WxClrErr: TColor = $006B6BFF;

function StyleColor(st: TSpanStyle; base: TColor): TColor;
function BaseLineHeight: Integer;

procedure FillBox(cv: TCanvas; const r: TRect; color: TColor);
procedure FillRound(cv: TCanvas; const r: TRect; radius: Integer; color: TColor);
procedure StrokeRound(cv: TCanvas; const r: TRect; radius: Integer; color: TColor);
procedure HLine(cv: TCanvas; x1, x2, y: Integer; color: TColor);
procedure VLine(cv: TCanvas; x, y1, y2: Integer; color: TColor);
{ 品牌方块里的 W：按笔画几何画，不依赖字体。
  28px 方块里再塞一个粗体字，等宽字体在 12px 会把三条腿糊成一坨（GDI 也不抗锯齿）；
  直接画多边形，16~48px 都能认出是 W。比例取自 icon.ico：宽 65%、高 48%、笔画 10%。 }
procedure DrawBrandW(cv: TCanvas; const r: TRect; color: TColor);
function MixColor(a, b: TColor; pct: Integer): TColor;

{ 超宽就截断并补省略号；用来画 chip、单行标题 }
function Ellipsize(cv: TCanvas; const s: string; maxW: Integer): string;

{ 极简 Markdown：**粗体**、`行内代码`、# 标题、> 引用、- 列表、[文字](链接) }
function ParseMd(const s: string): TSpanArr;
{ 纯文本转 span（工具输出等不要解析 Markdown） }
function PlainSpans(const s: string; st: TSpanStyle = ssNormal): TSpanArr;

{ 换字体/字号/主题后必须调用：排版结果里的字宽是按旧字体量的 }
procedure FlushMeasureCache;

procedure LayoutSpans(cv: TCanvas; const spans: TSpanArr; maxW: Integer; out L: TLayout);
procedure DrawSpans(cv: TCanvas; const L: TLayout; x, y: Integer; base: TColor);
{ 只画纵向落在 [minY, maxY]（屏幕坐标）里的行。
  工具卡正文可能上千行、可见区只有十几行：整段逐行 TextOut 的话每行还要换一次
  字体（TFont.Assign 会重建 GDI 句柄），一帧就是十几毫秒 —— 滚动直接掉帧。
  行是按 Top 递增排的，所以跳过前面的行、越界就 Break，成本只跟可见行数有关。 }
procedure DrawSpansRange(cv: TCanvas; const L: TLayout; x, y, minY, maxY: Integer;
  base: TColor);

implementation

const
  cWidthBuckets = 8192;      // 字宽缓存的桶数
  cWidthMax = 60000;         // 单样式最多缓存多少条

type
  TWidthNode = record
    Key: string;
    W: Integer;
    Next: Integer;           // 同桶下一个节点的下标 + 1，0 表示结束
  end;

var
  GFntNormal, GFntBold, GFntCode, GFntHead, GFntQuote: TFont;
  GBaseSize, GBasePx: Integer;
  { 字宽缓存：GDI 的 TextWidth 一次约 30 微秒，中文又是逐字成词 ——
    2000 字的回答光量宽就要 60ms，一屏历史重排直接变成几百毫秒。
    字体固定时同一串的宽度是常量，按「样式 + 文本」缓存住即可。 }
  { 自己拉一张链地址哈希表：TStringList 二分查找一次 1.5 微秒，逐字排版时
    仍然占掉一半时间；哈希查一次约 0.1 微秒 }
  GWidthNodes: array[TSpanStyle] of array of TWidthNode;
  GWidthHeads: array[TSpanStyle] of array of Integer;   // 存「节点下标 + 1」，0 = 空
  GWidthCount: array[TSpanStyle] of Integer;
  GHeightCache: array[TSpanStyle] of Integer;

function HashStr(const s: string): Cardinal;
var
  i: Integer;
begin
  Result := 2166136261;
  for i := 1 to Length(s) do
  begin
    Result := Result xor Ord(s[i]);
    Result := Result * 16777619;
  end;
end;

function CachedWidth(cv: TCanvas; const s: string; st: TSpanStyle): Integer;
var
  h, idx: Integer;
begin
  if s = '' then
    Exit(0);
  if GWidthHeads[st] = nil then
    SetLength(GWidthHeads[st], cWidthBuckets);
  h := HashStr(s) mod cWidthBuckets;
  idx := GWidthHeads[st][h];
  while idx <> 0 do
  begin
    if GWidthNodes[st][idx - 1].Key = s then
      Exit(GWidthNodes[st][idx - 1].W);
    idx := GWidthNodes[st][idx - 1].Next;
  end;
  Result := cv.TextWidth(s);
  if GWidthCount[st] > cWidthMax then
  begin
    { 极端情况（长输出整段成词）别把内存吃光：整表清掉重来 }
    SetLength(GWidthNodes[st], 0);
    FillChar(GWidthHeads[st][0], cWidthBuckets * SizeOf(Integer), 0);
    GWidthCount[st] := 0;
  end;
  SetLength(GWidthNodes[st], Length(GWidthNodes[st]) + 1);
  with GWidthNodes[st][High(GWidthNodes[st])] do
  begin
    Key := s;
    W := Result;
    Next := GWidthHeads[st][h];
  end;
  GWidthHeads[st][h] := Length(GWidthNodes[st]);
  Inc(GWidthCount[st]);
end;

{ 行高只跟字体有关：每行每 run 都去 TextHeight 也是几十微秒一次 }
function CachedHeight(cv: TCanvas; st: TSpanStyle): Integer;
begin
  if GHeightCache[st] <= 0 then
    GHeightCache[st] := cv.TextHeight('国Ag');
  Result := GHeightCache[st];
end;

procedure FlushMeasureCache;
var
  st: TSpanStyle;
begin
  for st := Low(TSpanStyle) to High(TSpanStyle) do
  begin
    SetLength(GWidthNodes[st], 0);
    if GWidthHeads[st] <> nil then
      FillChar(GWidthHeads[st][0], cWidthBuckets * SizeOf(Integer), 0);
    GWidthCount[st] := 0;
    GHeightCache[st] := 0;
  end;
end;

procedure MakeFont(f: TFont; const fam: string; size, px: Integer; bold: Boolean);
begin
  f.Name := fam;
  if px > 0 then
    f.Height := -px
  else
    f.Size := size;
  if bold then
    f.Style := [fsBold]
  else
    f.Style := [];
end;

procedure InitWxFonts(const famUI, famMono: string; baseSize: Integer; basePx: Integer);
begin
  GBaseSize := baseSize;
  GBasePx := basePx;
  if GFntNormal = nil then
  begin
    GFntNormal := TFont.Create;
    GFntBold := TFont.Create;
    GFntCode := TFont.Create;
    GFntHead := TFont.Create;
    GFntQuote := TFont.Create;
  end;
  MakeFont(GFntNormal, famUI, baseSize, basePx, False);
  MakeFont(GFntBold, famUI, baseSize, basePx, True);
  if basePx > 0 then
    MakeFont(GFntCode, famMono, baseSize - 1, basePx - 1, False)
  else
    MakeFont(GFntCode, famMono, baseSize - 1, 0, False);
  if basePx > 0 then
    MakeFont(GFntHead, famUI, baseSize + 1, basePx + 2, True)
  else
    MakeFont(GFntHead, famUI, baseSize + 1, 0, True);
  MakeFont(GFntQuote, famUI, baseSize, basePx, False);
  FlushMeasureCache;      // 字体变了，旧的字宽缓存全部作废
end;

function StyleFont(st: TSpanStyle): TFont;
begin
  case st of
    ssBold, ssAccent, ssWarn, ssErr: Result := GFntBold;
    ssCode: Result := GFntCode;
    ssHead: Result := GFntHead;
    ssQuote, ssDim: Result := GFntQuote;
    else Result := GFntNormal;
  end;
end;

function StyleColor(st: TSpanStyle; base: TColor): TColor;
begin
  case st of
    ssDim, ssQuote: Result := WxClrDim;
    ssAccent: Result := WxClrAccent;
    ssWarn: Result := WxClrWarn;
    ssErr: Result := WxClrErr;
    else Result := base;
  end;
end;

function BaseLineHeight: Integer;
begin
  if GBasePx > 0 then
    Result := GBasePx + 7
  else
    Result := MulDiv(GBaseSize, 24, 10);
end;

{ ---------------------------------------------------------------- 绘图基础 }

function MixColor(a, b: TColor; pct: Integer): TColor;
var
  ar, ag, ab, br, bg, bb: Integer;
begin
  ar := a and $FF; ag := (a shr 8) and $FF; ab := (a shr 16) and $FF;
  br := b and $FF; bg := (b shr 8) and $FF; bb := (b shr 16) and $FF;
  Result := (ar + (br - ar) * pct div 100)
    or ((ag + (bg - ag) * pct div 100) shl 8)
    or ((ab + (bb - ab) * pct div 100) shl 16);
end;

procedure FillBox(cv: TCanvas; const r: TRect; color: TColor);
begin
  if (r.Right <= r.Left) or (r.Bottom <= r.Top) then
    Exit;
  cv.Brush.Style := bsSolid;
  cv.Brush.Color := color;
  cv.Pen.Style := psClear;
  cv.FillRect(r);
end;

procedure FillRound(cv: TCanvas; const r: TRect; radius: Integer; color: TColor);
begin
  if (r.Right <= r.Left) or (r.Bottom <= r.Top) then
    Exit;
  if radius <= 0 then
  begin
    FillBox(cv, r, color);
    Exit;
  end;
  cv.Brush.Style := bsSolid;
  cv.Brush.Color := color;
  cv.Pen.Style := psSolid;
  cv.Pen.Color := color;      // 描边同色，圆角处不留黑边
  cv.Pen.Width := 1;
  cv.RoundRect(r.Left, r.Top, r.Right, r.Bottom, radius * 2, radius * 2);
end;

procedure StrokeRound(cv: TCanvas; const r: TRect; radius: Integer; color: TColor);
begin
  if (r.Right <= r.Left) or (r.Bottom <= r.Top) then
    Exit;
  cv.Brush.Style := bsClear;
  cv.Pen.Style := psSolid;
  cv.Pen.Color := color;
  cv.Pen.Width := 1;
  if radius <= 0 then
    cv.Rectangle(r.Left, r.Top, r.Right, r.Bottom)
  else
    cv.RoundRect(r.Left, r.Top, r.Right, r.Bottom, radius * 2, radius * 2);
end;

procedure HLine(cv: TCanvas; x1, x2, y: Integer; color: TColor);
begin
  FillBox(cv, Rect(x1, y, x2, y + 1), color);
end;

procedure VLine(cv: TCanvas; x, y1, y2: Integer; color: TColor);
begin
  FillBox(cv, Rect(x, y1, x + 1, y2), color);
end;

procedure DrawBrandW(cv: TCanvas; const r: TRect; color: TColor);
const
  { 中心线五点的 x 千分比 / y 千分比，量自 icon.ico 的 256px 档（字宽 166、字高 122、
    笔画水平宽 30）。要点：中间峰顶到**顶线**（y=0），不是半高 —— 画到半高就成了
    两个各带缺口的 V，一眼就怪。 }
  cX: array[0..4] of Integer = (90, 277, 500, 714, 910);
  cY: array[0..4] of Integer = (0, 1000, 0, 1000, 0);
var
  size, w, h, t, x0, y0, i, half, wPct, tPct: Integer;
  p: array[0..4] of TPoint;
  q: array[0..3] of TPoint;
begin
  size := r.Bottom - r.Top;
  if (r.Right - r.Left) < size then
    size := r.Right - r.Left;
  if size < 10 then
    Exit;
  { 小字号要「光学补偿」：28px 方块里字面只有 18px 宽，按图标的 65%/11.8% 画，
    两个缺口只剩 1~2px，会糊成一块。小档把字面放宽、笔画减细，缺口才看得出来。 }
  if size < 36 then
  begin
    wPct := 720;
    tPct := 100;
  end
  else
  begin
    wPct := 650;      // 与 icon.ico 实测同比例
    tPct := 118;
  end;
  w := (size * wPct + 500) div 1000;   // 字宽（四舍五入：截断会把 28px 的
  h := (size * 480 + 500) div 1000;    // 笔画从 3px 截成 2px，边缘立刻变毛）
  t := (size * tPct + 500) div 1000;   // 笔画水平宽
  if t < 3 then
    t := 3;
  half := t div 2;
  x0 := (r.Left + r.Right) div 2 - w div 2;
  y0 := (r.Top + r.Bottom) div 2 - h div 2;

  for i := 0 to 4 do
  begin
    p[i].X := x0 + (w * cX[i]) div 1000;
    p[i].Y := y0 + (h * cY[i]) div 1000;
  end;

  cv.Brush.Style := bsSolid;
  cv.Brush.Color := color;
  cv.Pen.Style := psSolid;
  cv.Pen.Color := color;      // 描边同色，斜接处不留缝
  cv.Pen.Width := 1;

  { 每段画成「水平方向等宽」的平行四边形：上下两端都是水平切面。
    相邻两段在顶点处切面完全重合，不会再出现垂直偏移那种尖刺和缺口，
    笔画也不会因为斜率不同而粗细不匀。 }
  for i := 0 to 3 do
  begin
    q[0].X := p[i].X - half;           q[0].Y := p[i].Y;
    q[1].X := p[i + 1].X - half;       q[1].Y := p[i + 1].Y;
    q[2].X := p[i + 1].X + (t - half); q[2].Y := p[i + 1].Y;
    q[3].X := p[i].X + (t - half);     q[3].Y := p[i].Y;
    cv.Polygon(q);
  end;

  // 画刷要还原成透明：调用方紧接着就 TextOut，留着实心刷会把字底色涂成一块白
  cv.Brush.Style := bsClear;
end;

function Ellipsize(cv: TCanvas; const s: string; maxW: Integer): string;
{ 超宽就截断补省略号。以前是从尾部逐字退一个、每次都 TextWidth 一遍整串：
   工具卡入参动辄几千字，一帧就要 80~90 ms —— 展开后台后拖滚动条直接卡死。
   现在先判整串放不放得下（一次 TextWidth），放不下就在字符边界上二分，
   十来次测量就够，跟字符串长度基本无关。 }
var
  lo, hi, mid: Integer;

  { 把下标往回退到 UTF-8 首字节：鼠标/二分可能落在汉字中间 }
  function Down(i: Integer): Integer;
  begin
    Result := i;
    if Result > Length(s) then
      Result := Length(s);
    while (Result > 0) and (Result <= Length(s)) and
      ((Ord(s[Result]) and $C0) = $80) do
      Dec(Result);
  end;

begin
  if (s = '') or (maxW <= 0) then
    Exit(s);
  if cv.TextWidth(s) <= maxW then
    Exit(s);                       // 放得下：原样返回（最常见）
  lo := 0;                         // 空前缀 + '…' 一定放得下
  hi := Length(s);                 // 整串放不下 → 整串加省略号更放不下
  while lo + 1 < hi do
  begin
    mid := Down((lo + hi) div 2);
    if mid <= lo then
      mid := lo + 1;               // 保证区间收缩，不会死循环
    if cv.TextWidth(Copy(s, 1, mid) + '…') <= maxW then
      lo := mid
    else
      hi := mid;
  end;
  Result := Copy(s, 1, lo) + '…';
end;

{ ---------------------------------------------------------------- 分词 }

{ UTF-8 码点长度 }
function CpLen(b: Byte): Integer;
begin
  if b < $80 then Result := 1
  else if b < $E0 then Result := 2
  else if b < $F0 then Result := 3
  else Result := 4;
end;

function IsSpaceCp(const s: string; i: Integer): Boolean;
begin
  Result := (i <= Length(s)) and ((s[i] = ' ') or (s[i] = #9));
end;

function IsBreakCp(const s: string; i: Integer): Boolean;
begin
  Result := (i <= Length(s)) and ((s[i] = #10) or (s[i] = #13));
end;

{ 切词：空白成串、CJK 单字、换行单独成词、其余（字母数字符号）成串 }
function Tokenize(const s: string): TSplitArr;
var
  i, n, j, k: Integer;
  c: Char;
begin
  Result := nil;
  n := Length(s);
  i := 1;
  while i <= n do
  begin
    c := s[i];
    if (c = #10) or (c = #13) then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := #10;
      if (c = #13) and (i < n) and (s[i + 1] = #10) then
        Inc(i);
      Inc(i);
    end
    else if (c = ' ') or (c = #9) then
    begin
      j := i;
      while IsSpaceCp(s, j) do
        Inc(j);
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Copy(s, i, j - i);
      i := j;
    end
    else if Ord(c) >= $80 then
    begin
      // 多字节：整字成词，可单字折行
      k := CpLen(Ord(c));
      if i + k - 1 > n then
        k := n - i + 1;
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Copy(s, i, k);
      Inc(i, k);
    end
    else
    begin
      j := i;
      while (j <= n) and (s[j] <> ' ') and (s[j] <> #9) and (s[j] <> #10)
        and (s[j] <> #13) and (Ord(s[j]) < $80) do
        Inc(j);
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Copy(s, i, j - i);
      i := j;
    end;
  end;
end;

{ ---------------------------------------------------------------- Markdown }

procedure AddSpan(var A: TSpanArr; const t: string; st: TSpanStyle);
var
  n: Integer;
begin
  if t = '' then
    Exit;
  n := Length(A);
  SetLength(A, n + 1);
  A[n].Text := t;
  A[n].Style := st;
end;

function PlainSpans(const s: string; st: TSpanStyle): TSpanArr;
begin
  Result := nil;
  AddSpan(Result, s, st);
end;

{ 行内解析：`代码`、**粗体**、[文字](链接) }
procedure ParseInline(const line: string; var A: TSpanArr);
var
  i, n, k, j: Integer;
  buf: string;
  st: TSpanStyle;

  procedure Flush;
  begin
    if buf <> '' then
    begin
      AddSpan(A, buf, st);
      buf := '';
    end;
  end;

begin
  i := 1;
  n := Length(line);
  st := ssNormal;
  buf := '';
  while i <= n do
  begin
    if line[i] = '`' then
    begin
      Flush;
      if st = ssCode then
        st := ssNormal
      else
        st := ssCode;
      Inc(i);
    end
    else if (line[i] = '*') and (i < n) and (line[i + 1] = '*') then
    begin
      Flush;
      if st = ssBold then
        st := ssNormal
      else
        st := ssBold;
      Inc(i, 2);
    end
    else if (line[i] = '[') and (st = ssNormal) then
    begin
      // [文字](链接)：只留文字，链接丢弃（桌面版点了也打不开）
      j := i + 1;
      while (j <= n) and (line[j] <> ']') do
        Inc(j);
      if (j < n) and (line[j + 1] = '(') then
      begin
        buf := buf + Copy(line, i + 1, j - i - 1);
        Inc(j, 2);
        while (j <= n) and (line[j] <> ')') do
          Inc(j);
        i := j + 1;
      end
      else
      begin
        buf := buf + '[';
        Inc(i);
      end;
    end
    else
    begin
      k := CpLen(Ord(line[i]));
      if i + k - 1 > n then
        k := n - i + 1;
      buf := buf + Copy(line, i, k);
      Inc(i, k);
    end;
  end;
  Flush;
end;

function ParseMd(const s: string): TSpanArr;
var
  lines: TSplitArr;
  i, p: Integer;
  ln, body: string;
  bullet: Boolean;
begin
  Result := nil;
  lines := nil;
  // 先按行切
  p := 1;
  for i := 1 to Length(s) do
    if s[i] = #10 then
    begin
      SetLength(lines, Length(lines) + 1);
      ln := Copy(s, p, i - p);
      if (ln <> '') and (ln[Length(ln)] = #13) then
        Delete(ln, Length(ln), 1);
      lines[High(lines)] := ln;
      p := i + 1;
    end;
  SetLength(lines, Length(lines) + 1);
  ln := Copy(s, p, MaxInt);
  if (ln <> '') and (ln[Length(ln)] = #13) then
    Delete(ln, Length(ln), 1);
  lines[High(lines)] := ln;

  for i := 0 to High(lines) do
  begin
    ln := lines[i];
    bullet := False;
    if (ln <> '') and (ln[1] = '#') then
    begin
      p := 1;
      while (p <= Length(ln)) and (ln[p] = '#') do
        Inc(p);
      while (p <= Length(ln)) and (ln[p] = ' ') do
        Inc(p);
      body := Copy(ln, p, MaxInt);
      AddSpan(Result, body, ssHead);
    end
    else if (ln <> '') and (ln[1] = '>') then
    begin
      body := TrimLeft(Copy(ln, 2, MaxInt));
      AddSpan(Result, body, ssQuote);
    end
    else if (Length(ln) >= 2) and ((ln[1] = '-') or (ln[1] = '*') or (ln[1] = '+'))
      and (ln[2] = ' ') then
    begin
      body := Copy(ln, 3, MaxInt);
      AddSpan(Result, '  · ', ssDim);
      ParseInline(body, Result);
      bullet := True;
    end
    else
      ParseInline(ln, Result);
    if not bullet then ;
    if i < High(lines) then
      AddSpan(Result, #10, ssNormal);
  end;
end;

{ ---------------------------------------------------------------- 排版 }

procedure PushRun(var L: TLayout; const t: string; st: TSpanStyle; x: Integer);
var
  n: Integer;
begin
  n := Length(L.Runs);
  SetLength(L.Runs, n + 1);
  L.Runs[n].Text := t;
  L.Runs[n].Style := st;
  L.Runs[n].X := x;
end;

{ 把一个比整行还宽的词按字符切开（尽量塞满一行） }
function SplitLong(cv: TCanvas; const tok: string; maxW: Integer;
  st: TSpanStyle): TSplitArr;
var
  i, k, start: Integer;
  piece: string;
begin
  Result := nil;
  if (tok = '') or (CachedWidth(cv, tok, st) <= maxW) then
  begin
    SetLength(Result, 1);
    Result[0] := tok;
    Exit;
  end;
  i := 1;
  start := 1;
  piece := '';
  while i <= Length(tok) do
  begin
    k := CpLen(Ord(tok[i]));
    if i + k - 1 > Length(tok) then
      k := Length(tok) - i + 1;
    if (piece <> '') and (CachedWidth(cv, piece + Copy(tok, i, k), st) > maxW) then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Copy(tok, start, i - start);
      start := i;
      piece := '';
    end;
    piece := piece + Copy(tok, i, k);
    Inc(i, k);
  end;
  if start <= Length(tok) then
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Copy(tok, start, MaxInt);
  end;
end;

procedure LayoutSpans(cv: TCanvas; const spans: TSpanArr; maxW: Integer; out L: TLayout);
var
  si, ti, pi: Integer;
  toks, pieces: TSplitArr;
  tok, piece: string;
  tw, th, curX, curH, y: Integer;
  lineFirst, lineCount, lineW: Integer;
  lastStyle: TSpanStyle;
  canMerge: Boolean;

  procedure OpenLine;
  begin
    lineFirst := Length(L.Runs);
    lineCount := 0;
    lineW := 0;
    curX := 0;
    curH := BaseLineHeight;
    canMerge := False;
  end;

  procedure CloseLine;
  var
    n: Integer;
  begin
    if lineCount > 0 then
    begin
      n := Length(L.Lines);
      SetLength(L.Lines, n + 1);
      L.Lines[n].First := lineFirst;
      L.Lines[n].Count := lineCount;
      L.Lines[n].Top := y;
      L.Lines[n].Height := curH;
      L.Lines[n].Width := lineW;
      if lineW > L.Width then
        L.Width := lineW;
      Inc(y, curH);
    end;
    OpenLine;
  end;

  procedure Put(const t: string; st: TSpanStyle; w: Integer);
  begin
    if canMerge and (Length(L.Runs) > 0) and (lastStyle = st)
      and (L.Runs[High(L.Runs)].Style = st) then
      L.Runs[High(L.Runs)].Text := L.Runs[High(L.Runs)].Text + t
    else
    begin
      PushRun(L, t, st, curX);
      Inc(lineCount);
      lastStyle := st;
    end;
    Inc(curX, w);
    lineW := curX;
    canMerge := True;
  end;

begin
  L.Runs := nil;
  L.Lines := nil;
  L.Height := 0;
  L.Width := 0;
  if maxW < 24 then
    maxW := 24;
  y := 0;
  OpenLine;

  for si := 0 to High(spans) do
  begin
    if spans[si].Text = '' then
      Continue;
    cv.Font := StyleFont(spans[si].Style);
    toks := Tokenize(spans[si].Text);
    for ti := 0 to High(toks) do
    begin
      tok := toks[ti];
      if tok = #10 then
      begin
        CloseLine;
        Continue;
      end;
      pieces := SplitLong(cv, tok, maxW, spans[si].Style);
      for pi := 0 to High(pieces) do
      begin
        piece := pieces[pi];
        if piece = '' then
          Continue;
        if (curX = 0) and (piece[1] = ' ') then
          Continue;                      // 折行后丢掉行首空格
        tw := CachedWidth(cv, piece, spans[si].Style);
        th := CachedHeight(cv, spans[si].Style);
        if (curX > 0) and (curX + tw > maxW) then
          CloseLine;
        if th > curH then
          curH := th;
        Put(piece, spans[si].Style, tw);
      end;
    end;
  end;
  CloseLine;
  // y 是逐行累加出来的总高；空布局也要占一行，避免气泡被压成 0
  if y <= 0 then
    L.Height := BaseLineHeight
  else
    L.Height := y;
end;

procedure DrawSpans(cv: TCanvas; const L: TLayout; x, y: Integer; base: TColor);
begin
  DrawSpansRange(cv, L, x, y, Low(Integer), High(Integer), base);
end;

procedure DrawSpansRange(cv: TCanvas; const L: TLayout; x, y, minY, maxY: Integer;
  base: TColor);
var
  li, ri, fh, off, lineTop: Integer;
  lastSt: TSpanStyle;
  hasFont: Boolean;
begin
  if Length(L.Lines) = 0 then
    Exit;
  { 字体/颜色只在「样式变了」的时候重新赋值：同一行里连续同款 run 最常见，
    以前每个 run 都 cv.Font := ... 一次，等于每行白扔几十微秒 }
  hasFont := False;
  lastSt := ssNormal;
  for li := 0 to High(L.Lines) do
  begin
    lineTop := y + L.Lines[li].Top;
    if lineTop + L.Lines[li].Height < minY then
      Continue;                       // 在这一行上面，跳过
    if lineTop > maxY then
      Break;                          // 已经在这个区域下面，后面都不用画
    fh := 0;
    for ri := L.Lines[li].First to L.Lines[li].First + L.Lines[li].Count - 1 do
    begin
      if (ri < 0) or (ri > High(L.Runs)) then
        Continue;
      if (not hasFont) or (L.Runs[ri].Style <> lastSt) then
      begin
        cv.Font := StyleFont(L.Runs[ri].Style);
        cv.Font.Color := StyleColor(L.Runs[ri].Style, base);
        lastSt := L.Runs[ri].Style;
        hasFont := True;
        fh := 0;
      end;
      if fh = 0 then
        fh := CachedHeight(cv, lastSt);
      off := (L.Lines[li].Height - fh) div 2;
      if off < 0 then
        off := 0;
      cv.TextOut(x + L.Runs[ri].X, lineTop + off, L.Runs[ri].Text);
    end;
  end;
end;

initialization
  GFntNormal := nil;

finalization
  FreeAndNil(GFntNormal);
  FreeAndNil(GFntBold);
  FreeAndNil(GFntCode);
  FreeAndNil(GFntHead);
  FreeAndNil(GFntQuote);

end.
