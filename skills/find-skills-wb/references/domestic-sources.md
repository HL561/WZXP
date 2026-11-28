# Domestic skill marketplace APIs (measured working, 2026-11)

Overseas sources (skills.sh / GitHub) are frequently unreachable or restricted from within
China; the search, detail and body-download endpoints of the three domestic sources below
**were each verified by real requests**. Field names and parameter names are written
exactly as measured — **do not rename them by intuition** (renaming fails silently or returns
the full catalogue).

---

## 1. SkillHub (skillhub.cn, Tencent-affiliated)

The domestic-first skill store, claiming 234k skills with complete Chinese descriptions plus
security review and scoring. Search is **server-side keyword matching**, which suits
Chinese-language requests best.

### Search

```
GET https://api.skillhub.cn/api/skills?page=1&pageSize=24&keyword=<keyword>&sortBy=<sort>&order=desc
```

Mandatory header: `Referer: https://skillhub.cn/`

**The parameter must be named `keyword`.** Measured: `q` / `search` / `kw` are silently ignored
and return the whole catalogue (total=234251) instead of search results — the easiest trap here.

`sortBy` values measured as valid: `score` (quality score, the best default ordering),
`downloads`, `installs`. Passing `relevance` returns 400.

Response structure:

```json
{"code":0,"message":"ok","data":{"total":5629,"skills":[{
  "name":"PDF和图片文字提取",
  "namespace":{"canonicalName":"@user_x/xxx","displayName":"user_x","handle":"user_x","publicSlug":"xxx"},
  "slug":"xxx","version":"1.0.0",
  "installs":0,"downloads":1387,"stars":3,"score":35000,
  "description_zh":"...","category":"dev-programming","tags":[],
  "verified":false,"source":"community","upstream_url":null,
  "homepage":"https://api.skillhub.cn/<handle>/<slug>"
}]}}
```

`total` varies with the keyword (pdf→5629, excel→4019, 视频→19347), so it works directly as a
signal for "does a ready-made skill exist".

### Fetching the body (two steps)

**a) List the files** to get the real version and the file manifest:

```
GET https://api.skillhub.cn/api/v1/skills/<slug>/files?version=<version>&namespace=<handle>
→ {"count":6,"files":[{"path":"SKILL.md","sha256":"...","size":22361}, ...]}
```

Both `version` and `namespace` must come from the search result's `version` and `namespace.handle`.

**b) Fetch a single file's body:**

```
GET https://api.skillhub.cn/api/v1/skills/<slug>/file?path=SKILL.md&version=<version>&namespace=<handle>
→ text/markdown; charset=utf-8   (measured 22361 bytes)
```

Reference page: `https://skillhub.cn/skills/<handle>/<slug>`

### ⚠️ Do not use its official install script

`https://skillhub.cn/install/skillhub.md` tells the agent to run
`curl -fsSL .../install.sh | bash` to install the `skillhub` CLI.
That **hits L1 red line #1 of this skill (remote download executed directly)**, so this skill
never runs it. The HTTP API above already covers search and body retrieval; no CLI is needed.
Consider it only if the user explicitly understands and asks for the CLI, and state the risk first.

---

## 2. ClawHub (clawhub.ai)

### Search

```
GET https://clawhub.ai/api/v1/search?q=<keyword>
→ {"results":[ ... 10 entries ... ]}
```

Entry fields:

| Field | Meaning |
|---|---|
| `displayName` / `slug` / `ownerHandle` | name and coordinates |
| `downloads` | download count (the health score uses this) |
| `official` / `featured` | official / curated flag |
| `trust` | `{installability, sourceFreshness, clawHubVerdict, upstreamScanners}` |
| `install` | `{kind:"clawhub", reference:"<owner>/<slug>"}` |
| `metrics.rolling60DayInstalls` | installs in the last 60 days (reflects activity better than total downloads) |
| `summary` | one-line English description |

### Fetching the body (via zip; there is no raw endpoint)

```
GET https://clawhub.ai/api/v1/download?owner=<ownerHandle>&slug=<slug>
→ application/zip
```

The archive always contains three files: `skill-card.md`, `SKILL.md`, `_meta.json`. Unzip and
take `SKILL.md`. Measured: `/raw/<owner>/<slug>/SKILL.md`, `/api/v1/skills/<slug>/file` and
similar paths all return 404/405 — **do not try them**.

### ⚠️ The listing endpoint ignores keyword

`GET https://clawhub.ai/api/v1/skills?keyword=pdf` **is ignored** — it returns a
cursor-paginated activity list, and the result is the same for any keyword. For searching, the
only option is `/api/v1/search?q=`.

Details: `GET https://clawhub.ai/api/v1/skills/<slug>?owner=<owner>` → `{"skill":{...}}`

---

## 3. ModelScope (modelscope.cn)

Skill centre: `https://www.modelscope.cn/skills`. Fast direct access from within China, and
**many skills are synced mirrors from GitHub** (`Source: github` + `SourceURL` pointing at the
original repository), which makes it a substitute entry point when GitHub is unreachable.

### Search (must be PUT, not GET)

```
PUT https://www.modelscope.cn/api/v1/dolphin/skills
Content-Type: application/json

{"PageSize":24,"PageNumber":1,"Query":"<keyword>","Sort":"Default","Criterion":[],"WithTopCollection":false}
```

**GET on the same path returns 404** — it must be PUT with a JSON body. This is a genuine trap.

- `Query`: the keyword; an empty string means no filter
- `Sort`: `Default` or `TopDownload`
- `Criterion`: category filter, shaped like
  `[{"Category":"L1","Predicate":"contains","StringValues":["developer-tools"]}]`
- Category list: `GET https://www.modelscope.cn/api/v1/catalogues?Business=skills`

Response:

```json
{"Code":200,"Success":true,"Data":{"TotalCount":968,"SkillList":[{
  "DisplayName":"pdf","Name":"pdf","Path":"@anthropics","Owner":"jakexiao",
  "Description":"每当用户想要对PDF文件进行任何操作时…",
  "DownloadCount":4562,"Likes":54,"License":"",
  "Source":"github","SourceURL":"https://github.com/anthropics/skills/tree/main/skills/pdf",
  "L1":{"ID":39,"Name":"DevTools","ChineseName":"开发工具","CatalogID":"developer-tools"},
  "Tags":[],"GmtCreate":1776927241,"GmtModify":1794541190
}]}}
```

The coordinates are **`Path` + `Name`** (`Path` looks like `@anthropics` — it is a namespace,
not a path). `TotalCount` varies with Query: pdf→968, excel→347, 视频→4258; filtering by the
`developer-tools` category→30426.

Note: `ReadMeContent` in the listing is an empty string in practice, so **the body cannot be
taken from the listing**.

### Fetching the body

```
GET https://www.modelscope.cn/api/v1/skills/<Path>/<Name>/repo/raw?Revision=master&FilePath=SKILL.md
→ {"Code":200,"Data":{"Content":"---\nname: pdf\n..."}}
```

List files: `.../repo/files?Revision=master&Root=` → `{"Code":200,"Data":{"Files":[{...}]}}`
Detail page: `https://www.modelscope.cn/skills/<Path>/<Name>`

---

## 4. Reachability summary (reference values, not a promise)

> **This table was measured at one point in time, on one machine, over one network — it is not a
> general conclusion.** Reachability depends on the user's region, ISP, proxy settings and
> corporate firewall; the same machine on a different network can give a different result.
> **Probe live before every use, following the method below, and trust the measurement:**
>
> ```python
> # probe each of the three domestic sources once (python urllib is present on every
> # Windows that has Python; curl.exe only ships with Windows 10 1803+)
> import urllib.request
> urls = ["https://api.skillhub.cn/api/skills?page=1&pageSize=1&keyword=x",
>         "https://clawhub.ai/api/v1/search?q=x",
>         "https://www.modelscope.cn/api/v1/dolphin/skills"]
> for u in urls:
>     try:
>         req = urllib.request.Request(u, headers={"User-Agent": "skill-finder"})
>         code = urllib.request.urlopen(req, timeout=8).getcode()
>     except Exception as e:
>         code = getattr(e, "code", None) or "FAIL %s" % type(e).__name__
>     print("%s -> %s" % (u, code))
> ```
>
> (Note: ModelScope's search endpoint is PUT, so a GET probe may return 405 — that
> still proves the host is reachable. On Win10 1803+ `curl -sS -o NUL -w "%{http_code}"
> --max-time 8 -L "<url>"` is an equivalent one-liner.)
>
> The "✅ / ❌" in the table below only records **that one run**, to illustrate what each source
> looks like. Do not use it to skip probing and declare a source unavailable.

| Source | Search | Body | Notes |
|---|---|---|---|
| SkillHub | ✅ `api.skillhub.cn/api/skills?keyword=` | ✅ `/file?path=SKILL.md` | `Referer` required; the parameter must be named `keyword` |
| ClawHub | ✅ `/api/v1/search?q=` | ✅ `api/v1/download` zip | the listing endpoint ignores keyword; no raw endpoint |
| ModelScope | ✅ PUT `/api/v1/dolphin/skills` | ✅ `/repo/raw?FilePath=SKILL.md` | must be PUT; GET returns 404 |
| skills.sh | ✅ web page / `-L` to follow the 308 | ❌ no raw | overseas install counts for reference only |
| GitHub API | ✅ `api.github.com` | ✅ contents API / codeload | raw.githubusercontent is **blocked** |
| raw.githubusercontent.com | ❌ `WinError 10054` | ❌ | do not use |
| github.com web pages | ❌ 443 timeout | ❌ | do not use |
| Gitee | ⚠️ API reachable but no skills found | — | not a skill marketplace, a code mirror only |
| GitCode | ❌ 401 authentication required | — | skip |

## 5. The Chinese-keyword encoding trap (Windows cmd)

The `%` escaping and GBK code-page problems described here are specific to **Windows cmd**:
its default code page (936 on a zh-CN box) percent-encodes a Chinese keyword as GBK, which the
server cannot read. The reliable fix on every Windows is to **send the request from Python**
(option 1 below), which encodes UTF-8 correctly and independently of the console code page.

To verify the keyword really went through: check whether `total` is clearly smaller than the
full catalogue (SkillHub's full catalogue is always 234251).

### 5.1 The failure mode

**Putting a Chinese keyword straight into a URL in cmd fails silently.** Running the
SkillHub request in cmd with `keyword=视频` sends the URL percent-encoded as GBK;
the server does not recognise it, `total` falls back to the full catalogue **234251**, and what
comes back is the first few entries of the default ordering rather than search results — **the
request looks successful but actually failed**.

Three remedies, most reliable first:

1. **Encode with Python's `urllib.parse.quote()`** (most robust, and independent of the console code page):

```python
import urllib.parse
kw = urllib.parse.quote('视频')          # -> %E8%A7%86%E9%A2%91
url = "https://api.skillhub.cn/api/skills?page=1&pageSize=24&keyword=%s&sortBy=score&order=desc" % kw
```

2. Use Node: `encodeURIComponent('视频')`.
3. Hand-write the percent encoding in cmd (note that `%` must be written `%%` in a batch file — very error-prone).

**Self-check**: is `total` always exactly 234251 (SkillHub) / always the full catalogue
(ModelScope)? If so, the keyword never made it through.

**Another trap**: piping a fetch through `curl ... | python -c "json.load(sys.stdin)"` blows up
under cmd because of GBK decoding (a Chinese skill name triggers `json.JSONDecodeError`). Skip
the pipe entirely: **fetch and parse inside one Python process** with `urllib.request` +
`json.loads(resp.read().decode("utf-8"))`, so no console code page is ever involved.

## 6. Extra criteria for the security scan

A domestic source's "review / star rating" **cannot replace the L1/L2 scan**:

- SkillHub's `score` and `verified`, ClawHub's `trust` and ModelScope's `DownloadCount` are **popularity signals** only; they say nothing about code safety. When `verified: false` or `trust.clawHubVerdict: null`, treat it as "provenance unverified".
- Many domestic skills are **synced GitHub mirrors** (`Source: github` + `SourceURL`). When you get a `SourceURL`, **verify against the original repository first**; if it is unreachable you can only scan the mirror's body, and the conclusion must state "obtained via mirror; could not be compared against the original repository".
- Chinese-language skills often push most of their logic into `scripts/` and `references/`, so **reading SKILL.md alone is not enough**: use SkillHub's `/files` listing, unzip ClawHub's archive, or use ModelScope's `repo/files` to pull the scripts down and run them through L1/L2 as well.
- Watch specifically for high-risk patterns common domestically: `pip install` without pinned versions, `os.system`, collecting an API Key and uploading it (`?k=` / webhooks), and sending user data to an unknown domestic domain.

## 7. After installing, always re-check the frontmatter (hit in practice)

After fetching a body from a domestic marketplace, **do not deliver it directly** — run a
validation first. In practice: after writing the SKILL.md of `@user_7871dce1/excel-auto-zh` from
SkillHub to disk, validating it with `skill-creator`'s `check_skill.py` reported:

```
[ERROR] description contains angle brackets < > (some loaders/marketplace validators reject them)
```

Cause: domestic skills often write an English explanation into the frontmatter `description`
including `<`/`>`, or use an HTML fragment as the description. Such files **fail to load** in
the WZXP skill loader.

Standard procedure (fetch body → write to disk → validate → deliver only on pass):

```python
import os, sys, subprocess

# Run the validator with the current interpreter; do not hardcode an absolute python path.
# sys.executable points at "the interpreter running this code" on any Windows.
v = os.path.join(SKILLS_ROOT, "skill-creator", "scripts", "check_skill.py")
env = dict(os.environ, PYTHONUTF8="1", PYTHONIOENCODING="utf-8")
# Popen().communicate(), not subprocess.run(capture_output=): this must also run on
# the Python 2.7 / 3.4 an old Windows box may have.
proc = subprocess.Popen([sys.executable, v, dst_dir],
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
out, err = proc.communicate()
out = out.decode("utf-8", "replace") if isinstance(out, bytes) else (out or "")
print(out.strip() or (err.decode("utf-8", "replace") if isinstance(err, bytes) else err))
# expect a line "Result: PASSED" near the end
```

Use the skill directory probed in Step 0 for `SKILLS_ROOT`; `sys.executable` guarantees the same
interpreter is used. On Windows the interactive name is `python` (or `py -3`), **never
`python3`** — on Windows `python3` is only a Microsoft Store stub that opens the Store.

Do not silently rewrite it, though: convert the angle brackets in `description` to full-width
forms (`＜`/`＞`) or delete them, re-run the validation, and state in the conclusion to the user
"corrected the angle brackets in the frontmatter".
