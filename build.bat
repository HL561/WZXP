@echo off
rem ============================================================================
rem  WZXP (Lazarus port) build script -- uses the Lazarus project file
rem
rem  Usage:
rem      build.bat          normal build (incremental)
rem      build.bat clean    wipe intermediates, then full build
rem
rem  Output: wzxp.exe  (32-bit GUI subsystem, ~2.2 MB)
rem
rem  注: 脚本里的 echo 文字一律用 ASCII —— cmd 默认 GBK 代码页，UTF-8 中文会乱码。
rem      注释行不显示，用中文无所谓。
rem ============================================================================
setlocal
cd /d "%~dp0"

rem ---- 按本机实际情况改这一行 ----------------------------------------------
set "LAZBUILD=C:\lazarus\lazbuild.exe"
rem -------------------------------------------------------------------------

if not exist "%LAZBUILD%" (
  echo [ERROR] lazbuild not found: %LAZBUILD%
  echo         Edit LAZBUILD in this script, or use build-fpc.sh instead.
  exit /b 1
)

if /i "%~1"=="clean" (
  echo [clean] lib\ and *.o *.ppu *.or *.a
  if exist lib rmdir /s /q lib
  del /q *.o *.ppu *.or *.a 2>nul
  del /q src\*.o src\*.ppu src\*.a 2>nul
)

rem 旧进程会锁住 exe，链接阶段报 "Can't create object file ... error code 5"
taskkill /f /im wzxp.exe >nul 2>&1
taskkill /f /im wzx.exe >nul 2>&1

rem ---- icon resource -------------------------------------------------------
rem  wzxp.lpr 里是 {$R appicon.res}，所以 .res 必须比 .ico 新。
rem  这里用 fpc 自带的 fpcres 重编一遍（lazbuild 不会替我们管这个 .res）。
set "FPCRES="
for %%D in ("%LAZBUILD%\..\fpc\3.2.2\bin\i386-win32\fpcres.exe" ^
            "%LAZBUILD%\..\fpc\3.2.2\bin\x86_64-win64\fpcres.exe" ^
            "%LAZBUILD%\..\fpc\3.0.4\bin\i386-win32\fpcres.exe") do (
  if exist "%%~D" set "FPCRES=%%~D"
)
if not defined FPCRES (
  for /r "%LAZBUILD%\..\fpc" %%F in (fpcres.exe) do (
    if not defined FPCRES set "FPCRES=%%F"
  )
)
if defined FPCRES (
  if exist icon.ico if exist appicon.rc (
    "%FPCRES%" -of res appicon.rc -o appicon.res >nul
    echo [icon] appicon.res regenerated
  )
) else (
  echo [icon] fpcres.exe not found, reusing existing appicon.res
)

rem ---- version resource ----------------------------------------------------
rem  wzxp.lpr also has {$R version.res} (Explorer "Properties > Details").
rem  fpcres cannot build VERSIONINFO correctly (string lengths written in
rem  characters, not bytes), so a helper script writes a standard .res itself.
rem  Version numbers come from versionText in src\wxhub.pas.
rem  This repo ships the generated version.res; the helper script is not included.
rem  Keep this block ASCII-only: cmd runs with the GBK code page and would
rem  mis-parse UTF-8 Chinese comments.
if exist tools\mkver.py (
  python tools\mkver.py >nul 2>&1
  if errorlevel 1 (
    if exist version.res (
      echo [ver] python not available, reusing existing version.res
    ) else (
      echo [ERROR] version.res missing and regeneration failed ^(needs python^).
      exit /b 1
    )
  ) else (
    echo [ver] version.res regenerated
  )
) else (
  if exist version.res (
    echo [ver] reusing existing version.res
  ) else (
    echo [ERROR] version.res missing ^(version resource file^).
    exit /b 1
  )
)

echo [build] "%LAZBUILD%" wzxp.lpi
"%LAZBUILD%" wzxp.lpi
if errorlevel 1 (
  echo.
  echo [FAILED] compile errors, see above.
  exit /b 1
)

if not exist wzxp.exe (
  echo [FAILED] compile reported success but wzxp.exe is missing.
  exit /b 1
)

for %%F in (wzxp.exe) do echo [done] %%~fF  %%~zF bytes
endlocal
