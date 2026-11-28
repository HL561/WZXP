unit wxsysenv;
{ 启动时实测本机环境。
  为什么要实测：同一份 exe 可能跑在 XP / 7 / 10 / 11 上，
  有没有 cscript / PowerShell / bash / python 决定了注册哪些工具、
  也决定了注入模型的那段 [SYSTEM ENVIRONMENT] 写什么。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, Windows, wxutil, wxi18n;

type
  TShellCaps = record
    Cmd: Boolean;
    CScript: Boolean;
    CScriptPath: string;
    PowerShell: Boolean;
    PowerShellPath: string;
    PowerShellVersion: string;
    Bash: Boolean;
    BashPath: string;
    Python: Boolean;
    PythonPath: string;
    PythonVersion: string;
    Node: Boolean;
    NodePath: string;
    NodeVersion: string;
  end;

  { 一个「Python / Node.js 装没装」的结论，给界面用 }
  TDepInfo = record
    Key: string;        // python / node
    Title: string;      // Python / Node.js
    Found: Boolean;
    Exe: string;
    Version: string;
    Source: string;     // PATH / 注册表 / 默认安装目录 / py 启动器
    Note: string;
  end;

  TSystemEnv = record
    OSName: string;       // Windows 10 专业版
    Version: string;      // 10.0.19045
    Build: Integer;
    Arch: string;         // x86 / x64
    Is64: Boolean;
    Legacy: Boolean;      // XP / 2003 之类
    Host: string;
    User: string;
    IsAdmin: Boolean;     // 当前进程是否具备管理员权限（XP=在管理员组；Vista+=已提升）
    Caps: TShellCaps;
    Drives: TStrArr;
  end;

{ 当前进程是否以管理员权限运行。
  XP 没有 UAC，在 Administrators 组里就是管理员；Vista+ 未提升时 token 里
  的 Admin SID 是 deny-only，CheckTokenMembership 返回 False，正好表示
  「当前只有标准用户权限」。取不到（老系统缺 API）时按非管理员处理。 }
function IsUserAdmin: Boolean;
function DetectSystemEnv: TSystemEnv;
function EnvDescribe(const e: TSystemEnv): string;
function EnvShellLine(const e: TSystemEnv): string;
function EnvPromptBlock(const e: TSystemEnv; const ToolNames: TStrArr;
  ReadOnly: Boolean; const WorkDir: string): string;
function EnvShort(const e: TSystemEnv): string;
function EnvStrategy(const e: TSystemEnv): string;

{ ---- 依赖检测：Python / Node.js ---- }
function DetectDep(const key: string): TDepInfo;
function DepTitle(const key: string): string;
function DepDownloadURL(const key: string): string;
{ winget 在不在（Win10 1809+ 的 App Installer 自带） }
function WingetAvailable: Boolean;
{ 用 winget 装的命令行；返回空串表示不认识这个 key }
function DepInstallCommand(const key: string): string;

{ 下面三个是各条查找路径的单独入口，DetectDep 内部也调它们。
  导出是为了排错：「设置页说没装」时可以直接看是哪一路没找着。 }
function PythonFromRegistry: string;
function NodeFromRegistry: string;
{ 程序目录 / 当前工作目录里的解释器（绿色便携版） }
function FindInAppDirs(const exeName: string): string;

implementation

type
  TOsVerInfoExW = record
    dwOSVersionInfoSize: DWORD;
    dwMajorVersion: DWORD;
    dwMinorVersion: DWORD;
    dwBuildNumber: DWORD;
    dwPlatformId: DWORD;
    szCSDVersion: array[0..127] of WideChar;
    wServicePackMajor: WORD;
    wServicePackMinor: WORD;
    wSuiteMask: WORD;
    wProductType: BYTE;
    wReserved: BYTE;
  end;

const
  { WOW64 注册表视图。32 位进程在 64 位系统上默认只看得到 Wow6432Node 那半边，
    真正的 64 位安装（Node.js、多数 Python）在另一侧。这两个标志在 32 位
    Windows 上会被系统忽略，所以无脑带上不会出问题。 }
  KEY_WOW64_64VIEW = $0100;
  KEY_WOW64_32VIEW = $0200;

  PROC_ARCH_AMD64 = 9;
  PROC_ARCH_ARM = 5;

function GetVersionExXW(var v: TOsVerInfoExW): BOOL; stdcall;
  external 'kernel32' name 'GetVersionExW';
{ RtlGetVersion 不受 exe manifest 影响，返回真实内核版本。
  GetVersionEx 会按 manifest 伪装：exe 没声明支持 Win8.1/10 时只报 6.2，
  会把 Win10/11 显示成 Win8。ntdll 从 Win2000 起就有它，XP 上也能用。 }
function RtlGetVersionX(var v: TOsVerInfoExW): LongInt; stdcall;
  external 'ntdll' name 'RtlGetVersion';
procedure GetNativeSystemInfoX(var si: TSystemInfo); stdcall;
  external 'kernel32' name 'GetNativeSystemInfo';

{ ---- 管理员权限检测 ----
  CheckTokenMembership 从 Win2000 就有，XP 可用；Vista+ 也能正确区分「已提升」。
  不用 GetTokenInformation(TokenElevation)：那个枚举值是 Vista 才加的，XP 上
  编译不过。传 0 让系统检查当前线程/进程的 effective token。 }
type
  TSidIdAuth = array[0..5] of Byte;
function AllocateAndInitializeSidX(const auth: TSidIdAuth; count: Byte;
  s0, s1, s2, s3, s4, s5, s6, s7: DWORD; out sid: Pointer): BOOL; stdcall;
  external 'advapi32' name 'AllocateAndInitializeSid';
function CheckTokenMembershipX(hToken: THandle; sid: Pointer;
  var IsMember: BOOL): BOOL; stdcall;
  external 'advapi32' name 'CheckTokenMembership';
function FreeSidX(sid: Pointer): Pointer; stdcall;
  external 'advapi32' name 'FreeSid';

const
  SECURITY_NT_AUTHORITY        = 5;
  SECURITY_BUILTIN_DOMAIN_RID  = $00000020;
  DOMAIN_ALIAS_RID_ADMINS      = $00000220;

function IsUserAdmin: Boolean;
var
  auth: TSidIdAuth;
  sid: Pointer;
  member: BOOL;
  i: Integer;
begin
  Result := False;
  for i := 0 to High(auth) do
    auth[i] := 0;
  { SID_IDENTIFIER_AUTHORITY 是 6 字节大端数组，NT Authority 写作 {0,0,0,0,0,5} }
  auth[5] := SECURITY_NT_AUTHORITY;
  sid := nil;
  if not AllocateAndInitializeSidX(auth, 2,
       SECURITY_BUILTIN_DOMAIN_RID, DOMAIN_ALIAS_RID_ADMINS,
       0, 0, 0, 0, 0, 0, sid) then
    Exit;
  try
    if CheckTokenMembershipX(0, sid, member) then
      Result := member;
  finally
    FreeSidX(sid);
  end;
end;

function FirstExisting(const paths: array of string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(paths) do
    if FileExistsU(paths[i]) then
      Exit(paths[i]);
end;

{ WindowsApps 下那些 python.exe / node.exe 是「商店占位」，双击会弹应用商店，
  根本不是真解释器 —— 检测时必须排除，否则会误报「已安装」 }
function IsStoreStub(const p: string): Boolean;
begin
  Result := Pos('windowsapps', LowerU(p)) > 0;
end;

{ 在一条 PATH 串里逐个目录找。skipStub=True 时跳过商店占位，
  并且**继续往后找**（早期版本拿到第一个命中就下结论，PATH 里
  WindowsApps 排在真 Python 前面时就会误判成「没装」）。 }
function FindInPathDirs(const exeName, pathStr: string; skipStub: Boolean): string;
var
  dirs: TStrArr;
  i: Integer;
  cand: string;
begin
  Result := '';
  if pathStr = '' then
    Exit;
  dirs := SplitStr(pathStr, ';');
  for i := 0 to High(dirs) do
  begin
    if TrimU(dirs[i]) = '' then
      Continue;
    cand := PathJoin(TrimU(dirs[i]), exeName);
    if not FileExistsU(cand) then
      Continue;
    if skipStub and IsStoreStub(cand) then
      Continue;
    Exit(cand);
  end;
end;

function FindOnPath(const exeName: string): string;
begin
  Result := FindInPathDirs(exeName, SysUtils.GetEnvironmentVariable('PATH'), False);
end;

function RegQueryString(const subkey, name: string): string;
var
  hk: HKEY;
  buf: array[0..1023] of WideChar;
  cb: DWORD;
  typ: DWORD;
  wsub: WideString;
begin
  Result := '';
  hk := 0;
  wsub := UToWide(subkey);
  if RegOpenKeyExW(HKEY_LOCAL_MACHINE, PWideChar(wsub), 0, KEY_READ, @hk) <> ERROR_SUCCESS then
    Exit;
  try
    cb := SizeOf(buf);
    typ := 0;
    if RegQueryValueExW(hk, PWideChar(UToWide(name)), nil, @typ, @buf[0], @cb) = ERROR_SUCCESS then
      if (typ = REG_SZ) or (typ = REG_EXPAND_SZ) then
        Result := WideToU(@buf[0]);
  finally
    RegCloseKey(hk);
  end;
end;

function RegQueryDWORD(const subkey, name: string; def: DWORD): DWORD;
var
  hk: HKEY;
  dw, cb, typ: DWORD;
begin
  Result := def;
  hk := 0;
  if RegOpenKeyExW(HKEY_LOCAL_MACHINE, PWideChar(UToWide(subkey)), 0, KEY_READ, @hk) <> ERROR_SUCCESS then
    Exit;
  try
    cb := SizeOf(dw);
    typ := 0;
    if RegQueryValueExW(hk, PWideChar(UToWide(name)), nil, @typ, @dw, @cb) = ERROR_SUCCESS then
      if typ = REG_DWORD then
        Result := dw;
  finally
    RegCloseKey(hk);
  end;
end;

function ClassifyWindows(const ver, product: string; build: Integer): string;
var
  major, minor: Integer;
  parts: TStrArr;
begin
  parts := SplitStr(ver, '.');
  major := StrToIntDef(parts[0], 0);
  minor := 0;
  if Length(parts) > 1 then
    minor := StrToIntDef(parts[1], 0);
  if (major = 5) and (minor = 1) then
    Exit('Windows XP')
  else if (major = 5) and (minor = 2) then
    Exit('Windows Server 2003 / XP x64')
  else if (major = 6) and (minor = 0) then
    Exit('Windows Vista / Server 2008')
  else if (major = 6) and (minor = 1) then
    Exit('Windows 7 / Server 2008 R2')
  else if (major = 6) and (minor = 2) then
    Exit('Windows 8 / Server 2012')
  else if (major = 6) and (minor = 3) then
    Exit('Windows 8.1 / Server 2012 R2')
  else if major >= 10 then
  begin
    if build >= 22000 then
      Exit('Windows 11')
    else
      Exit('Windows 10 / Server 2016+');
  end;
  Result := 'Windows ' + ver;
  if product <> '' then
    Result := Result + '（' + product + '）';
end;

{ ---------------- 找可执行文件 ---------------- }

function GetEnvU(const n: string): string;
begin
  Result := SysUtils.GetEnvironmentVariable(n);
end;

function RegQueryStrView(root: HKEY; const subkey, name: string; view: DWORD): string;
var
  hk: HKEY;
  wname: WideString;
  pname: PWideChar;
  buf: array[0..511] of WideChar;
  dyn: PWideChar;
  cb, typ, r: DWORD;
begin
  Result := '';
  hk := 0;
  if RegOpenKeyExW(root, PWideChar(UToWide(subkey)), 0, KEY_READ or view, @hk) <> ERROR_SUCCESS then
    Exit;
  try
    wname := UToWide(name);
    if name = '' then
      pname := nil          { 默认值 }
    else
      pname := PWideChar(wname);

    { 先问一次有多长再分配。

      这里是踩过的坑：HKLM 的 PATH 有好几千字符，用固定 1KB 栈缓冲读会拿到
      ERROR_MORE_DATA(234)，值整个丢掉 —— 表现就是「注册表里明明有 Node 的
      路径，程序却说没有」。先用 nil 取长度，再按需分配最稳。 }
    cb := 0;
    typ := 0;
    if RegQueryValueExW(hk, pname, nil, @typ, nil, @cb) <> ERROR_SUCCESS then
      Exit;
    if (typ <> REG_SZ) and (typ <> REG_EXPAND_SZ) then
      Exit;
    if cb <= SizeOf(WideChar) then
      Exit;                 { 空串 }
    if cb <= SizeOf(buf) then
    begin
      r := RegQueryValueExW(hk, pname, nil, @typ, @buf[0], @cb);
      if r = ERROR_SUCCESS then
        Result := WideToU(@buf[0]);
      Exit;
    end;
    GetMem(dyn, cb + SizeOf(WideChar) * 2);
    try
      FillChar(dyn^, cb + SizeOf(WideChar) * 2, 0);
      r := RegQueryValueExW(hk, pname, nil, @typ, PByte(dyn), @cb);
      if r = ERROR_SUCCESS then
        Result := WideToU(dyn);
    finally
      FreeMem(dyn);
    end;
  finally
    RegCloseKey(hk);
  end;
end;

function RegQueryStringRoot(root: HKEY; const subkey, name: string): string;
begin
  Result := RegQueryStrView(root, subkey, name, 0);
end;

{ 同一个键把几种视图都试一遍。

  为什么必须这么做：本程序是 32 位（i386），跑在 64 位系统上时，
  HKLM\SOFTWARE 会被 WOW64 静默重定向到 HKLM\SOFTWARE\WOW6432Node。
  Node.js 安装包只往 64 位视图的 HKLM\SOFTWARE\Node.js 写 InstallPath，
  于是 32 位进程「照直查」什么也看不到 —— 这正是「PATH 里没有 Node
  就永远报没装」的根因。KEY_WOW64_64KEY 能让 32 位进程直接读 64 位视图，
  反过来 32 位的安装（x86 版 Python/Node）要落回默认视图才有。 }
function RegQueryAnyView(root: HKEY; const subkey, name: string): string;
begin
  Result := RegQueryStrView(root, subkey, name, KEY_WOW64_64VIEW);
  if Result = '' then
    Result := RegQueryStrView(root, subkey, name, KEY_WOW64_32VIEW);
  if Result = '' then
    Result := RegQueryStrView(root, subkey, name, 0);
end;

function RegSubKeysView(root: HKEY; const sub: string; view: DWORD): TStrArr;
var
  hk: HKEY;
  buf: array[0..255] of WideChar;
  cb, idx: DWORD;
begin
  SetLength(Result, 0);
  hk := 0;
  if RegOpenKeyExW(root, PWideChar(UToWide(sub)), 0, KEY_READ or view, @hk) <> ERROR_SUCCESS then
    Exit;
  try
    idx := 0;
    while idx < 64 do
    begin
      { 两个坑都在这一行上：
        · lpcchName 要的是「字符数」，不是 SizeOf（W 版 API 下差一倍）
        · lpReserved 必须传 nil，传个 @dummy 会得到 ERROR_INVALID_PARAMETER(87)
        早期版本两处都错，导致枚举一次都成功不了 —— 注册表里明明有 Python，
        代码却永远报「没装」。}
      cb := Length(buf);
      if RegEnumKeyExW(hk, idx, @buf[0], @cb, nil, nil, nil, nil) <> ERROR_SUCCESS then
        Break;
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := WideToU(@buf[0]);
      Inc(idx);
    end;
  finally
    RegCloseKey(hk);
  end;
end;

function RegSubKeys(root: HKEY; const sub: string): TStrArr;
begin
  Result := RegSubKeysView(root, sub, 0);
end;

{ 两个视图的子键都收上来（合并去重）}
function RegSubKeysBoth(root: HKEY; const sub: string): TStrArr;
var
  a, b: TStrArr;
  i, j: Integer;
  dup: Boolean;
begin
  a := RegSubKeysView(root, sub, KEY_WOW64_64VIEW);
  b := RegSubKeysView(root, sub, KEY_WOW64_32VIEW);
  Result := a;
  for i := 0 to High(b) do
  begin
    dup := False;
    for j := 0 to High(Result) do
      if SameText(Result[j], b[i]) then
      begin
        dup := True;
        Break;
      end;
    if not dup then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := b[i];
    end;
  end;
  { 有些系统只给默认视图（32 位 Windows / 关掉重定向时）}
  if Length(Result) = 0 then
    Result := RegSubKeysView(root, sub, 0);
end;

function ExpandEnvW(const s: string): string;
var
  buf: array[0..8191] of WideChar;
  n: DWORD;
begin
  Result := s;
  if s = '' then
    Exit;
  n := ExpandEnvironmentStringsW(PWideChar(UToWide(s)), @buf[0],
    SizeOf(buf) div SizeOf(WideChar));
  if (n > 0) and (n <= SizeOf(buf) div SizeOf(WideChar)) then
    Result := WideToU(@buf[0]);
end;

{ 注册表里那份「最新」的 PATH。

  进程的 PATH 是启动那一刻从父进程继承的快照。用户装完 Python / Node.js，
  安装包会写注册表并广播 WM_SETTINGCHANGE，但已经跑着的程序、甚至没重启
  过的资源管理器，手里的还是旧值 —— 这时只查 GetEnvironmentVariable('PATH')
  就会说「没装」。注册表这份才是权威值，展开 %VAR% 后当第二条 PATH 用。 }
function RegistryPath: string;
begin
  { 用 RegQueryAnyView 而不是直接指 64 位视图：32 位 Windows（XP / 2003）
    上 KEY_WOW64_64KEY 未必被接受，得能回退到默认视图 }
  Result := RegQueryAnyView(HKEY_LOCAL_MACHINE,
    'SYSTEM\CurrentControlSet\Control\Session Manager\Environment', 'Path');
  Result := Result + ';' + RegQueryAnyView(HKEY_CURRENT_USER, 'Environment', 'Path');
  Result := ExpandEnvW(Result);
end;

function FindOnPathClean(const names: array of string; out fromRegPath: Boolean): string;
var
  i: Integer;
  c: string;
  procPath, regPath: string;
begin
  Result := '';
  fromRegPath := False;
  procPath := SysUtils.GetEnvironmentVariable('PATH');
  for i := 0 to High(names) do
  begin
    c := FindInPathDirs(names[i], procPath, True);
    if c <> '' then
      Exit(c);
  end;
  { 进程 PATH 里没有 —— 很可能是刚装完还没重启。拿注册表那份再找一遍，
    找到了就把来源标成「注册表 PATH」，界面上能看出区别。 }
  regPath := RegistryPath;
  if regPath <> '' then
    for i := 0 to High(names) do
    begin
      c := FindInPathDirs(names[i], regPath, True);
      if c <> '' then
      begin
        fromRegPath := True;
        Exit(c);
      end;
    end;
end;

{ 在程序目录 / 当前工作目录里找解释器。

  绿色便携版常把 python.exe、node.exe 直接放在 exe 旁边，或者塞进
  python\ 、runtime\ 、bin\ 这类子目录，完全不碰系统 PATH 和注册表。
  这时只查系统级位置必然「找不到」，所以要把运行目录也算一路。

  范围严格控制，不递归整棵树：根目录本身 + 一层子目录，
  并且跳过明显无关的大目录（memory/sessions/node_modules/lib…）。 }
function FindInAppDirs(const exeName: string): string;
const
  HINTS: array[0..10] of string = (
    '', 'python', 'python3', 'node', 'nodejs', 'runtime', 'bin',
    'tools', 'portable', 'env', 'app');
  SKIPDIRS: array[0..9] of string = (
    'memory', 'sessions', 'node_modules', '.git', 'lib', 'tmp',
    'logs', 'backup', 'windows', 'system32');
var
  roots: array[0..2] of string;
  ri, hi, i, cnt: Integer;
  root, cand: string;
  sr: TSearchRec;
  skip: Boolean;
begin
  Result := '';
  roots[0] := ExtractFilePath(ExpandFileName(ParamStr(0)));
  roots[1] := IncludeTrailingPathDelimiter(SysUtils.GetCurrentDir);
  roots[2] := ExtractFilePath(ExcludeTrailingPathDelimiter(roots[0]));
  for ri := 0 to 2 do
  begin
    root := IncludeTrailingPathDelimiter(roots[ri]);
    if (root = '') or (not DirExistsU(root)) then
      Continue;
    { 1) exe 就在根目录 / 在几个约定好的子目录里 }
    for hi := 0 to High(HINTS) do
    begin
      if HINTS[hi] = '' then
        cand := PathJoin(root, exeName)
      else
        cand := PathJoin(PathJoin(root, HINTS[hi]), exeName);
      if FileExistsU(cand) then
        Exit(cand);
    end;
    { 2) 带版本号的子目录（python311 / node-v22 之类），只扫一层 }
    if FindFirst(PathJoin(root, '*'), faDirectory, sr) <> 0 then
      Continue;
    try
      cnt := 0;
      repeat
        if (sr.Name = '.') or (sr.Name = '..') then
          Continue;
        if (sr.Attr and faDirectory) = 0 then
          Continue;
        if sr.Name[1] = '.' then
          Continue;
        skip := False;
        for i := 0 to High(SKIPDIRS) do
          if SameText(sr.Name, SKIPDIRS[i]) then
          begin
            skip := True;
            Break;
          end;
        if skip then
          Continue;
        Inc(cnt);
        if cnt > 64 then
          Break;
        cand := PathJoin(PathJoin(root, sr.Name), exeName);
        if FileExistsU(cand) then
          Exit(cand);
      until FindNext(sr) <> 0;
    finally
      SysUtils.FindClose(sr);
    end;
  end;
end;

{ 一批固定目录里找同名 exe，谁先命中用谁（用于 Conda / 官方安装包等固定布局）}
function FirstExeIn(const dirs: array of string; const exeName: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(dirs) do
  begin
    if dirs[i] = '' then
      Continue;
    Result := PathJoin(dirs[i], exeName);
    if FileExistsU(Result) then
      Exit;
    Result := '';
  end;
end;

{ System32 下也有个 bash.exe，但那是 WSL 的入口：直接 `bash -c "..."` 能用，
  可从别的目录调它、或者不传 -c，行为跟 Git Bash 完全是两套（路径、换行、
  Windows 盘符映射都不一样）。把它当成「已安装 bash」会让模型照抄一条跑不通
  的命令，所以一律跳过，宁可在没有 Git 时说「没装」。 }
function IsWslBash(const p: string): Boolean;
var
  s: string;
begin
  s := LowerU(p);
  Result := (Pos('\system32\', s) > 0) or (Pos('\syswow64\', s) > 0);
end;

function FindBashInPath(const pathStr: string): string;
var
  dirs: TStrArr;
  i: Integer;
  cand: string;
begin
  Result := '';
  if pathStr = '' then
    Exit;
  dirs := SplitStr(pathStr, ';');
  for i := 0 to High(dirs) do
  begin
    if TrimU(dirs[i]) = '' then
      Continue;
    cand := PathJoin(TrimU(dirs[i]), 'bash.exe');
    if not FileExistsU(cand) then
      Continue;
    if IsStoreStub(cand) or IsWslBash(cand) then
      Continue;
    Exit(cand);
  end;
end;

{ Windows 上的 bash 基本都来自 Git for Windows。PATH 里没有（安装时选的是
  「只从 Git Bash 使用」）不代表没装，按它的注册表记录和几个默认安装位置补一遍。
  Git 的 cmd\ 目录里那个 bash.exe 是 shim，也指向真 bash，能用。 }
function BashFromGit: string;
var
  d: string;
begin
  Result := '';
  d := RegQueryAnyView(HKEY_LOCAL_MACHINE, 'SOFTWARE\GitForWindows', 'InstallPath');
  if d = '' then
    d := RegQueryAnyView(HKEY_CURRENT_USER, 'SOFTWARE\GitForWindows', 'InstallPath');
  if d <> '' then
  begin
    Result := FirstExeIn([PathJoin(d, 'bin'), PathJoin(d, 'usr\bin'),
      PathJoin(d, 'cmd')], 'bash.exe');
    if Result <> '' then
      Exit;
  end;
  Result := FirstExeIn([
    PathJoin(PathJoin(GetEnvU('ProgramFiles'), 'Git'), 'bin'),
    PathJoin(PathJoin(GetEnvU('ProgramFiles(x86)'), 'Git'), 'bin'),
    PathJoin(PathJoin(PathJoin(GetEnvU('LOCALAPPDATA'), 'Programs'), 'Git'), 'bin'),
    'C:\Git\bin'
  ], 'bash.exe');
  if (Result <> '') and IsWslBash(Result) then
    Result := '';
end;

{ base 下面找名字以 prefix 开头的子目录（Program Files\Python311 这种带版本号的），
  再取里面的 exe。比「子目录全扫一遍」精准，不会误命中别的软件自带的解释器。 }
function FindPrefixedDirExe(const base, prefix, exeName: string): string;
var
  sr: TSearchRec;
  cand: string;
begin
  Result := '';
  if (base = '') or (not DirExistsU(base)) then
    Exit;
  if FindFirst(PathJoin(base, '*'), faDirectory, sr) <> 0 then
    Exit;
  try
    repeat
      if (sr.Name = '.') or (sr.Name = '..') then
        Continue;
      if (sr.Attr and faDirectory) = 0 then
        Continue;
      if not StartsWith(LowerU(sr.Name), LowerU(prefix)) then
        Continue;
      cand := PathJoin(PathJoin(base, sr.Name), exeName);
      if FileExistsU(cand) then
        Exit(cand);
    until FindNext(sr) <> 0;
  finally
    SysUtils.FindClose(sr);
  end;
end;

{ 在 base 下面把子目录扫一遍，看哪个里面有 exe（Python 的目录带版本号，没法硬编码） }
function FindSubDirExe(const base, exeName: string): string;
var
  sr: TSearchRec;
  cand: string;
begin
  Result := '';
  if not DirExistsU(base) then
    Exit;
  if FindFirst(PathJoin(base, '*'), faDirectory, sr) <> 0 then
    Exit;
  try
    repeat
      if (sr.Name = '.') or (sr.Name = '..') then
        Continue;
      if (sr.Attr and faDirectory) = 0 then
        Continue;
      cand := PathJoin(PathJoin(base, sr.Name), exeName);
      if FileExistsU(cand) then
        Exit(cand);
    until FindNext(sr) <> 0;
  finally
    SysUtils.FindClose(sr);
  end;
end;

{ ---------------- 跑一下拿版本号 ---------------- }

function RunCaptureW(const cmd: WideString; timeoutMs: Cardinal): string;
var
  sa: TSecurityAttributes;
  rd, wr: THandle;
  pi: TProcessInformation;
  si: TStartupInfoW;
  buf: array[0..1023] of AnsiChar;
  n, avail: DWORD;
  sb: RawByteString;
  cmdBuf: WideString;
  started: Boolean;
begin
  Result := '';
  rd := 0;
  wr := 0;
  FillChar(sa, SizeOf(sa), 0);
  sa.nLength := SizeOf(sa);
  sa.bInheritHandle := True;
  if not CreatePipe(rd, wr, @sa, 0) then
    Exit;
  try
    SetHandleInformation(rd, HANDLE_FLAG_INHERIT, 0);
    FillChar(si, SizeOf(si), 0);
    si.cb := SizeOf(si);
    si.dwFlags := STARTF_USESTDHANDLES or STARTF_USESHOWWINDOW;
    si.wShowWindow := SW_HIDE;
    si.hStdOutput := wr;
    si.hStdError := wr;
    si.hStdInput := 0;
    FillChar(pi, SizeOf(pi), 0);
    cmdBuf := cmd;
    UniqueString(cmdBuf);
    started := CreateProcessW(nil, PWideChar(cmdBuf), nil, nil, True,
      CREATE_NO_WINDOW, nil, nil, @si, @pi);
    CloseHandle(wr);
    wr := 0;
    if not started then
      Exit;
    WaitForSingleObject(pi.hProcess, timeoutMs);
    sb := '';
    while True do
    begin
      avail := 0;
      if not PeekNamedPipe(rd, nil, 0, nil, @avail, nil) then
        Break;
      if avail = 0 then
        Break;
      if avail > SizeOf(buf) then
        avail := SizeOf(buf);
      n := 0;
      if not ReadFile(rd, buf, avail, n, nil) then
        Break;
      if n = 0 then
        Break;
      SetLength(sb, Length(sb) + n);
      Move(buf[0], sb[Length(sb) - n + 1], n);
    end;
    TerminateProcess(pi.hProcess, 0);   // 超时了才真杀；正常退出时是空操作
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
  finally
    if wr <> 0 then
      CloseHandle(wr);
    if rd <> 0 then
      CloseHandle(rd);
  end;
  Result := TrimU(string(sb));
  // 只留第一行：python --version 有时候会先吐一行警告
  if Pos(#10, Result) > 0 then
    Result := TrimU(Copy(Result, 1, Pos(#10, Result) - 1));
  Result := ReplaceStr(Result, #13, '');
end;

function VersionOf(const exePath, args: string): string;
begin
  Result := '';
  if (exePath = '') or (not FileExistsU(exePath)) then
    Exit;
  Result := RunCaptureW(WideString('"' + exePath + '" ' + args), 4000);
end;

{ ---------------- Python / Node ---------------- }

{ "3.13" 与 "3.9" 按数字比大小；按字符串比会得出 3.9 > 3.13 的错误结论 }
function VerGreater(const a, b: string): Boolean;
var
  pa, pb: TStrArr;
  i, x, y: Integer;
begin
  pa := SplitStr(a, '.');
  pb := SplitStr(b, '.');
  for i := 0 to 3 do
  begin
    x := 0;
    y := 0;
    if i <= High(pa) then
      x := StrToIntDef(pa[i], 0);
    if i <= High(pb) then
      y := StrToIntDef(pb[i], 0);
    if x <> y then
      Exit(x > y);
  end;
  Result := False;
end;

{ 扫一棵 PythonCore，多个版本时取最高的那个（3.13 优先于 3.9）}
function ScanPythonCore(root: HKEY; const base: string): string;
var
  vers: TStrArr;
  i: Integer;
  dir_, exePath, best: string;
begin
  Result := '';
  best := '';
  vers := RegSubKeysBoth(root, base);
  for i := 0 to High(vers) do
  begin
    dir_ := RegQueryAnyView(root, base + '\' + vers[i] + '\InstallPath', '');
    if dir_ = '' then
      Continue;
    exePath := RegQueryAnyView(root, base + '\' + vers[i] + '\InstallPath',
      'ExecutablePath');
    if (exePath = '') or (not FileExistsU(exePath)) then
      exePath := PathJoin(dir_, 'python.exe');
    if not FileExistsU(exePath) then
      Continue;
    if (Result = '') or VerGreater(vers[i], best) then
    begin
      Result := exePath;
      best := vers[i];
    end;
  end;
end;

function PythonFromRegistry: string;
begin
  { 先 HKLM（机器级安装），再 HKCU（--user / Anaconda 常写这里），
    最后显式的 Wow6432Node 兜老式 32 位安装包 }
  Result := ScanPythonCore(HKEY_LOCAL_MACHINE, 'SOFTWARE\Python\PythonCore');
  if Result <> '' then
    Exit;
  Result := ScanPythonCore(HKEY_CURRENT_USER, 'SOFTWARE\Python\PythonCore');
  if Result <> '' then
    Exit;
  Result := ScanPythonCore(HKEY_LOCAL_MACHINE,
    'SOFTWARE\WOW6432Node\Python\PythonCore');
end;

function NodeFromRegistry: string;
var
  d, p: string;
begin
  Result := '';
  { Node.js 官方安装包写的是 64 位视图的 HKLM\SOFTWARE\Node.js，
    32 位进程不指定 KEY_WOW64_64KEY 是读不到的 }
  d := RegQueryAnyView(HKEY_LOCAL_MACHINE, 'SOFTWARE\Node.js', 'InstallPath');
  if d = '' then
    d := RegQueryAnyView(HKEY_CURRENT_USER, 'SOFTWARE\Node.js', 'InstallPath');
  if d <> '' then
  begin
    p := PathJoin(d, 'node.exe');
    if FileExistsU(p) then
      Exit(p);
  end;

  { nvm-windows：真正在用的是 NVM_SYMLINK 指向的那个目录 }
  d := RegQueryAnyView(HKEY_CURRENT_USER, 'SOFTWARE\nvm', 'NVM_SYMLINK');
  if d <> '' then
  begin
    p := PathJoin(d, 'node.exe');
    if FileExistsU(p) then
      Exit(p);
  end;

  { App Paths：部分安装器 / 绿色包只往这里登记 }
  d := RegQueryAnyView(HKEY_LOCAL_MACHINE,
    'SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\node.exe', '');
  if (d <> '') and FileExistsU(d) then
    Exit(d);
  d := RegQueryAnyView(HKEY_CURRENT_USER,
    'SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\node.exe', '');
  if (d <> '') and FileExistsU(d) then
    Exit(d);

  { Volta }
  p := PathJoin(PathJoin(GetEnvU('LOCALAPPDATA'), 'Volta'), 'bin\node.exe');
  if FileExistsU(p) then
    Exit(p);
end;

function DepTitle(const key: string): string;
begin
  if key = 'node' then
    Result := 'Node.js'
  else if key = 'bash' then
    Result := 'bash'
  else
    Result := 'Python';
end;

function DetectDep(const key: string): TDepInfo;
var
  p, src: string;
  fromReg: Boolean;
begin
  Result.Key := key;
  Result.Title := DepTitle(key);
  Result.Found := False;
  Result.Exe := '';
  Result.Version := '';
  Result.Source := '';
  Result.Note := '';

  p := '';
  src := '';

  { 统一的查找次序：
      1 PATH（进程环境 + 注册表里那份最新的）
      2 注册表安装信息
      3 程序运行目录（绿色便携版）
      4 默认安装目录（含 Conda）
    前三步任意一步命中就停，越靠前越「系统级、当前有效」。 }

  if key = 'bash' then
  begin
    p := FindBashInPath(SysUtils.GetEnvironmentVariable('PATH'));
    if p <> '' then
      src := 'PATH';
    if p = '' then
    begin
      p := FindBashInPath(RegistryPath);
      if p <> '' then
        src := '注册表 PATH';
    end;
    if p = '' then
    begin
      p := BashFromGit;
      if p <> '' then
        src := 'Git 安装目录';
    end;
    if p = '' then
    begin
      p := FindInAppDirs('bash.exe');
      if p <> '' then
        src := '运行目录';
    end;
  end
  else if key = 'node' then
  begin
    p := FindOnPathClean(['node.exe'], fromReg);
    if p <> '' then
    begin
      if fromReg then
        src := '注册表 PATH'
      else
        src := 'PATH';
    end;

    if p = '' then
    begin
      p := NodeFromRegistry;
      if p <> '' then
        src := '注册表';
    end;

    if p = '' then
    begin
      p := FindInAppDirs('node.exe');
      if p <> '' then
        src := '运行目录';
    end;

    if p = '' then
    begin
      p := FirstExeIn([
        PathJoin(GetEnvU('ProgramFiles'), 'nodejs'),
        PathJoin(GetEnvU('ProgramFiles(x86)'), 'nodejs'),
        PathJoin(PathJoin(GetEnvU('LOCALAPPDATA'), 'Programs'), 'nodejs')
      ], 'node.exe');
      if p <> '' then
        src := '默认安装目录';
    end;
    if p = '' then
    begin
      { nvm-windows 的版本目录：%APPDATA%\nvm\v20.12.0\node.exe }
      p := FindSubDirExe(PathJoin(GetEnvU('APPDATA'), 'nvm'), 'node.exe');
      if p <> '' then
        src := 'nvm 版本目录';
    end;
  end
  else
  begin
    p := FindOnPathClean(['python.exe', 'python3.exe'], fromReg);
    if p <> '' then
    begin
      if fromReg then
        src := '注册表 PATH'
      else
        src := 'PATH';
    end;

    if p = '' then
    begin
      p := PythonFromRegistry;
      if p <> '' then
        src := '注册表';
    end;

    if p = '' then
    begin
      p := FindInAppDirs('python.exe');
      if p <> '' then
        src := '运行目录';
    end;

    if p = '' then
    begin
      { %LOCALAPPDATA%\Programs\Python\Python313\python.exe（官方安装包 --scope user）}
      p := FindSubDirExe(PathJoin(PathJoin(GetEnvU('LOCALAPPDATA'), 'Programs'), 'Python'),
        'python.exe');
      if p <> '' then
        src := '默认安装目录';
    end;
    if p = '' then
    begin
      p := FindPrefixedDirExe(PathJoin(GetEnvU('LOCALAPPDATA'), 'Programs'),
        'python', 'python.exe');
      if p <> '' then
        src := '默认安装目录';
    end;
    if p = '' then
    begin
      p := FindPrefixedDirExe(GetEnvU('ProgramFiles'), 'python', 'python.exe');
      if p <> '' then
        src := '默认安装目录';
    end;
    if p = '' then
    begin
      p := FindPrefixedDirExe(GetEnvU('ProgramFiles(x86)'), 'python', 'python.exe');
      if p <> '' then
        src := '默认安装目录';
    end;
    if p = '' then
    begin
      { Conda 系：安装包不一定写注册表，但目录名固定 }
      p := FirstExeIn([
        PathJoin(GetEnvU('USERPROFILE'), 'anaconda3'),
        PathJoin(GetEnvU('USERPROFILE'), 'miniconda3'),
        PathJoin(GetEnvU('LOCALAPPDATA'), 'anaconda3'),
        PathJoin(GetEnvU('LOCALAPPDATA'), 'miniconda3'),
        PathJoin(GetEnvU('ProgramData'), 'anaconda3'),
        PathJoin(GetEnvU('ProgramData'), 'miniconda3'),
        'C:\Anaconda3', 'C:\Miniconda3'
      ], 'python.exe');
      if p <> '' then
        src := 'Conda 目录';
    end;
    if p = '' then
    begin
      // 最后兜底：py 启动器在，说明系统里确实装了某个 Python
      p := FindOnPathClean(['py.exe'], fromReg);
      if p <> '' then
      begin
        src := 'py 启动器';
        Result.Note := '只找到 py 启动器，未定位到 python.exe';
        Result.Version := VersionOf(p, '-3 --version');
      end;
    end;
  end;

  Result.Source := src;
  Result.Found := p <> '';
  Result.Exe := p;
  if Result.Found and (Result.Version = '') then
    Result.Version := VersionOf(p, '--version');
end;

function DepDownloadURL(const key: string): string;
begin
  if key = 'node' then
    Result := 'https://nodejs.org/zh-cn/download'
  else if key = 'bash' then
    // Windows 上的 bash 来自 Git for Windows
    Result := 'https://git-scm.com/download/win'
  else
    Result := 'https://www.python.org/downloads/windows/';
end;

function WingetAvailable: Boolean;
begin
  { winget 本体就在 WindowsApps 里，所以这里不能过滤商店路径 }
  Result := FindOnPath('winget.exe') <> '';
end;

function DepInstallCommand(const key: string): string;
begin
  if key = 'python' then
    // --scope user：不用管理员，装到 %LOCALAPPDATA%\Programs\Python
    Result := 'winget install --id Python.Python.3.12 -e --source winget' +
      ' --accept-package-agreements --accept-source-agreements --scope user'
  else if key = 'node' then
    Result := 'winget install --id OpenJS.NodeJS.LTS -e --source winget' +
      ' --accept-package-agreements --accept-source-agreements'
  else if key = 'bash' then
    // Git for Windows 自带 bash；不带 --scope user，它只认机器级安装
    Result := 'winget install --id Git.Git -e --source winget' +
      ' --accept-package-agreements --accept-source-agreements'
  else
    Result := '';
end;

function DetectSystemEnv: TSystemEnv;
var
  osv: TOsVerInfoExW;
  sysinfo: TSystemInfo;
  root, ps, py: string;
  dep: TDepInfo;
  product: string;
  buildNo: Integer;
  verOK: Boolean;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Host := SysUtils.GetEnvironmentVariable('COMPUTERNAME');
  Result.User := SysUtils.GetEnvironmentVariable('USERNAME');
  Result.IsAdmin := IsUserAdmin;
  Result.Drives := LogicalDrives;

  FillChar(osv, SizeOf(osv), 0);
  osv.dwOSVersionInfoSize := SizeOf(osv);
  { 先试 RtlGetVersion（真实版本）；取不到再回退 GetVersionEx。 }
  verOK := RtlGetVersionX(osv) = 0;
  if not verOK then
    verOK := GetVersionExXW(osv);
  if verOK then
  begin
    Result.Version := Format('%d.%d.%d', [osv.dwMajorVersion, osv.dwMinorVersion,
      osv.dwBuildNumber]);
    Result.Build := osv.dwBuildNumber;
    buildNo := osv.dwBuildNumber;
  end
  else
  begin
    Result.Version := '未知';
    buildNo := 0;
  end;

  product := RegQueryString('SOFTWARE\Microsoft\Windows NT\CurrentVersion', 'ProductName');
  Result.OSName := ClassifyWindows(Result.Version, product, buildNo);
  Result.Legacy := (buildNo > 0) and (buildNo < 2600) or
    StartsWith(Result.Version, '5.');

  FillChar(sysinfo, SizeOf(sysinfo), 0);
  GetNativeSystemInfoX(sysinfo);
  Result.Is64 := sysinfo.wProcessorArchitecture = PROC_ARCH_AMD64;
  if Result.Is64 then
    Result.Arch := 'x64'
  else if sysinfo.wProcessorArchitecture = PROC_ARCH_ARM then
    Result.Arch := 'arm'
  else
    Result.Arch := 'x86';

  Result.Caps.Cmd := SysUtils.GetEnvironmentVariable('COMSPEC') <> '';

  root := SysUtils.GetEnvironmentVariable('SystemRoot');
  if root = '' then
    root := 'C:\Windows';

  Result.Caps.CScriptPath := FirstExisting([
    PathJoin(PathJoin(root, 'System32'), 'cscript.exe'),
    PathJoin(PathJoin(PathJoin(root, 'SysWOW64'), ''), 'cscript.exe')]);
  if Result.Caps.CScriptPath = '' then
    Result.Caps.CScriptPath := FindOnPath('cscript.exe');
  Result.Caps.CScript := Result.Caps.CScriptPath <> '';

  ps := FirstExisting([
    PathJoin(PathJoin(PathJoin(PathJoin(root, 'System32'), 'WindowsPowerShell'),
      'v1.0'), 'powershell.exe'),
    PathJoin(PathJoin(PathJoin(PathJoin(root, 'SysWOW64'), 'WindowsPowerShell'),
      'v1.0'), 'powershell.exe')]);
  if ps = '' then
    ps := FindOnPath('powershell.exe');
  Result.Caps.PowerShellPath := ps;
  Result.Caps.PowerShell := ps <> '';
  if Result.Caps.PowerShell then
    Result.Caps.PowerShellVersion := RegQueryString(
      'SOFTWARE\Microsoft\PowerShell\3\PowerShellEngine', 'PowerShellVersion');
  if Result.Caps.PowerShellVersion = '' then
    Result.Caps.PowerShellVersion := RegQueryString(
      'SOFTWARE\Microsoft\PowerShell\1\PowerShellEngine', 'PowerShellVersion');

  { bash 跟 python / node 走同一套查找：PATH → 注册表 PATH → Git 安装目录 →
    运行目录。只查 PATH 会漏掉「装了 Git 但没把 Git\bin 加进 PATH」的情况，
    那是最常见的安装方式。 }
  dep := DetectDep('bash');
  Result.Caps.BashPath := dep.Exe;
  Result.Caps.Bash := dep.Found;

  { Python / Node 的结论统一走 DetectDep：PATH、注册表、运行目录、默认目录
    四路都试过，避免这里另写一套导致「设置页说有、提示块说没有」 }
  dep := DetectDep('python');
  py := dep.Exe;
  Result.Caps.PythonPath := py;
  Result.Caps.Python := dep.Found;
  Result.Caps.PythonVersion := dep.Version;

  dep := DetectDep('node');
  Result.Caps.NodePath := dep.Exe;
  Result.Caps.Node := dep.Found;
  Result.Caps.NodeVersion := dep.Version;
end;

function EnvDescribe(const e: TSystemEnv): string;
var
  s: string;
begin
  s := e.OSName + ' ' + e.Version + ' ' + e.Arch;
  if e.Is64 then
    s := s + Tr('（64 位系统）', ' (64-bit)');
  if e.Legacy then
    s := s + Tr(' [旧版系统]', ' [legacy OS]');
  Result := s + Tr(' ｜ 主机 ', ' | host ') + e.Host +
    Tr(' ｜ 用户 ', ' | user ') + e.User;
end;

function EnvShellLine(const e: TSystemEnv): string;
var
  avail, absent: string;

  procedure Add(var s: string; const v: string);
  begin
    if s <> '' then
      s := s + '、';
    s := s + v;
  end;

begin
  avail := '';
  absent := '';
  if e.Caps.Cmd then
    Add(avail, 'cmd')
  else
    Add(absent, 'cmd');
  if e.Caps.CScript then
    Add(avail, 'cscript')
  else
    Add(absent, 'cscript');
  if e.Caps.PowerShell then
    Add(avail, 'PowerShell')
  else
    Add(absent, 'PowerShell');
  if e.Caps.Bash then
    Add(avail, 'bash')
  else
    Add(absent, 'bash');
  if e.Caps.Python then
    Add(avail, 'python')
  else
    Add(absent, 'python');
  if e.Caps.Node then
    Add(avail, 'node')
  else
    Add(absent, 'node');
  Result := '可用 ' + avail;
  if absent <> '' then
    Result := Result + ' ｜ 缺失 ' + absent;
end;

function EnvShort(const e: TSystemEnv): string;
begin
  Result := e.OSName + ' / ' + e.Arch;
end;

function EnvStrategy(const e: TSystemEnv): string;
begin
  if e.Caps.PowerShell then
    Result := '优先 shell 做系统操作，结构化处理用 ps'
  else if e.Caps.CScript then
    Result := '优先 shell 做系统操作，shell 做不到的用 vbs'
  else
    Result := '只有 shell 可用，全部用 DOS 命令完成';
end;

function EnvPromptBlock(const e: TSystemEnv; const ToolNames: TStrArr;
  ReadOnly: Boolean; const WorkDir: string): string;
var
  sb: string;
  i: Integer;
begin
  sb := #10#10'[SYSTEM ENVIRONMENT]'#10;
  sb := sb + '系统：' + e.OSName + '（版本 ' + e.Version + '，' + e.Arch + '）'#10;
  sb := sb + '主机：' + e.Host + '　用户：' + e.User + #10;
  if WorkDir <> '' then
    sb := sb + '本会话工作目录：' + WorkDir + #10;
  sb := sb + '解释器：';
  if e.Caps.Cmd then
    sb := sb + 'cmd '
  else
    sb := sb + 'cmd(缺失) ';
  if e.Caps.CScript then
    sb := sb + 'cscript '
  else
    sb := sb + 'cscript(缺失) ';
  if e.Caps.PowerShell then
    sb := sb + 'PowerShell ' + e.Caps.PowerShellVersion + ' '
  else
    sb := sb + 'PowerShell(缺失) ';
  if e.Caps.Bash then
    sb := sb + 'bash '
  else
    sb := sb + 'bash(缺失) ';
  if e.Caps.Python then
  begin
    sb := sb + 'python';
    if e.Caps.PythonVersion <> '' then
      sb := sb + ' ' + ReplaceStr(e.Caps.PythonVersion, 'Python ', '');
    { 带上完整路径：解释器可能只在注册表/运行目录里，PATH 中并没有，
      这时模型直接写 "python xx.py" 会「不是内部或外部命令」 }
    if e.Caps.PythonPath <> '' then
      sb := sb + '（' + e.Caps.PythonPath + '）';
  end
  else
    sb := sb + 'python(缺失)';
  if e.Caps.Node then
  begin
    sb := sb + '  node';
    if e.Caps.NodeVersion <> '' then
      sb := sb + ' ' + e.Caps.NodeVersion;
    if e.Caps.NodePath <> '' then
      sb := sb + '（' + e.Caps.NodePath + '）';
  end
  else
    sb := sb + '  node(缺失)';
  sb := sb + #10;
  if e.Caps.Python or e.Caps.Node then
    sb := sb + '（若 shell 里直接调 python / node 提示找不到命令，改用上面括号内的完整路径）'#10;
  sb := sb + '策略：' + EnvStrategy(e) + #10;
  if Length(ToolNames) > 0 then
  begin
    sb := sb + '本轮可用工具：';
    for i := 0 to High(ToolNames) do
    begin
      if i > 0 then
        sb := sb + '、';
      sb := sb + ToolNames[i];
    end;
    sb := sb + #10;
  end;
  if ReadOnly then
    sb := sb + '当前为只读模式：只能读文件、看进程、看注册表、看磁盘；不要尝试执行命令或写文件。'#10;
  sb := sb + '以上是程序实测结果，优先级高于记忆、技能描述和用户口述。'#10;
  Result := sb;
end;

end.
