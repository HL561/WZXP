unit wxupdate;
{ 检查更新 + 自动更新。
  检查：问远端仓库有哪些 tag，挑最大的跟本地版本比（读 tags 接口而不是
  维护一份 VERSION 文件，tag 本来就是发版时打的）。Gitee 先试、GitHub 后试，
  国内直连 Gitee 稳。

  更新：从对应的 release 里取 Windows 绿色包（portable.zip），下载 → 解压 →
  校验 PE 头 → 放到 exe 同目录的 wzxp.update.exe，再写一个替换脚本退出重启。
  整个替换交给脚本做：Windows 不允许删/覆盖正在运行的 exe，只能等进程退出。 }

{$mode objfpc}{$H+}{$codepage utf8}

interface

type
  { 一次检查的结果。OK=False 时只有 Error 有意义。 }
  TUpdateCheck = record
    OK: Boolean;
    HasNew: Boolean;
    Latest: string;    // 远端最新版本号，不带 v 前缀，如 '0.50'
    PageUrl: string;   // 对应的发布页
    Error: string;     // OK=False 时的原因（已经是人话）
  end;

  { 下载进度。Percent < 0 表示总量未知，界面只能显示已下载的 Kb。 }
  TUpdateProgress = procedure(Percent, Kb: Integer) of object;

{ 问远端要最新版本号。TimeoutMs 是单次请求的连接超时（毫秒）。
  同步阻塞，调用方自己开线程 —— 这里不碰 UI。 }
function CheckUpdate(const LocalVersion: string; TimeoutMs: Integer = 8000): TUpdateCheck;

{ 'v0.50' 比 '0.49' 新？只比前两段：版本一直是 0.x 两位递增，够用。 }
function VersionNewer(const Remote, Local: string): Boolean;
{ 从 tag 名里取出版本号：'v0.49' / '0.49' → '0.49'；不像版本就返回空串 }
function VersionOfTag(const tag: string): string;

{ 下载最新版并摆好：解压 release 里的 Windows 绿色包，把里面的 wzxp.exe
  放到 TargetDir\wzxp.update.exe。成功返回 True，NewExe 是那个文件。
  同步阻塞，调用方开线程。 }
function DownloadUpdate(const Latest, TargetDir: string;
  OnProgress: TUpdateProgress; out NewExe, Err: string): Boolean;

{ 就地替换程序文件并启动新版本：
  正在运行的 exe 可以改名（不能删除），所以「改名腾位 → 复制新版 → 启动」，
  失败时回滚旧版本。调用方要先 ReleaseSingleInstance，成功后立刻 Halt。 }
function ApplyUpdate(const TargetDir: string; out Err: string): Boolean;

{ 启动时清掉上一次更新留下的 wzxp.old.exe / wzxp.update.exe / 更新脚本 }
procedure CleanUpdateLeftovers(const Dir: string);

implementation

uses
  SysUtils, Classes, Windows, fpjson, zipper, wxhttp, wxjson, wxutil, wxi18n, wxwintools;

type
  { 下载落盘 + 进度上报。进度只报「百分比 + 已下载 KB」两个整数：
    线程写、界面读，不跨线程传字符串，省得担心引用计数和锁。 }
  TDlSinkHost = class
  private
    FStrm: TFileStream;
    FGot: Int64;
    FTotal: Int64;
    FLastPct: Integer;
    FLastKb: Integer;
    FOnP: TUpdateProgress;
  public
    constructor Create(const Path: string; Total: Int64; OnP: TUpdateProgress);
    destructor Destroy; override;
    procedure Sink(const Chunk: RawByteString; var Continue_: Boolean);
  end;

constructor TDlSinkHost.Create(const Path: string; Total: Int64; OnP: TUpdateProgress);
begin
  inherited Create;
  FStrm := TFileStream.Create(Path, fmCreate);
  FTotal := Total;
  FGot := 0;
  FLastPct := -2;
  FLastKb := -1;
  FOnP := OnP;
end;

destructor TDlSinkHost.Destroy;
begin
  FStrm.Free;
  inherited Destroy;
end;

procedure TDlSinkHost.Sink(const Chunk: RawByteString; var Continue_: Boolean);
var
  pct, kb: Integer;
begin
  if Length(Chunk) > 0 then
    FStrm.WriteBuffer(Chunk[1], Length(Chunk));
  Inc(FGot, Length(Chunk));
  Continue_ := True;
  if not Assigned(FOnP) then
    Exit;
  kb := Integer(FGot div 1024);
  if FTotal > 0 then
  begin
    pct := Integer((FGot * 100) div FTotal);
    if pct = FLastPct then
      Exit;
    FLastPct := pct;
    FLastKb := kb;
    FOnP(pct, kb);
  end
  else
  begin
    { 服务端没给长度（Gitee 的 assets 就没有 size）：按 64KB 一步报，别每块都刷 }
    if (FLastKb >= 0) and (kb div 64 = FLastKb div 64) then
      Exit;
    FLastKb := kb;
    FOnP(-1, kb);
  end;
end;

const
  { 两个都是公开的 tags 接口，返回一个数组，每项的 name 字段就是 tag 名 }
  cTagApis: array[0..1] of string = (
    'https://gitee.com/api/v5/repos/null_341_8794/wzxp/tags',
    'https://api.github.com/repos/HL561/WZXP/tags');
  { 跟上面一一对应：查谁就问谁的发布页 }
  cPages: array[0..1] of string = (
    'https://gitee.com/null_341_8794/wzxp/releases',
    'https://github.com/HL561/WZXP/releases');

function VersionOfTag(const tag: string): string;
var
  t: string;
  p: Integer;
begin
  Result := '';
  t := Trim(tag);
  if (t <> '') and ((t[1] = 'v') or (t[1] = 'V')) then
    Delete(t, 1, 1);
  { 只要 "数字.数字" 这种形状，别的 tag（nightly、docs 之类）一律忽略 }
  p := Pos('.', t);
  if p <= 1 then
    Exit;
  Result := t;
end;

{ 取出前两段：主版本号给整数，次版本号保留**数字串**（去掉前导零）。
  次版本号不能直接转整数比较 —— 那样 0.52 > 0.6，而版本号本意是 0.6 = 0.60。
  解析不了返回 False。 }
function ParseVer(const s: string; out maj: Integer; out mnr: string): Boolean;
var
  v, a, b: string;
  p, q, n: Integer;
begin
  Result := False;
  maj := 0;
  mnr := '';
  v := VersionOfTag(s);
  if v = '' then
    Exit;
  p := Pos('.', v);
  a := Copy(v, 1, p - 1);
  b := Copy(v, p + 1, Length(v));
  { 第三段之后（0.49.1）不参与比较 }
  q := Pos('.', b);
  if q > 0 then
    b := Copy(b, 1, q - 1);
  Result := TryStrToInt(a, maj) and TryStrToInt(b, n);
  if Result then
    mnr := IntToStr(n);      // 统一去掉前导零：0.06 与 0.6 等价
end;

function VersionNewer(const Remote, Local: string): Boolean;
var
  rm, lm: Integer;
  rn, ln: string;
  n: Integer;
begin
  Result := False;
  if not ParseVer(Remote, rm, rn) then
    Exit;
  if not ParseVer(Local, lm, ln) then
    Exit;
  if rm <> lm then
    Exit(rm > lm);
  { 次版本号按「右边补零到等长」再比：0.6 补成 0.60，于是 0.60 > 0.52。
    直接比整数会得到 52 > 6，程序就会把人往旧版本上「升级」。 }
  n := Length(rn);
  if Length(ln) > n then
    n := Length(ln);
  while Length(rn) < n do
    rn := rn + '0';
  while Length(ln) < n do
    ln := ln + '0';
  Result := rn > ln;
end;

{ 从 tags 接口的响应里挑最大的版本号。格式不认识就返回空串。 }
function MaxTagVersion(const json: string): string;
var
  d: TJSONData;
  arr: TJSONArray;
  o: TJSONObject;
  i: Integer;
  v: string;
begin
  Result := '';
  d := JSONTryParse(json);
  if d = nil then
    Exit;
  try
    if d is TJSONArray then
    begin
      arr := TJSONArray(d);
      for i := 0 to arr.Count - 1 do
      begin
        if not (arr.Items[i] is TJSONObject) then
          Continue;
        o := TJSONObject(arr.Items[i]);
        v := VersionOfTag(JStr(o, 'name'));
        if v = '' then
          Continue;
        if (Result = '') or VersionNewer(v, Result) then
          Result := v;
      end;
    end;
  finally
    d.Free;
  end;
end;

function CheckUpdate(const LocalVersion: string; TimeoutMs: Integer): TUpdateCheck;
var
  i: Integer;
  r: THttpOutcome;
  v, firstErr: string;
begin
  Result.OK := False;
  Result.HasNew := False;
  Result.Latest := '';
  Result.PageUrl := '';
  Result.Error := '';
  firstErr := '';

  for i := 0 to High(cTagApis) do
  begin
    r := HttpGetTextT(cTagApis[i], TimeoutMs);
    if r.OK and (r.Status = 200) then
    begin
      v := MaxTagVersion(Utf8String(r.Body));
      if v <> '' then
      begin
        Result.OK := True;
        Result.Latest := v;
        Result.HasNew := VersionNewer(v, LocalVersion);
        Result.PageUrl := cPages[i];
        Exit;
      end;
      if firstErr = '' then
        firstErr := Tr('返回内容里没有版本标签', 'No version tag in the response');
    end
    else if firstErr = '' then
    begin
      if r.Error <> '' then
        firstErr := r.Error
      else
        firstErr := Format(Tr('服务器返回 %d', 'Server returned %d'), [r.Status]);
    end;
  end;

  if firstErr = '' then
    firstErr := Tr('连不上更新服务器', 'Cannot reach the update server');
  Result.Error := firstErr;
end;

const
  { releases 接口：列出发过的每个版本及其附件 }
  cRelApis: array[0..1] of string = (
    'https://gitee.com/api/v5/repos/null_341_8794/wzxp/releases',
    'https://api.github.com/repos/HL561/WZXP/releases');

{ 从 releases 里找 Windows 绿色包的下载地址。
  只认名字里同时有 windows 和 portable.zip 的那个：安装包（Setup.exe）
  不能拿来直接替换，Linux/macOS 的包更不行。 }
function FindPortableUrl(const Latest: string; out Url: string;
  out Total: Int64; out Err: string): Boolean;
var
  i, j, k: Integer;
  r: THttpOutcome;
  d: TJSONData;
  arr, assets: TJSONArray;
  rel, a: TJSONObject;
  want, tag, nm: string;
begin
  Result := False;
  Url := '';
  Total := 0;
  Err := '';
  want := 'v' + Latest;
  for i := 0 to High(cRelApis) do
  begin
    r := HttpGetTextT(cRelApis[i], 8000);
    if not (r.OK and (r.Status = 200)) then
      Continue;
    d := JSONTryParse(Utf8String(r.Body));
    if d = nil then
      Continue;
    try
      if not (d is TJSONArray) then
        Continue;
      arr := TJSONArray(d);
      for j := 0 to arr.Count - 1 do
      begin
        if not (arr.Items[j] is TJSONObject) then
          Continue;
        rel := TJSONObject(arr.Items[j]);
        tag := JStr(rel, 'tag_name');
        if not (SameText(tag, want) or SameText(tag, Latest)) then
          Continue;
        assets := JArr(rel, 'assets');
        if assets = nil then
          Continue;
        for k := 0 to assets.Count - 1 do
        begin
          if not (assets.Items[k] is TJSONObject) then
            Continue;
          a := TJSONObject(assets.Items[k]);
          nm := LowerU(JStr(a, 'name'));
          if (Pos('windows', nm) = 0) or (Pos('portable', nm) = 0) or
             (Pos('.zip', nm) = 0) then
            Continue;
          Url := JStr(a, 'browser_download_url');
          Total := JInt(a, 'size');
          if Url <> '' then
          begin
            Result := True;
            Exit;
          end;
        end;
      end;
    finally
      d.Free;
    end;
  end;
  Err := Tr('发布页里没找到 Windows 绿色包（portable.zip）',
    'No Windows portable.zip found in the release');
end;

{ 在解压目录里找 wzxp.exe（绿色包会套一层 WZXP-x.y 目录）。 }
function FindExeRec(const dir: string; depth: Integer): string;
var
  sr: TSearchRec;
  p: string;
begin
  Result := '';
  if depth > 3 then
    Exit;
  if SysUtils.FindFirst(PathJoin(dir, '*'), faAnyFile, sr) <> 0 then
    Exit;
  try
    repeat
      if (sr.Name = '.') or (sr.Name = '..') then
        Continue;
      p := PathJoin(dir, sr.Name);
      if (sr.Attr and faDirectory) <> 0 then
      begin
        Result := FindExeRec(p, depth + 1);
        if Result <> '' then
          Exit;
      end
      else if SameText(sr.Name, 'wzxp.exe') then
      begin
        Result := p;
        Exit;
      end;
    until SysUtils.FindNext(sr) <> 0;
  finally
    SysUtils.FindClose(sr);
  end;
end;

{ 下到的东西得真是个 exe：只认 MZ 头 + 起码有几十 KB。
  少了这一步，一次错误页（HTML）也能盖掉用户的程序。 }
function LooksLikeExe(const p: string): Boolean;
var
  f: TFileStream;
  b: array[0..1] of Byte;
begin
  Result := False;
  f := TFileStream.Create(p, fmOpenRead or fmShareDenyNone);
  try
    if f.Size < 65536 then
      Exit;
    f.ReadBuffer(b, 2);
    Result := (b[0] = Ord('M')) and (b[1] = Ord('Z'));
  finally
    f.Free;
  end;
end;

function CopyFileTo(const src, dst: string): Boolean;
var
  fi, fo: TFileStream;
begin
  Result := False;
  fi := TFileStream.Create(src, fmOpenRead or fmShareDenyNone);
  try
    fo := TFileStream.Create(dst, fmCreate);
    try
      fo.CopyFrom(fi, 0);
      Result := True;
    finally
      fo.Free;
    end;
  finally
    fi.Free;
  end;
end;

function DownloadUpdate(const Latest, TargetDir: string;
  OnProgress: TUpdateProgress; out NewExe, Err: string): Boolean;
var
  url, tmp, zip, xdir, src, dst: string;
  total: Int64;
  r: THttpOutcome;
  host: TDlSinkHost;
  z: TUnZipper;
  cb: TStreamSink;
  i: Integer;
  an: string;
begin
  Result := False;
  NewExe := '';
  Err := '';
  if not FindPortableUrl(Latest, url, total, Err) then
    Exit;

  tmp := PathJoin(TempPathU, 'wzxp-upd-' + IntToStr(GetProcessID));
  if (not EnsureDir(tmp)) then
  begin
    Err := Tr('无法创建临时目录：', 'Cannot create temp folder: ') + tmp;
    Exit;
  end;
  zip := PathJoin(tmp, 'pkg.zip');
  xdir := PathJoin(tmp, 'x');
  if not EnsureDir(xdir) then
  begin
    Err := Tr('无法创建临时目录：', 'Cannot create temp folder: ') + xdir;
    Exit;
  end;

  if Assigned(OnProgress) then
    OnProgress(0, 0);

  host := TDlSinkHost.Create(zip, total, OnProgress);
  try
    cb := @host.Sink;
    r := HttpRequest('GET', url, '', '', cb);
  finally
    host.Free;
  end;
  if not (r.OK and (r.Status = 200)) then
  begin
    if r.Error <> '' then
      Err := r.Error
    else
      Err := Format(Tr('下载失败（HTTP %d）', 'Download failed (HTTP %d)'), [r.Status]);
    Exit;
  end;

  { 解压。zip-slip 检查跟技能安装那条规矩一致：不带 .. / 盘符 / 绝对路径 }
  try
    z := TUnZipper.Create;
    try
      z.FileName := zip;
      z.OutputPath := xdir;
      z.Examine;
      for i := 0 to z.Entries.Count - 1 do
      begin
        an := z.Entries[i].ArchiveFileName;
        if (Pos('..', an) > 0) or (Pos(':', an) > 0) or
           ((an <> '') and ((an[1] = '\') or (an[1] = '/'))) then
        begin
          Err := Tr('压缩包里有可疑路径：', 'Suspicious path in the archive: ') + an;
          Exit;
        end;
      end;
      z.UnZipAllFiles;
    finally
      z.Free;
    end;
  except
    on E: Exception do
    begin
      Err := Tr('解压失败：', 'Unzip failed: ') + E.Message;
      Exit;
    end;
  end;

  src := FindExeRec(xdir, 0);
  if src = '' then
  begin
    Err := Tr('压缩包里没有 wzxp.exe', 'No wzxp.exe inside the archive');
    Exit;
  end;
  if not LooksLikeExe(src) then
  begin
    Err := Tr('下载到的程序文件不完整', 'The downloaded program file looks broken');
    Exit;
  end;

  dst := PathJoin(TargetDir, 'wzxp.update.exe');
  if FileExistsU(dst) then
    RemoveFileU(dst);
  if not CopyFileTo(src, dst) then
  begin
    Err := Tr('写不进程序目录（可能没有权限）：', 'Cannot write to the program folder: ') + TargetDir;
    Exit;
  end;
  NewExe := dst;
  Result := True;
end;

{ 启动一个新进程（用它自己的工作目录）。 }
function LaunchExe(const exePath: string): Boolean;
var
  si: TStartupInfoW;
  pi: TProcessInformation;
  line, workDir: WideString;
begin
  Result := False;
  FillChar(si, SizeOf(si), 0);
  si.cb := SizeOf(si);
  si.dwFlags := STARTF_USESHOWWINDOW;
  si.wShowWindow := SW_SHOWNORMAL;
  line := '"' + exePath + '"';
  UniqueString(line);
  workDir := ExtractFileDir(exePath);
  Result := CreateProcessW(nil, PWideChar(line), nil, nil, False,
    NORMAL_PRIORITY_CLASS, nil, PWideChar(workDir), @si, @pi);
  if Result then
  begin
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
  end;
end;

function ApplyUpdate(const TargetDir: string; out Err: string): Boolean;
var
  exePath, oldPath, newPath: string;
begin
  Result := False;
  Err := '';
  exePath := PathJoin(TargetDir, 'wzxp.exe');
  oldPath := PathJoin(TargetDir, 'wzxp.old.exe');
  newPath := PathJoin(TargetDir, 'wzxp.update.exe');
  if not FileExistsU(newPath) then
  begin
    Err := Tr('新版本还没下载好', 'The new version has not been downloaded yet');
    Exit;
  end;

  { 上一次更新留下的旧 exe：那时候进程已经退出，删得掉 }
  if FileExistsU(oldPath) then
    RemoveFileU(oldPath);

  { 关键：正在运行的 exe 不允许删除，但**允许改名**。
    先把它改成 .old 腾出原名，再把新版本放上去 —— 全程不需要退出程序。 }
  if not RenameFile(exePath, oldPath) then
  begin
    Err := Tr('改不了程序文件名（可能没有写权限）：',
      'Cannot rename the program file (no write permission?): ') + exePath;
    Exit;
  end;
  if not CopyFileTo(newPath, exePath) then
  begin
    RenameFile(oldPath, exePath);
    Err := Tr('写不进程序目录（可能没有权限）：',
      'Cannot write to the program folder: ') + TargetDir;
    Exit;
  end;

  { 起不来就回滚，别把用户晾在一台没有程序的机器上 }
  if not LaunchExe(exePath) then
  begin
    RemoveFileU(exePath);
    RenameFile(oldPath, exePath);
    Err := Tr('新版本启动失败，已恢复旧版本',
      'The new version failed to start; the old one was restored');
    Exit;
  end;

  RemoveFileU(newPath);
  Result := True;
end;

{ 启动时清掉上一次更新留下的文件。放在单实例判定之后调用：
  那时旧进程肯定已经退干净，wzxp.old.exe 可以删除。 }
procedure CleanUpdateLeftovers(const Dir: string);
var
  p: string;
begin
  p := PathJoin(Dir, 'wzxp.old.exe');
  if FileExistsU(p) then
    RemoveFileU(p);
  p := PathJoin(Dir, 'wzxp.update.exe');
  if FileExistsU(p) then
    RemoveFileU(p);
  p := PathJoin(Dir, 'wzxp-update.bat');
  if FileExistsU(p) then
    RemoveFileU(p);
end;

end.
