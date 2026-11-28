unit wxsecret;
{ API Key 的本地加密。
  用 Windows 自带的 DPAPI（CryptProtectData / CryptUnprotectData）：
  密文与「当前用户 + 本机」绑定，换台机器或换个账户解不开 —— 这正是我们要的效果，
  而且不用自己管密钥（没有主密码，也就没有「主密码忘了」这种支持工单）。

  存盘格式：  api_key_enc = "dpapi1:" + base64(DPAPI 密文)
  base64 自己写，不想为几十行代码去引一个单元、还要操心搜索路径。

  注意：DPAPI 解不开时（配置从别的机器拷来的）不要清掉密文，
  见 wxconfig 里的 KeyBroken 处理。 }

{$mode objfpc}{$H+}{$codepage utf8}
{$warn 4104 off}{$warn 4105 off}

interface

const
  SecretPrefix = 'dpapi1:';

{ 本机能不能用 DPAPI（理论上 Win2000 以后都有） }
function SecretReady: Boolean;
{ 加密；失败返回空串 }
function SecretEncrypt(const plain: string): string;
{ 解密；不是本程序写的那串、或换了机器，都返回 False }
function SecretDecrypt(const enc: string; out plain: string): Boolean;
{ 判断某个字符串是不是我们的密文格式 }
function IsSecretCipher(const s: string): Boolean;

implementation

uses
  SysUtils, Windows, wxutil;

type
  TWxBlob = record
    cbData: DWORD;
    pbData: PByte;
  end;
  PTWxBlob = ^TWxBlob;

function CryptProtectData(var pDataIn: TWxBlob; szDataDescr: PWideChar;
  pOptionalEntropy: PTWxBlob; pvReserved: Pointer; pPromptStruct: Pointer;
  dwFlags: DWORD; var pDataOut: TWxBlob): BOOL;
  stdcall; external 'crypt32' name 'CryptProtectData';
function CryptUnprotectData(var pDataIn: TWxBlob; ppszDataDescr: Pointer;
  pOptionalEntropy: PTWxBlob; pvReserved: Pointer; pPromptStruct: Pointer;
  dwFlags: DWORD; var pDataOut: TWxBlob): BOOL;
  stdcall; external 'crypt32' name 'CryptUnprotectData';

const
  CRYPTPROTECT_UI_FORBIDDEN = $1;
  { 这串「盐」也参与加密：别的程序就算拿到密文，用同样的用户身份也解不开。
    改名 WZXP 后**不能动**它 —— 一改，所有已经存进配置的 api_key_enc
    全都解不开，等于把用户的 Key 清空。 }
  SecretEntropy = 'WZX.Lazarus.api_key.v1';

var
  GChecked: Boolean = False;
  GReady: Boolean = False;

function SecretReady: Boolean;
var
  h: HMODULE;
begin
  if not GChecked then
  begin
    GChecked := True;
    h := LoadLibraryW('crypt32.dll');
    GReady := (h <> 0);
    if h <> 0 then
      FreeLibrary(h);
  end;
  Result := GReady;
end;

function IsSecretCipher(const s: string): Boolean;
begin
  Result := StartsWith(s, SecretPrefix);
end;

{ ---------------- base64 ---------------- }

const
  B64Chars: array[0..63] of Char =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

function B64Encode(p: PByte; len: Integer): string;
var
  i, n: Integer;
  b0, b1, b2: Byte;
begin
  SetLength(Result, ((len + 2) div 3) * 4);
  n := 1;
  i := 0;
  while i < len do
  begin
    b0 := p[i];
    if i + 1 < len then b1 := p[i + 1] else b1 := 0;
    if i + 2 < len then b2 := p[i + 2] else b2 := 0;
    Result[n] := B64Chars[b0 shr 2];
    Result[n + 1] := B64Chars[((b0 and 3) shl 4) or (b1 shr 4)];
    if i + 1 < len then
      Result[n + 2] := B64Chars[((b1 and 15) shl 2) or (b2 shr 6)]
    else
      Result[n + 2] := '=';
    if i + 2 < len then
      Result[n + 3] := B64Chars[b2 and 63]
    else
      Result[n + 3] := '=';
    Inc(n, 4);
    Inc(i, 3);
  end;
end;

function B64Val(c: Char): Integer;
begin
  case c of
    'A'..'Z': Result := Ord(c) - Ord('A');
    'a'..'z': Result := Ord(c) - Ord('a') + 26;
    '0'..'9': Result := Ord(c) - Ord('0') + 52;
    '+': Result := 62;
    '/': Result := 63;
  else
    Result := -1;
  end;
end;

function B64Decode(const s: string; out buf: Pointer; out len: Integer): Boolean;
var
  i, n, v, acc, bits: Integer;
  out_: PByte;
begin
  Result := False;
  buf := nil;
  len := 0;
  if s = '' then
    Exit(True);
  GetMem(out_, (Length(s) div 4 + 1) * 3);
  n := 0;
  acc := 0;
  bits := 0;
  for i := 1 to Length(s) do
  begin
    if s[i] = '=' then
      Break;
    v := B64Val(s[i]);
    if v < 0 then
    begin
      FreeMem(out_);
      Exit;
    end;
    acc := (acc shl 6) or v;
    Inc(bits, 6);
    if bits >= 8 then
    begin
      Dec(bits, 8);
      out_[n] := Byte((acc shr bits) and $FF);
      Inc(n);
    end;
  end;
  buf := out_;
  len := n;
  Result := True;
end;

{ ---------------- 加解密 ---------------- }

procedure EntropyBlob(var b: TWxBlob);
begin
  b.cbData := Length(SecretEntropy);
  b.pbData := PByte(PAnsiChar(SecretEntropy));
end;

function SecretEncrypt(const plain: string): string;
var
  in_, out_, ent: TWxBlob;
  ok: Boolean;
  b64: string;
begin
  Result := '';
  if plain = '' then
    Exit;
  if not SecretReady then
    Exit;
  FillChar(in_, SizeOf(in_), 0);
  FillChar(out_, SizeOf(out_), 0);
  in_.cbData := Length(plain);
  in_.pbData := PByte(PAnsiChar(plain));
  EntropyBlob(ent);
  ok := CryptProtectData(in_, nil, @ent, nil, nil, CRYPTPROTECT_UI_FORBIDDEN, out_);
  if not ok then
    Exit;
  try
    b64 := B64Encode(out_.pbData, out_.cbData);
  finally
    if out_.pbData <> nil then
      LocalFree(HLOCAL(out_.pbData));
  end;
  Result := SecretPrefix + b64;
end;

function SecretDecrypt(const enc: string; out plain: string): Boolean;
var
  in_, out_, ent: TWxBlob;
  buf: Pointer;
  len: Integer;
  body: string;
begin
  Result := False;
  plain := '';
  if not IsSecretCipher(enc) then
    Exit;
  body := Copy(enc, Length(SecretPrefix) + 1, Length(enc));
  if not B64Decode(body, buf, len) then
    Exit;
  if len <= 0 then
  begin
    if buf <> nil then
      FreeMem(buf);
    Exit;
  end;
  FillChar(in_, SizeOf(in_), 0);
  FillChar(out_, SizeOf(out_), 0);
  in_.cbData := len;
  in_.pbData := PByte(buf);
  EntropyBlob(ent);
  try
    if not CryptUnprotectData(in_, nil, @ent, nil, nil,
      CRYPTPROTECT_UI_FORBIDDEN, out_) then
      Exit;
    try
      SetLength(plain, out_.cbData);
      if out_.cbData > 0 then
        Move(out_.pbData^, plain[1], out_.cbData);
      Result := True;
    finally
      if out_.pbData <> nil then
        LocalFree(HLOCAL(out_.pbData));
    end;
  finally
    FreeMem(buf);
  end;
end;

end.
