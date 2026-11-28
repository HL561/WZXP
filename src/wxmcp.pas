unit wxmcp;
{ MCP（Model Context Protocol）客户端。
   读 .mcp.json 里的 mcpServers，用 stdio 起子进程，走 JSON-RPC 2.0：
     initialize → notifications/initialized → tools/list → tools/call
   工具并入统一工具表，模型看到的是 mcp__<server>__<tool>，无需感知传输细节。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, Windows, SyncObjs, fpjson, wxutil, wxjson;

type
  TMCPTool = record
    Server: string;
    RawName: string;
    WireName: string;
    Description: string;
    Schema: string;
    ReadOnly: Boolean;
  end;
  TMCPToolArr = array of TMCPTool;

  TMCPStatus = record
    Name: string;
    Command: string;
    Ready: Boolean;
    ToolCount: Integer;
    Error: string;
  end;
  TMCPStatusArr = array of TMCPStatus;

  { 一条配置好的 MCP 服务器。Load 只解析到这里，真正起进程放到 StartAll —— 
    否则 MCP 关着的时候也会 CreateProcess，白挂着一堆空子进程。 }
  TMCPDef = record
    Name: string;
    Cmd: string;
    Args: TStrArr;
    Env: TStrArr;       // 每项形如 KEY=VALUE
  end;
  TMCPDefArr = array of TMCPDef;

  TMCPProc = class
  private
    FName: string;
    FCmd: string;
    FArgs: TStrArr;
    FEnv: TStringList;
    FhRead: THandle;
    FhWrite: THandle;
    FhProc: THandle;
    FBuf: string;
    FNextID: Integer;
    FReady: Boolean;
    FError: string;
    FTools: TMCPToolArr;
    procedure CloseAll;
    function WriteLine(const s: string): Boolean;
    function ReadLine(out line: string; TimeoutMs: Integer): Boolean;
    function Request(const method_, params: string; out result_: string; out err: string): Boolean;
    procedure Notify(const method_, params: string);
  public
    constructor Create;
    destructor Destroy; override;
    property Name: string read FName;
    property Command: string read FCmd;
    property Ready: Boolean read FReady;
    property ErrorText: string read FError;
    property Tools: TMCPToolArr read FTools;
    function Start(const aName, cmd: string; const args: TStrArr;
      env: TStringList): Boolean;
    function Initialize: Boolean;
    function ListTools: Boolean;
    function CallTool(const rawName, argsJSON: string; out out_: string; out err: string): Boolean;
  end;

  TMCPManager = class
  private
    FLock: TCriticalSection;
    FProcs: array of TMCPProc;
    FDefs: TMCPDefArr;        // .mcp.json 里读到的配置，和是否已起进程无关
    FEnabled: Boolean;
    FPath: string;
    FDisabled: TStringList;
    FLastError: string;
    function ProcByName(const name: string): TMCPProc;
  public
    constructor Create;
    destructor Destroy; override;
    property Enabled: Boolean read FEnabled;
    property ConfigPath: string read FPath;
    property LastError: string read FLastError;
    procedure SetEnabled(b: Boolean);
    function Load(const path: string; disabledNames: TStringList): Boolean;
    procedure StartAll;
    procedure StopAll;
    function Tools: TMCPToolArr;
    function Statuses: TMCPStatusArr;
    function Execute(const wireName, argsJSON: string; out err: string): string;
    procedure AppendToolDefs(A: TJSONArray);
    { 系统提示里用的 MCP 段落 }
    function Prompt: string;
  end;

function FindMCPConfig(const explicit: string): string;

implementation

function FindMCPConfig(const explicit: string): string;
var
  cands: array[0..2] of string;
  i: Integer;
  dataDir, newPath, legacy, content: string;
begin
  if explicit <> '' then
    Exit(explicit);
  { 和主配置同一套规矩：MCP 配置收进 exe 目录的 .wzxp\ 子目录。
    exe 旁平铺的老 .mcp.json 首次启动自动搬进 .wzxp（老文件留着当备份，
    搬不动退回老位置）；exe 外的老位置（当前目录、用户目录 .wzxp / .wzx）
    仍然认，只读不迁。 }
  dataDir := PathJoin(ExeDir, '.wzxp');
  newPath := PathJoin(dataDir, '.mcp.json');
  if FileExistsU(newPath) then
    Exit(newPath);
  legacy := PathJoin(ExeDir, '.mcp.json');
  if FileExistsU(legacy) then
  begin
    content := ReadFileText(legacy);
    if (content <> '') and EnsureDir(dataDir) and WriteFileText(newPath, content) then
      Exit(newPath);
    Exit(legacy);
  end;
  cands[0] := PathJoin(SysUtils.GetCurrentDir, '.mcp.json');
  cands[1] := PathJoin(SysUtils.GetEnvironmentVariable('USERPROFILE'), '.wzxp\.mcp.json');
  cands[2] := PathJoin(SysUtils.GetEnvironmentVariable('USERPROFILE'), '.wzx\.mcp.json');
  for i := 0 to High(cands) do
    if (cands[i] <> '') and FileExistsU(cands[i]) then
      Exit(cands[i]);
  Result := '';
end;

// ------------------------------------------------------------------ TMCPProc

constructor TMCPProc.Create;
begin
  inherited Create;
  FEnv := TStringList.Create;
  FNextID := 1;
end;

destructor TMCPProc.Destroy;
begin
  CloseAll;
  FEnv.Free;
  inherited Destroy;
end;

procedure TMCPProc.CloseAll;
begin
  if FhWrite <> 0 then
  begin
    CloseHandle(FhWrite);
    FhWrite := 0;
  end;
  if FhRead <> 0 then
  begin
    CloseHandle(FhRead);
    FhRead := 0;
  end;
  if FhProc <> 0 then
  begin
    TerminateProcess(FhProc, 0);
    CloseHandle(FhProc);
    FhProc := 0;
  end;
end;

function TMCPProc.Start(const aName, cmd: string; const args: TStrArr;
  env: TStringList): Boolean;
var
  sa: TSecurityAttributes;
  hInRead, hInWrite, hOutRead, hOutWrite: THandle;
  si: TStartupInfoW;
  pi: TProcessInformation;
  cmdline: WideString;
  i: Integer;
  envBlock: WideString;
  envAll: TStringList;
  pe, q: PWideChar;
  wline: WideString;
  k: Integer;
  p: PWideChar;
  s: string;
begin
  Result := False;
  FName := aName;
  FCmd := cmd;
  FArgs := args;
  FReady := False;
  FError := '';

  FillChar(sa, SizeOf(sa), 0);
  sa.nLength := SizeOf(sa);
  sa.bInheritHandle := True;
  if not CreatePipe(@hInRead, @hInWrite, @sa, 8192) then
  begin
    FError := '创建输入管道失败';
    Exit;
  end;
  if not CreatePipe(@hOutRead, @hOutWrite, @sa, 8192) then
  begin
    CloseHandle(hInRead);
    CloseHandle(hInWrite);
    FError := '创建输出管道失败';
    Exit;
  end;
  SetHandleInformation(hInWrite, HANDLE_FLAG_INHERIT, 0);
  SetHandleInformation(hOutRead, HANDLE_FLAG_INHERIT, 0);

  cmdline := UToWide(cmd);
  for i := 0 to High(args) do
    cmdline := cmdline + ' ' + UToWide(args[i]);

  { 环境块：先继承父进程的，再用 .mcp.json 里的同名键覆盖。
    整块是宽字符，CreateProcessW 必须带 CREATE_UNICODE_ENVIRONMENT，否则
    Windows 按 ANSI 解读，直接返回 87（参数无效）—— 配了 "env" 的服务器
    一个都起不来，这就是「MCP 装不上」的根因。
    父进程环境要继承：command 是 node/python 时，子进程自己还要找解释器、
    要 TEMP/SystemRoot，只给它那几个键会莫名其妙地启动即退。 }
  envAll := TStringList.Create;
  try
    pe := GetEnvironmentStringsW;
    if pe <> nil then
    begin
      q := pe;
      while q^ <> #0 do
      begin
        wline := WideString(q);
        Inc(q, Length(wline) + 1);
        envAll.Add(string(wline));
      end;
      FreeEnvironmentStringsW(pe);
    end;
    if env <> nil then
      for i := 0 to env.Count - 1 do
      begin
        k := Pos('=', env[i]);
        if k > 0 then
          envAll.Values[Copy(env[i], 1, k - 1)] := Copy(env[i], k + 1, MaxInt)
        else
          envAll.Add(env[i]);
      end;
    envBlock := '';
    for i := 0 to envAll.Count - 1 do
      envBlock := envBlock + UToWide(envAll[i]) + #0;
  finally
    envAll.Free;
  end;

  FillChar(si, SizeOf(si), 0);
  si.cb := SizeOf(si);
  si.dwFlags := STARTF_USESTDHANDLES or STARTF_USESHOWWINDOW;
  si.wShowWindow := SW_HIDE;
  si.hStdInput := hInRead;
  si.hStdOutput := hOutWrite;
  si.hStdError := hOutWrite;

  { lpCurrentDirectory 传 nil，子进程直接继承父进程当前目录。
    以前把 GetCurrentDir 的本地码字符串过 UToWide 当 UTF-8 转，路径含中文时
    会变成无效目录，CreateProcessW 直接报 267「目录名无效」。 }
  FillChar(pi, SizeOf(pi), 0);
  p := nil;
  if envBlock <> '' then
  begin
    envBlock := envBlock + #0;
    p := PWideChar(envBlock);
  end;
  { CREATE_UNICODE_ENVIRONMENT 不能省：环境块是宽字符的，少了这个标志
    Windows 会按 ANSI 去解析，配了 env 的服务器一律起不来。 }
  if not CreateProcessW(nil, PWideChar(cmdline), nil, nil, True,
    CREATE_NO_WINDOW or CREATE_UNICODE_ENVIRONMENT,
    p, nil, si, pi) then
  begin
    FError := Format('无法启动 MCP 服务器（错误 %d）', [GetLastError]);
    CloseHandle(hInRead);
    CloseHandle(hInWrite);
    CloseHandle(hOutRead);
    CloseHandle(hOutWrite);
    Exit;
  end;
  CloseHandle(hInRead);
  CloseHandle(hOutWrite);
  FhRead := hOutRead;
  FhWrite := hInWrite;
  FhProc := pi.hProcess;
  CloseHandle(pi.hThread);
  Result := True;
end;

function TMCPProc.WriteLine(const s: string): Boolean;
var
  line: RawByteString;
  done: DWORD;
begin
  line := RawByteString(s) + #10;
  Result := WriteFile(FhWrite, line[1], Length(line), done, nil);
end;

function TMCPProc.ReadLine(out line: string; TimeoutMs: Integer): Boolean;
var
  buf: array[0..4095] of Byte;
  avail, rd: DWORD;
  startTick: DWORD;
  p: Integer;
begin
  line := '';
  startTick := GetTickCount;
  repeat
    p := Pos(#10, FBuf);
    if p > 0 then
    begin
      line := TrimU(Copy(FBuf, 1, p - 1));
      FBuf := Copy(FBuf, p + 1, Length(FBuf));
      Exit(True);
    end;
    avail := 0;
    if PeekNamedPipe(FhRead, nil, 0, nil, @avail, nil) and (avail > 0) then
    begin
      rd := 0;
      if not ReadFile(FhRead, buf[0], SizeOf(buf), rd, nil) then
        Exit(False);
      if rd = 0 then
        Exit(False);
      SetLength(FBuf, Length(FBuf) + Integer(rd));
      Move(buf[0], FBuf[Length(FBuf) - Integer(rd) + 1], rd);
      Continue;
    end;
    if GetTickCount - startTick > DWORD(TimeoutMs) then
      Exit(False);
    Sleep(10);
  until False;
end;

function TMCPProc.Request(const method_, params: string; out result_: string;
  out err: string): Boolean;
var
  id: Integer;
  p, req, line, body: string;
  d: TJSONData;
  o: TJSONObject;
  rid: Integer;
  resData: TJSONData;
begin
  Result := False;
  result_ := '';
  err := '';
  id := FNextID;
  Inc(FNextID);
  p := params;
  if p = '' then
    p := '{}';
  req := Format('{"jsonrpc":"2.0","id":%d,"method":"%s","params":%s}',
    [id, method_, p]);
  if not WriteLine(req) then
  begin
    err := '写入 MCP 请求失败（子进程可能已退出）';
    Exit;
  end;
  while True do
  begin
    if not ReadLine(line, 15000) then
    begin
      err := 'MCP 响应超时';
      Exit;
    end;
    if TrimU(line) = '' then
      Continue;
    // 兼容 Content-Length 头（部分服务器按 LSP 风格输出）
    if StartsWith(LowerCase(line), 'content-length:') then
      Continue;
    d := JSONTryParse(line);
    if d = nil then
      Continue;
    try
      if d.JSONType <> jtObject then
        Continue;
      o := TJSONObject(d);
      rid := JInt(o, 'id', -1);
      if rid <> id then
        Continue;   // 通知或别的响应，跳过
      if o.Find('error') <> nil then
      begin
        err := 'MCP 错误：' + o.Find('error').AsJSON;
        Exit;
      end;
      resData := o.Find('result');
      if resData <> nil then
        result_ := resData.AsJSON;
      Result := True;
      Exit;
    finally
      d.Free;
    end;
  end;
end;

procedure TMCPProc.Notify(const method_, params: string);
var
  s: string;
begin
  if params = '' then
    s := Format('{"jsonrpc":"2.0","method":"%s"}', [method_])
  else
    s := Format('{"jsonrpc":"2.0","method":"%s","params":%s}', [method_, params]);
  WriteLine(s);
end;

function TMCPProc.Initialize: Boolean;
var
  res, err: string;
begin
  Result := False;
  if not Request('initialize',
    '{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"wzx","version":"1.0"}}',
    res, err) then
  begin
    FError := err;
    Exit;
  end;
  Notify('notifications/initialized', '');
  FReady := True;
  Result := True;
end;

function TMCPProc.ListTools: Boolean;
var
  res, err: string;
  d: TJSONData;
  o: TJSONObject;
  arr: TJSONArray;
  i: Integer;
  t: TMCPTool;
  ann: TJSONObject;
begin
  Result := False;
  if not Request('tools/list', '{}', res, err) then
  begin
    FError := err;
    Exit;
  end;
  d := JSONTryParse(res);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    d.Free;
    FError := 'tools/list 响应无法解析';
    Exit;
  end;
  try
    arr := JArr(TJSONObject(d), 'tools');
    if arr = nil then
      Exit(True);
    FTools := nil;
    for i := 0 to arr.Count - 1 do
    begin
      if arr.Items[i].JSONType <> jtObject then
        Continue;
      o := TJSONObject(arr.Items[i]);
      t.Server := FName;
      t.RawName := JStr(o, 'name');
      if t.RawName = '' then
        Continue;
      t.WireName := 'mcp__' + FName + '__' + t.RawName;
      t.Description := JStr(o, 'description');
      if o.Find('inputSchema') <> nil then
        t.Schema := o.Find('inputSchema').AsJSON
      else
        t.Schema := '';
      t.ReadOnly := False;
      ann := JObj(o, 'annotations');
      if ann <> nil then
        t.ReadOnly := JBool(ann, 'readOnlyHint', False);
      SetLength(FTools, Length(FTools) + 1);
      FTools[High(FTools)] := t;
    end;
    Result := True;
  finally
    d.Free;
  end;
end;

function TMCPProc.CallTool(const rawName, argsJSON: string; out out_: string;
  out err: string): Boolean;
var
  params, res, aj: string;
  d: TJSONData;
  o: TJSONObject;
  arr: TJSONArray;
  i: Integer;
  sb: string;
  item: TJSONObject;
begin
  Result := False;
  out_ := '';
  err := '';
  aj := argsJSON;
  if TrimU(aj) = '' then
    aj := '{}';
  // JSON 转义放进字符串参数
  params := Format('{"name":"%s","arguments":%s}', [rawName, aj]);
  if not Request('tools/call', params, res, err) then
    Exit;
  d := JSONTryParse(res);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    out_ := res;
    d.Free;
    Exit(True);
  end;
  try
    o := TJSONObject(d);
    if JBool(o, 'isError', False) then
      err := 'MCP 工具报告错误';
    arr := JArr(o, 'content');
    if arr <> nil then
    begin
      sb := '';
      for i := 0 to arr.Count - 1 do
      begin
        if arr.Items[i].JSONType <> jtObject then
          Continue;
        item := TJSONObject(arr.Items[i]);
        if JStr(item, 'type') = 'text' then
        begin
          if sb <> '' then
            sb := sb + #10;
          sb := sb + JStr(item, 'text');
        end;
      end;
      out_ := sb;
    end
    else
      out_ := res;
    Result := True;
  finally
    d.Free;
  end;
end;

// --------------------------------------------------------------- TMCPManager

constructor TMCPManager.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FDisabled := TStringList.Create;
  FDisabled.Sorted := True;
  FDisabled.Duplicates := dupIgnore;
  FEnabled := True;
end;

destructor TMCPManager.Destroy;
begin
  StopAll;
  FDisabled.Free;
  FLock.Free;
  inherited Destroy;
end;

procedure TMCPManager.SetEnabled(b: Boolean);
begin
  if FEnabled = b then
    Exit;
  FEnabled := b;
  { 设置里取消勾选就该收掉子进程，不能留着空挂在 WZXP 下面。
    配置还在 FDefs 里，下次勾上点「启动全部」会照原样重起。 }
  if not b then
    StopAll;
end;

function TMCPManager.Load(const path: string; disabledNames: TStringList): Boolean;
var
  raw: string;
  d: TJSONData;
  root, servers, srv: TJSONObject;
  i, j: Integer;
  arr: TJSONArray;
  def: TMCPDef;
  nm, cmd: string;
  envObj: TJSONObject;
begin
  Result := False;
  FPath := path;
  FLastError := '';
  SetLength(FDefs, 0);
  if disabledNames <> nil then
    FDisabled.Assign(disabledNames);
  if (path = '') or (not FileExistsU(path)) then
  begin
    FLastError := '未找到 .mcp.json';
    Exit;
  end;
  raw := ReadFileText(path);
  d := JSONTryParse(raw);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    d.Free;
    FLastError := '解析 .mcp.json 失败';
    Exit;
  end;
  try
    root := TJSONObject(d);
    servers := JObj(root, 'mcpServers');
    if servers = nil then
    begin
      FLastError := '.mcp.json 里没有 mcpServers';
      Exit;
    end;
    for i := 0 to servers.Count - 1 do
    begin
      if servers.Items[i].JSONType <> jtObject then
        Continue;
      nm := servers.Names[i];
      if FDisabled.IndexOf(LowerCase(nm)) >= 0 then
        Continue;
      srv := TJSONObject(servers.Items[i]);
      cmd := JStr(srv, 'command');
      if cmd = '' then
        Continue;
      def.Name := nm;
      def.Cmd := cmd;
      def.Args := nil;
      arr := JArr(srv, 'args');
      if arr <> nil then
      begin
        SetLength(def.Args, arr.Count);
        for j := 0 to arr.Count - 1 do
          def.Args[j] := arr.Items[j].AsString;
      end;
      def.Env := nil;
      envObj := JObj(srv, 'env');
      if envObj <> nil then
      begin
        SetLength(def.Env, envObj.Count);
        for j := 0 to envObj.Count - 1 do
          def.Env[j] := envObj.Names[j] + '=' + envObj.Items[j].AsString;
      end;
      { 这里只记配置。MCP 没启用时不能起进程 —— 子进程会一直挂在
        WZXP 进程树下，既不握手也不做工具，白白占着系统进程。 }
      SetLength(FDefs, Length(FDefs) + 1);
      FDefs[High(FDefs)] := def;
    end;
    Result := True;
  finally
    d.Free;
  end;
end;

procedure TMCPManager.StartAll;
var
  i, j: Integer;
  p: TMCPProc;
  env: TStringList;
begin
  if not FEnabled then
    Exit;
  { 真正需要的时候才起进程。已经在的（比如上次启动过、只是重刷状态）不重复起。 }
  for i := 0 to High(FDefs) do
  begin
    if ProcByName(FDefs[i].Name) <> nil then
      Continue;
    env := TStringList.Create;
    try
      for j := 0 to High(FDefs[i].Env) do
        env.Add(FDefs[i].Env[j]);
      p := TMCPProc.Create;
      if p.Start(FDefs[i].Name, FDefs[i].Cmd, FDefs[i].Args, env) then
      begin
        SetLength(FProcs, Length(FProcs) + 1);
        FProcs[High(FProcs)] := p;
      end
      else
      begin
        FLastError := FLastError + FDefs[i].Name + ': ' + p.ErrorText + '; ';
        p.Free;
      end;
    finally
      env.Free;
    end;
  end;
  for i := 0 to High(FProcs) do
  begin
    if not FProcs[i].Ready then
    begin
      if FProcs[i].Initialize then
        FProcs[i].ListTools;
    end;
  end;
end;

procedure TMCPManager.StopAll;
var
  i: Integer;
begin
  for i := 0 to High(FProcs) do
  begin
    FProcs[i].Free;
    FProcs[i] := nil;
  end;
  SetLength(FProcs, 0);
end;

function TMCPManager.Tools: TMCPToolArr;
var
  i, j: Integer;
  t: TMCPToolArr;
begin
  Result := nil;
  if not FEnabled then
    Exit;
  for i := 0 to High(FProcs) do
  begin
    t := FProcs[i].Tools;
    for j := 0 to High(t) do
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := t[j];
    end;
  end;
end;

function TMCPManager.Statuses: TMCPStatusArr;
var
  i, j, n: Integer;
  found: Boolean;
begin
  { 已经起进程的按真实状态报；配置里有但没起的补一条「未启用 / 未启动」。
    这样关着 MCP 时设置页仍看得到配了哪些服务器，不会误报成「没有服务器」。 }
  SetLength(Result, Length(FProcs));
  for i := 0 to High(FProcs) do
  begin
    Result[i].Name := FProcs[i].Name;
    Result[i].Command := FProcs[i].Command;
    Result[i].Ready := FProcs[i].Ready;
    Result[i].ToolCount := Length(FProcs[i].Tools);
    Result[i].Error := FProcs[i].ErrorText;
  end;
  for i := 0 to High(FDefs) do
  begin
    found := False;
    for j := 0 to High(Result) do
      if Result[j].Name = FDefs[i].Name then
      begin
        found := True;
        Break;
      end;
    if found then
      Continue;
    n := Length(Result);
    SetLength(Result, n + 1);
    Result[n].Name := FDefs[i].Name;
    Result[n].Command := FDefs[i].Cmd;
    Result[n].Ready := False;
    Result[n].ToolCount := 0;
    if FEnabled then
      Result[n].Error := '未启动'
    else
      Result[n].Error := '未启用';
  end;
end;

function TMCPManager.ProcByName(const name: string): TMCPProc;
var
  i: Integer;
begin
  Result := nil;
  for i := 0 to High(FProcs) do
    if FProcs[i].Name = name then
      Exit(FProcs[i]);
end;

function TMCPManager.Execute(const wireName, argsJSON: string; out err: string): string;
var
  rest, srvName, toolName: string;
  p: Integer;
  proc_: TMCPProc;
  outText: string;
begin
  Result := '';
  err := '';
  if not StartsWith(wireName, 'mcp__') then
  begin
    err := '不是 MCP 工具: ' + wireName;
    Exit;
  end;
  rest := Copy(wireName, 6, Length(wireName));
  p := Pos('__', rest);
  if p = 0 then
  begin
    err := 'MCP 工具名格式不对: ' + wireName;
    Exit;
  end;
  srvName := Copy(rest, 1, p - 1);
  toolName := Copy(rest, p + 2, Length(rest));
  proc_ := ProcByName(srvName);
  if proc_ = nil then
  begin
    err := 'MCP 服务器未启动: ' + srvName;
    Exit;
  end;
  if not proc_.Ready then
    proc_.Initialize;
  if not proc_.CallTool(toolName, argsJSON, outText, err) then
  begin
    if outText <> '' then
      Result := outText;
    Exit;
  end;
  Result := outText;
end;

procedure TMCPManager.AppendToolDefs(A: TJSONArray);
var
  tl: TMCPToolArr;
  i: Integer;
  o, fn: TJSONObject;
  pd: TJSONData;
begin
  tl := Tools;
  for i := 0 to High(tl) do
  begin
    o := TJSONObject.Create;
    o.Add('type', 'function');
    fn := TJSONObject.Create;
    fn.Add('name', tl[i].WireName);
    if tl[i].Description <> '' then
      fn.Add('description', '[MCP:' + tl[i].Server + '] ' + tl[i].Description)
    else
      fn.Add('description', '[MCP:' + tl[i].Server + '] ' + tl[i].RawName);
    if tl[i].Schema <> '' then
      pd := JSONTryParse(tl[i].Schema)
    else
      pd := nil;
    if pd = nil then
    begin
      pd := TJSONObject.Create;
      TJSONObject(pd).Add('type', 'object');
    end;
    fn.Add('parameters', pd);
    o.Add('function', fn);
    A.Add(o);
  end;
end;

function TMCPManager.Prompt: string;
var
  i, j: Integer;
  sts: TMCPStatusArr;
  tl: TMCPToolArr;
  line: string;
  byServer: TStringList;
begin
  Result := '';
  if (not FEnabled) or (not Assigned(FProcs)) then
    Exit;
  byServer := TStringList.Create;
  try
    sts := Statuses;
    for i := 0 to High(sts) do
    begin
      if not sts[i].Ready then
        Continue;
      tl := FProcs[i].Tools;
      line := '';
      for j := 0 to High(tl) do
      begin
        if line <> '' then
          line := line + '、';
        line := line + tl[j].WireName;
      end;
      if line = '' then
        Continue;
      byServer.Add('- ' + sts[i].Name + '：' + line);
    end;
    if byServer.Count = 0 then
      Exit;
    Result := #10#10 + '[MCP TOOLS]' + #10 +
      '下面这些工具来自外部 MCP 服务器，参数结构以工具定义里的 schema 为准：' + #10 +
      JoinList(byServer, #10) + #10;
  finally
    byServer.Free;
  end;
end;

end.