unit wxsingle;
{ 单实例守卫：同一个用户会话里只允许跑一个 WZXP。

  做法是最常见的「命名互斥体 + 找回旧窗口」：
   1. 启动时 CreateMutexW 建一个带固定名字的互斥体；
   2. 若 GetLastError 是 ERROR_ALREADY_EXISTS，说明已经有一个 WZXP 在跑；
   3. 那就顺着进程枚举找它那个主窗口（可见、有标题栏、有面积、标题非空，
      同进程有多个时取面积最大的那个），SW_RESTORE + SetForegroundWindow
      把它拎到最前面，然后自己直接退出。

  互斥体名字不加 Global\ 前缀 —— 无前缀默认就是「本会话」作用域，正好符合
  「每个登录用户一份」的语义，也避免多用户/远程桌面下互相挡住。
  进程退出时系统自动释放，不需要善后。

  两处细节值得留个记录：
   - 找窗口只能靠「进程 exe 路径」比对，不能靠窗口类名（LCL 的窗口类名随
     版本变），也不能靠标题（标题里带版本号，会跟着改）。先按完整路径比，
     找不到再退一步按文件名比（用户把 exe 拷到别处再双击也能拉回原窗口）。
   - 新进程此刻是前台进程，SetForegroundWindow 一般能成；万一被系统拦住，
     退一步 FlashWindow 闪任务栏按钮，不至于「点了没反应」。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

{ 返回 True：本进程是唯一实例，照常启动。
  返回 False：已有实例在跑，本函数已经把它恢复到前台，调用方应立刻退出。 }
function AcquireSingleInstance: Boolean;
{ 正常退出时调一下，语义清楚；不调也会在进程结束时由系统释放。 }
procedure ReleaseSingleInstance;
{ 旧实例缩到托盘时，新实例不能直接 ShowWindow 把它的 HWND 显示出来：
  LCL 的 Visible 标志还是 False，子控件（侧栏）显示不出来，关窗也会失效
  （Hide 发现"已经不可见"就不再真隐藏）。新实例给旧窗口投递这条注册消息，
  旧实例用自己的 LCL Show / RestoreFromTray 恢复，内部状态才一致。
  返回 0 表示注册失败，调用方需退回老办法。 }
function WzxRestoreMessage: Cardinal;

implementation

{$IFDEF MSWINDOWS}

uses
  SysUtils, Windows;

const
  // 名字里带版本后缀，将来要换语义（比如改成允许多开）可以换个名字重开一套。
  // 改名 WZXP 后**故意沿用**这个旧名：新旧两个 exe 共存时仍然互斥，
  // 免得两份进程同时写同一份配置文件。
  mutexName = 'WZX.SingleInstance.v1';

  PROCESS_QUERY_INFORMATION = $0400;
  PROCESS_VM_READ = $0010;
  WS_CAPTION = $00C00000;

  // 等旧实例把窗口建出来：最多 3 秒（它可能还在读配置、建窗体）
  findRetries = 20;
  findSleepMs = 150;

type
  TWndEnumProc = function(w: HWND; p: LPARAM): BOOL; stdcall;

  TRectW = record
    Left, Top, Right, Bottom: LongInt;
  end;

  TFindCtx = record
    WantPath: string;    // 本进程 exe 的完整路径（小写）
    WantName: string;    // 本进程 exe 的文件名（小写）
    Exact: HWND;         // 路径完全一致的候选窗口（可见优先）
    ExactArea: Int64;
    SameName: HWND;      // 只是文件名一致的候选窗口（退路）
    SameNameArea: Int64;
    { 关窗缩到托盘后主窗体是隐藏的（IsWindowVisible=False）。这类窗口仍带
      标题栏/标题/面积，单独的候选组兜底：可见的一个都没有时用它唤起，
      否则双击 exe 会找不到窗口、新进程静默退出，用户只能去点托盘。 }
    HiddenExact: HWND;
    HiddenSameName: HWND;
  end;
  PFindCtx = ^TFindCtx;

function CreateMutexW(lpMutexAttributes: PSecurityAttributes; bInitialOwner: BOOL;
  lpName: PWideChar): THandle; stdcall; external 'kernel32' name 'CreateMutexW';
function EnumWindows(lpEnumFunc: TWndEnumProc; lParam: LPARAM): BOOL;
  stdcall; external 'user32' name 'EnumWindows';
function GetWindowThreadProcessId(hWnd: HWND; lpdwProcessId: LPDWORD): DWORD;
  stdcall; external 'user32' name 'GetWindowThreadProcessId';
function GetWindowTextLengthW(hWnd: HWND): Integer;
  stdcall; external 'user32' name 'GetWindowTextLengthW';
function GetWindowLongW(hWnd: HWND; nIndex: Integer): LongInt;
  stdcall; external 'user32' name 'GetWindowLongW';
function GetWindowRect(hWnd: HWND; var r: TRectW): BOOL;
  stdcall; external 'user32' name 'GetWindowRect';
function IsIconic(hWnd: HWND): BOOL; stdcall; external 'user32' name 'IsIconic';
function IsWindowVisible(hWnd: HWND): BOOL;
  stdcall; external 'user32' name 'IsWindowVisible';
function ShowWindow(hWnd: HWND; nCmdShow: Integer): BOOL;
  stdcall; external 'user32' name 'ShowWindow';
function BringWindowToTop(hWnd: HWND): BOOL;
  stdcall; external 'user32' name 'BringWindowToTop';
function SetForegroundWindow(hWnd: HWND): BOOL;
  stdcall; external 'user32' name 'SetForegroundWindow';
function GetForegroundWindow: HWND; stdcall; external 'user32' name 'GetForegroundWindow';
function AttachThreadInput(idAttach, idAttachTo: DWORD; fAttach: BOOL): BOOL;
  stdcall; external 'user32' name 'AttachThreadInput';
function FlashWindow(hWnd: HWND; bInvert: BOOL): BOOL;
  stdcall; external 'user32' name 'FlashWindow';
function RegisterWindowMessageW(lpString: PWideChar): Cardinal;
  stdcall; external 'user32' name 'RegisterWindowMessageW';
function PostMessageW(hWnd: HWND; Msg: Cardinal; wParam: WPARAM;
  lParam: LPARAM): BOOL; stdcall; external 'user32' name 'PostMessageW';
function AllowSetForegroundWindow(dwProcessId: DWORD): BOOL;
  stdcall; external 'user32' name 'AllowSetForegroundWindow';
function GetCurrentThreadId: DWORD; stdcall; external 'kernel32' name 'GetCurrentThreadId';
function OpenProcess(dwDesiredAccess: DWORD; bInheritHandle: BOOL; dwProcessId: DWORD): THandle;
  stdcall; external 'kernel32' name 'OpenProcess';
function GetModuleFileNameExW(hProcess: THandle; hModule: HMODULE;
  lpFilename: PWideChar; nSize: DWORD): DWORD;
  stdcall; external 'psapi' name 'GetModuleFileNameExW';

var
  GMutex: THandle = 0;
  GRestoreMsg: Cardinal = 0;

function WzxRestoreMessage: Cardinal;
var
  ws: WideString;
begin
  if GRestoreMsg = 0 then
  begin
    ws := UTF8Decode('WZXP.RestoreWindow.v1');
    GRestoreMsg := RegisterWindowMessageW(PWideChar(ws));
  end;
  Result := GRestoreMsg;
end;

function WideU(const s: string): WideString;
begin
  Result := UTF8Decode(s);
end;

function LowerPath(const s: string): string;
begin
  Result := LowerCase(StringReplace(s, '/', '\', [rfReplaceAll]));
end;

{ 取某个 pid 的 exe 完整路径；拿不到返回空串（权限不够、进程已退出等） }
function ProcessExePath(pid: DWORD): string;
const
  bufChars = 1024;
var
  h: THandle;
  buf: array[0..bufChars - 1] of WideChar;
  n: DWORD;
  ws: UnicodeString;
begin
  Result := '';
  h := OpenProcess(PROCESS_QUERY_INFORMATION or PROCESS_VM_READ, False, pid);
  if h = 0 then
    Exit;
  try
    n := GetModuleFileNameExW(h, 0, @buf[0], bufChars);
    if (n > 0) and (n < bufChars) then
    begin
      SetLength(ws, n);
      Move(buf[0], ws[1], n * SizeOf(WideChar));
      Result := UTF8Encode(ws);
    end;
  finally
    CloseHandle(h);
  end;
end;

function EnumFind(w: HWND; p: LPARAM): BOOL; stdcall;
var
  ctx: PFindCtx;
  pid: DWORD;
  path: string;
  style: LongInt;
  r: TRectW;
  area: Int64;
  visible: Boolean;
begin
  Result := True;                      // 继续枚举
  ctx := PFindCtx(PtrInt(p));
  { 隐藏窗口不再直接丢弃：关窗缩到托盘后主窗体就是隐藏的。用一个单独的变量
    记住它是否可见，下面分别放进可见候选 / 隐藏候选。 }
  visible := IsWindowVisible(w);
  { 注意：这里不能拿 GW_OWNER = 0 当"主窗口"的判据。LCL 把 Application 的
    隐藏消息窗设成了主窗体的 owner，主窗口自己反而有 owner。改成按外形认：
    有标题栏（WS_CAPTION）、有实际面积、有标题。 }
  style := GetWindowLongW(w, GWL_STYLE);
  if (style and WS_CAPTION) = 0 then
    Exit;
  if GetWindowTextLengthW(w) = 0 then
    Exit;
  if not GetWindowRect(w, r) then
    Exit;
  area := Int64(r.Right - r.Left) * Int64(r.Bottom - r.Top);
  if (r.Right - r.Left < 80) or (r.Bottom - r.Top < 40) then
    Exit;                              // LCL 那些 0×0 的辅助窗

  pid := 0;
  GetWindowThreadProcessId(w, @pid);
  if (pid = 0) or (pid = GetCurrentProcessId) then
    Exit;
  path := LowerPath(ProcessExePath(pid));
  if path = '' then
    Exit;

  { 同一进程可能有主窗口、模态对话框、以及缩到托盘的隐藏主窗体。
    可见的写可见候选、隐藏的写隐藏候选，各自挑面积最大的那个。 }
  if visible then
  begin
    if path = ctx^.WantPath then
    begin
      if area > ctx^.ExactArea then
      begin
        ctx^.Exact := w;
        ctx^.ExactArea := area;
      end;
    end
    else if ExtractFileName(path) = ctx^.WantName then
    begin
      if area > ctx^.SameNameArea then
      begin
        ctx^.SameName := w;
        ctx^.SameNameArea := area;
      end;
    end;
  end
  else
  begin
    if path = ctx^.WantPath then
      ctx^.HiddenExact := w
    else if ExtractFileName(path) = ctx^.WantName then
      ctx^.HiddenSameName := w;
  end;
end;

function FindInstanceWindow: HWND;
var
  ctx: TFindCtx;
  exe: string;
begin
  Result := 0;
  exe := LowerPath(ExpandFileName(ParamStr(0)));
  ctx.WantPath := exe;
  ctx.WantName := ExtractFileName(exe);
  ctx.Exact := 0;
  ctx.ExactArea := 0;
  ctx.SameName := 0;
  ctx.SameNameArea := 0;
  ctx.HiddenExact := 0;
  ctx.HiddenSameName := 0;
  EnumWindows(@EnumFind, LPARAM(PtrInt(@ctx)));
  { 可见窗口优先；都没有再看隐藏的（缩到托盘的主窗体） }
  if ctx.Exact <> 0 then
    Result := ctx.Exact
  else if ctx.SameName <> 0 then
    Result := ctx.SameName
  else if ctx.HiddenExact <> 0 then
    Result := ctx.HiddenExact
  else
    Result := ctx.HiddenSameName;
end;

{ 把已有窗口弄到最前。正常路径是 SetForegroundWindow；被系统拒绝时先
  AttachThreadInput 到当前前台线程再试（绕开前台锁），还不行就闪任务栏。
  隐藏/最小化窗口必须先让旧实例自己恢复：直接 ShowWindow 只改 HWND，
  LCL 的 Visible 还是 False，侧栏展开不了、关窗也关不掉。 }
procedure ActivateWindow(h: HWND);
var
  fg, fgThread, myThread, pid: DWORD;
  ok: Boolean;
  mid: Cardinal;
begin
  if IsIconic(h) or (not IsWindowVisible(h)) then
  begin
    mid := WzxRestoreMessage;
    pid := 0;
    GetWindowThreadProcessId(h, @pid);
    if pid <> 0 then
      AllowSetForegroundWindow(pid);   // 允许旧实例随后 SetForegroundWindow
    { 投递成功就交给旧实例的 RestoreFromTray 走 LCL Show，别碰它的 HWND }
    if (mid <> 0) and PostMessageW(h, mid, 0, 0) then
      Exit;
  end;

  if IsIconic(h) then
    ShowWindow(h, SW_RESTORE)
  else if not IsWindowVisible(h) then
    ShowWindow(h, SW_SHOW)   // 消息投递失败时的兜底
  else
    ShowWindow(h, SW_SHOWNORMAL);
  BringWindowToTop(h);

  if GetForegroundWindow = h then
    Exit;

  fg := GetWindowThreadProcessId(GetForegroundWindow, nil);
  myThread := GetCurrentThreadId;
  fgThread := fg;
  ok := False;
  if (fgThread <> 0) and (fgThread <> myThread) then
    AttachThreadInput(myThread, fgThread, True);
  try
    ok := SetForegroundWindow(h);
  finally
    if (fgThread <> 0) and (fgThread <> myThread) then
      AttachThreadInput(myThread, fgThread, False);
  end;

  if not ok then
    FlashWindow(h, True);
end;

function AcquireSingleInstance: Boolean;
var
  wname: WideString;
  i: Integer;
  h: HWND;
begin
  Result := True;
  if GMutex <> 0 then
    Exit;
  wname := WideU(mutexName);
  { bInitialOwner 给 False：这个互斥体只当"存在性标记"用，我们并不去 WaitForSingleObject。
    不持有所有权，就不存在"忘了 ReleaseMutex 留下 abandoned"这种事，句柄一关就走人。 }
  GMutex := CreateMutexW(nil, False, PWideChar(wname));
  if GMutex = 0 then
    Exit;                              // 建不出来就别拦，宁可多开也别开不了
  if GetLastError <> ERROR_ALREADY_EXISTS then
    Exit;                              // 我们是第一个

  // 已有一个在跑：关掉自己这份句柄，把旧窗口捞出来
  CloseHandle(GMutex);
  GMutex := 0;
  h := 0;
  for i := 1 to findRetries do
  begin
    h := FindInstanceWindow;
    if h <> 0 then
      Break;
    Sleep(findSleepMs);
  end;
  if h <> 0 then
    ActivateWindow(h);
  Result := False;
end;

procedure ReleaseSingleInstance;
begin
  if GMutex <> 0 then
  begin
    CloseHandle(GMutex);
    GMutex := 0;
  end;
end;

{$ELSE}

function AcquireSingleInstance: Boolean;
begin
  Result := True;                      // 非 Windows 平台不拦（本项目只发 Windows）
end;

procedure ReleaseSingleInstance;
begin
end;

function WzxRestoreMessage: Cardinal;
begin
  Result := 0;                         // Unix 没有单实例守卫，用不到
end;

{$ENDIF}

end.
