unit wxbrowser;
{ 用 Chrome DevTools Protocol 遥控本机 Chrome / Edge。
  原理：浏览器带 --remote-debugging-port 启动后就是一个本地 HTTP 服务，
  GET /json/list 拿到标签页，连它的 webSocketDebuggerUrl 发 JSON 就能
  导航、执行 JS、截图。这里自己实现最小 WebSocket 客户端，不引第三方库。
  版本边界：Chrome/Edge 109 是最后支持 Win7 的版本，CDP 方法齐全；
  XP 上的 Chrome 49 缺 Page.captureScreenshot，只保留 eval 可用。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, SyncObjs, fpjson, wxutil, wxjson, wxwintools;

{ 设置里手填的浏览器 exe 路径（空串 = 自动探测：固定目录 → 注册表 App Paths） }
procedure SetBrowserOverride(const path: string);
{ 本机是否有 Chromium 内核浏览器（有才把 browser_* 工具挂进工具表） }
function BrowserAvailable: Boolean;
{ 探测到的浏览器 exe 全路径，空串表示没有 }
function BrowserEngine: string;

{ 工具实现：签名与 wxtools 里的调用点一致 }
function BrowserOpenTool(const argsJSON: string; out err: string): string;
function BrowserEvalTool(const argsJSON: string; out err: string): string;
function BrowserClickTool(const argsJSON: string; out err: string): string;
function BrowserTextTool(const argsJSON: string; out err: string): string;
function BrowserShotTool(const argsJSON, workDir: string; out err: string): string;

{ 程序退出时清理 }
procedure BrowserShutdown;

{ 调试用：最近一条 CDP 响应的原始字节 }
function BrowserLastRaw: RawByteString;

implementation

uses
  Windows, winsock2;

const
  wsMaxMsg = 64 * 1024 * 1024;   // 单条消息上限（截图会很大）
  cdpDefaultPort = 9222;
  cFIONBIO = Longint($8004667E); // winsock2 里的 FIONBIO 超出 Integer 范围，这里用 Longint 形态

type
  { ---------------- 裸 TCP 连接（带读缓冲） ---------------- }
  TNetConn = class
  private
    FSock: TSocket;
    FBuf: RawByteString;
    FEof: Boolean;
    FReadTimeout: Integer;
    function Fill(TimeoutMS: Integer): Integer;   // >0 读到字节，0 EOF，-1 超时/出错
  public
    constructor Create(ASock: TSocket);
    destructor Destroy; override;
    function Send(const Data: RawByteString): Boolean;
    function ReadLine(TimeoutMS: Integer; out Line: string): Boolean;
    function ReadExact(N, TimeoutMS: Integer; out Data: RawByteString): Boolean;
    function ReadAll(TimeoutMS: Integer; out Data: RawByteString): Boolean;
    property ReadTimeout: Integer read FReadTimeout write FReadTimeout;
  end;

  { ---------------- 最小 WebSocket 客户端 ---------------- }
  TWSConn = class
  private
    FConn: TNetConn;
    function WriteFrame(Opcode: Byte; const Payload: RawByteString): Boolean;
    function ReadFrame(TimeoutMS: Integer; out Opcode: Byte;
      out Payload: RawByteString; out Fin: Boolean): Boolean;
  public
    constructor Create(AConn: TNetConn);
    destructor Destroy; override;
    function WriteText(const Payload: RawByteString): Boolean;
    function ReadMessage(TimeoutMS: Integer; out Data: RawByteString): Boolean;
  end;

  { ---------------- 浏览器会话 ---------------- }
  TBrowserSession = class
  private
    FExe: string;
    FPort: Integer;
    FDataDir: string;
    FProc: TProcessInformation;
    FHasProc: Boolean;
    FWS: TWSConn;
    FTargetID: string;
    FMsgID: Integer;
    FHeadless: Boolean;
    FLock: SyncObjs.TCriticalSection;
  public
    constructor Create;
    destructor Destroy; override;
  private
    function HTTPGet(const PathQ: string; TimeoutMS: Integer;
      out Body: RawByteString; out ErrText: string): Boolean;
    function PageTarget(out TargetID, WSURL: string; out ErrText: string): Boolean;
    function WaitReady(TimeoutMS: Integer): Boolean;
    function Alive: Boolean;
    procedure Close;
    function Connect(out ErrText: string): Boolean;
    function Call(const Method, ParamsJSON: string; TimeoutMS: Integer;
      out ResJSON: string; out ErrText: string): Boolean;
    function Eval(const Expr: string; Await: Boolean; out ErrText: string): string;
    function Navigate(const URL: string; out ErrText: string): string;
  end;

var
  GBrowserLock: SyncObjs.TCriticalSection;
  GBrowserSess: TBrowserSession;
  GBrowserProbed: Boolean;
  { 设置里手填的浏览器路径（空 = 自动探测） }
  GBrowserOverride: string;
  GBrowserExe: string;
  GBrowserRawLast: RawByteString;

function BrowserLastRaw: RawByteString;
begin
  Result := GBrowserRawLast;
end;

{ =========================================================
  Base64（FPC 的 base64 单元只有流版本，这里要的就是字符串版）
  ========================================================= }

const
  b64A = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

var
  GB64Rev: array[0..255] of ShortInt;   // -1 非法，-2 填充符

procedure InitB64Rev;
var
  i: Integer;
begin
  for i := 0 to 255 do
    GB64Rev[i] := -1;
  for i := 1 to 64 do
    GB64Rev[Ord(b64A[i])] := ShortInt(i - 1);
  GB64Rev[Ord('=')] := -2;
end;

function B64Encode(const Data: RawByteString): string;
var
  i, o, n, b0, b1, b2: Integer;
begin
  n := Length(Data);
  Result := '';
  if n = 0 then
    Exit;
  SetLength(Result, ((n + 2) div 3) * 4);
  i := 1;
  o := 1;
  while i <= n do
  begin
    b0 := Ord(Data[i]);
    if i + 1 <= n then b1 := Ord(Data[i + 1]) else b1 := -1;
    if i + 2 <= n then b2 := Ord(Data[i + 2]) else b2 := -1;
    Result[o] := b64A[((b0 shr 2) and 63) + 1];
    Result[o + 1] := b64A[(((b0 shl 4) and 48) or ((b1 shr 4) and 15)) + 1];
    if b1 >= 0 then
      Result[o + 2] := b64A[(((b1 shl 2) and 60) or ((b2 shr 6) and 3)) + 1]
    else
      Result[o + 2] := '=';
    if b2 >= 0 then
      Result[o + 3] := b64A[(b2 and 63) + 1]
    else
      Result[o + 3] := '=';
    Inc(i, 3);
    Inc(o, 4);
  end;
end;

function B64Decode(const s: string): RawByteString;
var
  i, n, acc, bits, v, o: Integer;
begin
  Result := '';
  n := Length(s);
  if n = 0 then
    Exit;
  SetLength(Result, (n div 4 + 1) * 3 + 3);
  o := 1;
  acc := 0;
  bits := 0;
  for i := 1 to n do
  begin
    v := GB64Rev[Ord(s[i])];
    if v = -2 then
      Break;
    if v < 0 then
      Continue;
    acc := (acc shl 6) or v;
    Inc(bits, 6);
    if bits >= 8 then
    begin
      Dec(bits, 8);
      Result[o] := AnsiChar((acc shr bits) and 255);
      Inc(o);
    end;
  end;
  SetLength(Result, o - 1);
end;

{ =========================================================
   Winsock 基础设施
  ========================================================= }

var
  GWinsockReady: Boolean;

procedure EnsureWinsock;
var
  wsa: TWSAData;
begin
  if GWinsockReady then
    Exit;
  if WSAStartup($0202, wsa) = 0 then
    GWinsockReady := True;
end;

function TickNow: Cardinal;
begin
  Result := Windows.GetTickCount;
end;

function Elapsed(T0: Cardinal): Integer;
begin
  Result := Integer(Cardinal(Windows.GetTickCount - T0));
end;

{ 连一个 TCP（本地，带超时）。失败返回 INVALID_SOCKET }
function DialTCP(Port, TimeoutMS: Integer): TSocket;
var
  s: TSocket;
  addr: TSockAddrIn;
  nb: u_long;
  fds: TFDSet;
  tv: TTimeVal;
begin
  Result := INVALID_SOCKET;
  EnsureWinsock;
  if not GWinsockReady then
    Exit;
  s := winsock2.socket(AF_INET, SOCK_STREAM, 0);
  if s = INVALID_SOCKET then
    Exit;
  nb := 1;
  ioctlsocket(s, cFIONBIO, nb);
  FillChar(addr, SizeOf(addr), 0);
  addr.sin_family := AF_INET;
  addr.sin_port := htons(Word(Port));
  addr.sin_addr.S_addr := inet_addr('127.0.0.1');
  if winsock2.connect(s, addr, SizeOf(addr)) <> 0 then
  begin
    if WSAGetLastError <> WSAEWOULDBLOCK then
    begin
      closesocket(s);
      Exit;
    end;
    fds.fd_count := 1;
    fds.fd_array[0] := s;
    tv.tv_sec := TimeoutMS div 1000;
    tv.tv_usec := (TimeoutMS mod 1000) * 1000;
    if select(0, PFDSet(nil), @fds, PFDSet(nil), @tv) <= 0 then
    begin
      closesocket(s);
      Exit;
    end;
  end;
  nb := 0;
  ioctlsocket(s, cFIONBIO, nb);
  Result := s;
end;

{ 端口能不能被 bind（能则说明空闲） }
function PortFree(P: Integer): Boolean;
var
  s: TSocket;
  addr: TSockAddrIn;
begin
  Result := False;
  EnsureWinsock;
  if not GWinsockReady then
    Exit;
  s := winsock2.socket(AF_INET, SOCK_STREAM, 0);
  if s = INVALID_SOCKET then
    Exit;
  FillChar(addr, SizeOf(addr), 0);
  addr.sin_family := AF_INET;
  addr.sin_port := htons(Word(P));
  addr.sin_addr.S_addr := inet_addr('127.0.0.1');
  Result := bind(s, addr, SizeOf(addr)) = 0;
  closesocket(s);
end;

function FreePort(Want: Integer): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := Want to Want + 19 do
    if PortFree(i) then
      Exit(i);
end;

{ =========================================================
   TNetConn
  ========================================================= }

constructor TNetConn.Create(ASock: TSocket);
begin
  inherited Create;
  FSock := ASock;
  FBuf := '';
  FEof := False;
  FReadTimeout := 15000;
end;

destructor TNetConn.Destroy;
begin
  if FSock <> INVALID_SOCKET then
  begin
    shutdown(FSock, 2);
    closesocket(FSock);
    FSock := INVALID_SOCKET;
  end;
  inherited Destroy;
end;

function TNetConn.Fill(TimeoutMS: Integer): Integer;
var
  buf: array[0..16383] of Byte;
  n, old: Integer;
  fds: TFDSet;
  tv: TTimeVal;
  p: Pointer;
begin
  Result := -1;
  if FEof then
    Exit(0);
  if TimeoutMS <= 0 then
    TimeoutMS := 1;
  fds.fd_count := 1;
  fds.fd_array[0] := FSock;
  tv.tv_sec := TimeoutMS div 1000;
  tv.tv_usec := (TimeoutMS mod 1000) * 1000;
  if select(0, @fds, PFDSet(nil), PFDSet(nil), @tv) <= 0 then
    Exit;                       // 0 = 超时，<0 = 出错
  p := @buf[0];
  n := winsock2.recv(FSock, p, SizeOf(buf), 0);
  if n <= 0 then
  begin
    FEof := True;
    Exit(0);
  end;
  old := Length(FBuf);
  SetLength(FBuf, old + n);
  Move(buf[0], FBuf[old + 1], n);
  Result := n;
end;

function TNetConn.Send(const Data: RawByteString): Boolean;
var
  off, n: Integer;
  p: Pointer;
begin
  Result := False;
  if FSock = INVALID_SOCKET then
    Exit;
  off := 0;
  while off < Length(Data) do
  begin
    p := @Data[off + 1];
    n := winsock2.send(FSock, p, Length(Data) - off, 0);
    if n <= 0 then
      Exit;
    Inc(off, n);
  end;
  Result := True;
end;

function TNetConn.ReadLine(TimeoutMS: Integer; out Line: string): Boolean;
var
  i, k: Integer;
  r: RawByteString;
  t0: Cardinal;
begin
  Result := False;
  Line := '';
  t0 := TickNow;
  while True do
  begin
    for k := 1 to Length(FBuf) do
      if FBuf[k] = #10 then
      begin
        r := Copy(FBuf, 1, k - 1);
        FBuf := Copy(FBuf, k + 1, MaxInt);
        if (Length(r) > 0) and (r[Length(r)] = #13) then
          SetLength(r, Length(r) - 1);
        Line := string(r);
        Exit(True);
      end;
    i := TimeoutMS - Elapsed(t0);
    if i <= 0 then
      Exit;
    if Fill(i) <= 0 then
      Exit;
  end;
end;

function TNetConn.ReadExact(N, TimeoutMS: Integer; out Data: RawByteString): Boolean;
var
  got, off, i: Integer;
  t0: Cardinal;
begin
  Data := '';
  if N <= 0 then
    Exit(True);
  SetLength(Data, N);
  off := 0;
  t0 := TickNow;
  while off < N do
  begin
    if Length(FBuf) = 0 then
    begin
      i := TimeoutMS - Elapsed(t0);
      if i <= 0 then
      begin
        SetLength(Data, 0);
        Exit(False);
      end;
      if Fill(i) <= 0 then
      begin
        SetLength(Data, 0);
        Exit(False);
      end;
    end;
    got := N - off;
    if got > Length(FBuf) then
      got := Length(FBuf);
    Move(FBuf[1], Data[off + 1], got);
    FBuf := Copy(FBuf, got + 1, MaxInt);
    Inc(off, got);
  end;
  Result := True;
end;

function TNetConn.ReadAll(TimeoutMS: Integer; out Data: RawByteString): Boolean;
var
  i, total: Integer;
  t0: Cardinal;
begin
  Data := '';
  t0 := TickNow;
  while True do
  begin
    total := Length(FBuf);
    if total > 0 then
    begin
      Data := Data + FBuf;
      FBuf := '';
    end;
    i := TimeoutMS - Elapsed(t0);
    if (i <= 0) or (total > wsMaxMsg) then
      Break;
    if Fill(i) <= 0 then
      Break;
  end;
  Result := Length(Data) > 0;
end;

{ =========================================================
  TWSConn
  ========================================================= }

constructor TWSConn.Create(AConn: TNetConn);
begin
  inherited Create;
  FConn := AConn;
end;

destructor TWSConn.Destroy;
begin
  FConn.Free;
  inherited Destroy;
end;

function TWSConn.WriteFrame(Opcode: Byte; const Payload: RawByteString): Boolean;
var
  head, masked: RawByteString;
  n, i: Integer;
  mask: array[0..3] of Byte;
  ext8: array[0..7] of Byte;
begin
  Result := False;
  n := Length(Payload);
  head := AnsiChar($80 or Opcode);
  if n < 126 then
    head := head + AnsiChar(Byte(n) or $80)
  else if n <= 65535 then
  begin
    head := head + AnsiChar(126 or $80);
    head := head + AnsiChar(Byte(n shr 8)) + AnsiChar(Byte(n and 255));
  end
  else
  begin
    head := head + AnsiChar(127 or $80);
    for i := 0 to 7 do
      ext8[i] := Byte((Int64(n) shr ((7 - i) * 8)) and 255);
    for i := 0 to 7 do
      head := head + AnsiChar(ext8[i]);
  end;
  for i := 0 to 3 do
    mask[i] := Byte(Random(256));
  head := head + AnsiChar(mask[0]) + AnsiChar(mask[1]) + AnsiChar(mask[2]) + AnsiChar(mask[3]);
  if n > 0 then
  begin
    SetLength(masked, n);
    for i := 1 to n do
      masked[i] := AnsiChar(Byte(Payload[i]) xor mask[(i - 1) mod 4]);
    head := head + masked;
  end;
  Result := FConn.Send(head);
end;

function TWSConn.WriteText(const Payload: RawByteString): Boolean;
begin
  Result := WriteFrame($1, Payload);
end;

function TWSConn.ReadFrame(TimeoutMS: Integer; out Opcode: Byte;
  out Payload: RawByteString; out Fin: Boolean): Boolean;
var
  hdr, ext: RawByteString;
  b: Byte;
  ln: Int64;
  i: Integer;
  masked: Boolean;
  mask: array[0..3] of Byte;
begin
  Result := False;
  Opcode := 0;
  Payload := '';
  Fin := False;
  if not FConn.ReadExact(2, TimeoutMS, hdr) then
    Exit;
  b := Byte(hdr[1]);
  Fin := (b and $80) <> 0;
  Opcode := b and $0f;
  b := Byte(hdr[2]);
  masked := (b and $80) <> 0;
  ln := b and $7f;
  if ln = 126 then
  begin
    if not FConn.ReadExact(2, TimeoutMS, ext) then
      Exit;
    ln := (Int64(Byte(ext[1])) shl 8) or Byte(ext[2]);
  end
  else if ln = 127 then
  begin
    if not FConn.ReadExact(8, TimeoutMS, ext) then
      Exit;
    ln := 0;
    for i := 1 to 8 do
      ln := (ln shl 8) or Byte(ext[i]);
  end;
  if masked then
  begin
    if not FConn.ReadExact(4, TimeoutMS, ext) then
      Exit;
    for i := 0 to 3 do
      mask[i] := Byte(ext[i + 1]);
  end;
  if ln > wsMaxMsg then
    Exit;
  if ln > 0 then
  begin
    if not FConn.ReadExact(Integer(ln), TimeoutMS, Payload) then
      Exit;
    if masked then
      for i := 1 to Integer(ln) do
        Payload[i] := AnsiChar(Byte(Payload[i]) xor mask[(i - 1) mod 4]);
  end;
  Result := True;
end;

function TWSConn.ReadMessage(TimeoutMS: Integer; out Data: RawByteString): Boolean;
var
  op: Integer;
  bop: Byte;
  t0: Cardinal;
  left: Integer;
  payload: RawByteString;
  fin: Boolean;
  acc: RawByteString;
begin
  Result := False;
  Data := '';
  acc := '';
  t0 := TickNow;
  while True do
  begin
    left := TimeoutMS - Elapsed(t0);
    if left <= 0 then
      Exit;
    if not ReadFrame(left, bop, payload, fin) then
      Exit;
    op := bop;
    if (op = 0) or (op = 1) or (op = 2) then
    begin
      acc := acc + payload;
      if Length(acc) > wsMaxMsg then
        Exit;
    end
    else if op = 8 then
      Exit                       // 浏览器把调试连接关了
    else if op = 9 then
      WriteFrame($A, payload)    // ping → pong
    else
      Continue;
    if fin and ((op = 0) or (op = 1) or (op = 2)) then
    begin
      Data := acc;
      Exit(True);
    end;
  end;
end;

{ 握手：ws://host:port/path }
function WsDial(const RawURL: string; out ErrText: string): TWSConn;
var
  u, hostport, host, path, key: string;
  port, pp, i: Integer;
  sock: TSocket;
  conn: TNetConn;
  line, status, hdrs: string;
  rnd: RawByteString;
  head: RawByteString;
begin
  Result := nil;
  ErrText := '';
  u := TrimU(RawURL);
  if StartsWith(LowerU(u), 'ws://') then
    Delete(u, 1, 5)
  else
  begin
    ErrText := '只支持 ws:// 调试地址';
    Exit;
  end;
  pp := Pos('/', u);
  if pp = 0 then
  begin
    hostport := u;
    path := '/';
  end
  else
  begin
    hostport := Copy(u, 1, pp - 1);
    path := Copy(u, pp, MaxInt);
  end;
  i := LastDelimiter(':', hostport);
  if i > 0 then
  begin
    host := Copy(hostport, 1, i - 1);
    port := StrToIntDef(Copy(hostport, i + 1, MaxInt), 80);
  end
  else
  begin
    host := hostport;
    port := 80;
  end;
  if host = '' then
    host := '127.0.0.1';

  sock := DialTCP(port, 10000);
  if sock = INVALID_SOCKET then
  begin
    ErrText := Format('连接 %s:%d 失败', [host, port]);
    Exit;
  end;
  conn := TNetConn.Create(sock);
  conn.ReadTimeout := 15000;

  SetLength(rnd, 16);
  for i := 1 to 16 do
    rnd[i] := AnsiChar(Byte(Random(256)));
  key := B64Encode(rnd);

  head := 'GET ' + path + ' HTTP/1.1' + #13#10 +
    'Host: ' + hostport + #13#10 +
    'Upgrade: websocket' + #13#10 +
    'Connection: Upgrade' + #13#10 +
    'Sec-WebSocket-Key: ' + key + #13#10 +
    'Sec-WebSocket-Version: 13' + #13#10 + #13#10;
  if not conn.Send(head) then
  begin
    conn.Free;
    ErrText := '发送 WebSocket 握手失败';
    Exit;
  end;

  if not conn.ReadLine(15000, status) then
  begin
    conn.Free;
    ErrText := '读取 WebSocket 握手响应失败';
    Exit;
  end;
  if Pos('101', status) = 0 then
  begin
    conn.Free;
    ErrText := 'WebSocket 握手被拒绝: ' + TrimU(status);
    Exit;
  end;
  hdrs := '';
  while conn.ReadLine(15000, line) do
  begin
    if TrimU(line) = '' then
      Break;
    hdrs := hdrs + line + #13#10;
  end;
  Result := TWSConn.Create(conn);
end;

{ =========================================================
   HTTP（直接走 socket，避免 WinInet 的代理设置影响 127.0.0.1）
  ========================================================= }

function FindBin(const Hay, Needle: RawByteString; Start: Integer): Integer;
var
  i, j, n, m: Integer;
begin
  Result := 0;
  n := Length(Hay);
  m := Length(Needle);
  if (m = 0) or (m > n) or (Start < 1) then
    Exit;
  i := Start;
  while i <= n - m + 1 do
  begin
    j := 1;
    while (j <= m) and (Hay[i + j - 1] = Needle[j]) do
      Inc(j);
    if j > m then
      Exit(i);
    Inc(i);
  end;
end;

function Dechunk(const raw: RawByteString): RawByteString;
var
  p, lineEnd, sz, semi: Integer;
  line: string;
begin
  Result := '';
  p := 1;
  while p <= Length(raw) do
  begin
    lineEnd := FindBin(raw, #13#10, p);
    if lineEnd = 0 then
      Break;
    line := TrimU(Copy(raw, p, lineEnd - p));
    semi := Pos(';', line);
    if semi > 0 then
      line := TrimU(Copy(line, 1, semi - 1));
    sz := StrToIntDef('$' + line, -1);
    if sz <= 0 then
      Break;
    p := lineEnd + 2;
    if p + sz - 1 > Length(raw) then
      sz := Length(raw) - p + 1;
    if sz <= 0 then
      Break;
    Result := Result + Copy(raw, p, sz);
    Inc(p, sz + 2);
  end;
end;

function HttpGetLocal(Port: Integer; const PathQ: string; TimeoutMS: Integer;
  out Body: RawByteString; out ErrText: string): Boolean;
var
  sock: TSocket;
  conn: TNetConn;
  raw: RawByteString;
  req, hdr: string;
  cut: Integer;
  low: string;
begin
  Result := False;
  Body := '';
  ErrText := '';
  sock := DialTCP(Port, 3000);
  if sock = INVALID_SOCKET then
  begin
    ErrText := '连接调试端口失败';
    Exit;
  end;
  conn := TNetConn.Create(sock);
  try
    req := 'GET ' + PathQ + ' HTTP/1.1' + #13#10 +
      'Host: 127.0.0.1:' + IntToStr(Port) + #13#10 +
      'Accept: */*' + #13#10 +
      'Connection: close' + #13#10 + #13#10;
    if not conn.Send(req) then
    begin
      ErrText := '发送 HTTP 请求失败';
      Exit;
    end;
    if not conn.ReadAll(TimeoutMS, raw) then
    begin
      ErrText := '读取 HTTP 响应失败';
      Exit;
    end;
    cut := FindBin(raw, #13#10#13#10, 1);
    if cut = 0 then
    begin
      ErrText := 'HTTP 响应不完整';
      Exit;
    end;
    hdr := string(Copy(raw, 1, cut - 1));
    Body := Copy(raw, cut + 4, MaxInt);
    if (Pos(' 200', Copy(hdr, 1, 20)) = 0) and (Pos(' 101', Copy(hdr, 1, 20)) = 0) then
    begin
      ErrText := 'HTTP 状态异常: ' + Copy(hdr, 1, 40);
      Exit;
    end;
    low := LowerU(hdr);
    if Pos('transfer-encoding: chunked', low) > 0 then
      Body := Dechunk(Body);
    Result := True;
  finally
    conn.Free;
  end;
end;

{ =========================================================
   浏览器探测
  ========================================================= }

function BrowserEngine: string;
begin
  if not GBrowserProbed then
  begin
    { 设置里手填的路径优先：填了但文件不在就退回自动探测，不让用户卡在一个
      写错的路径上（配置里保留，改对了下次生效） }
    if (GBrowserOverride <> '') and FileExistsU(GBrowserOverride) then
      GBrowserExe := GBrowserOverride
    else
      GBrowserExe := FindBrowser;
    GBrowserProbed := True;
  end;
  Result := GBrowserExe;
end;

procedure SetBrowserOverride(const path: string);
var
  p: string;
begin
  p := TrimU(path);
  if GBrowserOverride = p then
    Exit;
  GBrowserOverride := p;
  { 换了指定路径就重探一次：已经在跑的浏览器会话不受影响，下次启动才用它 }
  GBrowserProbed := False;
  GBrowserExe := '';
end;

function BrowserAvailable: Boolean;
begin
  Result := BrowserEngine <> '';
end;

{ =========================================================
   TBrowserSession
  ========================================================= }

function TBrowserSession.HTTPGet(const PathQ: string; TimeoutMS: Integer;
  out Body: RawByteString; out ErrText: string): Boolean;
begin
  Result := HttpGetLocal(FPort, PathQ, TimeoutMS, Body, ErrText);
end;

function TBrowserSession.WaitReady(TimeoutMS: Integer): Boolean;
var
  t0: Cardinal;
  body: RawByteString;
  e: string;
begin
  Result := False;
  t0 := TickNow;
  while Elapsed(t0) < TimeoutMS do
  begin
    if HttpGetLocal(FPort, '/json/version', 2000, body, e) then
      Exit(True);
    Windows.Sleep(200);
  end;
end;

constructor TBrowserSession.Create;
begin
  inherited Create;
  FLock := SyncObjs.TCriticalSection.Create;
  FWS := nil;
  FHasProc := False;
  FMsgID := 0;
  FTargetID := '';
  FPort := 0;
end;

destructor TBrowserSession.Destroy;
begin
  Close;
  FLock.Free;
  inherited Destroy;
end;

function TBrowserSession.Alive: Boolean;
var
  code: DWORD;
  body: RawByteString;
  e: string;
begin
  Result := False;
  if (not FHasProc) or (FWS = nil) then
    Exit;
  code := 0;
  if not GetExitCodeProcess(FProc.hProcess, code) then
    Exit;
  if code <> STILL_ACTIVE then
    Exit;
  Result := HTTPGet('/json/version', 2000, body, e);
end;

procedure TBrowserSession.Close;
begin
  if FWS <> nil then
  begin
    FWS.Free;
    FWS := nil;
  end;
  if FHasProc then
  begin
    TerminateProcess(FProc.hProcess, 0);
    CloseHandle(FProc.hThread);
    CloseHandle(FProc.hProcess);
    FHasProc := False;
  end;
end;

function TBrowserSession.PageTarget(out TargetID, WSURL: string; out ErrText: string): Boolean;
var
  body: RawByteString;
  e: string;
  d: TJSONData;
  arr: TJSONArray;
  i: Integer;
  o: TJSONObject;
  oo: TJSONData;
begin
  Result := False;
  TargetID := '';
  WSURL := '';
  ErrText := '';
  if not HTTPGet('/json/list', 5000, body, e) then
  begin
    ErrText := e;
    Exit;
  end;
  d := JSONTryParse(string(body));
  if (d = nil) or (d.JSONType <> jtArray) then
  begin
    d.Free;
    ErrText := '解析标签页列表失败';
    Exit;
  end;
  arr := TJSONArray(d);
  try
    for i := 0 to arr.Count - 1 do
    begin
      oo := arr.Items[i];
      if (oo = nil) or (oo.JSONType <> jtObject) then
        Continue;
      o := TJSONObject(oo);
      if (JStr(o, 'type') = 'page') and (JStr(o, 'webSocketDebuggerUrl') <> '') then
      begin
        TargetID := JStr(o, 'id');
        WSURL := JStr(o, 'webSocketDebuggerUrl');
        Exit(True);
      end;
    end;
  finally
    arr.Free;
  end;
  { 一个标签页都没有（比如浏览器刚起来就崩了），让它新建一个 }
  if not HTTPGet('/json/new?about:blank', 5000, body, e) then
  begin
    ErrText := '没有可用标签页，且创建失败: ' + e;
    Exit;
  end;
  Windows.Sleep(300);
  if not HTTPGet('/json/list', 5000, body, e) then
  begin
    ErrText := e;
    Exit;
  end;
  d := JSONTryParse(string(body));
  if (d = nil) or (d.JSONType <> jtArray) then
  begin
    d.Free;
    ErrText := '解析标签页列表失败';
    Exit;
  end;
  arr := TJSONArray(d);
  try
    for i := 0 to arr.Count - 1 do
    begin
      oo := arr.Items[i];
      if (oo = nil) or (oo.JSONType <> jtObject) then
        Continue;
      o := TJSONObject(oo);
      if (JStr(o, 'type') = 'page') and (JStr(o, 'webSocketDebuggerUrl') <> '') then
      begin
        TargetID := JStr(o, 'id');
        WSURL := JStr(o, 'webSocketDebuggerUrl');
        Exit(True);
      end;
    end;
  finally
    arr.Free;
  end;
  ErrText := '没有可用标签页';
end;

function TBrowserSession.Connect(out ErrText: string): Boolean;
var
  tid, wsurl: string;
  res: string;
begin
  Result := False;
  ErrText := '';
  if FWS <> nil then
    Exit(True);
  if not PageTarget(tid, wsurl, ErrText) then
    Exit;
  FWS := WsDial(wsurl, ErrText);
  if FWS = nil then
  begin
    ErrText := '连接调试端口失败: ' + ErrText;
    Exit;
  end;
  FTargetID := tid;
  FMsgID := 0;
  { 开 Page 域，否则 Page.navigate / captureScreenshot 不可用（老版本可能不支持，不致命） }
  Call('Page.enable', '', 5000, res, ErrText);
  Result := True;
  ErrText := '';
end;

function TBrowserSession.Call(const Method, ParamsJSON: string; TimeoutMS: Integer;
  out ResJSON: string; out ErrText: string): Boolean;
var
  o: TJSONObject;
  pd: TJSONData;
  payload: string;
  id: Integer;
  t0, left: Integer;
  data: RawByteString;
  d, x: TJSONData;
  oo: TJSONObject;
begin
  Result := False;
  ResJSON := '';
  ErrText := '';
  FLock.Enter;
  try
    if FWS = nil then
    begin
      ErrText := 'CDP 未连接';
      Exit;
    end;
    Inc(FMsgID);
    id := FMsgID;
    o := TJSONObject.Create;
    try
      o.Add('id', id);
      o.Add('method', Method);
      if TrimU(ParamsJSON) <> '' then
      begin
        pd := JSONTryParse(ParamsJSON);
        if pd <> nil then
          o.Add('params', pd);
      end;
      payload := o.AsJSON;
    finally
      o.Free;
    end;
    if not FWS.WriteText(RawByteString(payload)) then
    begin
      ErrText := '发送 CDP 命令失败';
      Exit;
    end;
    t0 := TickNow;
    while True do
    begin
      left := TimeoutMS - Elapsed(t0);
      if left <= 0 then
      begin
        ErrText := Format('等待 %s 的响应超时', [Method]);
        Exit;
      end;
      if not FWS.ReadMessage(left, data) then
      begin
        ErrText := Format('等待 %s 的响应失败（连接已断）', [Method]);
        Exit;
      end;
      d := JSONTryParse(string(data));
      GBrowserRawLast := data;
      if d = nil then
        Continue;
      try
        if d.JSONType <> jtObject then
          Continue;
        oo := TJSONObject(d);
        if JInt(oo, 'id', -1) <> id then
          Continue;                    // 事件消息（Page.loadEventFired 之类）
        x := oo.Find('error');
        if (x <> nil) and (x.JSONType = jtObject) then
        begin
          ErrText := Method + ': ' + JStr(TJSONObject(x), 'message', '未知错误');
          Exit;
        end;
        x := oo.Find('result');
        if x <> nil then
          ResJSON := x.AsJSON
        else
          ResJSON := '{}';
        Result := True;
        Exit;
      finally
        d.Free;
      end;
    end;
  finally
    FLock.Leave;
  end;
end;

function TBrowserSession.Eval(const Expr: string; Await: Boolean; out ErrText: string): string;
var
  p: TJSONObject;
  res: string;
  d, x: TJSONData;
  o, r: TJSONObject;
  desc, txt: string;
begin
  Result := '';
  ErrText := '';
  p := TJSONObject.Create;
  try
    p.Add('expression', Expr);
    p.Add('returnByValue', True);
    p.Add('awaitPromise', Await);
    p.Add('userGesture', True);
    if not Call('Runtime.evaluate', p.AsJSON, 40000, res, ErrText) then
      Exit;
  finally
    p.Free;
  end;
  d := JSONTryParse(res);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    d.Free;
    ErrText := 'JS 执行结果无法解析';
    Exit;
  end;
  try
    o := TJSONObject(d);
    x := o.Find('exceptionDetails');
    if (x <> nil) and (x.JSONType = jtObject) then
    begin
      desc := '';
      txt := JStr(TJSONObject(x), 'text');
      r := JObj(TJSONObject(x), 'exception');
      if r <> nil then
        desc := JStr(r, 'description');
      if desc = '' then
        desc := txt;
      ErrText := 'JS 抛错: ' + TrimU(desc);
      Exit;
    end;
    r := JObj(o, 'result');
    if r = nil then
    begin
      Result := '(空)';
      Exit;
    end;
    x := r.Find('value');
    if (x = nil) or (x.JSONType = jtNull) then
    begin
      desc := JStr(r, 'description');
      if desc <> '' then
        Result := desc
      else
        Result := '(空)';
      Exit;
    end;
    if x.JSONType = jtString then
      Result := x.AsString
    else
      Result := x.AsJSON;
  finally
    d.Free;
  end;
end;

function TBrowserSession.Navigate(const URL: string; out ErrText: string): string;
var
  p: TJSONObject;
  res: string;
  t0: Cardinal;
  state, title: string;
  e2: string;
begin
  Result := '';
  ErrText := '';
  p := TJSONObject.Create;
  try
    p.Add('url', URL);
    if not Call('Page.navigate', p.AsJSON, 30000, res, ErrText) then
      Exit;
  finally
    p.Free;
  end;
  t0 := TickNow;
  while Elapsed(t0) < 30000 do
  begin
    Windows.Sleep(250);
    state := Eval('document.readyState', False, e2);
    if e2 <> '' then
      Continue;
    if (state = 'complete') or (state = 'interactive') then
    begin
      title := Eval('document.title', False, e2);
      Result := '已打开 ' + URL + #10 + '标题: ' + TrimU(title);
      Exit;
    end;
  end;
  Result := '已发起导航 ' + URL + '，但 30 秒内未等到加载完成（可继续用 browser_eval 检查状态）';
end;

{ =========================================================
   会话管理
  ========================================================= }

function BrowserDataDir: string;
var
  base: string;
begin
  base := SysUtils.GetEnvironmentVariable('LOCALAPPDATA');
  if base = '' then
    base := TempPathU;
  Result := PathJoin(PathJoin(base, 'wzx'), 'browser');
  EnsureDir(Result);
end;

{ 起一个后台进程，不等待 }
function SpawnDetached(const Exe, Args: string; out proc: TProcessInformation): Boolean;
var
  si: TStartupInfoW;
  cmd, dir: WideString;
begin
  Result := False;
  FillChar(si, SizeOf(si), 0);
  si.cb := SizeOf(si);
  cmd := '"' + Exe + '"';
  if TrimU(Args) <> '' then
    cmd := cmd + ' ' + Args;
  dir := ExtractFileDir(Exe);
  UniqueString(cmd);
  UniqueString(dir);
  proc.hProcess := 0;
  proc.hThread := 0;
  Result := CreateProcessW(nil, PWideChar(cmd), nil, nil, False, 0, nil,
    PWideChar(dir), si, proc);
end;

function LaunchBrowser(const Exe, DataDir: string; Port: Integer; Headless: Boolean;
  out proc: TProcessInformation): Boolean;
var
  args: string;
begin
  args := Format('--remote-debugging-port=%d', [Port]) +
    ' "--user-data-dir=' + DataDir + '"' +
    ' --no-first-run --no-default-browser-check' +
    ' --disable-background-networking --disable-popup-blocking' +
    ' about:blank';
  if Headless then
    args := '--headless=new --disable-gpu ' + args;
  Result := SpawnDetached(Exe, args, proc);
end;

{ 上一次没退干净的浏览器会在 profile 目录里留下 SingletonLock 之类的锁，
  新进程一起来就自己退掉，调试端口自然永远不开 —— 表现就是「20 秒内没有
  打开调试端口」。启动前先清一遍这些锁。 }
procedure CleanBrowserLocks(const dir: string);
const
  names: array[0..3] of string = ('SingletonLock', 'SingletonCookie',
    'SingletonSocket', 'lockfile');
var
  i: Integer;
  n: string;
begin
  for i := Low(names) to High(names) do
  begin
    n := PathJoin(dir, names[i]);
    try
      if FileExistsU(n) then
        SysUtils.DeleteFile(n);
    except
      { 锁被占用就跳过；真占用的话端口探测会失败，错误信息照样能给出来 }
    end;
  end;
end;

{ 进程还在不在（不阻塞） }
function ProcAlive(const proc: TProcessInformation): Boolean;
begin
  Result := False;
  if proc.hProcess = 0 then
    Exit;
  Result := Windows.WaitForSingleObject(proc.hProcess, 0) = WAIT_TIMEOUT;
end;

function TrySession(const Exe, DataDir: string; Port: Integer; Headless: Boolean;
  TimeoutMS: Integer; out why: string): TBrowserSession;
var
  proc: TProcessInformation;
  s: TBrowserSession;
begin
  Result := nil;
  if not LaunchBrowser(Exe, DataDir, Port, Headless, proc) then
    Exit;
  s := TBrowserSession.Create;
  s.FExe := Exe;
  s.FPort := Port;
  s.FDataDir := DataDir;
  s.FProc := proc;
  s.FHasProc := True;
  s.FHeadless := Headless;
  if not s.WaitReady(TimeoutMS) then
  begin
    { 分清两种失败：进程已经退出（多半被杀软拦了、或 profile 被占用），
      还是进程活着但端口一直没响应（老版本浏览器 / 端口异常） }
    if ProcAlive(proc) then
      why := Format('进程还在，但 %d 毫秒内调试端口没响应', [TimeoutMS])
    else
      why := Format('浏览器进程启动后立即退出（%d 毫秒内端口未打开）', [TimeoutMS]);
    s.Close;
    s.Free;
    Exit;
  end;
  Result := s;
end;

function EnsureBrowser(Headless: Boolean; out ErrText: string): TBrowserSession;
var
  exe, dataDir: string;
  port: Integer;
  s: TBrowserSession;
  why: string;
begin
  Result := nil;
  ErrText := '';
  exe := BrowserEngine;              // 探测缓存，必须在拿锁之前（避免重入同一把锁）
  if exe = '' then
  begin
    ErrText := '本机没有找到 Chrome 或 Edge（浏览器控制需要 Chromium 内核浏览器）';
    Exit;
  end;
  GBrowserLock.Enter;
  try
    if GBrowserSess <> nil then
    begin
      if GBrowserSess.Alive then
      begin
        Result := GBrowserSess;
        Exit;
      end;
      GBrowserSess.Close;
      GBrowserSess.Free;
      GBrowserSess := nil;
    end;
    dataDir := BrowserDataDir;
    port := FreePort(cdpDefaultPort);
    if port = 0 then
    begin
      ErrText := '9222 起 20 个端口都被占用，无法启动调试端口';
      Exit;
    end;
    { 冷启动（首次拉起 Edge + 杀软扫描）常常超过 20 秒，给到 45 秒；
      退回有头的第二次再给 30 秒。启动前清掉上次残留的 profile 锁。 }
    CleanBrowserLocks(dataDir);
    s := TrySession(exe, dataDir, port, Headless, 45000, why);
    if (s = nil) and Headless then
      s := TrySession(exe, dataDir, port, False, 30000, why);  // 老版本不认 --headless=new，退回有头
    if s = nil then
    begin
      ErrText := '浏览器没能打开调试端口：' + why +
        '。可以试试：关掉所有 Chrome/Edge 窗口后重试，或把杀毒软件对该浏览器的拦截放开';
      Exit;
    end;
    GBrowserSess := s;
    Result := s;
  finally
    GBrowserLock.Leave;
  end;
end;

procedure BrowserShutdown;
begin
  if GBrowserLock = nil then
    Exit;
  GBrowserLock.Enter;
  try
    if GBrowserSess <> nil then
    begin
      GBrowserSess.Close;
      GBrowserSess.Free;
      GBrowserSess := nil;
    end;
  finally
    GBrowserLock.Leave;
  end;
end;

{ =========================================================
   工具实现
  ========================================================= }

function NormalizeURL(const raw: string): string;
var
  u, low: string;
  pf: TStrArr;
  i: Integer;
begin
  u := TrimU(raw);
  if u = '' then
    Exit('about:blank');
  low := LowerU(u);
  pf := SplitStr('http://|https://|file://|ftp://|about:|data:|chrome://|edge://|view-source:', '|');
  for i := 0 to High(pf) do
    if StartsWith(low, pf[i]) then
      Exit(u);
  Result := 'https://' + u;
end;

function JSONQuoteStr(const s: string): string;
var
  j: TJSONString;
begin
  j := TJSONString.Create(s);
  try
    Result := j.AsJSON;
  finally
    j.Free;
  end;
end;

function BrowserOpenTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  u, e2: string;
  s: TBrowserSession;
  headless: Boolean;
begin
  Result := '';
  err := '';
  o := JParseObj(argsJSON);
  try
    u := JStr(o, 'url');
    headless := JBool(o, 'headless', False);
  finally
    o.Free;
  end;
  s := EnsureBrowser(headless, err);
  if s = nil then
    Exit;
  if not s.Connect(err) then
    Exit;
  u := NormalizeURL(u);
  Result := s.Navigate(u, e2);
  if e2 <> '' then
  begin
    err := e2;
    Result := '';
    Exit;
  end;
  Result := Result + #10 + Format('引擎: %s，端口 %d',
    [ExtractFileName(s.FExe), s.FPort]);
end;

function BrowserEvalTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  js: string;
  awa: Boolean;
  s: TBrowserSession;
  e2: string;
begin
  Result := '';
  err := '';
  o := JParseObj(argsJSON);
  try
    js := JStr(o, 'js');
    awa := JBool(o, 'await', False);
  finally
    o.Free;
  end;
  if TrimU(js) = '' then
  begin
    err := 'js 不能为空';
    Exit;
  end;
  s := EnsureBrowser(False, err);
  if s = nil then
    Exit;
  if not s.Connect(err) then
    Exit;
  Result := s.Eval(js, awa, e2);
  if e2 <> '' then
  begin
    err := e2;
    Result := '';
    Exit;
  end;
  Result := TruncateU(Result, maxToolOutput);
end;

function BrowserClickTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  sel: string;
  js, q: string;
  s: TBrowserSession;
  e2: string;
begin
  Result := '';
  err := '';
  o := JParseObj(argsJSON);
  try
    sel := JStr(o, 'selector');
  finally
    o.Free;
  end;
  q := #39;
  js := '(function(){' + #10 +
    '  var el = document.querySelector(' + JSONQuoteStr(sel) + ');' + #10 +
    '  if (!el) return ' + q + 'ELEMENT_NOT_FOUND' + q + ';' + #10 +
    '  el.scrollIntoView({block:' + q + 'center' + q + ', inline:' + q + 'center' + q + '});' + #10 +
    '  if (el.disabled) return ' + q + 'DISABLED' + q + ';' + #10 +
    '  el.focus && el.focus();' + #10 +
    '  el.click();' + #10 +
    '  return ' + q + 'CLICKED:' + q + ' + el.tagName.toLowerCase() + (el.innerText ? ' +
    q + ':' + q + ' + el.innerText.trim().slice(0,40) : ' + q + q + ');' + #10 +
    '})()';
  s := EnsureBrowser(False, err);
  if s = nil then
    Exit;
  if not s.Connect(err) then
    Exit;
  Result := s.Eval(js, False, e2);
  if e2 <> '' then
  begin
    err := e2;
    Result := '';
    Exit;
  end;
  if Result = 'ELEMENT_NOT_FOUND' then
  begin
    err := '页面上找不到元素 ' + sel;
    Result := '';
  end;
end;

function BrowserTextTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  sel: string;
  lim: Integer;
  js: string;
  s: TBrowserSession;
  e2: string;
begin
  Result := '';
  err := '';
  o := JParseObj(argsJSON);
  try
    sel := JStr(o, 'selector');
    lim := JInt(o, 'limit', 0);
  finally
    o.Free;
  end;
  if (lim <= 0) or (lim > 20000) then
    lim := 4000;
  if TrimU(sel) = '' then
    js := Format('(function(){var t=document.body?document.body.innerText:'''';return t.slice(0,%d);})()', [lim])
  else
    js := Format('(function(){var el=document.querySelector(%s);if(!el)return ''ELEMENT_NOT_FOUND'';' +
      'return (el.innerText||el.textContent||'''').slice(0,%d);})()',
      [JSONQuoteStr(sel), lim]);
  s := EnsureBrowser(False, err);
  if s = nil then
    Exit;
  if not s.Connect(err) then
    Exit;
  Result := s.Eval(js, False, e2);
  if e2 <> '' then
  begin
    err := e2;
    Result := '';
    Exit;
  end;
  if Result = 'ELEMENT_NOT_FOUND' then
  begin
    err := '页面上找不到元素 ' + sel;
    Result := '';
    Exit;
  end;
  if TrimU(Result) = '' then
  begin
    Result := '(元素没有可见文本)';
    Exit;
  end;
  Result := TruncateU(Result, maxToolOutput);
end;

function BrowserShotTool(const argsJSON, workDir: string; out err: string): string;
var
  o: TJSONObject;
  path, full, wd, e: string;
  renamed: Boolean;
  fullPage: Boolean;
  p: TJSONObject;
  res: string;
  d: TJSONData;
  data64: string;
  bin: RawByteString;
  s: TBrowserSession;
  fs: TFileStream;
begin
  Result := '';
  err := '';
  o := JParseObj(argsJSON);
  try
    path := JStr(o, 'path');
    fullPage := JBool(o, 'fullPage', False);
  finally
    o.Free;
  end;
  s := EnsureBrowser(False, err);
  if s = nil then
    Exit;
  if not s.Connect(err) then
    Exit;
  p := TJSONObject.Create;
  try
    { 一律 JPEG：浏览器整页截图用 PNG 常有几 MB，模型那边按 KB 限额，
      转一道 JPEG 既省流量又少一次重压。质量 90 对网页文字够用。 }
    p.Add('format', 'jpeg');
    p.Add('quality', 90);
    if fullPage then
      p.Add('captureBeyondViewport', True);
    if not s.Call('Page.captureScreenshot', p.AsJSON, 30000, res, err) then
      Exit;
  finally
    p.Free;
  end;
  d := JSONTryParse(res);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    d.Free;
    err := '截图结果无法解析';
    Exit;
  end;
  try
    data64 := JStr(TJSONObject(d), 'data');
  finally
    d.Free;
  end;
  if data64 = '' then
  begin
    err := '截图结果里没有数据';
    Exit;
  end;
  bin := B64Decode(data64);
  if Length(bin) = 0 then
  begin
    err := '截图数据解码失败';
    Exit;
  end;
  full := TrimU(path);
  wd := TrimU(workDir);
  if full = '' then
    full := PathJoin(TempPathU, 'shot_' + FormatDateTime('yyyymmdd_hhnnss', Now) + '.jpg')
  else if not ((Length(full) > 1) and (full[2] = ':')) then
  begin
    if wd = '' then
      wd := GetCurrentDir;
    full := PathJoin(wd, full);
  end;
  { CDP 的 Page.captureScreenshot 这里固定成 JPEG（format=jpeg），但模型常常
    自己传 path=xxx.png。原样写下去就是「叫 png 的 JPEG」，read_image / 缩略图
    按后缀挑解码器时会报 Wrong image format。内容既然定了，扩展名就得跟着改。 }
  renamed := False;
  if full <> '' then
  begin
    e := LowerU(ExtractFileExt(full));
    if (e <> '.jpg') and (e <> '.jpeg') then
    begin
      full := ChangeFileExt(full, '.jpg');
      renamed := True;
    end;
  end;
  try
    fs := TFileStream.Create(full, fmCreate);
    try
      if Length(bin) > 0 then
        fs.WriteBuffer(bin[1], Length(bin));
    finally
      fs.Free;
    end;
  except
    on E: Exception do
    begin
      err := '写截图文件失败: ' + E.Message;
      Exit;
    end;
  end;
  Result := Format('截图已保存: %s（%s）', [full, HumanBytes(Length(bin))]);
  if renamed then
    Result := Result + '（浏览器截图固定为 JPEG，扩展名已改为 .jpg）';
end;

initialization
  Randomize;
  InitB64Rev;
  GBrowserLock := SyncObjs.TCriticalSection.Create;
  GBrowserProbed := False;
  GBrowserExe := '';
  GBrowserSess := nil;

finalization
  BrowserShutdown;
  FreeAndNil(GBrowserLock);

end.
