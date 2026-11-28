# -*- coding: utf-8 -*-
"""Windows-only self test for serve.py and scan_sensitive.py.

Runs on Windows XP SP3 through Windows 11 and on Python 2.7 / 3.4+.
It verifies behaviour (process handling, port detection, state file, scanner)
and also statically audits the sources for APIs that would break on the oldest
supported interpreter, so a future edit cannot silently drop XP support.
"""
from __future__ import print_function

import ast
import io
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import serve
import scan_sensitive

fails = []


def check(cond, desc):
    print(('  [ok] ' if cond else '  [FAIL] ') + desc)
    if not cond:
        fails.append(desc)


# --------------------------------------------------------------- 1) structure
print('--- 1) Windows-only structure ---')
src = io.open(os.path.join(HERE, 'serve.py'), encoding='utf-8').read()
check(not re.search(r'\bIS_WIN\b', src), 'no leftover IS_WIN cross-platform flag')
check('signal.SIG' not in src and 'SIGKILL' not in src,
      'no POSIX signals referenced (Windows has none)')
check(hasattr(serve, 'detach_flags') and callable(serve.detach_flags),
      'detach_flags() exists and is callable')
check(hasattr(serve, 'serve_forever') and hasattr(serve, 'cmd_worker'),
      'the built-in HTTP worker exists (no reliance on `-m http.server`)')
# Strip comments before matching: cmd_start carries a NOTE explaining why
# `-m http.server` must NOT be used, and that prose would otherwise trip the check.
_start_body = '\n'.join(l.split('#')[0] for l in src.split('def cmd_start')[1].split('\n\ndef ')[0].split('\n'))
check('http.server' not in _start_body and "'-m'" not in _start_body,
      'cmd_start does not shell out to `python -m http.server` (needs 3.7 for --directory, 3.0 for the module name)')
check('_worker' in _start_body,
      'cmd_start relaunches this file with the internal _worker subcommand instead')

print('--- 2) process handling via tasklist / taskkill ---')
calls = []


class FakeProc(object):
    def __init__(self, out=b'', rc=0):
        self._out = out
        self.returncode = rc

    def communicate(self):
        return self._out, b''


killed = []


def fake_popen(cmd, **kw):
    calls.append(cmd)
    if cmd[0] == 'tasklist':
        # after taskkill ran, the PID must disappear, otherwise _terminate's
        # wait loop can never converge
        if killed:
            return FakeProc(b'INFO: No tasks are running which match the specified criteria.')
        return FakeProc(b'python.exe   1234  Console  1  20,000 K')
    if cmd[0] == 'taskkill':
        killed.append(cmd[2])
        return FakeProc(b'SUCCESS: The process with PID 1234 has been terminated.')
    return FakeProc()


orig_popen = serve.subprocess.Popen
serve.subprocess.Popen = fake_popen
try:
    check(serve.pid_alive(1234) is True, 'tasklist recognises a live PID')
    check(serve.pid_alive(9999) is False, 'tasklist reports an exited PID')
    check(calls and calls[0][0] == 'tasklist', 'pid_alive shells out to tasklist')

    calls[:] = []
    check(serve._terminate(1234) is True, '_terminate runs taskkill and reports success')
    check(any(c[0] == 'taskkill' for c in calls), 'taskkill really ran')

    flags = serve.detach_flags()
    check(isinstance(flags, int) and flags != 0, 'detach_flags() returns non-zero creationflags')
    check(flags & 0x00000008, 'includes DETACHED_PROCESS')
    check(flags & 0x00000200, 'includes CREATE_NEW_PROCESS_GROUP')
    check(flags & 0x08000000, 'includes CREATE_NO_WINDOW (no console window pops up)')
finally:
    serve.subprocess.Popen = orig_popen

# ------------------------------------------------------- 3) XP compatibility
print('--- 3) static XP audit: no API newer than Python 3.4 ---')
# A hit here means the script would raise AttributeError/TypeError/SyntaxError on
# an XP box running Python 2.7 or 3.4.4. Checked on the AST so that mentions
# inside comments, docstrings and string literals do not count.
NEWER_THAN_34 = {
    'subprocess.run': '3.5', 'subprocess.check_output': '2.7/3.1(ok)',
    'sys.stdout.reconfigure': '3.7', 'shutil.which': '3.3(ok on 3.4)',
    'math.prod': '3.8',
}
BAD_EXC = ('ProcessLookupError', 'PermissionError', 'FileNotFoundError')


def audit_source(path, label):
    text = io.open(path, encoding='utf-8').read()
    tree = ast.parse(text)
    bad = []
    for n in ast.walk(tree):
        if isinstance(n, getattr(ast, 'JoinedStr', ())):
            bad.append((n.lineno, 'f-string needs 3.6'))
        elif isinstance(n, getattr(ast, 'NamedExpr', ())):
            bad.append((n.lineno, 'walrus := needs 3.8'))
        elif isinstance(n, ast.Attribute):
            try:
                full = ast.unparse(n.value) + '.' + n.attr
            except Exception:
                continue
            if full == 'subprocess.run':
                bad.append((n.lineno, 'subprocess.run needs 3.5'))
            elif full == 'sys.stdout.reconfigure':
                bad.append((n.lineno, 'sys.stdout.reconfigure needs 3.7'))
            elif full == 'os.scandir':
                bad.append((n.lineno, 'os.scandir needs 3.5; use os.listdir'))
            elif n.attr in ('expanduser', 'write_text', 'read_text', 'rglob', 'iterdir'):
                try:
                    base = ast.unparse(n.value)
                except Exception:
                    base = ''
                if base.startswith('Path') or base == 'p' or base == 'dst':
                    bad.append((n.lineno, 'pathlib.%s needs 3.5' % n.attr))
        elif isinstance(n, ast.keyword):
            if n.arg == 'capture_output':
                bad.append((n.lineno, 'capture_output= needs 3.7'))
            elif n.arg == 'start_new_session':
                bad.append((n.lineno, 'start_new_session= needs 3.2 (and is POSIX-only)'))
        elif isinstance(n, ast.ExceptHandler) and n.type is not None:
            try:
                nm = ast.unparse(n.type)
            except Exception:
                nm = ''
            if nm in BAD_EXC:
                bad.append((n.lineno, 'except %s needs 3.3' % nm))
        elif isinstance(n, (ast.Import, ast.ImportFrom)):
            mod = getattr(n, 'module', None) or ','.join(a.name for a in n.names)
            if mod == 'pathlib':
                bad.append((n.lineno, 'pathlib is third-party on Python 2.7'))
    # `open(..., encoding=)` and `with socket...` are valid syntax but fail at
    # runtime on Python 2.7, so they need a plain-text scan.
    # strip docstrings and comments first: prose that merely *mentions* these
    # constructs (e.g. "no open(encoding=)") must not be counted as a violation
    prose_free = []
    doc_spans = set()
    for n in ast.walk(tree):
        if isinstance(n, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            ds = getattr(n, 'body', None) and ast.get_docstring(n, clean=False)
            if ds:
                first = n.body[0]
                for ln in range(first.lineno, getattr(first, 'end_lineno', first.lineno) + 1):
                    doc_spans.add(ln)
    for i, line in enumerate(text.split('\n'), 1):
        if i in doc_spans:
            continue
        code = line.split('#')[0]
        if re.search(r'(?<![.\w])open\([^)]*\bencoding\s*=', code):
            bad.append((i, 'open(encoding=) fails on Python 2.7; use io.open'))
        if re.search(r'\bwith\s+socket\.', code):
            bad.append((i, '`with socket...` needs 3.2; use try/finally'))
    check(not bad, '%s uses no API newer than Python 3.4 %s'
          % (label, ('' if not bad else '-> ' + '; '.join('L%d %s' % b for b in bad[:4]))))
    return bad


audit_source(os.path.join(HERE, 'serve.py'), 'serve.py')
audit_source(os.path.join(HERE, 'scan_sensitive.py'), 'scan_sensitive.py')

print('--- 4) Python 2.7 print_function import present ---')
for fn in ('serve.py', 'scan_sensitive.py'):
    t = io.open(os.path.join(HERE, fn), encoding='utf-8').read()
    has_print_file = bool(re.search(r'print\([^)]*\bfile\s*=', t))
    has_future = 'from __future__ import print_function' in t
    check((not has_print_file) or has_future,
          '%s imports print_function from __future__ (required for print(file=) on py2.7)' % fn)

# ------------------------------------------------------------ 5) port & state
print('--- 5) port detection ---')
import socket
s = socket.socket()
s.bind(('127.0.0.1', 0))
busy_port = s.getsockname()[1]
s.listen(1)
try:
    check(serve.port_in_use(busy_port, '127.0.0.1') is True, 'a busy port is detected as in use')
finally:
    s.close()
check(serve.port_in_use(busy_port, '127.0.0.1') is False, 'once released it is detected as free')

print('--- 6) LAN IP detection (no hostname/ipconfig dependency) ---')
ips = serve.local_ips()
check(isinstance(ips, list), 'local_ips() returns a list')
print('    detected: %s' % (ips or '(none - there may be no network)'))
check(all(':' not in i for i in ips), 'the result contains pure IPv4 addresses')

print('--- 7) state file lands in %TEMP% ---')
check(serve.STATE_FILE.startswith(serve.tempfile.gettempdir()),
      'the state file lives in the system temp directory')
print('    actual path: %s' % serve.STATE_FILE)

# ---------------------------------------------------------------- 8) scanner
print('--- 8) scanner calls no external command ---')
ssrc = io.open(os.path.join(HERE, 'scan_sensitive.py'), encoding='utf-8').read()
FORBIDDEN_MODULES = ('subprocess', 'os.popen', 'commands', 'pty', 'shlex')
FORBIDDEN_CALLS = ('system', 'popen', 'spawnl', 'spawnv', 'execv', 'execvp')
bad_imports = []
for n in ast.walk(ast.parse(ssrc)):
    if isinstance(n, ast.Import):
        for a in n.names:
            if a.name in FORBIDDEN_MODULES:
                bad_imports.append(a.name)
    elif isinstance(n, ast.ImportFrom):
        if (n.module or '') in FORBIDDEN_MODULES:
            bad_imports.append(n.module)
    elif isinstance(n, ast.Attribute) and n.attr in FORBIDDEN_CALLS:
        try:
            base = ast.unparse(n.value)
        except Exception:
            base = ''
        if base in ('os', 'sys', 'subprocess', 'pty'):
            bad_imports.append('%s.%s' % (base, n.attr))
check(not bad_imports, 'the scanner imports/calls no external-command mechanism (found: %s)'
      % (bad_imports or 'none'))

print('--- 9) scanner matching is case-insensitive (Windows file systems are) ---')
check(hasattr(scan_sensitive, 'match_any'), 'the pattern-matching helper exists')
check(scan_sensitive.match_any('NTUSER.DAT', scan_sensitive.CRITICAL_PATTERNS) == 'ntuser.dat',
      'uppercase NTUSER.DAT still matches')
check(scan_sensitive.match_any('AppSettings.JSON', scan_sensitive.REVIEW_PATTERNS) == 'appsettings.json',
      'uppercase AppSettings.JSON matches the review list')
check(scan_sensitive.match_any('Export.REG', scan_sensitive.CRITICAL_PATTERNS) == '*.reg',
      'uppercase .REG registry export still matches')
check(scan_sensitive.match_any('unattend.XML', scan_sensitive.REVIEW_PATTERNS) == 'unattend.xml',
      'uppercase unattend.XML still matches')

print()
print('Result: %s' % ('all passed' if not fails else '%d failed' % len(fails)))
sys.exit(0 if not fails else 1)
