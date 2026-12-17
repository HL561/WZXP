program wzxp;
{ WZXP — Lazarus 原生桌面复刻版。
  启动装配：装配各子系统后开一个 LCL 窗口（不再起本地 HTTP 服务）。
  支持 --config= --workdir= --engine= 三个命令行参数。
  单实例：再双击一次不会开出第二个进程，只会把已有窗口拉到前台（见 wxsingle）。 }

{$mode objfpc}{$H+}{$codepage utf8}

{ 程序图标（MAINICON）编进 exe：资源管理器里看到的、任务栏、Alt-Tab 都是它。
  appicon.res 由 appicon.rc + icon.ico 经 fpcres 生成，见 build-fpc.sh / build.bat。

  资源文件故意**不叫** wzx.res：lazbuild 每次构建都会把
  `<工程名>.res` 当成自己的地盘重写一遍（只塞 .lpi 里那个 16x16 的默认图标，
  没有 MAINICON），图标因此会凭空消失。换个名字就互不打扰。 }
{$R appicon.res}

{ 文件属性 → 详细信息（文件说明 / 文件版本 / 产品名 / 版权 / 内部名 …）。
  version.res 由 tools/mkver.py 生成：版本号直接取 wxhub.versionText，文案在脚本
  顶部的 STRINGS 里。**别改成写进 appicon.rc** —— fpcres 编 VERSIONINFO 时把字符
  串长度按字符数记（标准是字节数），Windows 读出来每个字段尾巴多一个字符。 }
{$R version.res}

uses
  {$IFDEF UNIX}
  {$IFDEF UseCThreads}cthreads,{$ENDIF}
  {$ENDIF}
  Interfaces, Forms, SysUtils, wxsingle, wxmain, wxui, wxupdate;

var
  opt: TWxOptions;
  i: Integer;
  arg: string;
begin
  DefaultSystemCodePage := CP_UTF8;

  { 单实例：必须在装配任何子系统（读配置、开日志、起 MCP）之前判断。
    已经有实例在跑的话，AcquireSingleInstance 会把它拎到前台，这里直接退出——
    连配置文件都不碰，免得两个进程同时写同一份配置。 }
  if not AcquireSingleInstance then
    Halt(0);

  { 上一次「检查更新」可能留下旧 exe / 更新包：此刻旧进程已退干净，清掉 }
  CleanUpdateLeftovers(ExtractFileDir(ExpandFileName(ParamStr(0))));

  opt := NewWxOptions;
  for i := 1 to ParamCount do
  begin
    arg := ParamStr(i);
    if Copy(arg, 1, 9) = '--config=' then
      opt.ConfigPath := Copy(arg, 10, MaxInt)
    else if Copy(arg, 1, 10) = '--workdir=' then
      opt.WorkDir := Copy(arg, 11, MaxInt)
    else if Copy(arg, 1, 9) = '--engine=' then
      opt.Engine := Copy(arg, 10, MaxInt)
    else if Copy(arg, 1, 13) = '--skills-dir=' then
      opt.SkillsDir := Copy(arg, 14, MaxInt)
    else if Copy(arg, 1, 13) = '--memory-dir=' then
      opt.MemoryDir := Copy(arg, 14, MaxInt)
    else if Copy(arg, 1, 6) = '--mcp=' then
      opt.MCPPath := Copy(arg, 7, MaxInt)
    else if arg = '--tls-relaxed' then
      opt.TlsRelaxed := True;
  end;

  RunApp(opt);
  ReleaseSingleInstance;
end.
