unit wxutil;
{ 公共工具：字符串、路径、文件、目录列举、短哈希、时间格式。
  公共小函数（shortDur / groupDigits / safeFileName /
  maskKey / shortHash / resolveDataDir ...）都收在这里。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, Windows, sha1, wxi18n;

type
  TStrArr = array of string;

  TDirEntry = record
    Name: string;
    FullPath: string;
    IsDir: Boolean;
    Size: Int64;
    Modified: TDateTime;
  end;

  TDirEntryArr = array of TDirEntry;

  { 计数表：map[string]int 的替代（有序 StringList + 二分查找） }
  TCountMap = class
  private
    FL: TStringList;
  public
    constructor Create;
    destructor Destroy; override;
    function Bump(const key: string): Integer;   // 计数 +1 并返回新值
    function Get(const key: string): Integer;
    function Total: Integer;
    procedure Clear;
  end;

function WideToU(const W: PWideChar): string;
function UToWide(const s: string): WideString;

// ---- 字符串 ----
function TrimU(const s: string): string;
function UTF8Len(const s: string): Integer;
function UTF8Cut(const s: string; MaxBytes: Integer): string;
function SplitStr(const s, sep: string): TStrArr;
function SplitLinesU(const s: string): TStrArr;
function JoinStr(const a: TStrArr; const sep: string): string;
function JoinList(L: TStrings; const sep: string): string;
function StartsWith(const s, pfx: string): Boolean;
function EndsWith(const s, sfx: string): Boolean;
function ReplaceStr(const s, from_, to_: string): string;
function LowerU(const s: string): string;
function BoolStr(b: Boolean): string;
function ParseBoolU(const s: string; def: Boolean): Boolean;
function PositiveInt(const s: string; def: Integer): Integer;
{ token 量级的显示写法与解析：设置页「上下文窗口」「对话 token 最大上限」
  是下拉选 300K / 1M 这种，存进配置的还是整数，两边靠这两个函数对齐。
  1K = 1000、1M = 1000000，和配置文件里手写的数字一一对应。 }
function TokenAmountText(n: Integer): string;
function ParseTokenAmount(const s: string; def: Integer): Integer;
{ 同上，但 '0' 是有效值（单轮 token 上限用它表示「不设」），不许回退 def }
function ParseCapAmount(const s: string; def: Integer): Integer;
function PadRightU(const s: string; n: Integer): string;

// ---- 标识 / 哈希 / 格式化 ----
function SafeFileName(const s: string): string;
function MaskKey(const k: string): string;
function ShortHash(const s: string): string;
function ShortDur(Seconds: Double): string;
function GroupDigits(n: Int64): string;
function NowStamp: string;
function NowISO: string;
function NewSessionID: string;
function NewToken(const Prefix: string): string;

// ---- 路径与文件 ----
function PathJoin(const a, b: string): string;
function ExeDir: string;
{ 「添加文件」：把路径列表接到输入框文本后面（每条一行、去重、跳过空项） }
function AppendFilePaths(const cur: string; const paths: TStrArr): string;
function EnsureDir(const dir: string): Boolean;
function FileExistsU(const p: string): Boolean;
function DirExistsU(const p: string): Boolean;
function ReadFileText(const p: string): string;
function WriteFileText(const p, s: string): Boolean;
function AppendFileText(const p, s: string): Boolean;
function RemoveFileU(const p: string): Boolean;
function RemoveDirIfEmpty(const p: string): Boolean;
function RemoveDirTree(const p: string): Boolean;
function FileSizeU(const p: string): Int64;
function TempPathU: string;
function LogicalDrives: TStrArr;
function ListDir(const dir: string; DirsOnly: Boolean): TDirEntryArr;
function SortedDirNames(const dir: string; DirsOnly: Boolean): TStrArr;
function ExpandHomePath(const p: string): string;

implementation

const
  BadFileNameChars = ['\', '/', ':', '*', '?', '"', '<', '>', '|'];

  { ---- Win32 直接声明，避免依赖单元里的记录布局差异 ---- }
type
  TFindDataW = record
    dwFileAttributes: DWORD;
    ftCreationTime: TFileTime;
    ftLastAccessTime: TFileTime;
    ftLastWriteTime: TFileTime;
    nFileSizeHigh: DWORD;
    nFileSizeLow: DWORD;
    dwReserved0: DWORD;
    dwReserved1: DWORD;
    cFileName: array[0..259] of WideChar;
    cAlternateFileName: array[0..13] of WideChar;
  end;

function FindFirstFileW(lpFileName: PWideChar; var lpFindFileData: TFindDataW): THandle;
  stdcall; external 'kernel32' name 'FindFirstFileW';
function FindNextFileW(hFindFile: THandle; var lpFindFileData: TFindDataW): BOOL;
  stdcall; external 'kernel32' name 'FindNextFileW';
function FindClose(hFindFile: THandle): BOOL; stdcall; external 'kernel32' name 'FindClose';

function WideToU(const W: PWideChar): string;
var
  n: Integer;
begin
  Result := '';
  if W = nil then
    Exit;
  n := WideCharToMultiByte(CP_UTF8, 0, W, -1, nil, 0, nil, nil);
  if n <= 1 then
    Exit;
  SetLength(Result, n);
  WideCharToMultiByte(CP_UTF8, 0, W, -1, PChar(Result), n, nil, nil);
  SetLength(Result, n - 1);
end;

function UToWide(const s: string): WideString;
var
  n: Integer;
begin
  Result := '';
  n := MultiByteToWideChar(CP_UTF8, 0, PChar(s), Length(s), nil, 0);
  if n <= 0 then
    Exit;
  SetLength(Result, n);
  MultiByteToWideChar(CP_UTF8, 0, PChar(s), Length(s), PWideChar(Result), n);
end;

// ------------------------------------------------------------------ 字符串

function TrimU(const s: string): string;
var
  a, b: Integer;
begin
  a := 1;
  b := Length(s);
  while (a <= b) and (s[a] <= ' ') do
    Inc(a);
  while (b >= a) and (s[b] <= ' ') do
    Dec(b);
  Result := Copy(s, a, b - a + 1);
end;

function UTF8Len(const s: string): Integer;
var
  i, n: Integer;
begin
  n := 0;
  i := 1;
  while i <= Length(s) do
  begin
    if (Ord(s[i]) and $C0) <> $80 then
      Inc(n);
    Inc(i);
  end;
  Result := n;
end;

function UTF8Cut(const s: string; MaxBytes: Integer): string;
var
  n, i: Integer;
begin
  if Length(s) <= MaxBytes then
    Exit(s);
  n := MaxBytes;
  // 不要切在多字节字符中间
  i := n;
  while (i > 0) and ((Ord(s[i + 1]) and $C0) = $80) do
    Dec(i);
  Result := Copy(s, 1, i);
end;

function SplitStr(const s, sep: string): TStrArr;
var
  p, start: Integer;
begin
  Result := nil;
  if sep = '' then
  begin
    SetLength(Result, 1);
    Result[0] := s;
    Exit;
  end;
  start := 1;
  while True do
  begin
    p := Pos(sep, s, start);
    if p = 0 then
      Break;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Copy(s, start, p - start);
    start := p + Length(sep);
  end;
  SetLength(Result, Length(Result) + 1);
  Result[High(Result)] := Copy(s, start, Length(s) - start + 1);
end;

function SplitLinesU(const s: string): TStrArr;
var
  i, start: Integer;
  c: Char;
begin
  Result := nil;
  start := 1;
  i := 1;
  while i <= Length(s) do
  begin
    c := s[i];
    if (c = #10) or (c = #13) then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Copy(s, start, i - start);
      if (c = #13) and (i < Length(s)) and (s[i + 1] = #10) then
        Inc(i);
      start := i + 1;
    end;
    Inc(i);
  end;
  if start <= Length(s) then
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Copy(s, start, Length(s) - start + 1);
  end;
end;

function JoinStr(const a: TStrArr; const sep: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(a) do
  begin
    if i > 0 then
      Result := Result + sep;
    Result := Result + a[i];
  end;
end;

function JoinList(L: TStrings; const sep: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to L.Count - 1 do
  begin
    if i > 0 then
      Result := Result + sep;
    Result := Result + L[i];
  end;
end;

function StartsWith(const s, pfx: string): Boolean;
begin
  Result := (Length(s) >= Length(pfx)) and (Copy(s, 1, Length(pfx)) = pfx);
end;

function EndsWith(const s, sfx: string): Boolean;
begin
  Result := (Length(s) >= Length(sfx)) and
    (Copy(s, Length(s) - Length(sfx) + 1, Length(sfx)) = sfx);
end;

function ReplaceStr(const s, from_, to_: string): string;
var
  p, start: Integer;
begin
  if from_ = '' then
    Exit(s);
  Result := '';
  start := 1;
  while True do
  begin
    p := Pos(from_, s, start);
    if p = 0 then
      Break;
    Result := Result + Copy(s, start, p - start) + to_;
    start := p + Length(from_);
  end;
  Result := Result + Copy(s, start, Length(s) - start + 1);
end;

function LowerU(const s: string): string;
begin
  Result := LowerCase(s);
end;

function BoolStr(b: Boolean): string;
begin
  if b then
    Result := 'true'
  else
    Result := 'false';
end;

function ParseBoolU(const s: string; def: Boolean): Boolean;
var
  t: string;
begin
  t := LowerCase(TrimU(s));
  if (t = 'true') or (t = '1') or (t = 'yes') or (t = 'on') then
    Result := True
  else if (t = 'false') or (t = '0') or (t = 'no') or (t = 'off') then
    Result := False
  else
    Result := def;
end;

function PositiveInt(const s: string; def: Integer): Integer;
var
  v: Integer;
begin
  if TryStrToInt(TrimU(s), v) and (v > 0) then
    Result := v
  else
    Result := def;
end;

{ 数值 → 下拉框里的写法。整 M 用 M、整 K 用 K，除不开的原样写数字，
  保证 Text 再解析回去还是原来那个值（131072 不会变成 '131K' 再读成 131000）。 }
function TokenAmountText(n: Integer): string;
begin
  if n <= 0 then
    Exit('');
  if n mod 1000000 = 0 then
    Result := IntToStr(n div 1000000) + 'M'
  else if n mod 1000 = 0 then
    Result := IntToStr(n div 1000) + 'K'
  else
    Result := IntToStr(n);
end;

{ '300K' / '1M' / '1000000' → 数值；解析不出来返回 def }
function ParseTokenAmount(const s: string; def: Integer): Integer;
var
  t: string;
  mult: Int64;
  v: Int64;
  i: Integer;
begin
  Result := def;
  t := UpperCase(TrimU(s));
  if t = '' then
    Exit;
  mult := 1;
  if t[Length(t)] = 'K' then
    mult := 1000
  else if t[Length(t)] = 'M' then
    mult := 1000000;
  if mult > 1 then
    Delete(t, Length(t), 1);
  if t = '' then
    Exit;
  for i := 1 to Length(t) do
    if not (t[i] in ['0'..'9']) then
      Exit;
  v := StrToInt64Def(t, 0) * mult;
  if (v <= 0) or (v > 2000000000) then
    Exit;
  Result := v;
end;

function ParseCapAmount(const s: string; def: Integer): Integer;
begin
  if TrimU(s) = '0' then
    Exit(0);
  Result := ParseTokenAmount(s, def);
end;

function PadRightU(const s: string; n: Integer): string;
var
  w: Integer;
begin
  w := UTF8Len(s);
  Result := s;
  while w < n do
  begin
    Result := Result + ' ';
    Inc(w);
  end;
end;

// ------------------------------------------------- 标识 / 哈希 / 格式化

function SafeFileName(const s: string): string;
var
  i: Integer;
  c: Char;
begin
  Result := '';
  for i := 1 to Length(s) do
  begin
    c := s[i];
    if (c in BadFileNameChars) or (Ord(c) < 32) then
      Result := Result + '_'
    else
      Result := Result + c;
  end;
  if Result = '' then
    Result := 'session';
end;

function MaskKey(const k: string): string;
var
  n: Integer;
begin
  n := Length(k);
  if n <= 8 then
    Exit('****');
  Result := Copy(k, 1, 4) + '****' + Copy(k, n - 3, 4);
end;

function ShortHash(const s: string): string;
var
  d: TSHA1Digest;
  i: Integer;
  src: string;
begin
  src := s;
  if Length(src) > 512 then
    src := Copy(src, 1, 512);
  d := SHA1String(src);
  Result := '';
  for i := 0 to 5 do
    Result := Result + LowerCase(IntToHex(d[i], 2));
end;

function ShortDur(Seconds: Double): string;
begin
  if Seconds < 60 then
    Result := FormatFloat('0', Seconds) + Tr(' 秒', 's')
  else if Seconds < 3600 then
    Result := FormatFloat('0', Seconds / 60) + Tr(' 分钟', ' min')
  else
    Result := FormatFloat('0.0', Seconds / 3600) + Tr(' 小时', ' h');
end;

function GroupDigits(n: Int64): string;
var
  s: string;
  i, c: Integer;
begin
  s := IntToStr(n);
  if n < 0 then
    s := IntToStr(-n);
  Result := '';
  c := 0;
  for i := Length(s) downto 1 do
  begin
    Result := s[i] + Result;
    Inc(c);
    if (c mod 3 = 0) and (i > 1) then
      Result := ',' + Result;
  end;
  if n < 0 then
    Result := '-' + Result;
end;

function NowStamp: string;
begin
  Result := FormatDateTime('yyyy-mm-dd hh:nn:ss', Now);
end;

function NowISO: string;
begin
  Result := FormatDateTime('yyyy-mm-dd"T"hh:nn:ss', Now);
end;

function NewSessionID: string;
begin
  Result := FormatDateTime('yyyymmdd-hhnnss', Now) + '-' +
    LowerCase(IntToHex(Random($10000), 4));
end;

function NewToken(const Prefix: string): string;
begin
  Result := Prefix + LowerCase(IntToHex(Random(MaxInt), 8));
end;

// ------------------------------------------------------------ 路径与文件

function PathJoin(const a, b: string): string;
begin
  if a = '' then
    Exit(b);
  if b = '' then
    Exit(a);
  if (a[Length(a)] = '\') or (a[Length(a)] = '/') then
    Result := a + b
  else
    Result := a + '\' + b;
end;

function ExeDir: string;
begin
  Result := ExtractFileDir(ParamStr(0));
end;

{ 「添加文件」按钮：把选中的路径接到输入框已有内容后面。
  每条一行、末尾带换行，用户接着写问题即可；重复路径（不分大小写）不再插一遍，
  免得点两次按钮出现两行同样的路径。空路径直接跳过。
  模型那边靠 read_file 读，所以只放路径，不加引号（加了反而把引号读进 path）。 }
function AppendFilePaths(const cur: string; const paths: TStrArr): string;
var
  i, j: Integer;
  p: string;
  known: TStrArr;
  dup: Boolean;

  procedure AddKnown(const s: string);
  begin
    SetLength(known, Length(known) + 1);
    known[High(known)] := s;
  end;

begin
  Result := cur;
  known := SplitLinesU(cur);
  for i := 0 to High(known) do
    known[i] := LowerU(TrimU(known[i]));
  if (Result <> '') and (Result[Length(Result)] <> #10) then
    Result := Result + LineEnding;
  for i := 0 to High(paths) do
  begin
    p := TrimU(paths[i]);
    if p = '' then
      Continue;
    dup := False;
    for j := 0 to High(known) do
      if known[j] = LowerU(p) then
      begin
        dup := True;
        Break;
      end;
    if dup then
      Continue;
    AddKnown(LowerU(p));
    Result := Result + p + LineEnding;
  end;
end;

function EnsureDir(const dir: string): Boolean;
begin
  Result := False;
  if dir = '' then
    Exit;
  if DirExistsU(dir) then
    Exit(True);
  Result := ForceDirectories(dir);
end;

function FileExistsU(const p: string): Boolean;
begin
  Result := (p <> '') and FileExists(p);
end;

function DirExistsU(const p: string): Boolean;
begin
  Result := (p <> '') and DirectoryExists(p);
end;

function ReadFileText(const p: string): string;
var
  fs: TFileStream;
  n: Int64;
begin
  Result := '';
  if not FileExistsU(p) then
    Exit;
  try
    fs := TFileStream.Create(p, fmOpenRead or fmShareDenyWrite);
    try
      n := fs.Size;
      SetLength(Result, n);
      if n > 0 then
        fs.ReadBuffer(Result[1], n);
    finally
      fs.Free;
    end;
  except
    Result := '';
  end;
end;

function WriteFileText(const p, s: string): Boolean;
var
  fs: TFileStream;
begin
  Result := False;
  if p = '' then
    Exit;
  try
    EnsureDir(ExtractFileDir(p));
    fs := TFileStream.Create(p, fmCreate);
    try
      if s <> '' then
        fs.WriteBuffer(s[1], Length(s));
      Result := True;
    finally
      fs.Free;
    end;
  except
    Result := False;
  end;
end;

function AppendFileText(const p, s: string): Boolean;
var
  fs: TFileStream;
begin
  Result := False;
  if p = '' then
    Exit;
  try
    EnsureDir(ExtractFileDir(p));
    if FileExistsU(p) then
      fs := TFileStream.Create(p, fmOpenReadWrite or fmShareDenyWrite)
    else
      fs := TFileStream.Create(p, fmCreate);
    try
      fs.Seek(0, soEnd);
      if s <> '' then
        fs.WriteBuffer(s[1], Length(s));
      Result := True;
    finally
      fs.Free;
    end;
  except
    Result := False;
  end;
end;

function RemoveFileU(const p: string): Boolean;
begin
  Result := False;
  if not FileExistsU(p) then
    Exit(True);
  try
    Result := SysUtils.DeleteFile(p);
  except
    Result := False;
  end;
end;

function RemoveDirIfEmpty(const p: string): Boolean;
begin
  Result := False;
  if not DirExistsU(p) then
    Exit(True);
  try
    Result := SysUtils.RemoveDir(p);
  except
    Result := False;
  end;
end;

function FileSizeU(const p: string): Int64;
var
  fs: TFileStream;
begin
  Result := 0;
  try
    fs := TFileStream.Create(p, fmOpenRead or fmShareDenyNone);
    try
      Result := fs.Size;
    finally
      fs.Free;
    end;
  except
    Result := 0;
  end;
end;

function TempPathU: string;
var
  buf: array[0..MAX_PATH] of Char;
begin
  buf[0] := #0;
  if GetTempPath(MAX_PATH, @buf[0]) > 0 then
    Result := StrPas(@buf[0])
  else
    Result := ExeDir;
  if Result <> '' then
    Result := IncludeTrailingPathDelimiter(Result);
end;

function LogicalDrives: TStrArr;
var
  mask: DWORD;
  i: Integer;
  buf: array[0..3] of Char;
begin
  Result := nil;
  mask := GetLogicalDrives;
  for i := 0 to 25 do
    if (mask and (DWORD(1) shl i)) <> 0 then
    begin
      buf[0] := Char(Ord('A') + i);
      buf[1] := ':';
      buf[2] := '\';
      buf[3] := #0;
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := StrPas(buf);
    end;
end;

function FileTimeToDT(const ft: TFileTime): TDateTime;
var
  st: TSystemTime;
  lft: TFileTime;
begin
  Result := 0;
  if (ft.dwLowDateTime = 0) and (ft.dwHighDateTime = 0) then
    Exit;
  if FileTimeToLocalFileTime(ft, lft) and FileTimeToSystemTime(lft, st) then
    Result := SystemTimeToDateTime(st);
end;

function ListDir(const dir: string; DirsOnly: Boolean): TDirEntryArr;
var
  h: THandle;
  fd: TFindDataW;
  mask: WideString;
  nm: string;
  idx: Integer;

  procedure Push(const AName: string; IsDir: Boolean; Size: Int64; Modf: TDateTime);
  begin
    SetLength(Result, Length(Result) + 1);
    idx := High(Result);
    Result[idx].Name := AName;
    if (dir <> '') and (dir[Length(dir)] = '\') then
      Result[idx].FullPath := dir + AName
    else
      Result[idx].FullPath := dir + '\' + AName;
    Result[idx].IsDir := IsDir;
    Result[idx].Size := Size;
    Result[idx].Modified := Modf;
  end;

begin
  Result := nil;
  if dir = '' then
    Exit;
  if (dir[Length(dir)] = '\') then
    mask := UToWide(dir + '*')
  else
    mask := UToWide(dir + '\*');
  h := FindFirstFileW(PWideChar(mask), fd);
  if h = INVALID_HANDLE_VALUE then
    Exit;
  try
    repeat
      nm := WideToU(@fd.cFileName[0]);
      if (nm = '.') or (nm = '..') then
        Continue;
      if DirsOnly and ((fd.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) = 0) then
        Continue;
      Push(nm,
        (fd.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) <> 0,
        (Int64(fd.nFileSizeHigh) shl 32) or fd.nFileSizeLow,
        FileTimeToDT(fd.ftLastWriteTime));
    until not FindNextFileW(h, fd);
  finally
    FindClose(h);
  end;
end;

function RemoveDirTree(const p: string): Boolean;
var
  e: TDirEntryArr;
  i: Integer;
begin
  Result := False;
  if (p = '') or (not DirExistsU(p)) then
    Exit(True);
  e := ListDir(p, False);
  for i := 0 to High(e) do
  begin
    if e[i].IsDir then
    begin
      if not RemoveDirTree(e[i].FullPath) then
        Exit;
    end
    else if not SysUtils.DeleteFile(e[i].FullPath) then
    begin
      // 只读文件先去掉属性再试一次
      SetFileAttributes(PChar(e[i].FullPath), FILE_ATTRIBUTE_NORMAL);
      if not SysUtils.DeleteFile(e[i].FullPath) then
        Exit;
    end;
  end;
  Result := SysUtils.RemoveDir(p);
end;

function CompareEntryName(Item1, Item2: Pointer): Integer;
var
  A, B: ^TDirEntry;
begin
  A := Item1;
  B := Item2;
  Result := CompareStr(LowerCase(A^.Name), LowerCase(B^.Name));
end;

function SortedDirNames(const dir: string; DirsOnly: Boolean): TStrArr;
var
  e: TDirEntryArr;
  i: Integer;
  L: TStringList;
begin
  Result := nil;
  e := ListDir(dir, DirsOnly);
  L := TStringList.Create;
  try
    for i := 0 to High(e) do
      L.AddObject(e[i].Name, TObject(PtrInt(Ord(e[i].IsDir))));
    L.CaseSensitive := False;
    L.Sort;
    SetLength(Result, L.Count);
    for i := 0 to L.Count - 1 do
      Result[i] := L[i];
  finally
    L.Free;
  end;
end;

function ExpandHomePath(const p: string): string;
begin
  Result := p;
  if StartsWith(p, '~') then
    Result := SysUtils.GetEnvironmentVariable('USERPROFILE') +
      Copy(p, 2, Length(p) - 1);
end;

// --------------------------------------------------------------- TCountMap

constructor TCountMap.Create;
begin
  inherited Create;
  FL := TStringList.Create;
  FL.Sorted := True;
  FL.Duplicates := dupAccept;
  FL.CaseSensitive := True;
end;

destructor TCountMap.Destroy;
begin
  FL.Free;
  inherited Destroy;
end;

function TCountMap.Bump(const key: string): Integer;
var
  i: Integer;
begin
  i := FL.IndexOf(key);
  if i < 0 then
  begin
    Result := 1;
    FL.AddObject(key, TObject(PtrInt(Result)));
  end
  else
  begin
    Result := Integer(PtrInt(FL.Objects[i])) + 1;
    FL.Objects[i] := TObject(PtrInt(Result));
  end;
end;

function TCountMap.Get(const key: string): Integer;
var
  i: Integer;
begin
  i := FL.IndexOf(key);
  if i < 0 then
    Result := 0
  else
    Result := Integer(PtrInt(FL.Objects[i]));
end;

function TCountMap.Total: Integer;
begin
  Result := FL.Count;
end;

procedure TCountMap.Clear;
begin
  FL.Clear;
end;

end.
