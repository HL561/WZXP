---
name: find-skills-wb
description: Windows-only meta-skill. Trigger when the user asks whether a skill exists for a task, or wants to find / search / recommend / install a skill ("is there a skill for X", "find a skill for X", "which skill can do X", "skill for XXX", 有没有能做 X 的 skill、找/推荐/安装 skill、哪个技能能做 X). Probes the local Windows environment first (available tools, skill directories, interpreter), checks already-installed skills, then searches BOTH domestic marketplaces (SkillHub / ClawHub / ModelScope) and overseas sources (skills.sh / GitHub), dedupes, runs an L1/L2 security scan, scores 0-100, and gives concrete install instructions. Not bound to any one machine.
emoji: 🔍
os: windows
---

# Skill Search & Install (find-skills-wb)

A meta-skill: it does not do the user's work, it **finds, evaluates and installs**
a skill that can.

**Not bound to any one machine.** Every path, interpreter and command form comes
from the Step 0 probe; on failure degrade to a fallback and **do not guess from
memory, old documentation or another machine's experience**.

## Environment assumptions

| Item | Principle |
|---|---|
| Platform | **Windows only** — cmd / PowerShell / VBScript. `\` and `%USERPROFILE%`, never `~` or `/` |
| Skill directory | never hardcoded; `scripts/probe_env.py` probes the candidates and reports which exist |
| Available tools | **this turn's actual tool list is the truth.** Missing `browser_*` → python `urllib.request`; missing python → `curl` (Win10 1803+) or `certutil -urlcache`; missing `ps` → cmd / cscript |
| Python | on Windows the interpreter is `python` (or `py -3`). **Never `python3`** — that is a Microsoft Store stub. Do not hardcode `C:\PythonXX\python.exe` |
| Skill visibility | callable via `use_skill` ≠ present on disk. For one not in the list you may say "installed, needs to be visible in the session skill table", not "just state your need" |
| Authoring skills | use **`skill-creator`** (there is no `skill-maker`) |
| Search scope | **domestic sources first**; check both sides before concluding anything |

**Network prerequisite.** This skill's job is reaching HTTPS marketplaces that
require TLS 1.2. Windows XP (SChannel stops at TLS 1.0) and Windows 7 (needs
KB3140245) usually cannot. Practical floor: **Windows 8 / 8.1 / 10 / 11** with a
working network. Offline or on XP it can still scan installed skills (Step 1);
every remote source in Step 3 will fail — **say so plainly instead of pretending
to search**. Probe rather than assume: `python -c "import urllib.request;print(urllib.request.urlopen('https://api.skillhub.cn/api/skills?page=1&pageSize=1&keyword=x',timeout=10).getcode())"`.

## When to use / not use

**Use**: "is there a skill that can do X", "which skill can do X", "find /
search / recommend / install a skill"; the user wants to extend a capability but
does not know whether the community has one.

**Do not use**: an exact skill name and install method were given (just install
it); the task is within general capability; the user wants an MCP server or
connector (client configuration, not a skill).

## Pipeline (seven steps, order not reversible)

### Step 0 — Probe the environment (once per session, reused to the end)

```bat
python "<SKILL_DIR>\scripts\probe_env.py"
```

Prints the skill directories that exist, the Windows version and build, whether
PowerShell and `curl.exe` are present, the interpreter, and every installed skill
(matching `skill.md` case-insensitively). Record those four facts and reference
them for the rest of the session instead of improvising.

- **Several directories found** → keep them all: Step 1 scans each, Step 7 picks
  the write target (session level first). A directory the user names wins.
- **None found** → ask where skills live; do not invent a path.
- Exclude `_legacy_*` / `_backup*` / `.bak*` / `node_modules` when scanning,
  otherwise one skill appears two or three times in the results.
- Cross-check the names against this turn's `use_skill` list — on disk and
  callable are different sets.

### Step 1 — Scan installed skills (local first, highest priority)

Search the bodies of the Step 0 directories for the request's keywords, one set in
Chinese and one in English (English often hits an order of magnitude more).

**Prefer Python — `findstr` cannot search Chinese here.** Measured on XP SP3 in a
GBK console (cp936): skill bodies are UTF-8, and `findstr` matches the *raw bytes*
of the console code page, so a Chinese keyword finds nothing while an ASCII one
works fine. The failure is silent — no error, no output, which reads exactly like
"skill not installed". Same test, two files with identical content:

```
findstr /m "表格" *.md     -> gbk.md only        (utf8.md missed)
findstr /m "pdf"  *.md     -> gbk.md, utf8.md    (ASCII is safe)
```

So use `findstr` only for ASCII keywords (`findstr /s /i /m "pdf" *.md` — bare
words, NOT one quoted multi-word list, which matches a single phrase), and use
`os.walk` for anything Chinese: walk the Step 0 roots, compare `skill.md`
case-insensitively, skip `_legacy` / `_backup` / `.bak` / `node_modules` / `.git`,
read each file as UTF-8 and test `kw in text.lower()`.

PowerShell alternative (reads UTF-8 correctly):
`Get-ChildItem -Filter SKILL.md -Recurse | Select-String -Pattern "表格","excel"`.

A hit goes to the top, marked ⭐ "installed (callable in this session)" or
"installed (not injected this session)". On a hit there is **no need** to look
for an external alternative unless the user explicitly wants something better.

### Step 2 — Break the request down

Settle three things before searching: **domain** (development / office / AI /
system / creative / data / marketing), **concrete action** (write tests, convert
to PDF, animate…), and **whether it is common enough to already exist**. Prepare
keywords in both languages: Chinese hits better domestically (`视频`, `表格`,
`PPT`), English overseas.

### Step 3 — External search (five sources, independent; skip on failure, never block)

**Read `references/domestic-sources.md` before issuing any request.** It carries
the exact parameter names, request methods, response fields, the encoding trap and
the reachability table. This body deliberately keeps none of that detail — it is
duplicated there and drifts.

Sources, domestic first:

| Source | Search endpoint | Notes |
|---|---|---|
| **SkillHub** | `api.skillhub.cn/api/skills?keyword=` | parameter **must** be `keyword`; `Referer: https://skillhub.cn/` required |
| **ClawHub** | `clawhub.ai/api/v1/search?q=` | the listing endpoint ignores the keyword |
| **ModelScope** | `PUT www.modelscope.cn/api/v1/dolphin/skills` | **PUT** with a JSON body; GET returns 404 |
| **skills.sh** | web search page | install counts; follow the 308 to `www.skills.sh` |
| **GitHub API** | `api.github.com/search/repositories?q=` | 60 requests/h unauthenticated; on rate-limit fall back to skills.sh / ModelScope mirrors |

**Issue the requests from Python, not from cmd.** cmd percent-encodes a Chinese
keyword as GBK, the server does not recognise it, and the response silently falls
back to the full catalogue while looking successful. `urllib.parse.quote()` is the
fix, and it also avoids the console code page entirely:

```python
import json, urllib.parse, urllib.request
def get(url, headers=None):
    req = urllib.request.Request(url, headers=headers or {"User-Agent": "skill-finder"})
    return urllib.request.urlopen(req, timeout=20).read().decode("utf-8", "replace")
def put_json(url, obj):
    req = urllib.request.Request(url, data=json.dumps(obj).encode("utf-8"),
        headers={"Content-Type": "application/json", "User-Agent": "skill-finder"},
        method="PUT")
    return urllib.request.urlopen(req, timeout=20).read().decode("utf-8", "replace")
```

Self-check that the keyword really went through: SkillHub's `total` must be
clearly below 234251; if it equals the full catalogue, the keyword was dropped.

`raw.githubusercontent.com` and `github.com` web pages are frequently unreachable
from within China (measured `WinError 10054` / 443 timeouts). Use the GitHub
contents API (`api.github.com/repos/<o>/<r>/contents/<p>`, base64-decode) or
`codeload.github.com/<o>/<r>/tar.gz/refs/heads/<branch>` instead.

If a source cannot be fetched, say "that source timed out / is unreachable".
**Never fabricate candidates or numbers.**

### Step 4 — Deduplicate and merge

| Tier | Source |
|---|---|
| ⭐⭐⭐⭐ | already-installed skills (Step 1 hits) |
| ⭐⭐⭐ | official: `anthropics` / `microsoft` / `vercel-labs` / `openai` / WB official picks; domestically `verified: true`, `official: true`, enterprise-zone certification |
| ⭐⭐ | high install counts (top of skills.sh / SkillHub `score` or `downloads` / ClawHub `downloads`) |
| ⭐ | other awesome lists, low-star repos, brand-new skills with no traction |

Rules: same name → keep the higher tier. **Judge similar names by hand** — a
threshold like "edit distance < 3" wrongly merges `pdf-scan` / `pdf-split` and the
routine near-synonyms (e.g. `PDF和图片文字提取`). Multiple versions by one author →
newest only. **No hidden weighting; never adjust a score by who published it.**

**Merge across sources**: one skill commonly exists as the original GitHub repo, a
ModelScope mirror (`SourceURL` → original) and a SkillHub repost. Match on
`upstream_url` / `SourceURL` / heavily overlapping name and description. Keep the
most complete record, note the others as "available mirrors" — which is exactly
why the domestic sources matter: the body is still reachable when the original
is not.

### Step 5 — Security scan (scan first, score second)

```bat
python "<SKILL_DIR>\scripts\scan_candidate.py" <candidate-dir>
```

The script lists every L1/L2 signature from `references/security-scan.md` with
file and line, separates advisory mentions from real hits, and exits 1 when
something needs action. It does **not** decide — read the body too, and remember
it is a signature grep, not a verdict.

Then judge:

- **L1** → 🔴 not recommended, quote the offending line, **keep it out of the list**.
- **L2** → drop one tier, add a one-line ⚠️ note, leave the decision to the user.
- Source unreadable → "provenance unverified, install with caution", **never 🟢**.

**Popularity is not safety.** SkillHub `score` / `verified`, ClawHub `trust` and
ModelScope `DownloadCount` say nothing about code safety; `verified: false` or
`trust.clawHubVerdict: null` means "provenance unverified". Domestic skills hide
their logic in `scripts/` and `references/`, so **reading SKILL.md alone is not
enough** — pull the scripts down and scan them too. When the body came from a
mirror because the original was unreachable, say "obtained via mirror; could not
be compared against the original repository".

### Step 6 — Health score (0–100)

Full table in `references/health-score.md`. Summary: official source +25;
installs 0–20; GitHub stars 0–20; install/usage docs +10; updated within 90 days
+10; Chinese docs +5; passes the scan +10; deduct −15 credentials/high privilege,
−20 no evidence anyone used it, −10 L2 hits (total), −10 source unverifiable.

Clamp to 0–100: 🟢 70–100 / 🟡 40–69 / 🔴 <40.

**Cross-source rule**: when one skill appears in several marketplaces, take the
best currently obtainable value per metric but **state which marketplace each
number came from** ("installs 12.1M (SkillHub)" vs "★198.7k (GitHub)"). A value
that cannot be obtained is written "not obtained" and counted 0 — **no
estimating, no padding**.

### Step 7 — Output + install

Each entry: skill name · one-line purpose · source with installs/stars · health
score · trigger phrases · installation method.

**Never write `npx skills add`, and never run a remote install script —
including SkillHub's official `install.sh` (`curl ... | sh` is L1).**

1. **Fetch the body** per source — exact endpoints in
   `references/domestic-sources.md` §"Fetching the body". SkillHub needs two
   steps (`/files` then `/file?path=SKILL.md`); ClawHub returns a zip to unzip;
   ModelScope uses `/repo/raw?FilePath=SKILL.md`; GitHub and skills.sh go through
   the API contents route, **not `raw.githubusercontent`**.
2. **Write location** — use the real path probed in Step 0, never one copied from
   another machine: session level `<working dir>\skills\<name>\SKILL.md` (callable
   immediately) or user level `%USERPROFILE%\.wzxp\skills\<name>\SKILL.md`. Prefer
   `write_file`; otherwise `mkdir` + shell redirection with UTF-8.
3. **Before writing**: confirm name, source and target path. A directory of the
   same name already exists → back it up, never overwrite.
4. Fetch `references/` and `scripts/` too, preserving the directory structure.
5. **Validate** — domestic skills fail here often:
   `python <SKILLS_DIR>\skill-creator\scripts\check_skill.py <skill-dir>` must
   print `Result: PASSED`. The usual error is `description contains angle
   brackets < >`; fix it and re-run. **Failing validation means not installed — do
   not report success.**
6. MCP servers and connectors are out of scope; tell the user those need separate
   authorisation.

## When nothing is found

1. Say "no ready-made skill found" without padding with false positives. **This
   conclusion requires all three domestic sources to have been checked**; "not on
   GitHub" does not qualify.
2. Decompose by capability and propose a combination, naming the gaps.
3. Offer to build one with `skill-creator` (if installed).

## Output template

```
🔍 Skill search: "<request>"

⭐ Installed (found in the local skill directories)
1. <name> — one-line purpose   Invoke: just state your need / needs to be visible in the session skill table

🟢 Strongly recommended
2. <name> 86/100
   Source SkillHub @<handle>/<slug> · downloads 12.1M · ★3 · verified
   > one-line description
   Install: <endpoint> → write to <probed SKILLS_DIR>/<name>/SKILL.md

3. <name> 78/100
   Source GitHub anthropics/skills · ★198.7k · committed within 90 days
   > one-line description
   Mirror: ModelScope @anthropics/pdf (use when the original is unreachable)
   Install: GitHub contents API → write to <SKILLS_DIR>/<name>/SKILL.md

🟡 Usable (verify first)
4. <name> 55/100
   > description
   ⚠️ requires an API key to run

No exact match? → I can build one with skill-creator.
```

## Self-check before every output

- Did I invent a name or an install count? Unfetched → "not obtained".
- **All three domestic sources checked** (SkillHub / ClawHub / ModelScope)?
- Parameter names right: SkillHub `keyword`; ModelScope **PUT**; ClawHub
  `/api/v1/search?q=`.
- Did I reference a tool **not in this turn's tool list** (Glob / WebSearch /
  npx skills / skill-maker)?
- Are the written paths the ones probed in Step 0?
- Is the install runnable: directory exists, written with available tools, no
  remote script executed, `raw.githubusercontent` untouched?
- For skills claimed "already owned", are they really in this turn's `use_skill` list?
- Every score ≤100, and did the scan run **before** scoring?
- Is each cross-source number attributed to its marketplace?
- For an installed skill, did `check_skill.py` really print `Result: PASSED`?

## Bundled resources

```
find-skills-wb/
├── SKILL.md                      <- this file (L2)
├── .scanignore                   <- paths scan_candidate.py must skip (this skill's own checklist)
├── scripts/
│   ├── probe_env.py              <- Step 0: skill dirs, Windows build, tools, installed skills
│   └── scan_candidate.py         <- Step 5: L1/L2 signature grep with file:line, --json
└── references/
    ├── domestic-sources.md       <- exact endpoints, field names, encoding trap (read before Step 3)
    ├── health-score.md           <- full 0-100 scoring table (Step 6)
    └── security-scan.md          <- the L1/L2 checklist the script implements (Step 5)
```