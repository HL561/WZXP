unit wxmarket;
{ 技能市场：两个来源 + 下载安装。
   只用 FCL / RTL，不依赖 LCL —— 控制台测试程序也能直接调。

   来源一（ClawHub）：
     列表/搜索  GET https://clawhub.ai/api/v1/search?q=..&limit=N
     下载       GET https://clawhub.ai/api/v1/download?slug=..&ownerHandle=..
   来源二（腾讯 SkillHub）：
     列表       GET https://lightmake.site/api/skills?page=..&pageSize=..
     下载       GET https://lightmake.site/api/v1/download?slug=..  （302 到 COS）

   下载下来是 ZIP（根目录直接放 SKILL.md 那种），交给
   TSkillStore.InstallFromZip 解压安装，路径校验 / zip-slip 防护都在那边。

   腾讯的证书 2026-12 起过期（SEC_E_CERT_EXPIRED），wxhttp 会放宽校验后重试，
   返回的 outcome.Relaxed 会标出来。 }

{$mode objfpc}{$H+}{$codepage utf8}

interface

uses
  SysUtils, Classes, fpjson, wxutil, wxjson, wxhttp, wxskills, wxwintools;

const
  ClawHubSearchURL   = 'https://clawhub.ai/api/v1/search';
  ClawHubListURL     = 'https://clawhub.ai/api/v1/skills';
  ClawHubDownloadURL = 'https://clawhub.ai/api/v1/download';
  TencentListURL     = 'https://lightmake.site/api/skills';
  TencentDownloadURL = 'https://lightmake.site/api/v1/download';
  { 魔搭 ModelScope 技能中心：PUT + JSON 分页。它的条目大多是 GitHub 镜像，
    SourceURL 指向原始仓库目录 —— 一键安装拿不到 zip，界面上按「去项目页」处理。 }
  ModelScopeListURL  = 'https://www.modelscope.cn/api/v1/dolphin/skills';

type
  TMarketItem = record
    Slug: string;       // 短名，如 pdf
    Owner: string;      // awspace
    Title: string;
    Summary: string;
    Version: string;
    Category: string;       // ai-intelligence …
    CategoryLabel: string;  // AI 智能
    Downloads: Int64;
    Stars: Int64;
    Score: Double;
    UpdatedAt: Int64;
    Homepage: string;
    { 来源：clawhub / tencent。安装时据此选下载地址 }
    Source: string;
  end;
  TMarketItemArr = array of TMarketItem;

  TMarketCategory = record
    Id: string;
    LabelText: string;
  end;
  TMarketCategoryArr = array of TMarketCategory;

{ ClawHub 在线列表（游标分页）。cursor 传空表示第一页，
  返回的 nextCursor 原样传回来就是下一页；空字符串表示没有更多了。
  有关键词时改走 search（它不分页，一次给 limit 条）。 }
function MarketListClawHub(const cursor: string; limit: Integer;
  out items: TMarketItemArr; out nextCursor: string; out err: string): Boolean;

{ ClawHub 搜索。query 不能为空（它的空查询返回空列表）。 }
function MarketSearch(const query: string; limit: Integer;
  out items: TMarketItemArr; out err: string): Boolean;

{ 腾讯 SkillHub 列表（服务端分页）。total 返回总数，供界面算页数 }
{ 腾讯 SkillHub 列表。category 为空表示全部；它的取值见 TencentCategoryIds }
function MarketListTencent(const query, category: string; page, pageSize: Integer;
  out items: TMarketItemArr; out total: Int64; out err: string): Boolean;

{ 魔搭 ModelScope 列表（PUT + JSON，服务端分页） }
function MarketListModelScope(const query, catalogId: string;
  page, pageSize: Integer;
  out items: TMarketItemArr; out total: Int64; out err: string): Boolean;

{ 按 score / downloads / stars / updated / name 排序（原地） }
procedure SortMarketItems(var items: TMarketItemArr; const sort: string);

{ 下载 ZIP 到临时目录，返回路径（调用方负责删）。 }
function MarketDownload(const it: TMarketItem; out zipPath, err: string): Boolean;

{ 下载 + 安装到技能目录。installed 是真正装进去的目录名。 }
function MarketInstall(it: TMarketItem; store: TSkillStore; overwrite: Boolean;
  out installed: TStrArr; out conflicts: TStrArr; out err: string): Boolean;

implementation

function UrlEnc(const s: string): string;
var
  i: Integer;
  c: Char;
begin
  Result := '';
  for i := 1 to Length(s) do
  begin
    c := s[i];
    if ((c >= 'a') and (c <= 'z')) or ((c >= 'A') and (c <= 'Z')) or
       ((c >= '0') and (c <= '9')) or (c = '-') or (c = '_') or (c = '.') then
      Result := Result + c
    else
      Result := Result + '%' + IntToHex(Ord(c), 2);
  end;
end;

function TencentCatLabel(const key: string): string;
begin
  if key = 'ai-agent' then Result := 'AI 智能'
  else if key = 'developer-tools' then Result := '开发工具'
  else if key = 'data-analysis' then Result := '数据分析'
  else if key = 'content-creation' then Result := '内容创作'
  else if key = 'business-ops' then Result := '商业运营'
  else if key = 'education' then Result := '教育'
  else if key = 'design-media' then Result := '设计多媒体'
  else if key = 'professional' then Result := '专业服务'
  else if key = 'security-compliance' then Result := '安全合规'
  else if key = 'productivity' then Result := '效率工具'
  else Result := key;
end;

{ 一条记录 → TMarketItem。同时兼容三种形状：
  catalog 离线条目（有 categoryLabel / owner）、ClawHub 搜索（install.reference）、
  腾讯列表（name / description_zh / ownerName）。 }
function ItemFromJSON(o: TJSONObject): TMarketItem;
var
  cats: TJSONArray;
  ref: string;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Slug := JStr(o, 'slug');
  Result.Title := JStr(o, 'displayName');
  if Result.Title = '' then
    Result.Title := JStr(o, 'name');
  if Result.Title = '' then
    Result.Title := Result.Slug;
  Result.Summary := JStr(o, 'summary');
  if Result.Summary = '' then
    Result.Summary := JStr(o, 'description_zh');
  if Result.Summary = '' then
    Result.Summary := JStr(o, 'description');
  Result.Version := JStr(o, 'version');
  if Result.Version = '' then
    Result.Version := JStr(JObj(o, 'latestVersion'), 'version');
  Result.Owner := JStr(o, 'owner');
  if Result.Owner = '' then
    Result.Owner := JStr(o, 'ownerName');
  Result.Category := JStr(o, 'category');
  Result.CategoryLabel := JStr(o, 'categoryLabel');
  Result.Downloads := JInt(o, 'downloads', 0);
  Result.Stars := JInt(o, 'stars', 0);
  { 列表接口把这两项塞在 stats 里 }
  if (Result.Downloads = 0) or (Result.Stars = 0) then
  begin
    if Result.Downloads = 0 then
      Result.Downloads := JInt(JObj(o, 'stats'), 'downloads', 0);
    if Result.Stars = 0 then
      Result.Stars := JInt(JObj(o, 'stats'), 'stars', 0);
  end;
  Result.Score := JInt(o, 'score', 0);
  Result.UpdatedAt := JInt(o, 'updatedAt', 0);
  if Result.UpdatedAt = 0 then
    Result.UpdatedAt := JInt(o, 'updated_at', 0);
  Result.Homepage := JStr(o, 'homepage');

  { ClawHub 搜索：owner/slug 在 install.reference 里，分类在 categories[] }
  if Result.Owner = '' then
  begin
    ref := JStr(JObj(o, 'install'), 'reference');
    if Pos('/', ref) > 0 then
    begin
      Result.Owner := Copy(ref, 1, Pos('/', ref) - 1);
      if Result.Slug = '' then
        Result.Slug := Copy(ref, Pos('/', ref) + 1, MaxInt);
    end;
  end;
  if Result.Owner = '' then
    Result.Owner := JStr(o, 'ownerHandle');
  if Result.CategoryLabel = '' then
  begin
    cats := JArr(o, 'categories');
    if (cats <> nil) and (cats.Count > 0) then
    begin
      Result.Category := cats.Items[0].AsString;
      Result.CategoryLabel := cats.Items[0].AsString;
    end;
  end;
  if Result.CategoryLabel = '' then
    Result.CategoryLabel := Result.Category;
end;

function MarketListClawHub(const cursor: string; limit: Integer;
  out items: TMarketItemArr; out nextCursor: string; out err: string): Boolean;
var
  url: string;
  out1: THttpOutcome;
  d: TJSONData;
  root: TJSONObject;
  arr: TJSONArray;
  i, n: Integer;
begin
  Result := False;
  err := '';
  nextCursor := '';
  SetLength(items, 0);
  if limit <= 0 then
    limit := 24;
  url := Format('%s?limit=%d', [ClawHubListURL, limit]);
  if TrimU(cursor) <> '' then
    url := url + '&cursor=' + UrlEnc(cursor);

  out1 := HttpGetText(url);
  if not out1.OK then
  begin
    err := '连不上 ClawHub：' + out1.Error;
    Exit;
  end;
  d := JSONTryParse(out1.Body);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    err := 'ClawHub 列表返回的不是 JSON';
    if d <> nil then
      d.Free;
    Exit;
  end;
  try
    root := TJSONObject(d);
    nextCursor := JStr(root, 'nextCursor');
    arr := JArr(root, 'items');
    if arr = nil then
    begin
      err := 'ClawHub 列表返回里没有 items';
      Exit;
    end;
    n := 0;
    for i := 0 to arr.Count - 1 do
    begin
      if arr.Items[i].JSONType <> jtObject then
        Continue;
      SetLength(items, n + 1);
      items[n] := ItemFromJSON(TJSONObject(arr.Items[i]));
      items[n].Source := 'clawhub';
      if items[n].Slug = '' then
      begin
        SetLength(items, n);
        Continue;
      end;
      Inc(n);
    end;
    Result := True;
  finally
    d.Free;
  end;
end;


function MarketSearch(const query: string; limit: Integer;
  out items: TMarketItemArr; out err: string): Boolean;
var
  q, url: string;
  out1: THttpOutcome;
  d: TJSONData;
  root, o: TJSONObject;
  arr: TJSONArray;
  i, n: Integer;
begin
  Result := False;
  err := '';
  SetLength(items, 0);
  q := TrimU(query);
  if q = '' then
  begin
    err := '搜索词不能为空';
    Exit;
  end;
  if limit <= 0 then
    limit := 30;
  url := Format('%s?q=%s&limit=%d', [ClawHubSearchURL, UrlEnc(q), limit]);

  out1 := HttpGetText(url);
  if not out1.OK then
  begin
    err := '连不上 ClawHub：' + out1.Error;
    Exit;
  end;
  d := JSONTryParse(out1.Body);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    err := '市场返回的不是 JSON';
    if d <> nil then
      d.Free;
    Exit;
  end;
  try
    root := TJSONObject(d);
    arr := JArr(root, 'results');
    if arr = nil then
    begin
      err := '市场返回里没有 results';
      Exit;
    end;
    n := 0;
    for i := 0 to arr.Count - 1 do
    begin
      if arr.Items[i].JSONType <> jtObject then
        Continue;
      o := TJSONObject(arr.Items[i]);
      SetLength(items, n + 1);
      items[n] := ItemFromJSON(o);
      items[n].Source := 'clawhub';
      if items[n].Homepage = '' then
        items[n].Homepage := 'https://clawhub.ai' + JStr(o, 'canonicalUrl');
      if items[n].Slug = '' then
      begin
        SetLength(items, n);
        Continue;
      end;
      Inc(n);
    end;
    Result := True;
  finally
    d.Free;
  end;
end;

function MarketListTencent(const query, category: string; page, pageSize: Integer;
  out items: TMarketItemArr; out total: Int64; out err: string): Boolean;
var
  url, q: string;
  out1: THttpOutcome;
  d: TJSONData;
  root, o: TJSONObject;
  arr: TJSONArray;
  i, n: Integer;
begin
  Result := False;
  err := '';
  total := 0;
  SetLength(items, 0);
  q := TrimU(query);
  if page < 1 then
    page := 1;
  if pageSize <= 0 then
    pageSize := 12;
  url := Format('%s?page=%d&pageSize=%d', [TencentListURL, page, pageSize]);
  if q <> '' then
    url := url + '&keyword=' + UrlEnc(q);
  if TrimU(category) <> '' then
    url := url + '&category=' + UrlEnc(category);

  { 腾讯站点证书已过期：只在这一个请求上放宽（threadvar，用完立刻复位） }
  SetAllowExpiredCert(True);
  try
    out1 := HttpGetText(url);
  finally
    SetAllowExpiredCert(False);
  end;
  if not out1.OK then
  begin
    err := '连不上腾讯 SkillHub：' + out1.Error;
    Exit;
  end;
  d := JSONTryParse(out1.Body);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    err := '腾讯市场返回的不是 JSON';
    if d <> nil then
      d.Free;
    Exit;
  end;
  try
    root := TJSONObject(d);
    o := JObj(root, 'data');
    if o = nil then
    begin
      err := '腾讯市场返回里没有 data';
      Exit;
    end;
    if JInt(root, 'code', 0) <> 0 then
    begin
      err := Format('腾讯市场返回 code=%d：%s',
        [JInt(root, 'code', 0), TrimU(JStr(root, 'message'))]);
      Exit;
    end;
    total := JInt(o, 'total', 0);
    arr := JArr(o, 'skills');
    if arr = nil then
    begin
      err := '腾讯市场返回里没有 skills';
      Exit;
    end;
    n := 0;
    for i := 0 to arr.Count - 1 do
    begin
      if arr.Items[i].JSONType <> jtObject then
        Continue;
      SetLength(items, n + 1);
      items[n] := ItemFromJSON(TJSONObject(arr.Items[i]));
      items[n].Source := 'tencent';
      if (items[n].Category <> '') and (items[n].CategoryLabel = items[n].Category) then
        items[n].CategoryLabel := TencentCatLabel(items[n].Category);
      if items[n].Slug = '' then
      begin
        SetLength(items, n);
        Continue;
      end;
      Inc(n);
    end;
    Result := True;
  finally
    d.Free;
  end;
end;

function MarketListModelScope(const query, catalogId: string;
  page, pageSize: Integer;
  out items: TMarketItemArr; out total: Int64; out err: string): Boolean;
var
  body, q, crit: string;
  out1: THttpOutcome;
  d: TJSONData;
  root, data, o: TJSONObject;
  arr: TJSONArray;
  i, n: Integer;
  l1: TJSONObject;
begin
  Result := False;
  err := '';
  total := 0;
  SetLength(items, 0);
  q := TrimU(query);
  if page < 1 then
    page := 1;
  if pageSize <= 0 then
    pageSize := 12;
  if TrimU(catalogId) <> '' then
    crit := Format('[{"CatalogID":"%s"}]', [catalogId])
  else
    crit := '[]';
  body := Format('{"PageSize":%d,"PageNumber":%d,"Query":"%s","Sort":"Default",' +
    '"Criterion":%s,"WithTopCollection":false}', [pageSize, page, q, crit]);

  out1 := HttpRequest('PUT', ModelScopeListURL, 'Content-Type: application/json', body, nil);
  if not out1.OK then
  begin
    err := '连不上 ModelScope：' + out1.Error;
    Exit;
  end;
  d := JSONTryParse(out1.Body);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    err := 'ModelScope 返回的不是 JSON';
    if d <> nil then
      d.Free;
    Exit;
  end;
  try
    root := TJSONObject(d);
    if JInt(root, 'Code', 0) <> 200 then
    begin
      err := Format('ModelScope 返回 Code=%d：%s',
        [JInt(root, 'Code', 0), TrimU(JStr(root, 'Message'))]);
      Exit;
    end;
    data := JObj(root, 'Data');
    if data = nil then
    begin
      err := 'ModelScope 返回里没有 Data';
      Exit;
    end;
    total := JInt(data, 'TotalCount', 0);
    arr := JArr(data, 'SkillList');
    if arr = nil then
    begin
      err := 'ModelScope 返回里没有 SkillList';
      Exit;
    end;
    n := 0;
    for i := 0 to arr.Count - 1 do
    begin
      if arr.Items[i].JSONType <> jtObject then
        Continue;
      o := TJSONObject(arr.Items[i]);
      SetLength(items, n + 1);
      FillChar(items[n], SizeOf(items[n]), 0);
      items[n].Source := 'modelscope';
      items[n].Slug := JStr(o, 'Name');
      items[n].Title := JStr(o, 'DisplayName');
      if items[n].Title = '' then
        items[n].Title := items[n].Slug;
      items[n].Summary := JStr(o, 'Description');
      items[n].Owner := JStr(o, 'Owner');
      items[n].Downloads := JInt(o, 'DownloadCount', 0);
      items[n].Stars := JInt(o, 'SourceStar', 0);
      items[n].UpdatedAt := JInt(o, 'GmtModify', 0);
      items[n].Homepage := JStr(o, 'SourceURL');
      l1 := JObj(o, 'L1');
      if l1 <> nil then
      begin
        items[n].Category := JStr(l1, 'CatalogID');
        items[n].CategoryLabel := JStr(l1, 'ChineseName');
      end;
      if items[n].Slug = '' then
      begin
        SetLength(items, n);
        Continue;
      end;
      Inc(n);
    end;
    Result := True;
  finally
    d.Free;
  end;
end;

procedure SortMarketItems(var items: TMarketItemArr; const sort: string);
var
  i, j: Integer;
  tmp: TMarketItem;

  function Better(const a, b: TMarketItem): Boolean;
  begin
    if sort = 'downloads' then
      Result := a.Downloads > b.Downloads
    else if sort = 'stars' then
      Result := a.Stars > b.Stars
    else if sort = 'updated' then
      Result := a.UpdatedAt > b.UpdatedAt
    else if sort = 'name' then
      Result := CompareText(a.Title, b.Title) < 0
    else
      Result := a.Score > b.Score;
  end;

begin
  { 条数几十到一百多，插入排序足够，也不引 Math 的 Comparer }
  for i := 1 to High(items) do
  begin
    tmp := items[i];
    j := i - 1;
    while (j >= 0) and (not Better(items[j], tmp)) do
    begin
      items[j + 1] := items[j];
      Dec(j);
    end;
    items[j + 1] := tmp;
  end;
end;

function MarketDownload(const it: TMarketItem; out zipPath, err: string): Boolean;
var
  url, tmp: string;
  out1: THttpOutcome;
  fs: TFileStream;
begin
  Result := False;
  zipPath := '';
  err := '';
  if it.Slug = '' then
  begin
    err := '缺少技能标识';
    Exit;
  end;

  if it.Source = 'tencent' then
    url := TencentDownloadURL + '?slug=' + UrlEnc(it.Slug)
  else
  begin
    url := ClawHubDownloadURL + '?slug=' + UrlEnc(it.Slug);
    if it.Owner <> '' then
      url := url + '&ownerHandle=' + UrlEnc(it.Owner);
  end;

  if it.Source = 'tencent' then
  begin
    SetAllowExpiredCert(True);
    try
      out1 := HttpRequest('GET', url, '', '', nil);
    finally
      SetAllowExpiredCert(False);
    end;
  end
  else
    out1 := HttpRequest('GET', url, '', '', nil);
  if not out1.OK then
  begin
    err := '下载失败：' + out1.Error;
    Exit;
  end;
  if out1.Status <> 200 then
  begin
    err := Format('下载失败（HTTP %d）：%s',
      [out1.Status, TrimU(Copy(out1.Body, 1, 200))]);
    Exit;
  end;
  if Length(out1.Body) < 100 then
  begin
    err := '下载到的内容太小，可能不是压缩包';
    Exit;
  end;

  tmp := PathJoin(TempPathU, 'wzx-market-' + FormatDateTime('yyyymmdd-hhnnsszzz', Now) + '.zip');
  try
    fs := TFileStream.Create(tmp, fmCreate);
    try
      fs.WriteBuffer(out1.Body[1], Length(out1.Body));
    finally
      fs.Free;
    end;
  except
    on E: Exception do
    begin
      err := '写临时文件失败：' + E.Message;
      Exit;
    end;
  end;
  zipPath := tmp;
  Result := True;
end;

function MarketInstall(it: TMarketItem; store: TSkillStore; overwrite: Boolean;
  out installed, conflicts: TStrArr; out err: string): Boolean;
var
  zip: string;
begin
  Result := False;
  installed := nil;
  conflicts := nil;
  err := '';
  if store = nil then
  begin
    err := '技能存储不可用';
    Exit;
  end;
  if not MarketDownload(it, zip, err) then
    Exit;
  try
    Result := store.InstallFromZip(zip, overwrite, installed, conflicts, err);
  finally
    if FileExistsU(zip) then
      SysUtils.DeleteFile(zip);
  end;
end;

end.
