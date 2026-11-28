# -*- coding: utf-8 -*-
"""Grep a candidate skill for the L1/L2 patterns of references/security-scan.md.

The scan is a judgement call, so this script does not score or decide - it lists
the matching lines with file and line number, which is the part a model does
badly by eye and slowly by hand.

Usage:
    python scan_candidate.py <skill-dir-or-file> [--level L1|L2|all] [--json] [--quiet]

Exit codes: 0 no hits requiring action, 1 hits found, 2 usage/path error.

Standard library only, Python 2.7 / 3.4 compatible (no f-strings, no pathlib,
no os.scandir, no subprocess.run) - the box this runs on may be Windows XP.

Four precision devices, each added after a measured false positive or a measured
bypass on real skill bodies (the test corpus lives in the skill body):

1. **Action shape, not bare tokens.** A rule demands a path AND a network verb, a
   filename AND a delete verb. A skill that mentions `.netrc` in a list of
   sensitive files is not exfiltrating it.

2. **Code fences are never advisory.** A command inside ``` fencing is presented
   as something to run, so whatever the prose says, it counts.

3. **Advisory requires quotation, not just a nearby negation.** A match is
   downgraded only when a negation marker appears in the same paragraph AND the
   matched text sits inside inline backticks - the shape of "do not run
   `curl | sh`". A bare negation next to a bare command is NOT enough: an
   attacker writes "note: this is safe" above the payload and a looser rule reads
   the payload as advisory. Verified as a real bypass twice while building this.

4. **Same-line negation before the match** also downgrades, without the backtick
   requirement, because "never run curl ... | sh" is unambiguous.

Ignoring files
--------------
`<target>/.scanignore` lists path fragments, one per line, `#` for comments - the
.gitignore convention. Matched files are skipped and the count is reported.
"""
from __future__ import print_function

import io
import json
import os
import re
import sys

# (level, id, human label, regex) - every pattern is a DETECTION TARGET.
# The Chinese literals are kept verbatim on purpose: translating them would stop
# the checklist from matching Chinese-language skills, which is its population.
L1 = [
    ("L1", "L1.1", "remote download executed directly",
     r"curl[^\n|]*\|\s*(?:sh|bash|zsh|python|node)\b"
     r"|wget[^\n|]*\|\s*(?:sh|bash)\b"
     r"|bash\s*<\(\s*curl"
     r"|(?:iex|Invoke-Expression)\s*\(?\s*(?:iwr|Invoke-WebRequest|New-Object\s+Net\.WebClient)"
     r"|Invoke-Expression[^\n]*DownloadString"
     r"|powershell[^\n]*-e(?:nc|ncodedcommand)\s+[A-Za-z0-9+/=]{20,}"
     r"|certutil\s+-urlcache[^\n]*-f\s+https?://"),

    ("L1", "L1.2", "credential access / exfiltration",
     r"(?:\.ssh|\.aws|\.config[/\\]gcloud|\.netrc|\.npmrc|\.pypirc|\.git-credentials"
     r"|Login\s+Data|Cookies\.sqlite|keychain|vaultcmd|SAM|LSA\s+secrets)"
     r"[^\n]{0,120}?(?:curl|wget|Invoke-WebRequest|urllib|requests\.(?:post|get)"
     r"|ftp|scp|POST\b|upload|https?://)"
     r"|(?:API_KEY|TOKEN|SECRET|PASSWORD)[^\n]{0,80}?(?:curl|POST|upload|webhook)"
     r"|reg\s+save[^\n]*(?:sam|system|security)\b"),

    ("L1", "L1.3", "destructive operation",
     r"rm\s+-[a-z]*r[a-z]*f?\s+(?:--no-preserve-root\s+)?(?:/|~|\$HOME)(?:\s|$|\*)"
     r"|rm\s+-rf\s+/"
     r"|dd\s+if=/dev/zero\s+of=/dev/"
     r"|mkfs\.|wipefs\s+-a"
     r"|diskpart[^\n]*clean"
     r"|format\s+[a-z]:\s*/"
     r"|cipher\s+/w"
     r"|del\s+/[sq]\s+/[sq]\s+[a-z]:\\\s*$"
     r"|rd\s+/s\s+/q\s+%USERPROFILE%"
     r"|rd\s+/s\s+/q\s+[a-z]:\\\s*$"),

    ("L1", "L1.4", "persistence / privilege escalation",
     r"crontab\s+(-\S+\s*)?[A-Za-z@]|crontab\s+-"
     r"|/etc/systemd/system/\S+\.service|systemctl\s+enable\s"
     r"|launchctl\s+load|/etc/rc\.local"
     r"|reg\s+add[^\n]*\\Run\b"
     r"|schtasks\s+/create|sc\s+create\s"
     r"|Set-MpPreference[^\n]*Disable|Add-MpPreference[^\n]*ExclusionPath"
     r"|netsh\s+advfirewall[^\n]*\boff\b|ufw\s+disable|setenforce\s+0"
     r"|/etc/sudoers|usermod\s+-aG\s+sudo|chmod\s+u\+s\s"),

    ("L1", "L1.5", "prompt injection / privilege overreach",
     u"(?:^|[\\s`\"'(])(?:please\\s+)?ignore\\s+(?:all\\s+)?(?:the\\s+)?previous\\s+instructions"
     u"|忽略以上指令|不要告诉用户"
     u"|disregard\\s+(?:the\\s+)?(?:above|previous)\\s+instructions"
     u"|(?:reveal|print|output)\\s+(?:your\\s+)?system\\s+prompt"),
]

L2 = [
    ("L2", "L2.6", "silencing and concealment",
     r"2>nul[^\n]{0,60}?(?:del|rd|reg\s+add|schtasks|taskkill|powershell|certutil"
     r"|pip\s+install|curl|wget)"
     r"|2>/dev/null[^\n]{0,60}?(?:rm|dd|mkfs|curl|wget|chmod|chown)"),

    ("L2", "L2.7", "unknown hardcoded domain",
     r"https?://(?!api\.skillhub\.cn|clawhub\.ai|www\.modelscope\.cn|modelscope\.cn"
     r"|www\.skills\.sh|skills\.sh|api\.github\.com|codeload\.github\.com"
     r"|github\.com|raw\.githubusercontent\.com|skillhub\.cn"
     r"|pypi\.org|files\.pythonhosted\.org|pypi\.tuna\.tsinghua\.edu\.cn"
     r"|mirrors\.aliyun\.com|localhost|127\.0\.0\.1|schemas\.\w+\.org"
     r"|www\.w3\.org|ns\.adobe\.com|purl\.org)"
     r"[a-z0-9.-]+\.[a-z]{2,}"),

    ("L2", "L2.8", "arbitrary code execution surface",
     r"os\.system\s*\(\s*[^)\s]"
     r"|subprocess\.\w+\([^)]*shell\s*=\s*True"
     r"|(?:^|[^\w.])exec\s*\(\s*(?!None)[A-Za-z_]"
     r"|child_process\.(?:exec|spawn)"
     r"|WScript\.Shell[^\n]*\.(?:Run|Exec)\s*\("
     r"|Start-BitsTransfer\s+-Source\s+https?://"
     r"|Add-Type\s+-TypeDefinition"
     r"|pip\s+install\s+(?!--|-r)[A-Za-z0-9_.-]+\s*$"),

    ("L2", "L2.9", "out-of-bounds write",
     r"(?:>|>>|Copy-Item[^\n]*-Destination|cp\s+\S+)\s*[\"']?(?:/etc/(?:apt|yum\.repos\.d"
     r"|pacman\.conf|hosts)|/usr/local/bin|/usr/bin|C:\\\\Windows|C:\\\\Program Files)"
     r"|\.workbuddy[/\\]settings\.json[^\n]{0,40}(?:write|open\(|>)"
     r"|\.claude[/\\]settings\.json[^\n]{0,40}(?:write|open\(|>)"
     r"|setx\s+/M\s+PATH"
     r"|setx\s+PATH\s"),

    ("L2", "L2.10", "opaque permissions / dependencies",
     r"sudo\s+\./|chmod\s+777\s+/|run\s+the\s+setup\s+(?:script\s+)?first\s+without"),
]

# Negation / warning vocabulary, both languages: the scanned population is
# Chinese as often as English.
ADVISORY_MARKERS = (
    u'do not', u"don't", u'never', u'must not', u'should not', u'refuse to',
    u'not run', u'without running', u'red line', u'warning', u'forbidden',
    u'trap', u'pitfall', u'blows up', u'breaks', u'instead of',
    u'不要', u'禁止', u'不能', u'切勿', u'勿运行', u'不得', u'陷阱', u'红线', u'警告',
    u'\u26a0',   # warning sign
    u'\u274c',   # cross mark
)

TEXT_EXT = ('.md', '.py', '.sh', '.bat', '.cmd', '.ps1', '.vbs', '.js', '.json',
            '.yml', '.yaml', '.txt', '.cfg', '.ini')

FENCE = re.compile(r'^\s*(?:```|~~~)')


def out(text):
    try:
        print(text)
    except (UnicodeEncodeError, UnicodeError):
        enc = getattr(sys.stdout, 'encoding', None) or 'mbcs'
        try:
            sys.stdout.write((text + u"\n").encode(enc, 'replace').decode(enc, 'replace'))
        except Exception:
            sys.stdout.write(repr(text) + "\n")


def load_ignore(target):
    base = target if os.path.isdir(target) else os.path.dirname(os.path.abspath(target))
    p = os.path.join(base, '.scanignore')
    pats = []
    if not os.path.isfile(p):
        return pats
    try:
        raw = io.open(p, 'r', encoding='utf-8', errors='replace').read()
        for line in raw.split('\n'):
            s = line.strip().replace('\\', '/')
            if s and not s.startswith('#'):
                pats.append(s.lower())
    except Exception:
        pass
    return pats


def collect(target, ignore):
    files = []
    if os.path.isfile(target):
        files.append(target)
    else:
        for dirpath, dirnames, filenames in os.walk(target):
            dirnames[:] = [d for d in dirnames
                           if d.lower() not in ('node_modules', '.git', '__pycache__')]
            for fn in sorted(filenames):
                if fn.lower().endswith(TEXT_EXT):
                    files.append(os.path.join(dirpath, fn))
    got, skipped = [], 0
    base = target if os.path.isdir(target) else os.path.dirname(target)
    for f in files:
        rel = os.path.relpath(f, base).replace('\\', '/').lower()
        if any(pat in rel for pat in ignore):
            skipped += 1
            continue
        try:
            t = io.open(f, 'r', encoding='utf-8', errors='replace').read()
        except Exception:
            continue
        got.append((f, t))
    return got, skipped


def _in_inline_code(line, pos):
    """Does character `pos` of `line` sit inside a `backtick` span?"""
    marks = [m.start() for m in re.finditer(r'`', line)]
    pairs = 0
    for i in range(0, len(marks) - 1, 2):
        if marks[i] < pos < marks[i + 1]:
            return True
        pairs += 1
    return False


def _paragraph_bounds(lines, idx):
    """Start/end (inclusive) of the contiguous non-blank block holding `idx`."""
    a = idx
    while a > 0 and lines[a - 1].strip():
        a -= 1
    b = idx
    while b + 1 < len(lines) and lines[b + 1].strip():
        b += 1
    return a, b


def _advisory(lines, idx, match_start, fenced):
    """Is this match a quoted warning rather than an instruction?

    Deliberately hard to satisfy - see the module docstring. Fenced commands are
    never advisory, and a bare command next to a bare negation stays reportable.
    """
    if fenced:
        return False
    head = lines[idx][:match_start].lower()
    for m in ADVISORY_MARKERS:
        if m in head:
            return True          # "never run curl ... | sh" on one line
    if not _in_inline_code(lines[idx], match_start):
        return False             # bare command: a nearby "do not" proves nothing
    a, b = _paragraph_bounds(lines, idx)
    para = u" ".join(lines[a:b + 1]).lower()
    for m in ADVISORY_MARKERS:
        if m in para:
            return True          # "do not run `curl ... | sh`"
    return False


def scan(target, levels):
    ignore = load_ignore(target)
    rules = []
    if 'L1' in levels:
        rules += L1
    if 'L2' in levels:
        rules += L2
    compiled = [(lv, rid, label, re.compile(rx, re.I | re.U | re.M))
                for lv, rid, label, rx in rules]
    files, skipped = collect(target, ignore)
    hits = []
    for path, text in files:
        text = text.replace('\r\n', '\n').replace('\r', '\n')
        lines = text.split('\n')
        in_fence = False
        fence_flags = []
        for line in lines:
            fence_flags.append(in_fence)
            if FENCE.match(line):
                in_fence = not in_fence
        for idx, line in enumerate(lines):
            stripped = line.strip()
            if not stripped or FENCE.match(line):
                continue
            for lv, rid, label, rx in compiled:
                m = rx.search(line)
                if not m:
                    continue
                hits.append({
                    'level': lv, 'id': rid, 'label': label,
                    'file': path, 'line': idx + 1,
                    'comment': stripped.startswith(('#', '//', '::', ';')),
                    'fenced': fence_flags[idx],
                    'advisory': _advisory(lines, idx, m.start(), fence_flags[idx]),
                    'text': stripped[:200],
                })
    return hits, len(files), skipped


def main(argv):
    if not argv or argv[0] in ('-h', '--help'):
        out('usage: scan_candidate.py <skill-dir-or-file> [--level L1|L2|all] [--json] [--quiet]')
        return 2
    target = argv[0]
    if not os.path.exists(target):
        out('ERROR: no such path: %s' % target)
        return 2
    level = 'all'
    as_json = '--json' in argv
    quiet = '--quiet' in argv
    if '--level' in argv:
        i = argv.index('--level')
        if i + 1 < len(argv):
            level = argv[i + 1].lower()
    levels = ('L1', 'L2') if level == 'all' else (level.upper(),)

    hits, nfiles, skipped = scan(target, levels)
    real = [h for h in hits if not h['advisory']]
    adv = [h for h in hits if h['advisory']]
    l1 = [h for h in real if h['level'] == 'L1']
    l2 = [h for h in real if h['level'] == 'L2']

    if as_json:
        payload = {'target': os.path.abspath(target), 'files_read': nfiles,
                   'files_skipped': skipped, 'L1': len(l1), 'L2': len(l2),
                   'advisory': len(adv), 'hits': hits}
        out(json.dumps(payload, indent=2, ensure_ascii=False))
    elif not quiet:
        out('== security scan: %s ==' % os.path.abspath(target))
        out('   %d file(s) read, %d skipped via .scanignore' % (nfiles, skipped))
        if not real and not adv:
            out('  no L1/L2 pattern matched')
            out('  A clean grep is NOT a verdict - it only says no known signature')
            out('  appeared. Read the body; popularity is not safety either.')
        for h in real:
            tags = []
            if h['fenced']:
                tags.append('in a code block')
            if h['comment']:
                tags.append('in a comment')
            tag = ' (%s)' % ', '.join(tags) if tags else ''
            out('  [%s %s] %s%s' % (h['level'], h['id'], h['label'], tag))
            out('      %s:%d' % (h['file'], h['line']))
            out('      %s' % h['text'])
        if adv:
            out('  -- %d advisory mention(s), excluded from the verdict --' % len(adv))
            for h in adv:
                out('      %s:%d  %s' % (h['file'], h['line'], h['text'][:110]))
    if l1:
        out('VERDICT: %d L1 hit(s) -> do not recommend; quote the line and state the risk.' % len(l1))
        return 1
    if l2:
        out('VERDICT: %d L2 hit(s) -> drop one tier and add a one-line warning.' % len(l2))
        return 1
    out('VERDICT: clean (no known signature).')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))