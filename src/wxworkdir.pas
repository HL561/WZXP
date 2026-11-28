unit wxworkdir;
{ 会话级工作目录的校验与目录浏览。
  只列目录、不读文件内容 —— 它是给界面选路径用的，不是翻文件的通道。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, Windows, wxutil;

const
  { 运行目录下给模型干活用的子目录名：默认工作目录 = <exe 所在目录>\WORK。
    单独开一个目录，模型写的文件就不会散在程序文件里，整个文件夹拷走也带着成果。 }
  cDefaultWorkDirName = 'WORK';

type
  TDirEntryView = record
    Name: string;
    Path: string;
  end;
  TDirEntryViewArr = array of TDirEntryView;

  TDirListing = record
    Path: string;
    Parent: string;
    IsDrive: Boolean;
    Dirs: TDirEntryViewArr;
    Error: string;
  end;

  TWorkDirView = record
    Session: string;
    WorkDir: string;
    IsDefault: Boolean;
    DefaultWorkDir: string;
    MemoDir: string;
    Recent: TStrArr;
  end;

{ 已存在且是目录 → 直接用；不存在 → 连带中间层建出来；
  指向文件或盘符不存在 → 报错。 }
function NormalizeWorkDir(const dir: string; out err: string): string;
{ path 为空时列出盘符 }
function ListDirs(const path: string): TDirListing;
function AbsPathU(const p: string): string;

implementation

// 自己声明一份：Windows 单元里 GetFullPathNameW 有两个重载（其中一个要 var 参数），
// 直接调用会被判成重载冲突。
function GetFullPathNameUW(lpFileName: PWideChar; nBufferLength: DWORD;
  lpBuffer: PWideChar; lpFilePart: Pointer): DWORD; stdcall;
  external 'kernel32' name 'GetFullPathNameW';

function AbsPathU(const p: string): string;
var
  buf: array[0..MAX_PATH] of WideChar;
  n: DWORD;
  w: WideString;
begin
  Result := p;
  if p = '' then
    Exit('');
  w := UToWide(p);
  n := GetFullPathNameUW(PWideChar(w), MAX_PATH, @buf[0], nil);
  if (n > 0) and (n < MAX_PATH) then
    Result := WideToU(@buf[0]);
  // 去掉尾部的 \（根目录保留）
  while (Length(Result) > 3) and (Result[Length(Result)] = '\') do
    SetLength(Result, Length(Result) - 1);
end;

function NormalizeWorkDir(const dir: string; out err: string): string;
var
  t, abs_: string;
begin
  Result := '';
  err := '';
  t := TrimU(dir);
  if t = '' then
  begin
    err := '目录不能为空';
    Exit;
  end;
  abs_ := AbsPathU(t);
  if abs_ = '' then
  begin
    err := '路径无效：' + t;
    Exit;
  end;
  if DirExistsU(abs_) then
    Exit(abs_);
  if FileExistsU(abs_) then
  begin
    err := '这不是目录：' + abs_;
    Exit;
  end;
  if not ForceDirectories(abs_) then
  begin
    err := '创建目录失败：' + abs_;
    Exit;
  end;
  Result := abs_;
end;

function ListDirs(const path: string): TDirListing;
var
  t, abs_, parent: string;
  names: TStrArr;
  i: Integer;
begin
  Result.Dirs := nil;
  Result.Path := '';
  Result.Parent := '';
  Result.IsDrive := False;
  Result.Error := '';
  t := TrimU(path);
  if t = '' then
  begin
    Result.IsDrive := True;
    names := LogicalDrives;
    SetLength(Result.Dirs, Length(names));
    for i := 0 to High(names) do
    begin
      Result.Dirs[i].Name := names[i];
      Result.Dirs[i].Path := names[i];
    end;
    Exit;
  end;
  abs_ := AbsPathU(t);
  Result.Path := abs_;
  if abs_ = '' then
  begin
    Result.Path := t;
    Result.Error := '路径无效：' + t;
    Exit;
  end;
  parent := ExtractFileDir(abs_);
  if (parent <> '') and (LowerCase(parent) <> LowerCase(abs_)) then
    Result.Parent := parent;
  if not DirExistsU(abs_) then
  begin
    Result.Error := '无法读取：目录不存在';
    Exit;
  end;
  names := SortedDirNames(abs_, True);
  SetLength(Result.Dirs, Length(names));
  for i := 0 to High(names) do
  begin
    Result.Dirs[i].Name := names[i];
    Result.Dirs[i].Path := PathJoin(abs_, names[i]);
  end;
end;

end.
