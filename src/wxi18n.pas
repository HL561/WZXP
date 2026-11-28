unit wxi18n;
{ 界面语言：中文 / English / 跟随系统。

  只管**看得见**的字：按钮、标签、提示、菜单。系统提示词、工具说明、
  写进对话的内容一律不动 —— 换个界面语言不该改变 agent 的行为，
  也不该让模型收到一份英文提示词后再也读不懂用户的上下文。

  取词写法是 Tr('中文', 'English')：两种语言写在一起，运行期二选一。
  不用键值表是为了「改文案时两边一定同时看到」—— 漏翻在界面上很显眼，
  但在几百行外的另一个文件里就没人查了。 }

{$mode objfpc}{$H+}{$codepage utf8}

interface

uses
  SysUtils, Windows;

type
  TLangMode = (lmAuto, lmZh, lmEn);

const
  cLangCount = 3;
  { 配置文件里的取值。auto = 跟随系统 }
  cLangKeys: array[TLangMode] of string = ('auto', 'zh', 'en');

var
  { 用户选的那一档（下拉框显示的就是它） }
  gLangMode: TLangMode = lmAuto;
  { 真正生效的那一档：auto 已经按系统语言解析成中文或英文。True = 英文 }
  gLangEn: Boolean = False;

function LangModeOf(const s: string): TLangMode;
function LangModeKey(m: TLangMode): string;
{ 下拉框里显示的名字：自动那项要把「跟随系统」写清楚，否则看不出它会变 }
function LangModeName(m: TLangMode): string;
function SystemLangIsChinese: Boolean;
{ 某一档「如果现在切过去」会是英文吗（auto 按系统算） }
function LangEnOf(m: TLangMode): Boolean;
procedure SetLangMode(m: TLangMode);
{ 启动装配时调一次，把配置里的 ui_lang 定下来 }
procedure ApplyLangFromConfig(const key: string);
{ 取词：中文在前，英文在后 }
function Tr(const zh, en: string): string;

implementation

function LangModeOf(const s: string): TLangMode;
var
  t: string;
begin
  t := LowerCase(Trim(s));
  if (t = 'zh') or (t = 'cn') or (t = 'zh-cn') or (t = 'chinese') then
    Result := lmZh
  else if (t = 'en') or (t = 'en-us') or (t = 'english') then
    Result := lmEn
  else
    Result := lmAuto;
end;

function LangModeKey(m: TLangMode): string;
begin
  Result := cLangKeys[m];
end;

function LangModeName(m: TLangMode): string;
begin
  case m of
    lmZh: Result := Tr('中文', 'Chinese');
    lmEn: Result := 'English';
    else  Result := Tr('自动（跟随系统）', 'Auto (system)');
  end;
end;

{ Windows 的「显示语言」。LCID 低 10 位是主语言 ID，0x04 = 中文。
  zh-TW / zh-HK 也算中文 —— 界面这套是简体，但比给港澳台用户看英文强。
  没用 GetUserDefaultUILanguage：FPC 的 Windows 单元没声明它，
  而 LCID 是同一份数据的另一种拿法（LANGIDFROMLCID 就是取低 16 位）。 }
function SystemLangIsChinese: Boolean;
var
  lcid: DWORD;
begin
  lcid := GetUserDefaultLCID;
  Result := (lcid and $3FF) = LANG_CHINESE;
end;

function LangEnOf(m: TLangMode): Boolean;
begin
  case m of
    lmZh: Result := False;
    lmEn: Result := True;
    else  Result := not SystemLangIsChinese;
  end;
end;

procedure SetLangMode(m: TLangMode);
begin
  gLangMode := m;
  gLangEn := LangEnOf(m);
end;

procedure ApplyLangFromConfig(const key: string);
begin
  SetLangMode(LangModeOf(key));
end;

function Tr(const zh, en: string): string;
begin
  if gLangEn then
    Result := en
  else
    Result := zh;
end;

end.
