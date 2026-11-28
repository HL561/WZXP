# Health Score rubric (0–100, capped at 100)

Score only candidates that have **already passed the security scan**. For signals such as
install counts and stars, substitute the best source obtainable right now (the number on the
skills.sh page, **SkillHub's `downloads`/`installs`**, **ClawHub's `downloads`/`metrics.rolling60DayInstalls`**,
**ModelScope's `DownloadCount`/`Likes`**, the GitHub API's `stargazers_count`, repository
ownership). **When a value cannot be obtained, write "not obtained" and score that item 0 —
do not estimate and do not pad.**

## Bonus items (theoretical maximum 100)

| Metric | Points |
|---|---|
| Official / curated source (`anthropics`, `microsoft`, `vercel-labs`, `openai`, WB official picks; on domestic sources `verified: true` / `official: true` / enterprise-zone certification) | +25 |
| Installs: skills.sh install count, or SkillHub `downloads`, or ClawHub `downloads`, or ModelScope `DownloadCount` — take the highest: >100k **+20** / >10k **+15** / >1k **+10** / >100 **+5** / otherwise 0 | 0–20 |
| GitHub stars: >1000 **+20** / >100 **+15** / >10 **+8** / otherwise 0 | 0–20 |
| Has install instructions + usage docs/examples | +10 |
| Committed/updated within the last 90 days (`pushed_at` / ClawHub `updatedAt` / ModelScope `GmtModify` / SkillHub `updated_at`) | +10 |
| Has Chinese documentation (`description_zh`, a Chinese `Description`, or a Chinese body) | +5 |
| Passes the security scan (no L1/L2 hits, and the source is readable) | +10 |

25 + 20 + 20 + 10 + 10 + 5 + 10 = **100** — no "special weighting" is needed and it cannot overflow.

## Cross-source figures and attribution (when several marketplaces list the same skill)

One skill often appears in several marketplaces at once (the original GitHub repository + a ModelScope mirror + a SkillHub repost).

- **Take the best value currently obtainable for each metric**, but **always state in the conclusion which marketplace the number came from**: `downloads 12.1M (SkillHub)`, `★198,694 (GitHub)`, `DownloadCount 4562 (ModelScope)`.
- Do not add up the same skill's numbers across three marketplaces, and do not score it twice.
- When two marketplaces' numbers differ by orders of magnitude (GitHub stars and SkillHub downloads are not interchangeable), **use whichever better reflects actual usage and explain why**: for domestic Chinese-language skills look at SkillHub `downloads`; for international open-source skills look at GitHub stars + skills.sh installs.
- ModelScope's `DownloadCount` and a GitHub mirror's star count are **the same origin measured differently** — do not sum them.

## Deductions

| Metric | Points |
|---|---|
| Requires credentials / high privileges to run | -15 |
| No sign of any use (no installs, stars < 3, nobody mentions it) | -20 |
| L2 security-scan hits (total per class, maximum) | -10 |
| Source unreadable / unverifiable | -10 |

After summing, `clamp(0, 100)`.

## Tiers

- 🟢 **70–100**: strongly recommended
- 🟡 **40–69**: usable, manual verification advised (must carry a ⚠️ reason)
- 🔴 **< 40**: not recommended; keep out of the recommendation list

## Priority and display rules

- **An installed-skill hit** (the Step 1 local scan result): pin it to the top with ⭐ and do not score it (it is already installed; what the user wants to know is "can I use it", not a rating).
- Ordering: ⭐ installed first, then by score descending; on ties use source priority (official > high installs > other).
- **No hidden weighting**: never add fixed points because of who the author is or whether they are a "designated developer", and never hide the ordering basis from the user. The score and its key evidence (installs / stars / source) must all appear in the list so the user can verify them.
- Scoring must happen after the security scan: the scan's verdict (pass / L2 deduction / source unreadable) is an input to the score.
- A domestic source's own `score` (SkillHub's proprietary score) / `trust` / `verified` is **not converted directly into this skill's score**; it only feeds the "official/curated source" item. Do not mistake SkillHub's `score: 35000` for this skill's 0–100 score.
