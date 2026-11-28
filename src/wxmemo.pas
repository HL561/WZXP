unit wxmemo;
{ 会话级「工作目的 + 摘要记忆」，落盘在工作目录里。
    <workdir>/.wzxp/memo/<sessionID>.jsonl
  一行一个 JSON，多一个 kind 字段：
  //   date/kind/memory，kind=goal 为工作目的（只留最后一条），note 为摘要（累积）
  目录只在真正写入时才建，否则用户项目里会凭空多出空的 .wzxp/memo。
  老目录 .wzx/memo 只在读取时回落（见 FLegacyRoot），写入一律进新目录，
  改名不会丢已有记忆，下一次写入就平滑迁到 .wzxp/memo。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, SyncObjs, fpjson, jsonparser, wxutil;

const
  memoKindGoal = 'goal';
  memoKindNote = 'note';
  { 每轮对话自动追加的一条流水。和「结论摘要」分开存、分开注入：
    结论永远优先，流水只带最近若干条，免得把关键结论挤出上下文。 }
  memoKindLog = 'log';
  memoLogPromptMax = 24;   // 注入系统提示的最近流水条数
  memoLogClip = 320;       // 每条流水注入时裁剪到多少字
  // 写盘那条是「问 100 / 答 200」（wxagent.Run 开始时建、过程中更新、收尾定稿），
  // 加上「问：」「 ｜ 答：」前缀一共约 307 字；这里必须比它宽，否则写进去的答案
  // 又会在这里被切掉一截。
  // 24 条 × 320 ≈ 7.7k 字，仍在 memoPromptMaxChars（24k）之内。
  // 只限制「注入系统提示」的那一份拷贝，磁盘文件不截断
  memoPromptMaxEntries = 200;
  memoPromptMaxChars = 24000;

type
  TMemoEntry = record
    Date: string;
    Kind: string;
    Memory: string;
  end;
  TMemoEntryArr = array of TMemoEntry;

  TMemoStore = class
  private
    FLock: TCriticalSection;
    FRoot: string;
    FLegacyRoot: string;     // 老目录 .wzx/memo，仅读取回落；写入永远进 FRoot
    FID: string;
    FEnabled: Boolean;
    function FileName: string;
    function LegacyFileName: string;
    function LoadLocked: TMemoEntryArr;
    function SaveAllLocked(const entries: TMemoEntryArr): Boolean;
    function AppendEntryLocked(const e: TMemoEntry): Boolean;
  public
    constructor Create(const root, id: string; const legacyRoot: string = '');
    destructor Destroy; override;
    property Root: string read FRoot;
    property ID: string read FID;
    function Dir: string;
    function Enabled: Boolean;
    function List: TMemoEntryArr;
    function Notes: TMemoEntryArr;
    function Purpose: string;
    function SetPurpose(const text: string; out err: string): Boolean;
    function Add(const text, kind: string; out err: string): string;
    { 自动流水：开始时先追加一条、拿到索引；模型吐字过程中按索引更新同一条；
      收尾再定稿一次。这样文件里每轮始终只有一条，且过程中就能看到内容。
      写不进去也不该影响这一轮对话，所以失败只体现在返回值上。 }
    function AddLogEntry(const text: string; out idx: Integer): Boolean;
    procedure UpdateLogEntry(idx: Integer; const text: string);
    procedure AddLog(const text: string);
    function Delete(const indices: array of Integer; out err: string): string;
    function Clear: Boolean;
    function Count: Integer;
    function Prompt: string;
  end;

{ 压成一行并按 UTF-8 码点裁剪（自动流水注入系统提示时用） }
function MemoClip(const s: string; n: Integer): string;

implementation

function MemoToJSON(const e: TMemoEntry): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Add('date', e.Date);
  Result.Add('kind', e.Kind);
  Result.Add('memory', e.Memory);
end;

{ 压成一行并按 UTF-8 码点裁剪。自动流水注入系统提示时用：
   换行会把提示撑散，整段原文也会把别的内容挤掉。 }
function MemoClip(const s: string; n: Integer): string;
var
  t: string;
  i, cnt: Integer;
begin
  t := StringReplace(s, #13#10, ' ', [rfReplaceAll]);
  t := StringReplace(t, #10, ' ', [rfReplaceAll]);
  t := StringReplace(t, #13, ' ', [rfReplaceAll]);
  t := TrimU(t);
  if n <= 0 then
    Exit(t);
  cnt := 0;
  i := 1;
  while (i <= Length(t)) and (cnt < n) do
  begin
    if (Ord(t[i]) and $80) = 0 then
      Inc(i)
    else if (Ord(t[i]) and $E0) = $C0 then
      Inc(i, 2)
    else if (Ord(t[i]) and $F0) = $E0 then
      Inc(i, 3)
    else
      Inc(i, 4);
    Inc(cnt);
  end;
  if i <= Length(t) then
    Result := Copy(t, 1, i - 1) + '…'
  else
    Result := t;
end;

constructor TMemoStore.Create(const root, id: string; const legacyRoot: string);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FRoot := root;
  FLegacyRoot := legacyRoot;
  FID := id;
  FEnabled := (root <> '') and (id <> '');
end;

destructor TMemoStore.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

function TMemoStore.Dir: string;
begin
  Result := FRoot;
end;

function TMemoStore.Enabled: Boolean;
begin
  Result := FEnabled;
end;

function TMemoStore.FileName: string;
begin
  Result := PathJoin(FRoot, SafeFileName(FID) + '.jsonl');
end;

function TMemoStore.LegacyFileName: string;
begin
  Result := PathJoin(FLegacyRoot, SafeFileName(FID) + '.jsonl');
end;

function TMemoStore.LoadLocked: TMemoEntryArr;
var
  raw: string;
  lines: TStrArr;
  i: Integer;
  p: TJSONParser;
  d: TJSONData;
  o: TJSONObject;
  e: TMemoEntry;
begin
  Result := nil;
  if not FEnabled then
    Exit;
  raw := ReadFileText(FileName);
  if (raw = '') and (FLegacyRoot <> '') then
    raw := ReadFileText(LegacyFileName);  // 改名前的 .wzx/memo：读到就平滑迁过去
  if raw = '' then
    Exit;
  lines := SplitLinesU(raw);
  for i := 0 to High(lines) do
  begin
    if TrimU(lines[i]) = '' then
      Continue;
    p := TJSONParser.Create(lines[i], []);
    try
      try
        d := p.Parse;
      except
        d := nil;
      end;
      if (d <> nil) and (d.JSONType = jtObject) then
      begin
        o := TJSONObject(d);
        e.Date := o.Get('date', '');
        e.Kind := o.Get('kind', '');
        e.Memory := o.Get('memory', '');
        if TrimU(e.Memory) <> '' then
        begin
          if e.Kind = '' then
            e.Kind := memoKindNote;
          SetLength(Result, Length(Result) + 1);
          Result[High(Result)] := e;
        end;
      end;
      d.Free;
    finally
      p.Free;
    end;
  end;
end;

function TMemoStore.SaveAllLocked(const entries: TMemoEntryArr): Boolean;
var
  i: Integer;
  o: TJSONObject;
  sb: string;
begin
  sb := '';
  for i := 0 to High(entries) do
  begin
    o := MemoToJSON(entries[i]);
    try
      o.CompressedJSON := True;
      sb := sb + o.AsJSON + #10;
    finally
      o.Free;
    end;
  end;
  EnsureDir(FRoot);
  Result := WriteFileText(FileName, sb);
end;

function TMemoStore.List: TMemoEntryArr;
begin
  FLock.Enter;
  try
    Result := LoadLocked;
  finally
    FLock.Leave;
  end;
end;

function TMemoStore.Notes: TMemoEntryArr;
var
  all: TMemoEntryArr;
  i: Integer;
begin
  Result := nil;
  all := List;
  for i := 0 to High(all) do
    if all[i].Kind <> memoKindGoal then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := all[i];
    end;
end;

function TMemoStore.Purpose: string;
var
  entries: TMemoEntryArr;
  i: Integer;
begin
  Result := '';
  entries := List;
  for i := 0 to High(entries) do
    if entries[i].Kind = memoKindGoal then
      Result := entries[i].Memory;
end;

function TMemoStore.SetPurpose(const text: string; out err: string): Boolean;
var
  t: string;
  entries: TMemoEntryArr;
  kept: TMemoEntryArr;
  i: Integer;
  e: TMemoEntry;
begin
  Result := False;
  err := '';
  t := TrimU(text);
  FLock.Enter;
  try
    if not FEnabled then
    begin
      err := '摘要记忆不可用（工作目录未设置）';
      Exit;
    end;
    entries := LoadLocked;
    kept := nil;
    if t <> '' then
    begin
      e.Date := NowStamp;
      e.Kind := memoKindGoal;
      e.Memory := t;
      SetLength(kept, 1);
      kept[0] := e;
    end;
    for i := 0 to High(entries) do
      if entries[i].Kind <> memoKindGoal then
      begin
        SetLength(kept, Length(kept) + 1);
        kept[High(kept)] := entries[i];
      end;
    Result := SaveAllLocked(kept);
    if not Result then
      err := '写入摘要文件失败';
  finally
    FLock.Leave;
  end;
end;

{ 必须在 FLock 里调。老目录 .wzx/memo 有记忆、新目录还没有时，先把老内容整份
  搬到新文件再追加；否则新文件非空后 LoadLocked 不再回落老目录，旧记录会
  "看起来丢了"。老文件不删，安全可回退。 }
function TMemoStore.AppendEntryLocked(const e: TMemoEntry): Boolean;
var
  o: TJSONObject;
  legacyRaw: string;
begin
  Result := False;
  o := MemoToJSON(e);
  try
    o.CompressedJSON := True;
    EnsureDir(FRoot);
    if ReadFileText(FileName) = '' then
    begin
      legacyRaw := '';
      if FLegacyRoot <> '' then
        legacyRaw := ReadFileText(LegacyFileName);
      if legacyRaw <> '' then
      begin
        if Copy(legacyRaw, Length(legacyRaw), 1) <> #10 then
          legacyRaw := legacyRaw + #10;
        WriteFileText(FileName, legacyRaw);
      end;
    end;
    Result := AppendFileText(FileName, o.AsJSON + #10);
  finally
    o.Free;
  end;
end;

function TMemoStore.Add(const text, kind: string; out err: string): string;
var
  t, k: string;
  entries: TMemoEntryArr;
  kept: TMemoEntryArr;
  e: TMemoEntry;
  i, n: Integer;
begin
  Result := '';
  err := '';
  t := TrimU(text);
  if t = '' then
  begin
    err := '内容不能为空';
    Exit;
  end;
  k := kind;
  if (k <> memoKindGoal) and (k <> memoKindNote) and (k <> memoKindLog) then
    k := memoKindNote;

  FLock.Enter;
  try
    if not FEnabled then
    begin
      err := '摘要记忆不可用（工作目录未设置）';
      Exit;
    end;
    if k = memoKindGoal then
    begin
      // 目的只保留一条，不会越写越长
      entries := LoadLocked;
      kept := nil;
      e.Date := NowStamp;
      e.Kind := memoKindGoal;
      e.Memory := t;
      SetLength(kept, 1);
      kept[0] := e;
      for i := 0 to High(entries) do
        if entries[i].Kind <> memoKindGoal then
        begin
          SetLength(kept, Length(kept) + 1);
          kept[High(kept)] := entries[i];
        end;
      if not SaveAllLocked(kept) then
      begin
        err := '写入摘要文件失败';
        Exit;
      end;
      Exit('工作目的已更新。');
    end;
    e.Date := NowStamp;
    e.Kind := k;
    e.Memory := t;
    if not AppendEntryLocked(e) then
    begin
      err := '写入摘要文件失败';
      Exit;
    end;
    n := 0;
    entries := LoadLocked;
    for i := 0 to High(entries) do
      if entries[i].Kind <> memoKindGoal then
        Inc(n);
    Result := Format('已记下（本会话共 %d 条摘要）。', [n]);
  finally
    FLock.Leave;
  end;
end;

function TMemoStore.AddLogEntry(const text: string; out idx: Integer): Boolean;
var
  t: string;
  e: TMemoEntry;
  all: TMemoEntryArr;
begin
  Result := False;
  idx := -1;
  t := TrimU(text);
  if t = '' then
    Exit;
  FLock.Enter;
  try
    try
      if not FEnabled then
        Exit;
      e.Date := NowStamp;
      e.Kind := memoKindLog;
      e.Memory := t;
      if not AppendEntryLocked(e) then
        Exit;
      all := LoadLocked;
      idx := Length(all) - 1;   // 最后一条就是刚追加的这条
      Result := idx >= 0;
    except
      // 摘要文件写不进去（只读目录、磁盘满）不影响本轮对话
      Result := False;
      idx := -1;
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TMemoStore.UpdateLogEntry(idx: Integer; const text: string);
var
  t: string;
  entries: TMemoEntryArr;
  i: Integer;
begin
  t := TrimU(text);
  if t = '' then
    Exit;
  FLock.Enter;
  try
    try
      if not FEnabled then
        Exit;
      entries := LoadLocked;
      if (idx < 0) or (idx > High(entries)) or (entries[idx].Kind <> memoKindLog) then
      begin
        { 索引失效（用户清了摘要 / 换过工作目录）时退回最后一条流水。
          连流水都没有就别再新建一条：AddLogEntry 已经写过，重复写只会留两条。 }
        idx := -1;
        for i := High(entries) downto 0 do
          if entries[i].Kind = memoKindLog then
          begin
            idx := i;
            Break;
          end;
        if idx < 0 then
          Exit;
      end;
      if entries[idx].Memory = t then
        Exit;
      entries[idx].Memory := t;
      SaveAllLocked(entries);
    except
      // 同上：流水写失败不该打断正在进行的回答
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TMemoStore.AddLog(const text: string);
var
  idx: Integer;
begin
  AddLogEntry(text, idx);
end;

function TMemoStore.Delete(const indices: array of Integer; out err: string): string;
var
  entries, keep: TMemoEntryArr;
  sorted: array of Integer;
  i, j, t: Integer;
begin
  Result := '';
  err := '';
  FLock.Enter;
  try
    if not FEnabled then
    begin
      err := '摘要记忆不可用';
      Exit;
    end;
    entries := LoadLocked;
    if Length(indices) = 0 then
    begin
      err := '未指定要删除的索引';
      Exit;
    end;
    for i := 0 to High(indices) do
      if (indices[i] < 0) or (indices[i] > High(entries)) then
      begin
        err := Format('索引 %d 越界（0-%d）', [indices[i], Length(entries) - 1]);
        Exit;
      end;
    SetLength(sorted, Length(indices));
    for i := 0 to High(indices) do
      sorted[i] := indices[i];
    for i := 0 to High(sorted) - 1 do
      for j := 0 to High(sorted) - 1 - i do
        if sorted[j] < sorted[j + 1] then
        begin
          t := sorted[j];
          sorted[j] := sorted[j + 1];
          sorted[j + 1] := t;
        end;
    for i := 0 to High(sorted) do
    begin
      keep := nil;
      for j := 0 to High(entries) do
        if j <> sorted[i] then
        begin
          SetLength(keep, Length(keep) + 1);
          keep[High(keep)] := entries[j];
        end;
      entries := keep;
    end;
    if not SaveAllLocked(entries) then
    begin
      err := '写入摘要文件失败';
      Exit;
    end;
    Result := Format('已删除 %d 条，剩余 %d 条。', [Length(indices), Length(entries)]);
  finally
    FLock.Leave;
  end;
end;

function TMemoStore.Clear: Boolean;
var
  parent: string;
begin
  FLock.Enter;
  try
    Result := True;
    if not FEnabled then
      Exit;
    // 清空是「删掉这份摘要」，不是「留一份空的」
    if not RemoveFileU(FileName) then
      Exit(False);
    RemoveDirIfEmpty(FRoot);
    parent := ExtractFileDir(FRoot);
    if parent <> '' then
      RemoveDirIfEmpty(parent);
  finally
    FLock.Leave;
  end;
end;

function TMemoStore.Count: Integer;
var
  all: TMemoEntryArr;
  i: Integer;
begin
  // 只数「结论摘要」：自动流水是程序记的，不该算进用户看到的摘要条数
  Result := 0;
  all := List;
  for i := 0 to High(all) do
    if all[i].Kind = memoKindNote then
      Inc(Result);
end;

function TMemoStore.Prompt: string;
var
  entries: TMemoEntryArr;
  snotes, slogs: TMemoEntryArr;
  spurpose: string;
  i, base, shown, start_, omitted, total: Integer;
  sb: string;
begin
  Result := '';
  if not FEnabled then
    Exit;
  FLock.Enter;
  try
    entries := LoadLocked;
  finally
    FLock.Leave;
  end;
  spurpose := '';
  snotes := nil;
  slogs := nil;
  for i := 0 to High(entries) do
  begin
    if entries[i].Kind = memoKindGoal then
    begin
      spurpose := entries[i].Memory;
      Continue;
    end;
    if entries[i].Kind = memoKindLog then
    begin
      SetLength(slogs, Length(slogs) + 1);
      slogs[High(slogs)] := entries[i];
      Continue;
    end;
    SetLength(snotes, Length(snotes) + 1);
    snotes[High(snotes)] := entries[i];
  end;
  if (spurpose = '') and (Length(snotes) = 0) and (Length(slogs) = 0) then
    Exit;

  sb := #10#10'[SESSION PURPOSE]'#10;
  if spurpose = '' then
    sb := sb + '本会话尚未选择工作目的（界面顶部可切换）。回答时按用户的临时意图来，不必强行贴合某个方向。'#10
  else
  begin
    sb := sb + '本会话的工作目的：' + spurpose + #10;
    sb := sb + '回答与工具调用都应服务于这个目的；如果用户的要求明显偏离它，先确认再执行。'#10;
  end;

  if Length(snotes) > 0 then
  begin
    sb := sb + #10'[SESSION MEMO]'#10;
    sb := sb + '以下是你为本会话累计的摘要记忆（保存在工作目录，换会话不会串）：'#10;

    // 条目太多时只保留最近的若干条（磁盘文件本身不截断）
    base := 0;
    if Length(snotes) > memoPromptMaxEntries then
      base := Length(snotes) - memoPromptMaxEntries;
    shown := Length(snotes) - base;

    // 从后往前取，直到超出字符上限
    total := 0;
    start_ := 0;
    for i := shown - 1 downto 0 do
    begin
      total := total + UTF8Len(snotes[base + i].Memory) + 40;
      if total > memoPromptMaxChars then
      begin
        start_ := i + 1;
        Break;
      end;
    end;
    omitted := base + start_;
    if omitted > 0 then
      sb := sb + Format('（更早的 %d 条已省略，需要时用 memo_list 查看）'#10, [omitted]);
    for i := start_ to shown - 1 do
      sb := sb + Format('[%d] (%s) %s'#10,
        [i - start_, snotes[base + i].Date, snotes[base + i].Memory]);
    sb := sb + '继续推进这件事时，先把新的结论用 memo_add 追加进来，再回答用户。'#10;
  end;

  { 自动流水：程序每轮记一行「问了什么 / 答了什么」，只带最近若干条。
    它和上面的结论摘要分开，就是为了不让流水把结论挤掉。 }
  if Length(slogs) > 0 then
  begin
    sb := sb + #10'[SESSION LOG]'#10;
    sb := sb + '本会话最近的对话流水（由程序自动记录，不是结论，只用来回忆「之前聊到哪」）：'#10;
    base := 0;
    if Length(slogs) > memoLogPromptMax then
      base := Length(slogs) - memoLogPromptMax;
    for i := base to High(slogs) do
      sb := sb + '· ' + MemoClip(slogs[i].Memory, memoLogClip) + #10;
  end;
  Result := sb;
end;

end.
