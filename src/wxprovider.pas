unit wxprovider;
{ OpenAI 兼容协议（base_url 加 /chat/completions，tools + tool_calls，SSE 流式）。
  与 WZXP 一致：不额外补 /v1，User-Agent 用 codex-cli 那串（部分网关据此识别客户端）。
  流式是「真流式」：HTTP 层每收到一块就解析一次，回调立刻把增量交给界面。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, fpjson, wxutil, wxjson, wxtypes, wxhttp, wxi18n, wxvision;

type
  TChatEmit = procedure(const kind, text: string) of object;
  TShouldCancel = function: Boolean of object;

  { 从 /models 里能读到的模型元信息。
    ContextLen / MaxOutput 为 0 表示「这家接口没说」——
    OpenAI 官方的 /models 只回 id/object/created/owned_by，什么都读不到；
    DeepSeek 回 context_window，OpenRouter 回 context_length，
    vLLM 回 max_model_len，LiteLLM 回 model_info.max_input_tokens。 }
  TModelInfo = record
    Name: string;
    ContextLen: Integer;
    MaxOutput: Integer;
    { 这个模型能不能看图。vfUnknown = 接口没说、名字也看不出来，
      调用方按「可以试」处理（见 wxvision.VisionUsable）。 }
    Vision: TVisionFlag;
  end;
  TModelInfoArr = array of TModelInfo;

  TProvider = class
  private
    FBaseURL: string;
    FAPIKey: string;
    FModel: string;
    FStream: Boolean;
    FContextWindow: Integer;
  public
    constructor Create;
    property BaseURL: string read FBaseURL write FBaseURL;
    property APIKey: string read FAPIKey write FAPIKey;
    property Model: string read FModel write FModel;
    property Stream: Boolean read FStream write FStream;
    property ContextWindow: Integer read FContextWindow write FContextWindow;

    function Endpoint: string;
    function Chat(const msgs: TMessageArr; Tools: TJSONArray;
      Emit: TChatEmit; ShouldCancel: TShouldCancel; out err: string;
      out retryable: Boolean): TProviderResult;
    function KeyMask: string;
    function HasKey: Boolean;
  end;

function EndpointOf(const base: string): string;

function PickStr(cond: Boolean; const a, b: string): string;

{ 读接口的模型列表（GET 接口地址 + /models，OpenAI 兼容协议都认这个）。
  base 允许带不带结尾斜杠，也允许误填成 .../chat/completions —— 这里会兜。
  返回 True 时 Models 已按名字排序去重；失败时 Err 里是给人看的说明。 }
function ModelsURLOf(const base: string): string;
function ListModels(const BaseURL, APIKey: string;
  out Models: TStrArr; out Err: string): Boolean;
{ 同上，但顺带把模型自报的上下文长度 / 最大输出读出来（读不到就是 0）。
  各家字段名不统一，见 TModelInfo 的注释。 }
function ListModelInfos(const BaseURL, APIKey: string;
  out Models: TModelInfoArr; out Err: string): Boolean;
{ "131072" / "128k" / "1M" / "1,048,576" 都认，读不出来返回 0 }
function ParseTokenCount(const s: string): Integer;

{ 从响应的 usage 对象里读 token 用量，顺带认各家的缓存命中字段：
    DeepSeek          prompt_cache_hit_tokens / prompt_cache_miss_tokens
    OpenAI/OpenRouter prompt_tokens_details.cached_tokens
    少数网关          cache_read_input_tokens / 顶层 cached_tokens
  没给的缓存字段一律 UsageUnknown(-1)，不要猜成 0。
  抽成公开函数是为了能脱离网络直接单测（tmp/cachetest.pas）。 }
{ 组装请求体里的 messages 数组。带图的 user 消息写成 content 数组
  （text 段 + image_url 段），没图的仍是一句纯字符串 —— 老网关只认字符串。
  和 ParseUsageFromObj 同样抽成公开函数，好脱网单测。 }
function ToWireMessages(const msgs: TMessageArr): TJSONArray;

function ParseUsageFromObj(u: TJSONObject): TUsage;

{ ---- 账户余额查询 -------------------------------------------------
  各家的余额端点与返回结构都不统一，按 base_url 的域名推断端点，
  再把结果统一收进 TBalanceInfo。BalanceURLsOf / ParseBalanceBody 是纯函数，
  抽出来是为了不联网也能单测（tmp/baltest.pas）。 }
type
  TBalanceInfo = record
    Provider: string;      // 服务商英文名；空 = 没认出来的自定义接口
    URL: string;           // 实际查成功的地址
    Currency: string;      // CNY / USD / ''
    Available: string;     // 可用余额（字符串原样，数值字段转文本）
    Granted: string;       // 赠金 / 代金券
    ToppedUp: string;      // 充值 / 现金
    Frozen: string;        // 冻结金额
    Credit: string;        // 可用授信
    Used: string;          // 已用额度
    Limit: string;         // 额度上限
    HasAvailableFlag: Boolean;
    IsAvailable: Boolean;  // 接口给的 is_available
  end;

{ 网络错误自动重试：判断一次请求失败是否属于「值得等几秒再试」的类别。
  只看 HTTP 状态码（0 = 没拿到响应），不解析错误文本、不做语言判断。
    可重试：Status=0（DNS / 连不上 / 断网 / TLS 握手失败）；502 / 503 / 504。
    不重试：4xx（Key/余额/参数错，重试无用）、500 及其它 5xx（多为代码问题）、
            以及 Body 解析失败（这是服务端返回内容的问题，不是网络抖动）。
  余额查询、拉模型列表这类辅助请求不走 Chat，天然不会被重试。 }
function RetryableNetStatus(status: Integer): Boolean;

{ 网络错误自动重试参数（进程级，配置文件可设，界面不摆）。
  delaySec：等待多少秒再补发，0 = 用内置默认 10；范围 0..300。
  times：最多重试几次；0 = 用内置默认 3，负数 = 关闭自动重试，>0 直接用。
  仅对话任务进行中的请求消费这两个值，余额/模型列表等辅助请求不受影响。 }
var
  NetRetryDelaySec: Integer = 10;
  NetRetryTimes: Integer = 3;
procedure SetNetRetry(delaySec, times: Integer);

{ 推理强度：空串 = 请求体里不加 reasoning_effort（走服务端默认）。
  非空值原样透传（low / medium / high 等），由网关和模型决定认不认。 }
var
  ReasoningEffort: string = '';
procedure SetReasoningEffort(const s: string);

{ 思考开关：-1 = 不发字段（服务端/模型默认），0 = 关闭，1 = 开启。
  qwen 兼容接口在 SDK 里走 extra_body，裸 HTTP 就是请求体顶层字段。 }
var
  EnableThinking: Integer = -1;
procedure SetEnableThinking(v: Integer);

function OriginURLOf(const base: string): string;
function EmptyBalanceInfo: TBalanceInfo;
function BalanceProviderOf(const base: string): string;
function BalanceURLsOf(const base: string): TStrArr;
function ParseBalanceBody(const body: string; out info: TBalanceInfo): Boolean;
function QueryBalance(const BaseURL, APIKey: string;
  out info: TBalanceInfo; out err: string): Boolean;

implementation

var
  { 「已放宽证书校验」这条提示每个进程只发一次，别每轮都刷屏 }
  RelaxedNoticed: Boolean = False;
  { 桥转发只提示一次 }
  BridgeNoticed: Boolean = False;

function RetryableNetStatus(status: Integer): Boolean;
begin
  Result := (status = 0) or (status = 502) or (status = 503) or (status = 504);
end;

procedure SetReasoningEffort(const s: string);
begin
  ReasoningEffort := TrimU(Copy(s, 1, 32));
end;

procedure SetEnableThinking(v: Integer);
begin
  if v < 0 then
    EnableThinking := -1
  else if v > 1 then
    EnableThinking := 1
  else
    EnableThinking := v;
end;

procedure SetNetRetry(delaySec, times: Integer);
begin
  { delaySec：0 = 默认 10，正数夹到 1..300 }
  if delaySec <= 0 then
    NetRetryDelaySec := 10
  else if delaySec > 300 then
    NetRetryDelaySec := 300
  else
    NetRetryDelaySec := delaySec;
  { times：负数 = 关闭（-1），0 = 默认 3，正数夹到 10。
    这里直接存「有效值」：-1 表示关，>=0 表示次数。 }
  if times < 0 then
    NetRetryTimes := -1
  else if times = 0 then
    NetRetryTimes := 3
  else if times > 10 then
    NetRetryTimes := 10
  else
    NetRetryTimes := times;
end;

function PickStr(cond: Boolean; const a, b: string): string;
begin
  if cond then
    Result := a
  else
    Result := b;
end;

function EndpointOf(const base: string): string;
var
  b: string;
begin
  b := base;
  while (b <> '') and (b[Length(b)] = '/') do
    SetLength(b, Length(b) - 1);
  if EndsWith(b, '/chat/completions') then
    Exit(b);
  Result := b + '/chat/completions';
end;

function ParseUsageFromObj(u: TJSONObject): TUsage;
var
  d: TJSONObject;
begin
  Result := EmptyUsage;
  if u = nil then
    Exit;
  Result.PromptTokens := JInt(u, 'prompt_tokens', 0);
  Result.CompletionTokens := JInt(u, 'completion_tokens', 0);
  Result.TotalTokens := JInt(u, 'total_tokens', 0);

  { DeepSeek：命中 / 未命中是 usage 下的两个平级数字 }
  Result.CacheHitTokens := JInt(u, 'prompt_cache_hit_tokens', UsageUnknown);
  Result.CacheMissTokens := JInt(u, 'prompt_cache_miss_tokens', UsageUnknown);

  { OpenAI / OpenRouter / 多数兼容网关：嵌一层 details。
    mimo 回的是 "prompt_tokens_details": null，JObj 会返回 nil —— 正是「没给」。 }
  d := JObj(u, 'prompt_tokens_details');
  if d <> nil then
    Result.CachedTokens := JInt(d, 'cached_tokens', UsageUnknown);
  if Result.CachedTokens < 0 then
    Result.CachedTokens := JInt(u, 'cache_read_input_tokens', UsageUnknown);
  if Result.CachedTokens < 0 then
    Result.CachedTokens := JInt(u, 'cached_tokens', UsageUnknown);
end;

function EmptyBalanceInfo: TBalanceInfo;
begin
  Result.Provider := '';
  Result.URL := '';
  Result.Currency := '';
  Result.Available := '';
  Result.Granted := '';
  Result.ToppedUp := '';
  Result.Frozen := '';
  Result.Credit := '';
  Result.Used := '';
  Result.Limit := '';
  Result.HasAvailableFlag := False;
  Result.IsAvailable := False;
end;

{ 取 scheme://host[:port]。余额端点几乎都挂在根域，不在 /v1 或对话端点下面，
  所以要先剥掉路径再按厂商拼，不能拿 base_url 直接加后缀。 }
function OriginURLOf(const base: string): string;
var
  s, scheme: string;
  p, i, cut: Integer;
begin
  Result := '';
  s := TrimU(base);
  if s = '' then
    Exit;
  p := Pos('://', s);
  if p <= 0 then
    Exit;
  scheme := Copy(s, 1, p + 2);
  Delete(s, 1, p + 2);
  cut := 0;
  for i := 1 to Length(s) do
    if (s[i] = '/') or (s[i] = '?') or (s[i] = '#') then
    begin
      cut := i;
      Break;
    end;
  if cut > 0 then
    SetLength(s, cut - 1);
  if s = '' then
    Exit;
  Result := scheme + s;
end;

function BalanceProviderOf(const base: string): string;
var
  h: string;
begin
  Result := '';
  h := LowerCase(OriginURLOf(base));
  if Pos('deepseek', h) > 0 then
    Result := 'DeepSeek'
  else if Pos('xiaomimimo', h) > 0 then
    Result := 'MiMo'
  else if (Pos('moonshot', h) > 0) or (Pos('kimi', h) > 0) then
    Result := 'Kimi'
  else if Pos('openrouter', h) > 0 then
    Result := 'OpenRouter'
  else if Pos('api.openai.com', h) > 0 then
    Result := 'OpenAI'
  else if Pos('siliconflow', h) > 0 then
    Result := 'SiliconFlow';
end;

procedure AddBalanceURL(var urls: TStrArr; const u: string);
begin
  SetLength(urls, Length(urls) + 1);
  urls[High(urls)] := u;
end;

{ 按域名挑端点。认出来的厂商只给它的官方地址；不认出来的兼容网关
  按常见约定试三条。返回空数组 = 明确没有公开的余额接口。 }
function BalanceURLsOf(const base: string): TStrArr;
var
  h, root: string;
begin
  SetLength(Result, 0);
  root := OriginURLOf(base);
  if root = '' then
    Exit;
  h := LowerCase(root);
  if Pos('deepseek', h) > 0 then
    AddBalanceURL(Result, root + '/user/balance')
  else if Pos('xiaomimimo', h) > 0 then
    AddBalanceURL(Result, root + '/v1/platform/balance')
  else if (Pos('moonshot', h) > 0) or (Pos('kimi', h) > 0) then
    AddBalanceURL(Result, root + '/v1/users/me/balance')
  else if Pos('openrouter', h) > 0 then
  begin
    AddBalanceURL(Result, root + '/api/v1/key');
    AddBalanceURL(Result, root + '/api/v1/credits');
  end
  else if Pos('api.openai.com', h) > 0 then
    AddBalanceURL(Result, root + '/v1/dashboard/billing/credit_grants')
  else if Pos('siliconflow', h) > 0 then
    AddBalanceURL(Result, root + '/v1/user/info')
  else if (Pos('googleapis.com', h) > 0) or (Pos('generativelanguage', h) > 0) then
    Exit                       // Google / Vertex 没有用 API Key 可查的余额接口
  else
  begin
    AddBalanceURL(Result, root + '/user/balance');
    AddBalanceURL(Result, root + '/v1/user/balance');
    AddBalanceURL(Result, root + '/v1/users/me/balance');
  end;
end;

{ 余额字段有的是字符串（DeepSeek / MiMo 都是 "110.00"），有的是数值
  （Kimi / OpenRouter）。JStr 只认字符串，这里补上数值。 }
function BalanceValText(o: TJSONObject; const key: string): string;
var
  d: TJSONData;
  v: Double;
  fs: TFormatSettings;
begin
  Result := '';
  if o = nil then
    Exit;
  d := o.Find(key);
  if d = nil then
    Exit;
  case d.JSONType of
    jtString: Result := TrimU(d.AsString);
    jtNumber:
      begin
        { fpjson 的 TJSONFloatNumber.AsString 会给科学计数法
          （49.58894 → 4.9588940000000001E+001），不能直接拿来显示。
          按金额习惯格式化：最多 6 位小数，尾随 0 去掉。 }
        v := d.AsFloat;
        fs := DefaultFormatSettings;
        fs.DecimalSeparator := '.';
        Result := FormatFloat('0.######', v, fs);
      end;
  end;
end;

function FirstBalanceText(o: TJSONObject; const keys: array of string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(keys) do
  begin
    Result := BalanceValText(o, keys[i]);
    if Result <> '' then
      Exit;
  end;
end;

{ 各家返回结构：
    DeepSeek / MiMo   balance_infos[0]（字段同名部分不同，见下）
    Kimi              data.available_balance / voucher_balance / cash_balance
    OpenRouter        data.limit_remaining / usage / limit
    OpenAI            total_available / total_granted / total_used
    通用兼容网关      balance / remaining_quota / total_available（可能在 data 里） }
function ParseBalanceBody(const body: string; out info: TBalanceInfo): Boolean;
var
  d: TJSONData;
  o, src, b0: TJSONObject;
  arr: TJSONArray;
begin
  info := EmptyBalanceInfo;
  Result := False;
  d := JSONTryParse(body);
  if d = nil then
    Exit;
  try
    if not (d is TJSONObject) then
      Exit;
    o := TJSONObject(d);
    if JObj(o, 'error') <> nil then
      Exit;
    src := o;
    if JObj(o, 'data') <> nil then
      src := JObj(o, 'data');

    arr := JArr(o, 'balance_infos');
    if (arr = nil) and (src <> o) then
      arr := JArr(src, 'balance_infos');
    if (arr <> nil) and (arr.Count > 0) and (arr.Items[0] is TJSONObject) then
    begin
      b0 := TJSONObject(arr.Items[0]);
      info.Currency := BalanceValText(b0, 'currency');
      info.Available := FirstBalanceText(b0,
        ['total_balance', 'total_available', 'available_balance', 'balance']);
      info.Granted := FirstBalanceText(b0,
        ['granted_balance', 'gift_balance', 'voucher_balance']);
      info.ToppedUp := FirstBalanceText(b0,
        ['topped_up_balance', 'cash_balance']);
      info.Frozen := BalanceValText(b0, 'frozen_balance');
      info.Credit := BalanceValText(b0, 'credit_available');
      src := b0;
    end
    else
    begin
      info.Available := FirstBalanceText(src,
        ['available_balance', 'total_available', 'total_balance', 'balance',
         'limit_remaining', 'remaining_quota', 'credit', 'remaining']);
      info.Granted := FirstBalanceText(src,
        ['granted_balance', 'gift_balance', 'voucher_balance', 'total_granted']);
      info.ToppedUp := FirstBalanceText(src, ['topped_up_balance', 'cash_balance']);
      info.Frozen := BalanceValText(src, 'frozen_balance');
      info.Credit := BalanceValText(src, 'credit_available');
    end;
    info.Used := FirstBalanceText(src, ['total_used', 'usage', 'used']);
    info.Limit := BalanceValText(src, 'limit');
    if info.Currency = '' then
      info.Currency := BalanceValText(o, 'currency');
    info.HasAvailableFlag := o.Find('is_available') <> nil;
    if info.HasAvailableFlag then
      info.IsAvailable := JBool(o, 'is_available', False);
    Result := info.Available <> '';
  finally
    d.Free;
  end;
end;

function QueryBalance(const BaseURL, APIKey: string;
  out info: TBalanceInfo; out err: string): Boolean;
var
  urls: TStrArr;
  headers, last, h: string;
  out_: THttpOutcome;
  i: Integer;
begin
  info := EmptyBalanceInfo;
  Result := False;
  err := '';
  urls := BalanceURLsOf(BaseURL);
  if Length(urls) = 0 then
  begin
    if TrimU(BaseURL) = '' then
      err := Tr('接口地址为空', 'Base URL is empty')
    else
      err := Tr('这家服务商没有公开的余额接口，请到它的控制台查看',
        'This provider has no public balance API; check its console instead');
    Exit;
  end;
  h := LowerCase(OriginURLOf(BaseURL));
  last := '';
  for i := 0 to High(urls) do
  begin
    headers := 'Accept: application/json'#13#10 +
      'User-Agent: Mozilla/5.0 (compatible; codex-cli/1.0)';
    if APIKey <> '' then
    begin
      headers := headers + #13#10'Authorization: Bearer ' + APIKey;
      { MiMo 的余额接口同时接受 api-key 头，带上更保险 }
      if Pos('xiaomimimo', h) > 0 then
        headers := headers + #13#10'api-key: ' + APIKey;
    end;
    out_ := HttpRequest('GET', urls[i], headers, '', nil);
    if out_.Status = 0 then
    begin
      last := Tr('网络错误：', 'Network error: ') + out_.Error;
      Continue;
    end;
    if out_.Status = 200 then
    begin
      if ParseBalanceBody(string(out_.Body), info) then
      begin
        info.URL := urls[i];
        info.Provider := BalanceProviderOf(BaseURL);
        if info.Currency = '' then
        begin
          if Pos('moonshot.cn', h) > 0 then
            info.Currency := 'CNY'
          else if (Pos('openrouter', h) > 0) or
                  (Pos('api.openai.com', h) > 0) or
                  (Pos('moonshot.ai', h) > 0) then
            info.Currency := 'USD';
        end;
        Result := True;
        Exit;
      end;
      last := Tr('HTTP 200，但响应里没有可识别的余额字段：',
        'HTTP 200, but no balance field found: ') +
        TrimU(UTF8Cut(out_.Body, 200));
    end
    else
      last := Format('HTTP %d：%s',
        [out_.Status, TrimU(UTF8Cut(out_.Body, 200))]);
    { 401/403 是 Key 的问题，换路径也只会再撞一次，直接停 }
    if (out_.Status = 401) or (out_.Status = 403) then
      Break;
  end;
  if last = '' then
    last := Tr('没有查到余额', 'No balance information returned');
  err := last + Tr('（地址：', ' (URL: ') + urls[0] + ')';
end;

function ModelsURLOf(const base: string): string;
var
  b: string;
begin
  b := TrimU(base);
  while (b <> '') and (b[Length(b)] = '/') do
    SetLength(b, Length(b) - 1);
  { 用户可能把完整的对话端点整个粘进来，看到的是 .../v1/chat/completions。
    这里往回退一层，避免拼出 .../chat/completions/models 这种不存在的路径。 }
  if EndsWith(b, '/chat/completions') then
    SetLength(b, Length(b) - Length('/chat/completions'))
  else if EndsWith(b, '/completions') then
    SetLength(b, Length(b) - Length('/completions'));
  while (b <> '') and (b[Length(b)] = '/') do
    SetLength(b, Length(b) - 1);
  if EndsWith(b, '/models') then
    Result := b
  else
    Result := b + '/models';
end;

function ParseTokenCount(const s: string): Integer;
var
  t: string;
  mul, n: Int64;
  v: Double;
  fs: TFormatSettings;
  i: Integer;
begin
  Result := 0;
  t := TrimU(s);
  if t = '' then
    Exit;
  { 千分位、下划线、空白都去掉：'1,048,576' / '1_048_576' }
  t := StringReplace(t, ',', '', [rfReplaceAll]);
  t := StringReplace(t, '_', '', [rfReplaceAll]);
  t := StringReplace(t, ' ', '', [rfReplaceAll]);
  t := StringReplace(t, #9, '', [rfReplaceAll]);
  mul := 1;
  if t <> '' then
    case t[Length(t)] of
      'k', 'K': begin mul := 1024; SetLength(t, Length(t) - 1); end;
      'm', 'M': begin mul := 1024 * 1024; SetLength(t, Length(t) - 1); end;
    end;
  if t = '' then
    Exit;
  fs := DefaultFormatSettings;
  fs.DecimalSeparator := '.';          // 有的网关写 '1.5M'，别被系统区域设置带偏
  v := StrToFloatDef(t, -1, fs);
  if v <= 0 then
    Exit;
  n := Round(v * mul);
  { 超过一亿的当没读到：那位置放的可能是价格、时间戳之类，不是窗口 }
  if (n <= 0) or (n > 100000000) then
    Exit;
  Result := Integer(n);
end;

const
  { 各家 /models 里表示「上下文窗口」的键名，按可信度排。
    DeepSeek 用 context_window，OpenRouter 用 context_length，
    vLLM / SGLang 用 max_model_len，LiteLLM 用 max_input_tokens，
    llama.cpp 的 /props 用 n_ctx。 }
  cCtxKeys: array[0..8] of string = (
    'context_length', 'context_window', 'max_context_length', 'max_model_len',
    'max_input_tokens', 'input_token_limit', 'context', 'n_ctx',
    'max_position_embeddings');
  { 「最大输出」单独一套：不能把 max_tokens 当窗口，那通常指输出上限 }
  cOutKeys: array[0..4] of string = (
    'max_output_tokens', 'max_completion_tokens', 'max_output_length',
    'output_token_limit', 'output');
  { 有些网关把这些塞进一层子对象里 }
  cNestKeys: array[0..3] of string = ('top_provider', 'model_info', 'limits', 'capabilities');

{ 按优先级取第一个合理的正数；字符串形式（'128k'）也认 }
function NumOf(o: TJSONObject; const keys: array of string): Integer;
var
  i: Integer;
  d: TJSONData;
  n: Int64;
begin
  Result := 0;
  if o = nil then
    Exit;
  for i := 0 to High(keys) do
  begin
    d := o.Find(keys[i]);
    if d = nil then
      Continue;
    n := 0;
    case d.JSONType of
      jtNumber: n := d.AsInt64;
      jtString: n := ParseTokenCount(d.AsString);
    end;
    if (n > 0) and (n <= 100000000) then
    begin
      Result := Integer(n);
      Exit;
    end;
  end;
end;

function CtxLenOf(o: TJSONObject): Integer;
var
  i: Integer;
  sub: TJSONObject;
begin
  Result := NumOf(o, cCtxKeys);
  if Result > 0 then
    Exit;
  for i := 0 to High(cNestKeys) do
  begin
    sub := JObj(o, cNestKeys[i]);
    if sub <> nil then
      Result := NumOf(sub, cCtxKeys);
    if Result > 0 then
      Exit;
  end;
end;

function MaxOutOf(o: TJSONObject): Integer;
var
  i: Integer;
  sub: TJSONObject;
begin
  Result := NumOf(o, cOutKeys);
  if Result > 0 then
    Exit;
  for i := 0 to High(cNestKeys) do
  begin
    sub := JObj(o, cNestKeys[i]);
    if sub <> nil then
      Result := NumOf(sub, cOutKeys);
    if Result > 0 then
      Exit;
  end;
end;

function ListModelInfos(const BaseURL, APIKey: string;
  out Models: TModelInfoArr; out Err: string): Boolean;
var
  headers: string;
  out_: THttpOutcome;
  d: TJSONData;
  arr: TJSONArray;
  jd: TJSONData;
  o: TJSONObject;
  sl: TStringList;
  infos: TModelInfoArr;
  mi: TModelInfo;
  i, k: Integer;
  s: string;
begin
  Result := False;
  Err := '';
  SetLength(Models, 0);
  if TrimU(BaseURL) = '' then
  begin
    Err := Tr('接口地址为空', 'Base URL is empty');
    Exit;
  end;

  headers := 'Accept: application/json'#13#10 +
    'User-Agent: Mozilla/5.0 (compatible; codex-cli/1.0)';
  if APIKey <> '' then
    headers := headers + #13#10'Authorization: Bearer ' + APIKey;

  out_ := HttpRequest('GET', ModelsURLOf(BaseURL), headers, '', nil);
  if out_.Status = 0 then
  begin
    Err := Tr('网络错误：', 'Network error: ') + out_.Error;
    Exit;
  end;
  if out_.Status <> 200 then
  begin
    Err := Format('HTTP %d：%s',
      [out_.Status, TrimU(UTF8Cut(out_.Body, 300))]);
    Exit;
  end;

  d := JSONTryParse(out_.Body);
  if d = nil then
  begin
    Err := Tr('响应不是 JSON：', 'Response is not JSON: ') + UTF8Cut(TrimU(out_.Body), 200);
    Exit;
  end;
  try
    { 各家写法不一样：OpenAI/Ollama 是 data 数组，元素为带 id 的对象；
      有些网关把数组放在 models 键下；还有的直接甩一个纯字符串数组上来 }
    arr := nil;
    if d.JSONType = jtArray then
      arr := TJSONArray(d)
    else if d.JSONType = jtObject then
    begin
      arr := JArr(TJSONObject(d), 'data');
      if arr = nil then
        arr := JArr(TJSONObject(d), 'models');
    end;
    if arr = nil then
    begin
      Err := Tr('响应里没有模型列表（data / models）：', 'No model list in response (data / models): ') + UTF8Cut(TrimU(out_.Body), 200);
      Exit;
    end;

    infos := nil;
    sl := TStringList.Create;
    try
      sl.Sorted := True;
      sl.Duplicates := dupIgnore;      // 去重 + 排序，下拉框里好找
      for i := 0 to arr.Count - 1 do
      begin
        jd := arr.Items[i];
        mi.Name := '';
        mi.ContextLen := 0;
        mi.MaxOutput := 0;
        mi.Vision := vfUnknown;
        if jd.JSONType = jtString then
          mi.Name := jd.AsString
        else if jd.JSONType = jtObject then
        begin
          o := TJSONObject(jd);
          mi.Name := JStr(o, 'id');
          if mi.Name = '' then
            mi.Name := JStr(o, 'name');
          if mi.Name = '' then
            mi.Name := JStr(o, 'model');
          { 名字取到了才值得解析元信息，省钱也省事 }
          if TrimU(mi.Name) <> '' then
          begin
            mi.ContextLen := CtxLenOf(o);
            mi.MaxOutput := MaxOutOf(o);
            { 接口若显式声明了能不能看图，以接口为准；
              没声明就按模型名猜（deepseek-chat 没有视觉、gpt-4o 有）。
              两样都看不出来就留 vfUnknown，让用户试。 }
            mi.Vision := VisionFromModelJSON(o);
            if mi.Vision = vfUnknown then
              mi.Vision := ModelVisionFromName(mi.Name);
          end;
        end;
        mi.Name := TrimU(mi.Name);
        { Sorted 列表里 IndexOf 走二分；重复的名字保留第一条
          （多数厂家重复项内容一样，第一条就够） }
        if (mi.Name <> '') and (sl.IndexOf(mi.Name) < 0) then
        begin
          SetLength(infos, Length(infos) + 1);
          infos[High(infos)] := mi;
          sl.AddObject(mi.Name, TObject(PtrInt(Length(infos))));   // 1-based
        end;
      end;
      SetLength(Models, sl.Count);
      for i := 0 to sl.Count - 1 do
      begin
        k := PtrInt(sl.Objects[i]) - 1;
        if (k >= 0) and (k <= High(infos)) then
          Models[i] := infos[k]
        else
        begin
          Models[i].Name := sl[i];
          Models[i].ContextLen := 0;
          Models[i].MaxOutput := 0;
        end;
      end;
    finally
      sl.Free;
    end;
  finally
    d.Free;
  end;

  if Length(Models) = 0 then
  begin
    Err := Tr('接口返回的模型列表是空的', 'The endpoint returned an empty model list');
    Exit;
  end;
  Result := True;
end;

function ListModels(const BaseURL, APIKey: string;
  out Models: TStrArr; out Err: string): Boolean;
var
  infos: TModelInfoArr;
  i: Integer;
begin
  Result := ListModelInfos(BaseURL, APIKey, infos, Err);
  SetLength(Models, Length(infos));
  for i := 0 to High(infos) do
    Models[i] := infos[i].Name;
end;

{ 把一条带图消息写成 OpenAI 的 content 数组：
     [ type=text / text=... ,
       type=image_url / image_url.url=data:image/jpeg;base64,... ]

   文字放最前面：模型先读到「帮我看看这个报错」，再看图，回答才贴题；
   OpenRouter 之类的网关也要求 text 段在前。

   一张图都读不出来时退化成纯文本 —— 空数组会被判成「content 为空」而 400，
   而且要在文字里说清「有图没附上」，否则模型会当用户什么都没发。 }
procedure PutVisionContent(o: TJSONObject; const m: TMessage);
var
  i, w, h, nb, failed: Integer;
  txt, uri, mime, err: string;
  parts: TJSONArray;
  tp, iu: TJSONObject;
begin
  txt := m.Content;
  parts := TJSONArray.Create;
  failed := 0;

  { 开关关掉、或模型明确不支持看图时，一个字节的图片都不发。
    只靠界面在发送前摘掉图片是不够的：会话里已经存着的旧消息
    （用户在能看图的模型下发的图）后面每一轮都会被重新组装发出，
    那样「关掉图片上传」这个开关就等于没关。改发一句说明，
    模型至少知道「这里本来有图」。 }
  if not VisionUsable then
  begin
    parts.Free;
    o.Add('content', Trim(txt + #10 + Format(
      Tr('（原消息附带 %d 张图片，当前已关闭图片上传或模型不支持看图，未发送）',
         '(%d image(s) were attached but are not sent: image upload is off or the model cannot see images)'),
      [Length(m.Images)])));
    Exit;
  end;

  for i := 0 to High(m.Images) do
  begin
    if not VisionDataURIOfFile(m.Images[i], VisionLimitBytes, uri, mime, w, h, nb, err) then
    begin
      Inc(failed);
      Continue;
    end;
    tp := TJSONObject.Create;
    tp.Add('type', 'image_url');
    iu := TJSONObject.Create;
    iu.Add('url', uri);
    tp.Add('image_url', iu);
    parts.Add(tp);
  end;

  if parts.Count = 0 then
  begin
    parts.Free;
    if failed > 0 then
      txt := txt + #10 + Format(
        Tr('（原附带的 %d 张图片读取失败，没有发给模型）',
           '(%d attached image(s) could not be read and were not sent)'), [failed]);
    o.Add('content', Trim(txt));
    Exit;
  end;

  if Trim(txt) <> '' then
  begin
    tp := TJSONObject.Create;
    tp.Add('type', 'text');
    tp.Add('text', txt);
    parts.Insert(0, tp);
  end;
  o.Add('content', parts);
end;

function ToWireMessages(const msgs: TMessageArr): TJSONArray;
var
  i, j: Integer;
  m: TMessage;
  o, w, fn: TJSONObject;
  tcs: TJSONArray;
  id: string;
begin
  Result := TJSONArray.Create;
  for i := 0 to High(msgs) do
  begin
    m := msgs[i];
    o := TJSONObject.Create;
    o.Add('role', m.Role);
    { 有图才发 content 数组，没图一律发纯字符串：
      数组形式是 OpenAI 的扩展，少数老网关 / 自建代理只认字符串，
      给纯文本消息套数组会直接 400。}
    if Length(m.Images) > 0 then
      PutVisionContent(o, m)
    else
      o.Add('content', m.Content);
    if Length(m.ToolCalls) > 0 then
    begin
      tcs := TJSONArray.Create;
      for j := 0 to High(m.ToolCalls) do
      begin
        id := m.ToolCalls[j].ID;
        if id = '' then
          id := 'call_' + m.ToolCalls[j].Name;
        w := TJSONObject.Create;
        w.Add('id', id);
        w.Add('type', 'function');
        fn := TJSONObject.Create;
        fn.Add('name', m.ToolCalls[j].Name);
        fn.Add('arguments', SafeArgsJSON(m.ToolCalls[j].Arguments));
        w.Add('function', fn);
        tcs.Add(w);
      end;
      o.Add('tool_calls', tcs);
    end;
    if m.ToolCallID <> '' then
      o.Add('tool_call_id', m.ToolCallID);
    if m.Name <> '' then
      o.Add('name', m.Name);
    Result.Add(o);
  end;
end;

type
  TAccTC = record
    Index: Integer;
    ID: string;
    Name: string;
    Args: string;
  end;

  { SSE 增量解析器：每来一块数据就按行切开，逐行处理 data: 行。 }
  TSseParser = class
  private
    FEmit: TChatEmit;
    FShouldCancel: TShouldCancel;
    FPending: string;
    FAcc: array of TAccTC;
    FOrder: array of Integer;
    FDone: Boolean;
    FRes: TProviderResult;
    procedure HandleLine(const line: string);
    procedure HandleData(const data: string);
    procedure AddTCPart(AIndex: Integer; const AID, AName, AArgs: string);
    procedure Flush;
  public
    constructor Create(Emit: TChatEmit; ShouldCancel: TShouldCancel);
    procedure Sink(const Chunk: RawByteString; var Continue_: Boolean);
    function Result_: TProviderResult;
    property Done: Boolean read FDone;
  end;

constructor TSseParser.Create(Emit: TChatEmit; ShouldCancel: TShouldCancel);
begin
  inherited Create;
  FEmit := Emit;
  FShouldCancel := ShouldCancel;
  FPending := '';
  FillChar(FRes, SizeOf(FRes), 0);
  FRes.Text := '';
  FRes.Reasoning := '';
  FRes.Usage := EmptyUsage;
end;

procedure TSseParser.AddTCPart(AIndex: Integer; const AID, AName, AArgs: string);
var
  n: Integer;
  hit: Boolean;
begin
  hit := False;
  for n := 0 to High(FAcc) do
    if FAcc[n].Index = AIndex then
    begin
      hit := True;
      Break;
    end;
  if not hit then
  begin
    n := Length(FAcc);
    SetLength(FAcc, n + 1);
    FAcc[n].Index := AIndex;
    FAcc[n].ID := '';
    FAcc[n].Name := '';
    FAcc[n].Args := '';
    SetLength(FOrder, Length(FOrder) + 1);
    FOrder[High(FOrder)] := AIndex;
  end;
  for n := 0 to High(FAcc) do
    if FAcc[n].Index = AIndex then
    begin
      if AID <> '' then
        FAcc[n].ID := AID;
      if AName <> '' then
        FAcc[n].Name := AName;
      FAcc[n].Args := FAcc[n].Args + AArgs;
      Break;
    end;
end;

procedure TSseParser.HandleData(const data: string);
var
  d: TJSONData;
  root, ch, delta, u, fn, tc: TJSONObject;
  choices, tcs: TJSONArray;
  j, k: Integer;
  s: string;
begin
  if data = '[DONE]' then
  begin
    FDone := True;
    Exit;
  end;
  d := JSONTryParse(data);
  if (d = nil) or (d.JSONType <> jtObject) then
  begin
    d.Free;
    Exit;
  end;
  try
    root := TJSONObject(d);
    u := JObj(root, 'usage');
    if u <> nil then
    begin
      FRes.Usage := ParseUsageFromObj(u);
      FRes.HasUsage := True;
    end;
    choices := JArr(root, 'choices');
    if choices = nil then
      Exit;
    for j := 0 to choices.Count - 1 do
    begin
      if choices.Items[j].JSONType <> jtObject then
        Continue;
      ch := TJSONObject(choices.Items[j]);
      if ch.Find('finish_reason') <> nil then
        if ch.Find('finish_reason').JSONType = jtString then
          FRes.Finish := ch.Find('finish_reason').AsString;
      delta := JObj(ch, 'delta');
      if delta = nil then
        Continue;
      s := JStr(delta, 'reasoning_content');
      if s <> '' then
      begin
        FRes.Reasoning := FRes.Reasoning + s;
        if FEmit <> nil then
          FEmit('reasoning', s);
      end;
      s := JStr(delta, 'content');
      if s <> '' then
      begin
        FRes.Text := FRes.Text + s;
        if FEmit <> nil then
          FEmit('text', s);
      end;
      tcs := JArr(delta, 'tool_calls');
      if tcs <> nil then
        for k := 0 to tcs.Count - 1 do
        begin
          if tcs.Items[k].JSONType <> jtObject then
            Continue;
          tc := TJSONObject(tcs.Items[k]);
          fn := JObj(tc, 'function');
          if fn <> nil then
            AddTCPart(JInt(tc, 'index'), JStr(tc, 'id'), JStr(fn, 'name'), JStr(fn, 'arguments'))
          else
            AddTCPart(JInt(tc, 'index'), JStr(tc, 'id'), '', '');
        end;
    end;
  finally
    d.Free;
  end;
end;

procedure TSseParser.HandleLine(const line: string);
var
  data: string;
begin
  if not StartsWith(line, 'data:') then
    Exit;
  data := TrimU(Copy(line, 6, Length(line) - 5));
  if data = '' then
    Exit;
  HandleData(data);
end;

procedure TSseParser.Flush;
var
  p: Integer;
  line: string;
begin
  while True do
  begin
    p := Pos(#10, FPending);
    if p = 0 then
      Break;
    line := Copy(FPending, 1, p - 1);
    FPending := Copy(FPending, p + 1, Length(FPending));
    if (line <> '') and (line[Length(line)] = #13) then
      SetLength(line, Length(line) - 1);
    HandleLine(line);
    if FDone then
      Break;
  end;
end;

procedure TSseParser.Sink(const Chunk: RawByteString; var Continue_: Boolean);
begin
  if FShouldCancel <> nil then
    if FShouldCancel() then
    begin
      Continue_ := False;
      Exit;
    end;
  FPending := FPending + string(Chunk);
  Flush;
  if FDone then
    Continue_ := False;
end;

function TSseParser.Result_: TProviderResult;
var
  i, k: Integer;
begin
  // 收尾：把最后一行（没有换行结尾）也处理掉
  if FPending <> '' then
  begin
    HandleLine(FPending);
    FPending := '';
  end;
  SetLength(FRes.ToolCalls, Length(FOrder));
  for i := 0 to High(FOrder) do
    for k := 0 to High(FAcc) do
      if FAcc[k].Index = FOrder[i] then
      begin
        FRes.ToolCalls[i].ID := FAcc[k].ID;
        if FRes.ToolCalls[i].ID = '' then
          FRes.ToolCalls[i].ID := 'call_' + IntToStr(i);
        FRes.ToolCalls[i].Name := FAcc[k].Name;
        FRes.ToolCalls[i].Arguments := FAcc[k].Args;
        Break;
      end;
  Result := FRes;
end;

constructor TProvider.Create;
begin
  inherited Create;
  FBaseURL := 'https://api.deepseek.com';
  FAPIKey := '';
  FModel := 'deepseek-chat';
  FStream := True;
  FContextWindow := 0;
end;

function TProvider.Endpoint: string;
begin
  Result := EndpointOf(FBaseURL);
end;

function TProvider.KeyMask: string;
begin
  Result := MaskKey(FAPIKey);
end;

function TProvider.HasKey: Boolean;
begin
  Result := FAPIKey <> '';
end;

function TProvider.Chat(const msgs: TMessageArr; Tools: TJSONArray;
  Emit: TChatEmit; ShouldCancel: TShouldCancel; out err: string;
  out retryable: Boolean): TProviderResult;
var
  body, headers: string;
  root: TJSONObject;
  so: TJSONObject;
  out_: THttpOutcome;
  parser: TSseParser;
  d: TJSONData;
  r, ch, msg, u: TJSONObject;
  choices, tcs: TJSONArray;
  i: Integer;
  id: string;
begin
  err := '';
  retryable := False;
  Result.Text := '';
  Result.Reasoning := '';
  Result.Finish := '';
  Result.ToolCalls := nil;
  Result.Usage := EmptyUsage;
  Result.HasUsage := False;

  root := TJSONObject.Create;
  try
    root.Add('model', FModel);
    root.Add('messages', ToWireMessages(msgs));
    if EnableThinking >= 0 then
      root.Add('enable_thinking', EnableThinking = 1);
    if ReasoningEffort <> '' then
      root.Add('reasoning_effort', ReasoningEffort);
    if (Tools <> nil) and (Tools.Count > 0) then
      root.Add('tools', Tools.Clone);
    root.Add('stream', FStream);
    if FStream then
    begin
      so := TJSONObject.Create;
      so.Add('include_usage', True);
      root.Add('stream_options', so);
    end;
    root.CompressedJSON := True;
    body := root.AsJSON;
  finally
    root.Free;
  end;

  headers := 'Content-Type: application/json'#13#10 +
    'Accept: ' + PickStr(FStream, 'text/event-stream', 'application/json') + #13#10 +
    'User-Agent: Mozilla/5.0 (compatible; codex-cli/1.0)';
  if FAPIKey <> '' then
    headers := headers + #13#10'Authorization: Bearer ' + FAPIKey;

  parser := nil;
  try
    if FStream then
    begin
      parser := TSseParser.Create(Emit, ShouldCancel);
      out_ := HttpRequest('POST', Endpoint, headers, RawByteString(body), @parser.Sink);
    end
    else
      out_ := HttpRequest('POST', Endpoint, headers, RawByteString(body), nil);

    { 走本机 TLS 桥时提示一次：让用户知道有一条额外的进程在帮忙，且校验没打折 }
    if out_.Bridged and (not BridgeNoticed) then
    begin
      BridgeNoticed := True;
      if Assigned(Emit) then
      begin
        if HttpsRelaxedFallback then
          { 已开 tls_relaxed，但本机走了桥：桥是完整校验，参数这次没用到。
            不说明的话用户会以为放宽生效了、或者以为参数没生效。 }
          Emit('notice',
            Tr('本次请求经本机 TLS 桥（wxtlsbridge.exe）转发并完成完整校验。', 'This request went through the local TLS bridge (wxtlsbridge.exe) with full verification. ') +
            Tr('已开启 tls_relaxed，但当前系统优先走桥（XP/2003 默认走桥；Win7～8.1 在直连失败后切桥）且桥连接成功，', 'tls_relaxed is on, but this system prefers the bridge (always on XP/2003; after a failed direct connection on Win7–8.1) and the bridge succeeded, so ') +
            Tr('本次没有放宽证书校验；只有直连且桥不可用时才会忽略证书错误。', 'certificate checks were NOT relaxed this time; they are ignored only when not bridged and the bridge is unavailable.'))
        else if TlsBridgeWanted then
          Emit('notice',
            Tr('本次请求经本机 TLS 桥（wxtlsbridge.exe）转发：XP/2003 等旧系统的 schannel 太旧，HTTPS 默认直接走桥。', 'This request went through the local TLS bridge (wxtlsbridge.exe): on XP/2003 and similar old systems schannel is too old, so HTTPS goes through the bridge by default. ') +
            Tr('桥改用 Go 的 TLS 栈并内置根证书做完整校验，没有放宽任何验证。桥随程序自动启动，空闲 15 分钟后自退。', 'The bridge uses Go''s TLS stack with bundled root certificates and full verification; nothing was relaxed. It starts with the app and exits after 15 minutes idle.'))
        else
          Emit('notice',
            Tr('本次请求经本机 TLS 桥（wxtlsbridge.exe）转发：直连在连接/握手阶段失败，已自动改用桥重试。', 'This request went through the local TLS bridge (wxtlsbridge.exe): the direct connection failed during connect/handshake and was automatically retried through the bridge. ') +
            Tr('桥改用 Go 的 TLS 栈并内置根证书做完整校验，没有放宽任何验证。桥随程序自动启动，空闲 15 分钟后自退。', 'The bridge uses Go''s TLS stack with bundled root certificates and full verification; nothing was relaxed. It starts with the app and exits after 15 minutes idle.'));
      end;
    end;

    { 放宽证书校验才连上时，第一轮提示一次：用户有权知道「对面身份没验过」 }
    if out_.Relaxed and (not RelaxedNoticed) then
    begin
      RelaxedNoticed := True;
      if Assigned(Emit) then
        Emit('notice',
          Tr('本次请求在放宽证书校验后才连上（tls_relaxed=true 或 --tls-relaxed 已开启）。对端证书：', 'This request succeeded only after relaxing certificate verification (tls_relaxed=true or --tls-relaxed is on). Peer certificate: ') +
          PickStr(out_.ServerCert <> '', out_.ServerCert, Tr('（读取失败）', '(could not read)')) +
          Tr('。传输仍是加密的，但服务器身份未经校验，内容可能被中间人转发或篡改；', '. Traffic is still encrypted, but the server identity was not verified; it may be relayed or altered by a man-in-the-middle; ') +
          Tr('建议关闭该项（删掉配置里的 tls_relaxed 或去掉 --tls-relaxed），让程序走 TLS 桥做完整校验。', 'turn this off (remove tls_relaxed / --tls-relaxed) and let the TLS bridge verify the server instead.'));
    end;

    if ShouldCancel <> nil then
      if ShouldCancel() then
      begin
        err := Tr('已停止', 'Stopped');
        if parser <> nil then
          Result := parser.Result_;
        Exit;
      end;

    if out_.Status <> 200 then
    begin
      retryable := RetryableNetStatus(out_.Status);
      if out_.Status = 0 then
      begin
        err := Tr('网络错误：', 'Network error: ') + out_.Error;
        { 桥没起来又撞上 12157：把真正的原因也摆出来，否则只剩一句天书 }
        if (not out_.Bridged) and (Pos('12157', out_.Error) > 0) and (TlsBridgeError <> '') then
          err := err + Tr('。本机 TLS 桥不可用：', '. Local TLS bridge unavailable: ') + TlsBridgeError;
      end
      else
        err := Format('HTTP %d: %s', [out_.Status, TrimU(UTF8Cut(out_.Body, 800))]);
      Exit;
    end;
    if (out_.Body = '') and (out_.Error <> '') then
    begin
      { 拿到了 200 但读取中途断流且没收到任何内容：也算网络层失败 }
      retryable := True;
      err := out_.Error;
      Exit;
    end;

    if FStream then
    begin
      Result := parser.Result_;
      if (Result.Text = '') and (Length(Result.ToolCalls) = 0) and (not parser.Done) then
        if TrimU(out_.Body) = '' then
          err := Tr('服务端返回空响应', 'Server returned an empty response');
      Exit;
    end;

    // 非流式
    d := JSONTryParse(out_.Body);
    if (d = nil) or (d.JSONType <> jtObject) then
    begin
      err := Tr('响应解析失败: ', 'Failed to parse response: ') + UTF8Cut(TrimU(out_.Body), 300);
      d.Free;
      Exit;
    end;
    try
      r := TJSONObject(d);
      u := JObj(r, 'usage');
      if u <> nil then
      begin
        Result.Usage := ParseUsageFromObj(u);
        Result.HasUsage := True;
      end;
      choices := JArr(r, 'choices');
      if (choices = nil) or (choices.Count = 0) then
        Exit;
      ch := TJSONObject(choices.Items[0]);
      msg := JObj(ch, 'message');
      if msg <> nil then
      begin
        Result.Text := JStr(msg, 'content');
        Result.Reasoning := JStr(msg, 'reasoning_content');
        tcs := JArr(msg, 'tool_calls');
        if tcs <> nil then
        begin
          SetLength(Result.ToolCalls, tcs.Count);
          for i := 0 to tcs.Count - 1 do
          begin
            if tcs.Items[i].JSONType <> jtObject then
              Continue;
            id := JStr(TJSONObject(tcs.Items[i]), 'id');
            if id = '' then
              id := 'call_' + IntToStr(i);
            Result.ToolCalls[i].ID := id;
            Result.ToolCalls[i].Name := JStr(JObj(TJSONObject(tcs.Items[i]), 'function'), 'name');
            Result.ToolCalls[i].Arguments := JStr(JObj(TJSONObject(tcs.Items[i]), 'function'), 'arguments');
          end;
        end;
      end;
      Result.Finish := JStr(ch, 'finish_reason');
      if Emit <> nil then
      begin
        if Result.Reasoning <> '' then
          Emit('reasoning', Result.Reasoning);
        if Result.Text <> '' then
          Emit('text', Result.Text);
      end;
    finally
      d.Free;
    end;
  finally
    parser.Free;
  end;
end;

end.
