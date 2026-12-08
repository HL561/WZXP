unit wxtypes;
{ 会话与模型协议的数据结构：
  Message / ToolCall / Usage / Result，以及它们的 JSON 互转。
  字段名与 messages.jsonl 和模型协议保持一致，便于直接复用。 }

{$mode objfpc}{$H+}{$codepage utf8}{$modeswitch advancedrecords}

interface

uses
  SysUtils, Classes, fpjson, jsonparser, wxutil, wxi18n;

type
  TToolCall = record
    ID: string;
    Name: string;
    Arguments: string;
  end;

  TToolCallArr = array of TToolCall;

  TMessage = record
    Role: string;         // system / user / assistant / tool
    Content: string;
    ToolCalls: TToolCallArr;
    ToolCallID: string;   // 仅 tool
    Name: string;         // 仅 tool
    { 这条消息附带的本地图片路径（用户的截图 / 上传图）。
      这里只存路径不存 data URI：messages.jsonl 是要落盘的，几张 300KB 的图
      base64 之后一人一份，会话文件立刻涨到几十 MB，回放也慢。
      真正发给接口的 base64 由 wxvision 按当前上限现场压缩并缓存，
      换模型 / 改上限之后重新压一次就是对的，旧会话也不会留着过期的尺寸。 }
    Images: TStrArr;
    { show_image 的产物：只画在对话区，**不发给模型**。
      跟 Images 分开是因为 Images 会被 wxprovider 拼成 image_url 发出去，
      而这个字段只落盘（messages.jsonl 的 shown_images），重开会话照样能看到缩略图。 }
    ShownImages: TStrArr;
  end;

  TMessageArr = array of TMessage;

  TUsage = record
    PromptTokens: Integer;
    CompletionTokens: Integer;
    TotalTokens: Integer;
    { 缓存命中数据。各家字段名不统一，而且不是所有接口都返回。
      UsageUnknown(-1) = 这家接口没给，和「命中 0」是两回事：
      0 要显示 0%，-1 要显示「该接口未提供」。 }
    CacheHitTokens: Integer;
    CacheMissTokens: Integer;
    CachedTokens: Integer;
    { 逐轮算出的「命中率分母」累计。不能拿 PromptTokens 总数当分母：
      有的网关把 prompt_tokens 报成「不含缓存的新增输入」，累计下来
      cached 会比 prompt 还大。每轮先定分母再累加，口径才不会串。 }
    CachePromptTokens: Integer;
  end;

  TProviderResult = record
    Text: string;
    Reasoning: string;
    ToolCalls: TToolCallArr;
    Usage: TUsage;
    HasUsage: Boolean;
    Finish: string;
  end;

const
  RoleSystem    = 'system';
  RoleUser      = 'user';
  RoleAssistant = 'assistant';
  RoleTool      = 'tool';
  UsageUnknown  = -1;

function NewToolCall(const AID, AName, AArgs: string): TToolCall;
function NewMessage(const ARole, AContent: string): TMessage;
procedure AddMessage(var A: TMessageArr; const M: TMessage);
function IsEmptyMsg(const M: TMessage): Boolean;
{ 给消息挂一张图。同一条消息重复挂同一个路径只算一张 —— 模型会按「客户端
  第几张图」来解释「看图」「第一张」，重复送同一张只会白烧 token。 }
procedure AttachImage(var M: TMessage; const path: string);
{ 同 AttachImage，但挂在「只给用户看」那一栏：不会发给模型 }
procedure AttachShownImage(var M: TMessage; const path: string);
{ 「这条消息带了几张图」的文字后缀，给界面和 History 回放用 }
function MessageImageNote(const M: TMessage): string;

{ 缓存字段默认是「没给」，不是 0。所有新建 TUsage 的地方都从这里起步。 }
function EmptyUsage: TUsage;
{ 把一次响应里的缓存数据并进累计值：这轮没给的字段不参与累加。
  分母按「这一轮」先算好再加进 CachePromptTokens，避免不同接口的口径混在一起。 }
procedure MergeUsageCache(var acc: TUsage; const one: TUsage);
{ 归一到「命中了多少输入 token」：DeepSeek 给 hit，OpenAI 系给 cached_tokens。 }
function UsageHitOf(const u: TUsage): Integer;
{ 单次响应的命中率分母：DeepSeek 用 hit+miss；OpenAI 系用 prompt，
  但网关若把 cached 单独报在 prompt 之外，就要补上 hit。 }
function TurnCachePrompt(const u: TUsage): Integer;
{ 命中率百分比；UsageUnknown 表示算不出来。hit / prompt 供界面拼「512 / 664」。 }
function UsageCacheRate(const u: TUsage; out hit, prompt: Integer): Integer;

// ---- JSON ----
function ToolCallToJSON(const TC: TToolCall): TJSONObject;
function ToolCallFromJSON(O: TJSONObject): TToolCall;
function MessageToJSON(const M: TMessage): TJSONObject;
function MessageFromJSON(O: TJSONObject): TMessage;
function MessagesToJSON(const Msgs: TMessageArr): TJSONArray;
function MessagesFromJSON(A: TJSONArray): TMessageArr;
function MessagesToJSONL(const Msgs: TMessageArr): string;
function MessagesFromJSONL(const S: string): TMessageArr;

// 系统消息通常只有一条，取第一条
function SystemMessageIndex(const Msgs: TMessageArr): Integer;

implementation

function NewToolCall(const AID, AName, AArgs: string): TToolCall;
begin
  Result.ID := AID;
  Result.Name := AName;
  Result.Arguments := AArgs;
end;

function NewMessage(const ARole, AContent: string): TMessage;
begin
  Result.Role := ARole;
  Result.Content := AContent;
  Result.ToolCalls := nil;
  Result.ToolCallID := '';
  Result.Name := '';
  Result.Images := nil;
  Result.ShownImages := nil;
end;

procedure AttachImage(var M: TMessage; const path: string);
var
  i, n: Integer;
begin
  if Trim(path) = '' then
    Exit;
  for i := 0 to High(M.Images) do
    if SameText(M.Images[i], path) then
      Exit;
  n := Length(M.Images);
  SetLength(M.Images, n + 1);
  M.Images[n] := path;
end;

procedure AttachShownImage(var M: TMessage; const path: string);
var
  i, n: Integer;
begin
  if Trim(path) = '' then
    Exit;
  for i := 0 to High(M.ShownImages) do
    if SameText(M.ShownImages[i], path) then
      Exit;
  n := Length(M.ShownImages);
  SetLength(M.ShownImages, n + 1);
  M.ShownImages[n] := path;
end;

function MessageImageNote(const M: TMessage): string;
var
  n: Integer;
begin
  n := Length(M.Images);
  if n <= 0 then
    Exit('');
  Result := Format(Tr('［附带 %d 张图片］', '[%d image(s) attached]'), [n]);
end;

procedure AddMessage(var A: TMessageArr; const M: TMessage);
var
  n: Integer;
begin
  n := Length(A);
  SetLength(A, n + 1);
  A[n] := M;
end;

function IsEmptyMsg(const M: TMessage): Boolean;
begin
  Result := (M.Role = '') and (M.Content = '') and
    (Length(M.ToolCalls) = 0) and (Length(M.Images) = 0);
end;

function EmptyUsage: TUsage;
begin
  Result.PromptTokens := 0;
  Result.CompletionTokens := 0;
  Result.TotalTokens := 0;
  Result.CacheHitTokens := UsageUnknown;
  Result.CacheMissTokens := UsageUnknown;
  Result.CachedTokens := UsageUnknown;
  Result.CachePromptTokens := 0;
end;

procedure MergeUsageCache(var acc: TUsage; const one: TUsage);
  procedure Add(var a: Integer; b: Integer);
  begin
    if b < 0 then
      Exit;                       // 这一轮接口没给，别把「没给」当成 0 加进去
    if a < 0 then
      a := b
    else
      a := a + b;
  end;
var
  hit, den: Integer;
begin
  { 命中数统一并到 CacheHitTokens：DeepSeek 的 hit 和 OpenAI 系的 cached
    都算命中，以后 UsageHitOf 只读这一个累计值，不会漏掉另一家的轮次。 }
  hit := UsageHitOf(one);
  Add(acc.CacheHitTokens, hit);
  Add(acc.CacheMissTokens, one.CacheMissTokens);
  Add(acc.CachedTokens, one.CachedTokens);
  den := TurnCachePrompt(one);
  if den > 0 then
    Inc(acc.CachePromptTokens, den);
end;

function UsageHitOf(const u: TUsage): Integer;
begin
  if u.CacheHitTokens >= 0 then
    Result := u.CacheHitTokens
  else
    Result := u.CachedTokens;      // 可能是 UsageUnknown，正好表示「没给」
end;

function TurnCachePrompt(const u: TUsage): Integer;
var
  hit: Integer;
begin
  hit := UsageHitOf(u);
  if hit < 0 then
    Exit(0);
  if (u.CacheHitTokens >= 0) and (u.CacheMissTokens >= 0) then
    Exit(u.CacheHitTokens + u.CacheMissTokens);   // DeepSeek：hit+miss 就是这次输入
  if u.PromptTokens >= hit then
    Exit(u.PromptTokens);                         // 标准 OpenAI：cached 是 prompt 的子集
  { 有些兼容网关（如 qwen 的 token-plan 端点）把命中量单独报，
    prompt_tokens 只算没命中的新增输入，这时分母要补回 hit。 }
  Result := u.PromptTokens + hit;
end;

function UsageCacheRate(const u: TUsage; out hit, prompt: Integer): Integer;
begin
  hit := UsageHitOf(u);
  prompt := u.CachePromptTokens;
  if (hit < 0) or (prompt <= 0) then
    Exit(UsageUnknown);
  Result := Int64(hit) * 100 div prompt;
  if Result < 0 then
    Result := 0;
  if Result > 100 then
    Result := 100;
end;

function ToolCallToJSON(const TC: TToolCall): TJSONObject;
var
  fn: TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Add('id', TC.ID);
  Result.Add('type', 'function');
  fn := TJSONObject.Create;
  fn.Add('name', TC.Name);
  fn.Add('arguments', TC.Arguments);
  Result.Add('function', fn);
end;

function ToolCallFromJSON(O: TJSONObject): TToolCall;
var
  fn: TJSONObject;
begin
  Result.ID := '';
  Result.Name := '';
  Result.Arguments := '';
  if O = nil then
    Exit;
  Result.ID := O.Get('id', '');
  fn := O.Find('function', jtObject) as TJSONObject;
  if fn <> nil then
  begin
    Result.Name := fn.Get('name', '');
    Result.Arguments := fn.Get('arguments', '');
  end
  else
  begin
    // 有些实现把 name/arguments 放在顶层
    Result.Name := O.Get('name', '');
    Result.Arguments := O.Get('arguments', '');
  end;
end;

function MessageToJSON(const M: TMessage): TJSONObject;
var
  arr: TJSONArray;
  i: Integer;
begin
  Result := TJSONObject.Create;
  Result.Add('role', M.Role);
  Result.Add('content', M.Content);
  if Length(M.ToolCalls) > 0 then
  begin
    arr := TJSONArray.Create;
    for i := 0 to High(M.ToolCalls) do
      arr.Add(ToolCallToJSON(M.ToolCalls[i]));
    Result.Add('tool_calls', arr);
  end;
  { 只在真有图时才写这个键：老会话文件里没有 images 字段，读进来是空数组，
     写回去也不该凭空长出一个 "images": [] 来把文件改花。 }
  if Length(M.Images) > 0 then
  begin
    arr := TJSONArray.Create;
    for i := 0 to High(M.Images) do
      arr.Add(M.Images[i]);
    Result.Add('images', arr);
  end;
  { 只给用户看的图（show_image）：单独一个键，不参与请求序列化 }
  if Length(M.ShownImages) > 0 then
  begin
    arr := TJSONArray.Create;
    for i := 0 to High(M.ShownImages) do
      arr.Add(M.ShownImages[i]);
    Result.Add('shown_images', arr);
  end;
  if M.ToolCallID <> '' then
    Result.Add('tool_call_id', M.ToolCallID);
  if M.Name <> '' then
    Result.Add('name', M.Name);
end;

function MessageFromJSON(O: TJSONObject): TMessage;
var
  arr: TJSONArray;
  i: Integer;
  ct: TJSONData;
begin
  Result := NewMessage('', '');
  if O = nil then
    Exit;
  Result.Role := O.Get('role', '');
  Result.Content := O.Get('content', '');
  Result.ToolCallID := O.Get('tool_call_id', '');
  Result.Name := O.Get('name', '');
  ct := O.Find('images');
  if (ct <> nil) and (ct.JSONType = jtArray) then
  begin
    arr := TJSONArray(ct);
    for i := 0 to arr.Count - 1 do
      if arr.Items[i].JSONType = jtString then
        AttachImage(Result, arr.Items[i].AsString);
  end;
  ct := O.Find('shown_images');
  if (ct <> nil) and (ct.JSONType = jtArray) then
  begin
    arr := TJSONArray(ct);
    for i := 0 to arr.Count - 1 do
      if arr.Items[i].JSONType = jtString then
        AttachShownImage(Result, arr.Items[i].AsString);
  end;
  ct := O.Find('tool_calls');
  if (ct <> nil) and (ct.JSONType = jtArray) then
  begin
    arr := TJSONArray(ct);
    SetLength(Result.ToolCalls, arr.Count);
    for i := 0 to arr.Count - 1 do
      if arr.Items[i].JSONType = jtObject then
        Result.ToolCalls[i] := ToolCallFromJSON(TJSONObject(arr.Items[i]))
      else
        Result.ToolCalls[i] := NewToolCall('', '', '');
  end;
end;

function MessagesToJSON(const Msgs: TMessageArr): TJSONArray;
var
  i: Integer;
begin
  Result := TJSONArray.Create;
  for i := 0 to High(Msgs) do
    Result.Add(MessageToJSON(Msgs[i]));
end;

function MessagesFromJSON(A: TJSONArray): TMessageArr;
var
  i: Integer;
begin
  Result := nil;
  if A = nil then
    Exit;
  SetLength(Result, A.Count);
  for i := 0 to A.Count - 1 do
    if A.Items[i].JSONType = jtObject then
      Result[i] := MessageFromJSON(TJSONObject(A.Items[i]))
    else
      Result[i] := NewMessage('', '');
end;

function MessagesToJSONL(const Msgs: TMessageArr): string;
var
  i: Integer;
  o: TJSONObject;
begin
  Result := '';
  for i := 0 to High(Msgs) do
  begin
    o := MessageToJSON(Msgs[i]);
    try
      o.CompressedJSON := True;
      Result := Result + o.AsJSON + #10;
    finally
      o.Free;
    end;
  end;
end;

function MessagesFromJSONL(const S: string): TMessageArr;
var
  lines: TStringList;
  i: Integer;
  d: TJSONData;
  p: TJSONParser;
  ln: string;
begin
  Result := nil;
  lines := TStringList.Create;
  try
    lines.Text := S;
    for i := 0 to lines.Count - 1 do
    begin
      ln := Trim(lines[i]);
      if ln = '' then
        Continue;
      p := TJSONParser.Create(ln, []);
      try
        try
          d := p.Parse;
        except
          d := nil;
        end;
        if (d <> nil) and (d.JSONType = jtObject) then
          AddMessage(Result, MessageFromJSON(TJSONObject(d)));
        d.Free;
      finally
        p.Free;
      end;
    end;
  finally
    lines.Free;
  end;
end;

function SystemMessageIndex(const Msgs: TMessageArr): Integer;
var
  i: Integer;
begin
  for i := 0 to High(Msgs) do
    if Msgs[i].Role = RoleSystem then
      Exit(i);
  Result := -1;
end;

end.
