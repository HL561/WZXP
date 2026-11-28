unit wxschedule;
{ 定时任务：到点自动执行「一条提示词」（交给模型跑）或「一条本机命令」。

   落盘 <memory-root>/schedule.json，**只在 WZXP 运行时生效** —— 不注册系统
   计划任务、不驻留后台服务，否则用户机器上会多出一个看不见的常驻项，
   而它跑的又是能调用 shell 的东西。

   两种任务共用一个表，靠 Kind 区分：
     skPrompt  —— 到点把 Content 当用户消息发出去，模型照常干活；
     skCommand —— 到点直接用 RunShellCommand 跑 Content。
   **两类的结果都写进同一个固定会话**（ID 存在 schedule.json 的 session_id，
   第一次用时由界面建、标题固定「定时任务」）—— 不每次新建会话，历史在一个
   地方能连起来看；跑的时候也不切换当前会话、不占主界面的忙碌状态，用户手上
   正在进行的对话一个字都不动。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, DateUtils, fpjson, jsonparser, wxutil, wxjson, wxi18n;

type
  { 任务类型 }
  TSchedKind = (skPrompt, skCommand);
  { 重复方式：一次性 / 每天 / 工作日 / 每周指定几天 / 每隔 N 分钟 }
  TSchedRepeat = (srOnce, srDaily, srWeekdays, srWeekly, srInterval);

  TSchedTask = record
    ID: string;
    Title: string;
    Kind: TSchedKind;
    Content: string;        // 提示词文本 / 命令行
    RepeatMode: TSchedRepeat;
    TimeOfDay: string;      // 'HH:MM'；srInterval 不用
    WeekMask: Integer;      // bit0=周一 .. bit6=周日；srWeekly 用
    IntervalMin: Integer;   // srInterval 用
    Enabled: Boolean;
    Created: TDateTime;     // 0 = 未知
    LastRun: TDateTime;     // 0 = 从未运行
    RunCount: Integer;
    LastStatus: string;     // 'ok' / '失败：…' / '跳过：…'
  end;

  TSchedTaskArr = array of TSchedTask;
  TSchedIdxArr = array of Integer;

const
  schedMaxRuns = 9999;      // 只用来防空转，超出就归零重计

{ 全字段清零。含 string 字段的记录不能 FillChar（会破坏引用计数），
   统一走这个函数 }
function EmptyTask: TSchedTask;

function SchedKindKey(k: TSchedKind): string;
function SchedKindOf(const s: string): TSchedKind;

function SchedRepeatKey(r: TSchedRepeat): string;
function SchedRepeatOf(const s: string): TSchedRepeat;

{ 'HH:MM' / 'H:M' / '9:05' 都认，返回 False 表示写错了 }
function ParseHHMM(const s: string; out hh, mm: Integer): Boolean;

{ 位掩码转「一,三,五」这样的文字；空掩码返回空串 }
function WeekMaskText(mask: Integer): string;
{ 把 '1,3,5' 这类输入解析成掩码（1=周一 … 7=周日） }
function ParseWeekMask(const s: string; out mask: Integer): Boolean;
{ 掩码反向转成输入框用的 '1,3,5'（不是给人读的「周一、周三」，那是 WeekMaskText） }
function WeekMaskInput(mask: Integer): string;
function DefaultWeekMask: Integer;

{ 列表里那一行：「每天 09:00 · 标题」 }
function SchedLineText(const t: TSchedTask): string;
{ 重复方式的人话描述（不含标题） }
function SchedWhenText(const t: TSchedTask): string;

{ now 这一刻该不该跑；返回应触发的时刻，0 = 不该跑。
  判断依据是「该触发时刻已到 且 上次运行早于它」——不记 next_run，
  每次现算，所以程序关几天再开也只补最近这一次，不会连发一串。 }
function TaskDueAt(const t: TSchedTask; now: TDateTime): TDateTime;

{ 'YYYY-MM-DD HH:NN:SS' ↔ TDateTime，不走 locale（TryStrToDateTime 在
  zh-CN 的短日期格式下会认成 yyyy/m/d，跨机器不稳） }
function StampOf(d: TDateTime): string;
function ParseStamp(const s: string): TDateTime;

type
  TScheduleStore = class
  private
    FRoot: string;
    FTasks: TSchedTaskArr;
    FEnabled: Boolean;
    { 所有任务结果都写进这一个会话。空 = 还没建过，由界面在一个安全的时机
      （主线程）建好并把 ID 写回来。 }
    FSessionID: string;
    { 提示词任务跑的时候只带本轮、不把那个会话的历史一起发出去。默认关 ——
      开了之后每次都是独立的一问一答，长期高频任务不会把上下文越滚越长；
      记录本身照旧追加到会话里（见 wxagent 的 MergeSoloHistoryLocked）。 }
    FSolo: Boolean;
    function GetCount: Integer;
    function GetTask(i: Integer): TSchedTask;
    procedure SetTask(i: Integer; const t: TSchedTask);
    function FilePath: string;
  public
    constructor Create(const root: string);
    { 读盘。文件不存在算成功（空表）；坏 JSON 返回 False 并把 err 填上，
      此时内存里保持空表 —— 不要拿旧内容去覆盖用户的文件。 }
    function Load(out err: string): Boolean;
    function Save(out err: string): Boolean;
    { 建一条空白任务：ID/创建时间填好，重复方式给每天 09:00 }
    function NewTask: TSchedTask;
    function Add(const t: TSchedTask): Integer;
    procedure Update(i: Integer; const t: TSchedTask);
    procedure Delete(i: Integer);
    { 按 ID 找下标，找不到返回 -1。后台线程回来时表可能已经改过（用户删了、
      或在设置页重排了），所以收尾一律按 ID 定位，不要凭下标。 }
    function IndexOfID(const id: string): Integer;
    { 记一次运行：更新 LastRun/RunCount/LastStatus；一次性任务跑完自动停用 }
    procedure MarkRun(i: Integer; when: TDateTime; const status: string);
    { 只记「已经开始」：更新 LastRun / LastStatus，但**不动 RunCount**
      （跑完才算一次）。提示词任务在后台跑，先钉住 LastRun，免得同一个 tick
      或紧接着的下一个 tick 又把它捞出来跑第二遍。 }
    procedure MarkStart(i: Integer; when: TDateTime; const status: string);
    { 当前该跑的任务索引 }
    function DueIndexes(now: TDateTime): TSchedIdxArr;

    property Root: string read FRoot;
    property Enabled: Boolean read FEnabled write FEnabled;
    property SessionID: string read FSessionID write FSessionID;
    property Solo: Boolean read FSolo write FSolo;
    property Count: Integer read GetCount;
    property Items[i: Integer]: TSchedTask read GetTask write SetTask; default;
  end;

implementation

const
  cKindKeys: array[TSchedKind] of string = ('prompt', 'command');
  cRepeatKeys: array[TSchedRepeat] of string = ('once', 'daily', 'weekdays',
    'weekly', 'interval');
  cWeekZh: array[0..6] of string = ('一', '二', '三', '四', '五', '六', '日');
  cWeekEn: array[0..6] of string = ('Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun');

function EmptyTask: TSchedTask;
begin
  Result.ID := '';
  Result.Title := '';
  Result.Kind := skPrompt;
  Result.Content := '';
  Result.RepeatMode := srDaily;
  Result.TimeOfDay := '';
  Result.WeekMask := 0;
  Result.IntervalMin := 0;
  Result.Enabled := True;
  Result.Created := 0;
  Result.LastRun := 0;
  Result.RunCount := 0;
  Result.LastStatus := '';
end;

function SchedKindKey(k: TSchedKind): string;
begin
  Result := cKindKeys[k];
end;

function SchedKindOf(const s: string): TSchedKind;
var
  k: TSchedKind;
begin
  Result := skPrompt;
  for k := Low(TSchedKind) to High(TSchedKind) do
    if SameText(s, cKindKeys[k]) then
      Exit(k);
end;

function SchedRepeatKey(r: TSchedRepeat): string;
begin
  Result := cRepeatKeys[r];
end;

function SchedRepeatOf(const s: string): TSchedRepeat;
var
  r: TSchedRepeat;
begin
  Result := srDaily;
  for r := Low(TSchedRepeat) to High(TSchedRepeat) do
    if SameText(s, cRepeatKeys[r]) then
      Exit(r);
end;

function ParseHHMM(const s: string; out hh, mm: Integer): Boolean;
var
  p: Integer;
  a, b: string;
begin
  Result := False;
  hh := 0;
  mm := 0;
  p := Pos(':', s);
  if p < 2 then
    Exit;
  a := Trim(Copy(s, 1, p - 1));
  b := Trim(Copy(s, p + 1, Length(s) - p));
  if (a = '') or (b = '') then
    Exit;
  if not TryStrToInt(a, hh) then
    Exit;
  if not TryStrToInt(b, mm) then
    Exit;
  Result := (hh >= 0) and (hh <= 23) and (mm >= 0) and (mm <= 59);
  if not Result then
  begin
    hh := 0;
    mm := 0;
  end;
end;

function WeekMaskText(mask: Integer): string;
var
  i: Integer;
  parts: TStrArr;
  sep: string;
begin
  SetLength(parts, 0);
  if gLangEn then
    sep := ', '
  else
    sep := '、';
  for i := 0 to 6 do
    if (mask and (1 shl i)) <> 0 then
    begin
      SetLength(parts, Length(parts) + 1);
      if gLangEn then
        parts[High(parts)] := cWeekEn[i]
      else
        parts[High(parts)] := '周' + cWeekZh[i];
    end;
  Result := JoinStr(parts, sep);
end;

function ParseWeekMask(const s: string; out mask: Integer): Boolean;
var
  parts: TStrArr;
  i, n: Integer;
begin
  mask := 0;
  Result := True;
  parts := SplitStr(StringReplace(StringReplace(StringReplace(StringReplace(s, '、', ',', [rfReplaceAll]),
    '，', ',', [rfReplaceAll]), ' ', ',', [rfReplaceAll]), #9, ',', [rfReplaceAll]), ',');
  for i := 0 to High(parts) do
  begin
    if Trim(parts[i]) = '' then
      Continue;
    if not TryStrToInt(Trim(parts[i]), n) then
      Exit(False);
    if (n < 1) or (n > 7) then
      Exit(False);
    mask := mask or (1 shl (n - 1));
  end;
end;

function WeekMaskInput(mask: Integer): string;
var
  i: Integer;
  parts: TStrArr;
begin
  SetLength(parts, 0);
  for i := 0 to 6 do
    if (mask and (1 shl i)) <> 0 then
    begin
      SetLength(parts, Length(parts) + 1);
      parts[High(parts)] := IntToStr(i + 1);
    end;
  Result := JoinStr(parts, ',');
end;

function DefaultWeekMask: Integer;
begin
  Result := 1 shl 0;   // 周一
end;

function SchedWhenText(const t: TSchedTask): string;
var
  w: string;
begin
  Result := '';
  case t.RepeatMode of
    srOnce:
      Result := Tr('一次 ', 'once ') + t.TimeOfDay;
    srDaily:
      Result := Tr('每天 ', 'daily ') + t.TimeOfDay;
    srWeekdays:
      Result := Tr('工作日 ', 'weekdays ') + t.TimeOfDay;
    srWeekly:
      begin
        w := WeekMaskText(t.WeekMask);
        if w = '' then
          w := Tr('未选', 'none');
        Result := Tr('每周 ', 'weekly ') + w + ' ' + t.TimeOfDay;
      end;
    srInterval:
      Result := Tr('每 ', 'every ') + IntToStr(t.IntervalMin) + Tr(' 分钟', ' min');
  end;
end;

function SchedLineText(const t: TSchedTask): string;
var
  mark: string;
begin
  if t.Enabled then
    mark := '●'
  else
    mark := '○';
  Result := mark + ' ' + SchedWhenText(t);
  if Trim(t.Title) <> '' then
    Result := Result + ' · ' + t.Title;
end;

{ 今天（含 now 所在那天）是否符合重复方式的「日期」条件。
   srOnce / srDaily 恒 True —— 一次性任务的时间点校正由 TaskDueAt 处理。 }
function DayMatches(const t: TSchedTask; now: TDateTime): Boolean;
var
  dw, bit: Integer;
begin
  Result := True;
  if t.RepeatMode in [srOnce, srDaily] then
    Exit;
  // DayOfWeek: 1=周日, 2=周一 … 7=周六
  dw := DayOfWeek(now);
  case dw of
    2..6: bit := dw - 2;   // 周一=0 … 周五=4
    7: bit := 5;           // 周六
  else
    bit := 6;              // 周日
  end;
  if t.RepeatMode = srWeekdays then
    Result := bit <= 4
  else if t.RepeatMode = srWeekly then
    Result := (t.WeekMask and (1 shl bit)) <> 0;
end;

function TaskDueAt(const t: TSchedTask; now: TDateTime): TDateTime;
var
  hh, mm: Integer;
  d: TDateTime;
begin
  Result := 0;
  if not t.Enabled then
    Exit;
  if t.RepeatMode = srInterval then
  begin
    if t.IntervalMin <= 0 then
      Exit;
    if t.LastRun > 0 then
      d := IncMinute(t.LastRun, t.IntervalMin)
    else if t.Created > 0 then
      d := IncMinute(t.Created, t.IntervalMin)
    else
      d := now;
  end
  else
  begin
    if not ParseHHMM(t.TimeOfDay, hh, mm) then
      Exit;
    if not DayMatches(t, now) then
      Exit;
    d := Trunc(now) + EncodeTime(hh, mm, 0, 0);
    { 一次性任务的点早于创建时刻：顺延一天，避免「刚建好就立刻跑一遍」 }
    if (t.RepeatMode = srOnce) and (t.Created > 0) and (d < t.Created) then
      d := d + 1;
  end;
  if d > now then
    Exit;
  if (t.LastRun > 0) and (t.LastRun >= d) then
    Exit;
  Result := d;
end;

function StampOf(d: TDateTime): string;
begin
  if d <= 0 then
    Result := ''
  else
    Result := FormatDateTime('yyyy-mm-dd hh:nn:ss', d);
end;

function ParseStamp(const s: string): TDateTime;
var
  y, mo, dd, hh, mi, ss: Integer;
begin
  Result := 0;
  if Length(s) < 19 then
    Exit;
  if not TryStrToInt(Copy(s, 1, 4), y) then
    Exit;
  if not TryStrToInt(Copy(s, 6, 2), mo) then
    Exit;
  if not TryStrToInt(Copy(s, 9, 2), dd) then
    Exit;
  if not TryStrToInt(Copy(s, 12, 2), hh) then
    Exit;
  if not TryStrToInt(Copy(s, 15, 2), mi) then
    Exit;
  if not TryStrToInt(Copy(s, 18, 2), ss) then
    Exit;
  try
    Result := EncodeDateTime(y, mo, dd, hh, mi, ss, 0);
  except
    Result := 0;
  end;
end;

{ =========================================================
   TScheduleStore
   ========================================================= }

constructor TScheduleStore.Create(const root: string);
begin
  inherited Create;
  FRoot := root;
  { 默认不启用：定时任务会自己拉起一轮对话、真去改文件，不该在用户
    不知情的时候跑。设置页那个总开关勾上才会写 enabled=true。 }
  FEnabled := False;
  FSessionID := '';
  FSolo := False;
  SetLength(FTasks, 0);
end;

function TScheduleStore.FilePath: string;
begin
  Result := PathJoin(FRoot, 'schedule.json');
end;

function TScheduleStore.GetCount: Integer;
begin
  Result := Length(FTasks);
end;

function TScheduleStore.GetTask(i: Integer): TSchedTask;
begin
  if (i >= 0) and (i < Length(FTasks)) then
    Result := FTasks[i]
  else
    Result := EmptyTask;
end;

procedure TScheduleStore.SetTask(i: Integer; const t: TSchedTask);
begin
  if (i >= 0) and (i < Length(FTasks)) then
    FTasks[i] := t;
end;

function TScheduleStore.NewTask: TSchedTask;
begin
  Result := EmptyTask;
  Result.ID := FormatDateTime('yyyymmdd-hhnnss', Now) + '-' + IntToHex(Random(4096), 3);
  Result.Kind := skPrompt;
  Result.RepeatMode := srDaily;
  Result.TimeOfDay := '09:00';
  Result.WeekMask := DefaultWeekMask;
  Result.IntervalMin := 60;
  Result.Enabled := True;
  Result.Created := Now;
end;

function TScheduleStore.Add(const t: TSchedTask): Integer;
begin
  SetLength(FTasks, Length(FTasks) + 1);
  FTasks[High(FTasks)] := t;
  Result := High(FTasks);
end;

procedure TScheduleStore.Update(i: Integer; const t: TSchedTask);
begin
  if (i >= 0) and (i < Length(FTasks)) then
    FTasks[i] := t;
end;

procedure TScheduleStore.Delete(i: Integer);
var
  k: Integer;
begin
  if (i < 0) or (i >= Length(FTasks)) then
    Exit;
  for k := i to High(FTasks) - 1 do
    FTasks[k] := FTasks[k + 1];
  SetLength(FTasks, Length(FTasks) - 1);
end;

function TScheduleStore.IndexOfID(const id: string): Integer;
var
  i: Integer;
begin
  Result := -1;
  if id = '' then
    Exit;
  for i := 0 to High(FTasks) do
    if FTasks[i].ID = id then
      Exit(i);
end;

procedure TScheduleStore.MarkRun(i: Integer; when: TDateTime; const status: string);
begin
  if (i < 0) or (i >= Length(FTasks)) then
    Exit;
  FTasks[i].LastRun := when;
  FTasks[i].LastStatus := status;
  if FTasks[i].RunCount < schedMaxRuns then
    Inc(FTasks[i].RunCount)
  else
    FTasks[i].RunCount := 1;
  // 一次性任务跑完就熄灭，免得每分钟都判断一次、也免得用户以为它还在等
  if FTasks[i].RepeatMode = srOnce then
    FTasks[i].Enabled := False;
end;

procedure TScheduleStore.MarkStart(i: Integer; when: TDateTime; const status: string);
begin
  if (i < 0) or (i >= Length(FTasks)) then
    Exit;
  FTasks[i].LastRun := when;
  FTasks[i].LastStatus := status;
end;

function TScheduleStore.DueIndexes(now: TDateTime): TSchedIdxArr;var
  i: Integer;
begin
  SetLength(Result, 0);
  if not FEnabled then
    Exit;
  for i := 0 to High(FTasks) do
    if TaskDueAt(FTasks[i], now) > 0 then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := i;
    end;
end;

function TScheduleStore.Load(out err: string): Boolean;
var
  raw: string;
  d: TJSONData;
  jo, o: TJSONObject;
  arr: TJSONArray;
  i: Integer;
  t: TSchedTask;
begin
  Result := False;
  err := '';
  SetLength(FTasks, 0);
  FEnabled := False;
  FSessionID := '';
  FSolo := False;
  raw := ReadFileText(FilePath);
  if Trim(raw) = '' then
  begin
    Result := True;
    Exit;
  end;
  d := JSONTryParse(raw);
  if d = nil then
  begin
    err := Tr('schedule.json 不是合法 JSON', 'schedule.json is not valid JSON');
    Exit;
  end;
  try
    if d.JSONType <> jtObject then
    begin
      err := Tr('schedule.json 顶层不是对象', 'schedule.json top level is not an object');
      Exit;
    end;
    jo := TJSONObject(d);
    FEnabled := JBool(jo, 'enabled', False);
    FSessionID := JStr(jo, 'session_id');
    FSolo := JBool(jo, 'solo', False);
    arr := JArr(jo, 'tasks');
    if arr = nil then
    begin
      Result := True;
      Exit;
    end;
    for i := 0 to arr.Count - 1 do
    begin
      if arr.Items[i].JSONType <> jtObject then
        Continue;
      o := TJSONObject(arr.Items[i]);
      t := EmptyTask;
      t.Enabled := False;   // 后面按 JSON 里的值覆盖
      t.ID := JStr(o, 'id');
      if t.ID = '' then
        t.ID := FormatDateTime('yyyymmdd-hhnnss', Now) + '-' + IntToHex(Random(4096), 3);
      t.Title := JStr(o, 'title');
      t.Kind := SchedKindOf(JStr(o, 'kind', 'prompt'));
      t.Content := JStr(o, 'content');
      t.RepeatMode := SchedRepeatOf(JStr(o, 'repeat', 'daily'));
      t.TimeOfDay := JStr(o, 'time', '09:00');
      t.WeekMask := JInt(o, 'week_mask', DefaultWeekMask);
      t.IntervalMin := JInt(o, 'interval_min', 60);
      t.Enabled := JBool(o, 'enabled', True);
      t.Created := ParseStamp(JStr(o, 'created'));
      t.LastRun := ParseStamp(JStr(o, 'last_run'));
      t.RunCount := JInt(o, 'run_count', 0);
      t.LastStatus := JStr(o, 'last_status');
      SetLength(FTasks, Length(FTasks) + 1);
      FTasks[High(FTasks)] := t;
    end;
    Result := True;
  finally
    d.Free;
  end;
end;

function TScheduleStore.Save(out err: string): Boolean;
var
  jo, o: TJSONObject;
  arr: TJSONArray;
  i: Integer;
  txt: string;
begin
  Result := False;
  err := '';
  if not EnsureDir(FRoot) then
  begin
    err := Tr('创建目录失败：', 'Cannot create folder: ') + FRoot;
    Exit;
  end;
  jo := TJSONObject.Create;
  arr := TJSONArray.Create;
  try
    jo.Add('version', 1);
    jo.Add('enabled', FEnabled);
    jo.Add('session_id', FSessionID);
    { 只在开的时候落盘：默认关，老文件保持原样，不塞一个恒为 false 的键 }
    if FSolo then
      jo.Add('solo', True);
    for i := 0 to High(FTasks) do
    begin
      o := TJSONObject.Create;
      o.Add('id', FTasks[i].ID);
      o.Add('title', FTasks[i].Title);
      o.Add('kind', SchedKindKey(FTasks[i].Kind));
      o.Add('content', FTasks[i].Content);
      o.Add('repeat', SchedRepeatKey(FTasks[i].RepeatMode));
      o.Add('time', FTasks[i].TimeOfDay);
      o.Add('week_mask', FTasks[i].WeekMask);
      o.Add('interval_min', FTasks[i].IntervalMin);
      o.Add('enabled', FTasks[i].Enabled);
      o.Add('created', StampOf(FTasks[i].Created));
      o.Add('last_run', StampOf(FTasks[i].LastRun));
      o.Add('run_count', FTasks[i].RunCount);
      o.Add('last_status', FTasks[i].LastStatus);
      arr.Add(o);
    end;
    jo.Add('tasks', arr);
    txt := PrettyJSON(jo);
  finally
    jo.Free;
  end;
  if not WriteFileText(FilePath, txt + sLineBreak) then
  begin
    err := Tr('写入失败：', 'Cannot write: ') + FilePath;
    Exit;
  end;
  Result := True;
end;

end.
