# -*- coding: utf-8 -*-
"""
Sensitive-file scan - before serving a directory over HTTP, check it for credentials, keys, configs, databases and the like.

Windows only (XP SP3 through Windows 11). Needs only the Python standard library and
invokes no external command. Written for Python 2.7 / 3.4+ dual compatibility: no
os.scandir (3.5+), no DirEntry, no PermissionError (3.3+), no pathlib.

Usage:
    python scan_sensitive.py <directory>            # scan and print the result
    python scan_sensitive.py <directory> --quiet    # print the key verdict only (still text)
    python scan_sensitive.py <directory> --json     # print JSON, for programmatic parsing

Exit codes:
    0 = SAFE    (no must-block sensitive file found; "review recommended" items may remain)
    1 = UNSAFE  (keys/credentials/databases found - this directory must not be served directly)
    2 = argument or path error

In text mode the last line is always `STATUS: SAFE` or `STATUS: UNSAFE`.
"""
from __future__ import print_function

import errno
import fnmatch
import json
import os
import sys

# --------- Must block: obtaining these is equivalent to leaking credentials or business data ---------
CRITICAL_PATTERNS = [
    # environment files
    '.env', '.env.*',
    # private keys / keystores / certificate keys
    '*.pem', '*.key', '*.p12', '*.pfx', '*.jks', '*.keystore',
    'id_rsa', 'id_rsa.*', 'id_dsa', 'id_dsa.*',
    'id_ecdsa', 'id_ecdsa.*', 'id_ed25519', 'id_ed25519.*',
    '*.ppk', '*.asc', '*.gpg', '*.kdbx', '*.kdb',
    # credential / token / password files
    'credentials', 'credentials.*', '*.credentials',
    'secrets', 'secrets.*', 'secret.*', '*.secret',
    'token', 'token.*', '*.token',
    '.netrc', '_netrc', '.git-credentials', '.npmrc', '.pypirc',
    '.dockercfg', '.pgpass', '*.htpasswd', '*.pgpass',
    # macOS keychains
    '*.keychain', '*.keychain-db',
    # Windows registry exports and account files (often hold password hashes, product keys)
    '*.reg', 'ntuser.dat', 'ntuser.dat.*', 'sam', 'system', 'security',
    # system account files (Linux/macOS)
    'shadow', 'shadow-', 'gshadow', 'master.passwd',
    # databases and exported business data
    '*.sqlite', '*.sqlite3', '*.db', '*.mdb', '*.accdb',
    '*.dump', '*.sql', '*.bak.sql',
    # VPN / remote-access configs
    '*.ovpn', '*.mobileconfig', '*.rdp',
    # shell history (passwords often leak in)
    '.bash_history', '.zsh_history', '.sh_history',
    '.python_history', '.mysql_history', '.psql_history',
]

# --------- Review recommended: may be ordinary project files or a leak - a human decides ---------
REVIEW_PATTERNS = [
    'config.json', 'config.*.json', 'settings.json', 'settings.*.json',
    'web.config', 'app.config', 'appsettings.json', 'appsettings.*.json',
    'application.properties', 'application.yml', 'application.yaml',
    'unattend.xml', 'sysprep.inf', 'unattend.txt',
    '*.csr', '*.crt', '*.cer', '*.der', '*.snk',
    '*.conf', '*.cfg', '*.ini',
]

# Directories not descended into: dependencies, caches, VCS metadata - not user data
SKIP_DIRS = {
    '.git', '.hg', '.svn', 'node_modules', '__pycache__',
    '.venv', 'venv', 'env', '.tox', '.nox', '.mypy_cache',
    '.pytest_cache', '.ruff_cache', 'site-packages', 'dist-info',
    # Windows (these are single-level directory names, matched directly)
    '$recycle.bin', 'system volume information', 'windows', 'winsxs',
    'winsxstemp', 'recovery', 'softwaredistribution',
    # macOS
    '.trashes', '.spotlight-v100', '.fseventsd', '.documentrevisions-v100',
}

# A single file above this size is reported separately (may be a data export, eats bandwidth)
BIG_FILE_BYTES = 50 * 1024 * 1024
MAX_DEPTH = 30          # prevents runaway recursion from junctions / symlinks


def _setup_stdout():
    """The Windows console is not UTF-8 by default, so Chinese text and odd paths may raise."""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding='utf-8', errors='replace')
        except Exception:
            pass


def match_any(name, patterns):
    low = name.lower()
    for pat in patterns:
        if fnmatch.fnmatch(low, pat):
            return pat
    return None


def human(n):
    for unit in ('B', 'KB', 'MB', 'GB', 'TB'):
        if n < 1024 or unit == 'TB':
            return ('%d B' % n) if unit == 'B' else ('%.1f %s' % (n, unit))
        n /= 1024.0


def _is_dir(path):
    """os.path.isdir follows junctions and symlinks, which is what we want here:
    the realpath-based `visited` set below is what stops the walk from looping."""
    try:
        return os.path.isdir(path)
    except OSError:
        return False


def scan(directory):
    """Returns (critical, review, big, skipped_dirs).

    Uses os.listdir rather than os.scandir: scandir is Python 3.5+, and its
    DirEntry.is_dir(follow_symlinks=) / .stat() are unusable on the Python 2.7
    and 3.4.4 interpreters that Windows XP machines carry. Junction and symlink
    loops are still caught, by de-duplicating os.path.realpath of each directory.
    """
    critical, review, big = [], [], []
    skipped = []
    visited = set()
    stack = [(directory, 0, '')]

    while stack:
        cur, depth, rel_prefix = stack.pop()
        if depth > MAX_DEPTH:
            skipped.append((rel_prefix or '.', 'exceeded max depth %d' % MAX_DEPTH))
            continue
        try:
            real = os.path.realpath(cur)
        except OSError:
            real = cur
        if real in visited:          # loop or duplicate (junction / symlink)
            continue
        visited.add(real)

        try:
            names = os.listdir(cur)
        except OSError as e:
            # errno 13 = EACCES (no read permission); anything else is reported verbatim
            code = getattr(e, 'errno', None)
            if code == errno.EACCES or code == getattr(errno, 'EACCES', 13):
                skipped.append((rel_prefix or '.', 'no read permission'))
            else:
                skipped.append((rel_prefix or '.', str(e)))
            continue

        for name in names:
            full = os.path.join(cur, name)
            rel = os.path.join(rel_prefix, name) if rel_prefix else name

            if _is_dir(full):
                if name.lower() in SKIP_DIRS:
                    continue
                stack.append((full, depth + 1, rel))
                continue

            # file
            hit = match_any(name, CRITICAL_PATTERNS)
            if hit:
                critical.append((rel, hit))
                continue
            hit = match_any(name, REVIEW_PATTERNS)
            if hit:
                review.append((rel, hit))
                continue
            try:
                size = os.path.getsize(full)
            except OSError:
                continue
            if size >= BIG_FILE_BYTES:
                big.append((rel, size))

    critical.sort()
    review.sort()
    big.sort()
    return critical, review, big, skipped


def main():
    _setup_stdout()

    argv = [a for a in sys.argv[1:] if not a.startswith('--')]
    quiet = '--quiet' in sys.argv
    as_json = '--json' in sys.argv
    if not argv:
        print('Usage: python scan_sensitive.py <directory> [--quiet] [--json]', file=sys.stderr)
        return 2

    directory = os.path.abspath(os.path.expanduser(argv[0]))
    if not os.path.isdir(directory):
        print('No such directory: %s' % directory, file=sys.stderr)
        return 2

    critical, review, big, skipped = scan(directory)
    status = 'UNSAFE' if critical else 'SAFE'

    if as_json:
        print(json.dumps({
            'directory': directory,
            'status': status,
            'critical': [{'path': p, 'pattern': m} for p, m in critical],
            'review': [{'path': p, 'pattern': m} for p, m in review],
            'large_files': [{'path': p, 'bytes': s, 'human': human(s)} for p, s in big],
            'skipped': [{'path': p, 'reason': r} for p, r in skipped],
        }, ensure_ascii=False, indent=2))
        return 0 if not critical else 1

    if not quiet:
        print('Scanning directory: %s' % directory)
        print('-' * 64)

    if critical:
        print('[MUST BLOCK] %d sensitive files found - this directory must not be served directly:' % len(critical))
        for rel, pat in critical:
            print('  ! %-50s (matched %s)' % (rel, pat))
        print()
    if review:
        print('[REVIEW] %d files may be ordinary project config, or may hold passwords/connection strings:' % len(review))
        for rel, pat in review:
            print('  ? %-50s (matched %s)' % (rel, pat))
        print()
    if big:
        print('[LARGE FILES] these will eat bandwidth - confirm whether they should be served too:')
        for rel, size in big:
            print('  · %-50s %s' % (rel, human(size)))
        print()
    if skipped and not quiet:
        print('[SKIPPED] these directories could not be scanned - please check them manually:')
        for rel, reason in skipped:
            print('  - %-50s %s' % (rel, reason))
        print()

    if critical:
        print('Suggested action: delete or move these files away, or serve a different directory that holds no sensitive files.')
        print('STATUS: UNSAFE')
        return 1

    if not quiet:
        if review or big or skipped:
            print('No must-block file found, but the items above deserve a human glance.')
        else:
            print('No sensitive files found.')
    print('STATUS: SAFE')
    return 0


if __name__ == '__main__':
    sys.exit(main())