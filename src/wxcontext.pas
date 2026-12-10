unit wxcontext;
{ 上下文窗口管理里的纯函数部分
  （token 估算、折叠摘要生成、窗口推断、错误提示）。
  Agent 层的 preflight / compact / hardTrim 在 wxagent 里，因为它们要改消息数组。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, fpjson, wxutil, wxtypes, wxi18n;

const
  { 触发折叠的用量线：可用预算的 80%（只在回合收尾时检查，不提前折） }
  ctxFoldAt = 80;
  ctxMinKeep = 4;
  { 同一回合最多折几次：防「每折一次只掉一点」的长回合反复发压缩请求 }
  ctxFoldPerTurn = 5;
  maxFoldRounds = 16;
  foldClip = 60;
  ctxReserveMax = 16384;
  ctxReservePct = 20;
  ctxFoldMinGain = 10;

  { 上下文窗口的默认值：配置里没写、命令行也没给时用它（1M）。
    以前这里走 GuessContextWindow 按模型名猜（deepseek 128K、claude 200K…），
    猜小了的后果是折叠提前触发、长材料读一半就被摘要；现在统一按 1M，
    设置页那一档的默认值也是同一个数（wxtheme 的 cCtxWinDefault）。
    猜的函数保留着 —— 要按模型名推断的场合还能显式调。 }
  ctxDefaultWindow = 1000000;

  { 一次性折叠的比例：默认收掉一半。档位夹在 20~80 之间 ——
    低于 20 收不回首轮开销（摘要自己也要占 token），高于 80 会把
    刚说过的话也一铲子铲掉，下一轮模型就不记得刚才在干什么了。 }
  ctxFoldPctDef = 50;
  ctxFoldPctMin = 20;
  ctxFoldPctMax = 80;

  { 交给模型压缩时，单条消息最多摘进去多少字（一个动辄几万字的
    工具输出整段塞进去，摘要请求自己就会顶到窗口上限） }
  foldMsgClip = 4000;
  { 模型交回来的摘要最多留多少字。6000 是「压缩后仍能接着干活」和
    「摘要别把窗口吃掉」的折中：早期 3000 字在长任务里常常刚够把
    结论说完，细节（文件名、命令、参数）就被截掉了 }
  foldSummaryMax = 6000;

  foldSummaryHead = '[历史摘要]';

type
  { 上下文折叠方式：
      fmLocal = 本地摘要（老行为）：直接把早期消息截成要点，不发额外请求，
                不花钱、瞬间完成，但摘要只是原文的碎片；
      fmModel = 模型压缩：先让模型把早期对话汇总成一份结构化摘要，拿到之后再
                一次性折叠掉 foldPct 的比例，摘要随第一轮请求一起进上下文。 }
  TFoldMode = (fmLocal, fmModel);

  TContextStats = record
    Window: Integer;
    Usable: Integer;
    Reserve: Integer;
    Used: Integer;
    Percent: Integer;
    Messages: Integer;
    Folded: Integer;
    Folds: Integer;
    Trimmed: Integer;
  end;

procedure UsableWindowFor(win: Integer; out usable, reserve: Integer);
function EstimateTokens(const s: string): Integer;
function MsgTokens(const m: TMessage): Integer;
function ToolsTokens(defs: TJSONArray): Integer;
function FoldSummary(const msgs: TMessageArr): string;
function OneLine(const s: string): string;
function ClipRunes(const s: string; n: Integer): string;
function IsFoldSummary(const s: string): Boolean;
function FoldedCountOf(const s: string): Integer;
function GuessContextWindow(const engine, model: string): Integer;
function ContextHint(const msg: string; win: Integer): string;

{ 折叠方式在配置文件里是字符串（fold_mode），这里转成枚举。
  认不出来的值一律当本地摘要 —— 宁可少花钱，也不要因为写错一个字
  就开始每轮多发一次请求。 }
function FoldModeOf(const s: string): TFoldMode;
function FoldModeKey(m: TFoldMode): string;
function SanitizeFoldPct(n: Integer): Integer;
{ 折叠摘要那段固定抬头（含「较早的 N 条消息」，FoldedCountOf 靠它数数） }
function FoldHeadFor(total: Integer; byModel: Boolean): string;
{ 把一段消息摊成「第 N 轮 用户/助手/工具」的可读文本，供模型压缩用 }
function FoldTranscript(const msgs: TMessageArr; clip: Integer): string;

implementation

procedure UsableWindowFor(win: Integer; out usable, reserve: Integer);
begin
  usable := 0;
  reserve := 0;
  if win <= 0 then
    Exit;
  reserve := win * ctxReservePct div 100;
  if reserve > ctxReserveMax then
    reserve := ctxReserveMax;
  if reserve < 0 then
    reserve := 0;
  usable := win - reserve;
  if usable < 1 then
    usable := 1;
end;

function EstimateTokens(const s: string): Integer;
var
  i, ascii, wide: Integer;
  c: Byte;
begin
  ascii := 0;
  wide := 0;
  i := 1;
  while i <= Length(s) do
  begin
    c := Byte(s[i]);
    if c < $80 then
    begin
      Inc(ascii);
      Inc(i);
    end
    else
    begin
      Inc(wide);
      Inc(i);
      while (i <= Length(s)) and ((Byte(s[i]) and $C0) = $80) do
        Inc(i);
    end;
  end;
  Result := (ascii + 3) div 4 + (wide * 3 + 3) div 4;
end;

function MsgTokens(const m: TMessage): Integer;
var
  i: Integer;
begin
  Result := 4 + EstimateTokens(m.Content) + EstimateTokens(m.Name);
  for i := 0 to High(m.ToolCalls) do
    Result := Result + 4 + EstimateTokens(m.ToolCalls[i].Name) +
      EstimateTokens(m.ToolCalls[i].Arguments);
  { 图片另算。不为了估长度再解码一遍图，按「一张压到 1600 边长的图 ≈ 1600 token」
     估：1600×900 约 1900，1024×1024 约 1400，取中间偏上。
     估高了最多提前折叠一条消息，估低了会真的把请求顶出窗口被接口拒掉。 }
  if Length(m.Images) > 0 then
    Result := Result + Length(m.Images) * 1600;
end;

function ToolsTokens(defs: TJSONArray): Integer;
var
  i, n: Integer;
  o, fn: TJSONObject;
  dd: TJSONData;
begin
  Result := 0;
  if defs = nil then
    Exit;
  for i := 0 to defs.Count - 1 do
  begin
    if defs.Items[i].JSONType <> jtObject then
      Continue;
    o := TJSONObject(defs.Items[i]);
    fn := nil;
    dd := o.Find('function');
    if (dd <> nil) and (dd.JSONType = jtObject) then
      fn := TJSONObject(dd);
    n := 8;
    if fn <> nil then
    begin
      n := n + EstimateTokens(fn.Get('name', ''));
      n := n + EstimateTokens(fn.Get('description', ''));
      dd := fn.Find('parameters');
      if dd <> nil then
        n := n + EstimateTokens(dd.AsJSON);
    end;
    Result := Result + n;
  end;
end;

function OneLine(const s: string): string;
var
  i: Integer;
  inWord: Boolean;
  t: string;
begin
  t := ReplaceStr(s, #13#10, ' ');
  t := ReplaceStr(t, #10, ' ');
  t := ReplaceStr(t, #13, ' ');
  Result := '';
  inWord := False;
  for i := 1 to Length(t) do
  begin
    if t[i] <= ' ' then
    begin
      if inWord then
      begin
        Result := Result + ' ';
        inWord := False;
      end;
    end
    else
    begin
      Result := Result + t[i];
      inWord := True;
    end;
  end;
  Result := TrimU(Result);
end;

function ClipRunes(const s: string; n: Integer): string;
var
  i, cnt: Integer;
begin
  if UTF8Len(s) <= n then
    Exit(s);
  cnt := 0;
  i := 1;
  while (i <= Length(s)) and (cnt < n) do
  begin
    Inc(i);
    while (i <= Length(s)) and ((Byte(s[i]) and $C0) = $80) do
      Inc(i);
    Inc(cnt);
  end;
  Result := Copy(s, 1, i - 1) + '…';
end;

function IsFoldSummary(const s: string): Boolean;
begin
  Result := StartsWith(TrimU(s), foldSummaryHead);
end;

function FoldedCountOf(const s: string): Integer;
var
  i, n, digits: Integer;
  head: string;
  c: Char;
begin
  Result := 0;
  { 抬头里唯一的数字就是「折了多少条」。以前按「较早的 N 条消息」逐字匹配，
    换语言 / 改措辞 / 空格不同都会静默返回 0（侧栏累计数于是往回缩）。
    现在只看第一行里的第一段数字，措辞和语言都不影响。 }
  head := s;
  i := Pos(#10, head);
  if i > 0 then
    head := Copy(head, 1, i - 1);
  n := 0;
  digits := 0;
  for i := 1 to Length(head) do
  begin
    c := head[i];
    if (c >= '0') and (c <= '9') then
    begin
      n := n * 10 + (Ord(c) - Ord('0'));
      Inc(digits);
    end
    else if digits > 0 then
      Break;
  end;
  if digits = 0 then
    Exit;
  Result := n;
end;

function FoldModeOf(const s: string): TFoldMode;
begin
  { 默认（空串）以及任何认不出来的值都按「模型压缩」：摘要由模型写，
    细节和结论保得住，本地摘要只是把原文碎片拼起来 }
  if LowerCase(TrimU(s)) = 'local' then
    Result := fmLocal
  else
    Result := fmModel;
end;

function FoldModeKey(m: TFoldMode): string;
begin
  if m = fmModel then
    Result := 'model'
  else
    Result := 'local';
end;

function SanitizeFoldPct(n: Integer): Integer;
begin
  if n <= 0 then
    Exit(ctxFoldPctDef);
  if n < ctxFoldPctMin then
    Exit(ctxFoldPctMin);
  if n > ctxFoldPctMax then
    Exit(ctxFoldPctMax);
  Result := n;
end;

function FoldHeadFor(total: Integer; byModel: Boolean): string;
begin
  if total < 1 then
    total := 1;
  { 抬头要两种语言都有：以前写死中文，英文界面里这条摘要也是中文，
    FoldedCountOf 又只认中文，等于埋了个静默归零的坑 }
  Result := foldSummaryHead + Format(Tr(' 为控制上下文长度，较早的 %d 条消息已被折叠为下面的要点。',
    ' The earliest %d messages were folded into the key points below to keep the context short.'),
    [total]);
  if byModel then
    Result := Result + Tr('（由模型压缩整理）', ' (compressed by the model)');
  Result := Result + Tr('原文完整保存在本机会话存档 archive.jsonl 中。',
    ' The originals are kept in this machine''s session archive archive.jsonl.') + #10;
end;

function FoldTranscript(const msgs: TMessageArr; clip: Integer): string;
var
  i, j, round: Integer;
  sb, t, names: string;
begin
  if clip <= 0 then
    clip := foldMsgClip;
  sb := '';
  round := 0;
  for i := 0 to High(msgs) do
  begin
    if msgs[i].Role = RoleSystem then
      Continue;
    if msgs[i].Role = RoleUser then
    begin
      Inc(round);
      t := TrimU(msgs[i].Content);
      if t = '' then
        Continue;
      sb := sb + Format('［%d］用户：', [round]) + ClipRunes(t, clip) + #10;
    end
    else if msgs[i].Role = RoleAssistant then
    begin
      t := TrimU(msgs[i].Content);
      if Length(msgs[i].ToolCalls) > 0 then
      begin
        names := '';
        for j := 0 to High(msgs[i].ToolCalls) do
        begin
          if names <> '' then
            names := names + '、';
          names := names + msgs[i].ToolCalls[j].Name;
        end;
        if t <> '' then
          sb := sb + '助手：' + ClipRunes(t, clip) + #10 +
            '（随后调用了工具 ' + names + '）'#10
        else
          sb := sb + '（助手调用了工具 ' + names + '）'#10;
      end
      else if t <> '' then
        sb := sb + '助手：' + ClipRunes(t, clip) + #10;
    end
    else if msgs[i].Role = RoleTool then
    begin
      t := TrimU(msgs[i].Content);
      if t = '' then
        Continue;
      if msgs[i].Name <> '' then
        sb := sb + '工具 ' + msgs[i].Name + ' 返回：' + ClipRunes(t, clip) + #10
      else
        sb := sb + '工具返回：' + ClipRunes(t, clip) + #10;
    end;
  end;
  Result := TrimU(sb);
end;

function FoldSummary(const msgs: TMessageArr): string;
type
  TRound = record
    U: string;
    A: string;
  end;
var
  rounds: array of TRound;
  nested, sb, body, line: string;
  i, total, start_, skip, j: Integer;
  lines: TStrArr;

  procedure EmitRound(const r: TRound);
  begin
    if TrimU(r.U) <> '' then
      sb := sb + '- 用户：' + ClipRunes(OneLine(r.U), foldClip) + #10;
    if TrimU(r.A) <> '' then
      sb := sb + '  助手：' + ClipRunes(OneLine(r.A), foldClip) + #10;
  end;

begin
  rounds := nil;
  nested := '';
  for i := 0 to High(msgs) do
  begin
    if msgs[i].Role = RoleUser then
    begin
      if StartsWith(TrimU(msgs[i].Content), foldSummaryHead) then
      begin
        if nested = '' then
          nested := TrimU(msgs[i].Content);
        Continue;
      end;
      SetLength(rounds, Length(rounds) + 1);
      rounds[High(rounds)].U := msgs[i].Content;
      rounds[High(rounds)].A := '';
    end
    else if msgs[i].Role = RoleAssistant then
    begin
      if (Length(rounds) > 0) and (TrimU(msgs[i].Content) <> '') then
        rounds[High(rounds)].A := msgs[i].Content;
    end;
  end;

  total := 0;
  for i := 0 to High(msgs) do
  begin
    if (msgs[i].Role = RoleUser) and IsFoldSummary(msgs[i].Content) then
    begin
      total := total + FoldedCountOf(msgs[i].Content);
      Continue;
    end;
    Inc(total);
  end;
  if total = 0 then
    total := Length(msgs);
  sb := FoldHeadFor(total, False);

  if nested <> '' then
  begin
    lines := SplitLinesU(nested);
    body := '';
    for j := 0 to High(lines) do
    begin
      line := lines[j];
      if StartsWith(TrimU(line), foldSummaryHead) then
        Continue;
      if body <> '' then
        body := body + #10;
      body := body + line;
    end;
    sb := sb + ClipRunes(TrimU(body), 1200) + #10;
  end;

  start_ := 0;
  skip := 0;
  if Length(rounds) > maxFoldRounds then
  begin
    start_ := Length(rounds) - (maxFoldRounds - 1);
    skip := start_ - 1;
  end;
  if skip > 0 then
  begin
    EmitRound(rounds[0]);
    sb := sb + Format('……（中间省略 %d 轮）'#10, [skip]);
    for j := start_ to High(rounds) do
      EmitRound(rounds[j]);
  end
  else
    for j := 0 to High(rounds) do
      EmitRound(rounds[j]);
  Result := sb;
end;

function GuessContextWindow(const engine, model: string): Integer;
var
  m: string;

  function Has(const sub: string): Boolean;
  begin
    Result := Pos(sub, m) > 0;
  end;

begin
  m := LowerCase(model);
  if Has('v4-flash') or Has('v4-pro') then
    Exit(1000000);
  if Has('deepseek') then
    Exit(128000);
  if Has('gemini') then
    Exit(1000000);
  if Has('claude') then
    Exit(200000);
  if Has('gpt') or Has('o1') or Has('o3') then
    Exit(200000);
  if Has('kimi') or Has('moonshot') then
    Exit(128000);
  if engine = 'deepseek' then
    Exit(128000);
  if engine = 'google' then
    Exit(1000000);
  if engine = 'kimi' then
    Exit(128000);
  Result := 128000;
end;

function ContextHint(const msg: string; win: Integer): string;
const
  tells: array[0..5] of string =
    ('context length', 'context_length', 'too long', 'maximum context',
     'token limit', 'too many tokens');
var
  low: string;
  i: Integer;
  hit: Boolean;
begin
  low := LowerCase(msg);
  hit := False;
  for i := 0 to High(tells) do
    if Pos(tells[i], low) > 0 then
    begin
      hit := True;
      Break;
    end;
  if not hit then
    Exit(msg);
  if win > 0 then
    Exit(Format('%s'#10'（当前配置的上下文窗口为 %d tokens。可在「设置 → 上下文窗口」改成模型真实值，' +
      '让程序更早折叠早期消息；或点「新对话」重新开始。）', [msg, win]));
  Result := msg + #10'（可在「设置 → 上下文窗口」填入模型真实的窗口大小，让程序提前折叠早期消息。）';
end;

end.
