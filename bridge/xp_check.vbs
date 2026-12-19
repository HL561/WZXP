' =============================================================
'  WZXP - Windows XP 环境体检（VBScript，XP 自带 cscript）
'
'  用法（在 wzxp.exe 所在目录，cmd 里）：
'      cscript //nologo xp_check.vbs
'      cscript //nologo xp_check.vbs > xp_check.log 2>&1
'
'  检查：系统/SP/位数/内存/磁盘、系统时间（证书校验依赖）、
'        DNS 解析、hosts/代理、中转桥存活与经桥连通、文件、进程、常用组件
' =============================================================
Option Explicit
On Error Resume Next

Dim Wsh, Fso, nFail, nWarn, hasWmi, drv, freeMB, tf, f, cur, wzxPath

Set Wsh = CreateObject("WScript.Shell")
Set Fso = CreateObject("Scripting.FileSystemObject")
nFail = 0
nWarn = 0
hasWmi = False

' ---------------- 日志文件（脚本同目录 xp_check.log） ----------------
Dim LogPath, LogFile, LogOn
LogOn = False
LogPath = ""
Err.Clear
Set LogFile = Nothing
LogPath = Fso.GetParentFolderName(WScript.ScriptFullName) & "\xp_check.log"
Set LogFile = Fso.CreateTextFile(LogPath, True)
If Err.Number <> 0 Then
  Err.Clear
  LogPath = Wsh.CurrentDirectory & "\xp_check.log"
  Set LogFile = Fso.CreateTextFile(LogPath, True)
  If Err.Number <> 0 Then
    Set LogFile = Nothing
    LogPath = ""
  End If
End If
If Not (LogFile Is Nothing) Then LogOn = True

' ---------------- 输出辅助 ----------------
Sub Emit(s)
  WScript.Echo s
  If LogOn Then
    LogFile.WriteLine s
  End If
End Sub

Sub EchoOut(tag, msg)
  Emit tag & " " & msg
End Sub

Sub OK(msg)
  EchoOut "[ OK ]", msg
End Sub

Sub WARN(msg)
  nWarn = nWarn + 1
  EchoOut "[WARN]", msg
End Sub

Sub FAIL(msg)
  nFail = nFail + 1
  EchoOut "[FAIL]", msg
End Sub

Sub Section(t)
  Emit ""
  Emit "--------------------------------------------------------------"
  Emit "  " & t
  Emit "--------------------------------------------------------------"
End Sub

Function Env(name)
  Env = Wsh.ExpandEnvironmentStrings("%" & name & "%")
End Function

Function RegRead(path)
  Err.Clear
  RegRead = Wsh.RegRead(path)
  If Err.Number <> 0 Then RegRead = ""
End Function

Function RunCapture(cmdLine, waitMs)
  Dim ex, spent
  Err.Clear
  RunCapture = ""
  Set ex = Wsh.Exec(cmdLine)
  If Err.Number <> 0 Then Exit Function
  spent = 0
  Do While ex.Status = 0 And spent < waitMs
    WScript.Sleep 100
    spent = spent + 100
  Loop
  Err.Clear
  RunCapture = ex.StdOut.ReadAll
End Function

Function FirstIPv4(s)
  Dim re, ms
  FirstIPv4 = ""
  Set re = New RegExp
  re.Pattern = "\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}"
  re.Global = False
  Set ms = re.Execute(s)
  If ms.Count > 0 Then FirstIPv4 = ms(0).Value
End Function

' 返回 "状态码|Date头|响应体"；连不上时状态码 = -1，WinHttp 不可用时为 -2
Function HttpGet(url, hdrName, hdrVal, timeoutMs)
  Dim h, st, body, dt, x
  st = -1 : body = "" : dt = ""
  Err.Clear
  Set h = CreateObject("WinHttp.WinHttpRequest.5.1")
  If Err.Number = 0 Then
    h.SetTimeouts timeoutMs, timeoutMs, timeoutMs, timeoutMs
    h.Open "GET", url, False
    If hdrName <> "" Then h.SetRequestHeader hdrName, hdrVal
    Err.Clear
    h.Send
    If Err.Number <> 0 Then body = "ERR: " & Err.Description
    Err.Clear
    st = h.Status
    If Err.Number <> 0 Or st = 0 Then st = -1
    Err.Clear
    dt = h.GetResponseHeader("Date")
    Err.Clear
    If body = "" Then body = h.ResponseText
  End If
  If st <= 0 Then
    ' WinHttp 在 4xx/5xx 时会抛错、个别系统 Status 读不到：换 MSXML2.XMLHTTP 再来一次
    ' （它对 4xx/5xx 不抛错，status 一定能读）
    Err.Clear
    Set x = CreateObject("MSXML2.XMLHTTP")
    If Err.Number = 0 Then
      x.open "GET", url, False
      If hdrName <> "" Then x.setRequestHeader hdrName, hdrVal
      Err.Clear
      x.send
      If Err.Number = 0 Then
        st = x.status
        body = x.responseText
        dt = x.getResponseHeader("Date")
      Else
        body = "ERR: " & Err.Description
      End If
    End If
  End If
  HttpGet = CStr(st) & "|" & CStr(dt) & "|" & CStr(body)
End Function

Function Field(s, idx)
  Dim p
  Field = ""
  Err.Clear
  p = Split(s, "|")
  If idx <= UBound(p) Then Field = p(idx)
End Function

' 解析 HTTP Date 头（Sat, 19 Dec 2026 05:57:25 GMT）的日期部分，失败返回 Null
Function ParseHttpDate(s)
  Dim p, months, i, mon
  ParseHttpDate = Null
  If Len(Trim(s)) < 10 Then Exit Function
  p = Split(Trim(s), " ")
  If UBound(p) < 4 Then Exit Function
  months = Array("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
  mon = 0
  For i = 0 To 11
    If LCase(p(2)) = LCase(months(i)) Then mon = i + 1
  Next
  If mon = 0 Then Exit Function
  ParseHttpDate = DateSerial(CInt(p(3)), mon, CInt(p(1)))
End Function

Function Short(s, n)
  If Len(s) > n Then Short = Left(s, n) & "..." Else Short = s
End Function

Function YesNo(b)
  If b Then YesNo = "有" Else YesNo = "无"
End Function

' =============================================================
Emit "=============================================================="
Emit "  WZXP - XP 环境体检   " & Now
Emit "  当前目录: " & Wsh.CurrentDirectory
Emit "  WSH 版本: " & WScript.Version
Emit "=============================================================="

' ---------------- 1. 操作系统 ----------------
Section "1. 操作系统 / 硬件"
Dim wmi, it, osCap, osVer, osBuild, osCSD, osTotalKB, osFreeKB, gotOs
gotOs = False
osCap = "" : osVer = "" : osBuild = "" : osCSD = "" : osTotalKB = 0 : osFreeKB = 0
Err.Clear
Set wmi = GetObject("winmgmts:\\.\root\cimv2")
If Err.Number = 0 Then hasWmi = True
For Each it In wmi.ExecQuery("SELECT Caption,Version,BuildNumber,CSDVersion,TotalVisibleMemorySize,FreePhysicalMemory FROM Win32_OperatingSystem")
  osCap = it.Caption
  osVer = it.Version
  osBuild = it.BuildNumber
  osCSD = it.CSDVersion
  osTotalKB = it.TotalVisibleMemorySize
  osFreeKB = it.FreePhysicalMemory
  gotOs = True
Next
If gotOs Then
  Emit "  系统: " & osCap
  Emit "  版本: " & osVer & "  Build " & osBuild & "  " & osCSD
  If InStr(osVer, "5.1") > 0 Then
    OK "Windows XP（NT 5.1）"
  ElseIf InStr(osVer, "5.2") > 0 Then
    OK "Windows XP x64 / Server 2003（NT 5.2）"
  Else
    Emit "  提示: 非 XP 内核版本，本脚本针对 XP 的检查项仅供参考"
  End If
  If InStr(LCase(osCSD), "service pack 3") > 0 Then
    OK "已装 Service Pack 3"
  Else
    FAIL "未检测到 Service Pack 3（当前: " & osCSD & "）—— XP 需 SP3"
  End If
  Emit "  物理内存: " & CInt(osTotalKB \ 1024) & " MB（空闲 " & CInt(osFreeKB \ 1024) & " MB）"
  If osTotalKB < 262144 Then WARN "物理内存 < 256MB，可能偏紧"
Else
  WARN "WMI 查询失败，取不到系统信息"
End If
Emit "  处理器架构: " & Env("PROCESSOR_ARCHITECTURE")
Emit "  计算机名: " & Env("COMPUTERNAME") & "  用户: " & Env("USERNAME")

' 磁盘余量
Err.Clear
If Fso.DriveExists(Left(Env("SystemRoot"), 2)) Then
  Set drv = Fso.GetDrive(Left(Env("SystemRoot"), 2))
  If Err.Number = 0 Then
    freeMB = CLng(drv.FreeSpace / 1048576)
    Emit "  系统盘 " & drv.DriveLetter & ": 剩余 " & freeMB & " MB"
    If freeMB < 200 Then WARN "系统盘剩余 < 200MB"
  End If
End If

' ---------------- 2. 系统时间（重点） ----------------
Section "2. 系统时间（HTTPS 证书有效期校验依赖它）"
Emit "  当前时间: " & Now
Emit "  时区: " & RegRead("HKLM\SYSTEM\CurrentControlSet\Control\TimeZoneInformation\StandardName")
Dim yNow
yNow = Year(Now)
If yNow < 2024 Or yNow > 2036 Then
  FAIL "系统年份是 " & yNow & "，与现实不符。证书有效期校验必失败（x509: not yet valid / expired），HTTPS 会连不上 —— 请先把时间校准到 2026 年前后！"
Else
  OK "年份看起来正常（" & yNow & "）"
End If

' 如果桥正在跑，用它的 Date 响应头对照真实日期
Dim pingRes, pingSt, pingDate, netDate, dateDiff
pingRes = HttpGet("http://127.0.0.1:18781/__ping", "", "", 3000)
pingSt = Field(pingRes, 0)
pingDate = Field(pingRes, 1)
If pingSt = "200" Then
  netDate = ParseHttpDate(pingDate)
  If IsNull(netDate) Then
    Emit "  （桥 Date 头解析不了: " & pingDate & "）"
  Else
    dateDiff = DateDiff("d", Date, netDate)
    If Abs(dateDiff) >= 2 Then
      FAIL "系统日期与网络时间相差 " & dateDiff & " 天 —— 必须校准时间，否则证书校验失败！"
    Else
      OK "系统日期与网络时间一致（时区误差 " & dateDiff & " 天，正常）"
    End If
  End If
Else
  Emit "  （桥没在跑，跳过与网络时间对照 —— 可先开 WZXP 发一条消息让桥起来再重跑）"
End If

' ---------------- 3. 域名解析 / hosts / 代理 ----------------
Section "3. 系统 DNS 解析"
Dim pingOut, dnsIp
pingOut = RunCapture(Env("SystemRoot") & "\system32\ping.exe -n 1 -w 3000 api.deepseek.com", 8000)
dnsIp = FirstIPv4(pingOut)
If dnsIp <> "" Then
  OK "api.deepseek.com -> " & dnsIp
Else
  FAIL "系统解析 api.deepseek.com 失败（ping 输出里没有 IP）—— 检查网卡 DNS 设置 / 网络连接"
End If

' hosts 有没有写死条目
Dim hostsPath, ts, line, inHosts
hostsPath = Env("SystemRoot") & "\system32\drivers\etc\hosts"
If Fso.FileExists(hostsPath) Then
  Err.Clear
  Set ts = Fso.OpenTextFile(hostsPath, 1, False)
  inHosts = False
  If Err.Number = 0 Then
    Do While Not ts.AtEndOfStream
      line = Trim(ts.ReadLine)
      If Len(line) > 0 And Left(line, 1) <> "#" Then
        If InStr(LCase(line), "api.deepseek.com") > 0 Then inHosts = True
      End If
    Loop
    ts.Close
    If inHosts Then
      WARN "hosts 文件里写了 api.deepseek.com —— 若 IP 已变会导致连不上，建议删掉该行"
    Else
      OK "hosts 里没有 api.deepseek.com 的写死条目"
    End If
  End If
Else
  Emit "  （没有 hosts 文件，跳过）"
End If

' 系统代理（WinInet）
Dim proxyEn, proxySrv
proxyEn = RegRead("HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings\ProxyEnable")
proxySrv = RegRead("HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings\ProxyServer")
If CStr(proxyEn) = "1" Then
  WARN "系统 Internet 代理是开的: " & proxySrv & "（WZXP 走桥时是直连，不受影响；其它走代理的程序会受影响）"
Else
  OK "未启用系统代理"
End If

' ---------------- 4. 中转桥 ----------------
Section "4. 中转桥 wxtlsbridge（XP 必须靠它）"
If pingSt = "200" Then
  OK "桥在 127.0.0.1:18781 上响应: " & Short(Field(pingRes, 2), 60)
Else
  WARN "桥没在跑（127.0.0.1:18781 无响应）—— 先打开 WZXP 发一条消息，桥会被自动拉起；再重跑本脚本"
End If

Dim upRes, upSt, upBody
upRes = HttpGet("http://127.0.0.1:18781/chat/completions", "X-Wx-Upstream", "https://api.deepseek.com", 20000)
upSt = Field(upRes, 0)
upBody = Field(upRes, 2)
If pingSt <> "200" Then
  Emit "  （桥没在跑，跳过经桥连通测试）"
ElseIf upSt = "-1" Then
  FAIL "连不上本机桥 127.0.0.1:18781: " & Short(upBody, 120)
ElseIf upSt = "502" Then
  If InStr(LCase(upBody), "no such host") > 0 Or InStr(LCase(upBody), "lookup") > 0 Then
    FAIL "桥回 502：域名解析失败（no such host）—— 桥是旧版（没有 ANSI 解析兜底），或系统 DNS 不行"
  ElseIf InStr(LCase(upBody), "x509") > 0 Or InStr(LCase(upBody), "certificate") > 0 Then
    FAIL "桥回 502：证书校验失败（多半是系统时间不对）—— " & Short(upBody, 140)
  Else
    FAIL "桥回 502：上游连不上 —— " & Short(upBody, 160)
  End If
ElseIf upSt = "-2" Then
  WARN "WinHttp 不可用，无法测试桥转发: " & Short(upBody, 100)
Else
  OK "经桥请求 api.deepseek.com 打通（HTTP " & upSt & "，说明 DNS+握手+证书校验都过了）"
End If

' ---------------- 5. WZXP 文件 ----------------
Section "5. WZXP 相关文件"
cur = Wsh.CurrentDirectory
wzxPath = cur & "\wzxp.exe"
If Fso.FileExists(wzxPath) Then
  Set f = Fso.GetFile(wzxPath)
  OK "wzxp.exe 存在（" & f.Size & " 字节，修改于 " & f.DateLastModified & "）"
Else
  WARN "当前目录没有 wzxp.exe —— 请在 wzxp.exe 所在目录运行本脚本"
End If
If Fso.FileExists(cur & "\wzxp.json") Then
  OK "wzxp.json 存在"
Else
  Emit "  提示: 当前目录没有 wzxp.json（可能用默认路径）"
End If

' 桥的候选位置（WZXP 优先用散装的，再用内嵌释放的）
Dim candidates, c, foundBridge, bsz
candidates = Array(cur & "\wxtlsbridge.exe", cur & "\bridge\wxtlsbridge.exe", Env("LOCALAPPDATA") & "\WZX\wxtlsbridge.exe")
foundBridge = False
For Each c In candidates
  If Left(c, 1) <> "\" And InStr(c, "%") = 0 And Fso.FileExists(c) Then
    Set f = Fso.GetFile(c)
    Emit "  找到桥: " & c & "（" & f.Size & " 字节，修改于 " & f.DateLastModified & "）"
    foundBridge = True
  End If
Next
If Not foundBridge Then
  Emit "  未找到散装 wxtlsbridge.exe —— 正常，WZXP 会从内嵌资源释放到 " & Env("LOCALAPPDATA") & "\WZX\"
End If

' TEMP 可写
Err.Clear
Set tf = Fso.CreateTextFile(Env("TEMP") & "\wzxp_probe.tmp", True)
If Err.Number = 0 Then
  tf.WriteLine "probe"
  tf.Close
  Fso.DeleteFile Env("TEMP") & "\wzxp_probe.tmp", True
  OK "TEMP 目录可写: " & Env("TEMP")
Else
  FAIL "TEMP 目录不可写: " & Env("TEMP") & "（" & Err.Description & "）"
End If

' ---------------- 6. 进程 ----------------
Section "6. 运行中的 WZXP / 桥 进程"
Dim procN
procN = 0
Err.Clear
If hasWmi Then
  For Each it In wmi.ExecQuery("SELECT Name,ProcessId FROM Win32_Process WHERE Name='wzxp.exe' OR Name='wxtlsbridge.exe'")
    Emit "  " & it.Name & "  PID=" & it.ProcessId
    procN = procN + 1
  Next
End If
If procN = 0 Then
  Emit "  （未发现 wzxp.exe / wxtlsbridge.exe 进程）"
End If

' ---------------- 7. 其它环境 ----------------
Section "7. 其它常用组件（信息）"
Emit "  IE 版本: " & RegRead("HKLM\SOFTWARE\Microsoft\Internet Explorer\Version")
If Fso.FileExists(Env("SystemRoot") & "\Microsoft.NET\Framework\v4.0.30319\mscoree.dll") Then
  Emit "  .NET: 4.x 已装"
ElseIf Fso.FileExists(Env("SystemRoot") & "\Microsoft.NET\Framework\v2.0.50727\mscoree.dll") Then
  Emit "  .NET: 2.0/3.5 已装"
Else
  Emit "  .NET: 未检测到"
End If
If Fso.FileExists("C:\Python34\python.exe") Then
  Emit "  Python: C:\Python34\python.exe 存在"
Else
  Emit "  Python: C:\Python34\python.exe 未找到"
End If
Emit "  字体雅黑: " & YesNo(Fso.FileExists(Env("SystemRoot") & "\Fonts\msyh.ttc"))
Emit "  字体宋体: " & YesNo(Fso.FileExists(Env("SystemRoot") & "\Fonts\simsun.ttc"))
Emit "  桌面分辨率: " & Wsh.RegRead("HKCU\Control Panel\Desktop\WindowMetrics\AppliedDPI") & " DPI"

' ---------------- 结论 ----------------
Emit ""
Emit "=============================================================="
Emit "  结论: FAIL=" & nFail & "  WARN=" & nWarn
If nFail > 0 Then
  Emit "  有阻塞项，按上面 [FAIL] 的提示处理"
Else
  Emit "  未发现阻塞项"
End If
Emit "=============================================================="
If LogOn Then
  LogFile.Close
  WScript.Echo "日志已写入: " & LogPath
Else
  WScript.Echo "(xp_check.log 写不进去，只有屏幕输出)"
End If
