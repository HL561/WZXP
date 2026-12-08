unit wxtools;
{ 工具层。
   内置：shell / vbs / ps / python / node / read_file / write_file / list_dir /
         proc_list / reg_read / disk_usage / browser_* / use_skill / memory_* / memo_*
   vbs、ps、python、node 都是「本机实测到才注册」—— 系统里没有解释器就不摆这个工具，
   否则模型一调只会拿到「不是内部或外部命令」，白烧一轮。
   外部：mcp__<server>__<tool>（由 wxmcp 提供）
   每个会话有自己的一份 Registry（Clone），只共享记忆/技能/MCP/环境这些进程级资源。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, SyncObjs, fpjson, wxutil, wxjson, wxtypes, wxmemory, wxmemo,
  wxskills, wxwintools, wxsysenv, wxmcp, wxi18n;

const
  maxMemoToolOutput = 30000;

type
  TToolInfo = record
    Name: string;
    Description: string;
    ReadOnly: Boolean;
  end;
  TToolInfoArr = array of TToolInfo;

  TRegistry = class
  private
    FLock: TCriticalSection;
    FWorkDir: string;
    FReadOnly: Boolean;
    FMem: TMemoryStore;
    FSkills: TSkillStore;
    FMCP: TMCPManager;
    FMemo: TMemoStore;
    FEnv: TSystemEnv;
    FPendImages: TStrArr;
    { 与 FPendImages 一一对应的来源（'screenshot' / 'read_image'）：
      界面要不要把这张图摆进对话区，由用户的两个开关决定，
      而开关是按工具分的，所以来源必须跟着图一起传出去。 }
    FPendKinds: TStrArr;
    { 「只给用户看」的图片：show_image 用它。跟 FPendImages 分开 ——
      那些是喂给模型看的，这些只画在对话区，不进上下文。 }
    FPendShow: TStrArr;
    function HasVBS: Boolean;
    function HasPS: Boolean;
    function HasPy: Boolean;
    function HasNode: Boolean;
    function MemoStore: TMemoStore;
    function ExecShell(const argsJSON: string; out err: string): string;
    function ExecVBS(const argsJSON: string; out err: string): string;
    function ExecPS(const argsJSON: string; out err: string): string;
    function ExecInterp(const kind, argsJSON: string; out err: string): string;
    function InterpDesc(const kind: string): string;
    function ReadFileTool(const argsJSON: string; out err: string): string;
    function WriteFileTool(const argsJSON: string; out err: string): string;
    function ListDirTool(const argsJSON: string; out err: string): string;
    function ProcListTool(const argsJSON: string; out err: string): string;
    function RegReadTool(const argsJSON: string; out err: string): string;
    function DiskUsageTool(const argsJSON: string; out err: string): string;
    function UseSkillTool(const argsJSON: string; out err: string): string;
    function MemoryAddTool(const argsJSON: string; out err: string): string;
    function MemoryListTool(out err: string): string;
    function MemoryDeleteTool(const argsJSON: string; out err: string): string;
    function MemoAddTool(const argsJSON: string; out err: string): string;
    function MemoListTool(const argsJSON: string; out err: string): string;
    function MemoDeleteTool(const argsJSON: string; out err: string): string;
    function ScreenshotTool(const argsJSON: string; out err: string): string;
    function ReadImageTool(const argsJSON: string; out err: string): string;
    { 上面两个工具把「要给模型看的图」攒在这里，由 agent 取走后挂到消息上。
      工具返回值只能是字符串，装不下图片；走 tool 消息塞 data URI 又会
      破坏 OpenAI 协议（tool 角色的 content 必须是纯文本）。所以另开一条道：
      agent 在工具结果之后补一条带图的 user 消息，模型下一步就看到了。 }
    procedure PendImage(const path: string; const kind: string);
    function ShowImageTool(const argsJSON: string; out err: string): string;
    procedure PendShowImage(const path: string);
  public
    constructor Create;
    destructor Destroy; override;
    property WorkDir: string read FWorkDir write FWorkDir;
    property Mem: TMemoryStore read FMem write FMem;
    property Skills: TSkillStore read FSkills write FSkills;
    property MCP: TMCPManager read FMCP write FMCP;
    property Memo: TMemoStore read FMemo write FMemo;
    property Env: TSystemEnv read FEnv write FEnv;

    procedure SetReadOnly(b: Boolean);
    function IsReadOnly: Boolean;
    function GetWorkDir: string;
    procedure SetWorkDirSafe(const d: string);
    { 取走待发图片（取完即清空）。没有就返回空数组。 }
    function TakePendingImages: TStrArr;
    { 同上，顺带把每张图的来源带出来（顺序与返回值一致） }
    function TakePendingImagesEx(out kinds: TStrArr): TStrArr;
    { 取走 show_image 攒下的、只给用户看的图片 }
    function TakeShownImages: TStrArr;
    function Clone(const aWorkDir: string): TRegistry;

    function Defs: TJSONArray;
    function Infos: TToolInfoArr;
    function IsReadOnlyTool(const name: string): Boolean;
    function Execute(const name, argsJSON: string; out err: string): string;
    function ToolNames: TStrArr;
  end;

implementation

uses
  wxbrowser, wxvision;

constructor TRegistry.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FWorkDir := '';
  FReadOnly := False;
  FMem := nil;
  FSkills := nil;
  FMCP := nil;
  FMemo := nil;
end;

destructor TRegistry.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

procedure TRegistry.SetReadOnly(b: Boolean);
begin
  FLock.Enter;
  try
    FReadOnly := b;
  finally
    FLock.Leave;
  end;
end;

function TRegistry.IsReadOnly: Boolean;
begin
  FLock.Enter;
  try
    Result := FReadOnly;
  finally
    FLock.Leave;
  end;
end;

function TRegistry.GetWorkDir: string;
begin
  FLock.Enter;
  try
    Result := FWorkDir;
  finally
    FLock.Leave;
  end;
  if Result = '' then
    Result := SysUtils.GetCurrentDir;
end;

procedure TRegistry.SetWorkDirSafe(const d: string);
begin
  FLock.Enter;
  try
    FWorkDir := d;
  finally
    FLock.Leave;
  end;
end;

function TRegistry.Clone(const aWorkDir: string): TRegistry;
begin
  Result := TRegistry.Create;
  Result.FWorkDir := aWorkDir;
  Result.FReadOnly := IsReadOnly;
  Result.FMem := FMem;
  Result.FSkills := FSkills;
  Result.FMCP := FMCP;
  Result.FEnv := FEnv;
  Result.FMemo := nil;
end;

function TRegistry.MemoStore: TMemoStore;
begin
  Result := FMemo;
end;

function TRegistry.HasVBS: Boolean;
begin
  Result := (FEnv.Caps.CScript) or (FEnv.Version = '');
end;

function TRegistry.HasPS: Boolean;
begin
  Result := FEnv.Caps.PowerShell;
end;

{ Python / Node 的可用性以启动时实测的 TSystemEnv 为准：PATH、注册表、运行目录
  四路都试过。只有「真的拿到了 exe 路径」才算可用 —— 光有一个版本号字符串没法执行 }
function TRegistry.HasPy: Boolean;
begin
  Result := FEnv.Caps.Python and (FEnv.Caps.PythonPath <> '');
end;

function TRegistry.HasNode: Boolean;
begin
  Result := FEnv.Caps.Node and (FEnv.Caps.NodePath <> '');
end;

{ 工具描述里带上实测到的解释器路径与版本：模型据此判断能不能用，也不用猜命令名 }
function TRegistry.InterpDesc(const kind: string): string;
var
  exe, ver: string;
begin
  if kind = 'node' then
  begin
    exe := FEnv.Caps.NodePath;
    ver := FEnv.Caps.NodeVersion;
  end
  else
  begin
    exe := FEnv.Caps.PythonPath;
    ver := FEnv.Caps.PythonVersion;
  end;
  Result := '本机' + DepTitle(kind);
  if ver <> '' then
    Result := Result + ' ' + ver;
  if exe <> '' then
    Result := Result + '（' + exe + '）';
end;

// ------------------------------------------------------------------ 工具定义

function MakeTool(const name, desc, params: string): TJSONObject;
var
  fn: TJSONObject;
  pd: TJSONData;
begin
  Result := TJSONObject.Create;
  Result.Add('type', 'function');
  fn := TJSONObject.Create;
  fn.Add('name', name);
  fn.Add('description', desc);
  pd := JSONTryParse(params);
  if pd = nil then
  begin
    pd := TJSONObject.Create;
    TJSONObject(pd).Add('type', 'object');
  end;
  fn.Add('parameters', pd);
  Result.Add('function', fn);
end;

function TRegistry.Defs: TJSONArray;
var
  ms: string;
begin
  Result := TJSONArray.Create;
  Result.Add(MakeTool('shell',
    '在当前 Windows 机器上执行 DOS 命令（cmd.exe /c）。适用于 dir、type、copy、del、ren、tasklist、systeminfo、ipconfig、net、reg 等系统操作。' +
    '注意这是 cmd 语法：用 & 或 && 串联命令、用 > 重定向、用 | 管道；不支持 bash 的 $() 与单引号。',
    '{"type":"object","properties":{"command":{"type":"string","description":"要执行的 DOS 命令"}},"required":["command"]}'));
  if HasVBS then
    Result.Add(MakeTool('vbs',
      '执行 VBScript 脚本并返回输出。用于 DOS 做不到的事：MsgBox 弹窗、WMI 查询硬件/系统信息、创建快捷方式、操作注册表与文件、启动程序等。' +
      '脚本会以 cscript //nologo //E:vbscript 运行，支持中文（内部按 UTF-16 保存）。',
      '{"type":"object","properties":{"script":{"type":"string","description":"完整 VBScript 源码"},"args":{"type":"string","description":"可选的命令行参数（空格分隔）"}},"required":["script"]}'));
  if HasPS then
    Result.Add(MakeTool('ps',
      '执行 PowerShell 脚本并返回输出（powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File）。' +
      '适合解析 JSON/XML、结构化数据处理、复杂条件判断；简单文件与进程操作优先用 shell。脚本以 UTF-8 保存，可用中文。',
      '{"type":"object","properties":{"script":{"type":"string","description":"完整 PowerShell 脚本源码"},"args":{"type":"string","description":"可选的命令行参数（空格分隔）"}},"required":["script"]}'));
  { 只有实测到 Python / Node.js 才注册这两个工具：没装的时候摆个「python」按钮，
    模型一调就是「不是内部或外部命令」，白白浪费一轮 }
  if HasPy then
    Result.Add(MakeTool('python',
      '用本机的 ' + InterpDesc('python') + ' 执行 Python 代码并返回输出。' +
      '适合数据处理、JSON/CSV/正则、批量改文件、算法计算、调用标准库或已装的第三方库。' +
      'code 会写成临时 .py 按 UTF-8 执行，工作目录即本会话工作目录；stdout 与 stderr 一并返回。' +
      '用 file 可以直接跑磁盘上已有的脚本（此时 code 留空）。',
      '{"type":"object","properties":{' +
      '"code":{"type":"string","description":"完整 Python 源码；用 file 时留空"},' +
      '"file":{"type":"string","description":"可选。要执行的 .py 路径，相对路径按工作目录解析"},' +
      '"args":{"type":"string","description":"可选。传给脚本的命令行参数（空格分隔）"}},"required":[]}'));
  if HasNode then
    Result.Add(MakeTool('node',
      '用本机的 ' + InterpDesc('node') + ' 执行 Node.js 脚本并返回输出。' +
      '适合跑 JavaScript 小工具、JSON 处理、爬取已下载页面、调用本地 npm 包。' +
      'code 会写成临时 .js 按 UTF-8 执行，工作目录即本会话工作目录；stdout 与 stderr 一并返回。' +
      '用 file 可以直接跑已有的 .js（此时 code 留空）。',
      '{"type":"object","properties":{' +
      '"code":{"type":"string","description":"完整 JavaScript 源码；用 file 时留空"},' +
      '"file":{"type":"string","description":"可选。要执行的 .js 路径，相对路径按工作目录解析"},' +
      '"args":{"type":"string","description":"可选。传给脚本的命令行参数（空格分隔）"}},"required":[]}'));
  Result.Add(MakeTool('read_file',
    Tr('读取文本文件内容，支持按行偏移与行数限制。中文 GBK 文件会自动转成 UTF-8。只能读文本：图片请用 read_image，二进制文件会被拒绝。',
      'Read a text file, with line offset and limit. GBK Chinese files are converted to UTF-8 automatically. Text only: use read_image for pictures, binary files are refused.'),
    '{"type":"object","properties":{"path":{"type":"string","description":"文件路径"},"offset":{"type":"integer","description":"从第几行开始（0 基，默认 0）"},"limit":{"type":"integer","description":"最多返回多少行（默认 2000）"}},"required":["path"]}'));
  Result.Add(MakeTool('write_file',
    '写入文本文件（覆盖）。内容以 UTF-8 保存。',
    '{"type":"object","properties":{"path":{"type":"string","description":"文件路径"},"content":{"type":"string","description":"完整内容"}},"required":["path","content"]}'));
  Result.Add(MakeTool('list_dir',
    '列出目录中的文件与子目录（名称、大小、修改时间）。',
    '{"type":"object","properties":{"path":{"type":"string","description":"目录路径，默认当前目录"}}}'));
  Result.Add(MakeTool('proc_list',
    '直接枚举本机进程（Win32 API，不经过 tasklist/cmd）。按内存降序返回 PID、父 PID、线程数、工作集、名称。',
    '{"type":"object","properties":{"filter":{"type":"string","description":"按进程名子串过滤，如 chrome"},"limit":{"type":"integer","description":"最多返回多少条，默认 40"},"sortBy":{"type":"string","description":"mem（默认，按内存降序）/ pid / name"}}}'));
  Result.Add(MakeTool('reg_read',
    '读取注册表键并列出它的值与子键（Win32 API，不经过 reg.exe）。路径示例：HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion。',
    '{"type":"object","properties":{"path":{"type":"string","description":"注册表路径，根键可用 HKLM/HKCU/HKCR/HKU/HKCC"},"depth":{"type":"integer","description":"展开子键的层数，0（默认）只列当前层，最多 3"}},"required":["path"]}'));
  Result.Add(MakeTool('disk_usage',
    '看磁盘占用。不给 path 时列出所有盘符的容量/可用/已用百分比；给 path 时递归统计该目录，按子项大小从大到小列出。',
    '{"type":"object","properties":{"path":{"type":"string","description":"可选。目录或文件路径；留空则列所有盘符"}}}'));

  { 视觉工具只在「开关打开 + 当前模型不是明确不支持看图」时才注册。
    模型换回来之后 Defs 每步重新生成，工具自己就回来了，不用重启。 }
  { 给用户看的图：跟「模型能不能看图」无关 —— 模型可能跑个脚本画了张图、
    导出了张扫描件，只要想把结果摆给用户看就该能用。 }
  Result.Add(MakeTool('show_image',
    Tr('把本机图片显示给用户看（对话区里以缩略图出现，点开是原图）。' +
       '一次可以给多张：paths 传数组，或 path 传单个（两个都给就按顺序一起显示）。' +
       '这只是给你和用户之间的展示，不会把图片塞进你自己的上下文；' +
       '要让自己也能看到图请用 read_image。' +
       '常用于：脚本画出的图表、生成/导出的图片、需要指给用户看的结果。',
       'Show local images to the user (thumbnails in the conversation; click opens the original). ' +
       'Several at once: pass an array in paths, or a single one in path (both are shown, in order). ' +
       'This is display-only and does not add the images to your own context - use read_image ' +
       'if you need to see them yourself. Handy for charts produced by a script, exported images, ' +
       'or any result you want the user to look at.'),
    '{"type":"object","properties":{' +
    '"paths":{"type":"array","items":{"type":"string"},' +
    '"description":"图片文件路径数组（可相对工作目录），png / jpg / jpeg / gif / bmp；一次最多 12 张"},' +
    '"path":{"type":"string","description":"单张图片路径；和 paths 同时给时一起显示"},' +
    '"caption":{"type":"string","description":"可选。一句话说明这些图是什么，会跟在缩略图后面显示"}},"required":[]}'));

  if VisionUsable then
  begin
    Result.Add(MakeTool('screenshot',
      Tr('截屏并直接把图片交给你看（不是只存个文件）。' +
         'mode=screen 截整个屏幕（多显示器为整块虚拟屏）；' +
         'mode=window 按标题片段截某个窗口（被别的窗口挡住也能截到）；' +
         'mode=region 截屏幕上的一块矩形，用 region 传 "x,y,w,h"。' +
         '整屏和 region 用的都是屏幕的真实像素坐标，和整屏截图一一对应' +
         '（高分屏缩放下也是真实像素，不是缩放后的逻辑坐标）。' +
         '截完图会自动附到下一轮对话里，不需要再调用一次读图工具；' +
         '图片会按上限自动压缩，大屏截图也不会撑爆上下文。',
         'Take a screenshot and hand the image to you (not just save a file). ' +
         'mode=screen captures the whole desktop (all monitors as one virtual screen); ' +
         'mode=window captures a window by title fragment, even if it is covered; ' +
         'mode=region captures a rectangle given as "x,y,w,h". ' +
         'Screen and region coordinates are real screen pixels matching the full screenshot ' +
         '(not DPI-scaled logical units). ' +
         'The image is attached to your next turn automatically - do not call an image-reading tool afterwards. ' +
         'Images are compressed to fit the size limit.'),
      '{"type":"object","properties":{' +
      '"mode":{"type":"string","description":"screen（默认）/ window / region"},' +
      '"window":{"type":"string","description":"mode=window 时用：窗口标题片段，不区分大小写"},' +
      '"region":{"type":"string","description":"mode=region 时用：\"x,y,w,h\"，屏幕真实像素坐标（与整屏截图同尺寸）"},' +
      '"path":{"type":"string","description":"可选。另存一份到这个路径；留空只存到会话图片目录"}},"required":[]}'));
    Result.Add(MakeTool('read_image',
      Tr('读取本机图片文件并交给你看（png / jpg / jpeg / gif / bmp）。' +
         '超过单张上限会先在你这边缩尺寸、降质量再发，原图不动。' +
         '用户贴了一条图片路径、或让他看看某个截图/照片时用它；' +
         'read_file 只能读文本，遇到图片会直接拒绝。',
         'Load a local image file and hand it to you (png / jpg / jpeg / gif / bmp). ' +
         'Anything over the per-image limit is downscaled and re-encoded before sending; the original file is untouched. ' +
         'Use it when the user pastes an image path or asks you to look at a screenshot or photo. ' +
         'read_file only reads text and refuses images.'),
      '{"type":"object","properties":{' +
      '"path":{"type":"string","description":"图片文件路径（可相对工作目录）"},' +
      '"note":{"type":"string","description":"可选。想让模型重点看什么，会附在图片前面"}},"required":["path"]}'));
  end;

  if BrowserAvailable then
  begin
    Result.Add(MakeTool('browser_open',
      '启动（或复用）本机 Chrome/Edge 并打开网址，等到页面加载完成，返回标题。第一次调用会真的拉起一个浏览器窗口。',
      '{"type":"object","properties":{"url":{"type":"string","description":"网址，省略协议时按 https 处理"},"headless":{"type":"boolean","description":"无头模式，不显示窗口，默认 false"}},"required":["url"]}'));
    Result.Add(MakeTool('browser_eval',
      '在当前页面里执行 JavaScript 并返回结果。取数据、点击、滚动、等待、提交表单都能用它。返回 Promise 时把 await 设为 true。',
      '{"type":"object","properties":{"js":{"type":"string","description":"要执行的 JS 表达式或 IIFE"},"await":{"type":"boolean","description":"是否为 Promise 等待结果，默认 false"}},"required":["js"]}'));
    Result.Add(MakeTool('browser_click',
      '点击 CSS 选择器匹配的第一个元素（会先滚动到可见区）。元素不存在时返回明确错误。',
      '{"type":"object","properties":{"selector":{"type":"string","description":"CSS 选择器，如 #submit、button.primary"}},"required":["selector"]}'));
    Result.Add(MakeTool('browser_text',
      '取页面可见文本；给 selector 则只取该元素。用于读正文、列表、表格内容。',
      '{"type":"object","properties":{"selector":{"type":"string","description":"可选。CSS 选择器，留空取整页"},"limit":{"type":"integer","description":"最多返回多少字符，默认 4000"}}}'));
    Result.Add(MakeTool('browser_shot',
      '截取当前页面保存为 JPEG，返回文件路径。',
      '{"type":"object","properties":{"path":{"type":"string","description":"保存路径，留空则存到临时目录"},"fullPage":{"type":"boolean","description":"是否整页（含滚动区域），默认只截可视区"}}}'));
  end;

  { 注册条件看 Enabled 而不只是「对象存在」：关掉开关后 FSkills / FMem 这两个
    对象仍在（程序生命周期内一直存在，--no-skills / --no-memory 也只是
    SetEnabled(False)），只判 nil 的话工具会一直留在 tools 里 —— 模型看得见、
    会去调，然后拿到「已关闭」的错误。少发三个工具定义也更省 token。 }
  if (FSkills <> nil) and FSkills.Enabled then
  begin
    ms := '加载某个技能的完整说明后再照着执行。';
    if Length(FSkills.ListNames) > 0 then
      ms := ms + '当前可用技能：' + JoinStr(FSkills.ListNames, ', ')
    else
      ms := ms + '（当前没有可用技能）';
    Result.Add(MakeTool('use_skill', ms,
      '{"type":"object","properties":{"name":{"type":"string","description":"技能名称"}},"required":["name"]}'));
  end;

  if (FMem <> nil) and FMem.Enabled then
  begin
    Result.Add(MakeTool('memory_add',
      '把一条值得长期记住的事实/偏好写入全局记忆（跨会话生效，不限长度）。用户明确说「记住…」或透露长期偏好时调用。',
      '{"type":"object","properties":{"memory":{"type":"string","description":"要记住的事实，可以是一段完整的说明"}},"required":["memory"]}'));
    Result.Add(MakeTool('memory_list',
      Tr('列出全部全局记忆及其索引。全局记忆已随系统提示每轮注入，这里主要用来核对索引（删除前）或确认某条是否真的写进去了。',
        'List all global memories with indexes. They are already injected every turn; use this to check indexes before deleting or to confirm an entry was saved.'),
      '{"type":"object","properties":{}}'));
    Result.Add(MakeTool('memory_delete', '按索引删除全局记忆，可一次传多个索引。',
      '{"type":"object","properties":{"indices":{"type":"array","items":{"type":"integer"},"description":"要删除的索引列表"}},"required":["indices"]}'));
  end;

  if MemoStore <> nil then
  begin
    Result.Add(MakeTool('memo_add',
      '把本会话的进展/结论追加到「会话摘要记忆」（保存在当前工作目录的 .wzxp/memo 下）。每完成一个阶段、得出一个结论就写一条。',
      '{"type":"object","properties":{"memory":{"type":"string","description":"简短但完整的结论或进展"}},"required":["memory"]}'));
    Result.Add(MakeTool('memo_list',
      Tr('列出本会话的工作目的、结论摘要与对话流水（带原始索引，可直接用于 memo_delete）。' +
         '需要回忆之前聊到哪、查看工作目的或接续未完成工作时按需调用，不必每轮调用；' +
         '流水很多时可传 kind=log 与 limit 只看最近几条。',
        'List this conversation''s goal, conclusions and turn log (original indexes, usable by memo_delete). ' +
        'Call on demand to recall where the discussion left off or resume unfinished work; no need every turn. ' +
        'Use kind=log and limit when the log is long.'),
      '{"type":"object","properties":{"kind":{"type":"string","description":"可选：goal / note / log / all，默认 all；log 是每轮自动记的对话流水"},"limit":{"type":"integer","description":"可选：只看最近 N 条，0 或省略表示全部"}}}'));
    Result.Add(MakeTool('memo_delete', '按索引删除本会话的摘要记忆。',
      '{"type":"object","properties":{"indices":{"type":"array","items":{"type":"integer"},"description":"要删除的索引列表"}},"required":["indices"]}'));
  end;

  if FMCP <> nil then
    FMCP.AppendToolDefs(Result);
end;

function TRegistry.Infos: TToolInfoArr;
var
  i: Integer;
  mt: TMCPToolArr;

  procedure Add1(const n, d: string; ro: Boolean);
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)].Name := n;
    Result[High(Result)].Description := d;
    Result[High(Result)].ReadOnly := ro;
  end;

begin
  Result := nil;
  Add1('shell', Tr('执行 DOS 命令（cmd.exe /c）', 'Run DOS commands (cmd.exe /c)'), False);
  if HasVBS then
    Add1('vbs', Tr('执行 VBScript（cscript //nologo）', 'Run VBScript (cscript //nologo)'), False);
  if HasPS then
    Add1('ps', Tr('执行 PowerShell 脚本', 'Run a PowerShell script'), False);
  if HasPy then
    Add1('python', Tr('执行 Python 代码或已有 .py 脚本', 'Run Python code or an existing .py file'), False);
  if HasNode then
    Add1('node', Tr('执行 Node.js 代码或已有 .js 脚本', 'Run Node.js code or an existing .js file'), False);
  Add1('read_file', Tr('读取文本文件（GBK 自动转 UTF-8）', 'Read a text file (GBK auto-converted to UTF-8)'), True);
  Add1('write_file', Tr('写入文本文件（UTF-8）', 'Write a text file (UTF-8)'), False);
  Add1('list_dir', Tr('列出目录内容', 'List folder contents'), True);
  Add1('proc_list', Tr('枚举进程（Win32 API，按内存降序）', 'List processes (Win32 API, by memory)'), True);
  Add1('reg_read', Tr('读取注册表键的子键与值', 'Read registry subkeys and values'), True);
  Add1('disk_usage', Tr('磁盘容量与目录占用统计', 'Disk capacity and folder usage'), True);
  Add1('show_image', Tr('把图片显示给用户看（不进模型上下文）', 'Show an image to the user (not into the model context)'), True);
  if VisionUsable then
  begin
    Add1('screenshot', Tr('截屏（整屏 / 窗口 / 区域）直接给模型看', 'Screenshot (screen / window / region) for the model to see'), True);
    Add1('read_image', Tr('读取本地图片给模型看', 'Load a local image for the model to see'), True);
  end;
  if BrowserAvailable then
  begin
    Add1('browser_open', Tr('启动浏览器并打开网址', 'Open a URL in the browser'), False);
    Add1('browser_eval', Tr('在页面里执行 JavaScript', 'Run JavaScript in the page'), False);
    Add1('browser_click', Tr('按选择器点击元素', 'Click an element by selector'), False);
    Add1('browser_text', Tr('取页面或元素文本', 'Get page or element text'), True);
    Add1('browser_shot', Tr('页面截图存为 JPEG', 'Save a page screenshot as JPEG'), False);
  end;
  if (FSkills <> nil) and FSkills.Enabled then
    Add1('use_skill', Tr('按名称加载技能全文', 'Load a skill''s full text by name'), True);
  if (FMem <> nil) and FMem.Enabled then
  begin
    Add1('memory_add', Tr('写入一条跨会话全局记忆（不限长度）', 'Add a cross-conversation memory'), True);
    Add1('memory_list', Tr('列出全部全局记忆及索引（内容已每轮注入）', 'List all global memories with indexes (already injected)'), True);
    Add1('memory_delete', Tr('按索引删除全局记忆', 'Delete global memories by index'), False);
  end;
  if MemoStore <> nil then
  begin
    Add1('memo_add', Tr('写入本会话摘要记忆', 'Add a note for this conversation'), True);
    Add1('memo_list', Tr('按需列出本会话的工作目的、摘要与流水', 'List this conversation''s goal, notes and turn log on demand'), True);
    Add1('memo_delete', Tr('按索引删除本会话摘要记忆', 'Delete a note for this conversation'), False);
  end;
  if FMCP <> nil then
  begin
    mt := FMCP.Tools;
    for i := 0 to High(mt) do
      Add1(mt[i].WireName, 'MCP[' + mt[i].Server + '] ' + mt[i].Description, mt[i].ReadOnly);
  end;
end;

function TRegistry.ToolNames: TStrArr;
var
  tl: TToolInfoArr;
  i: Integer;
begin
  tl := Infos;
  SetLength(Result, Length(tl));
  for i := 0 to High(tl) do
    Result[i] := tl[i].Name;
end;

function TRegistry.IsReadOnlyTool(const name: string): Boolean;
var
  i: Integer;
  mt: TMCPToolArr;
begin
  if StartsWith(name, 'mcp__') then
  begin
    if FMCP <> nil then
    begin
      mt := FMCP.Tools;
      for i := 0 to High(mt) do
        if mt[i].WireName = name then
          Exit(mt[i].ReadOnly);
    end;
    Exit(False);
  end;
  Result := (name = 'read_file') or (name = 'list_dir') or (name = 'use_skill') or
    (name = 'memory_add') or (name = 'memory_list') or
    (name = 'memo_add') or (name = 'memo_list') or
    (name = 'proc_list') or (name = 'reg_read') or (name = 'disk_usage') or
    (name = 'browser_text') or (name = 'screenshot') or (name = 'read_image') or
    (name = 'show_image');
end;

// -------------------------------------------------------------------- 执行

function TRegistry.Execute(const name, argsJSON: string; out err: string): string;
begin
  Result := '';
  err := '';
  if IsReadOnly and (not IsReadOnlyTool(name)) then
  begin
    err := Format('当前处于只读模式，已拒绝执行 %s（可在界面关闭只读模式）', [name]);
    Exit;
  end;
  if StartsWith(name, 'mcp__') then
  begin
    if FMCP = nil then
    begin
      err := 'MCP 未启用';
      Exit;
    end;
    Result := FMCP.Execute(name, argsJSON, err);
    Exit;
  end;
  if name = 'shell' then
    Result := ExecShell(argsJSON, err)
  else if name = 'vbs' then
  begin
    if not HasVBS then
      err := '本机没有 cscript.exe（Windows Script Host 不可用），vbs 工具未启用'
    else
      Result := ExecVBS(argsJSON, err);
  end
  else if name = 'ps' then
  begin
    if not HasPS then
      err := '本机未检测到 PowerShell，ps 工具未启用'
    else
      Result := ExecPS(argsJSON, err);
  end
  else if name = 'python' then
  begin
    if not HasPy then
      err := '本机未检测到 Python，python 工具未启用'
    else
      Result := ExecInterp('python', argsJSON, err);
  end
  else if name = 'node' then
  begin
    if not HasNode then
      err := '本机未检测到 Node.js，node 工具未启用'
    else
      Result := ExecInterp('node', argsJSON, err);
  end
  else if name = 'read_file' then
    Result := ReadFileTool(argsJSON, err)
  else if name = 'write_file' then
    Result := WriteFileTool(argsJSON, err)
  else if name = 'list_dir' then
    Result := ListDirTool(argsJSON, err)
  else if name = 'proc_list' then
    Result := ProcListTool(argsJSON, err)
  else if name = 'reg_read' then
    Result := RegReadTool(argsJSON, err)
  else if name = 'disk_usage' then
    Result := DiskUsageTool(argsJSON, err)
  else if name = 'browser_open' then
    Result := BrowserOpenTool(argsJSON, err)
  else if name = 'browser_eval' then
    Result := BrowserEvalTool(argsJSON, err)
  else if name = 'browser_click' then
    Result := BrowserClickTool(argsJSON, err)
  else if name = 'browser_text' then
    Result := BrowserTextTool(argsJSON, err)
  else if name = 'browser_shot' then
    Result := BrowserShotTool(argsJSON, GetWorkDir, err)
  else if name = 'use_skill' then
    Result := UseSkillTool(argsJSON, err)
  else if name = 'memory_add' then
    Result := MemoryAddTool(argsJSON, err)
  else if name = 'memory_list' then
    Result := MemoryListTool(err)
  else if name = 'memory_delete' then
    Result := MemoryDeleteTool(argsJSON, err)
  else if name = 'memo_add' then
    Result := MemoAddTool(argsJSON, err)
  else if name = 'memo_list' then
    Result := MemoListTool(argsJSON, err)
  else if name = 'memo_delete' then
    Result := MemoDeleteTool(argsJSON, err)
  else if name = 'screenshot' then
    Result := ScreenshotTool(argsJSON, err)
  else if name = 'read_image' then
    Result := ReadImageTool(argsJSON, err)
  else if name = 'show_image' then
    Result := ShowImageTool(argsJSON, err)
  else
    err := '未知工具: ' + name;
end;

function ArgsObj(const argsJSON: string): TJSONObject;
begin
  Result := JParseObj(argsJSON);
end;

{ 装包命令才用较长的 depTimeoutSec，其余脚本/命令一律 toolTimeoutSec。
  按 cmd 的 & && | || ( ) ; 分段，只看每段开头的命令词：
  这样 echo pip install、路径里带 pip/install 都不会被误判成装包。 }
procedure SplitCmdTokens(const seg: string; out toks: TStrArr);
var
  p, n: Integer;
  t: string;
begin
  SetLength(toks, 0);
  n := 0;
  p := 1;
  while p <= Length(seg) do
  begin
    while (p <= Length(seg)) and (seg[p] = ' ') do Inc(p);
    if p > Length(seg) then Break;
    t := '';
    while (p <= Length(seg)) and (seg[p] <> ' ') do
    begin
      t := t + seg[p];
      Inc(p);
    end;
    t := LowerCase(TrimU(t));
    if (Length(t) > 1) and ((t[1] = '"') or (t[1] = '''')) then
      Delete(t, 1, 1);
    if Length(t) > 0 then
      if (t[Length(t)] = '"') or (t[Length(t)] = '''') or (t[Length(t)] = ',') then
        Delete(t, Length(t), 1);
    if t <> '' then
    begin
      Inc(n);
      SetLength(toks, n);
      toks[n - 1] := t;
    end;
  end;
end;

function CmdBase(const t: string): string;
var
  p: Integer;
begin
  Result := LowerCase(t);
  p := LastDelimiter('\/', Result);
  if p > 0 then
    Result := Copy(Result, p + 1, Length(Result) - p);
  if Copy(Result, Length(Result) - 3, 4) = '.exe' then
    SetLength(Result, Length(Result) - 4)
  else if Copy(Result, Length(Result) - 3, 4) = '.cmd' then
    SetLength(Result, Length(Result) - 4)
  else if Copy(Result, Length(Result) - 3, 4) = '.bat' then
    SetLength(Result, Length(Result) - 4);
end;

function TokIs(const t: string; const words: array of string): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(words) do
    if t = words[i] then Exit(True);
end;

function IsDepInstallCommand(const command: string): Boolean;
var
  s, base: string;
  parts, toks: TStrArr;
  i, j, first, n: Integer;
begin
  Result := False;
  s := LowerCase(command);
  for i := 1 to Length(s) do
    if s[i] in ['&', '|', '(', ')', ';', #10, #13] then
      s[i] := #1;
  parts := SplitStr(s, #1);
  for i := 0 to High(parts) do
  begin
    SplitCmdTokens(parts[i], toks);
    n := Length(toks);
    if n = 0 then Continue;
    first := 0;
    while (first < n) and TokIs(toks[first], ['@', 'call', 'start', '/wait', '/b', '/min']) do
      Inc(first);
    if first >= n then Continue;
    base := CmdBase(toks[first]);
    if TokIs(base, ['pip', 'pip3', 'pipx']) and (first + 1 < n) and
       (toks[first + 1] = 'install') then Exit(True);
    { python -m pip install / py -3 -m pip install }
    for j := first to n - 3 do
      if (toks[j] = '-m') and (toks[j + 1] = 'pip') and (toks[j + 2] = 'install') then
        Exit(True);
    if first + 1 >= n then Continue;
    if TokIs(base, ['npm', 'yarn', 'pnpm']) and
       TokIs(toks[first + 1], ['install', 'i', 'ci', 'add']) then Exit(True);
    if TokIs(base, ['winget', 'choco', 'scoop', 'gem', 'cargo', 'brew',
                    'apt', 'apt-get', 'yum', 'dnf', 'apk']) and
       TokIs(toks[first + 1], ['install', 'add']) then Exit(True);
    if (base = 'composer') and TokIs(toks[first + 1], ['require', 'install']) then Exit(True);
    if (base = 'pacman') and (toks[first + 1] = '-s') then Exit(True);
    if (base = 'msiexec') and TokIs(toks[first + 1], ['/i', '-i']) then Exit(True);
    if (base = 'dotnet') and (toks[first + 1] = 'add') then Exit(True);
  end;
end;

function TRegistry.ExecShell(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  cmd: string;
  timeoutSec: Integer;
  timedOut: Boolean;
begin
  Result := '';
  err := '';
  o := ArgsObj(argsJSON);
  try
    cmd := JStr(o, 'command');
  finally
    o.Free;
  end;
  if TrimU(cmd) = '' then
  begin
    err := 'command 不能为空';
    Exit;
  end;
  timeoutSec := toolTimeoutSec;
  if IsDepInstallCommand(cmd) then
    timeoutSec := depTimeoutSec;
  Result := RunShellCommand(cmd, GetWorkDir, timeoutSec, timedOut, err);
  Result := TruncateU(Result, maxToolOutput);
  if timedOut then
    err := Format('命令超时（> %d 秒）', [timeoutSec])
  else if err = '' then
    err := '';
end;

function TRegistry.ExecVBS(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  script, extra, tmp: string;
  timedOut: Boolean;
  code: Integer;
  body: RawByteString;
begin
  Result := '';
  err := '';
  o := ArgsObj(argsJSON);
  try
    script := JStr(o, 'script');
    extra := JStr(o, 'args');
  finally
    o.Free;
  end;
  if TrimU(script) = '' then
  begin
    err := 'script 不能为空';
    Exit;
  end;
  tmp := PathJoin(TempPathU, 'wzx_' + IntToStr(GetTickCount) + '.vbs');
  body := EncodeUTF16LEBOM(script);
  if not WriteFileText(tmp, string(body)) then
  begin
    err := '写临时脚本失败';
    Exit;
  end;
  try
    Result := RunCapture(CscriptPath, '//nologo //E:vbscript "' + tmp + '" ' + extra,
      GetWorkDir, toolTimeoutSec, code, timedOut, err);
    Result := TruncateU(Result, maxToolOutput);
    if timedOut then
      err := Format('VBS 执行超时（> %d 秒）', [toolTimeoutSec]);
  finally
    RemoveFileU(tmp);
  end;
end;

function TRegistry.ExecPS(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  script, extra, tmp, ps: string;
  timedOut: Boolean;
  code: Integer;
begin
  Result := '';
  err := '';
  o := ArgsObj(argsJSON);
  try
    script := JStr(o, 'script');
    extra := JStr(o, 'args');
  finally
    o.Free;
  end;
  if TrimU(script) = '' then
  begin
    err := 'script 不能为空';
    Exit;
  end;
  tmp := PathJoin(TempPathU, 'wzx_' + IntToStr(GetTickCount) + '.ps1');
  // UTF-8 BOM：PowerShell 才会按 UTF-8 读
  if not WriteFileText(tmp, #$EF#$BB#$BF + script) then
  begin
    err := '写临时脚本失败';
    Exit;
  end;
  ps := FEnv.Caps.PowerShellPath;
  if ps = '' then
    ps := 'powershell.exe';
  try
    Result := RunCapture(ps, '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' +
      tmp + '" ' + extra, GetWorkDir, toolTimeoutSec, code, timedOut, err);
    // 老版本 PowerShell 不认 -ExecutionPolicy，去掉重试一次
    if (not timedOut) and (err <> '') and (Pos('executionpolicy', LowerCase(Result)) > 0) then
      Result := RunCapture(ps, '-NoProfile -NonInteractive -File "' + tmp + '" ' + extra,
        GetWorkDir, toolTimeoutSec, code, timedOut, err);
    Result := TruncateU(Result, maxToolOutput);
    if timedOut then
      err := Format('PowerShell 执行超时（> %d 秒）', [toolTimeoutSec]);
  finally
    RemoveFileU(tmp);
  end;
end;

function TRegistry.ExecInterp(const kind, argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  code, extra, fileArg, run, exe, ext, tmp: string;
  timedOut, useTmp: Boolean;
  exitCode: Integer;
begin
  Result := '';
  err := '';
  o := ArgsObj(argsJSON);
  try
    code := JStr(o, 'code');
    extra := JStr(o, 'args');
    fileArg := TrimU(JStr(o, 'file'));
  finally
    o.Free;
  end;

  if kind = 'node' then
  begin
    exe := FEnv.Caps.NodePath;
    ext := '.js';
  end
  else
  begin
    exe := FEnv.Caps.PythonPath;
    ext := '.py';
  end;
  if exe = '' then
  begin
    err := '本机没有可用的 ' + DepTitle(kind) + ' 解释器，' + kind + ' 工具不可用';
    Exit;
  end;

  useTmp := False;
  if fileArg <> '' then
  begin
    { 相对路径按工作目录解析：子进程的 cwd 就是工作目录，但这里要先确认文件在不在，
      否则只会拿到「找不到文件」的含糊报错 }
    run := fileArg;
    if not FileExistsU(run) then
      run := PathJoin(GetWorkDir, fileArg);
    if not FileExistsU(run) then
    begin
      err := '脚本不存在：' + fileArg;
      Exit;
    end;
  end
  else
  begin
    if TrimU(code) = '' then
    begin
      err := 'code 与 file 至少要给一个';
      Exit;
    end;
    { 无 BOM 的 UTF-8：Python 3 与 Node 都按 UTF-8 读源码。
      Python 2 需要在脚本第一行自己写 # -*- coding: utf-8 -*- }
    tmp := PathJoin(TempPathU, 'wzx_' + IntToStr(GetTickCount) + ext);
    if not WriteFileText(tmp, code) then
    begin
      err := '写临时脚本失败：' + tmp;
      Exit;
    end;
    run := tmp;
    useTmp := True;
  end;

  try
    Result := RunCapture(exe, '"' + run + '" ' + extra, GetWorkDir, toolTimeoutSec,
      exitCode, timedOut, err);
    Result := TruncateU(Result, maxToolOutput);
    if timedOut then
      err := Format('%s 执行超时（> %d 秒），进程已结束', [DepTitle(kind), toolTimeoutSec])
    else if TrimU(Result) = '' then
      Result := Format('（%s 执行完成，退出码 %d，无输出）', [DepTitle(kind), exitCode])
    else if exitCode <> 0 then
      Result := Result + Format(#10'（%s 退出码 %d）', [DepTitle(kind), exitCode]);
  finally
    if useTmp then
      RemoveFileU(tmp);
  end;
end;

function TRegistry.ReadFileTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  path, text: string;
  raw: RawByteString;
  offset, limit, i, end_: Integer;
  lines: TStrArr;
  kind: TSniffKind;
  sb: string;
begin
  Result := '';
  err := '';
  o := ArgsObj(argsJSON);
  try
    path := JStr(o, 'path');
    offset := JInt(o, 'offset', 0);
    limit := JInt(o, 'limit', 2000);
  finally
    o.Free;
  end;
  if path = '' then
  begin
    err := 'path 不能为空';
    Exit;
  end;
  if not FileExistsU(path) then
  begin
    err := '文件不存在：' + path;
    Exit;
  end;
  raw := ReadFileText(path);
  kind := SniffBytes(raw);
  if kind.Binary then
  begin
    { 图片单独说一句：模型看到「二进制文件」往往就放弃了，
      而这里其实有 read_image 可以直接看 —— 前提是这个会话真能看图。 }
    if IsImageFile(path) and VisionUsable then
      err := Format('%s 是图片（%s，%s）。要看内容请改用 read_image 工具，它会把图直接交给你看。',
        [path, kind.Kind, HumanBytes(Length(raw))])
    else if IsImageFile(path) then
      err := Format('%s 是图片（%s，%s）。当前模型不支持视觉理解，读进来也看不懂；' +
        '可以在设置里换成支持看图的模型后重试，或用 disk_usage 查看它的大小。',
        [path, kind.Kind, HumanBytes(Length(raw))])
    else
      err := Format('%s 是二进制文件（%s，%s），read_file 只能读文本。要查大小用 disk_usage',
        [path, kind.Kind, HumanBytes(Length(raw))]);
    Exit;
  end;
  if kind.Kind = 'UTF-16 LE 文本' then
    text := UTF16BytesToUTF8(raw, False)
  else if kind.Kind = 'UTF-16 BE 文本' then
    text := UTF16BytesToUTF8(raw, True)
  else
    text := AnsiToUTF8(raw);

  lines := SplitLinesU(text);
  if limit <= 0 then
    limit := 2000;
  if offset < 0 then
    offset := 0;
  if offset >= Length(lines) then
  begin
    err := Format('offset %d 超出文件行数 %d', [offset, Length(lines)]);
    Exit;
  end;
  end_ := offset + limit;
  if end_ > Length(lines) then
    end_ := Length(lines);
  sb := '';
  for i := offset to end_ - 1 do
  begin
    sb := sb + lines[i];
    if i <> end_ - 1 then
      sb := sb + #10;
  end;
  Result := TruncateU(sb, maxToolOutput);
end;

function TRegistry.WriteFileTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  path, content: string;
begin
  Result := '';
  err := '';
  o := ArgsObj(argsJSON);
  try
    path := JStr(o, 'path');
    content := JStr(o, 'content');
  finally
    o.Free;
  end;
  if path = '' then
  begin
    err := 'path 不能为空';
    Exit;
  end;
  EnsureDir(ExtractFileDir(path));
  if not WriteFileText(path, content) then
  begin
    err := '写入失败：' + path;
    Exit;
  end;
  Result := Format('已写入 %s（%d 字节）', [path, Length(content)]);
end;

function TRegistry.ListDirTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  dir, sb, kind: string;
  e: TDirEntryArr;
  i: Integer;
begin
  Result := '';
  err := '';
  o := ArgsObj(argsJSON);
  try
    dir := JStr(o, 'path');
  finally
    o.Free;
  end;
  if dir = '' then
    dir := GetWorkDir;
  if not DirExistsU(dir) then
  begin
    err := '目录不存在：' + dir;
    Exit;
  end;
  e := ListDir(dir, False);
  sb := dir + #10;
  for i := 0 to High(e) do
  begin
    if e[i].IsDir then
      kind := 'D '
    else
      kind := '  ';
    sb := sb + kind + Format('%-10d', [e[i].Size]) +
      FormatDateTime('mm-dd hh:nn', e[i].Modified) + '  ' + e[i].Name + #10;
    if Length(sb) > maxToolOutput then
    begin
      sb := sb + '...(目录过大，已截断)';
      Break;
    end;
  end;
  Result := sb;
end;

function TRegistry.ProcListTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  filter, sortBy: string;
  limit: Integer;
begin
  err := '';
  o := ArgsObj(argsJSON);
  try
    filter := JStr(o, 'filter');
    sortBy := JStr(o, 'sortBy', 'mem');
    limit := JInt(o, 'limit', 40);
  finally
    o.Free;
  end;
  Result := ProcListText(filter, sortBy, limit);
end;

function TRegistry.RegReadTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  path: string;
  depth: Integer;
begin
  err := '';
  o := ArgsObj(argsJSON);
  try
    path := JStr(o, 'path');
    depth := JInt(o, 'depth', 0);
  finally
    o.Free;
  end;
  Result := RegReadText(path, depth, err);
end;

function TRegistry.DiskUsageTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  path: string;
begin
  err := '';
  o := ArgsObj(argsJSON);
  try
    path := JStr(o, 'path');
  finally
    o.Free;
  end;
  Result := DiskUsageText(path, err);
end;

function TRegistry.UseSkillTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  nm: string;
begin
  Result := '';
  err := '';
  if FSkills = nil then
  begin
    err := '技能系统未启用';
    Exit;
  end;
  o := ArgsObj(argsJSON);
  try
    nm := JStr(o, 'name');
  finally
    o.Free;
  end;
  Result := FSkills.Activate(nm, err);
  Result := TruncateU(Result, maxToolOutput);
end;

function TRegistry.MemoryAddTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  m: string;
begin
  Result := '';
  err := '';
  if FMem = nil then
  begin
    err := '记忆系统未启用';
    Exit;
  end;
  o := ArgsObj(argsJSON);
  try
    m := JStr(o, 'memory');
  finally
    o.Free;
  end;
  Result := FMem.Add(m, err);
end;

function TRegistry.MemoryListTool(out err: string): string;
var
  entries: TMemoryEntryArr;
  i: Integer;
  sb: string;
begin
  err := '';
  if FMem = nil then
  begin
    err := '记忆系统未启用';
    Exit('');
  end;
  entries := FMem.List;
  if Length(entries) = 0 then
    Exit('（还没有任何全局记忆）');
  sb := '';
  for i := 0 to High(entries) do
    sb := sb + Format('[%d] (%s) %s'#10, [i, entries[i].Date, entries[i].Memory]);
  Result := sb;
end;

function TRegistry.MemoryDeleteTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  arr: TJSONArray;
  idx: array of Integer;
  i: Integer;
  d: TJSONData;
begin
  Result := '';
  err := '';
  if FMem = nil then
  begin
    err := '记忆系统未启用';
    Exit;
  end;
  o := ArgsObj(argsJSON);
  try
    arr := JArr(o, 'indices');
    if arr <> nil then
      SetLength(idx, arr.Count)
    else
      SetLength(idx, 0);
    for i := 0 to Length(idx) - 1 do
      idx[i] := arr.Items[i].AsInteger;
    d := o.Find('index');
    if d <> nil then
    begin
      SetLength(idx, Length(idx) + 1);
      idx[High(idx)] := d.AsInteger;
    end;
  finally
    o.Free;
  end;
  Result := FMem.DeleteEntry(idx, err);
end;

function TRegistry.MemoAddTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  m, k: string;
  st: TMemoStore;
begin
  Result := '';
  err := '';
  st := MemoStore;
  if st = nil then
  begin
    err := '摘要记忆不可用（工作目录未设置或会话未就绪）';
    Exit;
  end;
  o := ArgsObj(argsJSON);
  try
    m := JStr(o, 'memory');
    k := JStr(o, 'kind');
  finally
    o.Free;
  end;
  Result := st.Add(m, k, err);
end;

function TRegistry.MemoListTool(const argsJSON: string; out err: string): string;
var
  st: TMemoStore;
  entries: TMemoEntryArr;
  o: TJSONObject;
  idxs: array of Integer;
  i, n, lim, base: Integer;
  filter, kind, sb: string;
begin
  err := '';
  st := MemoStore;
  if st = nil then
  begin
    err := Tr('摘要记忆不可用（工作目录未设置或会话未就绪）',
      'Session notes unavailable (no working folder or session not ready)');
    Exit('');
  end;

  { 按需查询：kind 过滤类型，limit 只看最近若干条。输出仍用 List 的原始下标，
    这样 memo_delete 拿到的数字和这里看到的完全一致。 }
  filter := 'all';
  lim := 0;
  o := ArgsObj(argsJSON);
  try
    kind := LowerCase(TrimU(JStr(o, 'kind')));
    if (kind = memoKindGoal) or (kind = memoKindNote) or (kind = memoKindLog) then
      filter := kind;
    lim := JInt(o, 'limit', 0);
  finally
    o.Free;
  end;
  if lim < 0 then
    lim := 0;

  entries := st.List;
  SetLength(idxs, 0);
  for i := 0 to High(entries) do
    if (filter = 'all') or (filter = entries[i].Kind) then
    begin
      SetLength(idxs, Length(idxs) + 1);
      idxs[High(idxs)] := i;
    end;
  if Length(idxs) = 0 then
    Exit(Tr('（没有匹配的摘要记忆）', '(no matching notes)'));

  base := 0;
  if (lim > 0) and (Length(idxs) > lim) then
    base := Length(idxs) - lim;
  sb := Tr('工作目录：', 'Notes folder: ') + st.Root + #10;
  sb := sb + Tr('格式：[索引] 类型 (日期) 内容；索引可直接用于 memo_delete',
    'Format: [index] kind (date) text; indexes work with memo_delete') + #10;
  if base > 0 then
    sb := sb + Format(Tr('（更早的 %d 条已省略，需要时把 limit 调大或不传）',
      '(%d older entries omitted; raise limit or omit it to see them)'), [base]) + #10;
  for n := base to High(idxs) do
  begin
    i := idxs[n];
    if entries[i].Kind = memoKindGoal then
      kind := Tr('目的', 'goal')
    else if entries[i].Kind = memoKindLog then
      kind := Tr('流水', 'log')
    else
      kind := Tr('摘要', 'note');
    sb := sb + Format('[%d] %s (%s) %s'#10,
      [i, kind, entries[i].Date, entries[i].Memory]);
  end;
  Result := sb;
end;

function TRegistry.MemoDeleteTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  arr: TJSONArray;
  idx: array of Integer;
  i: Integer;
  st: TMemoStore;
begin
  Result := '';
  err := '';
  st := MemoStore;
  if st = nil then
  begin
    err := '摘要记忆不可用（工作目录未设置或会话未就绪）';
    Exit;
  end;
  o := ArgsObj(argsJSON);
  try
    arr := JArr(o, 'indices');
    if arr <> nil then
      SetLength(idx, arr.Count)
    else
      SetLength(idx, 0);
    for i := 0 to Length(idx) - 1 do
      idx[i] := arr.Items[i].AsInteger;
  finally
    o.Free;
  end;
  Result := st.Delete(idx, err);
end;

// ------------------------------------------------------------------ 视觉工具

procedure TRegistry.PendImage(const path: string; const kind: string);
var
  n: Integer;
begin
  if TrimU(path) = '' then
    Exit;
  FLock.Enter;
  try
    n := Length(FPendImages);
    SetLength(FPendImages, n + 1);
    FPendImages[n] := path;
    SetLength(FPendKinds, n + 1);
    FPendKinds[n] := kind;
  finally
    FLock.Leave;
  end;
end;

function TRegistry.TakePendingImages: TStrArr;
begin
  FLock.Enter;
  try
    Result := FPendImages;
    FPendImages := nil;
    FPendKinds := nil;
  finally
    FLock.Leave;
  end;
end;

function TRegistry.TakePendingImagesEx(out kinds: TStrArr): TStrArr;
begin
  FLock.Enter;
  try
    Result := FPendImages;
    kinds := FPendKinds;
    FPendImages := nil;
    FPendKinds := nil;
  finally
    FLock.Leave;
  end;
end;

procedure TRegistry.PendShowImage(const path: string);
var
  n: Integer;
begin
  if TrimU(path) = '' then
    Exit;
  FLock.Enter;
  try
    n := Length(FPendShow);
    SetLength(FPendShow, n + 1);
    FPendShow[n] := path;
  finally
    FLock.Leave;
  end;
end;

function TRegistry.TakeShownImages: TStrArr;
begin
  FLock.Enter;
  try
    Result := FPendShow;
    FPendShow := nil;
  finally
    FLock.Leave;
  end;
end;

{ show_image：只登记要显示的图，正文什么都不改。
  这里刻意不校验尺寸 / 不压缩 —— 图片只画在界面里，不上行，没必要为 token 省。 }
{ show_image：只登记要显示的图，正文什么都不改。
  支持一批（paths 数组 + 可选的 path），一次最多 cMaxShow 张 —— 再多就
  变成刷屏了，而且缩略图本身也排不下。这里刻意不校验尺寸、不压缩：
  图只画在界面里，不上行，没必要为 token 省。 }
function TRegistry.ShowImageTool(const argsJSON: string; out err: string): string;
const
  cMaxShow = 12;
var
  o: TJSONObject;
  arr: TJSONArray;
  one, path, caption, bad: string;
  i, j, n, skipped: Integer;
  list, clean: TStrArr;
  dup: Boolean;
begin
  Result := '';
  err := '';
  o := ArgsObj(argsJSON);
  try
    path := TrimU(JStr(o, 'path'));
    caption := JStr(o, 'caption');
    arr := JArr(o, 'paths');
    SetLength(list, 0);

    if path <> '' then
    begin
      SetLength(list, 1);
      list[0] := path;
    end;

    if arr <> nil then
      for i := 0 to arr.Count - 1 do
      begin
        one := TrimU(arr.Items[i].AsString);
        if one = '' then
          Continue;
        SetLength(list, Length(list) + 1);
        list[High(list)] := one;
      end;

    { 同一张给了两次就只显示一次 }
    SetLength(clean, 0);
    for i := 0 to High(list) do
    begin
      dup := False;
      for j := 0 to High(clean) do
        if SameText(clean[j], list[i]) then
        begin
          dup := True;
          Break;
        end;
      if not dup then
      begin
        SetLength(clean, Length(clean) + 1);
        clean[High(clean)] := list[i];
      end;
    end;

    if Length(clean) = 0 then
    begin
      err := Tr('paths / path 至少要给一张图', 'Provide at least one image in paths or path');
      Exit;
    end;

    n := 0;
    skipped := 0;
    bad := '';
    for i := 0 to High(clean) do
    begin
      if n >= cMaxShow then
        Break;
      if (not FileExistsU(clean[i])) or (not IsImageFile(clean[i])) then
      begin
        Inc(skipped);
        if bad <> '' then
          bad := bad + '; ';
        bad := bad + clean[i];
        Continue;
      end;
      PendShowImage(clean[i]);
      Inc(n);
    end;

    if n = 0 then
    begin
      err := Tr('没有可显示的图片（不存在或不是 png / jpg / jpeg / gif / bmp）：',
        'No displayable image (missing, or not png / jpg / jpeg / gif / bmp): ') + bad;
      Exit;
    end;

    Result := Format(Tr('已在对话里显示给用户 %d 张图片', 'Shown to the user: %d image(s)'), [n]);
    if Length(clean) > cMaxShow then
      Result := Result + Format(Tr('（另有 %d 张超出单次上限 %d，未显示）',
        ' (%d more exceeded the per-call limit of %d and were not shown)'),
        [Length(clean) - cMaxShow, cMaxShow]);
    if skipped > 0 then
      Result := Result + #10 + Tr('跳过（不存在或格式不支持）：', 'Skipped (missing or unsupported): ') + bad;
    if TrimU(caption) <> '' then
      Result := Result + #10 + Tr('说明：', 'Caption: ') + caption;
  finally
    o.Free;
  end;
end;

function TRegistry.ScreenshotTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  mode, win, region, saveAs, path, shotErr: string;
begin
  Result := '';
  err := '';
  if not VisionUsable then
  begin
    err := Tr('当前模型不支持视觉理解，截图发过去也看不懂。可换一个支持看图的模型，或先在设置里打开图片上传。',
      'The current model does not understand images. Switch to a vision-capable model, or enable image upload in Settings.');
    Exit;
  end;
  o := ArgsObj(argsJSON);
  try
    mode := JStr(o, 'mode');
    win := JStr(o, 'window');
    region := JStr(o, 'region');
    saveAs := JStr(o, 'path');
  finally
    o.Free;
  end;
  { saveAs 为空时由 CaptureScreen 存到 <工作目录>/.wzxp/images，
    模型拿到的是一条真实路径，用户回头也能在目录里翻到。
    刻意不藏 WZXP 主窗口：这条路由模型触发，用户此刻多半正看着界面等结果，
    窗口一闪一闪反而碍事；界面上那个「截图」按钮才会先把自己藏起来。 }
  if not CaptureScreen(mode, win, region, saveAs, GetWorkDir, path, shotErr) then
  begin
    err := shotErr;
    Exit;
  end;
  PendImage(path, 'screenshot');
  Result := Format(Tr('截图已就绪：%s（%s）。图片已附在本轮对话里，你下一步就能看到，不需要再调用读图工具。',
    'Screenshot ready: %s (%s). It is attached to this turn; you will see it in your next step, no need to call an image tool.'),
    [path, HumanKB(FileSizeU(path))]);
end;

function TRegistry.ReadImageTool(const argsJSON: string; out err: string): string;
var
  o: TJSONObject;
  path, note, uri, mime, vErr: string;
  w, h, nb, rawSize: Integer;
begin
  Result := '';
  err := '';
  if not VisionUsable then
  begin
    err := Tr('当前模型不支持视觉理解，图片发过去也看不懂。可换一个支持看图的模型，或先在设置里打开图片上传。',
      'The current model does not understand images. Switch to a vision-capable model, or enable image upload in Settings.');
    Exit;
  end;
  o := ArgsObj(argsJSON);
  try
    path := JStr(o, 'path');
    note := JStr(o, 'note');
  finally
    o.Free;
  end;
  if TrimU(path) = '' then
  begin
    err := Tr('path 不能为空', 'path is required');
    Exit;
  end;
  if not FileExistsU(path) then
  begin
    err := Tr('图片不存在：', 'Image not found: ') + path;
    Exit;
  end;
  if not IsImageFile(path) then
  begin
    err := Tr('不是支持的图片格式（png / jpg / jpeg / gif / bmp）：',
      'Unsupported image format (png / jpg / jpeg / gif / bmp): ') + path;
    Exit;
  end;
  rawSize := FileSizeU(path);
  { 在这里先压一次不是为了取 data URI 用，而是为了：
     1) 立刻知道压不压得下来 —— 压不动现在就报错，别等发请求时才 400；
     2) 顺手把结果放进 wxvision 的缓存，真正发请求那一步直接命中，
        工具循环里每一步重发 messages 时不会重复解码重压。 }
  if not VisionDataURIOfFile(path, VisionLimitBytes, uri, mime, w, h, nb, vErr) then
  begin
    err := vErr;
    Exit;
  end;
  PendImage(path, 'read_image');
  Result := Format(Tr('已把图片交给模型：%s（%d×%d，%s，%s；原图 %s）',
    'Image handed to the model: %s (%dx%d, %s, %s; original %s)'),
    [path, w, h, mime, HumanKB(nb), HumanKB(rawSize)]);
  if vErr <> '' then
    Result := Result + #10 + vErr;
  if TrimU(note) <> '' then
    Result := Result + #10 + Tr('模型会重点看：', 'Focus: ') + note;
end;

end.
