unit wxwintools;
{ 不经过 cmd 的 Windows 原生工具实现。
   - RunCapture：CreateProcess + 管道，带超时、隐藏窗口、GBK→UTF-8
   - ProcList：Toolhelp 快照 + 工作集，按内存降序
   - RegRead：RegEnumKey/Value，支持深度展开
   - DiskUsage：盘符容量 + 目录递归占用
   - Sniff：判断二进制 / UTF-16，避免把图片当文本读进上下文 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, Windows, wxutil;

const
  maxToolOutput = 30000;
  { 超时默认值（秒）：脚本/命令一律 90，只有装包命令放宽到 300。
    配置文件可用 tool_timeout_sec / dep_timeout_sec 覆盖，见 SetToolTimeouts。 }
  defaultToolTimeoutSec = 90;
  defaultDepTimeoutSec = 300;

var
  toolTimeoutSec: Integer = defaultToolTimeoutSec;   // shell / vbs / ps / python / node
  depTimeoutSec: Integer = defaultDepTimeoutSec;     // 仅装包命令（如 pip/npm install）

procedure SetToolTimeouts(cmdSec, depSec: Integer);

type
  TWinProcess = record
    PID: DWORD;
    ParentPID: DWORD;
    Threads: DWORD;
    WorkingSet: Int64;
    Name: string;
  end;
  TWinProcessArr = array of TWinProcess;

  TSniffKind = record
    Kind: string;
    Binary: Boolean;
  end;

function RunCapture(const exe, args, workdir: string; timeoutSec: Integer;
  out exitCode: Integer; out timedOut: Boolean; out errText: string): string;
function RunShellCommand(const command, workdir: string; timeoutSec: Integer;
  out timedOut: Boolean; out errText: string): string;

function AnsiToUTF8(const raw: RawByteString): string;
function UTF16BytesToUTF8(const raw: RawByteString; BigEndian: Boolean): string;
function EncodeUTF16LEBOM(const s: string): RawByteString;
function IsValidUTF8(const s: RawByteString): Boolean;
function SniffBytes(const raw: RawByteString): TSniffKind;
function HumanBytes(n: Int64): string;
function TruncateU(const s: string; n: Integer): string;

function SnapshotProcesses: TWinProcessArr;
function ProcListText(const filter, sortBy: string; limit: Integer): string;
function RegReadText(const path: string; depth: Integer; out err: string): string;
function DiskUsageText(const path: string; out err: string): string;
function CscriptPath: string;
function FindBrowser: string;

{ 在资源管理器里打开一个文件夹（技能页的「打开技能目录」用它）。
   走 ShellExecuteW('open')，等价于双击 —— 不经过 cmd，也不会多开黑窗口。 }
function OpenFolderWin(const dir: string): Boolean;
{ 用系统默认浏览器打开网址（ShellExecuteW 'open'）。失败返回 False。 }
function OpenUrlWin(const url: string): Boolean;
{ 隐藏窗口跑一个程序/脚本（更新脚本用：黑窗口一闪而过很难看）。 }
function RunHidden(const exePath, params: string): Boolean;

{ 把 exe 里的一块 RCDATA 资源整块读进内存（「关于」窗口的打赏二维码用它）。
  资源类型必须按**整数 10** 查：fpcres 把 RCDATA 存成 ID 10，用字符串 'RCDATA'
  查会返回 ERROR_RESOURCE_TYPE_NOT_FOUND(1813) —— TResourceStream 就是这么挂的。
  找不到 / 空资源返回 False，data 置空。 }
function ReadRcDataResource(const name: string; out data: RawByteString): Boolean;

implementation


procedure SetToolTimeouts(cmdSec, depSec: Integer);
begin
  { 配置文件里写了（>0）才覆盖，没写保持默认；上限 3600 秒防止误填天文数字 }
  if cmdSec > 0 then
  begin
    if cmdSec > 3600 then cmdSec := 3600;
    toolTimeoutSec := cmdSec;
  end;
  if depSec > 0 then
  begin
    if depSec > 3600 then depSec := 3600;
    depTimeoutSec := depSec;
  end;
end;

type
  TProcessEntry32W = record
    dwSize: DWORD;
    cntUsage: DWORD;
    th32ProcessID: DWORD;
    th32DefaultHeapID: PtrUInt;
    th32ModuleID: DWORD;
    cntThreads: DWORD;
    th32ParentProcessID: DWORD;
    pcPriClassBase: LongInt;
    dwFlags: DWORD;
    szExeFile: array[0..259] of WideChar;
  end;

  TProcessMemoryCounters = record
    cb: DWORD;
    PageFaultCount: DWORD;
    PeakWorkingSetSize: PtrUInt;
    WorkingSetSize: PtrUInt;
    QuotaPeakPagedPoolUsage: PtrUInt;
    QuotaPagedPoolUsage: PtrUInt;
    QuotaPeakNonPagedPoolUsage: PtrUInt;
    QuotaNonPagedPoolUsage: PtrUInt;
    PagefileUsage: PtrUInt;
    PeakPagefileUsage: PtrUInt;
  end;

const
  TH32CS_SNAPPROCESS = $00000002;
  PROC_QUERY_INFORMATION = $0400;
  PROC_VM_READ = $0010;

function CreateToolhelp32Snapshot(dwFlags, th32ProcessID: DWORD): THandle;
  stdcall; external 'kernel32' name 'CreateToolhelp32Snapshot';
function Process32FirstW(hSnapshot: THandle; var lppe: TProcessEntry32W): BOOL;
  stdcall; external 'kernel32' name 'Process32FirstW';
function Process32NextW(hSnapshot: THandle; var lppe: TProcessEntry32W): BOOL;
  stdcall; external 'kernel32' name 'Process32NextW';
function OpenProcessHandle(dwDesiredAccess: DWORD; bInheritHandle: BOOL;
  dwProcessId: DWORD): THandle; stdcall; external 'kernel32' name 'OpenProcess';
function GetProcessMemoryInfo(Process: THandle; var Counters: TProcessMemoryCounters;
  cb: DWORD): BOOL; stdcall; external 'psapi' name 'GetProcessMemoryInfo';

// ---------------------------------------------------------------- 编码处理

function IsValidUTF8(const s: RawByteString): Boolean;
var
  i, n, j, need: Integer;
  c: Byte;
begin
  Result := False;
  i := 1;
  n := Length(s);
  while i <= n do
  begin
    c := Byte(s[i]);
    if c < $80 then
      Inc(i)
    else if (c and $E0) = $C0 then
      need := 1
    else if (c and $F0) = $E0 then
      need := 2
    else if (c and $F8) = $F0 then
      need := 3
    else
      Exit;
    if c >= $80 then
    begin
      Inc(i);
      for j := 1 to need do
      begin
        if (i > n) or ((Byte(s[i]) and $C0) <> $80) then
          Exit;
        Inc(i);
      end;
    end;
  end;
  Result := True;
end;

function CodePageToUTF8(const raw: RawByteString; cp: UINT): string;
var
  n: Integer;
  w: WideString;
begin
  Result := '';
  if raw = '' then
    Exit;
  n := MultiByteToWideChar(cp, 0, PChar(raw), Length(raw), nil, 0);
  if n <= 0 then
    Exit(string(raw));
  SetLength(w, n);
  MultiByteToWideChar(cp, 0, PChar(raw), Length(raw), PWideChar(w), n);
  Result := WideToU(PWideChar(w));
end;

function AnsiToUTF8(const raw: RawByteString): string;
begin
  if raw = '' then
    Exit('');
  if IsValidUTF8(raw) then
    Exit(string(raw));
  Result := CodePageToUTF8(raw, CP_ACP);
end;

function UTF16BytesToUTF8(const raw: RawByteString; BigEndian: Boolean): string;
var
  i, n, start_: Integer;
  w: WideString;
  lo, hi: Byte;
begin
  Result := '';
  start_ := 1;
  if (Length(raw) >= 2) and (Byte(raw[1]) = $FF) and (Byte(raw[2]) = $FE) then
    start_ := 3
  else if (Length(raw) >= 2) and (Byte(raw[1]) = $FE) and (Byte(raw[2]) = $FF) then
    start_ := 3;
  n := (Length(raw) - start_ + 1) div 2;
  if n <= 0 then
    Exit;
  SetLength(w, n);
  for i := 0 to n - 1 do
  begin
    lo := Byte(raw[start_ + i * 2]);
    hi := Byte(raw[start_ + i * 2 + 1]);
    if BigEndian then
      w[i + 1] := WideChar((Word(lo) shl 8) or hi)
    else
      w[i + 1] := WideChar((Word(hi) shl 8) or lo);
  end;
  Result := WideToU(PWideChar(w));
end;

function EncodeUTF16LEBOM(const s: string): RawByteString;
var
  w: WideString;
  i: Integer;
begin
  w := UToWide(s);
  SetLength(Result, 2 + Length(w) * 2);
  Result[1] := #$FF;
  Result[2] := #$FE;
  for i := 1 to Length(w) do
  begin
    Result[2 + (i - 1) * 2 + 1] := Char(Ord(w[i]) and $FF);
    Result[2 + (i - 1) * 2 + 2] := Char((Ord(w[i]) shr 8) and $FF);
  end;
end;

function SniffBytes(const raw: RawByteString): TSniffKind;
var
  i, n, ctrl: Integer;
  c: Byte;
begin
  Result.Kind := '文本';
  Result.Binary := False;
  n := Length(raw);
  if n = 0 then
    Exit;
  if (n >= 2) and (Byte(raw[1]) = $FF) and (Byte(raw[2]) = $FE) then
  begin
    Result.Kind := 'UTF-16 LE 文本';
    Exit;
  end;
  if (n >= 2) and (Byte(raw[1]) = $FE) and (Byte(raw[2]) = $FF) then
  begin
    Result.Kind := 'UTF-16 BE 文本';
    Exit;
  end;
  ctrl := 0;
  for i := 1 to n do
  begin
    c := Byte(raw[i]);
    if c = 0 then
    begin
      Result.Binary := True;
      Result.Kind := '含 NUL 字节';
      Exit;
    end;
    if (c < 32) and (c <> 9) and (c <> 10) and (c <> 13) then
      Inc(ctrl);
  end;
  if ctrl * 100 div n > 10 then
  begin
    Result.Binary := True;
    Result.Kind := '控制字符过多';
  end;
end;

function HumanBytes(n: Int64): string;
begin
  if n < 1024 then
    Result := IntToStr(n) + ' B'
  else if n < 1024 * 1024 then
    Result := FormatFloat('0.0', n / 1024) + ' KB'
  else if n < 1024 * 1024 * 1024 then
    Result := FormatFloat('0.0', n / 1048576) + ' MB'
  else
    Result := FormatFloat('0.00', n / 1073741824) + ' GB';
end;

function TruncateU(const s: string; n: Integer): string;
var
  cut: Integer;
begin
  if Length(s) <= n then
    Exit(s);
  cut := n;
  while (cut > 0) and (cut < Length(s)) and ((Byte(s[cut + 1]) and $C0) = $80) do
    Dec(cut);
  if cut = 0 then
    cut := n;
  Result := Copy(s, 1, cut) + #10'...(已截断)';
end;

// -------------------------------------------------------------- 进程执行

function RunCapture(const exe, args, workdir: string; timeoutSec: Integer;
  out exitCode: Integer; out timedOut: Boolean; out errText: string): string;
var
  sa: TSecurityAttributes;
  hRead, hWrite: THandle;
  si: TStartupInfoW;
  pi: TProcessInformation;
  cmd, wexe, wdir: WideString;
  buf: array[0..8191] of Byte;
  avail, rd: DWORD;
  acc: RawByteString;
  startTick: DWORD;
  waitRes: DWORD;

  procedure Drain;
  begin
    repeat
      avail := 0;
      if not PeekNamedPipe(hRead, nil, 0, nil, @avail, nil) then
        Break;
      if avail = 0 then
        Break;
      rd := 0;
      if not ReadFile(hRead, buf[0], SizeOf(buf), rd, nil) then
        Break;
      if rd = 0 then
        Break;
      if Length(acc) < 512 * 1024 then
      begin
        SetLength(acc, Length(acc) + Integer(rd));
        Move(buf[0], acc[Length(acc) - Integer(rd) + 1], rd);
      end;
    until False;
  end;

begin
  Result := '';
  exitCode := -1;
  timedOut := False;
  errText := '';
  acc := '';

  FillChar(sa, SizeOf(sa), 0);
  sa.nLength := SizeOf(sa);
  sa.bInheritHandle := True;
  if not CreatePipe(@hRead, @hWrite, @sa, 8192) then
  begin
    errText := Format('创建管道失败（错误 %d）', [GetLastError]);
    Exit;
  end;
  try
    SetHandleInformation(hRead, HANDLE_FLAG_INHERIT, 0);

    FillChar(si, SizeOf(si), 0);
    si.cb := SizeOf(si);
    si.dwFlags := STARTF_USESTDHANDLES or STARTF_USESHOWWINDOW;
    si.wShowWindow := SW_HIDE;
    si.hStdInput := 0;
    si.hStdOutput := hWrite;
    si.hStdError := hWrite;

    wexe := UToWide(exe);
    if (args <> '') and (Pos(' ', exe) > 0) then
      cmd := '"' + wexe + '" ' + UToWide(args)
    else if args <> '' then
      cmd := wexe + ' ' + UToWide(args)
    else
      cmd := wexe;
    wdir := UToWide(workdir);

    FillChar(pi, SizeOf(pi), 0);
    if not CreateProcessW(PWideChar(wexe), PWideChar(cmd), nil, nil, True,
      CREATE_NO_WINDOW, nil, PWideChar(wdir), si, pi) then
    begin
      errText := Format('无法启动进程（错误 %d）', [GetLastError]);
      Exit;
    end;
    try
      CloseHandle(hWrite);
      hWrite := 0;
      startTick := GetTickCount;
      repeat
        avail := 0;
        if PeekNamedPipe(hRead, nil, 0, nil, @avail, nil) and (avail > 0) then
        begin
          rd := 0;
          if not ReadFile(hRead, buf[0], SizeOf(buf), rd, nil) then
            Break;
          if rd > 0 then
          begin
            if Length(acc) < 512 * 1024 then
            begin
              SetLength(acc, Length(acc) + Integer(rd));
              Move(buf[0], acc[Length(acc) - Integer(rd) + 1], rd);
            end;
          end;
        end
        else
        begin
          waitRes := WaitForSingleObject(pi.hProcess, 5);
          if waitRes = WAIT_OBJECT_0 then
          begin
            Drain;
            Break;
          end;
          if (timeoutSec > 0) and (GetTickCount - startTick > DWORD(timeoutSec * 1000)) then
          begin
            timedOut := True;
            TerminateProcess(pi.hProcess, 1);
            WaitForSingleObject(pi.hProcess, 3000);
            Break;
          end;
          Sleep(5);
        end;
      until False;

      GetExitCodeProcess(pi.hProcess, DWORD(exitCode));
    finally
      CloseHandle(pi.hThread);
      CloseHandle(pi.hProcess);
    end;
  finally
    if hWrite <> 0 then
      CloseHandle(hWrite);
    CloseHandle(hRead);
  end;

  Result := AnsiToUTF8(acc);
end;

function RunShellCommand(const command, workdir: string; timeoutSec: Integer;
  out timedOut: Boolean; out errText: string): string;
var
  code: Integer;
  comspec: string;
begin
  comspec := SysUtils.GetEnvironmentVariable('COMSPEC');
  if comspec = '' then
    comspec := 'cmd.exe';
  Result := RunCapture(comspec, '/c ' + command, workdir, timeoutSec, code, timedOut, errText);
  if (not timedOut) and (errText = '') and (code <> 0) then
    errText := Format('命令退出码 %d', [code]);
end;

function CscriptPath: string;
var
  root: string;
begin
  root := SysUtils.GetEnvironmentVariable('SystemRoot');
  if root = '' then
    root := 'C:\Windows';
  Result := PathJoin(PathJoin(root, 'System32'), 'cscript.exe');
  if not FileExistsU(Result) then
    Result := 'cscript.exe';
end;

function ReadRcDataResource(const name: string; out data: RawByteString): Boolean;
var
  hMod: THandle;
  hRes, hGlob: THandle;
  p: Pointer;
  sz: DWORD;
begin
  data := '';
  Result := False;
  hMod := GetModuleHandleW(nil);
  hRes := FindResourceW(hMod, PWideChar(WideString(name)), PWideChar(PtrUInt(10)));
  if hRes = 0 then
    Exit;                              // 1813：类型写成字符串就会走到这儿
  sz := SizeofResource(hMod, hRes);
  if sz = 0 then
    Exit;
  hGlob := LoadResource(hMod, hRes);
  if hGlob = 0 then
    Exit;
  p := LockResource(hGlob);
  if p = nil then
    Exit;
  SetLength(data, sz);
  Move(p^, data[1], sz);
  Result := True;
end;

// ---------------------------------------------------------------- 进程枚举

function SnapshotProcesses: TWinProcessArr;
var
  snap: THandle;
  pe: TProcessEntry32W;
  pmc: TProcessMemoryCounters;
  ph: THandle;
  wp: TWinProcess;
begin
  Result := nil;
  snap := CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if snap = INVALID_HANDLE_VALUE then
    Exit;
  try
    pe.dwSize := SizeOf(pe);
    if not Process32FirstW(snap, pe) then
      Exit;
    repeat
      wp.PID := pe.th32ProcessID;
      wp.ParentPID := pe.th32ParentProcessID;
      wp.Threads := pe.cntThreads;
      wp.WorkingSet := 0;
      wp.Name := WideToU(@pe.szExeFile[0]);
      ph := OpenProcessHandle(PROC_QUERY_INFORMATION or PROC_VM_READ, False, pe.th32ProcessID);
      if ph <> 0 then
      begin
        FillChar(pmc, SizeOf(pmc), 0);
        pmc.cb := SizeOf(pmc);
        if GetProcessMemoryInfo(ph, pmc, SizeOf(pmc)) then
          wp.WorkingSet := Int64(pmc.WorkingSetSize);
        CloseHandle(ph);
      end;
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := wp;
    until not Process32NextW(snap, pe);
  finally
    CloseHandle(snap);
  end;
end;

function ProcListText(const filter, sortBy: string; limit: Integer): string;
var
  list: TWinProcessArr;
  i, j, n, matched: Integer;
  tmp: TWinProcess;
  lowFilter, lowSort: string;
  sb: string;
begin
  list := SnapshotProcesses;
  n := Length(list);
  if n = 0 then
    Exit('（无法枚举进程）');
  lowFilter := LowerCase(TrimU(filter));
  lowSort := LowerCase(TrimU(sortBy));
  for i := 0 to n - 2 do
    for j := 0 to n - 2 - i do
    begin
      if lowSort = 'pid' then
      begin
        if list[j].PID > list[j + 1].PID then
        begin
          tmp := list[j];
          list[j] := list[j + 1];
          list[j + 1] := tmp;
        end;
      end
      else if lowSort = 'name' then
      begin
        if LowerCase(list[j].Name) > LowerCase(list[j + 1].Name) then
        begin
          tmp := list[j];
          list[j] := list[j + 1];
          list[j + 1] := tmp;
        end;
      end
      else if list[j].WorkingSet < list[j + 1].WorkingSet then
      begin
        tmp := list[j];
        list[j] := list[j + 1];
        list[j + 1] := tmp;
      end;
    end;

  if limit <= 0 then
    limit := 40;
  sb := Format('PID     父PID   线程  内存       进程（共 %d 个）'#10, [n]);
  matched := 0;
  for i := 0 to High(list) do
  begin
    if (lowFilter <> '') and (Pos(lowFilter, LowerCase(list[i].Name)) = 0) then
      Continue;
    sb := sb + Format('%-7d %-7d %-5d %-10s %s'#10,
      [list[i].PID, list[i].ParentPID, list[i].Threads,
       HumanBytes(list[i].WorkingSet), list[i].Name]);
    Inc(matched);
    if matched >= limit then
    begin
      sb := sb + Format('...(已到 %d 条上限)'#10, [limit]);
      Break;
    end;
  end;
  if matched = 0 then
    sb := sb + '（没有匹配的进程）'#10;
  Result := sb;
end;

// ---------------------------------------------------------------- 注册表

function RootKeyOf(const path: string; out rest: string): HKEY;
var
  p: Integer;
  head: string;
begin
  Result := 0;
  p := Pos('\', path);
  if p = 0 then
  begin
    head := UpperCase(path);
    rest := '';
  end
  else
  begin
    head := UpperCase(Copy(path, 1, p - 1));
    rest := Copy(path, p + 1, Length(path));
  end;
  if head = 'HKLM' then
    Result := HKEY_LOCAL_MACHINE
  else if head = 'HKCU' then
    Result := HKEY_CURRENT_USER
  else if head = 'HKCR' then
    Result := HKEY_CLASSES_ROOT
  else if head = 'HKU' then
    Result := HKEY_USERS
  else if head = 'HKCC' then
    Result := HKEY_CURRENT_CONFIG;
end;

function RegTypeName(t: DWORD): string;
begin
  case t of
    REG_SZ: Result := 'REG_SZ';
    REG_EXPAND_SZ: Result := 'REG_EXPAND_SZ';
    REG_BINARY: Result := 'REG_BINARY';
    REG_DWORD: Result := 'REG_DWORD';
    REG_MULTI_SZ: Result := 'REG_MULTI_SZ';
    REG_QWORD: Result := 'REG_QWORD';
  else
    Result := 'REG_' + IntToStr(t);
  end;
end;

function RegValueText(typ, cb: DWORD; data: PByte): string;
var
  s: string;
begin
  Result := '';
  case typ of
    REG_SZ, REG_EXPAND_SZ:
      Result := WideToU(PWideChar(data));
    REG_DWORD:
      if cb >= 4 then
        Result := IntToStr(PDWORD(data)^);
    REG_QWORD:
      if cb >= 8 then
        Result := IntToStr(PInt64(data)^);
    REG_MULTI_SZ:
      begin
        s := WideToU(PWideChar(data));
        Result := StringReplace(s, #0, ' | ', [rfReplaceAll]);
      end;
  else
    Result := Format('(%d 字节)', [cb]);
  end;
end;

procedure WriteRegKey(L: TStrings; h: HKEY; const keyLabel: string; depth, level: Integer);
var
  idx: DWORD;
  nameBuf: array[0..511] of WideChar;
  nameLen: DWORD;
  dataBuf: array[0..8191] of Byte;
  dataLen, typ: DWORD;
  sub: HKEY;
  valName: string;
  pad: string;
  subCount, valCount: DWORD;
begin
  pad := StringOfChar(' ', level * 2);
  subCount := 0;
  valCount := 0;
  RegQueryInfoKeyW(h, nil, nil, nil, @subCount, nil, nil, @valCount, nil, nil, nil, nil);
  L.Add(Format('%s[%s]  子键 %d / 值 %d', [pad, keyLabel, subCount, valCount]));

  idx := 0;
  while idx < 400 do
  begin
    nameLen := 511;
    dataLen := SizeOf(dataBuf);
    typ := 0;
    if RegEnumValueW(h, idx, @nameBuf[0], nameLen, nil, @typ, @dataBuf[0], @dataLen) <> ERROR_SUCCESS then
      Break;
    valName := WideToU(@nameBuf[0]);
    if valName = '' then
      valName := '(默认)';
    L.Add(Format('%s  %s = %s  [%s]', [pad, valName,
      RegValueText(typ, dataLen, @dataBuf[0]), RegTypeName(typ)]));
    Inc(idx);
  end;
  if idx >= 400 then
    L.Add(pad + '  ...(值过多，已截断)');

  if level >= depth then
    Exit;
  idx := 0;
  while idx < 200 do
  begin
    nameLen := 511;
    if RegEnumKeyExW(h, idx, @nameBuf[0], nameLen, nil, nil, nil, nil) <> ERROR_SUCCESS then
      Break;
    if RegOpenKeyExW(h, @nameBuf[0], 0, KEY_READ, @sub) = ERROR_SUCCESS then
    begin
      try
        WriteRegKey(L, sub, WideToU(@nameBuf[0]), depth, level + 1);
      finally
        RegCloseKey(sub);
      end;
    end;
    Inc(idx);
  end;
  if idx >= 200 then
    L.Add(pad + '  ...(子键过多，已截断)');
end;

function RegReadText(const path: string; depth: Integer; out err: string): string;
var
  root: HKEY;
  rest: string;
  h: HKEY;
  L: TStringList;
begin
  Result := '';
  err := '';
  if TrimU(path) = '' then
  begin
    err := 'path 不能为空';
    Exit;
  end;
  root := RootKeyOf(TrimU(path), rest);
  if root = 0 then
  begin
    err := '不认识的根键（可用 HKLM/HKCU/HKCR/HKU/HKCC）：' + path;
    Exit;
  end;
  if depth < 0 then
    depth := 0;
  if depth > 3 then
    depth := 3;
  h := 0;
  if rest = '' then
    h := root
  else if RegOpenKeyExW(root, PWideChar(UToWide(rest)), 0, KEY_READ, @h) <> ERROR_SUCCESS then
  begin
    err := '无法打开注册表键：' + path;
    Exit;
  end;
  L := TStringList.Create;
  try
    try
      WriteRegKey(L, h, TrimU(path), depth, 0);
    finally
      if h <> root then
        RegCloseKey(h);
    end;
    Result := L.Text;
  finally
    L.Free;
  end;
end;

// ---------------------------------------------------------------- 磁盘占用

function DriveTypeName(t: DWORD): string;
begin
  case t of
    DRIVE_FIXED: Result := '本地磁盘';
    DRIVE_REMOVABLE: Result := '可移动';
    DRIVE_REMOTE: Result := '网络';
    DRIVE_CDROM: Result := '光驱';
    DRIVE_RAMDISK: Result := '内存盘';
  else
    Result := '其它';
  end;
end;

function SumDir(const dir: string): Int64;
var
  e: TDirEntryArr;
  i: Integer;
begin
  Result := 0;
  e := ListDir(dir, False);
  for i := 0 to High(e) do
  begin
    if e[i].IsDir then
      Result := Result + SumDir(e[i].FullPath)
    else
      Result := Result + e[i].Size;
  end;
end;

function DiskUsageText(const path: string; out err: string): string;
var
  sb: string;
  drives: TStrArr;
  i, j: Integer;
  freeBytes, totalBytes, availBytes: Int64;
  e: TDirEntryArr;
  sizes: array of Int64;
  order: array of Integer;
  tmpI: Integer;
  used: Int64;
  rootPath: string;
begin
  Result := '';
  err := '';
  if TrimU(path) = '' then
  begin
    drives := LogicalDrives;
    sb := '盘符  类型      总容量      可用        已用%'#10;
    for i := 0 to High(drives) do
    begin
      rootPath := drives[i];
      totalBytes := 0;
      freeBytes := 0;
      availBytes := 0;
      if GetDiskFreeSpaceExW(PWideChar(UToWide(rootPath)), @availBytes, @totalBytes, @freeBytes) then
      begin
        used := totalBytes - freeBytes;
        if totalBytes > 0 then
          sb := sb + Format('%-5s %-9s %-11s %-11s %d%%'#10,
            [rootPath, DriveTypeName(GetDriveTypeW(PWideChar(UToWide(rootPath)))),
             HumanBytes(totalBytes), HumanBytes(freeBytes),
             Integer(used * 100 div totalBytes)])
        else
          sb := sb + Format('%-5s %-9s %s'#10,
            [rootPath, DriveTypeName(GetDriveTypeW(PWideChar(UToWide(rootPath)))), '（无介质）']);
      end
      else
        sb := sb + Format('%-5s %s（无法读取容量）'#10,
          [rootPath, DriveTypeName(GetDriveTypeW(PWideChar(UToWide(rootPath))))]);
    end;
    Result := sb;
    Exit;
  end;

  if not DirExistsU(path) then
  begin
    if FileExistsU(path) then
      Exit('文件 ' + path + ' 大小 ' + HumanBytes(FileSizeU(path)));
    err := '路径不存在：' + path;
    Exit;
  end;

  e := ListDir(path, False);
  SetLength(sizes, Length(e));
  for i := 0 to High(e) do
  begin
    if e[i].IsDir then
      sizes[i] := SumDir(e[i].FullPath)
    else
      sizes[i] := e[i].Size;
  end;
  SetLength(order, Length(e));
  for i := 0 to High(e) do
    order[i] := i;
  for i := 0 to High(order) - 1 do
    for j := 0 to High(order) - 1 - i do
      if sizes[order[j]] < sizes[order[j + 1]] then
      begin
        tmpI := order[j];
        order[j] := order[j + 1];
        order[j + 1] := tmpI;
      end;
  used := 0;
  for i := 0 to High(sizes) do
    used := used + sizes[i];
  sb := '目录 ' + path + ' 合计 ' + HumanBytes(used) + #10;
  for i := 0 to High(order) do
  begin
    if i >= 50 then
    begin
      sb := sb + '...(只列前 50 项)'#10;
      Break;
    end;
    if e[order[i]].IsDir then
      sb := sb + Format('D %-10s %s'#10, [HumanBytes(sizes[order[i]]), e[order[i]].Name])
    else
      sb := sb + Format('  %-10s %s'#10, [HumanBytes(sizes[order[i]]), e[order[i]].Name]);
  end;
  Result := sb;
end;

// ---------------------------------------------------------------- 浏览器

{ 从注册表 App Paths 取浏览器路径（Chrome / Edge 安装时都会写这一项）。
  32 位进程读 HKLM\SOFTWARE 会被重定向到 WOW6432Node，所以 64 位视图要显式打
  KEY_WOW64_64KEY；两种视图 + HKCU 都试一遍，覆盖「只给当前用户装」的情况。 }
function RegAppPathOf(const exeName: string): string;
const
  cBase = '\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\';
var
  buf: array[0..1023] of WideChar;

  function TryRoot(root: HKEY; access: DWORD; out found: string): Boolean;
  var
    k: HKEY;
    sz, typ: DWORD;
    n: Integer;
    w: string;
  begin
    Result := False;
    found := '';
    if RegOpenKeyExW(root, PWideChar(cBase + exeName), 0, access, k) <> 0 then
      Exit;
    try
      sz := SizeOf(buf);
      typ := 0;
      if RegQueryValueExW(k, nil, nil, @typ, @buf[0], @sz) <> 0 then
        Exit;
      if (typ <> REG_SZ) and (typ <> REG_EXPAND_SZ) then
        Exit;
    finally
      RegCloseKey(k);
    end;
    buf[High(buf)] := #0;
    n := 0;
    while (n <= High(buf)) and (buf[n] <> #0) do
      Inc(n);
    w := Trim(WideToU(PWideChar(@buf[0])));
    if (Length(w) > 1) and (w[1] = '"') and (w[Length(w)] = '"') then
      w := Copy(w, 2, Length(w) - 2);
    w := Trim(w);
    if (w = '') or (not FileExistsU(w)) then
      Exit;
    found := w;
    Result := True;
  end;

var
  r: string;
begin
  Result := '';
  if TryRoot(HKEY_LOCAL_MACHINE, KEY_READ or KEY_WOW64_64KEY, r) then
    Exit(r);
  if TryRoot(HKEY_LOCAL_MACHINE, KEY_READ, r) then
    Exit(r);
  if TryRoot(HKEY_CURRENT_USER, KEY_READ, r) then
    Exit(r);
end;

function FindBrowser: string;
var
  cands: TStringList;

  { 把「基准目录 + 相对路径」加进候选表；基准目录为空就跳过 }
  procedure Add(const base, rel: string);
  begin
    if Trim(base) = '' then
      Exit;
    cands.Add(PathJoin(base, rel));
  end;

  { 读注册表里的 ProgramFilesDir：这台机器的 %ProgramFiles% 曾经被某个安装器
    改成了 x86 目录，只信环境变量就会漏掉真正的 64 位 Program Files }
  function PFDir(const valueName: string; view: DWORD): string;
  var
    k: HKEY;
    buf: array[0..511] of WideChar;
    sz, typ: DWORD;
  begin
    Result := '';
    if RegOpenKeyExW(HKEY_LOCAL_MACHINE,
      '\SOFTWARE\Microsoft\Windows\CurrentVersion', 0,
      KEY_READ or view, k) <> 0 then
      Exit;
    try
      sz := SizeOf(buf);
      typ := 0;
      if RegQueryValueExW(k, PWideChar(valueName), nil, @typ, @buf[0], @sz) = 0 then
        if (typ = REG_SZ) or (typ = REG_EXPAND_SZ) then
        begin
          buf[High(buf)] := #0;
          Result := Trim(WideToU(PWideChar(@buf[0])));
        end;
    finally
      RegCloseKey(k);
    end;
  end;

var
  i: Integer;
  pf, pf86, local, sysdrive, rel: string;
begin
  Result := '';
  cands := TStringList.Create;
  try
    pf := SysUtils.GetEnvironmentVariable('ProgramFiles');
    pf86 := SysUtils.GetEnvironmentVariable('ProgramFiles(x86)');
    local := SysUtils.GetEnvironmentVariable('LOCALAPPDATA');
    sysdrive := SysUtils.GetEnvironmentVariable('SystemDrive');

    { Chrome：64 位目录优先，其次 x86，再是当前用户安装 }
    rel := 'Google\Chrome\Application\chrome.exe';
    Add(pf, rel);
    Add(PFDir('ProgramFilesDir', KEY_WOW64_64KEY), rel);
    Add(PathJoin(sysdrive, 'Program Files'), rel);
    Add(pf86, rel);
    Add(PFDir('ProgramFilesDir (x86)', 0), rel);
    Add(PathJoin(sysdrive, 'Program Files (x86)'), rel);
    Add(local, rel);

    { Chromium }
    rel := 'Chromium\Application\chrome.exe';
    Add(pf, rel);
    Add(PFDir('ProgramFilesDir', KEY_WOW64_64KEY), rel);
    Add(local, rel);

    { Edge 放最后：用户机器上多半两个都有，优先用 Chrome }
    rel := 'Microsoft\Edge\Application\msedge.exe';
    Add(pf86, rel);
    Add(PFDir('ProgramFilesDir (x86)', 0), rel);
    Add(PathJoin(sysdrive, 'Program Files (x86)'), rel);
    Add(pf, rel);
    Add(PFDir('ProgramFilesDir', KEY_WOW64_64KEY), rel);
    Add(PathJoin(sysdrive, 'Program Files'), rel);
    Add(local, rel);

    for i := 0 to cands.Count - 1 do
      if (cands[i] <> '') and FileExistsU(cands[i]) then
        Exit(cands[i]);

    { 安装位置实在不常见（装 D 盘等）：查注册表 App Paths }
    Result := RegAppPathOf('chrome.exe');
    if Result <> '' then
      Exit;
    Result := RegAppPathOf('msedge.exe');
    if Result <> '' then
      Exit;
    Result := RegAppPathOf('chromium.exe');
  finally
    cands.Free;
  end;
end;

// ---------------------------------------------------------------- 打开文件夹

{ shellapi 那个包不一定装了，这里按名字直接链 shell32（wxwintools 里其它
  Win32 调用也都是这么声明的）。返回 HINSTANCE，> 32 才算成功。 }
function ShellExecuteW(hWnd: THandle; lpOperation, lpFile, lpParameters,
  lpDirectory: PWideChar; nShowCmd: Integer): THandle;
  stdcall; external 'shell32' name 'ShellExecuteW';

function OpenFolderWin(const dir: string): Boolean;
const
  SW_SHOWNORMAL = 1;
var
  w: WideString;
begin
  Result := False;
  if (dir = '') or (not DirExistsU(dir)) then
    Exit;
  w := dir;
  Result := PtrInt(ShellExecuteW(0, 'open', PWideChar(w), nil, nil, SW_SHOWNORMAL)) > 32;
end;

function OpenUrlWin(const url: string): Boolean;
const
  SW_SHOWNORMAL = 1;
var
  w: WideString;
begin
  Result := False;
  if Trim(url) = '' then
    Exit;
  w := url;
  Result := PtrInt(ShellExecuteW(0, 'open', PWideChar(w), nil, nil, SW_SHOWNORMAL)) > 32;
end;

function RunHidden(const exePath, params: string): Boolean;
{ 直接 CreateProcess，不走 ShellExecute：
  ShellExecute 依赖文件关联，实测启动批次脚本时偶发「返回成功但脚本没跑」，
  更新脚本宁可多写几行，也要确定它真的起来了。
  批次脚本（.bat）必须交给命令解释器，路径里有空格/中文时外面套两层引号。 }
var
  si: TStartupInfoW;
  pi: TProcessInformation;
  line: WideString;
  ext, shell: string;
begin
  Result := False;
  if Trim(exePath) = '' then
    Exit;
  FillChar(si, SizeOf(si), 0);
  si.cb := SizeOf(si);
  si.dwFlags := STARTF_USESHOWWINDOW;
  si.wShowWindow := SW_HIDE;

  ext := LowerCase(ExtractFileExt(exePath));
  if ext = '.bat' then
  begin
    shell := SysUtils.GetEnvironmentVariable('COMSPEC');
    if shell = '' then
      shell := 'cmd.exe';
    line := '"' + shell + '" /c ""' + exePath + '""';
  end
  else if Trim(params) <> '' then
    line := '"' + exePath + '" ' + params
  else
    line := '"' + exePath + '"';
  UniqueString(line);

  Result := CreateProcessW(nil, PWideChar(line), nil, nil, False,
    CREATE_NO_WINDOW or NORMAL_PRIORITY_CLASS, nil, nil, @si, @pi);
  if Result then
  begin
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
  end;
end;

end.
