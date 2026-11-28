unit wxguard;
{ 单轮工具循环的熔断闸门。
  四道闸按代价从低到高：
   1 预算闸：步数 / 墙钟 / token 任一超限，整轮叫停；
   2 重复闸：工具名+规范化参数做指纹，超过阈值起拒绝执行；
   3 停滞闸：同一指纹返回完全相同的内容，说明再调也没有新信息；
   4 中止闸：用户点停止（由 Agent 负责）。
  闸门触发后一律不硬断，交给 Agent 软着陆：清空工具表再请求一次，逼模型用已有信息作答。
  四个开关（Disabled / NoBudget / NoRepeat / NoStale）可按用户要求整体或分项关掉。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, wxutil, wxjson, wxi18n;

const
  guardStepsMax = 300;
  guardWallMaxSec = 7200;
  guardRepeatMax = 100;
  { 「对话 token 最大上限」：整段对话可以累计消耗的 token 总量。
    和「单轮预算（窗口 %）」是两回事：
      · 单轮预算 = 窗口 × 百分比，防的是一轮里工具循环刹不住车；
      · 对话上限 = 一段对话累计花了多少，超了就提示开新对话。
    默认 5000 万（设置里那一档就叫 50M）：够长上下文模型聊很久，
    又不像以前的 1 亿那样让进度条永远不动。 }
  guardTokenCapMin = 1000;
  guardTokenCapMax = 100000000;
  guardTokenCapDefault = 50000000;
  { 「单轮 token 上限」：一轮里最多累计烧掉多少 token，填了就用这个绝对数，
    不再看窗口百分比。留 0 = 不设，仍按「窗口 × 百分比」算。
    和百分比是「填了谁说了算」的关系，不取 min —— 取 min 的话把它填大就没反应，
    而参数填了却不生效正是之前最容易踩的坑。 }
  guardTurnCapMin = 1000;
  guardFPInlineMax = 200;
  guardStepsNoLimit = 100000;

type
  TGuardVerdict = (gvPass, gvWarn, gvBlock);

  TGuardConfig = record
    MaxSteps: Integer;
    WallSeconds: Integer;
    RepeatWarn: Integer;
    RepeatStop: Integer;
    StaleStop: Integer;
    TokenPct: Integer;
    { 单轮 token 上限（绝对值），0 = 不设，按「窗口 × TokenPct%」算 }
    TurnTokenCap: Integer;
    { 对话 token 最大上限（累计），0 表示用默认值 }
    ConvTokenCap: Integer;
    // 开关
    Disabled: Boolean;
    NoBudget: Boolean;
    NoRepeat: Boolean;
    NoStale: Boolean;
  end;

  TTurnGuard = class
  private
    FStart: TDateTime;
    FWall: Integer;
    { 单轮预算：填了「单轮上限」就是那个数，没填才是窗口 × FTurnPct%。
      从本轮开始时已累计的 token 起算。 }
    FTurnLimit: Int64;
    FCapUsed: Boolean;            // True = 上限是用户填的绝对值，提示文案要区别对待
    FTurnPct: Integer;
    FWin: Integer;
    { 对话累计上限：整段对话花掉多少就停 }
    FConvLimit: Int64;
    FBaseTokens: Integer;
    FEnabled: Boolean;
    FNoBudget: Boolean;
    FNoRepeat: Boolean;
    FNoStale: Boolean;
    FRepeatWarn: Integer;
    FRepeatStop: Integer;
    FStaleStop: Integer;
    FFpCount: TCountMap;
    FOutCount: TCountMap;
    FBlocked: Integer;
    FWarned: Integer;
    FStale: Integer;
    FNotified: TStringList;
  public
    constructor Create(const cfg: TGuardConfig; ContextWindow: Integer);
    destructor Destroy; override;
    function Off: Boolean;
    { 非空表示整轮该叫停（返回值是原因）。step 从 0 开始，第 0 步前不校验。 }
    function Budget(step, totalTokens: Integer): string;
    function Before(const name, argsJSON: string; out fp, note: string): TGuardVerdict;
    function After(const fp, output: string; out n: Integer): Boolean;
    function MarkNotice(const kind: string): Boolean;
    function EffectiveSteps(const cfg: TGuardConfig): Integer;
    property Blocked: Integer read FBlocked;
    property Warned: Integer read FWarned;
    property StaleCount: Integer read FStale;
    { 本轮开始前已累计的 token（预算从它起算） }
    property BaseTokens: Integer read FBaseTokens write FBaseTokens;
  end;

function DefaultGuardConfig: TGuardConfig;
function SanitizeGuard(const c: TGuardConfig): TGuardConfig;
function GuardNote(const c: TGuardConfig): string;
function ToolFingerprint(const name, argsJSON: string): string;
function NormalizeArgs(const argsJSON: string): string;
function EffectiveStepsOf(const c: TGuardConfig): Integer;
{ 单轮预算到底是多少：设置页的「当前生效」行和闸门本身都调它，
  两边各算一次就会出现「提示说 32,000、实际按 40,000 停」这种对不上的事。 }
function EffectiveTurnLimitOf(const c: TGuardConfig; ContextWindow: Integer): Int64;

implementation

function DefaultGuardConfig: TGuardConfig;
begin
  { 阈值（步数 / 单轮时长 / token）仍然是这些值 —— 它们只在总开关打开时生效。
    总开关本身默认关（Disabled = True）：新装打开就能用，不会被「第 100 步」
    或「1800 秒到了」打断；想要刹车的人自己去设置里勾「启用限制」。 }
  Result.MaxSteps := 100;
  Result.WallSeconds := 1800;
  Result.RepeatWarn := 4;
  Result.RepeatStop := 8;
  Result.StaleStop := 6;
  Result.TokenPct := 80;
  Result.TurnTokenCap := 0;
  Result.ConvTokenCap := guardTokenCapDefault;
  Result.Disabled := True;
  Result.NoBudget := False;
  Result.NoRepeat := False;
  Result.NoStale := False;
end;

function SanitizeGuard(const c: TGuardConfig): TGuardConfig;
var
  d: TGuardConfig;
begin
  Result := c;
  d := DefaultGuardConfig;

  if Result.MaxSteps <= 0 then
    Result.MaxSteps := d.MaxSteps;
  if Result.MaxSteps > guardStepsMax then
    Result.MaxSteps := guardStepsMax;

  if Result.WallSeconds <= 0 then
    Result.WallSeconds := d.WallSeconds;
  if Result.WallSeconds < 1 then
    Result.WallSeconds := 1;
  if Result.WallSeconds > guardWallMaxSec then
    Result.WallSeconds := guardWallMaxSec;

  if Result.RepeatStop <= 0 then
    Result.RepeatStop := d.RepeatStop;
  if Result.RepeatStop > guardRepeatMax then
    Result.RepeatStop := guardRepeatMax;
  if Result.RepeatStop < 2 then
    Result.RepeatStop := 2;

  if Result.RepeatWarn <= 0 then
    Result.RepeatWarn := d.RepeatWarn;
  // 警告必须早于拒绝，否则警告永远不会出现
  if Result.RepeatWarn >= Result.RepeatStop then
    Result.RepeatWarn := Result.RepeatStop - 1;
  if Result.RepeatWarn < 1 then
    Result.RepeatWarn := 1;

  if Result.StaleStop <= 0 then
    Result.StaleStop := d.StaleStop;
  if Result.StaleStop > guardRepeatMax then
    Result.StaleStop := guardRepeatMax;
  if Result.StaleStop < 2 then
    Result.StaleStop := 2;

  if Result.TokenPct <= 0 then
    Result.TokenPct := d.TokenPct;
  if Result.TokenPct > 100 then
    Result.TokenPct := 100;
  if Result.TokenPct < 10 then
    Result.TokenPct := 10;

  { 单轮上限：0 是「不设」的合法值，不能像别的项那样在 0 上兜默认值，
    只有「填了但太小」才夹到下限。 }
  if Result.TurnTokenCap < 0 then
    Result.TurnTokenCap := 0;
  if (Result.TurnTokenCap > 0) and (Result.TurnTokenCap < guardTurnCapMin) then
    Result.TurnTokenCap := guardTurnCapMin;
  if Result.TurnTokenCap > guardTokenCapMax then
    Result.TurnTokenCap := guardTokenCapMax;

  if Result.ConvTokenCap <= 0 then
    Result.ConvTokenCap := d.ConvTokenCap;
  if Result.ConvTokenCap < guardTokenCapMin then
    Result.ConvTokenCap := guardTokenCapMin;
  if Result.ConvTokenCap > guardTokenCapMax then
    Result.ConvTokenCap := guardTokenCapMax;
end;

function EffectiveStepsOf(const c: TGuardConfig): Integer;
begin
  if c.Disabled then
    Exit(guardStepsNoLimit);
  if c.MaxSteps <= 0 then
    Exit(DefaultGuardConfig.MaxSteps);
  Result := c.MaxSteps;
end;

function EffectiveTurnLimitOf(const c: TGuardConfig; ContextWindow: Integer): Int64;
begin
  Result := 0;
  if c.Disabled or c.NoBudget then
    Exit;
  if c.TurnTokenCap > 0 then
    Exit(c.TurnTokenCap);
  if ContextWindow > 0 then
    Result := Int64(ContextWindow) * c.TokenPct div 100;
end;

function GuardNote(const c: TGuardConfig): string;
var
  offs, tokDesc: string;
begin
  offs := '';
  if c.NoBudget then
    offs := offs + Tr('预算闸', 'budget guard');
  if c.NoRepeat then
  begin
    if offs <> '' then
      offs := offs + Tr('、', ', ');
    offs := offs + Tr('重复闸', 'repeat guard');
  end;
  if c.NoStale then
  begin
    if offs <> '' then
      offs := offs + Tr('、', ', ');
    offs := offs + Tr('停滞闸', 'stall guard');
  end;
  if c.Disabled then
    Exit(Tr('已整体关闭（不限步数/时长/token，不拦重复调用，不判停滞）', 'Disabled entirely (no step / time / token limits, no repeat or stall checks)'));
  if c.TurnTokenCap > 0 then
    tokDesc := Tr('单轮 token 上限 ', 'Turn token cap ') + GroupDigits(c.TurnTokenCap) + Tr('（绝对值，不看窗口）', ' (absolute, window-independent)')
  else
    tokDesc := Format(Tr('单轮 token 预算为窗口 %d%%', 'Turn token budget is %d%% of the window'), [c.TokenPct]);
  Result := Format(Tr('最多 %d 步 / 单轮 %s / 同参第 %d 次起警告、第 %d 次拒绝 / 同结果 %d 次判停滞 / ', 'Max %d steps / turn %s / same params: warn at %d, block at %d / same result %d times = stall / ') +
    Tr('%s / 对话累计上限 %s', '%s / conversation cap %s'),
    [c.MaxSteps, ShortDur(c.WallSeconds), c.RepeatWarn, c.RepeatStop,
     c.StaleStop, tokDesc, GroupDigits(c.ConvTokenCap)]);
  if offs <> '' then
    Result := Result + Tr('；已关闭：', '; disabled: ') + offs;
end;

function NormalizeArgs(const argsJSON: string): string;
var
  t: string;
begin
  t := TrimU(argsJSON);
  if t = '' then
    Exit('{}');
  Result := CanonicalJSON(t);
end;

function ToolFingerprint(const name, argsJSON: string): string;
var
  norm, raw: string;
begin
  norm := NormalizeArgs(argsJSON);
  raw := name + #0 + norm;
  if Length(raw) > guardFPInlineMax then
    Result := name + '#' + ShortHash(raw)
  else
    Result := raw;
end;

// ------------------------------------------------------------------ TTurnGuard

constructor TTurnGuard.Create(const cfg: TGuardConfig; ContextWindow: Integer);
var
  c: TGuardConfig;
begin
  inherited Create;
  c := SanitizeGuard(cfg);
  FStart := Now;
  FWall := c.WallSeconds;
  FRepeatWarn := c.RepeatWarn;
  FRepeatStop := c.RepeatStop;
  FStaleStop := c.StaleStop;
  FEnabled := not c.Disabled;
  FNoBudget := c.NoBudget;
  FNoRepeat := c.NoRepeat;
  FNoStale := c.NoStale;
  FFpCount := TCountMap.Create;
  FOutCount := TCountMap.Create;
  FNotified := TStringList.Create;
  FNotified.Sorted := True;
  FNotified.Duplicates := dupIgnore;
  FTurnLimit := 0;
  FConvLimit := 0;
  FCapUsed := False;
  FWin := ContextWindow;
  FTurnPct := c.TokenPct;
  { 两个上限各管一段，别再取 min 混在一起：
    以前是 min(窗口×80%, 绝对上限)，默认绝对上限 1000 万永远不生效，
    实测/调参时看到的永远是「窗口×80%」那个数，很容易以为上限没被用上。 }
  if FEnabled and (not FNoBudget) then
  begin
    { 单轮上限填了就是它，不再和窗口乘出来的数取 min：
      取 min 的话「填大没反应」又会复现一次，而这正是上一个坑。 }
    FTurnLimit := EffectiveTurnLimitOf(c, ContextWindow);
    FCapUsed := (c.TurnTokenCap > 0) and (FTurnLimit > 0);
    FConvLimit := c.ConvTokenCap;
  end;
end;

destructor TTurnGuard.Destroy;
begin
  FFpCount.Free;
  FOutCount.Free;
  FNotified.Free;
  inherited Destroy;
end;

function TTurnGuard.Off: Boolean;
begin
  Result := not FEnabled;
end;

function TTurnGuard.EffectiveSteps(const cfg: TGuardConfig): Integer;
begin
  Result := EffectiveStepsOf(cfg);
  if FEnabled then
    Result := cfg.MaxSteps;
end;

function TTurnGuard.Budget(step, totalTokens: Integer): string;
var
  used: Double;
  spent: Int64;
begin
  Result := '';
  if (not FEnabled) or FNoBudget then
    Exit;
  if (step > 0) and (FWall > 0) then
  begin
    used := (Now - FStart) * 86400;
    if used > FWall then
      Exit(Format(Tr('本轮已运行 %s，超过时间预算 %s', 'This turn has run for %s, over the time budget %s'),
        [ShortDur(used), ShortDur(FWall)]));
  end;
  { 1) 对话累计上限：这是一段对话的总账，只有开新对话才能清零 }
  if (FConvLimit > 0) and (totalTokens > FConvLimit) then
    Exit(Format(Tr('本次对话累计已用约 %s tokens，超过「对话 token 最大上限」%s。', 'This conversation has used about %s tokens, over the "conversation token cap" %s. ') +
      Tr('请在「设置 → 对话 token 最大上限」调大，或点「新对话」重新开始。', 'Raise it under Settings > Conversation token cap, or start a new chat.'),
      [GroupDigits(totalTokens), GroupDigits(FConvLimit)]));
  { 2) 单轮预算：防的是一轮里工具循环把上下文刷爆 }
  if (FTurnLimit > 0) and (totalTokens > FBaseTokens) then
  begin
    spent := totalTokens - FBaseTokens;
    if spent > FTurnLimit then
      if FCapUsed then
        Exit(Format(Tr('本轮已消耗约 %s tokens，超过单轮上限 %s（设置里的绝对值，和上下文窗口无关）', 'This turn has used about %s tokens, over the turn cap %s (an absolute value, unrelated to the context window)'),
          [GroupDigits(spent), GroupDigits(FTurnLimit)]))
      else
        Exit(Format(Tr('本轮已消耗约 %s tokens，超过单轮预算 %s（窗口 %s 的 %d%%）', 'This turn has used about %s tokens, over the turn budget %s (window %s, %d%%)') +
          Tr('；可在「设置 → 单轮 token 上限」填一个绝对值直接指定', '; set an absolute value under Settings > Turn token cap to override'),
          [GroupDigits(spent), GroupDigits(FTurnLimit), GroupDigits(FWin), FTurnPct]));
  end;
end;

function TTurnGuard.Before(const name, argsJSON: string; out fp, note: string): TGuardVerdict;
var
  n: Integer;
begin
  fp := '';
  note := '';
  Result := gvPass;
  if (not FEnabled) or (FNoRepeat and FNoStale) then
    Exit;
  fp := ToolFingerprint(name, argsJSON);
  if FNoRepeat then
    Exit;
  n := FFpCount.Bump(fp);
  if n >= FRepeatStop then
  begin
    Inc(FBlocked);
    Result := gvBlock;
    note := Format('已拦截：%s 用完全相同的参数第 %d 次调用，本次不执行。' +
      '前几次的结果已经在对话里，请直接使用它们；如果结论还不够，改用别的工具或不同的参数，不要重复这个调用。',
      [name, n]);
  end
  else if n >= FRepeatWarn then
  begin
    Inc(FWarned);
    Result := gvWarn;
    note := Format('注意：%s 用相同参数再次调用（第 %d 次），上一次的返回结果就在上一条消息里。',
      [name, n]);
  end;
end;

function TTurnGuard.After(const fp, output: string; out n: Integer): Boolean;
var
  key: string;
begin
  n := 1;
  Result := False;
  if (not FEnabled) or FNoStale then
    Exit;
  key := fp + #0 + ShortHash(output);
  n := FOutCount.Bump(key);
  if n >= FStaleStop then
  begin
    Inc(FStale);
    Result := True;
  end;
end;

function TTurnGuard.MarkNotice(const kind: string): Boolean;
begin
  Result := FNotified.IndexOf(kind) < 0;
  if Result then
    FNotified.Add(kind);
end;

end.
