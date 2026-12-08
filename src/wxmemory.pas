unit wxmemory;
{ 全局记忆 + 会话存档。
    <root>/global/memory.jsonl            全局记忆（跨会话）
    <root>/sessions/<id>/messages.jsonl   会话消息
    <root>/sessions/<id>/archive.jsonl    被上下文折叠掉的原文
    <root>/sessions/<id>/session.json     会话级设置（工作目录）
  记忆不再限制长度：真正的约束交给上下文折叠。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, SyncObjs, fpjson, jsonparser, wxtypes, wxutil;

type
  TMemoryEntry = record
    Date: string;
    Memory: string;
  end;
  TMemoryEntryArr = array of TMemoryEntry;

  TSessionMeta = record
    WorkDir: string;
    DefaultDir: Boolean;
    { 本会话累计消耗的 token。usage 只在上游响应里给一次，不存下来的话
      重启后侧栏就是 0 tok，进度条也就没意义了。 }
    Tokens: Integer;
    { 累计输入 / 输出拆分。状态栏按「总值」显示入 / 出，重启后也得接得上，
      所以跟 Tokens 一起落盘。老 session.json 没这两个键，读出来是 0。 }
    TokensIn: Integer;
    TokensOut: Integer;
    { 缓存命中累计（UsageUnknown = 这家接口没给）。跟 Tokens 一起落盘，
      否则重启后命中率会退回「接口未提供」。 }
    CacheHit: Integer;
    CacheMiss: Integer;
    Cached: Integer;
    { 逐轮算好的命中率分母。老 session.json 没有这键，读到 0 时按旧口径兜底。 }
    CachePrompt: Integer;
    { 用户手动改过的会话名。空 = 还没改过，继续用 agent 从首条消息
      自动生成的那个标题（改回空串就是「恢复自动标题」）。 }
    Title: string;
    { 自动标题（由首条用户消息生成）落盘一份。上下文折叠会把最早那几轮
      挪进 archive、正文里只剩折叠摘要，重新加载时按消息再推一遍就会
      拿「折叠后的第一条提问」当标题，侧栏名字就变了。所以第一次算出来
      就存下来，重启后原样用。 }
    AutoTitle: string;
    { 归档：从侧栏主列表收起来，消息一条不删，随时能取消归档 }
    Archived: Boolean;
  end;

  TSessionSnapshot = record
    ID: string;
    Messages: TMessageArr;
    ModTime: TDateTime;
    Meta: TSessionMeta;
  end;
  TSessionSnapshotArr = array of TSessionSnapshot;

  TMemoryStore = class
  private
    FLock: TCriticalSection;
    FRoot: string;
    { FEnabled 只管「全局记忆」这项功能（GLOBAL MEMORY / memory_add 等）。
      会话历史是独立的持久化能力，关掉记忆不该把历史对话一起藏起来、也不该
      停止保存新对话，所以会话相关方法一律看 FStoreReady。 }
    FEnabled: Boolean;
    FStoreReady: Boolean;
    function GlobalFile: string;
    function LoadLocked: TMemoryEntryArr;
    function SaveAllLocked(const entries: TMemoryEntryArr): Boolean;
    function LoadMetaLocked(const id: string): TSessionMeta;
  public
    constructor Create(const root: string);
    destructor Destroy; override;
    property Root: string read FRoot;
    procedure SetEnabled(b: Boolean);
    function Enabled: Boolean;
    function List: TMemoryEntryArr;
    function Add(const text: string; out err: string): string;
    function Update(index: Integer; const text: string; out err: string): Boolean;
    function DeleteEntry(const indices: array of Integer; out err: string): string;
    function Prompt: string;
    function Count: Integer;

    function SessionDir(const id: string): string;
    procedure SaveSession(const id: string; const msgs: TMessageArr);
    procedure AppendArchive(const id: string; const msgs: TMessageArr);
    procedure DeleteSession(const id: string);
    procedure SaveSessionMeta(const id: string; const meta: TSessionMeta);
    function LoadSessionMeta(const id: string): TSessionMeta;
    function LoadSessions: TSessionSnapshotArr;
  end;

{ 缓存字段默认「没给」。所有新建 meta 的地方先调它，别让 record 局部变量带随机值。 }
function EmptySessionMeta: TSessionMeta;

implementation

function EmptySessionMeta: TSessionMeta;
begin
  Result.WorkDir := '';
  Result.AutoTitle := '';
  Result.DefaultDir := False;
  Result.Tokens := 0;
  Result.TokensIn := 0;
  Result.TokensOut := 0;
  Result.CacheHit := UsageUnknown;
  Result.CacheMiss := UsageUnknown;
  Result.Cached := UsageUnknown;
  Result.CachePrompt := 0;
  Result.Title := '';
  Result.Archived := False;
end;

function EntryToJSON(const e: TMemoryEntry): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Add('date', e.Date);
  Result.Add('memory', e.Memory);
end;

constructor TMemoryStore.Create(const root: string);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FRoot := root;
  FStoreReady := root <> '';
  FEnabled := FStoreReady;
  if FStoreReady then
  begin
    EnsureDir(PathJoin(FRoot, 'global'));
    EnsureDir(PathJoin(FRoot, 'sessions'));
  end;
end;

destructor TMemoryStore.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

function TMemoryStore.GlobalFile: string;
begin
  Result := PathJoin(PathJoin(FRoot, 'global'), 'memory.jsonl');
end;

procedure TMemoryStore.SetEnabled(b: Boolean);
begin
  FLock.Enter;
  try
    FEnabled := b;
  finally
    FLock.Leave;
  end;
end;

function TMemoryStore.Enabled: Boolean;
begin
  FLock.Enter;
  try
    Result := FEnabled;
  finally
    FLock.Leave;
  end;
end;

function TMemoryStore.LoadLocked: TMemoryEntryArr;
var
  raw: string;
  lines: TStrArr;
  i: Integer;
  p: TJSONParser;
  d: TJSONData;
  o: TJSONObject;
  e: TMemoryEntry;
begin
  Result := nil;
  if not FEnabled then
    Exit;
  raw := ReadFileText(GlobalFile);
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
        e.Memory := o.Get('memory', '');
        if e.Memory <> '' then
        begin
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

function TMemoryStore.SaveAllLocked(const entries: TMemoryEntryArr): Boolean;
var
  i: Integer;
  o: TJSONObject;
  sb: string;
begin
  sb := '';
  for i := 0 to High(entries) do
  begin
    o := EntryToJSON(entries[i]);
    try
      o.CompressedJSON := True;
      sb := sb + o.AsJSON + #10;
    finally
      o.Free;
    end;
  end;
  Result := WriteFileText(GlobalFile, sb);
end;

function TMemoryStore.List: TMemoryEntryArr;
begin
  FLock.Enter;
  try
    Result := LoadLocked;
  finally
    FLock.Leave;
  end;
end;

function TMemoryStore.Count: Integer;
begin
  Result := Length(List);
end;

function TMemoryStore.Add(const text: string; out err: string): string;
var
  t: string;
  entries: TMemoryEntryArr;
  e: TMemoryEntry;
  o: TJSONObject;
  line: string;
begin
  Result := '';
  err := '';
  t := TrimU(text);
  if t = '' then
  begin
    err := 'memory 不能为空';
    Exit;
  end;
  FLock.Enter;
  try
    if not FEnabled then
    begin
      err := '记忆功能已关闭（可在设置里开启）';
      Exit;
    end;
    entries := LoadLocked;
    e.Date := NowStamp;
    e.Memory := t;
    o := EntryToJSON(e);
    try
      o.CompressedJSON := True;
      line := o.AsJSON + #10;
    finally
      o.Free;
    end;
    EnsureDir(PathJoin(FRoot, 'global'));
    if not AppendFileText(GlobalFile, line) then
    begin
      err := '写入记忆文件失败';
      Exit;
    end;
    Result := Format('已记住（共 %d 条）。', [Length(entries) + 1]);
  finally
    FLock.Leave;
  end;
end;

function TMemoryStore.Update(index: Integer; const text: string; out err: string): Boolean;
var
  t: string;
  entries: TMemoryEntryArr;
begin
  Result := False;
  err := '';
  t := TrimU(text);
  if t = '' then
  begin
    err := 'memory 不能为空';
    Exit;
  end;
  FLock.Enter;
  try
    if not FEnabled then
    begin
      err := '记忆功能已关闭';
      Exit;
    end;
    entries := LoadLocked;
    if (index < 0) or (index > High(entries)) then
    begin
      err := Format('索引越界（0-%d）', [Length(entries) - 1]);
      Exit;
    end;
    entries[index].Memory := t;
    entries[index].Date := NowStamp;
    if not SaveAllLocked(entries) then
    begin
      err := '写入记忆文件失败';
      Exit;
    end;
    Result := True;
  finally
    FLock.Leave;
  end;
end;

function TMemoryStore.DeleteEntry(const indices: array of Integer; out err: string): string;
var
  entries: TMemoryEntryArr;
  sorted: array of Integer;
  i, j, t: Integer;
  keep: TMemoryEntryArr;
begin
  Result := '';
  err := '';
  FLock.Enter;
  try
    if not FEnabled then
    begin
      err := '记忆功能已关闭';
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
    // 从大到小删，避免索引漂移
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
      err := '写入记忆文件失败';
      Exit;
    end;
    Result := Format('已删除 %d 条，剩余 %d 条。', [Length(indices), Length(entries)]);
  finally
    FLock.Leave;
  end;
end;

function TMemoryStore.Prompt: string;
var
  entries: TMemoryEntryArr;
  i: Integer;
  sb: string;
begin
  Result := '';
  FLock.Enter;
  try
    if not FEnabled then
      Exit;
    entries := LoadLocked;
  finally
    FLock.Leave;
  end;
  if Length(entries) = 0 then
    Exit;
  sb := #10#10'[GLOBAL MEMORY]'#10 +
    '以下是跨会话保存的用户事实与偏好，回答时优先遵守：'#10;
  for i := 0 to High(entries) do
    sb := sb + Format('[%d] (%s) %s'#10, [i, entries[i].Date, entries[i].Memory]);
  Result := sb;
end;

// ------------------------------------------------------------ 会话持久化

function TMemoryStore.SessionDir(const id: string): string;
begin
  Result := PathJoin(PathJoin(FRoot, 'sessions'), id);
end;

procedure TMemoryStore.SaveSession(const id: string; const msgs: TMessageArr);
begin
  if (not FStoreReady) or (id = '') then
    Exit;
  FLock.Enter;
  try
    EnsureDir(SessionDir(id));
    WriteFileText(PathJoin(SessionDir(id), 'messages.jsonl'), MessagesToJSONL(msgs));
  finally
    FLock.Leave;
  end;
end;

procedure TMemoryStore.AppendArchive(const id: string; const msgs: TMessageArr);
begin
  if (not FStoreReady) or (id = '') or (Length(msgs) = 0) then
    Exit;
  FLock.Enter;
  try
    EnsureDir(SessionDir(id));
    AppendFileText(PathJoin(SessionDir(id), 'archive.jsonl'), MessagesToJSONL(msgs));
  finally
    FLock.Leave;
  end;
end;

procedure TMemoryStore.DeleteSession(const id: string);
begin
  if (not FStoreReady) or (id = '') then
    Exit;
  FLock.Enter;
  try
    RemoveDirTree(SessionDir(id));
  finally
    FLock.Leave;
  end;
end;

procedure TMemoryStore.SaveSessionMeta(const id: string; const meta: TSessionMeta);
var
  o: TJSONObject;
begin
  if (not FStoreReady) or (id = '') then
    Exit;
  FLock.Enter;
  try
    EnsureDir(SessionDir(id));
    o := TJSONObject.Create;
    try
      if meta.WorkDir <> '' then
        o.Add('workdir', meta.WorkDir);
      if meta.DefaultDir then
        o.Add('default_dir', True);
      if meta.Tokens > 0 then
        o.Add('tokens', meta.Tokens);
      if meta.TokensIn > 0 then
        o.Add('tokens_in', meta.TokensIn);
      if meta.TokensOut > 0 then
        o.Add('tokens_out', meta.TokensOut);
      { 只有接口真的给过缓存数据才写；-1 表示「没给」，不落盘 }
      if meta.CacheHit >= 0 then
        o.Add('cache_hit', meta.CacheHit);
      if meta.CacheMiss >= 0 then
        o.Add('cache_miss', meta.CacheMiss);
      if meta.Cached >= 0 then
        o.Add('cached_tokens', meta.Cached);
      if meta.CachePrompt > 0 then
        o.Add('cache_prompt', meta.CachePrompt);
      { 重命名与归档都只在「有值」时写，老会话的 session.json 不会平白长两行 }
      if meta.Title <> '' then
        o.Add('title', meta.Title);
      if meta.AutoTitle <> '' then
        o.Add('autotitle', meta.AutoTitle);
      if meta.Archived then
        o.Add('archived', True);
      o.CompressedJSON := True;
      WriteFileText(PathJoin(SessionDir(id), 'session.json'), o.AsJSON + #10);
    finally
      o.Free;
    end;
  finally
    FLock.Leave;
  end;
end;

function TMemoryStore.LoadMetaLocked(const id: string): TSessionMeta;
var
  raw: string;
  p: TJSONParser;
  d: TJSONData;
  o: TJSONObject;
begin
  Result := EmptySessionMeta;
  raw := ReadFileText(PathJoin(SessionDir(id), 'session.json'));
  if raw = '' then
    Exit;
  p := TJSONParser.Create(raw, []);
  try
    try
      d := p.Parse;
    except
      d := nil;
    end;
    if (d <> nil) and (d.JSONType = jtObject) then
    begin
      o := TJSONObject(d);
      Result.WorkDir := o.Get('workdir', '');
      Result.DefaultDir := o.Get('default_dir', False);
      Result.Tokens := o.Get('tokens', 0);
      Result.TokensIn := o.Get('tokens_in', 0);
      Result.TokensOut := o.Get('tokens_out', 0);
      Result.CacheHit := o.Get('cache_hit', UsageUnknown);
      Result.CacheMiss := o.Get('cache_miss', UsageUnknown);
      Result.Cached := o.Get('cached_tokens', UsageUnknown);
      Result.CachePrompt := o.Get('cache_prompt', 0);
      Result.Title := o.Get('title', '');
      Result.AutoTitle := o.Get('autotitle', '');
      Result.Archived := o.Get('archived', False);
    end;
    d.Free;
  finally
    p.Free;
  end;
end;

function TMemoryStore.LoadSessionMeta(const id: string): TSessionMeta;
begin
  Result := EmptySessionMeta;
  if (not FStoreReady) or (id = '') then
    Exit;
  FLock.Enter;
  try
    Result := LoadMetaLocked(id);
  finally
    FLock.Leave;
  end;
end;

function CompareSnapshotsByTime(Item1, Item2: Pointer): Integer;
var
  A, B: ^TSessionSnapshot;
begin
  A := Item1;
  B := Item2;
  if A^.ModTime < B^.ModTime then
    Result := -1
  else if A^.ModTime > B^.ModTime then
    Result := 1
  else
    Result := 0;
end;

function TMemoryStore.LoadSessions: TSessionSnapshotArr;
var
  base: string;
  { 历史会话是聊天记录，不是「记忆功能」：即使 memory.enabled=false，
    启动也要把旧对话读回来，否则侧栏空得像换了台机器。 }
  dirs: TDirEntryArr;
  i: Integer;
  file_: string;
  raw: string;
  msgs: TMessageArr;
  snap: TSessionSnapshot;
  j, k: Integer;
  tmp: TSessionSnapshot;
begin
  Result := nil;
  if not FStoreReady then
    Exit;
  FLock.Enter;
  try
    base := PathJoin(FRoot, 'sessions');
    dirs := ListDir(base, True);
    for i := 0 to High(dirs) do
    begin
      file_ := PathJoin(PathJoin(base, dirs[i].Name), 'messages.jsonl');
      raw := ReadFileText(file_);
      if raw = '' then
        Continue;
      msgs := MessagesFromJSONL(raw);
      // Role 为空的坏行丢掉
      SetLength(msgs, Length(msgs));
      if Length(msgs) = 0 then
        Continue;
      snap.ID := dirs[i].Name;
      snap.Messages := msgs;
      snap.ModTime := dirs[i].Modified;
      snap.Meta := LoadMetaLocked(dirs[i].Name);
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := snap;
    end;
    // 按修改时间升序（新的在后）
    for j := 0 to High(Result) - 1 do
      for k := 0 to High(Result) - 1 - j do
        if Result[k].ModTime > Result[k + 1].ModTime then
        begin
          tmp := Result[k];
          Result[k] := Result[k + 1];
          Result[k + 1] := tmp;
        end;
  finally
    FLock.Leave;
  end;
end;

end.
