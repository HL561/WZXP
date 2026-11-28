#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Skill self-check (cross-platform + cross-Python-version).

Compatible range: Python 2.7 / 3.4+, Windows XP SP3 -> Windows 11, macOS, Linux.
Standard library only, deliberately avoiding newer APIs such as pathlib / f-string / re.fullmatch / shutil.which.

Usage:
    python check_skill.py <skill dir or SKILL.md path> [--strict] [-v]

Checks:
  1. the file name is skill.md (case-insensitive, but SKILL.md is recommended)
  2. decodable as UTF-8, no BOM, LF line endings
  3. the frontmatter starts with --- and is closed
  4. name: present, hyphen-case, <=40 characters, matches the directory name, no collision with another skill
  5. description: non-empty, long enough, no angle brackets, has trigger phrases
  6. no keys that are "written but never parsed" (the set from other clients' specs)
  7. emoji is a single character
  8. whether the commands in requires exist on this machine
  9. whether the os field values are valid
 10. whether the scripts/ references/ assets/ cited in the body really exist
 11. whether absolute paths in the body exist
 12. platform lock-in detection: only one shell syntax given / a machine-specific absolute path hardcoded
 13. legacy-Windows compatibility: whether the scripts use newer APIs that cannot run on XP

Exit codes: 0 = pass (WARNs possible); 1 = ERRORs present; 2 = usage or file error.
--strict: treat WARNs as failures too (a gate before packaging).
"""
from __future__ import print_function

import ast

import io
import os
import re
import sys
import warnings

PY2 = sys.version_info[0] == 2
IS_WIN = sys.platform == "win32"

# The code page Windows hands sys.argv over in (py2 only). XP / Win7 / Win11 are all
# commonly GBK (CP936), so decoding with the default "ascii" is what used to crash.
try:
    FSE = sys.getfilesystemencoding() or "mbcs"
except Exception:
    FSE = "mbcs"

# Keys the loaders understand (clients differ slightly, so take the union; WZXP recognises only the first 5)
CORE_KEYS = set(["name", "description", "emoji", "requires", "os"])
OTHER_CLIENT_KEYS = set([
    "display_name", "display_name_en", "display_name_zh", "description_zh",
    "description_en", "agent_created", "allowed-tools", "disable", "disabled",
    "visibility", "version", "license", "category", "tags", "keywords",
    "author", "homepage", "metadata",
])

# Common interpreter locations (a fallback when PATH lookup fails; split per platform)
if IS_WIN:
    EXTRA_BINS = {
        "python": [r"C:\Python27\python.exe", r"C:\Python34\python.exe",
                   r"C:\Python313\python.exe", r"C:\Python312\python.exe"],
        "python3": [r"C:\Python34\python.exe", r"C:\Python313\python.exe"],
        "node": [r"C:\Program Files\nodejs\node.exe"],
    }
else:
    EXTRA_BINS = {
        "python": ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"],
        "python3": ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"],
        "node": ["/usr/local/bin/node", "/opt/homebrew/bin/node"],
    }


# ---- compatibility layer ---------------------------------------------------
def u(s):
    if PY2 and isinstance(s, str):
        return s.decode("utf-8")
    return s


def safe_print(msg):
    """Print safely across Python versions and console code pages.

    Legacy Windows consoles are mostly GBK/CP437: printing unicode containing an emoji
    raises UnicodeEncodeError, while forcing UTF-8 garbles Chinese on a GBK console,
    and reconfigure only exists from 3.7 (absent on Python 2.7/3.4 under XP). So print
    in the console's own encoding and downgrade characters it cannot render.
    """
    text = msg if isinstance(msg, type(u(""))) else u(msg)
    enc = getattr(sys.stdout, "encoding", None)
    if not enc:
        # Python 2 leaves .encoding as None when stdout is a pipe, and it ignores
        # PYTHONIOENCODING for pipes too, so the old hard fallback to utf-8 turned
        # every Chinese path into mojibake in a cmd window. The ANSI code page is
        # what a legacy console actually renders.
        try:
            import locale
            enc = locale.getpreferredencoding() or "utf-8"
        except Exception:
            enc = "utf-8"
    if PY2:
        sys.stdout.write(text.encode(enc, "replace") + b"\n")
    else:
        try:
            sys.stdout.write(text + "\n")
        except UnicodeEncodeError:
            sys.stdout.write(text.encode(enc, "replace").decode(enc, "replace") + "\n")
    try:
        sys.stdout.flush()
    except Exception:
        pass


print = safe_print


def fullmatch(pattern, s):
    return re.match(pattern + r"\Z", s)


def which(cmd):
    """shutil.which is 3.3+ and absent on py2.7, so implement it here."""
    if os.path.isabs(cmd) and os.path.isfile(cmd):
        return cmd
    path = os.environ.get("PATH", "")
    exts = [""]
    if IS_WIN:
        exts = [e for e in os.environ.get("PATHEXT", ".EXE;.BAT;.CMD").split(";") if e]
    for d in path.split(os.pathsep):
        if not d:
            continue
        for ext in exts:
            p = os.path.join(d, cmd + ext)
            if os.path.isfile(p):
                return p
    return None


def read_bytes(path):
    f = open(path, "rb")
    try:
        return f.read()
    finally:
        f.close()


def read_text(path, errors="ignore"):
    f = io.open(path, "r", encoding="utf-8", errors=errors)
    try:
        return f.read()
    finally:
        f.close()


def argv_unicode():
    """Decode sys.argv.

    Python 2 sys.argv is bytes, so a path containing Chinese characters arrives as
    undecodable bytes and every later unicode join raises
    "UnicodeDecodeError: 'ascii' codec can't decode byte 0xd7". Decode once, here.
    """
    if not PY2:
        return sys.argv[1:]
    out = []
    for a in sys.argv[1:]:
        if isinstance(a, bytes) or isinstance(a, str):
            out.append(a.decode(FSE, "replace"))
        else:
            out.append(a)
    return out


def current_dir():
    """os.getcwd() is bytes on Python 2; os.getcwdu() does not exist on Python 3."""
    if PY2:
        try:
            return os.getcwdu()
        except AttributeError:
            pass
    return os.getcwd()


def as_unicode(p):
    if PY2 and isinstance(p, str):
        return p.decode(FSE, "replace")
    return p


def abspath(p):
    p = as_unicode(p)
    try:
        p = os.path.expanduser(p)
    except (UnicodeError, ValueError):
        pass
    if not os.path.isabs(p):
        p = os.path.join(current_dir(), p)
    return os.path.normpath(p)


def die(msg):
    print(u("[FATAL] %s") % msg)
    sys.exit(2)


# ---- frontmatter parsing ---------------------------------------------------
def parse_frontmatter(text):
    """Returns (dict, body, err). Supports `k: v`, YAML lists, and > / | folded blocks."""
    if not text.startswith("---"):
        return {}, text, u("the file does not start with ---, so there is no frontmatter")
    lines = text.split("\n")
    end = -1
    for i in range(1, len(lines)):
        if lines[i].strip() in ("---", "..."):
            end = i
            break
    if end < 0:
        return {}, text, u("the frontmatter has no closing ---")
    fm, cur = {}, None
    for raw in lines[1:end]:
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        m = re.match(r"^([A-Za-z_][\w.-]*)\s*:\s*(.*)$", raw)
        if m and not raw.startswith((" ", "\t")):
            key, val = m.group(1), m.group(2).strip()
            if val in (">", "|", ">-", "|-", ""):
                fm[key] = []            # a list or folded block; following indented lines are appended
                cur = key
            else:
                fm[key] = val.strip('"').strip("'")
                cur = None
            continue
        if cur is not None:
            item = raw.strip()
            if item.startswith("- "):
                item = item[2:].strip().strip('"').strip("'")
            if isinstance(fm.get(cur), list):
                fm[cur].append(item)
            else:
                fm[cur] = (fm[cur] + " " + item).strip()
    return fm, "\n".join(lines[end + 1:]), None


def q(s):
    """Quote for a message without %r: repr() of a unicode string is u'...' on py2
    and '...' on py3, so the two interpreters printed different text."""
    return "'%s'" % as_unicode(s)


def as_list(v):
    if isinstance(v, list):
        return [x.strip('"\'') for x in v if x and x.strip()]
    if isinstance(u(v), type(u(""))) and v.strip():
        return [x.strip().strip('"\'') for x in re.split(r"[,;]", v) if x.strip()]
    return []


def find_skill_md(d):
    try:
        names = sorted(os.listdir(d))
    except OSError:
        return None, None
    for n in names:
        if n.lower() == "skill.md":
            return os.path.join(d, n), n
    return None, None


# ---- code fences / negative-context detection ------------------------------
def fenced_spans(text):
    """(start, end) of every fenced code block. Per CommonMark: a block opened with N backticks
    can only be closed by a line with >= N backticks and no info string (so a four-backtick template can wrap a three-backtick one)."""
    spans = []
    open_at, open_len, open_char = None, 0, ""
    for m in re.finditer(u(r"(?m)^[ \t]{0,3}(`{3,}|~{3,})([^\n]*)$"), text):
        fence, info = m.group(1), m.group(2).strip()
        if open_at is None:
            open_at, open_len, open_char = m.start(), len(fence), fence[0]
        elif fence[0] == open_char and not info and len(fence) >= open_len:
            spans.append((open_at, m.end()))
            open_at, open_len, open_char = None, 0, ""
    if open_at is not None:
        spans.append((open_at, len(text)))
    return spans


def inline_code_spans(text):
    spans = []
    for m in re.finditer(u(r"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)"), text, re.S):
        spans.append((m.start(), m.end()))
    return spans


def literal_spans(src):
    """Character ranges of triple-quoted strings and whole-line comments, so the audit skips API mentions inside them.
    tokenize is deliberately not used: its support for unicode sources is poor on py2, so a hand-written scan is more robust and more backwards compatible."""
    spans = []
    i, n = 0, len(src)
    while i < n - 2:
        if src[i:i + 3] in ('"""', "'''"):
            q = src[i:i + 3]
            j = src.find(q, i + 3)
            if j < 0:
                spans.append((i, n))
                break
            spans.append((i, j + 3))
            i = j + 3
        else:
            i += 1
    for m in re.finditer(u(r"(?m)^[ \t]*#.*$"), src):
        spans.append((m.start(), m.end()))
    return spans


def in_fence(spans, pos):
    return any(a <= pos <= b for a, b in spans)


# NOTE: the English terms below are deliberately narrow. Bare words such as
# "error", "fail" or "invalid" collide with ordinary code (errors="replace",
# invalid_path), and a false hit makes neg_context() mask a genuine API finding.
# Only multi-word phrases, or words that never occur in identifiers, are listed.
# Bilingual on purpose: skill bodies may be written in Chinese OR English, and this
# pattern decides whether a hardcoded-looking path is a *counter-example* ("do not do
# this") or a real defect. Dropping either language makes the other's docs misfire.
NEG_CTX = re.compile(u(
    r"不要|不得|不能|不支持|别写|别用|避免|禁止|错误|失效|不合法|反面|例如|"
    r"建议写成|应该|换成|改成|不认|无效|坑|报错|没有这个命令|依次试|候选|最高只能|"
    r"do not|does not|don't|never|avoid|forbidden|must not|should not|"
    r"instead of|use rather|rather than|pitfall|counter-?example|e\.g\.|for example|"
    r"is invalid|is broken|will fail|it fails|not supported|unsupported|"
    r"prefer|recommend|try in order|tops out at|no such command"),
    re.IGNORECASE)   # English keywords need case-insensitivity; Chinese is unaffected


def neg_context(text, pos):
    ls = text.rfind("\n", 0, pos) + 1
    le = text.find("\n", pos)
    line = text[ls:le if le > 0 else len(text)]
    return NEG_CTX.search(line) is not None, line.strip()


# ---- legacy-Windows compatibility audit ------------------------------------
# (regex, version introduced, explanation) - a hit means the script may not run on XP / old Python
OLDWIN_RISK = [
    (r"\.write_text\([^)]*newline", "3.10", "Path.write_text(newline=) needs 3.10+; use io.open(..., newline='\\n')"),
    (r"subprocess\.run\(", "3.5", "subprocess.run needs 3.5+; use subprocess.Popen / check_output"),
    (r"capture_output", "3.7", "subprocess.run(capture_output=) needs 3.7+; use stdout=PIPE, stderr=PIPE"),
    (r"\.reconfigure\(", "3.7", "sys.stdout.reconfigure needs 3.7+; always wrap it in try/except and degrade"),
    (r"\bf[\"']", "3.6", "f-strings need 3.6+; use % or .format() instead"),
    (r":=", "3.8", "the walrus operator := needs 3.8+"),
    (r"re\.fullmatch", "3.4", "re.fullmatch needs 3.4+; on py2.7 use re.match(pat + r'\\Z', s)"),
    (r"shutil\.which", "3.3", "shutil.which needs 3.3+; implement it yourself on py2.7"),
    (r"Path\.home\(\)", "3.5", "Path.home() needs 3.5+; use os.path.expanduser('~')"),
    (r"from pathlib|import pathlib", "3.4", "pathlib is a third-party package on py2.7; use os.path on legacy Windows"),
    (r"mkdir\([^)]*exist_ok", "3.5", "Path.mkdir(exist_ok=)/os.makedirs(exist_ok=) is too new; test first, then create"),
    (r"\.expanduser\(\)", "3.5", "Path.expanduser() needs 3.5+; use os.path.expanduser"),
]


# A wider negative-context pattern used ONLY by the python3 check. NEG_CTX itself
# must stay strict: it also gates the hardcoded-path check, where adding a bare
# "not" would mask real defects (ordinary code says `if not os.path.isdir(...)`).
PY3_NEG_CTX = re.compile(u(
    r"\bnot\b|\bno\b|never|avoid|instead|rather|do not|does not|don't|doesn't|"
    r"isn't|stub|alias|wrong|incorrect|missing|unavailable|absent|cannot|can't|"
    r"should not|shouldn't|must not|don't use|not use"), re.IGNORECASE)


def py3_neg_context(text, pos):
    """Line-level negative-context test for the `python3` recommendation check."""
    ls = text.rfind("\n", 0, pos) + 1
    le = text.find("\n", pos)
    line = text[ls:le if le > 0 else len(text)]
    return PY3_NEG_CTX.search(line) is not None, line.strip()


def audit_scripts(skill_dir, warns, notes):
    """Scan the skill's own .py files for APIs that cannot run on legacy Windows.

    Windows XP SP3 tops out at Python 3.4.4 and in the field usually carries
    Python 2.7, so anything newer makes the script unrunnable there.

    The scan walks the AST instead of matching regexes over the source text.
    A regex scan cannot tell a real call from a checker's own rule table or from
    an error message, so it false-positives on strings such as
    `'subprocess.run': '3.5'` or `'walrus := needs 3.8'`. AST nodes only exist
    for real code, which removes that whole class of false positive.

    Calls that are properly degraded behind a version guard (try/except, or a
    hasattr()/sys.version_info test just above) are not reported.
    """
    ATTR_RULES = {
        "subprocess.run": ("3.5", "use subprocess.Popen(...).communicate()"),
        "shutil.which": ("3.3", "walk PATH + PATHEXT yourself on 2.7 / XP"),
        "re.fullmatch": ("3.4", "use re.match(pat + r'\\Z', s)"),
        "sys.stdout.reconfigure": ("3.7", "wrap in try/except or hasattr() and degrade"),
        "sys.stderr.reconfigure": ("3.7", "wrap in try/except or hasattr() and degrade"),
        "Path.home": ("3.5", "use os.path.expanduser('~')"),
        "math.prod": ("3.8", "use functools.reduce(operator.mul, ...)"),
    }
    PATHLIB_METHODS = ("expanduser", "write_text", "read_text", "rglob",
                       "iterdir", "with_suffix", "as_posix")
    KW_RULES = {
        "capture_output": ("3.7", "use stdout=PIPE, stderr=PIPE"),
        "start_new_session": ("3.2 and POSIX-only", "use creationflags on Windows"),
        "exist_ok": ("3.2/3.5", "test os.path.isdir first, then create"),
    }
    EXC_RULES = {
        "ProcessLookupError": "3.3", "PermissionError": "3.3",
        "FileNotFoundError": "3.3", "NotADirectoryError": "3.3",
        "IsADirectoryError": "3.3", "ConnectionError": "3.3",
    }

    def unparse(node):
        """Dotted name of a Name / Attribute chain, built by hand.

        ast.unparse only exists on Python 3.9+. The previous version wrapped it in
        try/except and returned "", so on Python 2.7 / 3.4 - exactly the XP and Win7
        interpreters this audit exists for - every rule comparison silently turned
        false while the check still printed "no API newer than Python 3.4 found
        (XP-compatible)". Reconstructing the name from the tree works on 2.7+.
        """
        parts = []
        while isinstance(node, ast.Attribute):
            parts.append(node.attr)
            node = node.value
        if isinstance(node, ast.Name):
            parts.append(node.id)
            return ".".join(reversed(parts))
        return ""

    hits_total = 0
    for root, dirs, files in os.walk(skill_dir):
        dirs[:] = [d for d in dirs if d not in ("__pycache__", ".git", "node_modules")]
        for fn in files:
            if not fn.endswith(".py"):
                continue
            # _legacy_* / .bak are backups: the loader never reads them and packaging
            # skips them, so auditing them only invents false findings
            if fn.startswith("_legacy") or fn.startswith(".") or fn.endswith(".bak.py"):
                continue
            fp = os.path.join(root, fn)
            try:
                text = read_text(fp)
            except (IOError, OSError):
                continue
            rel = os.path.relpath(fp, skill_dir)
            try:
                # Python 2 raises "encoding declaration in Unicode string" when a
                # unicode string carrying `# -*- coding: utf-8 -*-` is parsed, which
                # made every correctly-declared script look broken.
                tree = ast.parse(text.encode("utf-8") if PY2 else text)
            except (SyntaxError, ValueError) as exc:
                warns.append("%s does not parse on this interpreter: %s" % (rel, exc))
                hits_total += 1
                continue

            lines = text.split("\n")
            guarded_lines = _guarded_nodes(tree)
            found = []
            for n in ast.walk(tree):
                if isinstance(n, getattr(ast, "JoinedStr", ())):
                    found.append((n.lineno, "3.6", "f-string; use % or .format()"))
                elif isinstance(n, getattr(ast, "NamedExpr", ())):
                    found.append((n.lineno, "3.8", "the walrus operator :="))
                elif isinstance(n, ast.Attribute):
                    base0 = unparse(n.value)
                    full = (base0 + "." + n.attr) if base0 else n.attr
                    rule = ATTR_RULES.get(full)
                    if rule:
                        if n.lineno not in guarded_lines:
                            found.append((n.lineno, rule[0], full + "() - " + rule[1]))
                    elif n.attr in PATHLIB_METHODS:
                        base = unparse(n.value)
                        if not base and isinstance(n.value, ast.Call):
                            base = unparse(n.value.func)      # Path.cwd().write_text(...)
                        if base and not base.startswith("os.path"):
                            found.append((n.lineno, "3.5",
                                          "pathlib.%s() - pathlib is third-party on "
                                          "Python 2.7; use the os.path helpers" % n.attr))
                elif isinstance(n, ast.Call):
                    for kw in n.keywords:
                        # ast.keyword has no .lineno before Python 3.9, so reporting
                        # through the owning call is the only version-proof way
                        if kw.arg in KW_RULES:
                            kwrule = KW_RULES[kw.arg]
                            found.append((n.lineno, kwrule[0],
                                          "%s= - %s" % (kw.arg, kwrule[1])))
                    if unparse(n.func) == "open":
                        # builtin open() grew encoding= / newline= in Python 3; on
                        # 2.7 both raise TypeError. The correct dual-compat idiom is
                        #   if PY2: codecs.open(...) else: open(..., encoding=...)
                        # so honour the same version guard the other rules use.
                        if n.lineno in guarded_lines:
                            continue
                        for kw in n.keywords:
                            if kw.arg in ("encoding", "newline"):
                                found.append((n.lineno, "3.0 on open()",
                                              "open(%s=) - use io.open on Python 2.7" % kw.arg))
                elif isinstance(n, ast.ExceptHandler) and n.type is not None:
                    nm = unparse(n.type)
                    if nm in EXC_RULES:
                        found.append((n.lineno, EXC_RULES[nm],
                                      "except %s - catch OSError and test .errno" % nm))
                elif isinstance(n, (ast.Import, ast.ImportFrom)):
                    mod = getattr(n, "module", None) or ",".join(a.name for a in n.names)
                    if mod == "pathlib":
                        found.append((n.lineno, "3.4 / third-party on py2",
                                      "import pathlib - use os.path instead"))
                    elif mod == "importlib.util":
                        if n.lineno not in guarded_lines:
                            found.append((n.lineno, "3.4",
                                          "import importlib.util - guard it in try/except "
                                          "for Python 2.7"))

            # open(encoding=/newline=) and `with socket...` are valid syntax that
            # only fails at runtime on 2.7, so confirm them over code-only lines.
            # `with socket.X(...)` relies on socket gaining __enter__/__exit__ in
            # Python 3.2, and no single AST node expresses it, so scan code lines.
            # Comments are stripped and string-literal *characters* are masked
            # (not whole lines - masking a line would hide real code such as
            # `open("f.txt", encoding=...)`).
            # open(encoding=/newline=) is handled by the ast.Call check above,
            # which matches a bare `open(...)` exactly (unparse(n.func)=="open")
            # and so excludes io.open / codecs.open. Only `with socket...` needs
            # a text scan: it is a With statement over a socket call, and socket
            # gained __enter__/__exit__ in 3.2, so the combo has no single node.
            for lineno, line in _code_only_lines(tree, text):
                if re.search(r"\bwith\s+socket\.", line):
                    found.append((lineno, "3.2",
                                  "`with socket...` - socket has no __enter__ on 2.7"))

            seen = set()
            for lineno, ver, why in sorted(found):
                key = (ver, why)
                if key in seen:
                    continue
                seen.add(key)
                warns.append("%s L%d uses an API requiring Python %s+ (%s) - XP has "
                             "3.4.4 at most and often only 2.7, so it will not run"
                             % (rel, lineno, ver, why))
                hits_total += 1
    if hits_total == 0:
        notes.append("no API newer than Python 3.4 found in the bundled .py scripts "
                     "(XP-compatible)")


def _guarded_nodes(tree):
    """Line numbers protected by a version guard, computed structurally.

    A line is guarded when it sits inside either:
      * a `try:` block that has at least one except handler, or
      * an `if`/`elif` whose test references a version signal - PY2 / PY3 /
        sys.version_info / sys.version / six.PY2, or a hasattr(...reconfigure...)
        style capability probe.

    Structural detection is used instead of scanning the preceding lines for
    keywords: a module-level `PY2 = sys.version_info[0] == 2` several lines above
    an unguarded call would otherwise be mistaken for a guard around that call.
    """
    guarded = set()
    VER_SIGNAL = re.compile(
        r"\bPY2\b|\bPY3\b|version_info|sys\.version|six\.PY|hasattr")

    def mark(node):
        for sub in ast.walk(node):
            ln = getattr(sub, "lineno", None)
            if ln is not None:
                guarded.add(ln)

    # Python 2 has TryExcept/TryFinally and no ast.Try; Python 3.3+ has ast.Try only
    try_nodes = tuple([t for t in (getattr(ast, "Try", None),
                                   getattr(ast, "TryExcept", None),
                                   getattr(ast, "TryFinally", None)) if t is not None])
    for n in ast.walk(tree):
        if try_nodes and isinstance(n, try_nodes):
            if getattr(n, "handlers", None):
                mark(n)
        elif isinstance(n, ast.If):
            try:
                # ast.dump exists on every version, ast.unparse does not (3.9+)
                test_src = ast.dump(n.test)
            except Exception:
                test_src = ""
            if VER_SIGNAL.search(test_src):
                # both branches of a version test are guarded: the py2 branch
                # uses codecs.open, the py3 branch uses open(encoding=)
                mark(n)
    return guarded


def _legacy_str_alias():
    """ast.Str on Python < 3.8, else None.

    The lookup is wrapped in a warnings filter because on 3.12+ merely accessing
    `ast.Str` - even through getattr with a default - emits a DeprecationWarning
    (the deprecation is implemented via ast's module-level __getattr__).
    """
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", DeprecationWarning)
        return getattr(ast, "Str", None)


def _code_only_lines(tree, text):
    """Yield (lineno, code-only-line) with comments stripped and the characters
    of every string literal replaced by spaces.

    Masking characters rather than dropping whole lines matters: a line like
    `with open("f", encoding="utf-8") as fh:` contains a string literal *and*
    real code, and dropping the line would hide the code.
    """
    ranges = []
    # ast.Str exists only on Python < 3.8 and is deprecated from 3.12 (removed in
    # 3.14), while ast.Constant exists only from 3.8. Even *touching* ast.Str via
    # getattr emits the DeprecationWarning on 3.12+ (it is implemented through
    # ast's module-level __getattr__), so the lookup itself must be suppressed.
    _StrAlias = _legacy_str_alias()
    _ConstantAlias = getattr(ast, "Constant", None)
    for n in ast.walk(tree):
        node = None
        if _ConstantAlias is not None and isinstance(n, _ConstantAlias):
            if isinstance(getattr(n, "value", None), str):
                node = n
        elif _StrAlias is not None:
            with warnings.catch_warnings():
                warnings.simplefilter("ignore", DeprecationWarning)
                if isinstance(n, _StrAlias):
                    node = n
        if node is not None:
            end_ln = getattr(node, "end_lineno", node.lineno)
            end_col = getattr(node, "end_col_offset", None)
            for ln in range(node.lineno, end_ln + 1):
                if ln == node.lineno and ln == end_ln:
                    col = getattr(node, "col_offset", 0)
                    ranges.append((ln, col, end_col))
                elif ln == node.lineno:
                    ranges.append((ln, getattr(node, "col_offset", 0), None))
                elif ln == end_ln:
                    ranges.append((ln, 0, end_col))
                else:
                    ranges.append((ln, 0, None))
    out = []
    for i, line in enumerate(text.split("\n"), 1):
        code = line.split("#")[0]
        chars = list(code)
        for ln, start, end in ranges:
            if ln != i:
                continue
            stop = len(chars) if end is None else min(end, len(chars))
            for k in range(max(0, start), stop):
                chars[k] = " "
        masked = "".join(chars)
        if masked.strip():
            out.append((i, masked))
    return out


def check_platform_lockin(body, warns, notes, osv=None):
    """Detect writing that locks a skill to one machine, and check that the
    platform scope declared in frontmatter matches what the body actually says.

    A skill declaring `os: windows` is *meant* to be Windows-only, so giving only
    ```bat variants is correct and POSIX leftovers are the defect. For a skill
    with no `os` key the opposite holds: it claims to run anywhere, so it must
    show both command families.
    """
    osv = [str(o).strip().lower() for o in (osv or [])]
    windows_only = (osv == ["windows"])
    spans = fenced_spans(body)          # computed from body itself so the offsets align with body
    has_bat = bool(re.search(r"```(?:bat|batch|cmd|dos)", body))
    has_posix = bool(re.search(r"```(?:sh|bash|shell|zsh)", body))
    has_cmd_ish = bool(re.search(r"\b(?:dir /b|findstr|tasklist|taskkill|reg query|copy |del |mkdir )", body))
    has_posix_ish = bool(re.search(r"\b(?:ls -|grep -|rm -rf|chmod \+x|/usr/|~/\.)", body))

    if windows_only:
        # POSIX content in a Windows-only skill is dead weight at best and a
        # wrong instruction at worst (there is no /usr, no chmod, no bash).
        if has_posix or has_posix_ish:
            warns.append(u("os: windows is declared but the body still carries POSIX content "
                           "(```sh blocks or commands like ls/grep/chmod/rm -rf, /usr/, ~/.) "
                           "- remove it, or drop the os key if the skill really is cross-platform"))
    elif osv and not windows_only:
        pass                            # linux/darwin-only: out of scope for this checker
    elif (has_cmd_ish or has_posix_ish) and not (has_bat and has_posix):
        warns.append(u("the body contains platform-specific commands but does not give both the Windows(```bat) and POSIX(```sh) variants "
                       "- a cross-platform skill should give both, or use a neutral python script"))

    win_paths = [p for p in re.findall(u(r"[A-Za-z]:\\[^\s`\"')<>\|,，。；]+"), body)
                 if not re.search(r"[<>]|\bmy-|xxx|example", p)]
    unix_paths = [p for p in re.findall(u(r"(?:/(?:usr|opt|home|var|Applications)/|~/\.)[^\s`\"')<>\|,，。；]*"), body)
                  if not re.search(r"[<>]|\bmy-|xxx|example", p)]

    inline = inline_code_spans(body)

    def keep(p):
        """False when the path is an example rather than something hardcoded:
        inside a ``` fence, inside `inline code`, or in a negative context."""
        pos = body.find(p)
        return not (pos >= 0 and (in_fence(spans, pos)
                                  or in_fence(inline, pos)
                                  or neg_context(body, pos)[0]))

    win_real = sorted(set([p for p in win_paths if keep(p)]))
    unix_real = sorted(set([p for p in unix_paths if keep(p)]))
    if win_real:
        warns.append(u("the body hardcodes Windows absolute paths (they break on another machine; use \"the probed interpreter path\" or a relative path instead): %s")
                     % ", ".join(win_real[:4]))
    if unix_real:
        warns.append(u("the body hardcodes POSIX absolute paths: %s") % ", ".join(unix_real[:4]))
    if not win_real and not unix_real:
        notes.append(u("no hardcoded absolute paths found (examples and counter-examples were skipped)"))

    if windows_only:
        notes.append(u("os: windows - Windows-only skill, so only ```bat variants are expected"))
        # Only complain where python3 is actually recommended. Text such as
        # "use `python`, not `python3`" is a counter-example and must not warn.
        # Code fences are deliberately NOT skipped here: a command block is what
        # the user will literally run, so `python3 x.py` inside ```bat is exactly
        # the defect this check exists for.
        bad_py3 = [m for m in re.finditer(u(r"\bpython3\b"), body)
                   if not py3_neg_context(body, m.start())[0]]
        if bad_py3:
            warns.append(u("os: windows is declared but the body still recommends `python3`: on Windows the "
                           "interpreter is `python` (or `py -3`); `python3` is only a Microsoft Store stub"))
    else:
        if has_cmd_ish and not has_posix_ish:
            notes.append(u("the body only uses the Windows command family; if this really is a Windows-only skill, declare os: windows"))
        if has_posix_ish and not has_cmd_ish:
            notes.append(u("the body only uses the POSIX command family; if this really is a Unix-only skill, declare it with the os key"))
        if re.search(r"\bpython3\b", body) and not re.search(r"\bpython\b(?!3)", body):
            notes.append(u("the body only uses python3: on Windows (especially XP/older) the command is usually python; mention both"))


def main():
    argv = argv_unicode()
    pos = [a for a in argv if not a.startswith("-")]
    strict = "--strict" in argv
    verbose = "-v" in argv or "--verbose" in argv
    if not pos:
        print(u(__doc__))
        sys.exit(2)

    target = abspath(pos[0])
    note = None
    if os.path.isdir(target):
        skill_dir = target
        path, realname = find_skill_md(skill_dir)
        if path is None:
            die(u("no skill.md in the directory: %s") % skill_dir)
        if realname != "SKILL.md":
            note = (u("the file name is %s; loaders are case-insensitive so it works, but SKILL.md is recommended"
                      " (a ZIP unpacked onto a case-sensitive system is safer)") % realname)
    else:
        path, realname = target, os.path.basename(target)
        skill_dir = os.path.dirname(target)
        if os.path.basename(target).lower() != "skill.md":
            die(u("the file name must be skill.md (currently: %s)") % os.path.basename(target))
    if not os.path.isfile(path):
        die(u("no such file: %s") % path)

    errors, warns, notes = [], [], []
    if note:
        notes.append(note)

    raw = read_bytes(path)
    if raw.startswith(b"\xef\xbb\xbf"):
        errors.append(u("the file carries a UTF-8 BOM; remove it (a BOM makes some parsers fail to recognise the leading ---)"))
    if b"\r\n" in raw:
        warns.append(u("line endings are CRLF; LF is recommended (more consistent for cross-platform distribution; .bat scripts are the exception and must stay CRLF)"))
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as e:
        die(u("not valid UTF-8 (on Windows this commonly happens when Chinese is written via shell redirection and stored as GBK): %s") % e)

    fm, body, err = parse_frontmatter(text)
    if err:
        errors.append(err)
    dirname = os.path.basename(skill_dir)

    # --- name ---
    name = (fm.get("name") or "").strip().strip("\"'")
    if not name:
        errors.append(u("the frontmatter has no name - the loader ignores the whole skill (WZXP's own words: \"it will not appear in the list even after installing\")"))
    else:
        if not fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", name):
            errors.append(u("name=%s is not hyphen-case (only lowercase letters, digits and single hyphens are allowed)") % q(name))
        if len(name) > 40:
            warns.append(u("name=%s has %d characters, exceeding 40") % (q(name), len(name)))
        if name != dirname:
            warns.append(u("name=%s does not match the directory name %s - they should match, otherwise the use_skill name and the directory disagree")
                         % (q(name), q(dirname)))
        for other in sorted(os.listdir(os.path.dirname(skill_dir))):
            od = os.path.join(os.path.dirname(skill_dir), other)
            if not os.path.isdir(od) or od == skill_dir:
                continue
            f, _ = find_skill_md(od)
            if not f:
                continue
            m = re.search(r"^name:\s*(.+)$", read_text(f)[:800], re.M)
            if m and m.group(1).strip().strip("\"'") == name:
                errors.append(u("directory %s also declares name: %s - a duplicate makes the loader's choice undefined; disambiguate")
                              % (q(other), q(name)))

    # --- description ---
    desc = " ".join(as_list(fm.get("description"))).strip()
    if not desc:
        errors.append(u("the frontmatter has no description - the list shows \"(no description)\" and the model will basically never trigger it"))
    else:
        if len(desc) < 40:
            warns.append(u("description is only %d characters, too short: it must state \"what it does + when to use it + trigger keywords\"") % len(desc))
        if len(desc) > 1024:
            warns.append(u("description is %d characters, too long: it enters the system prompt every turn, so keep it under 300") % len(desc))
        if "<" in desc or ">" in desc:
            errors.append(u("description contains angle brackets < > (some loaders/marketplace validators reject them)"))
        if not re.search(u(r"[一-鿿]"), desc):
            notes.append(u("description has no Chinese trigger phrases; for Chinese-speaking users include keywords in both languages"))
        if not re.search(r"[A-Za-z]{3}", desc):
            notes.append(u("description has no English keywords; cross-language search will match less often"))

    # --- emoji ---
    emoji = fm.get("emoji")
    emoji = (emoji[0] if isinstance(emoji, list) and emoji else emoji) or ""
    emoji = u(emoji).strip()          # u() converts str to unicode on py2 and is a no-op on py3
    if emoji and len(emoji) > 4:
        warns.append(u("emoji=%s is too long; it should hold a single emoji") % q(emoji))
    if not emoji:
        notes.append(u("no emoji (optional; used for UI display)"))

    # --- unknown keys ---
    for k in sorted(fm):
        if k in CORE_KEYS:
            continue
        if k in OTHER_CLIENT_KEYS:
            warns.append(u("the key %s comes from another client's spec; WZXP does not parse it and silently ignores it - consider removing it") % q(k))
        else:
            warns.append(u("unknown key %s (WZXP recognises only name/description/emoji/requires/os)") % q(k))

    # --- os ---
    osv = as_list(fm.get("os"))
    if osv:
        allowed = set(["windows", "win32", "win", "linux", "darwin", "macos", "osx", "posix", "unix"])
        bad = [o for o in osv if o.lower() not in allowed]
        if bad:
            warns.append(u("os=%s contains an unrecognised value %s") % (q(",".join(osv)), q(",".join(bad))))
        else:
            if [str(x).strip().lower() for x in osv] == ["windows"]:
                notes.append(u("os=['windows'] (Windows-only skill: XP through Windows 11)"))
            else:
                notes.append(u("os=%s (a cross-platform skill should list all three, or omit the key entirely to mean no filtering)") % q(",".join(osv)))

    # --- requires ---
    reqs = as_list(fm.get("requires"))
    for r in reqs:
        found = which(r)
        if not found:
            for cand in EXTRA_BINS.get(r.lower(), []):
                if os.path.isfile(cand):
                    found = cand
                    break
        if found:
            notes.append(u("dependency %s -> %s") % (r, found))
        else:
            errors.append(u("%s in requires cannot be found on this machine - when a declared hard dependency is missing, "
                            "the assistant tells the user outright instead of retrying; confirm it really is a hard dependency, otherwise move it into the body as optional") % q(r))
    if not reqs and verbose:
        notes.append(u("no requires declared (a pure-methodology skill may legitimately declare none)"))

    # --- attachment references ---
    spans = fenced_spans(text)
    body_norm = body.replace("\\", "/")
    # Only treat a scripts|references|assets path as THIS skill's attachment when
    # it is not nested under another skill's directory. A reference like
    # `skill-creator/scripts/check_skill.py` points at a *different* skill and must
    # not be resolved against this skill_dir. Distinguish by the path segment that
    # immediately precedes `scripts/`: a placeholder such as <SKILL_DIR> (contains
    # <>), the skill's own name, or nothing means "local"; a foreign word segment
    # means "another skill".
    own_name = (name or os.path.basename(skill_dir.rstrip("/\\"))).lower()
    refs = set()
    for m in re.finditer(u(r"(scripts|references|assets)/[\w.\-一-鿿/]+"), body_norm):
        pre = body_norm[max(0, m.start() - 48):m.start()]
        # last path segment before the match, if the match is nested
        seg = re.search(r"([\w.\-<>]+)/$", pre)
        if seg:
            owner = seg.group(1).strip("/").lower()
            is_placeholder = "<" in owner or ">" in owner
            if not is_placeholder and owner != own_name and owner not in (".", ".."):
                continue            # nested under a foreign skill dir -> not ours
        refs.add(m.group(0))
    GENERIC = re.compile(r"xxx|<|>|\bmy-|example|placeholder|sample|foo|bar|"
                         r"/x\.|^x\.|\bapi\.md$|\bnotes\.md$", re.I)
    for r in sorted(refs):
        if GENERIC.search(r):
            continue
        pos2 = text.find(r.replace("/", os.sep))
        if pos2 < 0:
            pos2 = text.find(r)
        p = os.path.join(skill_dir, *r.split("/"))
        if os.path.exists(p):
            if verbose:
                notes.append(u("attachment exists: %s") % r)
            continue
        if pos2 >= 0 and (in_fence(spans, pos2) or neg_context(text, pos2)[0]):
            notes.append(u("(example reference, skipped) %s") % r)
        else:
            warns.append(u("the body references %s but the file does not exist: %s") % (r, p))

    # --- absolute paths in the body ---
    inline = inline_code_spans(text)
    for pat in (u(r"[A-Za-z]:\\[^\s`\"')<>\|,，。；]+?\.(?:exe|py|bat|ps1|js|md|json)"),
                u(r"(?:/(?:usr|opt|home|var)/|~/)[^\s`\"')<>\|,，。；]+?\.(?:py|sh|js|md|json)")):
        for p in set(re.findall(pat, body)):
            pp = p.rstrip(".")
            if re.search(r"[<>]|\bmy-|xxx|example", pp):
                continue
            ep = os.path.expanduser(pp)
            pos3 = text.find(pp)
            soft = pos3 >= 0 and (in_fence(spans, pos3) or in_fence(inline, pos3)
                                  or neg_context(text, pos3)[0])
            if not os.path.exists(ep):
                msg = u("a path in the body does not exist on this machine: %s (it breaks on another machine; consider a probe-based approach)") % pp
                (notes if soft else warns).append((u("(example/counter-example, skipped) ") if soft else u("")) + msg)
            elif verbose:
                notes.append(u("path exists: %s") % pp)

    # --- platform lock-in detection ---
    check_platform_lockin(body, warns, notes, osv)

    # --- legacy-Windows audit of the bundled scripts ---
    audit_scripts(skill_dir, warns, notes)

    # --- unfilled template placeholders (outside code fences / inline code) ---
    outside, cursor = [], 0
    for a, b in spans:
        outside.append(text[cursor:a])
        cursor = b
    outside.append(text[cursor:])
    plain = "".join(outside)
    todos = []
    for m in re.finditer(u(r"\[TODO[^\]]*\]|\bTODO\b|\bFIXME\b|<skill-name>|<TODO>"), plain):
        if not in_fence(inline_code_spans(plain), m.start()):
            todos.append(m.group(0))
    if todos:
        fm_end = text.find("\n---", 3)
        in_fm = any(t in text[:fm_end] for t in set(todos)) if fm_end > 0 else False
        errors.append(u("%d unfilled template placeholders remain (%s: %s) - a generated skeleton must be completed before delivery")
                      % (len(todos), u("frontmatter") if in_fm else u("body"),
                         ", ".join(sorted(set(todos))[:3])))

    # --- length ---
    n = len(text)
    if n > 20000:
        warns.append(u("skill.md is %d characters. The whole body enters the context on every trigger, so "
                       "move the detail into references/ following progressive disclosure") % n)
    else:
        notes.append(u("body length %d characters (recommended < 20000)") % n)

    print(u("=" * 62))
    print(u("Skill self-check: %s") % path)
    print(u("Platform: %s / %s / Python %s") % (sys.platform, os.name, sys.version.split()[0]))
    print(u("=" * 62))
    for tag, items in ((u("ERROR"), errors), (u("WARN"), warns), (u("NOTE"), notes)):
        for it in items:
            print(u("[%s] %s") % (tag, it))
    print(u("-" * 62))
    print(u("name=%s | emoji=%s | requires=%s | os=%s")
          % (name or "-", emoji or "-", ",".join(reqs) or "-", ",".join(osv) or "-"))
    print(u("frontmatter keys=%s") % (",".join(sorted(fm.keys())) or "-"))
    if errors:
        print(u("Result: FAILED (%d ERROR / %d WARN)") % (len(errors), len(warns)))
        sys.exit(1)
    if strict and warns:
        print(u("Result: %d WARN counts as a failure under --strict") % len(warns))
        sys.exit(1)
    print(u("Result: PASSED (%d WARN)") % len(warns))
    sys.exit(0)


if __name__ == "__main__":
    main()
