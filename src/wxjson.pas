unit wxjson;
{ JSON 小工具：容错解析、规范化序列化（键按字典序）、取值简写。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

uses
  SysUtils, Classes, fpjson, jsonparser, wxutil;

function JSONTryParse(const s: string): TJSONData;   // 失败返回 nil，调用方负责 Free
{ s 是不是一个合法的 JSON 对象。工具调用的 arguments 必须是它 ——
  模型偶尔吐空串 / 半截 JSON，原样发出去网关会整条 400。 }
function IsJSONObjectText(const s: string): Boolean;
{ arguments 兜底：不合法（空、半截、不是对象）就返回 '{}' }
function SafeArgsJSON(const s: string): string;
function JParseObj(const s: string): TJSONObject;    // 失败返回空对象（调用方负责 Free）
function JStr(o: TJSONObject; const key: string; const def: string = ''): string;
function JInt(o: TJSONObject; const key: string; def: Integer = 0): Integer;
function JBool(o: TJSONObject; const key: string; def: Boolean = False): Boolean;
function JObj(o: TJSONObject; const key: string): TJSONObject;
function JArr(o: TJSONObject; const key: string): TJSONArray;

{ 把任意 JSON 文本规范化：对象键按字典序、无多余空白。
  解析失败时退化成「折叠空白」。用于工具调用指纹。 }
function CanonicalJSON(const s: string): string;
function CanonicalData(d: TJSONData): string;
function CompactJSON(d: TJSONData): string;
{ 带缩进的美化输出，字符串按原始 UTF-8 写（不转成 \uXXXX），
  用于 wzxp.json 这类要给人看的文件。 }
function PrettyJSON(d: TJSONData; const Unit_: string = '    '): string;
function QuoteJSONStr(const s: string): string;

implementation

function IsHex4(const s: string; i: Integer): Boolean;
var
  k: Integer;
  c: Char;
begin
  Result := False;
  if i + 3 > Length(s) then
    Exit;
  for k := i to i + 3 do
  begin
    c := s[k];
    if not (((c >= '0') and (c <= '9')) or ((c >= 'a') and (c <= 'f')) or
      ((c >= 'A') and (c <= 'F'))) then
      Exit;
  end;
  Result := True;
end;

function Hex4(const s: string; i: Integer): Integer;
var
  k, v, d: Integer;
  c: Char;
begin
  Result := 0;
  for k := i to i + 3 do
  begin
    c := s[k];
    if (c >= '0') and (c <= '9') then
      d := Ord(c) - Ord('0')
    else if (c >= 'a') and (c <= 'f') then
      d := Ord(c) - Ord('a') + 10
    else
      d := Ord(c) - Ord('A') + 10;
    v := d;
    Result := (Result shl 4) or v;
  end;
end;

{ FPC 3.2.2 的 fpjson 在解 \uXXXX 时有缺陷：同一个字符串里连续出现多字节
  码点时会丢掉后续字节（实测 "文文文" 变成 E6 96 87 E6 E6 96 87 E6）。
  这里在交给解析器之前，先把 \uXXXX（含代理对）就地翻译成 UTF-8 原始字节，
  解析器只看到普通字节流，绕开这个 bug。 }
function PreUnescapeUnicode(const s: string): string;
var
  i, n, o, cp, lo: Integer;

  procedure Put(C: AnsiChar);
  begin
    Inc(o);
    Result[o] := C;
  end;

begin
  Result := '';
  n := Length(s);
  if n = 0 then
    Exit;
  SetLength(Result, n);       // 解码后不会比原文更长
  o := 0;
  i := 1;
  while i <= n do
  begin
    if (s[i] = '\') and (i < n) then
    begin
      if (s[i + 1] = 'u') and IsHex4(s, i + 2) then
      begin
        cp := Hex4(s, i + 2);
        i := i + 6;
        if (cp >= $D800) and (cp <= $DBFF) and (i + 1 <= n) and
          (s[i] = '\') and (s[i + 1] = 'u') and IsHex4(s, i + 2) then
        begin
          lo := Hex4(s, i + 2);
          if (lo >= $DC00) and (lo <= $DFFF) then
          begin
            cp := $10000 + ((cp - $D800) shl 10) + (lo - $DC00);
            i := i + 6;
          end;
        end;
        if cp < $80 then
          Put(AnsiChar(cp))
        else if cp < $800 then
        begin
          Put(AnsiChar($C0 or (cp shr 6)));
          Put(AnsiChar($80 or (cp and $3F)));
        end
        else if cp < $10000 then
        begin
          Put(AnsiChar($E0 or (cp shr 12)));
          Put(AnsiChar($80 or ((cp shr 6) and $3F)));
          Put(AnsiChar($80 or (cp and $3F)));
        end
        else
        begin
          Put(AnsiChar($F0 or (cp shr 18)));
          Put(AnsiChar($80 or ((cp shr 12) and $3F)));
          Put(AnsiChar($80 or ((cp shr 6) and $3F)));
          Put(AnsiChar($80 or (cp and $3F)));
        end;
        Continue;
      end
      else if s[i + 1] = '\' then
      begin
        Put('\');
        Put('\');
        Inc(i, 2);
        Continue;
      end;
    end;
    Put(s[i]);
    Inc(i);
  end;
  SetLength(Result, o);
end;

function JSONTryParse(const s: string): TJSONData;
var
  p: TJSONParser;
  tmp: string;
begin
  Result := nil;
  if TrimU(s) = '' then
    Exit;
  tmp := PreUnescapeUnicode(s);
  p := TJSONParser.Create(tmp, []);
  try
    try
      Result := p.Parse;
    except
      Result := nil;
    end;
  finally
    p.Free;
  end;
end;

function IsJSONObjectText(const s: string): Boolean;
var
  d: TJSONData;
begin
  Result := False;
  if Trim(s) = '' then
    Exit;
  d := JSONTryParse(s);
  if d = nil then
    Exit;
  try
    Result := d.JSONType = jtObject;
  finally
    d.Free;
  end;
end;

function SafeArgsJSON(const s: string): string;
begin
  if IsJSONObjectText(s) then
    Result := s
  else
    Result := '{}';
end;

function JParseObj(const s: string): TJSONObject;
var
  d: TJSONData;
begin
  d := JSONTryParse(s);
  if (d <> nil) and (d.JSONType = jtObject) then
    Exit(TJSONObject(d));
  d.Free;
  Result := TJSONObject.Create;
end;

function JStr(o: TJSONObject; const key: string; const def: string): string;
var
  d: TJSONData;
begin
  Result := def;
  if o = nil then
    Exit;
  d := o.Find(key);
  if (d <> nil) and (d.JSONType = jtString) then
    Result := d.AsString;
end;

function JInt(o: TJSONObject; const key: string; def: Integer): Integer;
var
  d: TJSONData;
begin
  Result := def;
  if o = nil then
    Exit;
  d := o.Find(key);
  if d = nil then
    Exit;
  if d.JSONType = jtNumber then
    Result := d.AsInteger;
end;

function JBool(o: TJSONObject; const key: string; def: Boolean): Boolean;
var
  d: TJSONData;
begin
  Result := def;
  if o = nil then
    Exit;
  d := o.Find(key);
  if (d <> nil) and (d.JSONType = jtBoolean) then
    Result := d.AsBoolean;
end;

function JObj(o: TJSONObject; const key: string): TJSONObject;
var
  d: TJSONData;
begin
  Result := nil;
  if o = nil then
    Exit;
  d := o.Find(key);
  if (d <> nil) and (d.JSONType = jtObject) then
    Result := TJSONObject(d);
end;

function JArr(o: TJSONObject; const key: string): TJSONArray;
var
  d: TJSONData;
begin
  Result := nil;
  if o = nil then
    Exit;
  d := o.Find(key);
  if (d <> nil) and (d.JSONType = jtArray) then
    Result := TJSONArray(d);
end;

function EscapeJSONStr(const s: string): string;
var
  i: Integer;
  c: Char;
begin
  Result := '"';
  for i := 1 to Length(s) do
  begin
    c := s[i];
    case c of
      '"': Result := Result + '\"';
      '\': Result := Result + '\\';
      #8: Result := Result + '\b';
      #9: Result := Result + '\t';
      #10: Result := Result + '\n';
      #12: Result := Result + '\f';
      #13: Result := Result + '\r';
    else
      if Ord(c) < 32 then
        Result := Result + '\u' + IntToHex(Ord(c), 4)
      else
        Result := Result + c;
    end;
  end;
  Result := Result + '"';
end;

type
  TKeyPair = record
    Key: string;
    Val: TJSONData;
  end;

function CanonicalData(d: TJSONData): string;
var
  i, j: Integer;
  o: TJSONObject;
  a: TJSONArray;
  pairs: array of TKeyPair;
  tmp: TKeyPair;
  sb: string;
begin
  if d = nil then
    Exit('null');
  case d.JSONType of
    jtNull: Result := 'null';
    jtBoolean: Result := BoolStr(d.AsBoolean);
    jtNumber:
      begin
        if d is TJSONIntegerNumber then
          Result := IntToStr(d.AsInt64)
        else
          Result := FloatToStrF(d.AsFloat, ffGeneral, 17, 0);
        // 去掉小数点后多余的 0 与本地化逗号
        Result := StringReplace(Result, ',', '.', [rfReplaceAll]);
      end;
    jtString: Result := EscapeJSONStr(d.AsString);
    jtArray:
      begin
        a := TJSONArray(d);
        sb := '[';
        for i := 0 to a.Count - 1 do
        begin
          if i > 0 then
            sb := sb + ',';
          sb := sb + CanonicalData(a.Items[i]);
        end;
        Result := sb + ']';
      end;
    jtObject:
      begin
        o := TJSONObject(d);
        SetLength(pairs, o.Count);
        for i := 0 to o.Count - 1 do
        begin
          pairs[i].Key := o.Names[i];
          pairs[i].Val := o.Items[i];
        end;
        // 键按字典序
        for i := 0 to High(pairs) - 1 do
          for j := 0 to High(pairs) - 1 - i do
            if pairs[j].Key > pairs[j + 1].Key then
            begin
              tmp := pairs[j];
              pairs[j] := pairs[j + 1];
              pairs[j + 1] := tmp;
            end;
        sb := '{';
        for i := 0 to High(pairs) do
        begin
          if i > 0 then
            sb := sb + ',';
          sb := sb + EscapeJSONStr(pairs[i].Key) + ':' + CanonicalData(pairs[i].Val);
        end;
        Result := sb + '}';
      end;
  else
    Result := 'null';
  end;
end;

function CanonicalJSON(const s: string): string;
var
  d: TJSONData;
  t: string;
begin
  t := TrimU(s);
  if t = '' then
    Exit('{}');
  d := JSONTryParse(t);
  if d = nil then
    // 解析不了就把空白折叠掉，至少让两次同样的坏参数能对上
    Exit(JoinStr(SplitStr(t, ' '), ''));
  try
    Result := CanonicalData(d);
  finally
    d.Free;
  end;
end;

function CompactJSON(d: TJSONData): string;
begin
  Result := CanonicalData(d);
end;

function QuoteJSONStr(const s: string): string;
var
  j: TJSONString;
begin
  j := TJSONString.Create(s);
  try
    Result := j.AsJSON;
  finally
    j.Free;
  end;
end;

function PrettyJSON(d: TJSONData; const Unit_: string): string;

  function Walk(D: TJSONData; Level: Integer): string;
  var
    i: Integer;
    pad, inner: string;
    a: TJSONArray;
    o: TJSONObject;
    parts: TStringList;
  begin
    pad := StringOfChar(' ', Length(Unit_) * Level);
    inner := StringOfChar(' ', Length(Unit_) * (Level + 1));
    case D.JSONType of
      jtArray:
        begin
          a := TJSONArray(D);
          if a.Count = 0 then
            Exit('[]');
          parts := TStringList.Create;
          try
            for i := 0 to a.Count - 1 do
              parts.Add(inner + Walk(a.Items[i], Level + 1));
            Result := '[' + #10 + JoinList(parts, ',' + #10) + #10 + pad + ']';
          finally
            parts.Free;
          end;
        end;
      jtObject:
        begin
          o := TJSONObject(D);
          if o.Count = 0 then
            Exit('{}');
          parts := TStringList.Create;
          try
            for i := 0 to o.Count - 1 do
              parts.Add(inner + QuoteJSONStr(o.Names[i]) + ': ' +
                Walk(o.Items[i], Level + 1));
            Result := '{' + #10 + JoinList(parts, ',' + #10) + #10 + pad + '}';
          finally
            parts.Free;
          end;
        end;
      jtString:
        Result := QuoteJSONStr(D.AsString);
    else
      Result := D.AsJSON;
    end;
  end;

begin
  if d = nil then
    Exit('null');
  Result := Walk(d, 0);
end;

end.
