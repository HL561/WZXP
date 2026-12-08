unit wxmarketui;

{ 技能市场窗口：卡片网格 + 分类 + 分页。

  界面照 UClaw 的市场页（localhost:5173/skills）做：自绘卡片网格 ——
  图标块 / 标题 / 分类徽章 / 摘要三行 / 底部版本与安装状态；上面一排
  分类按钮，右边排序，底部翻页。

  数据：启动先载入 exe 内置目录（168 条，离线可浏览），搜索时换成 ClawHub
  实时结果。安装走 wxmarket.MarketInstall（下载 ZIP → TSkillStore 解压）。

  放在独立单元里，不塞进 wxdialogs —— 那边的窗口已经够多了，市场这块的
  界面和网络逻辑自成一套，单独编译、单独改都方便。

  依赖：wxmarket（数据与安装）、wxskills（装到哪）、wxtheme（配色与控件）。
  不依赖 wxhub / wxui。 }

{$mode objfpc}{$H+}{$codepage utf8}

interface

uses
  SysUtils, Classes, Graphics, Controls, Forms, StdCtrls, ExtCtrls, LCLType,
  Dialogs, LCLIntf,
  LazUTF8,
  wxutil, wxskills, wxmarket, wxtheme, wxi18n, wxwintools;

procedure ShowMarketDialog(store: TSkillStore; startInstalled: Boolean = False);

{ 分类 key → 本地化标签：接口回的是 other / development / finance 这类英文 key，
  中文界面下直接显示就等于没翻译。认不出的 key 原样返回。 }
function MarketCatLabel(const key: string): string;

implementation

const
  cardH = 172;
  cardGap = 12;
  cardPad = 12;
  perPage = 12;

type
  { 自绘卡片网格：放在 TScrollBox 里，自己按行数撑高。
    只画可见区那几行 —— 一百多张卡片全画会拖慢滚动。 }
  TMarketGrid = class(TCustomControl)
  private
    FItems: TMarketItemArr;
    FInstalled: TStringList;   // 小写技能名，用于显示「已安装」
    FSelected: Integer;
    FHover: Integer;
    FOnPick: TNotifyEvent;
    FOnActivate: TNotifyEvent;
    function AvailWidth: Integer;
    function ColCount: Integer;
    procedure RepaintCard(AIndex: Integer);
    function CardRect(AIndex: Integer): TRect;
    function HitIndex(X, Y: Integer): Integer;
    procedure UpdateHeight;
  protected
    procedure Paint; override;
    procedure MouseMove(Shift: TShiftState; X, Y: Integer); override;
    procedure MouseLeave; override;
    procedure MouseUp(Button: TMouseButton; Shift: TShiftState;
      X, Y: Integer); override;
    procedure DblClick; override;
    procedure Resize; override;
  public
    constructor Create(AOwner: TComponent); override;
    procedure SetItems(const a: TMarketItemArr; installed: TStringList);
    procedure SelectFirst;
    property ItemIndex: Integer read FSelected;
    property OnPick: TNotifyEvent read FOnPick write FOnPick;
    property OnActivate: TNotifyEvent read FOnActivate write FOnActivate;
  end;

{ ---------------- 文字辅助（照 UClaw 的实现：二分找截断点） ---------------- }

{ 从 i 开始的 UTF-8 字符占几个字节 }
function Utf8Len(const s: string; i: Integer): Integer;
var
  b: Byte;
begin
  if (i < 1) or (i > Length(s)) then
    Exit(1);
  b := Ord(s[i]);
  if b < $80 then
    Result := 1
  else if (b and $E0) = $C0 then
    Result := 2
  else if (b and $F0) = $E0 then
    Result := 3
  else
    Result := 4;
end;

function FitPrefixBytes(C: TCanvas; const S: string; MaxW: Integer): Integer;
var
  Bounds: array of Integer;
  N, I, Lo, Hi, Mid, L: Integer;
begin
  Result := 0;
  if (S = '') or (MaxW <= 0) then
    Exit;
  SetLength(Bounds, Length(S) + 2);
  N := 0;
  I := 1;
  while I <= Length(S) do
  begin
    Bounds[N] := I;
    Inc(N);
    Inc(I, Utf8Len(S, I));
  end;
  Bounds[N] := Length(S) + 1;
  Lo := 0;
  Hi := N;
  while Lo <= Hi do
  begin
    Mid := (Lo + Hi) div 2;
    if Mid = 0 then
    begin
      Lo := 1;
      Continue;
    end;
    L := Bounds[Mid] - 1;
    if C.TextWidth(Copy(S, 1, L)) <= MaxW then
    begin
      Result := L;
      Lo := Mid + 1;
    end
    else
      Hi := Mid - 1;
  end;
end;

function ClipText(C: TCanvas; const S: string; MaxW: Integer): string;
var
  Fit: Integer;
begin
  Result := S;
  if (S = '') or (MaxW <= 0) then
  begin
    Result := '';
    Exit;
  end;
  if C.TextWidth(S) <= MaxW then
    Exit;
  Fit := FitPrefixBytes(C, S, MaxW);
  if Fit <= 0 then
    Result := ''
  else
    Result := Copy(S, 1, Fit) + '…';
end;

procedure WrapText(C: TCanvas; const S: string; MaxW, MaxLines: Integer;
  Lines: TStrings);
var
  Rest, Line: string;
  Produced, Fit, Cut, K: Integer;
begin
  Lines.Clear;
  if (MaxLines < 1) or (S = '') then
    Exit;
  Rest := StringReplace(S, #13#10, ' ', [rfReplaceAll]);
  Rest := StringReplace(Rest, #13, ' ', [rfReplaceAll]);
  Rest := StringReplace(Rest, #10, ' ', [rfReplaceAll]);
  Produced := 0;
  while (Rest <> '') and (Produced < MaxLines) do
  begin
    if C.TextWidth(Rest) <= MaxW then
    begin
      Lines.Add(Rest);
      Break;
    end;
    Fit := FitPrefixBytes(C, Rest, MaxW);
    if Fit < 1 then
      Fit := Utf8Len(Rest, 1);
    Cut := 0;
    K := Fit;
    while K >= 1 do
    begin
      if Rest[K] = ' ' then
      begin
        Cut := K;
        Break;
      end;
      Dec(K);
    end;
    if Cut < 2 then
      Cut := Fit;
    Line := TrimRight(Copy(Rest, 1, Cut));
    Lines.Add(ClipText(C, Line, MaxW));
    Inc(Produced);
    Rest := TrimLeft(Copy(Rest, Cut + 1, Length(Rest)));
  end;
end;

procedure SetFont(C: TCanvas; Size: Integer; Bold: Boolean; Color: TColor);
begin
  { 字体名走主题（微软雅黑），字号/粗细只在真的变了才赋值 ——
     每次都赋会让 LCL 重建 GDI 字体句柄，一屏几十张卡片就明显拖慢 }
  SetUiFont(C.Font, Size, Bold);
  if C.Font.Color <> Color then
    C.Font.Color := Color;
  C.Brush.Style := bsClear;
end;

function CatChipColor(const cat: string): TColor;
begin
  if cat = 'ai-intelligence' then
    Result := $003A2A6B
  else if cat = 'developer-tools' then
    Result := $002A4A6B
  else if cat = 'data-analysis' then
    Result := $002A6B4A
  else if cat = 'content-creation' then
    Result := $003A2A8B
  else if cat = 'security-compliance' then
    Result := $002A4A8B
  else if cat = 'communication-collaboration' then
    Result := $00305A6B
  else
    Result := clPanel3;
end;

{ ---------------- TMarketGrid ---------------- }

constructor TMarketGrid.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  ControlStyle := ControlStyle + [csOpaque];
  { 双缓冲：鼠标在卡片间移动时要重画，不缓冲就会「先擦白再画」——
     整片网格闪一下，看着像所有气泡都在闪 }
  DoubleBuffered := True;
  FSelected := -1;
  FHover := -1;
end;

function TMarketGrid.AvailWidth: Integer;
begin
  { 可用宽度取滚动框的客户区（已扣掉垂直滚动条），而不是自己的宽度：
     自己的宽度是 Anchors 算的，滚动条一出现就会多出一条条的宽度 }
  if (Parent <> nil) and (Parent is TScrollBox) then
    Result := TScrollBox(Parent).ClientWidth
  else
    Result := ClientWidth;
  if Result < 100 then
    Result := ClientWidth;
end;

function TMarketGrid.ColCount: Integer;
begin
  { 每列至少 250 宽：窗口拉大就多排几列，而不是把卡片拉得又宽又空 }
  Result := AvailWidth div 250;
  if Result < 1 then
    Result := 1;
  if Result > 6 then
    Result := 6;
end;

function TMarketGrid.CardRect(AIndex: Integer): TRect;
var
  cols, row, col, cw: Integer;
begin
  cols := ColCount;
  cw := (AvailWidth - cardPad * 2 + cardGap) div cols;
  row := AIndex div cols;
  col := AIndex mod cols;
  Result.Left := cardPad + col * cw;
  Result.Right := Result.Left + cw - cardGap;
  Result.Top := cardPad + row * (cardH + cardGap);
  Result.Bottom := Result.Top + cardH;
end;

function TMarketGrid.HitIndex(X, Y: Integer): Integer;
var
  i: Integer;
  r: TRect;
begin
  Result := -1;
  for i := 0 to High(FItems) do
  begin
    r := CardRect(i);
    if (X >= r.Left) and (X <= r.Right) and (Y >= r.Top) and (Y <= r.Bottom) then
      Exit(i);
  end;
end;

procedure TMarketGrid.UpdateHeight;
var
  rows, cols, h: Integer;
begin
  cols := ColCount;
  rows := (Length(FItems) + cols - 1) div cols;
  if rows < 1 then
    rows := 1;
  h := cardPad * 2 + rows * (cardH + cardGap);
  { 只在真的变了才赋值：Resize 里改 Height 会再触发 Resize，
    不判等就是「改高度 → 重排 → 再改高度」的死循环，界面一直闪 }
  if h <> Height then
    Height := h;
end;

procedure TMarketGrid.SelectFirst;
var
  n: Integer;
begin
  if Length(FItems) = 0 then
    Exit;
  { 调试时可传序号：WXD_MARKET_PICK=2 选第二张 }
  n := StrToIntDef(GetEnvironmentVariable('WXD_MARKET_PICK'), 1) - 1;
  if (n < 0) or (n > High(FItems)) then
    n := 0;
  FSelected := n;
  Invalidate;
  if Assigned(FOnPick) then
    FOnPick(Self);
end;

procedure TMarketGrid.SetItems(const a: TMarketItemArr; installed: TStringList);
begin
  FItems := Copy(a, 0, Length(a));
  FInstalled := installed;
  FSelected := -1;
  FHover := -1;
  UpdateHeight;
  Invalidate;
end;

procedure TMarketGrid.Resize;
begin
  inherited Resize;
  UpdateHeight;
end;

procedure TMarketGrid.Paint;
var
  C: TCanvas;
  i, j, titleX, descTop, maxW, badgeW: Integer;
  r, chipR, badgeR: TRect;
  bg, bd: TColor;
  lines: TStringList;
  foot, state: string;
  topVis, botVis, p0y, p1y: Integer;
begin
  C := Canvas;

  { 只画滚动框当前可见的那几行：168 张卡片全画的话，每次滚动都要
     重排上百个结果，下面留白处也会被无谓地描一遍（UClaw 同款做法） }
  topVis := 0;
  botVis := ClientHeight;
  if (Parent <> nil) and HandleAllocated and Parent.HandleAllocated then
  begin
    p0y := Parent.ClientToScreen(Point(0, 0)).Y;
    p1y := ClientToScreen(Point(0, 0)).Y;
    topVis := p0y - p1y;
    { 滚动位置和网格高度短暂不一致时（刚追加完那一瞬间），这个差值可能是
      负数或者大于内容高度 —— 那就当成「没有有效视口」，整片都画，
      而不是把卡片全判成不可见、留下一片空白 }
    if (topVis < 0) or (topVis >= ClientHeight) then
    begin
      topVis := 0;
      botVis := ClientHeight;
    end
    else
    begin
      botVis := topVis + Parent.ClientHeight;
      if botVis > ClientHeight then
        botVis := ClientHeight;
    end;
  end;

  C.Brush.Color := clBg;
  C.FillRect(ClientRect);
  lines := TStringList.Create;
  try
    for i := 0 to High(FItems) do
    begin
      r := CardRect(i);
      if r.Top > botVis then
        Break;
      if r.Bottom < topVis then
        Continue;
      if i = FSelected then
      begin
        bg := clPanel2;
        bd := clAccent;
      end
      else if i = FHover then
      begin
        bg := clPanel2;
        bd := clBorder2;
      end
      else
      begin
        bg := clPanel;
        bd := clBorder;
      end;
      C.Brush.Color := bg;
      C.Pen.Color := bd;
      C.RoundRect(r.Left, r.Top, r.Right, r.Bottom, 14, 14);

      { 图标块：分类底色 + 标题首字 }
      chipR := Rect(r.Left + 16, r.Top + 16, r.Left + 58, r.Top + 58);
      C.Brush.Color := CatChipColor(FItems[i].Category);
      C.Pen.Color := C.Brush.Color;
      C.RoundRect(chipR.Left, chipR.Top, chipR.Right, chipR.Bottom, 10, 10);
      if FItems[i].Title <> '' then
      begin
        SetFont(C, 14, True, clAccent);
        C.TextOut(chipR.Left + (chipR.Right - chipR.Left -
          C.TextWidth(UpperCase(Copy(FItems[i].Title, 1, 1)))) div 2,
          chipR.Top + 9, UpperCase(Copy(FItems[i].Title, 1, 1)));
      end;

      { 标题 + 分类徽章 }
      titleX := chipR.Right + 14;
      SetFont(C, 10, True, clText);
      C.TextOut(titleX, chipR.Top + 2,
        ClipText(C, FItems[i].Title, r.Right - titleX - 12));
      if FItems[i].CategoryLabel <> '' then
      begin
        SetFont(C, 8, False, clDim);
        badgeW := C.TextWidth(FItems[i].CategoryLabel) + 14;
        badgeR := Rect(titleX, chipR.Top + 26, titleX + badgeW, chipR.Top + 44);
        if badgeR.Right < r.Right - 10 then
        begin
          C.Brush.Color := clPanel3;
          C.Pen.Color := clBorder;
          C.RoundRect(badgeR.Left, badgeR.Top, badgeR.Right, badgeR.Bottom, 7, 7);
          SetFont(C, 8, False, clDim);
          C.TextOut(badgeR.Left + 7, badgeR.Top + 3, FItems[i].CategoryLabel);
        end;
      end;

      { 摘要三行 }
      descTop := chipR.Bottom + 12;
      maxW := r.Right - r.Left - 32;
      SetFont(C, 9, False, clDim);
      WrapText(C, FItems[i].Summary, maxW, 3, lines);
      for j := 0 to lines.Count - 1 do
        C.TextOut(r.Left + 16, descTop + j * 17, ClipText(C, lines[j], maxW));

      { 底部：版本 · 下载 / 星标 · 安装状态 }
      SetFont(C, 8, False, clDim);
      foot := '';
      if TrimU(FItems[i].Version) <> '' then
        foot := 'v' + FItems[i].Version;
      { 下载和星标同时显示会把底栏挤爆（卡片只有半行高度），有下载就只显示下载 }
      if FItems[i].Downloads > 0 then
        foot := foot + Format('   下载 %.1f万', [FItems[i].Downloads / 10000])
      else if FItems[i].Stars > 0 then
        foot := foot + Format('   星标 %d', [FItems[i].Stars]);
      { 已安装页签里的卡片本身就是本地技能，状态直接用它自己的 CategoryLabel
        （已启用/已禁用）；市场页才需要拿名字去 FInstalled 里比对 }
      if FItems[i].Source = 'installed' then
        state := FItems[i].CategoryLabel
      else if (FInstalled <> nil) and
              (FInstalled.IndexOf(LowerCase(FItems[i].Slug)) >= 0) then
        state := Tr('已安装', 'installed')
      else
        state := Tr('未安装', 'not installed');
      C.TextOut(r.Left + 16, r.Bottom - 26, ClipText(C, foot, maxW - 88));
      SetFont(C, 8, False, clAccent);
      C.TextOut(r.Right - 16 - C.TextWidth(state), r.Bottom - 26, state);
    end;
  finally
    lines.Free;
  end;
end;

{ 只让一张卡片重画：整控件 Invalidate 会把所有卡片重画一遍，
   鼠标扫过时看起来就是「全部在闪」。 }
procedure TMarketGrid.RepaintCard(AIndex: Integer);
begin
  { 有双缓冲就够了：局部失效要靠 Windows.InvalidateRect，而 Windows 单元
     的类型和 LCL 撞（TPoint/TRect），不值当。整控件重绘由双缓冲兜底 }
  if (AIndex < 0) or (AIndex > High(FItems)) then
    Exit;
  Invalidate;
end;

procedure TMarketGrid.MouseMove(Shift: TShiftState; X, Y: Integer);
var
  h, old: Integer;
begin
  inherited MouseMove(Shift, X, Y);
  h := HitIndex(X, Y);
  if h <> FHover then
  begin
    old := FHover;
    FHover := h;
    RepaintCard(old);
    RepaintCard(h);
  end;
end;

procedure TMarketGrid.MouseLeave;
var
  old: Integer;
begin
  inherited MouseLeave;
  if FHover <> -1 then
  begin
    old := FHover;
    FHover := -1;
    RepaintCard(old);
  end;
end;

procedure TMarketGrid.MouseUp(Button: TMouseButton; Shift: TShiftState;
  X, Y: Integer);
var
  h: Integer;
begin
  inherited MouseUp(Button, Shift, X, Y);
  if Button <> mbLeft then
    Exit;
  h := HitIndex(X, Y);
  if h >= 0 then
  begin
    FSelected := h;
    Invalidate;
    if Assigned(FOnPick) then
      FOnPick(Self);
  end;
end;

procedure TMarketGrid.DblClick;
begin
  inherited DblClick;
  if (FSelected >= 0) and Assigned(FOnActivate) then
    FOnActivate(Self);
end;

{ 腾讯 SkillHub 的分类：接口按 category 参数过滤，取值是它自己的英文 key。
   这里只挑常用的几个 —— 侧栏放得下 6 个，多了排不下。 }
function TencentCats: TMarketCategoryArr;
begin
  SetLength(Result, 7);
  Result[0].Id := 'ai-agent';            Result[0].LabelText := Tr('AI 智能', 'AI');
  Result[1].Id := 'developer-tools';     Result[1].LabelText := Tr('开发工具', 'Dev tools');
  Result[2].Id := 'data-analysis';       Result[2].LabelText := Tr('数据分析', 'Data');
  Result[3].Id := 'content-creation';    Result[3].LabelText := Tr('内容创作', 'Content');
  Result[4].Id := 'business-ops';        Result[4].LabelText := Tr('商业运营', 'Business');
  Result[5].Id := 'education';           Result[5].LabelText := Tr('教育', 'Education');
  Result[6].Id := 'design-media';        Result[6].LabelText := Tr('设计多媒体', 'Design');
end;

{ ---------------- 窗口 ---------------- }

{ 新建技能：填名称/描述/正文，落成一个带 YAML frontmatter 的 SKILL.md }
type
  TNewSkillForm = class(TForm)
  private
    FStore: TSkillStore;
    FName, FVer, FDesc, FOS, FTags, FDeps, FEnv: TEdit;
    FPriority: TComboBox;
    FBody: TMemo;
    FMsg: TLabel;
    procedure DoOk(Sender: TObject);
    procedure DoCancel(Sender: TObject);
    function DoCreate: Boolean;
  public
    constructor CreateDlg(store: TSkillStore);
  end;

constructor TNewSkillForm.CreateDlg(store: TSkillStore);
begin
  inherited CreateNew(nil);
  FStore := store;
  Caption := Tr('新建技能', 'New skill');
  BorderStyle := bsDialog;
  Position := poScreenCenter;
  SetBounds(0, 0, 720, 560);
  StyleForm(Self);

  NewLabel(Self, Tr('新建技能', 'New skill'), 16, 12, clText);
  NewLabel(Self, Tr('名称与描述会写进 SKILL.md 的 frontmatter', 'Name and description go into SKILL.md'), 16, 34, clDim);

  NewLabel(Self, Tr('名称', 'Name'), 16, 66, clDim);
  FName := TEdit.Create(Self);
  FName.Parent := Self;
  FName.SetBounds(90, 84, 300, 26);
  StyleEdit(FName);

  NewLabel(Self, Tr('版本', 'Version'), 420, 66, clDim);
  FVer := TEdit.Create(Self);
  FVer.Parent := Self;
  FVer.SetBounds(470, 84, 220, 26);
  StyleEdit(FVer);
  FVer.Text := '1.0.0';

  NewLabel(Self, Tr('描述', 'Description'), 16, 118, clDim);
  FDesc := TEdit.Create(Self);
  FDesc.Parent := Self;
  FDesc.SetBounds(90, 136, 600, 26);
  StyleEdit(FDesc);

  NewLabel(Self, Tr('优先级', 'Priority'), 16, 170, clDim);
  FPriority := TComboBox.Create(Self);
  FPriority.Parent := Self;
  FPriority.SetBounds(90, 188, 130, 24);
  FPriority.Style := csDropDownList;
  StyleCombo(FPriority);
  FPriority.Items.Add('normal');
  FPriority.Items.Add('critical');
  FPriority.ItemIndex := 0;
  NewLabel(Self, Tr('critical 不受技能数量与总字数限制', 'critical is exempt from count/char limits'), 236, 192, clDim);

  NewLabel(Self, Tr('OS', 'OS'), 16, 222, clDim);
  FOS := TEdit.Create(Self);
  FOS.Parent := Self;
  FOS.SetBounds(90, 240, 240, 26);
  StyleEdit(FOS);
  FOS.Text := 'windows';

  NewLabel(Self, Tr('标签（逗号分隔）', 'Tags (comma)'), 350, 222, clDim);
  FTags := TEdit.Create(Self);
  FTags.Parent := Self;
  FTags.SetBounds(470, 240, 220, 26);
  StyleEdit(FTags);

  NewLabel(Self, Tr('依赖（逗号分隔）', 'Requires (comma)'), 16, 274, clDim);
  FDeps := TEdit.Create(Self);
  FDeps.Parent := Self;
  FDeps.SetBounds(90, 292, 600, 26);
  StyleEdit(FDeps);

  NewLabel(Self, Tr('环境变量（逗号分隔）', 'Env vars (comma)'), 16, 326, clDim);
  FEnv := TEdit.Create(Self);
  FEnv.Parent := Self;
  FEnv.SetBounds(90, 344, 600, 26);
  StyleEdit(FEnv);

  NewLabel(Self, Tr('SKILL.md 正文（Markdown）', 'SKILL.md body (Markdown)'), 16, 378, clDim);
  FBody := TMemo.Create(Self);
  FBody.Parent := Self;
  FBody.SetBounds(16, 398, 680, 110);
  FBody.ScrollBars := ssAutoVertical;
  StyleInput(FBody);
  FBody.Text := '# New Skill' + #13#10 + #13#10 +
    'Describe how and when the agent should use this skill.';

  FMsg := NewLabel(Self, '', 16, 516, clDim);
  NewButton(Self, Tr('确定', 'OK'), 480, 512, 100, 30, @DoOk);
  NewButton(Self, Tr('取消', 'Cancel'), 590, 512, 100, 30, @DoCancel);
end;

procedure TNewSkillForm.DoOk(Sender: TObject);
begin
  { 校验通过才关窗；失败时停在对话框里让用户改 }
  if DoCreate then
    ModalResult := mrOk;
end;

procedure TNewSkillForm.DoCancel(Sender: TObject);
begin
  ModalResult := mrCancel;
end;

{ 把表单落成 <skills>/<name>/SKILL.md }
function TNewSkillForm.DoCreate: Boolean;
var
  dir, md: string;
  fs: TFileStream;
  raw: UTF8String;
begin
  Result := False;
  if TrimU(FName.Text) = '' then
  begin
    FMsg.Caption := Tr('名称不能为空', 'Name is required');
    Exit;
  end;
  if FStore = nil then
  begin
    FMsg.Caption := Tr('技能目录不可用', 'Skills dir unavailable');
    Exit;
  end;
  dir := PathJoin(FStore.SkillsDir, TrimU(FName.Text));
  if DirExistsU(dir) then
  begin
    FMsg.Caption := Tr('同名技能已存在', 'A skill with that name already exists');
    Exit;
  end;
  if not EnsureDir(dir) then
  begin
    FMsg.Caption := Tr('创建目录失败：', 'Cannot create dir: ') + dir;
    Exit;
  end;

  { frontmatter：WZXP 的技能扫描只认 name / description / emoji / os / requires，
    其余字段原样保留，不认识的会被忽略，不影响加载 }
  md := '---' + #10 +
    'name: ' + TrimU(FName.Text) + #10 +
    'description: ' + TrimU(FDesc.Text) + #10 +
    'emoji: ' + '🧩' + #10;
  if TrimU(FOS.Text) <> '' then
    md := md + 'os: ' + TrimU(FOS.Text) + #10;
  if TrimU(FVer.Text) <> '' then
    md := md + 'version: ' + TrimU(FVer.Text) + #10;
  if FPriority.ItemIndex = 1 then
    md := md + 'priority: critical' + #10;
  if TrimU(FTags.Text) <> '' then
    md := md + 'tags: ' + TrimU(FTags.Text) + #10;
  if TrimU(FDeps.Text) <> '' then
    md := md + 'requires: ' + TrimU(FDeps.Text) + #10;
  if TrimU(FEnv.Text) <> '' then
    md := md + 'env: ' + TrimU(FEnv.Text) + #10;
  md := md + '---' + #10#10 + FBody.Text;

  if not WriteFileText(PathJoin(dir, 'SKILL.md'), md) then
  begin
    FMsg.Caption := Tr('写 SKILL.md 失败', 'Cannot write SKILL.md');
    Exit;
  end;
  { 先把目录建好再 Reload，列表里才立刻能看到 }
  FStore.Reload;
  Result := True;
end;

type
  TMarketForm = class(TForm)
  private
    FStore: TSkillStore;
    FAll: TMarketItemArr;
    FClawCursor: string;   // ClawHub 列表的游标（滚动加载用）
    FFiltered: TMarketItemArr;
    FPage, FPageCount: Integer;
    FCatId: string;
    { 当前来源自己的分类清单：ClawHub 用内置目录的七类，腾讯/ModelScope
      用各自接口的分类，切换来源时重建按钮 }
    FSourceCats: TMarketCategoryArr;
    { 来源：0 = ClawHub（本地目录 + 搜索），1 = 腾讯 SkillHub（服务端分页） }
    FSource: Integer;
    FTotal: Int64;             // 腾讯模式下的服务端总数
    FPageItems: TMarketItemArr; // 已加载的全部（滚动累加；选中/安装都从这里取）
    FAppending: Boolean;       // 正在追加，防重入
    FKeepScroll: Boolean;      // 追加引起的重排不要回顶部
    FScrollTimer: TTimer;
    FTabBar, FTopBar, FBottomBar, FPager: TPanel;
    { 两个页签：已安装 / 技能市场 }
    FTabInst, FTabMkt: TWxButton;
    FInstMode: Boolean;
    { 底部详情面板 }
    FDetail: TPanel;
    FDetailHead: TLabel;
    FDetailMeta: TLabel;   // 标题右边那串灰色说明
    FDetailMemo: TMemo;
    FBtnAct, FBtnDel, FBtnClose: TWxButton;
    FToolSearch, FToolReload, FToolDir, FToolNew: TWxButton;
    FSourceBox: TComboBox;
    FInstalled: TStringList;
    FSearch: TEdit;
    FCatBtns: array[0..7] of TWxButton;
    FSort: TComboBox;
    FScroll: TScrollBox;
    FGrid: TMarketGrid;
    FMsg: TLabel;
    FLblPage: TLabel;
    FPrev, FNext, FFirst, FLast: TWxButton;
    procedure DoSearch(Sender: TObject);
    procedure DoReload(Sender: TObject);
    procedure DoCatClick(Sender: TObject);
    procedure DoSortChange(Sender: TObject);
    procedure DoSourceChange(Sender: TObject);
    procedure DoTabInst(Sender: TObject);
    procedure DoTabMkt(Sender: TObject);
    procedure DoDetailAct(Sender: TObject);
    procedure DoDetailDel(Sender: TObject);
    procedure DoDetailClose(Sender: TObject);
    procedure DoScrollResize(Sender: TObject);
    procedure ResetScrollNow(Data: PtrInt);
    procedure DoDetailResize(Sender: TObject);
    procedure LayoutDetail;
    { 分类按钮按文字宽度排：英文分类（development / integrations）比
      写死的 72px 宽，固定宽度会让相邻按钮的边框互相压住 }
    procedure LayoutCatButtons;
    { 顶栏右侧的「来源 / 排序」下拉框贴右对齐（窗口窄时原来会被切掉半截） }
    procedure LayoutTopRight;
    procedure DoTopBarResize(Sender: TObject);
    procedure DoNewSkill(Sender: TObject);
    procedure RefreshInstalled;
    procedure ShowDetail;
    procedure ApplyMode;
    procedure DoPick(Sender: TObject);
    procedure DoInstall(Sender: TObject);
    procedure DoFirst(Sender: TObject);
    procedure DoScrollMore(Sender: TObject);
    procedure AppendNext;
    procedure UpdateLoadedHint;
    procedure DoLast(Sender: TObject);
    procedure DoPrev(Sender: TObject);
    procedure DoNext(Sender: TObject);
    procedure DoOpenDir(Sender: TObject);
    procedure DoKey(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure ApplyCategory;
    procedure RebuildCats;
    procedure FillPage;
    function SelectedItem: TMarketItem;
  public
    constructor CreateDlg(store: TSkillStore);
    destructor Destroy; override;
  end;

constructor TMarketForm.CreateDlg(store: TSkillStore);
var
  i, x: Integer;
  err: string;
  names: TStrArr;
begin
  inherited CreateNew(nil);
  FStore := store;
  FPage := 1;
  FCatId := '';
  FSource := 0;
  FTotal := 0;
  Caption := Tr('技能市场', 'Skill marketplace');
  BorderStyle := bsSizeable;
  Position := poScreenCenter;
  SetBounds(0, 0, 840, 660);
  StyleForm(Self);

  FInstalled := TStringList.Create;
  FInstalled.CaseSensitive := False;
  if FStore <> nil then
  begin
    names := FStore.ListNames;
    for i := 0 to High(names) do
      FInstalled.Add(LowerCase(names[i]));
  end;

  { 顶部一条：搜索 + 来源 + 排序。用 alTop 而不是绝对坐标，
    这样窗口最大化时它们留在顶上，下面的网格自动长高。 }
  FTopBar := TPanel.Create(Self);
  FTopBar.Parent := Self;
  FTopBar.Align := alTop;
  FTopBar.Height := 96;
  FTopBar.OnResize := @DoTopBarResize;
  FTopBar.BevelOuter := bvNone;
  FTopBar.Color := clBg;

  { 顶部页签行：已安装 / 技能市场 }
  FTabBar := TPanel.Create(Self);
  FTabBar.Parent := Self;
  FTabBar.Align := alTop;
  FTabBar.Height := 40;
  FTabBar.BevelOuter := bvNone;
  FTabBar.Color := clBg;
  FTabInst := NewButton(FTabBar, Tr('已安装', 'Installed'), 16, 6, 96, 28, @DoTabInst);
  FTabMkt := NewButton(FTabBar, Tr('技能市场', 'Marketplace'), 120, 6, 104, 28, @DoTabMkt);


  FSearch := TEdit.Create(FTopBar);
  FSearch.Parent := FTopBar;
  FSearch.SetBounds(16, 12, 340, 28);
  StyleEdit(FSearch);
  FSearch.TextHint := Tr('搜索技能市场…', 'Search the marketplace…');
  FSearch.OnKeyDown := @DoKey;
  FToolSearch := NewButton(FTopBar, Tr('搜索', 'Search'), 364, 11, 78, 30, @DoSearch);
  FToolReload := NewButton(FTopBar, Tr('刷新', 'Refresh'), 450, 11, 78, 30, @DoReload);
  FToolDir := NewButton(FTopBar, Tr('打开技能目录', 'Skills folder'), 536, 11, 124, 30, @DoOpenDir);
  FToolNew := NewButton(FTopBar, Tr('+ 新建技能', '+ New skill'), 668, 11, 120, 30, @DoNewSkill);

  { 来源选择：不同市场的数据量和字段都不一样，请求也走不同接口 }
  FSourceBox := TComboBox.Create(FTopBar);
  FSourceBox.Parent := FTopBar;
  FSourceBox.SetBounds(672, 14, 130, 24);
  FSourceBox.Style := csDropDownList;
  StyleCombo(FSourceBox);
  FSourceBox.Items.Add('ClawHub');
  FSourceBox.Items.Add(Tr('腾讯 SkillHub', 'Tencent SkillHub'));
  FSourceBox.Items.Add('ModelScope');
  FSourceBox.ItemIndex := 0;
  FSourceBox.OnChange := @DoSourceChange;

  { 分类按钮行 + 排序 }
  x := 16;
  FCatBtns[0] := NewButton(FTopBar, Tr('全部分类', 'All'), x, 52, 72, 28, @DoCatClick);
  FCatBtns[0].Tag := 0;
  FCatBtns[0].Checked := True;
  x := x + 76;
  for i := 0 to 6 do
  begin
    FCatBtns[i + 1] := NewButton(FTopBar, '', x, 52, 72, 28, @DoCatClick);
    FCatBtns[i + 1].Tag := i + 1;
    x := x + 76;
  end;

  FSort := TComboBox.Create(FTopBar);
  FSort.Parent := FTopBar;
  FSort.SetBounds(672, 54, 130, 24);
  FSort.Style := csDropDownList;
  StyleCombo(FSort);
  FSort.Items.Add(Tr('综合评分', 'Score'));
  FSort.Items.Add(Tr('下载最多', 'Downloads'));
  FSort.Items.Add(Tr('最近更新', 'Updated'));
  FSort.ItemIndex := 0;
  FSort.OnChange := @DoSortChange;

  { 详情面板：贴着底部，选中卡片后显示。放在分页栏之上（先创建的在更下面） }
  FDetail := TPanel.Create(Self);
  FDetail.Parent := Self;
  FDetail.Align := alBottom;
  FDetail.Height := 268;
  FDetail.Constraints.MinHeight := 268;
  FDetail.BevelOuter := bvNone;
  FDetail.Color := clPanel;

  FDetailHead := NewLabel(FDetail, Tr('技能详情', 'Skill details'), 16, 10, clText);
  FDetailMeta := NewLabel(FDetail, '', 200, 10, clDim);
  FDetailMemo := TMemo.Create(FDetail);
  FDetailMemo.Parent := FDetail;
  FDetailMemo.SetBounds(16, 72, 700, 186);
  FDetailMemo.ReadOnly := True;
  { 顺序有讲究：先 ssNone 把换行设上，再开竖条。反过来 LCL 会把
    WordWrap 重置掉，长行就一直往右延伸、被框边裁掉 }
  FDetailMemo.ScrollBars := ssNone;
  FDetailMemo.WordWrap := True;
  FDetailMemo.ScrollBars := ssAutoVertical;
  StyleInput(FDetailMemo);
  FDetailMemo.Anchors := [akLeft, akTop, akRight, akBottom];
  FDetailMemo.Text := Tr('在下面点一张卡片，这里显示它的详情。',
    'Click a card below to see its details.');

  { 按钮排在标题下面一行、靠左 —— 和参考图一致（放右边会被 akRight 甩到窗口边缘） }
  FBtnAct := NewButton(FDetail, Tr('安装', 'Install'), 16, 36, 92, 28, @DoDetailAct);
  FBtnDel := NewButton(FDetail, Tr('卸载', 'Uninstall'), 116, 36, 92, 28, @DoDetailDel);
  FBtnClose := NewButton(FDetail, Tr('收起', 'Collapse'), 216, 36, 92, 28, @DoDetailClose);

  { 底部一条：状态 + 分页 }
  FBottomBar := TPanel.Create(Self);
  FBottomBar.Parent := Self;
  FBottomBar.Align := alBottom;
  FBottomBar.Height := 46;
  FBottomBar.BevelOuter := bvNone;
  FBottomBar.Color := clBg;

  { 分页文字放最左、限宽；操作反馈挤在它右边；右侧 336 归分页按钮。
     三块加起来 16+300+180=496 < 520，不会互相压住 }
  FLblPage := NewLabel(FBottomBar, '', 16, 14, clDim);
  FMsg := NewLabel(FBottomBar, '', 320, 14, clDim);
  FLblPage.AutoSize := False;
  FLblPage.Width := 280;
  FMsg.AutoSize := False;
  { 118 装不下「已安装「某技能」」，尾巴会被切掉；这里给到 320 }
  FMsg.Width := 320;

  { 右侧放一个 alRight 子面板装三个按钮：窗口最大化后仍贴着右下，
     比用 Anchors 算偏移稳（alBottom 容器里算偏移容易跑到奇怪的位置） }
  FPager := TPanel.Create(FBottomBar);
  FPager.Parent := FBottomBar;
  FPager.Align := alRight;
  FPager.Width := 430;
  FPager.BevelOuter := bvNone;
  FPager.Color := clBg;

  { 翻页改成滚动加载后，这几个按钮用不上了；留着只是为了少改一处布局，
     构造末尾统一隐藏（见 ApplyMode 之后的 Visible := False） }
  FFirst := NewButton(FPager, Tr('首页', 'First'), 0, 9, 64, 28, @DoFirst);
  FPrev := NewButton(FPager, Tr('上一页', 'Prev'), 68, 9, 76, 28, @DoPrev);
  FNext := NewButton(FPager, Tr('下一页', 'Next'), 148, 9, 76, 28, @DoNext);
  FLast := NewButton(FPager, Tr('末页', 'Last'), 228, 9, 64, 28, @DoLast);

  { 中间：滚动框填满剩余空间（窗口拉大/最大化时自动变宽变高） }
  FScroll := TScrollBox.Create(Self);
  FScroll.Parent := Self;
  FScroll.Align := alClient;
  FScroll.BorderStyle := bsNone;
  FScroll.Color := clBg;
  FScroll.HorzScrollBar.Visible := False;
  FScroll.BorderSpacing.Left := 8;
  FScroll.BorderSpacing.Right := 8;
  { 底部留一点空：否则滚到末尾时最后一行卡片正好被详情面板切一半，
    看着像被盖住了 }
  FScroll.BorderSpacing.Bottom := 10;
  StyleScrollBox(FScroll);

  FGrid := TMarketGrid.Create(FScroll);
  FGrid.Parent := FScroll;
  FGrid.SetBounds(0, 0, 800, 470);
  { 宽度跟随滚动框（UpdateHeight 里做了判等，不会来回触发 Resize 死循环） }
  FGrid.Anchors := [akLeft, akTop, akRight];
  FGrid.OnPick := @DoPick;
  FGrid.OnActivate := @DoInstall;
  FScroll.OnResize := @DoScrollResize;
  { LCL 的 TScrollBox / TScrollBar 没有「滚动位置变了」这个事件（OnScroll
    的签名是 ScrollCode 那套），用定时器轮询位置最省事，300ms 一次开销可忽略 }
  FScrollTimer := TTimer.Create(Self);
  FScrollTimer.Interval := 300;
  FScrollTimer.OnTimer := @DoScrollMore;
  FScrollTimer.Enabled := True;
  FDetail.OnResize := @DoDetailResize;


  { 不再内置离线目录：打开时直接拉 ClawHub 的在线列表（游标分页），
    拿不到就空着让用户自己搜，总比拿一份会过期的快照冒充「全库」好 }
  if not MarketListClawHub('', 24, FAll, FClawCursor, err) then
  begin
    FMsg.Caption := Tr('ClawHub 列表拉取失败：', 'Cannot load ClawHub list: ') + err;
    SetLength(FAll, 0);
  end;
  FInstMode := False;
  ApplyMode;
  LayoutTopRight;
  ApplyCategory;
  { 所有控件都建完再定一次详情面板高度：中间插进来的 alClient 会让
     alBottom 的高度在重排时被挤回去 }
  FDetail.Height := 268;
  LayoutDetail;
  { 调试：WXD_MARKET_SRC=1/2 直接切到腾讯 / ModelScope，方便截图核对分类 }
  if GetEnvironmentVariable('WXD_MARKET_SRC') <> '' then
  begin
    FSourceBox.ItemIndex := StrToIntDef(GetEnvironmentVariable('WXD_MARKET_SRC'), 0);
    { 显式设 FSource：ComboBox 赋值可能只触发了 OnChange，
      这里再兜一层，避免它停在旧值上 }
    FSource := FSourceBox.ItemIndex;
    DoSourceChange(nil);
  end;
  { 滚动加载取代了按钮翻页：整条分页按钮收起来，只留左下角的「已加载 x / 共 y」 }
  FPager.Visible := False;
  { 默认收起：放在构造最后几行，免得中间的布局动作又把它顶出来 }
  FDetail.Visible := False;
  { 调试：最后再选中第一张，这样能看到详情面板（正式使用时用户点卡片才展开） }
  if GetEnvironmentVariable('WXD_MARKET_PICK') <> '' then
    FGrid.SelectFirst;
end;

destructor TMarketForm.Destroy;
begin
  FInstalled.Free;
  inherited Destroy;
end;

function TMarketForm.SelectedItem: TMarketItem;
var
  idx: Integer;
begin
  FillChar(Result, SizeOf(Result), 0);
  idx := FGrid.ItemIndex;
  if (idx < 0) or (idx > High(FPageItems)) then
    Exit;
  Result := FPageItems[idx];
end;

procedure TMarketForm.RebuildCats;
var
  i: Integer;
begin
  if FInstMode then
  begin
    for i := 0 to High(FCatBtns) do
      if FCatBtns[i] <> nil then
        FCatBtns[i].Visible := False;
    Exit;
  end;

  { ClawHub（内置目录）用固定的七个分类；腾讯换它自己的；ModelScope 的
    分类从返回结果里现收（它没有稳定的分类字典） }
  { 三个来源都没有稳定的分类字典，统一从「当前已加载的条目」里现收 }
  if FSource = 1 then
    FSourceCats := TencentCats;

  { 0 号是「全部分类」，后面最多摆 6 个 }
  if FCatBtns[0] <> nil then
  begin
    FCatBtns[0].Caption := Tr('全部分类', 'All');
    FCatBtns[0].Tag := 0;
    FCatBtns[0].Visible := True;
    FCatBtns[0].Checked := FCatId = '';
  end;
  for i := 1 to High(FCatBtns) do
  begin
    if FCatBtns[i] = nil then
      Continue;
    if i - 1 < Length(FSourceCats) then
    begin
      FCatBtns[i].Caption := FSourceCats[i - 1].LabelText;
      FCatBtns[i].Tag := i;
      FCatBtns[i].Visible := True;
      FCatBtns[i].Checked := FCatId = FSourceCats[i - 1].Id;
    end
    else
      FCatBtns[i].Visible := False;
  end;
  LayoutCatButtons;
end;

procedure TMarketForm.DoTopBarResize(Sender: TObject);
begin
  LayoutTopRight;
end;

procedure TMarketForm.LayoutTopRight;
begin
  if FSourceBox <> nil then
    FSourceBox.Left := FTopBar.ClientWidth - FSourceBox.Width - 12;
  if FSort <> nil then
    FSort.Left := FTopBar.ClientWidth - FSort.Width - 12;
end;

procedure TMarketForm.LayoutCatButtons;
var
  i, x, w, room: Integer;
begin
  { 右侧排序框先落位，按钮才知道还剩多少横向空间 }
  LayoutTopRight;
  x := 16;
  for i := 0 to High(FCatBtns) do
  begin
    if (FCatBtns[i] = nil) or (not FCatBtns[i].Visible) then
      Continue;
    { 用按钮自己的画布量：临时位图上按 9pt 量，在 150% 缩放下会低估，
      按钮做窄、文字压到隔壁去（英文 key 时尤其明显） }
    w := FCatBtns[i].Canvas.TextWidth(FCatBtns[i].Caption) + 26;
    if w < 64 then
      w := 64;
    if FSort <> nil then
    begin
      room := FSort.Left - 10 - x;
      if room < 48 then
      begin
        FCatBtns[i].Visible := False;
        Continue;
      end;
      if w > room then
        w := room;
    end;
    FCatBtns[i].SetBounds(x, 52, w, 28);
    Inc(x, w + 8);
  end;
end;

procedure TMarketForm.ApplyCategory;
var
  i, n, k: Integer;
  dup: Boolean;
begin
  SetLength(FFiltered, 0);
  n := 0;
  for i := 0 to High(FAll) do
  begin
    if (FCatId <> '') and (FAll[i].Category <> FCatId) then
      Continue;
    SetLength(FFiltered, n + 1);
    FFiltered[n] := FAll[i];
    Inc(n);
  end;
  { ClawHub 的分类也从结果里现收（列表接口给的是 security / other 这类 key），
     否则只有「全部分类」一个按钮 }
  if (FSource = 0) and (FCatId = '') then
  begin
    SetLength(FSourceCats, 0);
    for i := 0 to High(FAll) do
    begin
      if (FAll[i].Category = '') or (Length(FSourceCats) >= 6) then
        Continue;
      dup := False;
      for k := 0 to High(FSourceCats) do
        if SameText(FSourceCats[k].Id, FAll[i].Category) then
        begin
          dup := True;
          Break;
        end;
      if dup then
        Continue;
      SetLength(FSourceCats, Length(FSourceCats) + 1);
      FSourceCats[High(FSourceCats)].Id := FAll[i].Category;
      { 先按 key 查本地化名；认不出再用接口给的 label }
      FSourceCats[High(FSourceCats)].LabelText := MarketCatLabel(FAll[i].Category);
    end;
    RebuildCats;
  end;
  SortMarketItems(FFiltered, 'score');
  FPage := 1;
  FillPage;
end;

procedure TMarketForm.FillPage;
var
  i, from_, to_, pages: Integer;
  pageItems: TMarketItemArr;
  err: string;
  ok, dup: Boolean;
  k: Integer;
begin
  { 腾讯 / ModelScope：服务端分页，每页都发一次请求 }
  if (FSource = 1) or (FSource = 2) then
  begin
    if FSource = 1 then
      FMsg.Caption := Tr('正在加载腾讯 SkillHub…', 'Loading Tencent SkillHub…')
    else
      FMsg.Caption := Tr('正在加载 ModelScope…', 'Loading ModelScope…');
    FMsg.Update;
    Screen.Cursor := crHourGlass;
    try
      if FSource = 1 then
        ok := MarketListTencent(FSearch.Text, FCatId, FPage, perPage, pageItems, FTotal, err)
      else
        ok := MarketListModelScope(FSearch.Text, FCatId, FPage, perPage, pageItems, FTotal, err);
      if not ok then
      begin
        FMsg.Caption := Tr('加载失败：', 'Load failed: ') + err;
        FGrid.SetItems(pageItems, FInstalled);
        FLblPage.Caption := '';
        FPrev.Enabled := False;
        FNext.Enabled := False;
        Exit;
      end;
    finally
      Screen.Cursor := crDefault;
    end;
    { ModelScope 没有稳定的分类字典：从返回的条目里现收，去重后最多 6 个 }
    if (FSource = 2) and (FCatId = '') then
    begin
      SetLength(FSourceCats, 0);
      for i := 0 to High(pageItems) do
      begin
        if (pageItems[i].Category = '') or (pageItems[i].CategoryLabel = '') then
          Continue;
        if Length(FSourceCats) >= 6 then
          Break;
        { 整表查重：同分类的条目是散着来的，只比最后一项会收集出重复按钮 }
        dup := False;
        for k := 0 to High(FSourceCats) do
          if SameText(FSourceCats[k].Id, pageItems[i].Category) then
          begin
            dup := True;
            Break;
          end;
        if dup then
          Continue;
        SetLength(FSourceCats, Length(FSourceCats) + 1);
        FSourceCats[High(FSourceCats)].Id := pageItems[i].Category;
        { 接口给的 label 可能是中文：过一遍映射，英文界面下才不会是中文按钮 }
        FSourceCats[High(FSourceCats)].LabelText := MarketCatLabel(pageItems[i].CategoryLabel);
        if FSourceCats[High(FSourceCats)].LabelText = '' then
          FSourceCats[High(FSourceCats)].LabelText := MarketCatLabel(pageItems[i].Category);
      end;
      RebuildCats;
    end;
    pages := (FTotal + perPage - 1) div perPage;
    FPage := 1;
    FPageItems := pageItems;
    FGrid.SetItems(FPageItems, FInstalled);
    FPageCount := pages;
    UpdateLoadedHint;
    if FScroll <> nil then
      if not FKeepScroll then
        if not FKeepScroll then
      Application.QueueAsyncCall(@ResetScrollNow, 0);
    if FSource = 1 then
      FMsg.Caption := Tr('腾讯 SkillHub', 'Tencent SkillHub')
    else
      FMsg.Caption := 'ModelScope';
    Exit;
  end;

  { ClawHub：本地目录本来就只有一百多条，一次全给 —— 网格做了虚拟化绘制，
     一百多张卡片也不会卡，滚动直接见底，不需要再「加载更多」 }
  from_ := 0;
  to_ := High(FFiltered);
  SetLength(pageItems, 0);
  if to_ >= from_ then
    for i := from_ to to_ do
    begin
      SetLength(pageItems, Length(pageItems) + 1);
      pageItems[High(pageItems)] := FFiltered[i];
    end;

  FPage := 1;
  FPageCount := 1;
  FPageItems := pageItems;
  FGrid.SetItems(FPageItems, FInstalled);
  UpdateLoadedHint;
  { 重新加载要回到顶部，否则残留的滚动位置会把第一行卡片切掉一半 }
  if FScroll <> nil then
    if not FKeepScroll then
      Application.QueueAsyncCall(@ResetScrollNow, 0);
end;

procedure TMarketForm.UpdateLoadedHint;
begin
  if FInstMode then
  begin
    FLblPage.Caption := Format(Tr('已加载 %d 个已安装技能', '%d installed'),
      [Length(FPageItems)]);
    Exit;
  end;
  if FPageCount <= 1 then
    FLblPage.Caption := Format(Tr('共 %d 个', '%d total'), [Length(FPageItems)])
  else if FPage >= FPageCount then
    FLblPage.Caption := Format(Tr('已加载全部 %d / %d', 'all %d / %d loaded'),
      [Length(FPageItems), FTotal])
  else
    FLblPage.Caption := Format(Tr('已加载 %d / 共 %d · 继续滚动看更多',
      '%d / %d loaded · scroll for more'), [Length(FPageItems), FTotal]);
end;

{ 滚动到底部时追加下一批（腾讯 / ModelScope 是服务端分页） }
procedure TMarketForm.AppendNext;
var
  pageItems, more: TMarketItemArr;
  err, newCursor: string;
  ok: Boolean;
  i, n: Integer;
begin
  if FAppending or FInstMode then
    Exit;

  { ClawHub：走游标。搜索状态下它只给一批（search 接口不分页），不追加 }
  if FSource = 0 then
  begin
    if (TrimU(FSearch.Text) <> '') or (FClawCursor = '') then
      Exit;
    FAppending := True;
    FKeepScroll := True;      // 追加是「接着往下看」，不能把滚动条拉回顶部
    try
      if not MarketListClawHub(FClawCursor, 24, more, newCursor, err) then
      begin
        FMsg.Caption := Tr('加载更多失败：', 'Load more failed: ') + err;
        Exit;
      end;
      n := Length(FAll);
      SetLength(FAll, n + Length(more));
      for i := 0 to High(more) do
        FAll[n + i] := more[i];
      FClawCursor := newCursor;
      ApplyCategory;      // 重新过滤 + 交给网格（FKeepScroll 让它别回顶部）
      FMsg.Caption := Format(Tr('已加载 %d 个', '%d loaded'), [Length(FAll)]);
    finally
      FKeepScroll := False;
      FAppending := False;
    end;
    Exit;
  end;

  if (FPageCount <= 0) or (FPage >= FPageCount) then
    Exit;
  FAppending := True;
  try
    Inc(FPage);
    if FSource = 1 then
      ok := MarketListTencent(FSearch.Text, FCatId, FPage, perPage, pageItems, FTotal, err)
    else
      ok := MarketListModelScope(FSearch.Text, FCatId, FPage, perPage, pageItems, FTotal, err);
    if not ok then
    begin
      Dec(FPage);
      FMsg.Caption := Tr('加载更多失败：', 'Load more failed: ') + err;
      Exit;
    end;
    { 追加到已加载列表，再整体交给网格（网格会自己长高） }
    n := Length(FPageItems);
    SetLength(FPageItems, n + Length(pageItems));
    for i := 0 to High(pageItems) do
      FPageItems[n + i] := pageItems[i];
    FGrid.SetItems(FPageItems, FInstalled);
    UpdateLoadedHint;
  finally
    FAppending := False;
  end;
end;

{ 滚到距底部 200px 以内就预取下一批 }
procedure TMarketForm.DoScrollMore(Sender: TObject);
begin
  if (FScroll = nil) or (FAppending) then
    Exit;
  if FScroll.VertScrollBar.Position + FScroll.ClientHeight >=
     FScroll.VertScrollBar.Range - 200 then
    AppendNext;
end;

procedure TMarketForm.ApplyMode;
var
  i: Integer;
begin
  { 页签选中态 }
  FTabInst.Checked := FInstMode;
  FTabMkt.Checked := not FInstMode;

  { 市场才有的东西：来源、分类、排序、分页。分类按钮按来源重建 ——
     三个市场的分类体系各不相同，不能共用一套 }
  FSourceBox.Visible := not FInstMode;
  FSort.Visible := not FInstMode;
  RebuildCats;
  FBottomBar.Visible := True;
  FToolSearch.Visible := not FInstMode;
  FToolReload.Visible := not FInstMode;
  FToolDir.Visible := True;
  FToolNew.Visible := FInstMode;

  { 详情面板的按钮：市场 = 安装 / 卸载；已安装 = 启用停用 / 卸载 }
  if FInstMode then
    FBtnAct.Caption := Tr('启用/停用', 'Enable/Disable')
  else
    FBtnAct.Caption := Tr('安装', 'Install');
  FBtnDel.Caption := Tr('卸载', 'Uninstall');

  if FInstMode then
  begin
    FSearch.TextHint := Tr('搜索已安装技能…', 'Search installed skills…');
    RefreshInstalled;
    FDetailHead.Caption := Tr('技能详情（已安装）', 'Installed skill');
  end
  else
  begin
    FInstMode := False;
    FSearch.TextHint := Tr('搜索技能市场…', 'Search the marketplace…');
    FDetailHead.Caption := Tr('技能详情（市场）', 'Marketplace skill');
    if FSource = 1 then
      FillPage
    else
      ApplyCategory;
  end;
end;

{ 已安装：把技能目录扫出来的条目铺成卡片（描述 + 启用状态） }
procedure TMarketForm.RefreshInstalled;
var
  list: TSkillEntryArr;
  items: TMarketItemArr;
  i: Integer;
begin
  if FStore = nil then
    Exit;
  FStore.Reload;
  list := FStore.List;
  SetLength(items, Length(list));
  for i := 0 to High(list) do
  begin
    FillChar(items[i], SizeOf(items[i]), 0);
    items[i].Slug := list[i].Name;
    items[i].Title := list[i].Name;
    items[i].Summary := list[i].Description;
    items[i].Category := '';
    items[i].CategoryLabel := IfThenStr(list[i].Enabled,
      Tr('已启用', 'enabled'), Tr('已禁用', 'disabled'));
    items[i].Version := '';
    items[i].Homepage := list[i].Path;
    items[i].Source := 'installed';
  end;
  SortMarketItems(items, 'name');
  FPageItems := items;
  FGrid.SetItems(items, nil);
  UpdateLoadedHint;
end;

procedure TMarketForm.ShowDetail;
var
  it: TMarketItem;
  st, body: string;
  ent: TSkillEntry;
  i: Integer;
  found: Boolean;
begin
  { 底栏那条「详情已收起」只在点收起时成立；一旦重新选中卡片就该消失，
    否则会一直挂着，跟眼前展开的面板自相矛盾 }
  FMsg.Caption := '';
  it := SelectedItem;
  if it.Slug = '' then
  begin
    FDetailMemo.Lines.Clear;
    FBtnAct.Visible := False;
    FBtnDel.Visible := False;
    Exit;
  end;

  { 按钮跟着条目状态走：没装的不该出现「卸载」，装过的也不必再「安装」 }
  if it.Source = 'installed' then
  begin
    FBtnAct.Visible := True;      // 已安装页签：启用/停用
    FBtnDel.Visible := True;
  end
  else if (FInstalled <> nil) and
          (FInstalled.IndexOf(LowerCase(it.Slug)) >= 0) then
  begin
    FBtnAct.Visible := False;     // 已装：只给「卸载」
    FBtnDel.Visible := True;
  end
  else
  begin
    FBtnAct.Visible := True;      // 未装：只给「安装」
    FBtnDel.Visible := False;
  end;

  if it.Source = 'installed' then
  begin
    FDetailMeta.Caption := Format(Tr('本地技能目录 · 共 %d 个 · 已安装',
      'local skills · %d total · installed'), [Length(FPageItems)]);
    { 从 store 里找回这一条，拿路径和启用状态 }
    found := False;
    if FStore <> nil then
      for i := 0 to High(FStore.List) do
        if SameText(FStore.List[i].Name, it.Slug) then
        begin
          ent := FStore.List[i];
          found := True;
          Break;
        end;
    FDetailMemo.Lines.BeginUpdate;
    try
      FDetailMemo.Lines.Clear;
      FDetailMemo.Lines.Add('=== ' + Tr('基本信息', 'Basic') + ' ===');
      FDetailMemo.Lines.Add(Tr('名称: ', 'Name: ') + it.Title);
      FDetailMemo.Lines.Add(Tr('描述: ', 'Description: ') + it.Summary);
      if found then
      begin
        FDetailMemo.Lines.Add(Tr('路径: ', 'Path: ') + ent.Path);
        FDetailMemo.Lines.Add(Tr('状态: ', 'State: ') +
          IfThenStr(ent.Enabled, Tr('已启用', 'enabled'), Tr('已禁用', 'disabled')));
        if ent.Requires <> '' then
          FDetailMemo.Lines.Add(Tr('依赖: ', 'Requires: ') + ent.Requires);
        { 正文：本地技能直接读 SKILL.md，不用点开文件就能看清它做什么 }
        if (ent.Path <> '') and FileExistsU(ent.Path) then
        begin
          body := ReadFileText(ent.Path);
          if TrimU(body) <> '' then
          begin
            FDetailMemo.Lines.Add('');
            FDetailMemo.Lines.Add('=== ' + Tr('技能正文（SKILL.md）', 'SKILL.md') + ' ===');
            if Length(body) > 6000 then
              body := Copy(body, 1, 6000) + sLineBreak + Tr('…（已截断）', '...(truncated)');
            FDetailMemo.Lines.Add(body);
          end;
        end;
      end;
    finally
      FDetailMemo.Lines.EndUpdate;
    end;
    Exit;
  end;

  { 市场条目 }
  if it.Source = 'tencent' then
    FDetailMeta.Caption := Format(Tr('腾讯 SkillHub · 共 %d 个 · 在线数据',
      'Tencent SkillHub · %d total · online'), [FTotal])
  else if it.Source = 'modelscope' then
    FDetailMeta.Caption := Format(Tr('ModelScope · 共 %d 个 · 在线数据',
      'ModelScope · %d total · online'), [FTotal])
  else
    FDetailMeta.Caption := Format(Tr('ClawHub · 共 %d 个 · %s',
      'ClawHub · %d total · %s'), [Length(FAll),
      Tr('在线列表', 'online list')]);
  if (FInstalled <> nil) and (FInstalled.IndexOf(LowerCase(it.Slug)) >= 0) then
    st := Tr('已安装', 'installed')
  else
    st := Tr('未安装', 'not installed');
  FDetailMemo.Lines.BeginUpdate;
  try
    FDetailMemo.Lines.Clear;
    FDetailMemo.Lines.Add(Tr('名称: ', 'Name: ') + it.Title);
    FDetailMemo.Lines.Add(Tr('作者: ', 'Author: ') + it.Owner);
    FDetailMemo.Lines.Add(Tr('来源: ', 'Source: ') + it.Source);
    FDetailMemo.Lines.Add(Tr('版本: ', 'Version: ') + it.Version);
    FDetailMemo.Lines.Add(Format(Tr('下载: %d    星标: %d', 'Downloads: %d    Stars: %d'),
      [it.Downloads, it.Stars]));
    FDetailMemo.Lines.Add(Tr('状态: ', 'Status: ') + st);
    FDetailMemo.Lines.Add(Tr('分类: ', 'Category: ') + it.CategoryLabel);
    { 卡片上只显示三行摘要，这里把完整介绍摊开 }
    FDetailMemo.Lines.Add('=== ' + Tr('简介', 'Description') + ' ===');
    if TrimU(it.Summary) <> '' then
      FDetailMemo.Lines.Add(it.Summary)
    else
      FDetailMemo.Lines.Add(Tr('（这个条目没有简介）', '(no description)'));
    { 详情加载完把滚动条拉回开头：换条目时停在上一段的位置会看漏 }
    FDetailMemo.SelStart := 0;
    FDetailMemo.SelLength := 0;
    if it.Homepage <> '' then
    begin
      FDetailMemo.Lines.Add('');
      FDetailMemo.Lines.Add(Tr('主页: ', 'Homepage: ') + it.Homepage);
    end;
  finally
    FDetailMemo.Lines.EndUpdate;
  end;
end;

procedure TMarketForm.DoTabInst(Sender: TObject);
begin
  FInstMode := True;
  ApplyMode;
end;

procedure TMarketForm.DoTabMkt(Sender: TObject);
begin
  FInstMode := False;
  ApplyMode;
end;

{ 详情面板主按钮：市场 = 安装；已安装 = 启用/停用 }
procedure TMarketForm.DoDetailAct(Sender: TObject);
var
  it: TMarketItem;
  list: TSkillEntryArr;
  i: Integer;
begin
  if not FInstMode then
  begin
    DoInstall(nil);
    Exit;
  end;
  it := SelectedItem;
  if (it.Slug = '') or (FStore = nil) then
    Exit;
  list := FStore.List;
  for i := 0 to High(list) do
    if SameText(list[i].Name, it.Slug) then
    begin
      FStore.Toggle(list[i].Name, not list[i].Enabled);
      RefreshInstalled;
      Exit;
    end;
end;

{ 卸载：只有「已安装」的条目才有意义。删目录前问一句。 }
procedure TMarketForm.DoDetailDel(Sender: TObject);
var
  it: TMarketItem;
  err: string;
  i: Integer;
begin
  it := SelectedItem;
  if (it.Slug = '') or (FStore = nil) then
  begin
    FMsg.Caption := Tr('先选一个技能', 'Pick a skill first');
    Exit;
  end;
  { 没装的技能不该走到这里（按钮已隐藏），但双击之类的路径也要拦住 }
  if (it.Source <> 'installed') and
     ((FInstalled = nil) or (FInstalled.IndexOf(LowerCase(it.Slug)) < 0)) then
  begin
    FMsg.Caption := Tr('这个技能还没安装', 'This skill is not installed');
    Exit;
  end;
  if MessageDlg(Tr('卸载这个技能？', 'Uninstall this skill?'),
    Format(Tr('「%s」的目录会被整个删掉，不能撤销。', '"%s" will be deleted.'),
      [it.Title]), mtConfirmation, [mbYes, mbNo], 0) <> mrYes then
    Exit;
  if FStore.Remove(it.Slug, err) then
  begin
    FDetailMemo.Lines.Clear;
    FMsg.Caption := Tr('已卸载', 'Uninstalled');
    if FInstMode then
      RefreshInstalled
    else
    begin
      FInstalled.Clear;
      if FStore <> nil then
        for i := 0 to High(FStore.ListNames) do
          FInstalled.Add(LowerCase(FStore.ListNames[i]));
      FillPage;
    end;
  end
  else
    FMsg.Caption := Tr('卸载失败：', 'Uninstall failed: ') + err;
end;

procedure TMarketForm.DoNewSkill(Sender: TObject);
var
  dlg: TNewSkillForm;
  i: Integer;
begin
  if FStore = nil then
    Exit;
  dlg := TNewSkillForm.CreateDlg(FStore);
  try
    if dlg.ShowModal = mrOk then
    begin
      if dlg.DoCreate then
      begin
        FInstalled.Clear;
        for i := 0 to High(FStore.ListNames) do
          FInstalled.Add(LowerCase(FStore.ListNames[i]));
        RefreshInstalled;
        FMsg.Caption := Tr('已创建', 'Created');
      end;
    end;
  finally
    dlg.Free;
  end;
end;

procedure TMarketForm.LayoutDetail;
begin
  if (FDetail = nil) or (FDetailMemo = nil) then
    Exit;
  if FDetail.ClientWidth > 64 then
    if FDetailMemo.Width <> FDetail.ClientWidth - 32 then
      FDetailMemo.Width := FDetail.ClientWidth - 32;
  { 宽度一变，换行点就变了；这里再确认一次，避免某些 LCL 版本把
    WordWrap 在 Width 赋值后悄悄复位 }
  if not FDetailMemo.WordWrap then
    FDetailMemo.WordWrap := True;
end;

procedure TMarketForm.DoDetailResize(Sender: TObject);
begin
  LayoutDetail;
end;

procedure TMarketForm.ResetScrollNow(Data: PtrInt);
begin
  { 必须等布局跑完再归零：SetItems 之后立刻设 Position，滚动条的 Range
    还是旧值，会被 LCL 夹到中间 —— 表现就是「第一行卡片被切掉一半」。
    一轮消息有时还不够（改高度 → 重排 → 更新 Range 是分几步来的），
    所以没归零就再排一轮，最多三次，避免死循环。 }
  if FScroll = nil then
    Exit;
  FScroll.VertScrollBar.Position := 0;
  if (FScroll.VertScrollBar.Position <> 0) and (Data < 3) then
    Application.QueueAsyncCall(@ResetScrollNow, Data + 1);
end;

procedure TMarketForm.DoScrollResize(Sender: TObject);
begin
  { 垂直滚动条出现时客户区变窄，而网格宽度是 Anchors 算出来的，
     会比客户区宽一条滚动条 —— 最右列卡片就被压在条下面。
     这里强制跟随客户区宽度，卡片右边缘始终留出 cardPad 的空隙。 }
  if (FGrid <> nil) and (FScroll <> nil) then
    if FGrid.Width <> FScroll.ClientWidth then
      FGrid.Width := FScroll.ClientWidth;
end;

procedure TMarketForm.DoDetailClose(Sender: TObject);
begin
  FDetail.Visible := False;
  FMsg.Caption := Tr('详情已收起', 'Details collapsed');
end;

procedure TMarketForm.DoSourceChange(Sender: TObject);
begin
  FSource := FSourceBox.ItemIndex;
  FPage := 1;
  FSearch.Text := '';
  { 换来源等于换了一套分类：清掉选中项，再按新来源重建按钮。
     三个市场的分类体系各不相同（ClawHub 内置七类 / 腾讯自己的 key /
     ModelScope 从结果现收），不能共用一套 }
  FCatId := '';
  SetLength(FSourceCats, 0);
  FSort.Visible := not FInstMode;
  RebuildCats;
  if (FSource = 1) or (FSource = 2) then
    FillPage
  else
  begin
    FMsg.Caption := Tr('ClawHub 内置目录', 'ClawHub catalog');
    ApplyCategory;
  end;
end;

procedure TMarketForm.DoCatClick(Sender: TObject);
var
  b: TWxButton;
  i: Integer;
begin
  if not (Sender is TWxButton) then
    Exit;
  b := TWxButton(Sender);
  for i := 0 to High(FCatBtns) do
    if FCatBtns[i] <> nil then
      FCatBtns[i].Checked := FCatBtns[i] = b;
  if (b.Tag = 0) or (b.Tag - 1 > High(FSourceCats)) then
    FCatId := ''
  else
    FCatId := FSourceCats[b.Tag - 1].Id;
  FPage := 1;
  if (FSource = 1) or (FSource = 2) then
    FillPage
  else
    ApplyCategory;
  RebuildCats;
end;

procedure TMarketForm.DoSortChange(Sender: TObject);
var
  key: string;
begin
  if FSort.ItemIndex = 1 then
    key := 'downloads'
  else if FSort.ItemIndex = 2 then
    key := 'updated'
  else
    key := 'score';

  if FSource = 0 then
  begin
    SortMarketItems(FFiltered, key);
    FPage := 1;
    FillPage;
    Exit;
  end;

  { 腾讯 / ModelScope 的排序参数实测不生效（传 sort 回去顺序没变），
     所以只对「已经加载到本地的那批」排序，并在提示里说清楚范围，
     免得让人以为是把整库重排了 }
  SortMarketItems(FPageItems, key);
  FGrid.SetItems(FPageItems, FInstalled);
  UpdateLoadedHint;
  FMsg.Caption := Tr('已按当前排序重排（仅限已加载部分）',
    'Sorted the loaded items only');
end;

procedure TMarketForm.DoSearch(Sender: TObject);
var
  err: string;
  q: string;
begin
  q := TrimU(FSearch.Text);
  if q = '' then
  begin
    FSearch.Text := '';
    if MarketListClawHub('', 24, FAll, FClawCursor, err) then
      ApplyCategory
    else
      FMsg.Caption := Tr('列表拉取失败：', 'List failed: ') + err;
    Exit;
  end;
  FMsg.Caption := Tr('正在搜索…', 'Searching…');
  FMsg.Update;
  Screen.Cursor := crHourGlass;
  try
    if MarketSearch(q, 40, FAll, err) then
      FMsg.Caption := Format(Tr('搜索到 %d 个', '%d found'), [Length(FAll)])
    else
      FMsg.Caption := Tr('搜索失败：', 'Search failed: ') + err;
  finally
    Screen.Cursor := crDefault;
  end;
  ApplyCategory;
end;

procedure TMarketForm.DoReload(Sender: TObject);
var
  err: string;
begin
  FSearch.Text := '';
  if MarketListClawHub('', 24, FAll, FClawCursor, err) then
  begin
    FMsg.Caption := Tr('已刷新 ClawHub 列表', 'ClawHub list reloaded');
    ApplyCategory;
  end
  else
    FMsg.Caption := Tr('载入失败：', 'Load failed: ') + err;
end;

procedure TMarketForm.DoPick(Sender: TObject);
begin
  { 收起过就再展开：不然面板藏起来之后没有入口能叫回来 }
  if not FDetail.Visible then
  begin
    FDetail.Visible := True;
    LayoutDetail;
  end;
  ShowDetail;
end;

procedure TMarketForm.DoInstall(Sender: TObject);
var
  it: TMarketItem;
  inst, conf: TStrArr;
  err: string;
begin
  it := SelectedItem;
  if it.Slug = '' then
  begin
    FMsg.Caption := Tr('先在卡片上点一下，再安装', 'Pick a card first');
    Exit;
  end;
  { ModelScope 的条目是 GitHub 镜像，没有现成的 zip 直链：
     直接把它指到原始项目页，比假装装上了诚实 }
  if it.Source = 'modelscope' then
  begin
    if it.Homepage <> '' then
      LCLIntf.OpenURL(it.Homepage);
    FMsg.Caption := Tr('已打开 ModelScope 条目的原始项目页',
      'Opened the original project page');
    Exit;
  end;
  FMsg.Caption := Tr('正在下载并安装…', 'Downloading…');
  FMsg.Update;
  Screen.Cursor := crHourGlass;
  try
    if MarketInstall(it, FStore, True, inst, conf, err) then
    begin
      if Length(inst) > 0 then
      begin
        FMsg.Caption := Format(Tr('已安装「%s」，关窗后生效', 'Installed "%s"'),
          [inst[0]]);
        FInstalled.Add(LowerCase(inst[0]));
      end
      else
        FMsg.Caption := Tr('已安装', 'Installed');
      FillPage;
    end
    else
      FMsg.Caption := Tr('安装失败：', 'Install failed: ') + err;
  finally
    Screen.Cursor := crDefault;
  end;
end;

procedure TMarketForm.DoFirst(Sender: TObject);
begin
  if FPage <> 1 then
  begin
    FPage := 1;
    FillPage;
  end;
end;

procedure TMarketForm.DoLast(Sender: TObject);
begin
  if (FPageCount > 0) and (FPage <> FPageCount) then
  begin
    FPage := FPageCount;
    FillPage;
  end;
end;

procedure TMarketForm.DoPrev(Sender: TObject);
begin
  if FPage > 1 then
  begin
    Dec(FPage);
    FillPage;
  end;
end;

procedure TMarketForm.DoNext(Sender: TObject);
begin
  Inc(FPage);
  FillPage;
end;

procedure TMarketForm.DoOpenDir(Sender: TObject);
begin
  if FStore <> nil then
    OpenFolderWin(FStore.SkillsDir);
end;

procedure TMarketForm.DoKey(Sender: TObject; var Key: Word; Shift: TShiftState);
begin
  if Key = VK_RETURN then
  begin
    DoSearch(nil);
    Key := 0;
  end
  else if Key = VK_ESCAPE then
    ModalResult := mrCancel;
end;

function MarketCatLabel(const key: string): string;
const
  { 中文名 ↔ 英文名对照。接口回来的分类有时是中文（ModelScope 就返回「开发工具」
    这类中文 label），ui_lang=en 时得翻过去；ClawHub 给的是英文 key，走下面 if 链 }
  pairs: array[0..14, 0..1] of string = (
    ('其他', 'Other'),
    ('开发工具', 'Dev tools'),
    ('技能管理', 'Skills'),
    ('Skills管理', 'Skills'),
    ('云效工具', 'Yunxiao tools'),
    ('媒体处理', 'Media'),
    ('AI 智能', 'AI'),
    ('数据分析', 'Data'),
    ('内容创作', 'Content'),
    ('设计多媒体', 'Design'),
    ('教育', 'Education'),
    ('商业运营', 'Business'),
    ('安全合规', 'Security'),
    ('效率工具', 'Productivity'),
    ('集成', 'Integrations'));
var
  k: string;
  i: Integer;
begin
  Result := key;
  k := TrimU(key);
  if k = '' then
    Exit('');
  for i := Low(pairs) to High(pairs) do
    if SameText(k, pairs[i][0]) or SameText(k, pairs[i][1]) then
      Exit(Tr(pairs[i][0], pairs[i][1]));
  k := LowerU(k);
  if (k = 'other') or (k = 'others') then
    Result := Tr('其他', 'Other')
  else if (k = 'development') or (k = 'developer-tools') or (k = 'dev') then
    Result := Tr('开发工具', 'Dev tools')
  else if (k = 'finance') or (k = 'financial') then
    Result := Tr('金融', 'Finance')
  else if (k = 'integrations') or (k = 'integration') then
    Result := Tr('集成', 'Integrations')
  else if k = 'productivity' then
    Result := Tr('效率工具', 'Productivity')
  else if (k = 'security') or (k = 'security-compliance') then
    Result := Tr('安全合规', 'Security')
  else if (k = 'ai') or (k = 'ai-agent') then
    Result := Tr('AI 智能', 'AI')
  else if (k = 'data') or (k = 'data-analysis') then
    Result := Tr('数据分析', 'Data')
  else if (k = 'content') or (k = 'content-creation') then
    Result := Tr('内容创作', 'Content')
  else if (k = 'design') or (k = 'design-media') then
    Result := Tr('设计多媒体', 'Design')
  else if k = 'education' then
    Result := Tr('教育', 'Education')
  else if (k = 'business') or (k = 'business-ops') then
    Result := Tr('商业运营', 'Business')
  else if k = 'media' then
    Result := Tr('媒体处理', 'Media')
  else if k = 'tools' then
    Result := Tr('工具', 'Tools')
  else if k = 'lifestyle' then
    Result := Tr('生活', 'Lifestyle');
end;

procedure ShowMarketDialog(store: TSkillStore; startInstalled: Boolean = False);
begin
  with TMarketForm.CreateDlg(store) do
  try
    if startInstalled then
    begin
      FInstMode := True;
      ApplyMode;
    end;
    ShowModal;
  finally
    Free;
  end;
end;

end.
