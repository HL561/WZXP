unit wxhttp;
{ HTTP(S) 客户端：直接走 WinInet，支持流式读取（SSE 必需）。
  为什么不用 fcl-web 的 fphttpclient：它把响应读完才返回，做不了「边收边显示」；
  WinInet 还能免 DLL 依赖地走系统代理与 TLS，XP 上也能跑。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, Windows, wininet, wxutil, wxi18n;

type
  { 收到一块数据。Continue_ 置 False 表示主动中止（用户点了停止）。 }
  TStreamSink = procedure(const Chunk: RawByteString; var Continue_: Boolean) of object;

  { TLS 桥的使用策略，见 TlsBridgeMode 的注释 }
  TTlsBridgeMode = (tbAuto, tbAlways, tbNever);

  THttpOutcome = record
    OK: Boolean;
    Status: Integer;
    Body: RawByteString;
    Error: string;
    { 是否「放宽证书校验」之后才成功的（只在显式开启 tls_relaxed / --tls-relaxed
      时可能出现；默认关闭，校验失败应报错或走 TLS 桥） }
    Relaxed: Boolean;
    { 放宽时抓到的对端证书主题（CN=...），给用户看它到底连到了谁 }
    ServerCert: string;
    { 本次请求是否经由本机 TLS 桥（wxtlsbridge.exe）转发 }
    Bridged: Boolean;
    { 失败发生在连接/握手/发包阶段（还没拿到 HTTP 响应）：可以安全换桥重试。
      读取响应中途断流时不会置位，避免重发 POST 造成重复请求。 }
    ConnFailed: Boolean;
  end;

var
  { 证书校验失败时是否自动放宽再试一次再发一遍。
    **默认关闭（False）**：新老系统都一样，校验失败先报错或由桥用完整校验重试；
    只有用户在配置里显式写 `"tls_relaxed": true`（或启动参数 `--tls-relaxed`）
    才会打开。理由：放宽后等于把中间人门槛降为零（API Key/对话/更新包都可能被劫持），
    必须由用户知情选择，不能按系统版本偷偷开。
    注意：只有「不走 TLS 桥」直连 HTTPS 时才轮得到它；Win7/8 直连失败会先尝试桥，
    而放宽一旦打开会先于回落桥生效，因此不建议在 Win8.1 及更早系统上开启。
    想代码内改：wxhttp.HttpsRelaxedFallback := True / False。 }
  HttpsRelaxedFallback: Boolean = False;

  { 桥的使用策略。
    tbAuto  ：XP/2000/2003（主版本 ≤5）直接走桥（schannel 握手阶段就会失败）；
              Vista / Win7 / Win8 / Win8.1（6.0～6.3）先直连，直连在连接/握手
              阶段连不上时自动改用桥再试一次；Win10 及以上直连不回落。
              系统主版本取不到（0）时按老系统处理。
    tbAlways：一律走桥（全系统统一一套 TLS 栈，便于对照排查）。
    tbNever ：从不走桥，纯 WinInet。 }
  TlsBridgeMode: TTlsBridgeMode = tbAuto;
  TlsBridgePort: Integer = 18781;
  { 上一次启动桥失败的原因（成功时为空），排错用 }
  TlsBridgeError: string;

{ 主版本 ≥6（Vista/Win7/Win8/8.1）默认直连、直连失败时自动回落桥；Win10+ 不回落。WXD_TLS=always 可强制走桥（自测用） }
var
  GTlsModeInit: Boolean = False;

{ 只放宽「证书过期」(12037) 这一种错误：技能市场访问腾讯 SkillHub 时用
  （那边证书已过期）。按线程生效，不会波及同进程里别的请求。 }
procedure SetAllowExpiredCert(b: Boolean);

function HttpRequest(const Method, URL, ExtraHeaders: string;
  const Body: RawByteString; Sink: TStreamSink): THttpOutcome;
function HttpPostJSON(const URL, ExtraHeaders, Body: string): THttpOutcome;
function HttpGetText(const URL: string): THttpOutcome;
{ 同上，但可以指定连接/收包超时（毫秒）。检查更新这种「等不起」的请求用：
  默认 30 秒连接超时对用户来说等于卡死。 }
function HttpGetTextT(const URL: string; TimeoutMs: Integer): THttpOutcome;
function UrlEncodeU(const s: string): string;
function WinInetHint(code: DWORD): string;
{ 确保本机 TLS 桥在跑（必要时拉起 wxtlsbridge.exe）。失败返回 False。 }
function TlsBridgeEnsure: Boolean;
{ 当前是否该走桥（按 TlsBridgeMode 与系统版本判断，结果缓存） }
function TlsBridgeWanted: Boolean;
{ 直连失败后是否值得尝试桥：Win8.1/8/7/Vista 及以下为 True（XP/2003 本来就走桥） }
function TlsBridgeFallbackWanted: Boolean;
{ 系统主版本号（5 = 2000/XP/2003，6 = Vista/7/8，10 = 10/11） }
function OsMajorVersion: DWORD;
{ 系统次版本号（Win7 = 6.1，Vista/Server2008 = 6.0） }
function OsMinorVersion: DWORD;

implementation

threadvar
  { 只为「证书过期」开的口子，见 interface 里的 SetAllowExpiredCert }
  GAllowExpiredCert: Boolean;

procedure SetAllowExpiredCert(b: Boolean);
begin
  GAllowExpiredCert := b;
end;

const
  AGENT = 'Mozilla/5.0 (compatible; wzx/1.0)';

type
  TUrlParts = record
    Scheme: string;
    Host: string;
    Port: Integer;
    Path: string;
    Secure: Boolean;
  end;

{ RtlGetVersion 返回真实内核版本，不按 exe manifest 伪装。
  GetVersionEx 在无 Win8.1/10 manifest 时只报 6.2，会把 Win10/11 当 Win8。
  这里结构布局与 TOSVersionInfoW 完全一致（只是 DWORD 返回码），直接复用。 }
function RtlGetVersionX(var v: TOSVersionInfoW): LongInt; stdcall;
  external 'ntdll' name 'RtlGetVersion';

function ParseUrl(const URL: string): TUrlParts;
var
  rest, hostport: string;
  p, q: Integer;
begin
  Result.Scheme := 'http';
  Result.Host := '';
  Result.Port := 80;
  Result.Path := '/';
  Result.Secure := False;

  rest := URL;
  p := Pos('://', rest);
  if p > 0 then
  begin
    Result.Scheme := LowerCase(Copy(rest, 1, p - 1));
    rest := Copy(rest, p + 3, Length(rest));
  end;
  if Result.Scheme = 'https' then
  begin
    Result.Secure := True;
    Result.Port := 443;
  end;
  q := Pos('/', rest);
  if q = 0 then
  begin
    hostport := rest;
    Result.Path := '/';
  end
  else
  begin
    hostport := Copy(rest, 1, q - 1);
    Result.Path := Copy(rest, q, Length(rest));
  end;
  p := Pos(':', hostport);
  if p > 0 then
  begin
    Result.Host := Copy(hostport, 1, p - 1);
    Result.Port := StrToIntDef(Copy(hostport, p + 1, Length(hostport)), Result.Port);
  end
  else
    Result.Host := hostport;
end;

function UrlEncodeU(const s: string): string;
const
  hex = '0123456789ABCDEF';
var
  i: Integer;
  c: Char;
begin
  Result := '';
  for i := 1 to Length(s) do
  begin
    c := s[i];
    if (c in ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~', '/', ':', '\']) then
      Result := Result + c
    else
      Result := Result + '%' + hex[(Ord(c) shr 4) + 1] + hex[(Ord(c) and 15) + 1];
  end;
end;

{ =========================================================
  证书相关
  XP 的 WinInet（schannel）有两个绕不过去的限制：
    1) 不发 SNI —— 共享 CDN 只能按 IP 返回默认站点的证书，
       api.deepseek.com 这条链上拿到的是 *.unionpayintl.com 的证书；
    2) 根证书库停在 2014 年前，没有 DigiCert Global Root G2，
       而且签名算法是 SHA-256（XP 需 KB968730 才认）。
  两者都会让 HttpSendRequest 直接失败。WinInet 没有「换信任库」的接口，
  唯一能做的是失败后放宽校验再发一次，并把对端证书打出来交给用户判断。
  ========================================================= }

function WinInetHint(code: DWORD): string;
begin
  case code of
    12002: Result := Tr('连接超时', 'Connection timed out');
    12007: Result := Tr('域名解析失败（DNS 不可用）', 'DNS lookup failed');
    12029: Result := Tr('无法连接服务器（网络不通或被拦截）', 'Cannot reach the server (network down or blocked)');
    12030: Result := Tr('连接被服务器中断', 'Connection closed by the server');
    12031: Result := Tr('连接被重置', 'Connection reset');
    12037: Result := Tr('服务器证书已过期或尚未生效', 'Server certificate expired or not yet valid');
    12038: Result := Tr('服务器证书与域名不匹配', 'Server certificate does not match the host');
    12044: Result := Tr('服务器证书缺少吊销状态信息', 'Server certificate lacks revocation status');
    12045: Result := Tr('服务器证书有问题（根证书不受信任）', 'Server certificate problem (untrusted root)');
    12057: Result := Tr('无法检查服务器证书的吊销状态', 'Cannot check certificate revocation status');
    12157: Result := Tr('安全通道建立失败（TLS 协议/算法不支持，或根证书不受信任）', 'Secure channel setup failed (unsupported TLS/cipher, or untrusted root)');
    12169: Result := Tr('服务器证书无效', 'Server certificate is invalid');
    12170: Result := Tr('服务器证书已被吊销', 'Server certificate has been revoked');
  else
    Result := Tr('未知错误', 'Unknown error');
  end;
end;

function IsCertErrorCode(code: DWORD): Boolean;
begin
  case code of
    12037, 12038, 12044, 12045, 12057, 12157, 12169, 12170:
      Result := True;
  else
    Result := False;
  end;
end;

{ 把 WinInet 返回的字符串拷成 UTF-8。
  注意：INTERNET_CERTIFICATE_INFO 的字段是 LPSTR（ANSI），即使调的是 W 版 API
  也照样返回 ANSI 字节 —— 按宽字符读会得到一串乱码。 }
function CertField(p: Pointer): string;
begin
  Result := '';
  if p = nil then
    Exit;
  try
    Result := Trim(AnsiToUtf8(AnsiString(PAnsiChar(p))));
  except
    Result := '';
  end;
end;

{ 读对端证书的主题/颁发者。只在放宽成功后调用一次 }
function QueryPeerCert(hReq: HINTERNET): string;
var
  info: INTERNET_CERTIFICATE_INFO;
  len: DWORD;
  subj, issu: string;
begin
  Result := '';
  FillChar(info, SizeOf(info), 0);
  len := SizeOf(info);
  if not InternetQueryOptionW(hReq, INTERNET_OPTION_SECURITY_CERTIFICATE_STRUCT,
    @info, @len) then
    Exit;
  subj := CertField(info.lpszSubjectInfo);
  issu := CertField(info.lpszIssuerInfo);
  Result := subj;
  if issu <> '' then
  begin
    if Result <> '' then
      Result := Result + Tr('  |  颁发者: ', '  |  Issuer: ') + issu
    else
      Result := issu;
  end;
end;

{ =========================================================
  本机 TLS 桥（wxtlsbridge.exe）
  背景：XP 的 schannel 可能在**握手阶段**就失败（WinInet 报 12157），
  这时证书校验压根没走到，SECURITY_FLAG_IGNORE_* 无效。桥用 Go 的 TLS 栈，
  根证书内置，校验完整；本机这一段只是明文回环，不出机器。
  ========================================================= }

{ 取 URL 里 scheme://host:port 这一段（不含路径） }
function UrlOriginOf(const URL: string): string;
var
  p: Integer;
begin
  Result := '';
  p := Pos('://', URL);
  if p = 0 then
    Exit;
  p := p + 3;
  while p <= Length(URL) do
  begin
    if URL[p] = '/' then
      Break;
    Inc(p);
  end;
  Result := Copy(URL, 1, p - 1);
end;

{ 取 URL 中 host 之后的部分（含查询串），没有就返回 '/' }
function UrlPathOf(const URL: string): string;
var
  p: Integer;
begin
  Result := '/';
  p := Pos('://', URL);
  if p > 0 then
    p := p + 3
  else
    p := 1;
  while p <= Length(URL) do
  begin
    if URL[p] = '/' then
    begin
      Result := Copy(URL, p, Length(URL));
      Exit;
    end;
    Inc(p);
  end;
end;

var
  GBridgeOk: Boolean = False;      { 本进程内已确认桥可用 }
  GBridgeTried: Boolean = False;   { 已尝试过一次，避免反复拉进程 }
  GOsMajor: DWORD = 0;             { 系统主版本号，0 = 取不到 }
  GOsMinor: DWORD = 0;
  GOsMajorKnown: Boolean = False;

procedure OsVersionCached;
var
  v: TOSVersionInfoW;
  ov: string;
  p: Integer;
begin
  if GOsMajorKnown then
    Exit;
  { 排错/自测用：WXD_TLS_OS=6.1 / 6.2 可在新系统上模拟 Win7 / Win8 的直连失败回落策略 }
  ov := Trim(SysUtils.GetEnvironmentVariable('WXD_TLS_OS'));
  if ov <> '' then
  begin
    p := Pos('.', ov);
    if p > 0 then
    begin
      GOsMajor := DWORD(StrToIntDef(Copy(ov, 1, p - 1), 0));
      GOsMinor := DWORD(StrToIntDef(Copy(ov, p + 1, MaxInt), 0));
    end
    else
    begin
      GOsMajor := DWORD(StrToIntDef(ov, 0));
      GOsMinor := 0;
    end;
    if GOsMajor > 0 then
    begin
      GOsMajorKnown := True;
      Exit;
    end;
  end;
  FillChar(v, SizeOf(v), 0);
  v.dwOSVersionInfoSize := SizeOf(v);
  { 先用 RtlGetVersion 拿真实版本；失败再回退 GetVersionEx。
    6.2 与真实的 10 对这处判断结果一致（都 >=6.2 直连），只影响显示精度。 }
  if RtlGetVersionX(v) = 0 then
  begin
    GOsMajor := v.dwMajorVersion;
    GOsMinor := v.dwMinorVersion;
  end
  else if GetVersionExW(v) then
  begin
    GOsMajor := v.dwMajorVersion;
    GOsMinor := v.dwMinorVersion;
  end
  else
  begin
    GOsMajor := 0;
    GOsMinor := 0;
  end;
  GOsMajorKnown := True;
end;

function OsMajorVersion: DWORD;
begin
  OsVersionCached;
  Result := GOsMajor;
end;

function OsMinorVersion: DWORD;
begin
  OsVersionCached;
  Result := GOsMinor;
end;

function TlsBridgeWanted: Boolean;
var
  m: DWORD;
  s: string;
begin
  { WXD_TLS=always|never|auto：给排错和自测用，不改配置就能强制走/不走桥 }
  if not GTlsModeInit then
  begin
    GTlsModeInit := True;
    s := LowerCase(Trim(SysUtils.GetEnvironmentVariable('WXD_TLS')));
    if s = 'always' then
      TlsBridgeMode := tbAlways
    else if s = 'never' then
      TlsBridgeMode := tbNever;
  end;
  case TlsBridgeMode of
    tbAlways:
      Exit(True);
    tbNever:
      Exit(False);
  end;
  m := OsMajorVersion;
  { 5 = 2000/XP/2003：schannel 太老，必须走桥。
    0 = 版本号取不到，保守起见也走桥（宁可多一跳，也别让用户发不出话）。
    Vista(6.0)～Win8.1(6.3) 先直连，失败后再由 TlsBridgeFallbackWanted 触发换桥；
    Win10(10.0) 及以上不回落，继续用系统证书库与系统代理。 }
  Result := (m = 0) or (m <= 5);
end;

function TlsBridgeFallbackWanted: Boolean;
var
  m, mn: DWORD;
begin
  case TlsBridgeMode of
    tbAlways: Exit(True);
    tbNever: Exit(False);
  end;
  m := OsMajorVersion;
  mn := OsMinorVersion;
  { 主版本 0 = 取不到，按老系统；<6 = XP/2003；6.x = Vista(6.0)/Win7(6.1)/
    Win8(6.2)/Win8.1(6.3)，全部在直连失败时兜底走桥。
    Win10(10.0) 及以上系统证书与 schannel 足够新，不再兜底。
    可用 WXD_TLS_OS=6.1 或 6.2 模拟验证。 }
  Result := (m = 0) or (m <= 6);
end;

{ 桥的 /__ping 是否 200。用直连模式，别让系统代理插手回环地址 }
function BridgeAlive(const port: Integer): Boolean;
var
  hOpen, hUrl: HINTERNET;
  t: DWORD;
  code: array[0..7] of DWORD;
  len, idx: DWORD;
begin
  Result := False;
  hOpen := InternetOpenW(PWideChar(UToWide(AGENT)), INTERNET_OPEN_TYPE_DIRECT, nil, nil, 0);
  if hOpen = nil then
    Exit;
  try
    t := 1200;
    InternetSetOptionW(hOpen, INTERNET_OPTION_CONNECT_TIMEOUT, @t, SizeOf(t));
    InternetSetOptionW(hOpen, INTERNET_OPTION_RECEIVE_TIMEOUT, @t, SizeOf(t));
    hUrl := InternetOpenUrlW(hOpen,
      PWideChar(UToWide('http://127.0.0.1:' + IntToStr(port) + '/__ping')),
      nil, 0, INTERNET_FLAG_NO_UI or INTERNET_FLAG_NO_CACHE_WRITE or INTERNET_FLAG_RELOAD, 0);
    if hUrl = nil then
      Exit;
    try
      len := SizeOf(code);
      idx := 0;
      if HttpQueryInfoW(hUrl, HTTP_QUERY_STATUS_CODE or HTTP_QUERY_FLAG_NUMBER,
        @code, len, idx) then
        Result := Integer(code[0]) = 200;
    finally
      InternetCloseHandle(hUrl);
    end;
  finally
    InternetCloseHandle(hOpen);
  end;
end;

{ 把 exe 里内嵌的 WXBRIDGE（RCDATA）释放成一个真实文件。
  目的是让 XP 用户只拷一个 wzx.exe 也能用：桥虽然只有 3.5 MB，但对
  「把 exe 拖到桌面/别的盘就开跑」这种用法，少一个文件就少一个出错机会。 }
function ExtractBridgeRes(const dest: string): Boolean;
var
  hMod: THandle;
  hRes, hGlob: THandle;
  p: Pointer;
  sz: DWORD;
  fs: TFileStream;
begin
  Result := False;
  hMod := GetModuleHandleW(nil);
  { 类型必须用整数 10 而不是字符串 'RCDATA'：fpcres 把类型写成 ID 10，
    用名字查会返回 ERROR_RESOURCE_TYPE_NOT_FOUND(1813)。 }
  hRes := FindResourceW(hMod, PWideChar(WideString('WXBRIDGE')),
    PWideChar(PtrUInt(10)));
  if hRes = 0 then
    Exit;
  sz := SizeofResource(hMod, hRes);
  if sz = 0 then
    Exit;
  hGlob := LoadResource(hMod, hRes);
  if hGlob = 0 then
    Exit;
  p := LockResource(hGlob);
  if p = nil then
    Exit;
  try
    fs := TFileStream.Create(dest, fmCreate);
    try
      fs.WriteBuffer(p^, Longint(sz));
      Result := fs.Size = sz;
    finally
      fs.Free;
    end;
  except
    Result := False;
  end;
end;

{ 内嵌桥的落地位置。优先 %LOCALAPPDATA%\WZX，用户目录不可写就退回 exe 目录。
  改名 WZXP 后目录名仍用 WZX：那只是缓存的一份 wxtlsbridge.exe，换个目录
  等于把已经释放好的那份再释放一遍，纯属浪费，也不影响任何功能。 }
function BridgeCachePath: string;
var
  base: string;
begin
  base := SysUtils.GetEnvironmentVariable('LOCALAPPDATA');
  if base = '' then
    base := SysUtils.GetEnvironmentVariable('APPDATA');
  if base = '' then
    base := ExtractFileDir(ParamStr(0));
  Result := PathJoin(PathJoin(base, 'WZX'), 'wxtlsbridge.exe');
end;

{ 桥的位置：先看 exe 同目录，再看 bridge\ 子目录（源码树/发行包的布局就是
  bridge\wxtlsbridge.exe），最后看 ..\bridge\。XP 上这一步行差踏错，后面就只剩
  直连，而直连在 XP 上必然 12157 —— 所以三个位置都要试。
  都没有就把 exe 内嵌的那份释放出来。 }
function BridgeExePath: string;
var
  base, cache: string;
  ca, ea: Integer;
begin
  base := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)));
  Result := base + 'wxtlsbridge.exe';
  if FileExists(Result) then
    Exit;
  Result := base + 'bridge\wxtlsbridge.exe';
  if FileExists(Result) then
    Exit;
  Result := ExpandFileName(base + '..\bridge\wxtlsbridge.exe');
  if FileExists(Result) then
    Exit;

  cache := BridgeCachePath;
  ca := FileAge(cache);
  ea := FileAge(ParamStr(0));
  { 缓存比 exe 新就直接用；exe 换过（桥也可能跟着换）就重新释放 }
  if (ca <> -1) and ((ea = -1) or (ca >= ea)) then
  begin
    Result := cache;
    Exit;
  end;
  EnsureDir(ExtractFileDir(cache));
  if ExtractBridgeRes(cache) then
  begin
    Result := cache;
    Exit;
  end;
  { 资源也没有：返回首选位置，只为让报错信息里显示一个像样的路径 }
  Result := base + 'wxtlsbridge.exe';
end;

function TlsBridgeEnsure: Boolean;
var
  exe: string;
  si: TStartupInfoW;
  pi: TProcessInformation;
  wcmd: WideString;
  i: Integer;
  alive: Boolean;
begin
  if GBridgeOk then
  begin
    TlsBridgeError := '';
    Exit(True);
  end;

  { 别的实例可能已经在跑：那它的桥绑在**那个实例**的进程上，那个实例关掉后桥会走；
    到时的第一个请求会因「连不上 127.0.0.1」失败，由 HttpRequest 里的重试重启一个。 }
  if BridgeAlive(TlsBridgePort) then
  begin
    GBridgeOk := True;
    TlsBridgeError := '';
    Exit(True);
  end;
  if GBridgeTried then
    Exit(False);
  GBridgeTried := True;

  exe := BridgeExePath;
  if not FileExists(exe) then
  begin
    TlsBridgeError := Tr('找不到 ', 'Not found: ') + exe + Tr('，已退回直连 HTTPS', ', falling back to direct HTTPS');
    Exit(False);
  end;

  FillChar(si, SizeOf(si), 0);
  si.cb := SizeOf(si);
  si.dwFlags := STARTF_USESHOWWINDOW;
  si.wShowWindow := SW_HIDE;
  { 必须走 W 版：桥的路径可能带中文（程序放在中文目录里），A 版会按系统 ANSI
    编码解释 UTF-8 字节，CreateProcess 直接失败 → 桥起不来 → HTTPS 全挂。 }
  wcmd := '"' + UToWide(exe) + '" -listen 127.0.0.1:' + IntToStr(TlsBridgePort) +
    ' -parent ' + IntToStr(GetCurrentProcessId);
  UniqueString(wcmd);
  if not CreateProcessW(nil, PWideChar(wcmd), nil, nil, False, CREATE_NO_WINDOW, nil, nil, @si, @pi) then
  begin
    TlsBridgeError := Format(Tr('无法启动桥（错误 %d），已退回直连 HTTPS', 'Cannot start bridge (error %d), falling back to direct HTTPS'), [GetLastError]);
    Exit(False);
  end;
  CloseHandle(pi.hThread);
  { 不托管它的生命周期：桥自己挂在父进程句柄上（-parent），本进程一结束
    （正常关闭 / 崩溃 / 被任务管理器结束）就跟着退出，不会留孤儿进程。
    手动启动的桥没有 -parent，靠空闲 15 分钟自退。 }
  CloseHandle(pi.hProcess);

  for i := 1 to 60 do
  begin
    Sleep(100);
    alive := BridgeAlive(TlsBridgePort);
    if alive then
    begin
      GBridgeOk := True;
      TlsBridgeError := '';
      Exit(True);
    end;
  end;
  TlsBridgeError := Tr('桥启动后 6 秒内没有响应，已退回直连 HTTPS', 'Bridge did not respond within 6 s, falling back to direct HTTPS');
  Result := False;
end;

function DoRequestRaw(const Method, URL, ExtraHeaders: string;
  const Body: RawByteString; Sink: TStreamSink; ForceBridge: Boolean;
  out bridged: Boolean; TimeoutMs: Integer = 0): THttpOutcome;
var
  u: TUrlParts;
  reqUrl, hdr, upUrl: string;
  hOpen, hConn, hReq: HINTERNET;
  flags: DWORD;
  wPath, wMethod, wHeaders: WideString;
  hdrText: string;
  statusBuf: array[0..15] of DWORD;
  statusLen, idx: DWORD;
  got: Integer;
  buf: array[0..16383] of Byte;
  rd: DWORD;
  keepGoing: Boolean;
  acc: RawByteString;
  okSend: BOOL;
  errCode: DWORD;
  secFlags: DWORD;
  verb: string;
begin
  Result.OK := False;
  Result.Status := 0;
  Result.Body := '';
  Result.Error := '';
  Result.Relaxed := False;
  Result.ServerCert := '';
  Result.Bridged := False;
  Result.ConnFailed := False;
  bridged := False;

  reqUrl := URL;
  hdr := ExtraHeaders;
  upUrl := '';

  { HTTPS 且本轮该走桥（默认只有 XP/2003）：改成连本机回环，真正的目标放进
    X-Wx-Upstream 头，由 wxtlsbridge.exe 用 Go 的 TLS 栈去握手。
    XP 的 schannel 在握手阶段就可能直接失败（12157），这条路能彻底绕开它，
    而且证书校验仍然完整（桥内置根证书，不跳过验证）。
    Vista 及以上不走这里，保持「系统证书库 + 系统代理」的原有行为。 }
  if (ForceBridge or TlsBridgeWanted) and SameText(Copy(reqUrl, 1, 8), 'https://') and
     TlsBridgeEnsure then
  begin
    upUrl := UrlOriginOf(reqUrl);   { 只给 origin，路径留在请求行里，避免拼重复 }
    reqUrl := 'http://127.0.0.1:' + IntToStr(TlsBridgePort) + UrlPathOf(reqUrl);
    if (hdr <> '') and (Copy(hdr, Length(hdr) - 1, 2) <> #13#10) then
      hdr := hdr + #13#10;
    hdr := hdr + 'X-Wx-Upstream: ' + upUrl;
    bridged := True;
    Result.Bridged := True;
  end;

  u := ParseUrl(reqUrl);
  if u.Host = '' then
  begin
    Result.Error := Tr('地址无效：', 'Invalid URL: ') + URL;
    Exit;
  end;

  { 走桥时必须直连，不能被系统代理再劫一层 }
  if bridged then
    hOpen := InternetOpenW(PWideChar(UToWide(AGENT)), INTERNET_OPEN_TYPE_DIRECT, nil, nil, 0)
  else
    hOpen := InternetOpenW(PWideChar(UToWide(AGENT)), INTERNET_OPEN_TYPE_PRECONFIG, nil, nil, 0);
  if hOpen = nil then
  begin
    Result.Error := Tr('无法初始化网络会话', 'Cannot initialise the network session');
    Exit;
  end;
  try
    { 默认沿用原来的宽松值（大文件 / 慢网也跑得完）；调用方给了 TimeoutMs
      就整体收紧：连接按它、收包给两倍、发送给一倍。 }
    if TimeoutMs <= 0 then
    begin
      idx := 30000;
      InternetSetOptionW(hOpen, INTERNET_OPTION_CONNECT_TIMEOUT, @idx, SizeOf(idx));
      idx := 180000;
      InternetSetOptionW(hOpen, INTERNET_OPTION_RECEIVE_TIMEOUT, @idx, SizeOf(idx));
      idx := 60000;
      InternetSetOptionW(hOpen, INTERNET_OPTION_SEND_TIMEOUT, @idx, SizeOf(idx));
    end
    else
    begin
      idx := TimeoutMs;
      InternetSetOptionW(hOpen, INTERNET_OPTION_CONNECT_TIMEOUT, @idx, SizeOf(idx));
      idx := TimeoutMs * 2;
      InternetSetOptionW(hOpen, INTERNET_OPTION_RECEIVE_TIMEOUT, @idx, SizeOf(idx));
      idx := TimeoutMs;
      InternetSetOptionW(hOpen, INTERNET_OPTION_SEND_TIMEOUT, @idx, SizeOf(idx));
    end;

    hConn := InternetConnectW(hOpen, PWideChar(UToWide(u.Host)), u.Port, nil, nil,
      INTERNET_SERVICE_HTTP, 0, 0);
    if hConn = nil then
    begin
      errCode := GetLastError;
      Result.ConnFailed := True;
      Result.Error := Format(Tr('无法连接 %s:%d（错误 %d：%s）', 'Cannot connect to %s:%d (error %d: %s)'),
        [u.Host, u.Port, errCode, WinInetHint(errCode)]);
      Exit;
    end;
    try
      flags := INTERNET_FLAG_KEEP_CONNECTION or INTERNET_FLAG_NO_CACHE_WRITE or
        INTERNET_FLAG_PRAGMA_NOCACHE or INTERNET_FLAG_NO_UI;
      if u.Secure then
        flags := flags or INTERNET_FLAG_SECURE;

      verb := Method;
      if verb = '' then
        verb := 'GET';
      wPath := UToWide(u.Path);
      wMethod := UToWide(verb);
      hReq := HttpOpenRequestW(hConn, PWideChar(wMethod), PWideChar(wPath), nil, nil,
        nil, flags, 0);
      if hReq = nil then
      begin
        Result.ConnFailed := True;
        Result.Error := Format(Tr('无法创建请求（错误 %d）', 'Cannot create request (error %d)'), [GetLastError]);
        Exit;
      end;
      try
        hdrText := hdr;
        if hdrText <> '' then
          hdrText := hdrText + #13#10;
        hdrText := hdrText + 'Connection: keep-alive'#13#10;
        wHeaders := UToWide(hdrText);
        okSend := HttpSendRequestW(hReq,
          PWideChar(wHeaders), DWORD(Length(wHeaders)),
          Pointer(Body), DWORD(Length(Body)));
        if not okSend then
        begin
          errCode := GetLastError;
          { 证书类错误：放宽校验再发一次。
            WinInet 没有「换信任库」的接口，只能这样；但只在证书错误时放宽，
            DNS/超时/断网之类照旧直接报错，不做无意义重试。 }
          if u.Secure and (HttpsRelaxedFallback or
            ((errCode = 12037) and GAllowExpiredCert)) and
            IsCertErrorCode(errCode) then
          begin
            secFlags := SECURITY_FLAG_IGNORE_UNKNOWN_CA or
              SECURITY_FLAG_IGNORE_CERT_CN_INVALID or
              SECURITY_FLAG_IGNORE_CERT_DATE_INVALID or
              SECURITY_FLAG_IGNORE_WRONG_USAGE or
              SECURITY_FLAG_IGNORE_REVOCATION;
            InternetSetOptionW(hReq, INTERNET_OPTION_SECURITY_FLAGS,
              @secFlags, SizeOf(secFlags));
            okSend := HttpSendRequestW(hReq,
              PWideChar(wHeaders), DWORD(Length(wHeaders)),
              Pointer(Body), DWORD(Length(Body)));
            if okSend then
            begin
              Result.Relaxed := True;
              Result.ServerCert := QueryPeerCert(hReq);
            end
            else
              errCode := GetLastError;
          end;
          if not okSend then
          begin
            { 还没拿到 HTTP 响应（含 TLS 握手失败/证书被拒）：换桥重试不会造成重复提交 }
            Result.ConnFailed := True;
            Result.Error := Format(Tr('请求失败（错误 %d：%s）', 'Request failed (error %d: %s)'),
              [errCode, WinInetHint(errCode)]);
            Exit;
          end;
        end;

        statusLen := SizeOf(statusBuf);
        idx := 0;
        Result.Status := 0;
        if HttpQueryInfoW(hReq, HTTP_QUERY_STATUS_CODE or HTTP_QUERY_FLAG_NUMBER,
          @statusBuf, statusLen, idx) then
          Result.Status := Integer(statusBuf[0]);

        acc := '';
        keepGoing := True;
        repeat
          rd := 0;
          if not InternetReadFile(hReq, @buf[0], SizeOf(buf), rd) then
          begin
            errCode := GetLastError;
            // 连接中断：已经收到内容时当作正常结束，交给上层判断
            if acc = '' then
              Result.Error := Format(Tr('读取响应失败（错误 %d：%s）', 'Failed to read response (error %d: %s)'),
                [errCode, WinInetHint(errCode)]);
            Break;
          end;
          if rd = 0 then
            Break;
          got := rd;
          if Sink <> nil then
          begin
            SetLength(acc, got);
            Move(buf[0], acc[1], got);
            Sink(acc, keepGoing);
            if not keepGoing then
              Break;
          end
          else
          begin
            SetLength(acc, Length(acc) + got);
            Move(buf[0], acc[Length(acc) - got + 1], got);
          end;
        until False;

        Result.Body := acc;
        Result.OK := (Result.Status = 200) and (Result.Error = '');
      finally
        InternetCloseHandle(hReq);
      end;
    finally
      InternetCloseHandle(hConn);
    end;
  finally
    InternetCloseHandle(hOpen);
  end;
end;

function DoRequestAuto(const Method, URL, ExtraHeaders: string;
  const Body: RawByteString; Sink: TStreamSink; TimeoutMs: Integer): THttpOutcome;
var
  bridged: Boolean;
  directErr: string;
  r2: THttpOutcome;
  b2: Boolean;
  wasSecure: Boolean;
begin
  wasSecure := SameText(Copy(URL, 1, 8), 'https://');
  Result := DoRequestRaw(Method, URL, ExtraHeaders, Body, Sink, False,
    bridged, TimeoutMs);
  { 桥空闲自退或被关掉时表现为「连不上 127.0.0.1」：重启一次再试。
    此时请求还没发出去，重试不会产生重复内容。 }
  if bridged and (Pos('12029', Result.Error) > 0) then
  begin
    GBridgeOk := False;
    GBridgeTried := False;
    if TlsBridgeEnsure then
      Result := DoRequestRaw(Method, URL, ExtraHeaders, Body, Sink, False,
        bridged, TimeoutMs);
  end;

  { 直连在连接/握手/发包阶段没连上，且系统是 Win8.1 及以下（NT 6.x）：
    改用本机 TLS 桥（Go 的 TLS 栈 + 内置根证书）再试一次。
    仅限还没拿到 HTTP 响应的失败（ConnFailed），避免重发已送达的 POST。 }
  if bridged or Result.OK or (not Result.ConnFailed) then
    Exit;
  if not TlsBridgeFallbackWanted then
    Exit;
  if not wasSecure then
    Exit;                       { 明文 HTTP 直连失败与 TLS 无关，桥也不代理 http }
  if not TlsBridgeEnsure then
  begin
    if TlsBridgeError <> '' then
      Result.Error := Result.Error + Tr('；本机 TLS 桥不可用：', '; local TLS bridge unavailable: ') + TlsBridgeError;
    Exit;
  end;
  directErr := Result.Error;
  r2 := DoRequestRaw(Method, URL, ExtraHeaders, Body, Sink, True, b2, TimeoutMs);
  if b2 and (Pos('12029', r2.Error) > 0) then
  begin
    GBridgeOk := False;
    GBridgeTried := False;
    if TlsBridgeEnsure then
      r2 := DoRequestRaw(Method, URL, ExtraHeaders, Body, Sink, True, b2, TimeoutMs);
  end;
  if r2.OK or (r2.Status <> 0) then
    Result := r2
  else
  begin
    Result := r2;
    if (directErr <> '') and (directErr <> r2.Error) then
      Result.Error := r2.Error + Tr('（直连也失败：', '(direct also failed: ') + directErr + '）';
  end;
end;

function HttpRequest(const Method, URL, ExtraHeaders: string;
  const Body: RawByteString; Sink: TStreamSink): THttpOutcome;
begin
  Result := DoRequestAuto(Method, URL, ExtraHeaders, Body, Sink, 0);
end;

function HttpPostJSON(const URL, ExtraHeaders, Body: string): THttpOutcome;
begin
  Result := HttpRequest('POST', URL, ExtraHeaders, RawByteString(Body), nil);
end;

function HttpGetText(const URL: string): THttpOutcome;
begin
  Result := HttpRequest('GET', URL, '', '', nil);
end;

function HttpGetTextT(const URL: string; TimeoutMs: Integer): THttpOutcome;
begin
  Result := DoRequestAuto('GET', URL, '', '', nil, TimeoutMs);
end;

initialization
  { 放宽证书校验默认关闭（False），由主程序按配置 tls_relaxed / --tls-relaxed 开启。 }
  HttpsRelaxedFallback := False;

end.
