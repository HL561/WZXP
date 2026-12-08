unit wxskills;
{ 技能索引。
   skills/<dir>/skill.md  带 YAML frontmatter（name / description / emoji / requires / os）
   只把「技能索引」注入系统提示，正文按需用 use_skill 加载（省 token）。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, SyncObjs, wxutil;

type
  TSkillEntry = record
    Name: string;
    Dir: string;
    Path: string;
    Description: string;
    Emoji: string;
    Requires: string;
    OS: string;
    Enabled: Boolean;
    HasBody: Boolean;
  end;
  TSkillEntryArr = array of TSkillEntry;

  TSkillStore = class
  private
    FLock: TCriticalSection;
    FDir: string;
    FCache: TSkillEntryArr;
    FDisabled: TStringList;
    FEnabled: Boolean;
    procedure ScanLocked;
  public
    constructor Create(const dir: string);
    destructor Destroy; override;
    property SkillsDir: string read FDir;
    procedure SetEnabled(b: Boolean);
    function Enabled: Boolean;
    procedure SetDisabled(const names: array of string);
    function DisabledList: TStrArr;
    procedure Toggle(const name: string; on: Boolean);
    { 卸载：只删技能根目录的直接子目录，删前校验路径（市场窗口用） }
    function Remove(const name: string; out err: string): Boolean;
    procedure Reload;
    function List: TSkillEntryArr;
    function ListNames: TStrArr;
    function Activate(const name: string; out err: string): string;
    function IndexPrompt: string;
    { 安装技能：把「含 skill.md 的目录」整棵拷进技能目录。
      src 本身是技能，或者里面放着若干个技能子目录，两种都认。
      overwrite=False 时遇到同名目录只记进 conflicts，不覆盖（界面上问过再装一遍）。
      installed 是这次真正装进去的目录名。 }
    function InstallFromDir(const src: string; overwrite: Boolean;
      out installed, conflicts: TStrArr; out err: string): Boolean;
    { 从 ZIP 装：先解到临时目录，再走 InstallFromDir。
      ZIP 里可以只有一个技能目录（常见 .zip 包），也可以是 skills 整包。 }
    function InstallFromZip(const zipPath: string; overwrite: Boolean;
      out installed, conflicts: TStrArr; out err: string): Boolean;
  end;

function ParseFrontmatter(const text: string; out meta: TStringList): string;
function FindFileICase(const dir, name: string): string;
{ 整目录递归拷贝（含子目录）。失败时 err 给出出错的那一项。
  wxmain 启动搬迁旧数据目录时也用。 }
function CopyTreeTo(const src, dst: string; out err: string): Boolean;

implementation

{ ZIP 解压走 FPC 自带的 paszlib（zipper），纯 Pascal 实现，不依赖 zlib1.dll，
  也就不用在发布包里多带一个 DLL。 }
uses
  zipper;

function FindFileICase(const dir, name: string): string;
var
  direct: string;
  e: TDirEntryArr;
  i: Integer;
begin
  direct := PathJoin(dir, name);
  if FileExistsU(direct) then
    Exit(direct);
  e := ListDir(dir, False);
  for i := 0 to High(e) do
    if (not e[i].IsDir) and (LowerCase(e[i].Name) = LowerCase(name)) then
      Exit(e[i].FullPath);
  Result := '';
end;

function UnquoteYaml(const s: string): string;
var
  t: string;
begin
  t := TrimU(s);
  if (Length(t) >= 2) then
    if ((t[1] = '"') and (t[Length(t)] = '"')) or
       ((t[1] = '''') and (t[Length(t)] = '''')) then
      t := Copy(t, 2, Length(t) - 2);
  Result := t;
end;

function ParseFrontmatter(const text: string; out meta: TStringList): string;
var
  trimmed, rest, body, line, key, val: string;
  lines: TStrArr;
  i, end_, p: Integer;
  k: string;
begin
  meta := TStringList.Create;
  meta.NameValueSeparator := '=';
  Result := text;
  trimmed := text;
  // TrimLeft("\r\n \t")
  i := 1;
  while (i <= Length(trimmed)) and (trimmed[i] in [#13, #10, ' ', #9]) do
    Inc(i);
  trimmed := Copy(trimmed, i, Length(trimmed));
  if not StartsWith(trimmed, '---') then
    Exit;
  rest := Copy(trimmed, 4, Length(trimmed));
  p := Pos(#10, rest);
  if p > 0 then
    rest := Copy(rest, p + 1, Length(rest));

  lines := SplitLinesU(rest);
  end_ := -1;
  for i := 0 to High(lines) do
    if TrimU(lines[i]) = '---' then
    begin
      end_ := i;
      Break;
    end;
  if end_ < 0 then
    Exit;
  body := '';
  for i := end_ + 1 to High(lines) do
  begin
    if body <> '' then
      body := body + #10;
    body := body + lines[i];
  end;

  for i := 0 to end_ - 1 do
  begin
    line := lines[i];
    if TrimU(line) = '' then
      Continue;
    if (line[1] = ' ') or (line[1] = #9) then
      Continue;  // 缩进行（metadata 子结构）忽略
    p := Pos(':', line);
    if p <= 1 then
      Continue;
    key := TrimU(Copy(line, 1, p - 1));
    val := UnquoteYaml(Copy(line, p + 1, Length(line)));
    if key <> '' then
    begin
      k := LowerCase(key);
      // 只存第一次出现的（与 YAML 语义相近，后者覆盖会乱）
      if meta.IndexOfName(k) < 0 then
        meta.Values[k] := val;
    end;
  end;
  Result := body;
end;

constructor TSkillStore.Create(const dir: string);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FDir := dir;
  FDisabled := TStringList.Create;
  FDisabled.Sorted := True;
  FDisabled.Duplicates := dupIgnore;
  { 默认关闭：启用要显式设置（设置页开关或配置 skills.enabled） }
  FEnabled := False;
  Reload;
end;

destructor TSkillStore.Destroy;
begin
  FDisabled.Free;
  FLock.Free;
  inherited Destroy;
end;

procedure TSkillStore.SetEnabled(b: Boolean);
begin
  FLock.Enter;
  try
    FEnabled := b;
  finally
    FLock.Leave;
  end;
  Reload;
end;

function TSkillStore.Enabled: Boolean;
begin
  FLock.Enter;
  try
    Result := FEnabled;
  finally
    FLock.Leave;
  end;
end;

procedure TSkillStore.SetDisabled(const names: array of string);
var
  i: Integer;
begin
  FLock.Enter;
  try
    FDisabled.Clear;
    for i := 0 to High(names) do
      if TrimU(names[i]) <> '' then
        FDisabled.Add(LowerCase(TrimU(names[i])));
  finally
    FLock.Leave;
  end;
end;

function TSkillStore.DisabledList: TStrArr;
var
  i: Integer;
begin
  FLock.Enter;
  try
    SetLength(Result, FDisabled.Count);
    for i := 0 to FDisabled.Count - 1 do
      Result[i] := FDisabled[i];
  finally
    FLock.Leave;
  end;
end;

procedure TSkillStore.Toggle(const name: string; on: Boolean);
var
  low: string;
  i: Integer;
begin
  low := LowerCase(TrimU(name));
  FLock.Enter;
  try
    i := FDisabled.IndexOf(low);
    if on and (i >= 0) then
      FDisabled.Delete(i)
    else if (not on) and (i < 0) then
      FDisabled.Add(low);
  finally
    FLock.Leave;
  end;
end;

function TSkillStore.Remove(const name: string; out err: string): Boolean;
var
  entries: TSkillEntryArr;
  i: Integer;
  target, root: string;
  ok: Boolean;
begin
  Result := False;
  err := '';
  entries := List;
  target := '';
  for i := 0 to High(entries) do
    if SameText(entries[i].Name, TrimU(name)) then
    begin
      { 关键：Dir 是相对名（weather），Path 才是 SKILL.md 的绝对路径。
        拿 Dir 去 ExpandFileName 会被解析到程序目录，路径校验必然失败 }
      target := ExtractFileDir(entries[i].Path);
      if target = '' then
        target := PathJoin(FDir, entries[i].Dir);
      Break;
    end;
  if target = '' then
  begin
    err := '没有这个技能：' + name;
    Exit;
  end;
  root := ExcludeTrailingPathDelimiter(ExpandFileName(FDir));
  target := ExcludeTrailingPathDelimiter(ExpandFileName(target));
  ok := (Length(target) > Length(root) + 1) and
        SameText(Copy(target, 1, Length(root)), root) and
        (target[Length(root) + 1] = PathDelim);
  if not ok then
  begin
    err := Format('拒绝删除：目标不在技能目录下（目标 %s / 根 %s）', [target, root]);
    Exit;
  end;
  if not RemoveDirTree(target) then
  begin
    err := '删除失败（可能被占用）：' + target;
    Exit;
  end;
  Reload;
  Result := True;
end;

procedure TSkillStore.Reload;
begin
  FLock.Enter;
  try
    ScanLocked;
  finally
    FLock.Leave;
  end;
end;

procedure TSkillStore.ScanLocked;
var
  dirs: TDirEntryArr;
  i: Integer;
  names: TStringList;
  full, skillFile, head, body: string;
  meta: TStringList;
  ent: TSkillEntry;
  nm: string;
begin
  FCache := nil;
  if (not FEnabled) or (FDir = '') then
    Exit;
  dirs := ListDir(FDir, True);
  names := TStringList.Create;
  try
    for i := 0 to High(dirs) do
      names.Add(dirs[i].Name);
    names.CaseSensitive := False;
    names.Sort;
    for i := 0 to names.Count - 1 do
    begin
      full := PathJoin(FDir, names[i]);
      skillFile := FindFileICase(full, 'skill.md');
      if skillFile = '' then
        Continue;
      head := Copy(ReadFileText(skillFile), 1, 4096);
      body := ParseFrontmatter(head, meta);
      try
        nm := TrimU(meta.Values['name']);
        if nm = '' then
          Continue;  // 没有 name 的技能不入索引
        ent.Name := nm;
        ent.Dir := names[i];
        ent.Path := skillFile;
        ent.Description := TrimU(meta.Values['description']);
        ent.Emoji := meta.Values['emoji'];
        ent.Requires := meta.Values['requires'];
        ent.OS := meta.Values['os'];
        ent.HasBody := TrimU(body) <> '';
        ent.Enabled := FDisabled.IndexOf(LowerCase(nm)) < 0;
        SetLength(FCache, Length(FCache) + 1);
        FCache[High(FCache)] := ent;
      finally
        meta.Free;
      end;
    end;
  finally
    names.Free;
  end;
end;

function TSkillStore.List: TSkillEntryArr;
var
  i: Integer;
begin
  FLock.Enter;
  try
    SetLength(Result, Length(FCache));
    for i := 0 to High(FCache) do
    begin
      Result[i] := FCache[i];
      Result[i].Enabled := FDisabled.IndexOf(LowerCase(FCache[i].Name)) < 0;
    end;
  finally
    FLock.Leave;
  end;
end;

function TSkillStore.ListNames: TStrArr;
var
  items: TSkillEntryArr;
  i: Integer;
begin
  Result := nil;
  items := List;
  for i := 0 to High(items) do
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := items[i].Name;
  end;
end;

function TSkillStore.Activate(const name: string; out err: string): string;
var
  nm: string;
  items: TSkillEntryArr;
  hit: Integer;
  i: Integer;
  raw, body, sb: string;
  meta: TStringList;
  names: string;
  anyEnabled: Boolean;
begin
  Result := '';
  err := '';
  nm := TrimU(name);
  if nm = '' then
  begin
    err := 'skill 不能为空';
    Exit;
  end;
  items := List;
  hit := -1;
  for i := 0 to High(items) do
    if (LowerCase(items[i].Name) = LowerCase(nm)) or
       (LowerCase(items[i].Dir) = LowerCase(nm)) then
    begin
      hit := i;
      Break;
    end;
  if hit < 0 then
  begin
    names := '';
    anyEnabled := False;
    for i := 0 to High(items) do
      if items[i].Enabled then
      begin
        anyEnabled := True;
        if names <> '' then
          names := names + ', ';
        names := names + items[i].Name;
      end;
    if not anyEnabled then
    begin
      err := '没有可用的技能（技能目录为空或全部被禁用）';
      Exit;
    end;
    err := Format('没有名为 "%s" 的技能。可用：%s', [nm, names]);
    Exit;
  end;
  if not items[hit].Enabled then
  begin
    err := Format('技能 "%s" 已被禁用，可在界面「技能」面板启用', [items[hit].Name]);
    Exit;
  end;

  raw := ReadFileText(items[hit].Path);
  if raw = '' then
  begin
    err := '读取技能文件失败';
    Exit;
  end;
  body := ParseFrontmatter(raw, meta);
  try
    if TrimU(body) = '' then
      body := raw;
  finally
    meta.Free;
  end;

  sb := '# 技能：' + items[hit].Name + #10;
  sb := sb + '路径：' + items[hit].Path + #10;
  if items[hit].Description <> '' then
    sb := sb + '说明：' + items[hit].Description + #10;
  if items[hit].Requires <> '' then
    sb := sb + '依赖的命令行工具：' + items[hit].Requires +
      '（若当前系统没有，请告知用户，不要硬试）'#10;
  sb := sb + #10'---'#10#10 + body;

  Result := sb;
end;

function TSkillStore.IndexPrompt: string;
var
  items: TSkillEntryArr;
  i: Integer;
  sb: string;
begin
  Result := '';
  FLock.Enter;
  try
    if not FEnabled then
      Exit;
    SetLength(items, 0);
    for i := 0 to High(FCache) do
      if FDisabled.IndexOf(LowerCase(FCache[i].Name)) < 0 then
      begin
        SetLength(items, Length(items) + 1);
        items[High(items)] := FCache[i];
      end;
  finally
    FLock.Leave;
  end;
  if Length(items) = 0 then
    Exit;
  sb := #10#10'[SKILLS SECTION]'#10;
  sb := sb + '以下是可用技能。除非用户请求确实需要，否则不要使用技能。'#10;
  sb := sb + '需要某个技能的完整步骤时，调用 use_skill(name) 获取全文，再照着执行。'#10#10;
  sb := sb + '可用技能：'#10;
  for i := 0 to High(items) do
  begin
    sb := sb + '- name: ' + items[i].Name + #10;
    if items[i].Description <> '' then
      sb := sb + '  description: ' + items[i].Description + #10
    else
      sb := sb + '  description: (无描述)'#10;
    sb := sb + '  path: ' + items[i].Path + #10;
  end;
  Result := sb;
end;

{ ---------------- 安装技能（目录 / ZIP） ---------------- }

{ 目录名清洗：frontmatter 的 name 可能带空格和斜杠，直接当目录名会出问题。
   Windows 的非法字符丢掉，空格换成 '-'，开头的点去掉（点开头在资源管理器里是隐藏属性），
   太长的截断。清洗完是空的就返回空串，由调用方退回用原目录名。 }
function SanitizeDirName(const s: string): string;
var
  i: Integer;
  c: Char;
begin
  Result := '';
  for i := 1 to Length(s) do
  begin
    c := s[i];
    if (c in ['\', '/', ':', '*', '?', '"', '<', '>', '|']) or (c < ' ') then
      Continue;
    if c = ' ' then
      c := '-';
    Result := Result + c;
  end;
  Result := TrimU(Result);
  while (Result <> '') and (Result[1] = '.') do
    Result := TrimU(Copy(Result, 2, Length(Result)));
  if Length(Result) > 64 then
    Result := Copy(Result, 1, 64);
end;

{ 扫出「自己是技能」的目录：本身有 skill.md 就算一个，不再往里找
  （技能的 references/ 里偶尔也放 skill.md，再往下会装出重复的技能）。
   深度限 3 层，够覆盖 skill-name/skill.md、repo/skills/foo/skill.md 这两种常见打包；
   再加一个访问上限，免得用户误选 C:\ 时在这儿空转半天。 }
procedure FindSkillRoots(const dir: string; depth, budget: Integer;
  var res: TStrArr; var visited: Integer);
var
  subs: TDirEntryArr;
  i: Integer;
  nm: string;
begin
  if (depth > 3) or (visited >= budget) then
    Exit;
  Inc(visited);
  if FindFileICase(dir, 'skill.md') <> '' then
  begin
    SetLength(res, Length(res) + 1);
    res[High(res)] := dir;
    Exit;
  end;
  subs := ListDir(dir, True);
  for i := 0 to High(subs) do
  begin
    nm := LowerCase(subs[i].Name);
    if (nm = '.git') or (nm = '.svn') or (nm = 'node_modules') or
       (nm = '__pycache__') or (nm = '.idea') then
      Continue;
    FindSkillRoots(subs[i].FullPath, depth + 1, budget, res, visited);
  end;
end;

function CopyTreeTo(const src, dst: string; out err: string): Boolean;
var
  e: TDirEntryArr;
  i: Integer;
  t: string;

  { 不用 SysUtils.CopyFile：FPC 3.2 的 SysUtils 里没有这个名字（在 LazUtils 的
    LazFileUtils 里），为了一个拷贝把整包 LazUtils 拖进来不划算，直接流拷贝。
    技能目录里都是文本 + 若干小资源，整块拷过去就行。 }
  function CopyOne(const a, b: string): Boolean;
  var
    fs, fd: TFileStream;
  begin
    Result := False;
    try
      fs := TFileStream.Create(a, fmOpenRead or fmShareDenyWrite);
      try
        fd := TFileStream.Create(b, fmCreate);
        try
          if fs.Size > 0 then
            fd.CopyFrom(fs, 0);
          Result := True;
        finally
          fd.Free;
        end;
      finally
        fs.Free;
      end;
    except
      Result := False;
    end;
  end;

begin
  Result := False;
  err := '';
  if not EnsureDir(dst) then
  begin
    err := '无法创建目录：' + dst;
    Exit;
  end;
  e := ListDir(src, False);
  for i := 0 to High(e) do
  begin
    t := PathJoin(dst, e[i].Name);
    if e[i].IsDir then
    begin
      if not CopyTreeTo(e[i].FullPath, t, err) then
        Exit;
    end
    else if not CopyOne(e[i].FullPath, t) then
    begin
      err := '复制失败：' + e[i].FullPath;
      Exit;
    end;
  end;
  Result := True;
end;

{ 装进去之后叫什么目录：用 frontmatter 的 name（跟索引里显示的名字一致，`use_skill`
   也按它找）。hasName=False 表示 skill.md 里根本没写 name —— 这种技能进了目录也不会
   出现在列表里（ScanLocked 跳掉没有 name 的），所以由调用方判成「装不了」。 }
function SkillTargetName(const root, fallback: string; out hasName: Boolean): string;
var
  f, head, nm: string;
  m: TStringList;
begin
  hasName := False;
  Result := SanitizeDirName(fallback);
  f := FindFileICase(root, 'skill.md');
  if f <> '' then
  begin
    head := Copy(ReadFileText(f), 1, 4096);
    m := TStringList.Create;
    try
      ParseFrontmatter(head, m);
      nm := SanitizeDirName(TrimU(m.Values['name']));
    finally
      m.Free;
    end;
    if nm <> '' then
    begin
      Result := nm;
      hasName := True;
    end;
  end;
  if Result = '' then
    Result := 'skill';
end;

function TSkillStore.InstallFromDir(const src: string; overwrite: Boolean;
  out installed, conflicts: TStrArr; out err: string): Boolean;
var
  roots: TStrArr;
  i, visited: Integer;
  root, nm, target, e2: string;
  hasName: Boolean;
begin
  Result := False;
  err := '';
  installed := nil;
  conflicts := nil;
  if FDir = '' then
  begin
    err := '技能目录未配置';
    Exit;
  end;
  if not DirExistsU(src) then
  begin
    err := '目录不存在：' + src;
    Exit;
  end;

  roots := nil;
  visited := 0;
  FindSkillRoots(ExcludeTrailingPathDelimiter(src), 0, 3000, roots, visited);
  if Length(roots) = 0 then
  begin
    err := '没找到 skill.md —— 选中的目录（含下面三层子目录）里没有技能说明文件';
    Exit;
  end;

  for i := 0 to High(roots) do
  begin
    root := roots[i];
    nm := SkillTargetName(root, ExtractFileName(ExcludeTrailingPathDelimiter(root)), hasName);
    // 没有 name 的技能装进去也不会出现在列表里（ScanLocked 会跳过），当场说清楚，
    // 别让人对着一份「提示装好了、列表里没有」的目录发愣
    if not hasName then
    begin
      if err = '' then
        err := 'skill.md 没写 frontmatter 的 name，装进去也不会出现在列表里：' + root;
      Continue;
    end;
    target := PathJoin(FDir, nm);
    // 直接从技能目录里选「已经在技能目录里的那个」时，装到自己身上会边读边删
    if SameText(ExcludeTrailingPathDelimiter(target),
      ExcludeTrailingPathDelimiter(root)) then
      Continue;
    if DirExistsU(target) then
    begin
      if not overwrite then
      begin
        SetLength(conflicts, Length(conflicts) + 1);
        conflicts[High(conflicts)] := nm;
        Continue;
      end;
      RemoveDirTree(target);
    end;
    if CopyTreeTo(root, target, e2) then
    begin
      SetLength(installed, Length(installed) + 1);
      installed[High(installed)] := nm;
    end
    else if err = '' then
      err := e2;
  end;

  if (Length(installed) = 0) and (err = '') then
  begin
    if Length(conflicts) > 0 then
      err := '同名技能已存在：' + JoinStr(conflicts, ', ')
    else
      err := '没有可安装的技能';
  end;
  if Length(installed) > 0 then
  begin
    Reload;
    Result := True;
  end;
end;

function TSkillStore.InstallFromZip(const zipPath: string; overwrite: Boolean;
  out installed, conflicts: TStrArr; out err: string): Boolean;
var
  tmp, an: string;
  z: TUnZipper;
  i: Integer;
begin
  Result := False;
  err := '';
  installed := nil;
  conflicts := nil;
  if not FileExistsU(zipPath) then
  begin
    err := '文件不存在：' + zipPath;
    Exit;
  end;

  tmp := PathJoin(TempPathU, 'wzx-skill-' + FormatDateTime('yyyymmdd-hhnnsszzz', Now));
  i := 0;
  while DirExistsU(tmp) do
  begin
    Inc(i);
    tmp := PathJoin(TempPathU, 'wzx-skill-' + FormatDateTime('yyyymmdd-hhnnsszzz', Now) +
      '-' + IntToStr(i));
  end;
  if not EnsureDir(tmp) then
  begin
    err := '无法创建临时目录：' + tmp;
    Exit;
  end;

  try
    z := TUnZipper.Create;
    try
      try
        z.FileName := zipPath;
        z.OutputPath := tmp;
        z.Examine;
        // zip-slip：条目里带 .. 或绝对路径的一律拒收（会被写到临时目录外面）
        for i := 0 to z.Entries.Count - 1 do
        begin
          an := z.Entries[i].ArchiveFileName;
          if (Pos('..', an) > 0) or (Pos(':', an) > 0) or
             ((Length(an) > 0) and ((an[1] = '\') or (an[1] = '/'))) then
          begin
            err := '压缩包里有可疑路径，已拒绝解压：' + an;
            Exit;
          end;
        end;
        if z.Entries.Count = 0 then
        begin
          err := '压缩包是空的';
          Exit;
        end;
        z.UnZipAllFiles;
      except
        on E: Exception do
        begin
          err := '解压失败：' + E.Message;
          Exit;
        end;
      end;
    finally
      z.Free;
    end;
    Result := InstallFromDir(tmp, overwrite, installed, conflicts, err);
  finally
    RemoveDirTree(tmp);
  end;
end;

end.
