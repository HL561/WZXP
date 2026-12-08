unit wxvision;
{ 视觉输入（截图 / 图片读取 / 压缩上传）。
   - CaptureScreen：Win32 GDI 截屏（整屏 / 指定窗口 / 矩形区域），存 PNG
   - VisionDataURIOfFile：读图 → 按上限缩放 → 压成 JPEG/PNG → data URI
   - ModelVisionFromName / VisionFromModelJSON：判断模型能不能看图
   - VisionUploadOn / VisionModelFlag / VisionLimitBytes：运行期开关

  为什么不用 LCL 的 Graphics / TBitmap：wxtools 与 wxprovider 都要用它，
  而那两层不依赖 Interfaces。fcl-image（fpimage / fpreadpng …）是纯 FCL，
  32 位、XP 上一样能跑，也不怕后台线程里碰 LCL 的位图。

  为什么缩放自己做：fcl-image 的 Colors[] 是按像素读写，绕不开；
  但截屏那一步先用 StretchBlt 把图缩到目标尺寸，后面只处理缩小后的图。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  { Windows 必须排在 SyncObjs 前面：uses 子句里靠后的单元优先，
    而 Windows 里也有一个 TRTLCriticalSection，抢在前面会把 SyncObjs 的类遮蔽掉。 }
  SysUtils, Classes, Windows, SyncObjs, fpjson, fpimage,
  fpreadpng, fpreadjpeg, fpreadbmp, fpreadgif, fpwritepng, fpwritejpeg,
  wxutil, wxjson, wxi18n;

type
  { 模型视觉能力三态。
    Unknown = 接口没报、模型名也看不出来 —— 按「允许试一次」处理：
    猜「不支持」会把能看图的模型挡在门外，猜「支持」最多换来一条接口报错。 }
  TVisionFlag = (vfUnknown, vfYes, vfNo);

const
  { 单张图片上限（KB）。默认 300KB：OpenAI 的高清视觉输入单张约 1~1.5k token，
     base64 后 300KB 对多数网关都算温和，也不至于让一条消息就吃掉半窗口。 }
  visionDefaultKB = 300;
  visionMinKB = 50;
  visionMaxKB = 4000;
  { 送给模型的图片最长边。1600 已经够看清文字，再大只是白烧 token。 }
  visionMaxSide = 1600;
  { 压到这么小还超标（极端情况）：认了，原样给最后那一版，不做无限循环 }
  visionMinSide = 360;
  { 解码前的像素上限：32 位进程里 TFPMemoryImage 每像素 4 字节，
     2400 万像素 ≈ 96 MB，再大就有 OOM 风险 }
  visionMaxPixels = 24000000;
  { 一条消息最多带几张图：再多既贵又容易被网关按体积拒掉 }
  visionMaxPerMessage = 6;
  { 图片副本放在会话工作目录下，跟摘要一样跟着目录走 }
  visionImageSubdir = '.wzxp\images';

  { 设置页「单张图片上限」下拉的档位（KB）。第一项就是默认值。
    再往上没必要：一张 4K 截图压到 2MB 已经能看清所有字，而 base64 之后
    2MB 的图本身就是十几万 token，多数模型的上下文装不下几张。 }
  visionKBOpts: array[0..7] of Integer =
    (50, 100, 200, 300, 500, 1000, 2000, 4000);

var
  { 图片上传总开关（配置 image.enabled，默认关 —— 见 wxconfig.NewConfig） }
  VisionUploadOn: Boolean = False;
  { 当前模型是否支持视觉理解（Hub 在切模型时更新，wxtools 每轮读它决定注册哪些工具） }
  VisionModelFlag: TVisionFlag = vfUnknown;
  { 用户手动指派的视觉能力（配置 image.vision = auto / yes / no）。
    自动判断再准也总有判错的时候（新模型、私有部署、网关改了名字），
    这时得让人能一句话盖掉它，而不用等程序升级。
    非 vfUnknown 时直接生效，ModelVisionFromName 的结果被忽略。 }
  VisionOverride: TVisionFlag = vfUnknown;
  { 单张图片字节上限（配置 image.max_kb × 1024） }
  VisionLimitBytes: Integer = visionDefaultKB * 1024;
  { 工具拿到的图要不要摆进对话区（配置 image.show_screenshot / show_read_image）。
    默认都关：图只喂给模型，界面不额外占地方；想看的时候再打开。
    注意这里只管「显示」，不影响模型能不能看到图。 }
  VisionShowScreenshot: Boolean = False;
  VisionShowReadImage: Boolean = False;

procedure ApplyVisionConfig(enabled: Boolean; maxKB: Integer;
  override: TVisionFlag = vfUnknown);
{ 工具图片的显示开关（配置 image.show_screenshot / show_read_image）。
  只影响对话区画不画缩略图，跟「模型能不能看图」无关。 }
procedure ApplyToolImageDisplay(showShot, showRead: Boolean);
function SanitizeVisionKB(n: Integer): Integer;
{ 图片上传开关 + 手动指派 + 模型能力，三者合起来的最终结论 }
function VisionEffective: TVisionFlag;
{ 截图 / 读图这两件事现在能不能做：上传开关打开，且不是明确不支持 }
function VisionUsable: Boolean;
function VisionFlagText(f: TVisionFlag): string;
{ image.vision 三个取值与 TVisionFlag 的互转：'auto' / 'yes' / 'no' }
function VisionModeOf(const s: string): TVisionFlag;
function VisionModeKey(f: TVisionFlag): string;

{ 按模型名猜（接口的 /models 不带能力字段时的兜底）。
  只对「明确认识的家族」下结论，其余一律 Unknown —— 判错成 No 会直接
  把截图与读图两个工具关掉，代价比「先试一次」大得多。 }
function ModelVisionFromName(const model: string): TVisionFlag;
{ 解析 /models 里单个模型的元信息（OpenRouter / vLLM / LiteLLM 等写法都认） }
function VisionFromModelJSON(o: TJSONObject): TVisionFlag;

function HumanKB(n: Integer): string;
{ 「单张图片上限」下拉用：第 i 档是多少 KB / 反查某个 KB 值落在第几档 }
function VisionKBAt(index: Integer): Integer;
function VisionKBIndex(kb: Integer): Integer;
function VisionKBText(kb: Integer): string;

function IsImageFile(const path: string): Boolean;
function ImagesDirOf(const workDir: string): string;
{ 把用户选的图片复制进会话的图片目录（原图不动），返回副本路径 }
function StoreImageCopy(const src, dir: string; out stored, err: string): Boolean;

{ 读图片 → 压到 maxBytes 以内 → data URI（data:image/jpeg;base64,...）。
  返回的 w/h 是**实际发出去**那张的尺寸，nbytes 是编码后的字节数。 }
function VisionDataURIOfFile(const path: string; maxBytes: Integer;
  out dataURI, mime: string; out w, h, nbytes: Integer; out err: string): Boolean;

function B64Enc(const data: RawByteString): string;

{ 截图的默认落盘路径：<workDir>\.wzxp\images\shot_<时间>.jpg（目录按需创建）。
  给界面上的「框选截图」用 —— 它自己抓图、自己裁，只借这里的命名规则，
  免得两处生成的文件名规则慢慢走偏。 }
function NewShotPath(const workDir: string): string;
{ 把内存里的图存盘（目录不存在就建）：扩展名是 .jpg 就走 JPEG 质量 92，
  其余走 PNG。截图一律存 JPEG —— 体积只有 PNG 的几分之一，而「发给模型」
  那条链路是按 KB 限额压的，JPEG 更容易一次进预算。 }
function SaveImageFile(img: TFPMemoryImage; const path: string;
  out err: string): Boolean;

{ 从一块 DC 抓指定矩形，做成 TFPMemoryImage。
  maxSide > 0 时等比缩到长边不超过它；maxSide <= 0 表示不缩放（原尺寸）。

  wxsnip 的框选遮罩需要「原尺寸整虚拟屏」底图，所以这里必须支持不缩放；
  原来的实现把 maxSide 当必填，传 0 会算出 dw=0 然后失败。
  内部是裸 CreateDIBSection + StretchBlt，不经过任何 LCL 画布 ——
  这正是它能绕开「TBitmap 两套存储不同步」的原因。 }
function CaptureDCToImage(srcDC: HDC; sx, sy, sw, sh, maxSide: Integer;
  out img: TFPMemoryImage; out err: string): Boolean;

{ ---- 桌面坐标：逻辑像素 vs 物理像素 ----

  进程没有声明 DPI 感知时，Windows 按「逻辑像素」回答「屏幕多大」「窗口在哪」
  （200% 缩放下只有实际的一半），但 GetDC(0) 的坐标系仍然是物理像素。
  拿逻辑尺寸去 BitBlt，抓到的只是屏幕左上角的一小块，再被 DWM 放大铺满窗口 ——
  用户看到的就是「一截图，屏幕就被放大了」。下面这组函数把截屏这条路的
  坐标统一成物理像素。

  PhysicalDesktopSize：桌面物理像素尺寸（DESKTOPHORZRES，失败退回系统指标）
  PhysicalVirtualScreenRect：物理坐标系下的虚拟屏矩形（多显示器时原点可能为负）
  EnterPhysicalDpi / LeavePhysicalDpi：临时把**当前线程**切成 per-monitor 感知
    （Win10 1607+）。成功时逻辑坐标就等于物理坐标，遮罩可以 1:1 显示、不发糊；
    XP / Vista / 7 没有这个 API，返回 0，调用方按比例换算坐标。
    用法必须成对，Leave 传回 Enter 的返回值。 }
procedure PhysicalDesktopSize(out w, h: Integer);
procedure PhysicalVirtualScreenRect(out x, y, w, h: Integer);
function EnterPhysicalDpi: THandle;
procedure LeavePhysicalDpi(old: THandle);

{ 截屏。mode：screen（默认，整屏含多显示器）/ window（按标题子串找窗口）/
  region（"x,y,w,h"）。saveAs 为空就存到 <workDir>\.wzxp\images\shot_<时间>.jpg。 }
function CaptureScreen(const mode, winTitle, region, saveAs, workDir: string;
  out path, err: string): Boolean;

implementation

{ =========================================================
   Windows API 补丁
  ========================================================= }

const
  { PrintWindow 在 FPC 3.2.2 的 Windows 单元里没有声明（只有 jedi 包里有），
    为了这一个函数把整包 Jedi 拖进构建不值得，直接接 user32。 }
  PW_RENDERFULLCONTENT = 2;

function PrintWindow(hWnd: HWND; hdcBlt: HDC; nFlags: UINT): BOOL; stdcall;
  external 'user32' name 'PrintWindow';

{ =========================================================
   base64
  ========================================================= }

const
  b64Chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

function B64Enc(const data: RawByteString): string;
var
  i, o, n, b0, b1, b2: Integer;
begin
  n := Length(data);
  Result := '';
  if n = 0 then
    Exit;
  SetLength(Result, ((n + 2) div 3) * 4);
  i := 1;
  o := 1;
  while i <= n do
  begin
    b0 := Ord(data[i]);
    if i + 1 <= n then b1 := Ord(data[i + 1]) else b1 := -1;
    if i + 2 <= n then b2 := Ord(data[i + 2]) else b2 := -1;
    Result[o] := b64Chars[((b0 shr 2) and 63) + 1];
    Result[o + 1] := b64Chars[(((b0 shl 4) and 48) or ((b1 shr 4) and 15)) + 1];
    if b1 >= 0 then
      Result[o + 2] := b64Chars[(((b1 shl 2) and 60) or ((b2 shr 6) and 3)) + 1]
    else
      Result[o + 2] := '=';
    if b2 >= 0 then
      Result[o + 3] := b64Chars[(b2 and 63) + 1]
    else
      Result[o + 3] := '=';
    Inc(i, 3);
    Inc(o, 4);
  end;
end;

{ =========================================================
   开关
  ========================================================= }

function SanitizeVisionKB(n: Integer): Integer;
begin
  if n <= 0 then
    Exit(visionDefaultKB);
  if n < visionMinKB then
    Exit(visionMinKB);
  if n > visionMaxKB then
    Exit(visionMaxKB);
  Result := n;
end;

procedure ApplyToolImageDisplay(showShot, showRead: Boolean);
begin
  VisionShowScreenshot := showShot;
  VisionShowReadImage := showRead;
end;

procedure ApplyVisionConfig(enabled: Boolean; maxKB: Integer;
  override: TVisionFlag = vfUnknown);
begin
  VisionUploadOn := enabled;
  VisionLimitBytes := SanitizeVisionKB(maxKB) * 1024;
  VisionOverride := override;
end;

function VisionEffective: TVisionFlag;
begin
  if VisionOverride <> vfUnknown then
    Result := VisionOverride
  else
    Result := VisionModelFlag;
end;

function VisionUsable: Boolean;
begin
  Result := VisionUploadOn and (VisionEffective <> vfNo);
end;

function VisionModeOf(const s: string): TVisionFlag;
var
  t: string;
begin
  t := LowerU(TrimU(s));
  if (t = 'yes') or (t = 'on') or (t = 'true') or (t = '1') or (t = 'supported') then
    Exit(vfYes);
  if (t = 'no') or (t = 'off') or (t = 'false') or (t = '0') or (t = 'unsupported') then
    Exit(vfNo);
  { 'auto' / 空 / 认不出来的值：都当自动判断。写错一个词不该把功能关掉 }
  Result := vfUnknown;
end;

function VisionModeKey(f: TVisionFlag): string;
begin
  case f of
    vfYes: Result := 'yes';
    vfNo: Result := 'no';
  else
    Result := 'auto';
  end;
end;

function VisionFlagText(f: TVisionFlag): string;
begin
  case f of
    vfYes: Result := Tr('支持', 'yes');
    vfNo: Result := Tr('不支持', 'no');
  else
    Result := Tr('未知', 'unknown');
  end;
end;

{ 取小写、去掉厂商前缀（openrouter 的 anthropic/claude-… 也按后半段判） }
function ModelTail(const model: string): string;
var
  s: string;
  p: Integer;
begin
  s := LowerU(TrimU(model));
  p := LastDelimiter('/', s);
  if p > 0 then
    s := Copy(s, p + 1, MaxInt);
  Result := s;
end;

function HasAny(const s: string; const words: array of string): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(words) do
    if Pos(words[i], s) > 0 then
      Exit(True);
end;

function StartsAny(const s: string; const words: array of string): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(words) do
    if StartsWith(s, words[i]) then
      Exit(True);
end;

{ 命名规律（2026 年的常见家族）：
    多模态关键词：-vl / vision / multimodal / omni / 4v / 4.1v
    明确只有文本的：deepseek-chat / reasoner / coder、embedding 之类
  原则是**宁可 Unknown 也不给 No** —— No 会直接关掉截图与读图两个工具，
  判错的代价远大于「先试一次」。

  黑名单只放两类，别再往里加别的：
    1) 根本不是对话模型（embedding / rerank / 语音 / 画图 / 审核）；
    2) 官方文档写明只有文本的对话模型变体。
  「按家族名一刀切」是最容易过时的写法：deepseek-flash 一度被当成纯文本
  （沿用了 chat/reasoner 那一批的印象），实际上它是支持视觉的 —— 这类
  误判只能靠「只写确实知道的」来避免。用户也可以直接改 `image.vision`
  手动盖掉这里的结果。 }
function ModelVisionFromName(const model: string): TVisionFlag;
var
  s: string;
begin
  s := ModelTail(model);
  if s = '' then
    Exit(vfUnknown);

  { 先排除：这些名字里带 vision / vl 也不会是视觉模型，或明确纯文本 }
  if HasAny(s, ['embedding', 'rerank', 'whisper', 'moderation', 'dall-e',
                'tts-', 'text-to-speech', 'stable-diffusion', 'flux-']) then
    Exit(vfNo);
  if StartsAny(s, ['deepseek-chat', 'deepseek-reasoner', 'deepseek-coder',
                    'kimi-k2', 'qwq', 'text-davinci', 'gpt-3.5']) and
     (not HasAny(s, ['-vl', 'vision', 'multimodal', 'omni', '-flash'])) then
    Exit(vfNo);

  { 名字里就写着能看图 }
  if HasAny(s, ['-vl', 'vl-', 'vision', 'multimodal', 'omni', '4v', '4.1v',
                '4.5v', '-v-', 'visual']) then
    Exit(vfYes);

  if StartsAny(s, ['gpt-4o', 'gpt-4.1', 'gpt-5', 'chatgpt-4o', 'gpt-4-turbo',
                   'gpt-4-vision', 'o3', 'o4', 'gpt-image']) then
    Exit(vfYes);
  { deepseek-flash 是这一代的多模态档（chat / reasoner 仍是纯文本，见上面的
    黑名单）。写成前缀匹配，2026 之后带日期或版本后缀的 flash 一样认得出。 }
  if StartsAny(s, ['deepseek-flash', 'claude-3', 'claude-4', 'claude-sonnet',
                   'claude-opus', 'claude-haiku-4', 'gemini', 'gemma-3',
                   'gemma-4', 'grok-2-vision', 'grok-4', 'glm-4v', 'glm-4.1v',
                   'glm-4.5v', 'llama-3.2-11b-vision', 'llama-3.2-90b-vision',
                   'llama-4', 'phi-3.5-vision', 'phi-4-multimodal', 'pixtral',
                   'mistral-small-3', 'mistral-medium-3', 'internvl', 'llava',
                   'minicpm-v', 'qvq', 'step-1v', 'yi-vl']) then
    Exit(vfYes);

  Result := vfUnknown;
end;

function JSONHasImage(const d: TJSONData): Boolean;
var
  i: Integer;
  a: TJSONArray;
begin
  Result := False;
  if d = nil then
    Exit;
  case d.JSONType of
    jtString:
      begin
        { "text+image->text" / "image" }
        Result := Pos('image', LowerU(d.AsString)) > 0;
      end;
    jtArray:
      begin
        a := TJSONArray(d);
        for i := 0 to a.Count - 1 do
          if (a.Items[i].JSONType = jtString) and
             (Pos('image', LowerU(a.Items[i].AsString)) > 0) then
            Exit(True);
      end;
  end;
end;

{ 各家 /models 的能力字段：
    OpenRouter  architecture.input_modalities: ["text","image"]
                architecture.modality: "text+image->text"
    vLLM/LiteLLM  capabilities.vision: true / supports_vision: true
    少数网关      modalities / input_modalities: ["text","image"]
  显式写成 false 的也算数（比按模型名猜可靠）。 }
function VisionFromModelJSON(o: TJSONObject): TVisionFlag;
var
  sub: TJSONObject;
  d: TJSONData;

  function FlagOf(const key: string): TVisionFlag;
  var
    x: TJSONData;
  begin
    Result := vfUnknown;
    x := o.Find(key);
    if x = nil then
      Exit;
    if x.JSONType = jtBoolean then
    begin
      if x.AsBoolean then
        Result := vfYes
      else
        Result := vfNo;
    end
    else if JSONHasImage(x) then
      Result := vfYes;
  end;

var
  f: TVisionFlag;
begin
  Result := vfUnknown;
  if o = nil then
    Exit;

  f := FlagOf('supports_vision');
  if f <> vfUnknown then
    Exit(f);
  f := FlagOf('vision');
  if f <> vfUnknown then
    Exit(f);
  f := FlagOf('image_input');
  if f <> vfUnknown then
    Exit(f);

  { 列表型字段：只认「有 image」，没有不代表不能看（可能压根没写） }
  if JSONHasImage(o.Find('input_modalities')) or
     JSONHasImage(o.Find('modalities')) then
    Exit(vfYes);

  sub := JObj(o, 'architecture');
  if sub <> nil then
  begin
    if JSONHasImage(sub.Find('input_modalities')) or
       JSONHasImage(sub.Find('modality')) then
      Exit(vfYes);
  end;

  sub := JObj(o, 'capabilities');
  if sub <> nil then
  begin
    d := sub.Find('vision');
    if (d <> nil) and (d.JSONType = jtBoolean) then
    begin
      if d.AsBoolean then
        Exit(vfYes)
      else
        Exit(vfNo);
    end;
    d := sub.Find('image_input');
    if (d <> nil) and (d.JSONType = jtBoolean) then
    begin
      if d.AsBoolean then
        Exit(vfYes)
      else
        Exit(vfNo);
    end;
  end;
end;

{ =========================================================
   文件与目录
  ========================================================= }

function IsImageFile(const path: string): Boolean;
var
  e: string;
begin
  e := LowerU(ExtractFileExt(path));
  Result := (e = '.png') or (e = '.jpg') or (e = '.jpeg') or
    (e = '.bmp') or (e = '.gif');
end;

function ImagesDirOf(const workDir: string): string;
var
  wd: string;
begin
  wd := TrimU(workDir);
  if wd = '' then
    wd := GetCurrentDir;
  Result := PathJoin(wd, visionImageSubdir);
end;

function ReadRawFile(const path: string; out data: RawByteString): Boolean;
var
  fs: TFileStream;
begin
  Result := False;
  data := '';
  if not FileExistsU(path) then
    Exit;
  try
    fs := TFileStream.Create(path, fmOpenRead or fmShareDenyWrite);
    try
      SetLength(data, fs.Size);
      if fs.Size > 0 then
        fs.ReadBuffer(data[1], fs.Size);
    finally
      fs.Free;
    end;
    Result := True;
  except
    data := '';
  end;
end;

function StoreImageCopy(const src, dir: string; out stored, err: string): Boolean;
var
  raw: RawByteString;
  e, name, full: string;
  n: Integer;
begin
  Result := False;
  stored := '';
  err := '';
  if not FileExistsU(src) then
  begin
    err := Tr('文件不存在：', 'File not found: ') + src;
    Exit;
  end;
  if not IsImageFile(src) then
  begin
    err := Tr('不是支持的图片格式（png / jpg / bmp / gif）：', 'Unsupported image type (png / jpg / bmp / gif): ') + src;
    Exit;
  end;
  if not ReadRawFile(src, raw) then
  begin
    err := Tr('读取图片失败：', 'Cannot read image: ') + src;
    Exit;
  end;
  if not EnsureDir(dir) then
  begin
    err := Tr('创建图片目录失败：', 'Cannot create image folder: ') + dir;
    Exit;
  end;
  e := LowerU(ExtractFileExt(src));
  name := 'img_' + FormatDateTime('yyyymmdd_hhnnss', Now);
  full := PathJoin(dir, name + e);
  n := 1;
  while FileExistsU(full) do
  begin
    Inc(n);
    full := PathJoin(dir, name + '_' + IntToStr(n) + e);
  end;
  if not WriteFileText(full, string(raw)) then
  begin
    err := Tr('写入图片副本失败：', 'Cannot save image copy: ') + full;
    Exit;
  end;
  stored := full;
  Result := True;
end;

{ =========================================================
   图像解码 / 缩放 / 编码
  ========================================================= }

{ 按文件头判断真实格式。项目里的图片常常扩展名跟内容对不上
  （JPEG 存成 .png、BMP 存成 .png 都很常见），只看后缀会解出
  "Wrong image format"，所以这里以字节头为准。 }
function SniffImageKind(const path: string): string;
var
  fs: TFileStream;
  b: array[0..7] of Byte;
  n: Integer;
begin
  Result := '';
  if not FileExistsU(path) then
    Exit;
  try
    fs := TFileStream.Create(path, fmOpenRead or fmShareDenyWrite);
  except
    Exit;
  end;
  try
    n := fs.Read(b, SizeOf(b));
  finally
    fs.Free;
  end;
  if (n >= 2) and (b[0] = $FF) and (b[1] = $D8) then
    Exit('jpeg');
  if n >= 4 then
  begin
    if (b[0] = $89) and (b[1] = $50) and (b[2] = $4E) and (b[3] = $47) then
      Exit('png');
    if (b[0] = Ord('G')) and (b[1] = Ord('I')) and (b[2] = Ord('F')) and (b[3] = Ord('8')) then
      Exit('gif');
    if (b[0] = Ord('B')) and (b[1] = Ord('M')) then
      Exit('bmp');
  end;
end;

function LoadImage(const path: string; out img: TFPMemoryImage; out err: string): Boolean;
var
  e, k: string;
  r: TFPCustomImageReader;
  jr: TFPReaderJPEG;
  fs: TFileStream;
  pt: TPoint;
  px: Int64;
begin
  Result := False;
  img := nil;
  err := '';
  e := LowerU(ExtractFileExt(path));
  { 后缀不可信：JPEG 存成 .png 时按后缀会挑 PNG 解码器，报 Wrong image format }
  k := SniffImageKind(path);
  if k = 'jpeg' then
    e := '.jpg'
  else if k <> '' then
    e := '.' + k;
  if not FileExistsU(path) then
  begin
    err := Tr('图片不存在：', 'Image not found: ') + path;
    Exit;
  end;

  if (e = '.jpg') or (e = '.jpeg') then
  begin
    { JPEG 先用 ImageSize 读尺寸：手机拍的 6000×4000 全解出来是 96 MB，
      32 位进程里很容易把界面一起拖垮。超过上限直接拒绝，超大的降一档解。 }
    jr := TFPReaderJPEG.Create;
    try
      jr.Scale := jsFullSize;
      try
        fs := TFileStream.Create(path, fmOpenRead or fmShareDenyWrite);
        try
          pt := TFPReaderJPEG.ImageSize(fs);
        finally
          fs.Free;
        end;
      except
        pt.X := 0;
        pt.Y := 0;
      end;
      if (pt.X > 0) and (pt.Y > 0) then
      begin
        px := Int64(pt.X) * pt.Y;
        if px > visionMaxPixels then
        begin
          err := Format(Tr('图片太大（%d×%d，约 %d 万像素），超过 %d 万像素上限；请先缩小再读',
            'Image too large (%d x %d, ~%d MPix); the limit is %d MPix. Downscale it first.'),
            [pt.X, pt.Y, px div 10000, visionMaxPixels div 10000]);
          Exit;
        end;
        if (pt.X > 7000) or (pt.Y > 7000) then
          jr.Scale := jsQuarter
        else if (pt.X > 3500) or (pt.Y > 3500) then
          jr.Scale := jsHalf;
      end;
      r := jr;
      img := TFPMemoryImage.Create(0, 0);
      try
        try
          img.LoadFromFile(path, r);
        except
          on E: Exception do
          begin
            FreeAndNil(img);
            err := Tr('解码 JPEG 失败：', 'Cannot decode JPEG: ') + E.Message;
            Exit;
          end;
        end;
      finally
        r := nil;      // jr 由下面的 Free 统一处理
      end;
    finally
      jr.Free;
    end;
  end
  else
  begin
    if e = '.png' then
      r := TFPReaderPNG.Create
    else if e = '.bmp' then
      r := TFPReaderBMP.Create
    else if e = '.gif' then
      r := TFPReaderGIF.Create
    else
    begin
      err := Tr('不支持的图片格式：', 'Unsupported image type: ') + e +
        Tr('（支持 png / jpg / bmp / gif）', ' (png / jpg / bmp / gif)');
      Exit;
    end;
    try
      img := TFPMemoryImage.Create(0, 0);
      try
        try
          img.LoadFromFile(path, r);
        except
          on E: Exception do
          begin
            FreeAndNil(img);
            err := Tr('解码图片失败：', 'Cannot decode image: ') + E.Message;
            Exit;
          end;
        end;
      finally
        r.Free;
      end;
    except
      FreeAndNil(img);
      raise;
    end;
  end;

  if (img = nil) or (img.Width <= 0) or (img.Height <= 0) then
  begin
    FreeAndNil(img);
    err := Tr('图片尺寸无效：', 'Invalid image size: ') + path;
    Exit;
  end;
  Result := True;
end;

{ 最近邻缩放：只写目标像素，源图按步长取样。
  图像工具是一次性动作，宁可快一点糙一点，也别让人等两三秒。 }
function ScaleImage(src: TFPMemoryImage; maxSide: Integer): TFPMemoryImage;
var
  dw, dh, x, y, sx, sy: Integer;
  longSide: Integer;
begin
  longSide := src.Width;
  if src.Height > longSide then
    longSide := src.Height;
  if longSide <= maxSide then
    Exit(nil);              // 不需要缩放，调用方用原图

  if src.Width >= src.Height then
  begin
    dw := maxSide;
    dh := src.Height * maxSide div src.Width;
  end
  else
  begin
    dh := maxSide;
    dw := src.Width * maxSide div src.Height;
  end;
  if dw < 1 then dw := 1;
  if dh < 1 then dh := 1;
  Result := TFPMemoryImage.Create(dw, dh);
  try
    for y := 0 to dh - 1 do
    begin
      sy := y * src.Height div dh;
      for x := 0 to dw - 1 do
      begin
        sx := x * src.Width div dw;
        Result.Colors[x, y] := src.Colors[sx, sy];
      end;
    end;
  except
    Result.Free;
    raise;
  end;
end;

{ 调试用：-dDEBUG_VISION 编译、并把 WXD_VISION_LOG 指向一个文件时，把
  「加载 → 缩放 → 编码」每一步的结果追加进去。图片看不见时最常见的谜面是
  「明明能打开，却说编码失败」，光看返回值猜不出来是哪一步。
  不加宏时整个函数是空的，发布版没有开销。 }
procedure EncLog(const s: string);
{$ifdef DEBUG_VISION}
var
  fn: string;
  f: Text;
{$endif}
begin
  {$ifdef DEBUG_VISION}
  fn := Trim(SysUtils.GetEnvironmentVariable('WXD_VISION_LOG'));
  if fn = '' then
    Exit;
  try
    AssignFile(f, fn);
    if FileExists(fn) then
      Append(f)
    else
      Rewrite(f);
    WriteLn(f, FormatDateTime('hh:nn:ss.zzz', Now), ' ', s);
    CloseFile(f);
  except
  end;
  {$endif}
end;

function EncodeBytes(img: TFPMemoryImage; quality: Integer;
  usePng: Boolean; out bytes: RawByteString; out mime: string): Boolean;
var
  tmp, ext: string;
  w: TFPCustomImageWriter;
  wj: TFPWriterJPEG;
  wp: TFPWriterPNG;
begin
  Result := False;
  bytes := '';
  if usePng then
    ext := '.png'
  else
    ext := '.jpg';
  tmp := PathJoin(TempPathU, 'wzximg_' + IntToStr(GetTickCount) +
    '_' + IntToStr(Random(100000)) + ext);
  try
    if usePng then
    begin
      wp := TFPWriterPNG.Create;
      wp.Indexed := False;
      wp.WordSized := False;
      w := wp;
      mime := 'image/png';
    end
    else
    begin
      wj := TFPWriterJPEG.Create;
      if quality < 1 then quality := 1;
      if quality > 100 then quality := 100;
      wj.CompressionQuality := quality;
      w := wj;
      mime := 'image/jpeg';
    end;
    try
      try
        img.SaveToFile(tmp, w);
      except
        on E: Exception do
        begin
          {$ifdef DEBUG_VISION}
          EncLog(Format('encode %s %dx%d q=%d -> 异常 %s: %s',
            [ext, img.Width, img.Height, quality, E.ClassName, E.Message]));
          {$endif}
          Exit;
        end;
      end;
    finally
      w.Free;
    end;
    Result := ReadRawFile(tmp, bytes);
    {$ifdef DEBUG_VISION}
    EncLog(Format('encode %s %dx%d q=%d -> ok=%s size=%d tmp=[%s]',
      [ext, img.Width, img.Height, quality, BoolToStr(Result, True),
       Length(bytes), tmp]));
    {$endif}
  finally
    RemoveFileU(tmp);
  end;
end;

{ 这张图像不像「界面 / 图表 / 线稿」——白底多、颜色种类少。
  用途：决定要不要先试一次 PNG。界面截图用 PNG 往往只有 JPEG 的一半，
  而且无损；照片则反过来，PNG 可能是 JPEG 的五倍。

  以前靠扩展名判断（源是 .png 就优先 PNG），但截图现在统一存 .jpg，
  这条线索没了，只能看内容本身。

  采样 20×20 = 400 个点，数不同颜色：超过 24 种就当照片。
  400 次 Colors[] 是几十微秒的事，比「干脆编一张 PNG 看看多大」便宜几百倍
  —— 后者对 1600×1200 的照片要白花一秒多。

  注意：JPEG 源的界面图颜色会被压成 50+ 种（白底抖成 254/253/…），
  这里会判成「照片」不走 PNG —— 这是对的，不是漏判。实测这种图
  PNG 编码 1355 KB、JPEG 只有 376 KB：JPEG 解码后的块效应数据
  用 PNG 无损压极不划算。原生 PNG 源（13 色）才走 PNG（154 vs 399 KB）。
  换句话说「双编取小」在有 PNG 机会时会自动兜底，这里宁可不试。 }
function LooksLikeUiShot(img: TFPMemoryImage): Boolean;
const
  gridN = 20;
  maxColors = 24;
var
  seen: array[0..32] of LongWord;
  seenN, i, j, k, x, y: Integer;
  c: LongWord;
  dup: Boolean;
begin
  seenN := 0;
  for j := 0 to gridN - 1 do
    for i := 0 to gridN - 1 do
    begin
      x := (img.Width - 1) * i div gridN;
      y := (img.Height - 1) * j div gridN;
      with img.Colors[x, y] do
        c := (LongWord(Red shr 8) shl 16) or (LongWord(Green shr 8) shl 8) or
          (Blue shr 8);
      dup := False;
      for k := 0 to seenN - 1 do
        if seen[k] = c then
        begin
          dup := True;
          Break;
        end;
      if not dup then
      begin
        if seenN > maxColors then
          Exit(False);
        seen[seenN] := c;
        Inc(seenN);
      end;
    end;
  Result := True;
end;

{ 编码到字节上限里：
   先用 JPEG 走质量 88/76/64；还大就缩一档尺寸（1600 → 1200 → 900 …）。
   原图是 PNG（截图 / 线稿）时先试一次 PNG：文字边缘更干净；
   但 PNG 往往比 JPEG 大好几倍，放不下就老实回 JPEG。 }
function EncodeUnderLimit(img: TFPMemoryImage; maxBytes: Integer; preferPng: Boolean;
  out bytes: RawByteString; out mime: string; out w, h, nbytes: Integer): Boolean;
const
  Qualities: array[0..2] of Integer = (88, 76, 64);
var
  side, i, longSide: Integer;
  cur, scaled: TFPMemoryImage;
  pngTried, tryPng: Boolean;
  pngOk, jpgOk: Boolean;
  pngBytes, jpgBytes: RawByteString;
  pngMime2, jpgMime2: string;
begin
  Result := False;
  bytes := '';
  mime := '';
  w := 0;
  h := 0;
  nbytes := 0;
  if maxBytes < 1024 then
    maxBytes := visionMinKB * 1024;

  longSide := img.Width;
  if img.Height > longSide then
    longSide := img.Height;
  side := longSide;
  if side > visionMaxSide then
    side := visionMaxSide;
  { 小图必须也走一轮。while 的条件是 side >= visionMinSide，
    如果图片本身比这个下限还小（比如 325×232 的框选截图），循环体
    一次都不执行，bytes 一直是空的，最后报「图片编码失败」 ——
    用户拿一张 325×232 的图正好撞上。这里只是把起点抬到下限，
    ScaleImage 碰到「不需要缩放」会返回 nil，cur 仍然是原图，不会放大。 }
  if side < visionMinSide then
    side := visionMinSide;
  pngTried := False;
  { 源是 .png，或者内容看着像界面图（截图现在存 .jpg，不能再靠扩展名） }
  tryPng := preferPng or LooksLikeUiShot(img);

  while side >= visionMinSide do
  begin
    scaled := ScaleImage(img, side);
    if scaled <> nil then
      cur := scaled
    else
      cur := img;
    try
      if tryPng and (not pngTried) then
      begin
        pngTried := True;
        { PNG 和 JPEG 各编一次取小的那个，而不是假定 PNG 一定赢：
          源本来就是 JPEG 时（截图现在存 .jpg），解码后的像素带着块效应，
          PNG 无损编码这种「脏」数据反而可能更大。编出来比一比最省心 ——
          对界面图这两次编码都很快（压缩率高），照片根本不会走到这里
          （LooksLikeUiShot 直接判掉了）。 }
        pngOk := EncodeBytes(cur, 0, True, pngBytes, pngMime2);
        jpgOk := EncodeBytes(cur, Qualities[0], False, jpgBytes, jpgMime2);
        if pngOk and (Length(pngBytes) <= maxBytes) then
        begin
          if jpgOk and (Length(jpgBytes) <= maxBytes) and
            (Length(jpgBytes) < Length(pngBytes)) then
          begin
            bytes := jpgBytes;
            mime := jpgMime2;
          end
          else
          begin
            bytes := pngBytes;
            mime := pngMime2;
          end;
          w := cur.Width;
          h := cur.Height;
          nbytes := Length(bytes);
          Exit(True);
        end
        else if jpgOk and (Length(jpgBytes) <= maxBytes) then
        begin
          bytes := jpgBytes;
          mime := jpgMime2;
          w := cur.Width;
          h := cur.Height;
          nbytes := Length(bytes);
          Exit(True);
        end;
      end;
      for i := Low(Qualities) to High(Qualities) do
      begin
        if EncodeBytes(cur, Qualities[i], False, bytes, mime) and
           (Length(bytes) <= maxBytes) then
        begin
          w := cur.Width;
          h := cur.Height;
          nbytes := Length(bytes);
          Exit(True);
        end;
      end;
    finally
      if scaled <> nil then
        scaled.Free;
    end;
    side := side * 3 div 4;
  end;

  { 已经压到最小还超：把最后一版交出去（调用方在文字里注明超限），
    总比让模型什么都看不见强。 }
  if Length(bytes) > 0 then
  begin
    w := img.Width;
    h := img.Height;
    nbytes := Length(bytes);
    Result := True;
  end;
end;

{ =========================================================
   data URI + 小缓存
  ========================================================= }

type
  TVisionCacheEntry = record
    Key: string;
    URI: string;
    Mime: string;
    W, H, Bytes: Integer;
  end;

var
  { 单元级变量不能用 nil 初始化（类实例不是常量），改到 initialization 段 Create。 }
  GCacheLock: TCriticalSection;
  GCache: array of TVisionCacheEntry;

function CacheFind(const key: string; out e: TVisionCacheEntry): Boolean;
var
  i: Integer;
begin
  Result := False;
  if GCacheLock = nil then
    Exit;
  GCacheLock.Enter;
  try
    for i := 0 to High(GCache) do
      if GCache[i].Key = key then
      begin
        e := GCache[i];
        Exit(True);
      end;
  finally
    GCacheLock.Leave;
  end;
end;

procedure CachePut(const e: TVisionCacheEntry);
var
  n, i: Integer;
begin
  if GCacheLock = nil then
    Exit;
  GCacheLock.Enter;
  try
    if Length(GCache) >= 12 then
    begin
      { 简单 FIFO：图片数据太大，不搞 LRU 那套，够用就行。
        记录里有 string，必须逐条赋值（refcount 要跟着走），不能用 Move。 }
      n := Length(GCache) - 1;
      for i := 0 to n - 1 do
        GCache[i] := GCache[i + 1];
      SetLength(GCache, n);
    end;
    SetLength(GCache, Length(GCache) + 1);
    GCache[High(GCache)] := e;
  finally
    GCacheLock.Leave;
  end;
end;

function VisionDataURIOfFile(const path: string; maxBytes: Integer;
  out dataURI, mime: string; out w, h, nbytes: Integer; out err: string): Boolean;
var
  img: TFPMemoryImage;
  bytes: RawByteString;
  key: string;
  e: TVisionCacheEntry;
  preferPng: Boolean;
  age: Integer;
begin
  Result := False;
  dataURI := '';
  mime := '';
  w := 0;
  h := 0;
  nbytes := 0;
  err := '';
  if TrimU(path) = '' then
  begin
    err := Tr('图片路径为空', 'Empty image path');
    Exit;
  end;
  if maxBytes <= 0 then
    maxBytes := VisionLimitBytes;

  { 同一条消息在工具循环里会被反复发出去（每一步都要重发整个 messages），
    data URI 每次重算等于每次重读重压一张图，太浪费。按「路径 + 修改时间 + 上限」缓存。 }
  age := FileAge(path);
  key := LowerU(path) + '|' + IntToStr(age) + '|' + IntToStr(maxBytes);
  if CacheFind(key, e) then
  begin
    dataURI := e.URI;
    mime := e.Mime;
    w := e.W;
    h := e.H;
    nbytes := e.Bytes;
    Exit(True);
  end;

  if not LoadImage(path, img, err) then
    Exit;
  try
    preferPng := LowerU(ExtractFileExt(path)) = '.png';
    if not EncodeUnderLimit(img, maxBytes, preferPng, bytes, mime, w, h, nbytes) then
    begin
      err := Tr('图片编码失败：', 'Cannot encode image: ') + path;
      Exit;
    end;
  finally
    img.Free;
  end;
  if nbytes > maxBytes then
    err := Format(Tr('已压到最小仍超出上限（%s > %s），按超限发送',
      'Still over the limit after compression (%s > %s); sending anyway'),
      [HumanKB(nbytes), HumanKB(maxBytes)]);

  dataURI := 'data:' + mime + ';base64,' + B64Enc(bytes);
  e.Key := key;
  e.URI := dataURI;
  e.Mime := mime;
  e.W := w;
  e.H := h;
  e.Bytes := nbytes;
  CachePut(e);
  Result := True;
end;

{ =========================================================
   截屏
  ========================================================= }

var
  GFindTitle: string = '';
  GFindHwnd: HWND = 0;

function EnumTitleProc(h: HWND; lParam: LPARAM): BOOL; stdcall;
var
  len: Integer;
  buf: UnicodeString;
  t: string;
begin
  Result := True;
  if not IsWindowVisible(h) then
    Exit;
  len := GetWindowTextLengthW(h);
  if len <= 0 then
    Exit;
  SetLength(buf, len + 1);
  GetWindowTextW(h, PWideChar(buf), len + 1);
  SetLength(buf, len);
  t := LowerU(WideToU(PWideChar(buf)));
  if (t <> '') and (Pos(GFindTitle, t) > 0) then
  begin
    GFindHwnd := h;
    Result := False;         // 找到第一个就停
  end;
end;

function FindWindowByTitle(const title: string): HWND;
begin
  GFindTitle := LowerU(TrimU(title));
  GFindHwnd := 0;
  if GFindTitle = '' then
    Exit(0);
  EnumWindows(@EnumTitleProc, 0);
  Result := GFindHwnd;
end;

{ 把 srcDC 上的一块区域缩到 maxSide 以内，转成 TFPMemoryImage。
   StretchBlt 一次搞定缩放（HALFTONE 质量够用），后面就不用对大图做逐像素采样。 }
function CaptureDCToImage(srcDC: HDC; sx, sy, sw, sh, maxSide: Integer;
  out img: TFPMemoryImage; out err: string): Boolean;
var
  mdc: HDC;
  bmp, old: HBITMAP;
  bi: BITMAPINFO;
  bits: Pointer;
  dw, dh, stride, x, y: Integer;
  p: PByte;
  c: TFPColor;
begin
  Result := False;
  img := nil;
  err := '';
  if (sw <= 0) or (sh <= 0) then
  begin
    err := Tr('截取区域为空', 'Empty capture area');
    Exit;
  end;

  dw := sw;
  dh := sh;
  { maxSide <= 0 表示不缩放（wxsnip 的遮罩底图要原尺寸，缩放会让选区错位） }
  if maxSide > 0 then
  begin
    if (sw >= sh) and (sw > maxSide) then
    begin
      dw := maxSide;
      dh := sh * maxSide div sw;
    end
    else if (sh > maxSide) and (sh > sw) then
    begin
      dh := maxSide;
      dw := sw * maxSide div sh;
    end;
  end;
  if dw < 1 then dw := 1;
  if dh < 1 then dh := 1;

  mdc := CreateCompatibleDC(srcDC);
  if mdc = 0 then
  begin
    err := Tr('截图失败：CreateCompatibleDC', 'Capture failed: CreateCompatibleDC');
    Exit;
  end;
  try
    ZeroMemory(@bi, SizeOf(bi));
    bi.bmiHeader.biSize := SizeOf(BITMAPINFOHEADER);
    bi.bmiHeader.biWidth := dw;
    bi.bmiHeader.biHeight := -dh;          // 负数 = 自上而下，跟屏坐标一致
    bi.bmiHeader.biPlanes := 1;
    bi.bmiHeader.biBitCount := 32;
    bi.bmiHeader.biCompression := BI_RGB;
    bits := nil;
    bmp := CreateDIBSection(mdc, bi, DIB_RGB_COLORS, bits, 0, 0);
    if (bmp = 0) or (bits = nil) then
    begin
      if bmp <> 0 then
        DeleteObject(bmp);
      err := Tr('截图失败：CreateDIBSection', 'Capture failed: CreateDIBSection');
      Exit;
    end;
    old := SelectObject(mdc, bmp);
    try
      SetStretchBltMode(mdc, HALFTONE);
      SetBrushOrgEx(mdc, 0, 0, nil);
      if not StretchBlt(mdc, 0, 0, dw, dh, srcDC, sx, sy, sw, sh, SRCCOPY) then
      begin
        err := Tr('截图失败：StretchBlt 返回 0', 'Capture failed: StretchBlt returned 0');
        Exit;
      end;

      { 像素拷贝必须在这块 DIB section 还活着的时候做完。
         bits 指向的内存属于位图本身，DeleteObject 一执行它就是野指针 ——
         「先删位图再读 bits」的写法在调试版里读到的是内核留下的旧数据，
         Release 版里直接访问违例，表现就是截图永远失败。 }
      img := TFPMemoryImage.Create(dw, dh);
      try
        stride := dw * 4;
        for y := 0 to dh - 1 do
        begin
          p := PByte(bits) + y * stride;
          for x := 0 to dw - 1 do
          begin
            c.Blue := p[0] * 257;
            c.Green := p[1] * 257;
            c.Red := p[2] * 257;
            c.Alpha := alphaOpaque;
            img.Colors[x, y] := c;
            Inc(p, 4);
          end;
        end;
        Result := True;
      except
        FreeAndNil(img);
        err := Tr('截图转位图失败', 'Cannot build the captured image');
      end;
    finally
      { 先把位图从 DC 里摘出来再删，否则 DeleteObject 会失败并留下一个泄漏 }
      SelectObject(mdc, old);
      DeleteObject(bmp);
    end;
  finally
    DeleteDC(mdc);
  end;
end;

{ 整张图是不是一个纯色。用来识破「PrintWindow 返回成功、画出来却是白板」
  这种情况：某些窗口（LCL 自绘、Chromium 系、部分 DirectComposition 应用）
  会让 PrintWindow 在「不渲染」的情况下照样返回 1，此时它画出来是一块纯色。
  不看内容直接发出去，模型收到的就是一张白图，还以为是用户那边空着。

  只看 7 个采样点（四角 + 中心 + 两条边的中点），不逐像素扫：
  真正的窗口不可能这 7 个点全同色，而逐像素扫一张 1600×900 的图在截屏
  这条路径上纯属浪费。 }
function ImageLooksSolid(img: TFPMemoryImage): Boolean;
var
  w, h: Integer;
  c0: TFPColor;

  function Same(x, y: Integer): Boolean;
  var
    c: TFPColor;
  begin
    c := img.Colors[x, y];
    Result := (c.Red = c0.Red) and (c.Green = c0.Green) and
      (c.Blue = c0.Blue);
  end;

begin
  Result := False;
  if img = nil then
    Exit;
  w := img.Width;
  h := img.Height;
  if (w < 3) or (h < 3) then
    Exit;
  c0 := img.Colors[0, 0];
  Result := Same(w - 1, 0) and Same(0, h - 1) and Same(w - 1, h - 1) and
    Same(w div 2, h div 2) and Same(w div 2, 0) and Same(0, h div 2) and
    Same(w - 1, h div 2);
end;

{ 窗口是不是被别的窗口盖住了。取 5 个采样点看 WindowFromPoint 落在谁身上，
  落在本窗口（或它的子窗口）上就算没被盖住；全都不在，就是被挡住了。
  为什么要在「退回屏幕截取」之前问这一句：屏幕截取拿到的是**那个位置上的画面**，
  窗口被挡住时截到的是别人的窗口 —— 静悄悄把别人的画面发给模型，
  比报一句「被挡住了」糟糕得多。 }
function WindowCovered(wh: HWND; const r: TRect): Boolean;
var
  xs, ys: array[0..4] of Integer;
  i: Integer;
  w, h: Integer;
  hit: HWND;
  pt: TPoint;
begin
  Result := True;
  w := r.Right - r.Left;
  h := r.Bottom - r.Top;
  if (w <= 0) or (h <= 0) then
    Exit;
  { 中心 + 四个四分点。不用 Point() 构造：这个单元没引 Types，Windows 里也
    没有同名函数，直接填字段最省事。 }
  xs[0] := r.Left + w div 2;      ys[0] := r.Top + h div 2;
  xs[1] := r.Left + w div 4;      ys[1] := r.Top + h div 4;
  xs[2] := r.Left + w * 3 div 4;  ys[2] := r.Top + h div 4;
  xs[3] := r.Left + w div 4;      ys[3] := r.Top + h * 3 div 4;
  xs[4] := r.Left + w * 3 div 4;  ys[4] := r.Top + h * 3 div 4;
  for i := 0 to High(xs) do
  begin
    pt.X := xs[i];
    pt.Y := ys[i];
    hit := WindowFromPoint(pt);
    if hit = 0 then
      Continue;
    { 点在标题栏/客户区上拿到的可能是子窗口，往上找到根窗口再比 }
    if (hit = wh) or (GetAncestor(hit, GA_ROOT) = wh) then
      Exit(False);
  end;
end;

procedure PhysicalDesktopSize(out w, h: Integer);
var
  dc: HDC;
begin
  w := 0;
  h := 0;
  { DESKTOPHORZRES 给的是「桌面真实像素」，正好绕开 DPI 虚拟化。
    HORZRES 不行：它和 GetSystemMetrics 一样按逻辑像素回答。 }
  dc := GetDC(0);
  if dc <> 0 then
  begin
    w := GetDeviceCaps(dc, DESKTOPHORZRES);
    h := GetDeviceCaps(dc, DESKTOPVERTRES);
    ReleaseDC(0, dc);
  end;
  { 老驱动 / 远程桌面会话里这两个值可能是 0，退回系统指标（此时起码不会更糟）}
  if (w <= 0) or (h <= 0) then
  begin
    w := GetSystemMetrics(SM_CXVIRTUALSCREEN);
    h := GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if w <= 0 then
      w := GetSystemMetrics(SM_CXSCREEN);
    if h <= 0 then
      h := GetSystemMetrics(SM_CYSCREEN);
  end;
end;

procedure PhysicalVirtualScreenRect(out x, y, w, h: Integer);
var
  lx, ly, lw, lh, pw, ph: Integer;
begin
  lx := GetSystemMetrics(SM_XVIRTUALSCREEN);
  ly := GetSystemMetrics(SM_YVIRTUALSCREEN);
  lw := GetSystemMetrics(SM_CXVIRTUALSCREEN);
  lh := GetSystemMetrics(SM_CYVIRTUALSCREEN);
  if (lw <= 0) or (lh <= 0) then
  begin
    lx := 0;
    ly := 0;
    lw := GetSystemMetrics(SM_CXSCREEN);
    lh := GetSystemMetrics(SM_CYSCREEN);
  end;
  PhysicalDesktopSize(pw, ph);
  { 物理 / 逻辑的比值就是缩放比（100% = 1、150% = 1.5、200% = 2）。
    原点也要一起乘：副屏在负坐标上时，不乘就差出一整屏。 }
  if (pw > 0) and (ph > 0) and (lw > 0) and (lh > 0) then
  begin
    x := Round(lx * (pw / lw));
    y := Round(ly * (ph / lh));
    w := pw;
    h := ph;
  end
  else
  begin
    x := lx;
    y := ly;
    w := lw;
    h := lh;
  end;
end;

type
  TSetThreadDpiAwarenessContextFn = function(ctx: THandle): THandle; stdcall;

{ SetThreadDpiAwarenessContext 是 Win10 1607 才有的，XP/7 上根本导不出。
  为了它把整个单元改成静态链接不值得，按名字取地址，取不到就当没有。 }
function DpiCtxCall(ctx: THandle): THandle;
var
  h: HMODULE;
  fn: TSetThreadDpiAwarenessContextFn;
begin
  Result := 0;
  h := GetModuleHandle('user32.dll');
  if h = 0 then
    Exit;
  fn := TSetThreadDpiAwarenessContextFn(GetProcAddress(h, 'SetThreadDpiAwarenessContext'));
  if not Assigned(fn) then
    Exit;
  Result := fn(ctx);
end;

function DpiScaleFactor: Double;
var
  lw, lh, pw, ph: Integer;
begin
  lw := GetSystemMetrics(SM_CXVIRTUALSCREEN);
  lh := GetSystemMetrics(SM_CYVIRTUALSCREEN);
  PhysicalDesktopSize(pw, ph);
  if (lw > 0) and (lh > 0) and (pw > 0) and (ph > 0) then
    Result := pw / lw
  else
    Result := 1;
end;

function EnterPhysicalDpi: THandle;
begin
  { -4 = PER_MONITOR_AWARE_V2（非客户区也按真实 DPI 画），
    -3 = PER_MONITOR_AWARE（1607 上的备胎）。
    返回 0 表示失败，调用方据此决定走「按比例换算」的老路。 }
  Result := DpiCtxCall(THandle(PtrInt(-4)));
  if Result = 0 then
    Result := DpiCtxCall(THandle(PtrInt(-3)));
end;

procedure LeavePhysicalDpi(old: THandle);
begin
  { 传 0 进去等于切成「不支持」，会把整个进程的坐标口径弄乱 —— 必须判掉 }
  if old <> 0 then
    DpiCtxCall(old);
end;

function CaptureWindow(wh: HWND; maxSide: Integer; out img: TFPMemoryImage;
  out err: string): Boolean;
var
  r: TRect;
  wdc, sdc: HDC;
  bmp, old: HBITMAP;
  w, h: Integer;
  sc: Double;
  ok: Boolean;
begin
  Result := False;
  img := nil;
  err := '';
  { 最小化的窗口 IsWindowVisible 仍为真，但 GetWindowRect 回的是
    (-32000, -32000, 160, 28)，照这个矩形去 StretchBlt 只会得到
    「返回 0」。直接说清楚，别让调用方（尤其模型）猜。 }
  if IsIconic(wh) then
  begin
    err := Tr('窗口已最小化，先让它恢复正常大小再截',
      'The window is minimized; restore it before capturing');
    Exit;
  end;
  if not GetWindowRect(wh, r) then
  begin
    err := Tr('读不到窗口位置', 'Cannot read the window rect');
    Exit;
  end;
  w := r.Right - r.Left;
  h := r.Bottom - r.Top;
  if (w <= 0) or (h <= 0) then
  begin
    err := Tr('窗口已最小化或尺寸为 0', 'The window is minimized or has no size');
    Exit;
  end;

  { 先 PrintWindow：窗口被别的窗口挡住时也能截到它自己。
    它有两种失败法：返回 0（老系统 / 不支持的控件），和返回 1 但画出一块
    纯色（不渲染的窗口，实测 LCL 自绘窗口就是这样）。两种都退回屏幕区域截取，
    否则模型会收到一张白图。 }
  sdc := GetDC(0);
  if sdc = 0 then
  begin
    err := Tr('拿不到屏幕 DC', 'Cannot get the screen DC');
    Exit;
  end;
  try
    wdc := CreateCompatibleDC(sdc);
    if wdc <> 0 then
    begin
      bmp := CreateCompatibleBitmap(sdc, w, h);
      if bmp <> 0 then
      begin
        old := SelectObject(wdc, bmp);
        try
          { 关键：位图必须一直选在 wdc 里，直到 CaptureDCToImage 把像素读走。
            以前是先 SelectObject(wdc, old) 再读，那时 wdc 里挂的已经是
            1×1 的默认位图，读出来自然是一片空白 —— 看起来像「PrintWindow
            画不出内容」，其实是自己的顺序错了。 }
          ok := PrintWindow(wh, wdc, PW_RENDERFULLCONTENT);
          if ok then
          begin
            Result := CaptureDCToImage(wdc, 0, 0, w, h, maxSide, img, err);
            { 少数窗口（不响应 WM_PRINT 的）确实会画成一块纯色。那时再试一次
              经典 WM_PRINT（flag 0）：PW_RENDERFULLCONTENT 是给 DWM 合成
              窗口用的，普通 GDI 窗口有时只有 flag 0 才出内容。 }
            if Result and ImageLooksSolid(img) then
            begin
              FreeAndNil(img);
              Result := False;
              err := '';
              if PrintWindow(wh, wdc, 0) then
              begin
                Result := CaptureDCToImage(wdc, 0, 0, w, h, maxSide, img, err);
                if Result and ImageLooksSolid(img) then
                begin
                  FreeAndNil(img);
                  Result := False;
                  err := '';
                end;
              end;
            end;
          end;
        finally
          SelectObject(wdc, old);
          DeleteObject(bmp);
        end;
      end;
      DeleteDC(wdc);
    end;
    if not Result then
    begin
      if WindowCovered(wh, r) then
      begin
        err := Tr('这个窗口被其他窗口挡住了，截不到它自己的画面；先把它切到前台（或最小化挡住它的窗口）再试',
          'The window is covered by another window, so its own content cannot be captured; bring it to the front first');
        Exit;
      end;
      { GetWindowRect 给的是逻辑坐标，屏幕 DC 是物理像素 —— 这里要换算，
        否则截到的是窗口左上角之外的一块空白。进程本身 DPI 感知时 sc=1。 }
      sc := DpiScaleFactor;
      Result := CaptureDCToImage(sdc, Round(r.Left * sc), Round(r.Top * sc),
        Round(w * sc), Round(h * sc), maxSide, img, err);
    end;
  finally
    ReleaseDC(0, sdc);
  end;
end;

function NewShotPath(const workDir: string): string;
begin
  { 秒级时间戳：同一秒内连按两次会撞名，但截图是人工操作，撞不上；
    真撞上也只是覆盖上一张，不影响消息里那条路径（它已经被读走了）。 }
  { 存 JPEG 不存 PNG：一张 1600×900 的界面截图，PNG 常在 200~400KB，
    JPEG 质量 92 大约 100~150KB，压到「单张上限」时也少掉一档重采样。
    代价是文字边缘略软，但模型读图不看像素完美。 }
  Result := PathJoin(ImagesDirOf(workDir),
    'shot_' + FormatDateTime('yyyymmdd_hhnnss', Now) + '.jpg');
end;

function SaveImageFile(img: TFPMemoryImage; const path: string;
  out err: string): Boolean;
var
  w: TFPCustomImageWriter;
  wp: TFPWriterPNG;
  wj: TFPWriterJPEG;
begin
  Result := False;
  err := '';
  if not EnsureDir(ExtractFileDir(path)) then
  begin
    err := Tr('创建目录失败：', 'Cannot create folder: ') + ExtractFileDir(path);
    Exit;
  end;
  if LowerU(ExtractFileExt(path)) = '.jpg' then
  begin
    wj := TFPWriterJPEG.Create;
    { 截图里全是文字，质量压到 88 以下笔画边缘会发糊；92 在体积和清晰度
      之间比较稳，比 PNG 小一大截又不至于看不清小字。 }
    wj.CompressionQuality := 92;
    w := wj;
  end
  else
  begin
    wp := TFPWriterPNG.Create;
    wp.Indexed := False;
    wp.WordSized := False;
    w := wp;
  end;
  try
    try
      img.SaveToFile(path, w);
      Result := True;
    except
      on E: Exception do
        err := Tr('保存截图失败：', 'Cannot save the screenshot: ') + E.Message;
    end;
  finally
    w.Free;
  end;
end;

function ParseRegion(const s: string; out x, y, w, h: Integer): Boolean;
var
  parts: TStrArr;
  i: Integer;
begin
  Result := False;
  x := 0; y := 0; w := 0; h := 0;
  parts := SplitStr(ReplaceStr(TrimU(s), '，', ','), ',');
  if Length(parts) < 4 then
    Exit;
  for i := 0 to 3 do
    parts[i] := TrimU(parts[i]);
  x := StrToIntDef(parts[0], 0);
  y := StrToIntDef(parts[1], 0);
  w := StrToIntDef(parts[2], 0);
  h := StrToIntDef(parts[3], 0);
  Result := (w > 0) and (h > 0);
end;

function CaptureScreen(const mode, winTitle, region, saveAs, workDir: string;
  out path, err: string): Boolean;
var
  m: string;
  sdc: HDC;
  img: TFPMemoryImage;
  x, y, w, h, vx, vy, vw, vh: Integer;
  wh: HWND;      // 不能叫 hwnd：Object Pascal 不区分大小写，会和类型 HWND 撞名
  target: string;
begin
  Result := False;
  path := '';
  err := '';
  m := LowerU(TrimU(mode));
  if m = '' then
    m := 'screen';

  if m = 'window' then
  begin
    wh := FindWindowByTitle(winTitle);
    if wh = 0 then
    begin
      err := Tr('找不到标题包含「', 'No visible window with a title containing "') +
        TrimU(winTitle) + '」的可见窗口';
      Exit;
    end;
    if not CaptureWindow(wh, visionMaxSide, img, err) then
      Exit;
  end
  else if m = 'region' then
  begin
    if not ParseRegion(region, x, y, w, h) then
    begin
      err := Tr('region 格式应为 "x,y,w,h"（宽高必须大于 0）',
        'region must be "x,y,w,h" (width and height > 0)');
      Exit;
    end;
    { region 的坐标按**截图像素**解释，而不是窗口逻辑坐标：模型是从整屏截图
      上量出来的，两者必须同一套坐标系，否则在 200% 缩放的机器上偏一倍。 }
    sdc := GetDC(0);
    if sdc = 0 then
    begin
      err := Tr('拿不到屏幕 DC', 'Cannot get the screen DC');
      Exit;
    end;
    try
      if not CaptureDCToImage(sdc, x, y, w, h, visionMaxSide, img, err) then
        Exit;
    finally
      ReleaseDC(0, sdc);
    end;
  end
  else
  begin
    { 必须是物理矩形：按逻辑尺寸抓，200% 缩放下只拿到屏幕左上角四分之一，
      发给模型的「整屏截图」就是这么变成半张图的。 }
    PhysicalVirtualScreenRect(vx, vy, vw, vh);
    sdc := GetDC(0);
    if sdc = 0 then
    begin
      err := Tr('拿不到屏幕 DC', 'Cannot get the screen DC');
      Exit;
    end;
    try
      if not CaptureDCToImage(sdc, vx, vy, vw, vh, visionMaxSide, img, err) then
        Exit;
    finally
      ReleaseDC(0, sdc);
    end;
  end;

  try
    target := TrimU(saveAs);
    if target = '' then
      target := NewShotPath(workDir)
    else if not ((Length(target) > 1) and (target[2] = ':')) then
      target := PathJoin(workDir, target);
    if SaveImageFile(img, target, err) then
    begin
      path := target;
      Result := True;
    end;
  finally
    img.Free;
  end;
end;

function HumanKB(n: Integer): string;
begin
  if n >= 1024 * 1024 then
    Result := Format('%.1f MB', [n / (1024 * 1024)])
  else if n >= 1024 then
    Result := Format('%d KB', [n div 1024])
  else
    Result := IntToStr(n) + ' B';
end;

function VisionKBAt(index: Integer): Integer;
begin
  if (index < 0) or (index > High(visionKBOpts)) then
    Exit(visionDefaultKB);
  Result := visionKBOpts[index];
end;

function VisionKBIndex(kb: Integer): Integer;
var
  i, best, d, bd: Integer;
begin
  { 配置里可能是一个不在档位上的数（手改的 137）。取最接近的一档显示，
    而不是把整个下拉清空 —— 空着再保存就会把用户的设置悄悄改成默认值。 }
  kb := SanitizeVisionKB(kb);
  best := 0;
  bd := MaxInt;
  for i := 0 to High(visionKBOpts) do
  begin
    d := Abs(visionKBOpts[i] - kb);
    if d < bd then
    begin
      bd := d;
      best := i;
    end;
  end;
  Result := best;
end;

function VisionKBText(kb: Integer): string;
begin
  Result := IntToStr(SanitizeVisionKB(kb)) + ' KB';
end;

initialization
  Randomize;
  GCacheLock := TCriticalSection.Create;
  SetLength(GCache, 0);

finalization
  SetLength(GCache, 0);
  FreeAndNil(GCacheLock);

end.
