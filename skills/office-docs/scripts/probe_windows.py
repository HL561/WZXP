#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""probe_windows.py -- probe Office capabilities on Windows (Windows XP ~ Windows 11)

Usage:
    python probe_windows.py            human-readable report
    python probe_windows.py --json     machine-readable JSON

Compatible with Python 2.6 / 2.7 / 3.x (XP tops out at Python 3.4.4, so this file avoids
f-strings, argparse, dict comprehensions, subprocess.check_output and other newer features).

Read-only probing: it reads the registry, tries imports and checks whether files exist; it starts no Office process.
"""
from __future__ import print_function

import os
import sys

PY2 = sys.version_info[0] == 2

# --------------------------------------------------------------- output encoding ---
_OUT_ENC = None


def _detect_out_enc():
    global _OUT_ENC
    if _OUT_ENC:
        return _OUT_ENC
    enc = None
    try:                                    # Python 3.7+
        enc = sys.stdout.reconfigure.__self__.encoding
    except Exception:
        pass
    if not enc:
        try:
            enc = sys.stdout.encoding
        except Exception:
            enc = None
    if not enc:
        try:
            import ctypes
            cp = ctypes.windll.kernel32.GetConsoleOutputCP()
            enc = "cp%d" % cp if cp else None
        except Exception:
            enc = None
    _OUT_ENC = enc or ("mbcs" if os.name == "nt" else "utf-8")
    try:
        import codecs
        codecs.lookup(_OUT_ENC)
    except Exception:
        _OUT_ENC = "utf-8"
    return _OUT_ENC


def emit(text=u""):
    """Print safely for the console code page (characters a GBK console cannot render are replaced; never raises)."""
    if PY2 and isinstance(text, str):
        try:
            text = text.decode("utf-8")
        except Exception:
            text = text.decode("mbcs", "replace")
    elif not PY2 and isinstance(text, bytes):
        text = text.decode("utf-8", "replace")
    enc = _detect_out_enc()
    data = (text + u"\n").encode(enc, "replace")
    try:
        if PY2:
            sys.stdout.write(data)
        else:
            sys.stdout.buffer.write(data)
    except Exception:
        sys.stdout.write(data.decode(enc, "replace"))
    try:
        sys.stdout.flush()
    except Exception:
        pass


def head(title):
    emit(u"")
    emit(u"== %s %s" % (title, u"=" * max(2, 58 - len(title))))


# ------------------------------------------------------------------- registry ---
try:
    import winreg                                   # Python 3
except ImportError:
    try:
        import _winreg as winreg                    # Python 2
    except ImportError:
        winreg = None

HKLM = getattr(winreg, "HKEY_LOCAL_MACHINE", None) if winreg else None
HKCR = getattr(winreg, "HKEY_CLASSES_ROOT", None) if winreg else None


def reg_value(root, path, name=None):
    """Read a registry value; when name is None read the default value. Returns None if unreadable and never raises."""
    if winreg is None or root is None:
        return None
    try:
        key = winreg.OpenKey(root, path)
    except Exception:
        return None
    try:
        if name is None:
            val = winreg.QueryValue(key, "")
        else:
            val = winreg.QueryValueEx(key, name)[0]
        return val
    except Exception:
        return None
    finally:
        try:
            key.Close()
        except Exception:
            pass


# -------------------------------------------------------------- system info ---
OS_NAMES = [
    ((5, 0), "Windows 2000"),
    ((5, 1), "Windows XP"),
    ((5, 2), "Windows XP x64 / Server 2003"),
    ((6, 0), "Windows Vista / Server 2008"),
    ((6, 1), "Windows 7 / Server 2008 R2"),
    ((6, 2), "Windows 8 / Server 2012"),
    ((6, 3), "Windows 8.1 / Server 2012 R2"),
]


def os_info():
    """Returns a dict. The registry CurrentBuild is more reliable than GetVersionEx (which the manifest affects)."""
    ver = sys.getwindowsversion() if hasattr(sys, "getwindowsversion") else None
    major, minor, build = (ver.major, ver.minor, ver.build) if ver else (0, 0, 0)
    sp = getattr(ver, "service_pack", "") or ""

    rb = reg_value(HKLM, r"SOFTWARE\Microsoft\Windows NT\CurrentVersion", "CurrentBuild")
    if rb:
        try:
            build = int(str(rb).split(".")[0])
        except Exception:
            pass
    rname = reg_value(HKLM, r"SOFTWARE\Microsoft\Windows NT\CurrentVersion", "ProductName")
    if rname:
        try:
            rname = rname.decode("mbcs") if PY2 and isinstance(rname, str) else rname
        except Exception:
            pass

    if build and build >= 22000:
        name = "Windows 11"
    elif build and build >= 10240:
        name = "Windows 10"
    else:
        name = None
        for (mj, mn), label in OS_NAMES:
            if (major, minor) == (mj, mn):
                name = label
        if name is None:
            name = "Windows (nt %d.%d)" % (major, minor)

    arch = os.environ.get("PROCESSOR_ARCHITECTURE") or ""
    if not arch:
        try:
            import platform
            arch = platform.machine()
        except Exception:
            arch = ""
    wow = bool(os.environ.get("PROCESSOR_ARCHITEW6432")) or ("64" in (arch or ""))
    py_bits = 64 if sys.maxsize > 2 ** 32 else 32

    console_cp = None
    try:
        import ctypes
        console_cp = ctypes.windll.kernel32.GetConsoleOutputCP()
    except Exception:
        pass

    long_paths = reg_value(HKLM, r"SYSTEM\CurrentControlSet\Control\FileSystem",
                           "LongPathsEnabled")

    return {
        "name": name,
        "product_name": rname or "",
        "version": "%d.%d.%d" % (major, minor, build),
        "build": build,
        "service_pack": sp,
        "arch": arch,
        "os_64bit": wow,
        "python_bits": py_bits,
        "console_cp": console_cp,
        "stdout_encoding": _detect_out_enc(),
        "long_paths_enabled": bool(long_paths) if long_paths is not None else None,
        "temp": os.environ.get("TEMP") or os.environ.get("TMP") or "",
    }


# ----------------------------------------------------------- Python environment ---
def python_info():
    info = {
        "version": sys.version.split()[0],
        "series": "%d.%d" % sys.version_info[:2],
        "exe": sys.executable or "",
        "prefix": sys.prefix or "",
    }
    try:
        import pip
        info["pip"] = getattr(pip, "__version__", "installed")
    except ImportError:
        info["pip"] = None
    info["libs"] = {}
    for mod, label in (("docx", "python-docx"), ("openpyxl", "openpyxl"),
                       ("pptx", "python-pptx"), ("xlrd", "xlrd"),
                       ("pandas", "pandas"), ("win32com.client", "pywin32"),
                       ("comtypes", "comtypes"), ("odf", "odfpy")):
        try:
            m = __import__(mod, {}, {}, ["*"]) if "." in mod else __import__(mod)
            v = getattr(m, "__version__", "")
            if not v and mod == "win32com.client":
                v = _dist_version("pywin32")
            info["libs"][label] = v or "OK"
        except Exception:
            info["libs"][label] = None
    return info


def _dist_version(name):
    """Get an installed package version: prefer importlib.metadata (3.8+), fall back to pkg_resources."""
    try:
        from importlib import metadata
        return metadata.version(name)
    except Exception:
        pass
    try:
        import warnings
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            import pkg_resources
            return str(pkg_resources.get_distribution(name).version)
    except Exception:
        return ""


LIB_MAX_VERSION = {
    # (python ceiling) -> last installable version of each library; beyond that only the standard-library path works
    "2.6": {"openpyxl": "2.4.1", "python-docx": "0.8.5", "python-pptx": "0.5.8"},
    "2.7": {"openpyxl": "2.6.4", "python-docx": "0.8.11", "python-pptx": "0.6.21"},
    "3.4": {"openpyxl": "2.6.4", "python-docx": "0.8.11", "python-pptx": "0.6.21"},
    "3.5": {"openpyxl": "3.0.10", "python-docx": "0.8.11", "python-pptx": "0.6.21"},
}


def lib_ceiling(py_series):
    return LIB_MAX_VERSION.get(py_series)


# ------------------------------------------------- Office / WPS / LO probing ---
COM_TARGETS = [
    ("Word", ["Word.Application"], "WINWORD.EXE"),
    ("Excel", ["Excel.Application"], "EXCEL.EXE"),
    ("PowerPoint", ["PowerPoint.Application"], "POWERPNT.EXE"),
    ("WPS-Writer", ["KWPS.Application", "wps.Application"], "wps.exe"),
    ("WPS-Spreadsheet", ["KET.Application", "et.Application"], "et.exe"),
    ("WPS-Presentation", ["KWPP.Application", "wpp.exe"], "wpp.exe"),
]

LO_PATHS = [
    r"C:\Program Files\LibreOffice\program\soffice.exe",
    r"C:\Program Files (x86)\LibreOffice\program\soffice.exe",
    r"%ProgramFiles%\LibreOffice\program\soffice.exe",
]


def _long_path(path):
    """Expand Windows 8.3 short names (C:\\PROGRA~1\\MICROS~2\\...) to the long path.

    Returns the long form when it can be determined, else the input unchanged.
    """
    if not path:
        return path
    try:
        if os.name == "nt":
            import ctypes
            fn = getattr(ctypes.windll.kernel32, "GetLongPathNameW", None)
            if fn is not None:
                need = fn(ctypes.c_wchar_p(path), None, 0)
                if need:
                    buf = ctypes.create_unicode_buffer(need)
                    got = fn(ctypes.c_wchar_p(path), buf, need)
                    if got and buf.value:
                        return buf.value
    except Exception:
        pass
    try:
        return os.path.realpath(path)
    except Exception:
        return path


# Standard install roots to fall back on when the registered path is stale.
# Deliberately built from env vars, never hardcoded drive letters.
_OFFICE_SUBDIRS = (
    r"Microsoft Office\OFFICE11",
    r"Microsoft Office\OFFICE12",
    r"Microsoft Office\OFFICE14",
    r"Microsoft Office\Office15",
    r"Microsoft Office\Office16",
    r"Microsoft Office\root\Office16",
)


def _program_files_dirs():
    """Existing Program Files roots on this machine (32-bit and 64-bit)."""
    dirs = []
    for var in ("ProgramFiles", "ProgramFiles(x86)", "ProgramW6432",
                "CommonProgramFiles"):
        v = os.environ.get(var)
        if v and v not in dirs and os.path.isdir(v):
            dirs.append(v)
    if not dirs and os.name == "nt":
        for v in (r"C:\Program Files", r"C:\Program Files (x86)"):
            if os.path.isdir(v) and v not in dirs:
                dirs.append(v)
    return dirs


def _resolve_server(registered, exename):
    """Find the real executable for a COM server.

    The registry value can be stale or carry a short name that no longer maps to
    the right directory (PROGRA~1\\MICROS~1 was ActiveSync, not Office, on the XP
    box where this was measured). So: take the registered path, then its long
    form, then App Paths, then the standard Office roots.

    Returns (path_or_None, source) where source names where it came from.
    """
    candidates = []
    if registered:
        candidates.append(("registry", registered))
        long_form = _long_path(registered)
        if long_form != registered:
            candidates.append(("registry(long)", long_form))
        # keep the file name, rebuild from App Paths "Path" below
    ap_key = r"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\%s" % exename
    ap_path = reg_value(HKLM, ap_key, "Path")
    ap_exe = reg_value(HKLM, ap_key)
    for src, val in (("app-paths", ap_exe), ("app-paths", ap_path)):
        if not val:
            continue
        val = str(val).strip().strip('"')
        if src == "app-paths" and not val.lower().endswith(".exe"):
            val = os.path.join(val, exename)
        candidates.append((src, val))
    for root in _program_files_dirs():
        for sub in _OFFICE_SUBDIRS:
            candidates.append(("install-root", os.path.join(root, sub, exename)))

    for src, cand in candidates:
        for test in (cand, _long_path(cand)):
            try:
                if test and os.path.isfile(test):
                    return test, src
            except Exception:
                continue
    return None, None


def _clsid_server_path(progid_ver):
    clsid = reg_value(HKCR, progid_ver + r"\CLSID")
    if not clsid:
        return None
    if PY2 and isinstance(clsid, str):
        try:
            clsid = clsid.decode("mbcs")
        except Exception:
            pass
    p = reg_value(HKCR, "CLSID\\%s\\LocalServer32" % clsid)
    if not p:
        return None
    if PY2 and isinstance(p, str):
        try:
            p = p.decode("mbcs")
        except Exception:
            pass
    p = str(p).strip().strip('"')
    if p.lower().endswith(".exe"):
        return p
    # something like "C:\...\WINWORD.EXE" /Automation
    for part in p.split('"'):
        if part.lower().endswith(".exe"):
            return part
    return p.split(" /")[0]


def com_info():
    """Returns {label: {"progid":..., "curver":..., "server":..., "installed":bool}}"""
    out = {}
    for label, progids, exename in COM_TARGETS:
        found = None
        for pid in progids:
            curver = reg_value(HKCR, pid + r"\CurVer")
            if not curver and reg_value(HKCR, pid + r"\CLSID"):
                curver = pid
            if not curver:
                continue
            if PY2 and isinstance(curver, str):
                try:
                    curver = curver.decode("mbcs")
                except Exception:
                    pass
            registered = _clsid_server_path(curver) or _clsid_server_path(pid)
            server, source = _resolve_server(registered, exename)
            if server is None:
                # keep showing what the registry claimed, so the report is honest
                server = registered
            found = {
                "progid": pid,
                "curver": str(curver),
                "server": server,
                "server_source": source,
                "installed": bool(server and os.path.isfile(server)),
            }
            break
        out[label] = found
    return out


def libreoffice_info():
    import shutil
    exe = None
    try:
        exe = shutil.which("soffice") or shutil.which("soffice.exe")
    except AttributeError:                  # Python 2 has no shutil.which
        for d in os.environ.get("PATH", "").split(os.pathsep):
            cand = os.path.join(d, "soffice.exe")
            if os.path.isfile(cand):
                exe = cand
                break
    if not exe:
        for p in LO_PATHS:
            cand = os.path.expandvars(p)
            if os.path.isfile(cand):
                exe = cand
                break
    return exe


def net_probe(host="pypi.org", port=443, timeout=3):
    """Whether pypi is reachable at the TCP layer. Note: XP only has TLS 1.0, so a successful connect does not mean pip works."""
    import socket
    try:
        s = socket.create_connection((host, port), timeout)
        s.close()
        return True
    except Exception:
        return False


# --------------------------------------------------------------- recommendation ---
def recommend(env):
    py = env["python"]["series"]
    libs = env["python"]["libs"]
    com = env["com"]
    lines = []
    tier = None

    office_com = [k for k in ("Word", "Excel", "PowerPoint")
                  if com.get(k) and com[k]["installed"]]
    wps_com = [k for k in ("WPS-Writer", "WPS-Spreadsheet", "WPS-Presentation")
               if com.get(k) and com[k]["installed"]]

    if "pywin32" in libs and libs["pywin32"] and (office_com or wps_com):
        tier = "A"
        lines.append(u"Path A (COM automation) available: pywin32 is installed and %s was detected."
                     % u"/".join(office_com + wps_com))
        lines.append(u"  -> read/write the new formats, convert legacy .doc/.xls/.ppt and export PDF, at the highest fidelity.")
    elif office_com or wps_com:
        tier = "A-"
        lines.append(u"Office/WPS COM components detected (%s), but pywin32 is missing."
                     % u"/".join(office_com + wps_com))
        lines.append(u"  -> use scripts\\com_office.vbs through cscript (built in from XP to Win11), or install pywin32.")
    else:
        lines.append(u"No Office / WPS COM component detected -> the COM path is unavailable.")

    have = [k for k in ("python-docx", "openpyxl", "python-pptx") if libs.get(k)]
    miss = [k for k in ("python-docx", "openpyxl", "python-pptx") if not libs.get(k)]
    if have:
        lines.append(u"Path B (third-party libraries) available: %s%s"
                     % (u", ".join(have), (u"; missing " + u", ".join(miss)) if miss else u""))
    else:
        lines.append(u"Path B unavailable: none of python-docx / openpyxl / python-pptx is installed.")

    lines.append(u"Path C (pure standard library, zipfile+ElementTree) is always available: read any OOXML, write with write_office.py.")

    ceiling = lib_ceiling(py)
    if ceiling:
        lines.append(u"Python %s is too old; libraries have version ceilings: %s"
                     % (py, u", ".join(u"%s<=%s" % kv for kv in sorted(ceiling.items()))))
        if py in ("2.6", "2.7", "3.4"):
            lines.append(u"  -> pip will probably not reach pypi on these systems (XP has TLS 1.0 only; the old pip certificate has expired)."
                         u"Prefer path A/C, or find an offline whl.")
    if env["os"]["build"] and env["os"]["build"] < 6000:
        lines.append(u"Windows XP/2003: Python ceiling 3.4.4 (32-bit), no guaranteed PowerShell 2.0+,"
                     u"cscript is available -> com_office.vbs is the most reliable COM channel.")
    if env["os"]["python_bits"] == 32 and env["os"]["os_64bit"]:
        lines.append(u"32-bit Python on a 64-bit system: COM uses the 32-bit Office (HKCR is redirected),"
                     u"so reading/writing an xlsx larger than 2 GB fails -> use 64-bit Python or Excel COM.")
    if env["lo"]:
        lines.append(u"LibreOffice available: %s -> the second choice for batch format conversion." % env["lo"])
    return tier, lines


def main(argv):
    as_json = "--json" in argv

    env = {}
    env["os"] = os_info()
    env["python"] = python_info()
    env["com"] = com_info()
    env["lo"] = libreoffice_info()
    env["net_pypi"] = None
    if "--no-net" not in argv:
        try:
            env["net_pypi"] = net_probe()
        except Exception:
            env["net_pypi"] = None
    tier, advice = recommend(env)
    env["recommend"] = {"tier": tier, "advice": advice}

    if as_json:
        import json
        txt = json.dumps(env, indent=2, ensure_ascii=False, sort_keys=True)
        if PY2:
            txt = txt.encode("utf-8")
        try:
            sys.stdout.write(txt)
        except Exception:
            sys.stdout.write(txt.encode(_detect_out_enc(), "replace"))
        sys.stdout.write("\n")
        return 0

    o = env["os"]
    head(u"System")
    emit(u"  %s  (build %s)  %s" % (o["name"], o["version"], o["service_pack"]))
    emit(u"  ProductName : %s" % (o["product_name"] or u"-"))
    emit(u"  Architecture: %s (OS %s)" % (o["arch"] or "?",
                                          u"64-bit" if o["os_64bit"] else u"32-bit"))
    emit(u"  Console code page: %s   stdout encoding: %s" % (o["console_cp"] or "?", o["stdout_encoding"]))
    emit(u"  Long-path switch: %s" % (o["long_paths_enabled"] if o["long_paths_enabled"] is not None else u"unknown (old system)"))
    emit(u"  TEMP        : %s" % (o["temp"] or u"-"))

    p = env["python"]
    head(u"Python")
    emit(u"  Version %s (%d-bit)  %s" % (p["version"], o["python_bits"], p["exe"]))
    emit(u"  pip  : %s" % (p["pip"] or u"none"))
    emit(u"  pypi reachable over TCP: %s" % (u"yes" if env.get("net_pypi") else u"no"))
    emit(u"  Libraries:")
    for k in sorted(p["libs"]):
        emit(u"    %-14s %s" % (k, p["libs"][k] if p["libs"][k] else u"MISSING"))

    head(u"COM components (Office / WPS)")
    any_com = False
    for label in ("Word", "Excel", "PowerPoint", "WPS-Writer", "WPS-Spreadsheet", "WPS-Presentation"):
        c = env["com"].get(label)
        if not c:
            emit(u"  %-18s not registered" % label)
            continue
        any_com = True
        emit(u"  %-18s %s  ->  %s%s" % (label, c["curver"], c["server"] or u"(path unavailable)",
                                        u"" if c["installed"] else u"   [file does not exist]"))
    if not any_com:
        emit(u"  (none found)")

    head(u"LibreOffice")
    emit(u"  %s" % (env["lo"] or u"soffice.exe not found"))

    head(u"Recommendation")
    for line in advice:
        emit(line)
    emit(u"")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
