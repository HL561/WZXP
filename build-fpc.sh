#!/bin/sh
# ============================================================================
#  WZXP（Lazarus 复刻版）—— 纯 fpc 直编，不依赖 lazbuild / Lazarus IDE
#
#  比 lazbuild 快（省掉项目文件解析），适合反复改代码时用。
#  产物与 lazbuild 构建的一致：32 位 GUI 子系统，约 2.2 MB。
#
#  用法:  ./build-fpc.sh          增量构建
#         ./build-fpc.sh clean    先清中间文件
#
#  可通过环境变量覆盖路径:
#         FPC=/path/to/fpc  LAZARUS=/path/to/lazarus  ./build-fpc.sh
# ============================================================================
set -e
cd "$(dirname "$0")"

FPC="${FPC:-/c/lazarus/fpc/3.2.2/bin/i386-win32/fpc.exe}"
# 注意: 这里要写 Windows 风格路径（正斜杠即可）。写 /c/lazarus 的话 fpc 是原生
# Windows 程序，认不出 MSYS 的挂载点，会报 "Can't find unit Interfaces"。
LAZARUS="${LAZARUS:-C:/lazarus}"

# Lazarus 不一定装在 C: 盘（本机就在 E:/lazarus）。默认路径不存在时按盘符扫一遍，
# 免得每次都得手写环境变量；仍然可以用 FPC=/... LAZARUS=/... 强行指定。
if [ ! -f "$FPC" ] || [ ! -d "$LAZARUS/lcl" ]; then
  for cand in C:/lazarus D:/lazarus E:/lazarus F:/lazarus; do
    if [ -f "$cand/fpc/3.2.2/bin/i386-win32/fpc.exe" ] && [ -d "$cand/lcl" ]; then
      FPC="$cand/fpc/3.2.2/bin/i386-win32/fpc.exe"
      LAZARUS="$cand"
      break
    fi
  done
fi

if [ ! -f "$FPC" ]; then
  echo "[错误] 找不到 fpc: $FPC"
  echo "       用 FPC=/path/to/fpc ./build-fpc.sh 指定。"
  exit 1
fi

if [ "$1" = "clean" ]; then
  echo "[清理] lib/ 与 *.o *.ppu *.or *.a"
  rm -rf lib
  rm -f *.o *.ppu *.or *.a src/*.o src/*.ppu src/*.a
fi

# 旧进程占用 exe 会让链接失败。wzxp.exe 是在跑的这份，wzx.exe 是改名前的旧名，
# 两个都收掉，否则它继续拿着同一份配置/记忆目录在跑，容易和前一个进程的写入打架。
taskkill //F //IM wzxp.exe >/dev/null 2>&1 || true
taskkill //F //IM wzx.exe >/dev/null 2>&1 || true

mkdir -p lib

# LCL 的头文件路径必须放进响应文件：写在命令行上的 C:/... 会被 fpc 当成
# 相对路径，报 `Path ".\C:\lazarus\lcl\units\i386-win32" not found`。
RESP=lib/fpc.cfg
cat > "$RESP" <<EOF
-Fu./src
-Fu$LAZARUS/lcl/units/i386-win32
-Fu$LAZARUS/lcl/units/i386-win32/win32
-Fu$LAZARUS/components/lazutils/lib/i386-win32
-Fu$LAZARUS/packager/units/i386-win32
EOF

echo "[构建] $FPC @$RESP"

# ---- 图标资源 ----
# wzxp.lpr 里有 {$R appicon.res}，缺了它 fpc 直接报错，所以每次构建
# 都按 icon.ico 重编一遍（用 fpc 自带的 fpcres；windres 要外部 cpp，Windows 上常缺）。
# 换图标只需替换 icon.ico 再跑本脚本，不用手动删 .res。
FPC_RES="$(dirname "$FPC")/fpcres.exe"
if [ -f icon.ico ] && [ -f appicon.rc ] && [ -f "$FPC_RES" ]; then
  if [ ! -f assets/wx.enc ]; then
    echo "[图标] 缺少 assets/wx.enc（关于窗口的二维码），请从主工程拷一份"
  fi
  "$FPC_RES" -of res appicon.rc -o appicon.res >/dev/null
  echo "[图标] $(wc -c < appicon.res) 字节 -> appicon.res"
else
  echo "[图标] 跳过（缺 icon.ico / appicon.rc / fpcres.exe）"
fi
if [ ! -f appicon.res ]; then
  echo "[错误] 没有 appicon.res，链接会失败。"
  echo "       确认 icon.ico 存在，或手动跑: fpcres -of res appicon.rc -o appicon.res"
  exit 1
fi

# ---- 版本资源 ----
# wzxp.lpr 里还有 {$R version.res}：资源管理器「属性 → 详细信息」那一页。
# 不能用 fpcres 编：它写 VERSIONINFO 时把字符串长度按字符数记（标准是字节数），
# Windows 读出来每个字段尾巴都多一个字符（"0.49" → "0.49X"）。所以得由专用脚本
# 直接写标准 .res，版本号取自 src/wxhub.pas 的 versionText。
# 本仓库不带那个脚本，version.res 已经生成好放在根目录；版本号变了要手工换文件。
# 主工程里若有 tools/mkver.py，下面的分支会自动重新生成。
PYTHON="${PYTHON:-python}"
if [ -f tools/mkver.py ]; then
  if "$PYTHON" tools/mkver.py >/dev/null 2>&1; then
    echo "[版本] version.res $(wc -c < version.res) 字节"
  elif [ -f version.res ]; then
    echo "[版本] python 不可用，沿用已有 version.res"
  else
    echo "[错误] 没有 version.res，且无法重新生成（需要 python 与版本资源脚本）。"
    exit 1
  fi
elif [ -f version.res ]; then
  echo "[版本] 沿用已有 version.res（$(wc -c < version.res) 字节）"
else
  echo "[错误] 缺少 version.res（版本资源文件，仓库根目录应有一份）。"
  exit 1
fi

# -Mobjfpc   ObjFPC 模式（单元头里已写 {$mode objfpc}，这里再兜一层）
# -Sh        生成引用计数/异常安全的构造函数调用
# -FcUTF8    源码按 UTF-8 解析（中文字符串常量必需）
# -O3 -CX    优化 + 智能链接
# -Xs        剥符号表（不剥的话 exe 会带 20 MB stabs 调试段）
# -WG        Win32 GUI 子系统（否则会附带一个控制台窗口）
# 注意 -o 后面不能有空格：必须写成 -owzxp.exe
"$FPC" -Mobjfpc -Sh -FcUTF8 -vewn -O3 -CX -Xs -WG \
       "@$RESP" -FUlib -owzxp.exe wzxp.lpr

if [ ! -f wzxp.exe ]; then
  echo "[失败] 没有生成 wzxp.exe"
  exit 1
fi

SIZE=$(wc -c < wzxp.exe)
echo "[完成] $(pwd)/wzxp.exe  ${SIZE} 字节"
