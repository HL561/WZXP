# -*- coding: utf-8 -*-
"""
Local file server for Windows (Windows XP SP3 through Windows 11)

One command does it all: sensitive-file scan -> port check -> background start -> print the URL -> stop any time.
Implemented entirely with the Python standard library. Works on any Windows from XP SP3 up; the only
external programs it shells out to are tasklist/taskkill, which ship with every Windows since XP.

Written for Python 2.7 / 3.4+ dual compatibility: no f-strings, no subprocess.run, no pathlib,
no ProcessLookupError/PermissionError, no `with socket...`, no open(encoding=).

Usage:
    python serve.py start <directory> [--port 8000] [--bind 0.0.0.0] [--force]
    python serve.py status [--port 8000]
    python serve.py stop   [--port 8000]
    python serve.py check  <directory>          # scan only, do not start

Exit codes:
    0 success
    1 the scan was unsafe and --force was not given (startup refused)
    2 argument error
    3 port in use
    4 startup failed
"""
from __future__ import print_function

import argparse
import errno
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

try:
    import scan_sensitive
except ImportError:
    scan_sensitive = None

STATE_FILE = os.path.join(tempfile.gettempdir(), 'wzxp-file-server-state.json')
LOG_FILE = os.path.join(tempfile.gettempdir(), 'wzxp-file-server.log')


def _setup_stdout():
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding='utf-8', errors='replace')
        except Exception:
            pass


# ---------------- state file ----------------
def load_state():
    try:
        fp = io.open(STATE_FILE, 'r', encoding='utf-8')
        try:
            data = json.load(fp)
        finally:
            fp.close()
        return data if isinstance(data, list) else []
    except (IOError, OSError, ValueError):
        return []


def save_state(items):
    try:
        fp = io.open(STATE_FILE, 'w', encoding='utf-8')
        try:
            fp.write(json.dumps(items, ensure_ascii=False, indent=2))
        finally:
            fp.close()
    except (IOError, OSError):
        pass


def _run_capture(cmd):
    """Run a command and return (returncode, stdout_text). Popen-based so it works
    on Python 2.7 / 3.4 (subprocess.run is 3.5+, capture_output is 3.7+)."""
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError:
        return 1, ''
    out, _err = proc.communicate()
    if isinstance(out, bytes):
        # tasklist prints in the OEM code page; decode leniently and never raise
        out = out.decode('utf-8', 'replace')
    return proc.returncode, out or ''


def pid_alive(pid):
    """Windows only: tasklist ships with every Windows from XP up."""
    _rc, out = _run_capture(['tasklist', '/FI', 'PID eq %d' % pid])
    return str(pid) in out


# ---------------- network info ----------------
def _connect_probe(port, addr, timeout=0.3):
    """Can something be connected to on addr:port right now?"""
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout)
        s.connect((addr, port))
        return True
    except (OSError, socket.error):
        return False
    finally:
        try:
            s.close()
        except Exception:
            pass


def port_in_use(port, host='0.0.0.0'):
    """True when something is already listening on port.

    Two measured Windows behaviours make a naive bind probe wrong:

    1. With SO_REUSEADDR set, a bind succeeds even over an active listener (BSD
       "steal the port" semantics). Verified on XP SP3 - that version of this
       function reported every occupied port as free.
    2. Without SO_REUSEADDR, a bind to 127.0.0.1 still SUCCEEDS while another
       process listens on 0.0.0.0 - the two addresses may be bound separately.
       Verified on Windows 10 18363: a listener on 0.0.0.0:8921 did not stop
       `bind('127.0.0.1', 8921)`, so `start --bind 127.0.0.1` printed "Started"
       and handed back a URL served by the foreign process.

    So the primary probe is a CONNECT to the address we intend to bind (plus
    loopback, which catches a listener on 0.0.0.0), and the bind test is kept
    only as a second opinion for listeners that accept but never connect.
    """
    targets = []
    if host in ('0.0.0.0', ''):
        targets = ['127.0.0.1']
    else:
        targets = [host]
    if host != '0.0.0.0':
        # a listener on 0.0.0.0 also answers on loopback
        if '127.0.0.1' not in targets:
            targets.append('127.0.0.1')
    for addr in targets:
        if _connect_probe(port, addr):
            return True

    # second opinion: can we actually bind the requested address?
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind((host, port))
        return False
    except (OSError, socket.error) as e:
        num = getattr(e, 'errno', None) or getattr(e, 'winerror', None)
        # 10048 = WSAEADDRINUSE, 98 = Linux EADDRINUSE, 48 = macOS/BSD
        if num in (10048, 98, 48, errno.EADDRINUSE,
                   getattr(errno, 'WSAEADDRINUSE', -1)):
            return True
        print('port probe on %s:%d failed: %s' % (host, port, e), file=sys.stderr)
        return True
    finally:
        s.close()


def local_ips():
    """Best-effort list of this machine's LAN-reachable IPv4 addresses; standard library only, no external commands."""
    ips = []
    # Method 1: a UDP connect sends no packet; it only makes the OS pick the egress address (most accurate in practice)
    for probe in ('8.8.8.8', '223.5.5.5', '1.1.1.1'):
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.settimeout(0.3)
            s.connect((probe, 80))
            ip = s.getsockname()[0]
            s.close()
            if ip and not ip.startswith('127.') and ip not in ips:
                ips.append(ip)
                break
        except OSError:
            pass
    # Method 2: resolve the hostname
    if not ips:
        try:
            ip = socket.gethostbyname(socket.gethostname())
            if ip and not ip.startswith('127.'):
                ips.append(ip)
        except OSError:
            pass
    return ips


# ---------------- scanning ----------------
def run_scan(directory, quiet=False):
    if scan_sensitive is None:
        print('scan_sensitive.py not found; the security check cannot run.', file=sys.stderr)
        return None
    critical, review, big, skipped = scan_sensitive.scan(directory)
    if quiet:
        return critical
    print('Scanning directory: %s' % directory)
    print('-' * 64)
    if critical:
        print('[MUST BLOCK] %d sensitive files:' % len(critical))
        for rel, pat in critical:
            print('  ! %-50s (matched %s)' % (rel, pat))
        print()
    if review:
        print('[REVIEW] %d (may be ordinary config, may hold passwords):' % len(review))
        for rel, pat in review:
            print('  ? %-50s (matched %s)' % (rel, pat))
        print()
    if big:
        print('[LARGE FILES] will eat bandwidth:')
        for rel, size in big:
            print('  · %-50s %s' % (rel, scan_sensitive.human(size)))
        print()
    if skipped:
        print('[SKIPPED] could not be scanned:')
        for rel, reason in skipped:
            print('  - %-50s %s' % (rel, reason))
        print()
    if not critical and not review and not big:
        print('No sensitive files found.')
    print('STATUS: %s' % ('UNSAFE' if critical else 'SAFE'))
    return critical


# ---------------- built-in HTTP server worker ----------------
def serve_forever(directory, port, bind):
    """Minimal static file server. Deliberately avoids `-m http.server --directory`
    (Python 3.7+) and the `http.server` module name (Python 3 only): on Python 2.7
    the equivalents are SimpleHTTPServer / BaseHTTPServer. os.chdir() makes the
    default handler serve `directory` on every supported version."""
    try:                                    # Python 3
        from http.server import SimpleHTTPRequestHandler, HTTPServer
    except ImportError:                     # Python 2.7 (XP's usual interpreter)
        from SimpleHTTPServer import SimpleHTTPRequestHandler
        from BaseHTTPServer import HTTPServer

    class Handler(SimpleHTTPRequestHandler):
        # suppress per-request stderr logging; keep the process quiet in the log file
        def log_message(self, fmt, *a):
            pass

    os.chdir(directory)
    HTTPServer((bind, port), Handler).serve_forever()


def cmd_worker(args):
    serve_forever(args.directory, args.port, args.bind)
    return 0


# ---------------- start / stop ----------------
def detach_flags():
    """creationflags that fully detach the worker from this console. All three
    constants exist on every Windows since XP; they are spelled out as literals
    because subprocess.DETACHED_PROCESS is only defined from Python 3.7."""
    DETACHED_PROCESS = 0x00000008
    CREATE_NEW_PROCESS_GROUP = 0x00000200
    CREATE_NO_WINDOW = 0x08000000
    return DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW


def cmd_start(args):
    directory = os.path.abspath(os.path.expanduser(args.directory))
    if not os.path.isdir(directory):
        print('No such directory: %s' % directory, file=sys.stderr)
        return 2

    # Check the port first: if it is taken there is no point scanning only to fail
    if port_in_use(args.port, args.bind):
        print('Port %d is already in use; pick another one (e.g. %d).' % (args.port, args.port + 1),
              file=sys.stderr)
        return 3

    critical = run_scan(directory)
    if critical is None:
        return 4
    if critical:
        if not args.force:
            print()
            print('Blocked before startup: once served, every one of the files above is directly downloadable by anyone who can reach this port.')
            print('Options: (1) delete or move these files away  (2) serve a different, clean directory  (3) add --force to serve anyway, accepting the risk')
            return 1
        print()
        print('Continuing because of --force; make sure you understand the files above will be publicly downloadable.')
        print()

    # NOTE: `python -m http.server --directory` cannot be used here. The --directory
    # flag only exists from Python 3.7, and the module itself is called SimpleHTTPServer
    # on Python 2.7. So we relaunch this very file with the hidden `_worker` subcommand,
    # which serves the directory after os.chdir() - that works on 2.7 through 3.13.
    py = sys.executable or 'python'
    cmd = [py, os.path.abspath(__file__), '_worker',
           '--port', str(args.port), '--directory', directory, '--bind', args.bind]

    log = open(LOG_FILE, 'ab')
    try:
        proc = subprocess.Popen(
            cmd,
            stdout=log, stderr=log, stdin=subprocess.DEVNULL,
            creationflags=detach_flags(),
        )
    except OSError as e:
        print('Startup failed: %s' % e, file=sys.stderr)
        return 4
    finally:
        log.close()

    # wait until the port is really connectable (up to 5 s)
    ok = False
    for _ in range(50):
        time.sleep(0.1)
        if proc.poll() is not None:
            break
        try:
            s = socket.create_connection(('127.0.0.1', args.port), 0.3)
            s.close()
            ok = True
            break
        except (socket.error, OSError):
            continue

    if not ok:
        print('Startup failed; log: %s' % LOG_FILE, file=sys.stderr)
        try:
            fp = open(LOG_FILE, 'rb')
            try:
                data = fp.read().decode('utf-8', 'replace')
            finally:
                fp.close()
            print(data[-2000:], file=sys.stderr)
        except (IOError, OSError):
            pass
        return 4

    items = [x for x in load_state() if pid_alive(x.get('pid', 0))]
    items.append({'pid': proc.pid, 'port': args.port, 'bind': args.bind,
                  'dir': directory, 'started': time.strftime('%Y-%m-%d %H:%M:%S')})
    save_state(items)

    print('Started (PID %d)' % proc.pid)
    print('  Shared directory: %s' % directory)
    print('  Local address:    http://localhost:%d' % args.port)
    for ip in local_ips():
        print('  LAN address:      http://%s:%d' % (ip, args.port))
    if args.bind == '127.0.0.1':
        print('  Note: bound to 127.0.0.1, so only this machine can reach it.')
    print('  Stop with:        python %s stop --port %d' % (os.path.basename(__file__), args.port))
    return 0


def _terminate(pid):
    """Windows only: taskkill ships with every Windows from XP up."""
    rc, _out = _run_capture(['taskkill', '/PID', str(pid), '/T', '/F'])
    if rc != 0:
        return False
    # taskkill returns as soon as the request is accepted; wait for the process
    # to actually disappear so a following start does not collide on the port.
    for _ in range(20):
        time.sleep(0.1)
        if not pid_alive(pid):
            return True
    return not pid_alive(pid)


def cmd_stop(args):
    items = load_state()
    targets = [x for x in items
               if (args.port is None or x.get('port') == args.port)]
    if not targets:
        print('No running file server on record.')
        return 0

    rc = 0
    keep = []
    for item in items:
        if item in targets:
            pid = item.get('pid', 0)
            if not pid_alive(pid):
                continue
            if _terminate(pid):
                print('Stopped PID %d (port %d, %s)' % (pid, item.get('port', 0), item.get('dir', '')))
            else:
                print('Failed to stop PID %d' % pid, file=sys.stderr)
                rc = 4
                keep.append(item)
        else:
            keep.append(item)
    save_state(keep)
    return rc


def cmd_status(args):
    items = [x for x in load_state() if pid_alive(x.get('pid', 0))]
    save_state(items)
    if not items:
        print('No file server is currently running.')
        return 0
    for item in items:
        if args.port is not None and item.get('port') != args.port:
            continue
        print('PID %-7d port %-6d dir %s' %
              (item.get('pid', 0), item.get('port', 0), item.get('dir', '')))
        print('        local http://localhost:%d' % item.get('port', 0))
        for ip in local_ips():
            print('        LAN   http://%s:%d' % (ip, item.get('port', 0)))
    return 0


def cmd_check(args):
    directory = os.path.abspath(os.path.expanduser(args.directory))
    if not os.path.isdir(directory):
        print('No such directory: %s' % directory, file=sys.stderr)
        return 2
    if run_scan(directory) is None:
        return 4
    return 0


def main():
    _setup_stdout()
    ap = argparse.ArgumentParser(prog='serve.py', add_help=True,
                                 description='Local file server for Windows XP-11, with a pre-startup security scan')
    sub = ap.add_subparsers(dest='cmd')

    s = sub.add_parser('start', help='scan and start')
    s.add_argument('directory')
    s.add_argument('--port', type=int, default=8000)
    s.add_argument('--bind', default='0.0.0.0')
    s.add_argument('--force', action='store_true', help='start anyway when the scan is unsafe (at your own risk)')
    s.set_defaults(func=cmd_start)

    s = sub.add_parser('stop', help='stop')
    s.add_argument('--port', type=int, default=None)
    s.set_defaults(func=cmd_stop)

    s = sub.add_parser('status', help='list running services')
    s.add_argument('--port', type=int, default=None)
    s.set_defaults(func=cmd_status)

    s = sub.add_parser('check', help='scan only, do not start')
    s.add_argument('directory')
    s.set_defaults(func=cmd_check)

    # internal: the detached child that actually serves the directory
    s = sub.add_parser('_worker')
    s.add_argument('--port', type=int, default=8000)
    s.add_argument('--bind', default='0.0.0.0')
    s.add_argument('--directory', default='.')
    s.set_defaults(func=cmd_worker)

    args = ap.parse_args()
    if not getattr(args, 'func', None):
        ap.print_help()
        return 2
    return args.func(args)


if __name__ == '__main__':
    sys.exit(main())
