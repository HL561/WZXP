# Settings reference

Applies to version 0.49.

[中文](设置项说明.md) · **English**

The Settings window has eight tabs: **Settings, Appearance and language, Tools, Skills, Memory, MCP, Schedules, Folder**. The body of this document covers every parameter on the first tab, "Settings"; the other seven tabs are summarized at the end.

Open the window from **Settings** in the left sidebar. The tabs run along the top, and **Save & apply** and **Close** are pinned to the bottom right.

---

## Three rules that apply everywhere

**1. Nothing takes effect until you press "Save & apply".**

Close the window without saving and every change is discarded — no confirmation, no warning. On success the bottom line reads "Saved and applied".

**2. An empty or zero number box means "leave this alone", not "set it to 0".**

Every number box goes through the same parser: the value is adopted only if it reads as a positive integer, otherwise it counts as not filled in. Consequently:

- To restore a default you cannot type 0; you have to type the default value back.
- Clearing a box that already had a value and saving changes nothing (the window then redraws the value currently in effect, which looks like "it did not clear").

**3. Out-of-range values are silently clamped to the boundary.**

The UI only checks "is this a positive integer"; the real bounds are enforced inside the program. Entering 99999 does not error, it is clamped to the maximum.

---

## 1. Engine and model

| UI item | Config location | Notes |
|---|---|---|
| Engine | `engine_type` | Dropdown (select only, no typing) listing every engine under `engines` |
| Balance | — | Button to the right of the engine row: identifies the provider by base URL and sends one read-only GET with this key to query the account balance; does not change config |
| Model | `engines.<name>.model` | Model name sent to the API; editable dropdown, and the **Fetch** button to the right can pull the list from the API |
| Base URL | `engines.<name>.base_url` | OpenAI-compatible base URL |
| API key | `engines.<name>.api_key_enc` | Encrypted key |
| Clear saved key | — | Ticking it and saving deletes the key |

### Engine

Each engine (`deepseek`, `openai`, `custom` …) keeps its own model, base URL, key and context window independently of the others.

**Switching the dropdown to another engine immediately swaps the three fields below to that engine's stored values:**

- Model and base URL → that engine's stored values; never configured means its built-in default (e.g. `openai` → `gpt-4o` / `https://api.openai.com/v1`).
- API key → the input is cleared and the placeholder becomes that engine's masked hint; if no key is stored it reads "(no key stored for this engine)". The plaintext is never echoed back, and saving uses the target engine's key.
- Context window → carried over if that engine has one stored, otherwise **blank** (= infer from the model name). Blank is deliberate: carrying the previous engine's 128000 over to an 8k model gets the request rejected by the server.

Switching engines is a read operation; only "Save & apply" writes to the config. Looking at another engine and closing the window changes nothing.

### Balance

The button to the right of the Engine dropdown. One click identifies the provider by the domain of the current **base URL**, sends a read-only GET with this key and shows the result in a dialog; a short label (e.g. `¥3.03`) stays next to the button and the status line at the bottom of the window carries a one-line summary.

| Provider | Query URL |
|---|---|
| DeepSeek | `https://api.deepseek.com/user/balance` |
| Xiaomi MiMo | `https://api.xiaomimimo.com/v1/platform/balance` |
| Kimi / Moonshot | `https://api.moonshot.cn/v1/users/me/balance` |
| OpenRouter | `https://openrouter.ai/api/v1/key` (falls back to `/api/v1/credits`) |
| OpenAI | `https://api.openai.com/v1/dashboard/billing/credit_grants` |
| SiliconFlow | `.../v1/user/info` |
| Other compatible gateways | Tries `/user/balance`, `/v1/user/balance`, `/v1/users/me/balance` in turn |

Google / Vertex have no balance endpoint usable with an API key; clicking says "check the console" and sends no request.

The dialog lists available balance, granted credit / vouchers, top-up / cash, frozen, available credit line, used and the limit, according to whichever fields the provider returns, followed by the `is_available` state and the actual query URL used. Yuan shows as `¥` and dollars as `$`; without a currency only the number appears. Numeric fields keep at most 6 decimals and never switch to scientific notation.

A few notes:

- **Strictly read-only**: it writes no config and consumes no conversation quota. It uses the current engine's key — the one just typed in the box first, then the stored key for that engine, then the key in the running session; switching engines never picks up the wrong key.
- The request runs on a worker thread, so a slow network does not freeze the settings window, and closing the window does not wait for it. 401 / 403 stop immediately (another path will not help); the full reason appears in the dialog and the status line.
- The balance label next to the button is cleared when you switch engines, so the previous account's number never sits on the new engine's row.
- Balance queries are **not** part of the OpenAI-compatible protocol; each provider defines its own. For an unrecognized proxy or relay domain the generic probes may all return 404 — that is normal; compare the URL in the dialog against the provider's documentation.

### Model

An editable dropdown: type a name directly, or click **Fetch** on the right to pull a list from the API and pick from it.

**Fetch** performs `GET <base URL>/models` (every OpenAI-compatible API has this endpoint) with the key currently in the box. The result is sorted by name, de-duplicated and loaded into the dropdown; any model name already in the box is not overwritten. Four models yields "4 in total" next to it; a failure shows "fetch failed" and the reason in the status line (e.g. `HTTP 401: {"error":{"message":"invalid api key"}}`).

Things worth knowing:

- The request runs on a worker thread, so a slow network does not freeze the window; closing the window does not wait for it and lets it finish.
- The base URL may end in `.../v1` or `.../v1/chat/completions`; the program falls back to `/models` either way.
- Context length is picked up as a bonus: if `/models` carries fields such as `context_length` / `context_window` / `max_model_len` / `max_input_tokens` (DeepSeek, OpenRouter, vLLM and LiteLLM all do), the label reads "N in total · M with a window" and the current model's window is filled into Context window. If the fields are absent, or that provider's `/models` returns only `id`/`object`/`owned_by` (as OpenAI proper and Xiaomi MiMo do), nothing is changed and the status line says the endpoint reports no context length and the window stays at the current value, editable by hand.
- Selecting a different model from the dropdown also fills the window from the same data — so press Fetch once and you never type a window by hand again. If a proxy rewrites the window, correct it once; the program only overwrites it when you change models.
- It only "lists"; it never picks for you and never renames your model. If a configured name is no longer offered (as when `deepseek-v4-flash` became `deepseek-flash`), the status line says the list has no such name.
- Some gateways do not implement `/models` at all (404) or want different auth headers; type the model name by hand — chatting is unaffected.

The model name is sent to the server verbatim. Common values: `deepseek-chat`, `deepseek-reasoner`, `gpt-4o`, `claude-sonnet-4-20250514`. A wrong name does not fail at save time; the 400 arrives on the next conversation.

### Base URL

Fill in the root path, **not** `/chat/completions` — the program appends it. Blank falls back to the engine's built-in default (DeepSeek uses `https://api.deepseek.com`).

### API key

A password box with three non-conflicting states:

- **Blank, "Clear" unticked** → the stored key is kept. The placeholder in the box is the mask of the current key, a hint rather than content.
- **A new value typed** → it overwrites the old one.
- **"Clear saved key" ticked** → after saving, this engine has no key.

On save the key is encrypted with Windows DPAPI into `api_key_enc`. The encryption is bound to the current Windows account: copy the config to another machine, or open it under a different account, and the ciphertext cannot be decrypted, so this engine's key is empty and the placeholder shows only `****`. You must enter it again — the program does not recover it on its own, but it also does not wipe the ciphertext, so switching back to the original account works.

> Older configs stored a plaintext `api_key`; the program reads it as-is and converts it to ciphertext on the first save.

### Clear saved key

For handing the machine to someone else, a leaked key, or switching accounts. Unticking it does nothing.

---

## 2. Default folder

The starting folder for new sessions: tool read/write paths, the `shell` working directory and where session notes are stored are all resolved against it.

The default is **`WORK` under the runtime directory** (`<exe dir>\WORK`, created on first start). Files written by the model therefore never mix with program files, and copying the whole folder to another machine takes the program and its work with it.

- **Browse** on the right opens the system folder picker.
- The path is normalized to an absolute one first (relative paths and `..` are expanded). **A failed normalization is silently ignored** — no error, no change, which looks like pressing save did nothing.
- Saving **affects only sessions that never had a folder of their own**. If you picked a folder for a session on the Folder tab, that session is unaffected.
- The current session's folder can be changed temporarily on the Folder tab; this value does not follow.
- Sessions set to "follow default" recompute against the **current** default each time instead of remembering the path recorded at save time — so changing the default (say from the exe directory to `WORK`) moves old sessions along.

---

## 3. Limits and guards

The longest section of the settings page. It implements a whole "single-turn breaker" mechanism with four guards ordered by cost:

| Guard | Watches | Parameters |
|---|---|---|
| Budget | steps / wall clock / tokens, any one exceeded stops the turn | Max steps, turn duration, token budget, turn token cap, conversation token cap |
| Repeat | the same tool with the same arguments called over and over | Same call limit |
| Stale | the same call returning identical content over and over | Same result limit |
| Abort | you press stop | (none) |

**A triggered guard does not hard-cut the turn.** The program clears the tool list and requests once more, forcing the model to answer from what it already has — so you see a notice like "blocked: xxx called N times with identical arguments" instead of the conversation simply ending.

### Max steps　`max_steps`

How many tool rounds one turn may take. Default **100**, maximum **300**.

A "step" is one complete round trip in which the model initiates a tool call. Reading a file is a step; running a command is a step. Changing one module usually takes 10–30 steps and a cross-file refactor easily runs into the hundreds, hence the default of 100. **Note that the master switch is off by default**; this and the following items only apply once "Enable limits" is ticked.

### Turn duration (seconds)　`turn_wall_seconds`

Wall-clock ceiling from the moment you ask to the end of the turn. Default **1800** (30 minutes), range **1–7200**.

This is the total time you are willing to wait, not a single-command timeout. Batch scraping, running a test suite or installing dependencies can easily exceed 10 minutes, so the default allows 30.

### Same call limit　`repeat_stop`

The same tool with the same arguments is refused once its cumulative count reaches N. Default **8**, range **2–100**.

- Detection is by fingerprint: the tool name plus a normalized hash of the argument JSON. **Different argument order or whitespace counts as the same call**, so the model cannot slip past by reformatting.
- The first `N-1` calls are allowed; blocking starts at the Nth.
- A separate "warning line" sits at `N-1` (not exposed in the UI): reaching it only reminds the model that the previous result is one message above, and execution is still allowed.

Lowering this makes the model give up probing sooner, but may also hurt legitimate polling (waiting for a build, waiting for a file).

### Same result limit　`stale_stop`

When one call returns **identical** content repeatedly, reaching this count counts as stalled. Default **6**, range **2–100**.

Typical cases: re-reading a file that never changed, re-running `git status` for the same output. The difference from the previous item: that one counts calls, this one checks whether the content is byte-identical.

### Token budget (window %)　`turn_token_percent`

The percentage of the **context window** one turn (from your question to the model's final answer) may consume. Default **80**, range **10–100**.

```
turn budget = context window × percentage ÷ 100
```

It prevents a tool loop from running away inside a single turn: reading files and running commands repeatedly until the context is blown out.

Note that this measures **cumulative spend**, not "how full the context is now": every request re-bills the whole history as prompt, so three steps accumulate two to three windows' worth. With a 50k window and an 80% budget a turn barely covers one step; a loop that stops right after warming up is normal — either enlarge the window or use the absolute cap below.

### Turn token cap　`turn_token_limit`

An **absolute value** independent of the window. Default **0** (unset), range **1000–100000000**. The UI is a dropdown: `0 / 30K / 50K / 100K / 200K / 500K / 1M / 2M`, where 0 means "unset".

| This box | Turn budget source |
|---|---|
| 0 | context window × percentage (the item above) |
| a number | **exactly that number**; the percentage no longer participates |

A chosen number is used as-is rather than taking the smaller of the two — otherwise "I raised the cap and nothing happened" becomes another unexplained trap.

- To cap a turn regardless of window size, say 30k → pick `30K`.
- A 50k window but you want the loop to finish (say it needs 150k) → pick `200K`; the percentage field is then ignored.
- To go back to percentages → pick `0` again (the key is removed from the config, so it does not reappear after a restart).

Exceeding it is still a soft landing: tools stop being offered and the model answers with what it has.

### Conversation token cap　`conv_token_cap`

The total tokens **the whole conversation** may consume. Default **50000000** (50 million), range **1000–100000000**.

In the UI this is a dropdown with six steps: 500K / 1M / 5M / 10M / 50M / 100M (1M = 1000000). The default selection is 50M.

It is a different concept from the item above — do not read it as "per-turn ceiling":

| | Watches | When exceeded | Recovery |
|---|---|---|---|
| Turn budget (percentage / turn cap) | spend within one turn | tools stop this turn, the model answers from what it has | resets automatically next turn |
| Conversation token cap | cumulative spend of the conversation | same soft landing, with the notice saying the conversation cap is reached | only by raising it in settings, or pressing "New chat" |

The "usage xx%" bar at the bottom of the sidebar divides the session's cumulative usage by this number. The percentage is shown as the real ratio and may exceed 100% (the bar itself fills up and stops). To make the percentage meaningful, set a realistic value (say 200k); a value of 100000000 means unlimited and the bar stays at 0% forever.

**Below the two bars there is a line "Cache hit xx%  hits / inputs" (English UI: `Cache hit xx%`). It needs no configuration and follows each turn's API response automatically:**

- The API really only reports how many input tokens hit the cache; the percentage is computed here. When the API reports `prompt_cache_hit_tokens` / `prompt_cache_miss_tokens` (DeepSeek) the program uses `hit / (hit + miss)`; when it reports only `cached_tokens` (OpenAI / OpenRouter) it uses `cached_tokens / prompt_tokens`. Both keep the original formula, so results match older versions. Only when a compatible gateway reports the hit count outside `prompt_tokens` and `cached_tokens > prompt_tokens` appears (for example qwen's token-plan endpoint) is the denominator extended to `prompt_tokens + cached_tokens`, avoiding a 274% reading clamped to 100%. Each turn is computed separately and then accumulated, so different APIs' accounting never mixes.
- It doubles as a cost indicator: cached input is billed at the cache rate, far below full price. A stable prefix (unchanged system prompt, tool definitions and history) is what makes hits happen; DeepSeek uses 64-token cache units, so a short prompt showing 0% is normal.
- Some APIs do not report cache fields at all (Xiaomi MiMo's `prompt_tokens_details` is `null` in practice); the right side then reads "not reported", **not 0%** — do not mistake "this provider says nothing" for "nothing was saved". To see real numbers, switch the engine on the Settings tab to one that reports caching (such as DeepSeek).
- The numbers follow the session: `session.json` stores `cache_hit` / `cache_miss` / `cached_tokens` / `cache_prompt` (the per-turn denominator accumulation) alongside `tokens`, and they survive a restart. Older sessions have no `cache_prompt`, so the per-turn denominators are gone and the line shows "not reported"; once such a session produces new turns carrying cache info, accumulation restarts from zero.

> In older versions `turn_token_cap` meant "absolute per-turn cap", with a default of ten million meaning unlimited. After upgrading, a value of exactly ten million is read as "unset" and replaced by the new default (fifty million); any other value is carried over as-is. The key is now `conv_token_cap`, so later default changes are not overridden by this migration.

### Context window　`context_window`

The maximum number of tokens this model accepts in one request. The small line beside it states how it is used: **20% (at most 16384) is reserved for the answer, the remaining 80% is history; once history reaches 80%, early messages start folding.**

The UI is a dropdown with three steps: **300K / 600K / 1M** (1M = 1000000), default 1M. When the config never wrote this key, **the effective window is also 1M** (no longer inferred as 128K / 200K from the model name — guessing small folds too early and summarises half of a long document). If the API reports a window outside the list (say 128000), the dropdown temporarily adds a "128K" entry and selects it rather than leaving the box blank.

- It fills automatically: press **Fetch** next to Model and the API-reported window is filled in (only when reported); selecting another model afterwards follows the same data. If nothing is reported, your selection stays.
- Switching engines uses the target engine's stored window, or the 1M default if it has none.
- Too small: constant folding, the model forgets things and answers off-topic.
- Too large: beyond the server's real limit and the API returns `context_length_exceeded`.

> Do not confuse "context window" with "token budget %": the former is the model's physical limit, the latter is how much this turn may burn. Both count the same tokens, but one describes capacity and the other spending.

Once window, budget and cap are filled in, the "currently in effect" line computes the actual values, for example:

```
Currently in effect: usable window 40,000 (50,000 − 10,000 reserved) / turn budget 32,000 (window 80%) / conversation cap 1,000,000 / fold model 50%
```

If the numbers do not add up, read this line first — much faster than running a turn and guessing. (It is a single-line label; with a narrow window or a 12pt font the end is clipped, so the fold part only shows "model / local + ratio" — see the two lines above for details.)

### Context fold　`fold_mode`

How early messages are removed once history reaches 80% usage. Two modes:

| Mode | Key | Behaviour |
|---|---|---|
| Local summary (default) | `local` | Truncate in place: take the first characters of each message and join them into `[history summary] … the earlier N messages were folded …`, with no extra request |
| Model compression | `model` | Do not fold yet: send the messages to be folded in one **compression request** and have the model summarise them into "goal / done / key facts / todo"; then fold exactly the "fold ratio" share **in one go**, with the summary prepended to the context of the first turn after folding |

- Model compression costs **one extra request** and a few more tokens (usage still counts toward the sidebar and the conversation cap).
- If summarisation fails (empty response, request error, you pressed stop) or the result is not shorter than the original, the program **falls back to local summary automatically** and says why in the chat area — the window still has to be protected.
- Both summary blocks are **expanded inline showing their text** (titled "▾ Summary of earlier conversation (model compression / local folding)"); no click needed. When the text is too long the wheel scrolls the whole chat area.

### Fold ratio (%)　`fold_percent`

How many messages are folded **at once** when folding triggers. Default **50**, range **20–80**; the UI offers `30 / 40 / 50 / 60 / 70`.

- At least 4 messages are kept (`ctxMinKeep`), and the cut point retreats to the start of a user message so a question-answer pair is never split.
- Too little: still above the threshold after folding, so the next turn folds again and summaries stack up.
- Too much: the context drops sharply and the model forgets; 40–50 is recommended for long tasks.
- Old configs without these two keys behave as "local summary + 50%"; they are written only when you save settings (`wzxp.json`, still `wzx.json` for old configs).

### Thinking mode　`enable_thinking`

Three states: **Default (key absent, field not sent) / on / off**. When on or off, the request body carries a top-level
`"enable_thinking": true / false`; this is the field qwen-compatible APIs take via `extra_body` in their SDKs, and a top-level field over plain HTTP. Pure reasoning models (QwQ, `-thinking` variants) cannot be turned off; the server decides.
Gateways such as vLLM that only accept `chat_template_kwargs.enable_thinking` need their own adaptation.

### Reasoning effort　`reasoning_effort`

Adds a `reasoning_effort` field to the request body. **"Default" in the UI means the field is not sent**, leaving everything to the server. `low / medium / high` are offered, and any other string the gateway understands can be typed in.
When the gateway or model does not support the parameter, it follows its own rules; the program does not downgrade or retry automatically.

### Enable limits　`guard_enabled`

The master switch, **off by default**. While off: the step ceiling behaves as 100000 (effectively unlimited), all four guards are inactive, and repeat and stale are no longer blocked — a fresh install can run long tasks without being interrupted by "step 100" or "1800 seconds reached". Tick it here to put the brakes on.

The thresholds above (100 steps / 1800 seconds / 50M) are **thresholds, not switches**: they only participate once the master switch is on.

The three items below are **per-guard disables**, meaningful only while the master switch is on:

| UI item | Config key | Effect of disabling |
|---|---|---|
| Disable budget limits | `guard_no_budget` | steps / duration / tokens unlimited, but repeat and stale guards still apply |
| Disable repeat guard | `guard_no_repeat` | one call may repeat any number of times |
| Disable stale guard | `guard_no_stale` | identical results no longer count as stalled |

Ticking all three is roughly the same as turning the master switch off, except the UI still says "limits enabled".

### Values at a glance

| UI item | Config key | Default | Valid range |
|---|---|---|---|
| Max steps | `max_steps` | 100 | 1–300 |
| Turn duration (s) | `turn_wall_seconds` | 1800 | 1–7200 |
| Same call limit | `repeat_stop` | 8 | 2–100 |
| Same result limit | `stale_stop` | 6 | 2–100 |
| Token budget (window %) | `turn_token_percent` | 80 | 10–100 |
| Turn token cap | `turn_token_limit` | 0 (unset) | 0 or 1000–100000000 |
| Conversation token cap | `conv_token_cap` | 50000000 (dropdown 50M) | 1000–100000000 |
| Context window | `engines.<name>.context_window` | 1000000 (dropdown 1M) | > 0 |
| Context fold | `fold_mode` | `local` (local summary) | `local` / `model` |
| Fold ratio (%) | `fold_percent` | 50 | 20–80 (UI offers five steps 30–70) |
| Thinking mode | `enable_thinking` | default (not sent) | `true` / `false`, supported or not is up to the gateway |
| Reasoning effort | `reasoning_effort` | default (not sent) | any string, commonly `low` / `medium` / `high` |

> All numeric items in the UI are now dropdowns (only the token ones use K/M notation):
> Max steps `20/30/40/60/80/100/150/200/300`; turn duration `300/600/900/1800/3600/5400/7200` seconds;
> same call limit `4/6/8/10/15/20/50/100`; same result limit `3/4/6/8/10/15/20/50`;
> token budget `40/50/60/70/80/90/100` %; turn token cap `0/30K/50K/100K/200K/500K/1M/2M`;
> fold ratio `30/40/50/60/70` %.
> If the config holds a value outside the steps (say 27 steps in an old config), the dropdown temporarily adds an entry to show it; changing the selection once returns to the standard list without silently rewriting that number.

---

## 4. Behaviour switches

### Stream output　`stream`

Default **on**. The model's output appears character by character as it is generated. Turning it off makes the whole answer appear at once after generation finishes, with no feedback in the meantime — long answers easily look stuck.

Only turn it off when a proxy or gateway does not support SSE streaming (requests hang, or responses come back truncated).

### Read-only mode　`read_only`

Default **off**. When on, it blocks at the **execution layer** rather than through prompting:

| Allowed (whitelist) | Rejected |
|---|---|
| `read_file`, `list_dir`, `use_skill`, `proc_list`, `reg_read`, `disk_usage`, `browser_text`, `memory_add/list`, `memo_add/list`, and MCP tools marked read-only | `shell`, `ps`, `python`, `node`, `vbs`, `write_file`, `memory_delete`, `memo_delete`, `browser_open/eval/click/shot` |

On rejection the model receives "read-only mode is on, xxx was refused (turn it off in the UI)" and either switches to a read-only tool or answers directly.

> `memory_add` / `memo_add` are writes, but they only touch this program's own memory files, so they are whitelisted — otherwise even "note this down" would be impossible in read-only mode.

Suited to "just read my code and propose a plan, do not touch my files".

### Ask before running commands or writing files　`approval.enabled`

Default **on**. Before running a **non-read-only** tool a dialog asks you, with three buttons: **Allow once / Always allow this session / Deny**.

- Read-only tools never prompt (reading files, listing folders, querying memory are harmless by nature).
- After "Always allow this session", no more dialogs appear in that session; changing an approval-related setting or opening a new session restores them.
- After "Deny" (or Esc) the model is told the user refused and usually takes another route instead of retrying blindly.

### Auto-approve　`approval.auto`

Default **off**. When on, tools run without a dialog — approval is silenced but the switch state is preserved.

Turn it on only when the current folder and task are known to be safe. Leaving it on with read-only mode off amounts to letting the model write files and run commands unattended on your machine.

---

## 5. Runtime environment

| UI item | Config key | Default |
|---|---|---|
| Check Python at startup | `deps.check_python` | on |
| Check Node.js at startup | `deps.check_node` | on |
| Check bash at startup | `deps.check_bash` | on |

- These three switches control the startup check. **When something is missing a confirmation dialog appears first**, naming what is absent, with three buttons:
  - **Let the model install**: writes an instruction into the input box and sends it — what is missing, the winget command or download page, silent install flags and how to verify are all included, and the model performs the installation and verifies it on the spot.
  - **Later**: nothing happens this time; the next start asks again.
  - **Never ask**: turns all three switches off and saves immediately (re-enable them in this table to restore).
- Only what is missing is installed: anything that already answers `--version` is not upgraded, reinstalled or have its PATH modified. Detection happens once at startup, so restart the program after installing.
- Without an API key the text stays in the input box unsent and the status bar says "enter your key and press Enter"; while another turn is running it is not interjected but queued until that turn ends.
- **The "Runtime" row** shows the detection result, e.g. `Python 3.13.9  |  Node.js v20.12.0  |  bash installed`. A `*` after a version means it was found via the registry or a common install folder rather than PATH; hover to see the source. "Not installed" means the corresponding `python` / `node` tool is not registered, so the model does not know it exists.
- On Windows bash usually comes from Git for Windows; when it is not on PATH the program looks under `SOFTWARE\GitForWindows\InstallPath` and `C:\Program Files\Git\bin`. `System32\bash.exe` (the WSL entry point) does not count.
- **Rescan** re-probes without restarting. Use it right after installing Python / Node / Git.

---

## 6. Subsystem switches

Three master switches. **The skill library is off by default; memory and MCP are on by default** (the skill library must be enabled explicitly so a fresh install does not stuff a skill list into requests before anything is configured). All three live on the **Settings tab** and take effect on "Save & apply" (the switches on their own tabs apply immediately; the two do not conflict, but are easy to confuse).

### Skills enabled　`skills.enabled`

Scans the skills in the `skills/` folder. **Off by default**; with no `skills.enabled` in the config, no skills are loaded. While off, the `use_skill` tool is absent from the turn's `tools` and the system prompt lists no skills. **To disable a single skill, do not turn this off** — use the Skills tab instead.

### Memory enabled　`memory.enabled`

The cross-session global memory under `memory/` (long-lived facts and preferences) and the `memory_*` tools. While off:

- `memory_add` / `memory_list` / `memory_delete` disappear from the request's `tools` (registration depends on `FMem.Enabled`, not on the object existing);
- the system prompt no longer has a `[GLOBAL MEMORY]` section;
- `memory/global/memory.jsonl` on disk is **left untouched, not emptied**, and everything comes back as soon as you tick it again.

It governs **global memory only**: session notes `memo_*` and the log under `memo/` keep working, and reading/writing conversation history is unrelated.

**It does not "remember automatically".** There is no mechanism that distils conversations into long-term memory: writing happens in exactly two ways — the model calls `memory_add` when it judges something worth keeping, or you type an entry in the Memory tab and press "Remember". What is written every turn automatically is the session log (`memory.auto_log`), which lands in `<workdir>/.wzxp/memo/<sid>.jsonl` and never enters global memory or `[GLOBAL MEMORY]`.

### Look up session log/notes on demand　`memory.on_demand` (default on)

The settings page reads "Look up session log/notes on demand (global memory is always injected)". **On by default**; it only decides whether the three session-level sections `[SESSION PURPOSE]` / `[SESSION MEMO]` / `[SESSION LOG]` enter `messages[0]`. The log grows every turn and the notes change as the conversation progresses, so including them would make the prompt change every turn; the model queries with `memo_list` when it needs them.

Global memory `[GLOBAL MEMORY]` **is unaffected by this switch and injected every turn**: it holds long-lived constraints such as who the user is and what they prefer, has few entries, and changes only on `memory_add` or deletion — stable content of the same kind as skills and MCP. The right way to save tokens is to trim the entries, not to stop injecting them.

**Turning it off** (`"on_demand": false`) appends the three sections to the end of the system prompt every turn (up to 200 notes / 24000 characters, the last **24** log entries cropped to **320** characters each), so the model sees the summary without querying. The cost is that the system prompt changes every turn, which largely defeats the 64-token cache prefix and visibly lowers the hit rate. `memory.auto_log` is unrelated and keeps writing the log to disk; `memo_list` accepts `kind=goal/note/log` and `limit`, so you can read just the last few entries.

If you customised `system` / `system_en` and it mentions `[SESSION MEMO]`, no manual edit is needed: on detecting these three old section names the program appends a fixed `[MEMORY LOOKUP]` note telling the model to query with `memo_list` (and that `[GLOBAL MEMORY]` is still there). That note contains no memory content and never changes, so it does not affect caching.

### MCP enabled　`mcp.enabled` (`.mcp.json`)

**Not started by default** (most fresh installs do not use MCP, and spawning subprocesses slows startup). While off, all `mcp__*` tools disappear and no MCP server is started; servers configured in `.mcp.json` still appear on the page with the status "not started", and connect only after the switch is ticked (or a restart). There is no per-server button in the UI — to disable one server, put its name in the `mcp.disabled` array in the config file.

About `env` in `.mcp.json`: those keys are **overrides, not replacements** — the program first inherits its own environment (`PATH`, `TEMP`, `SystemRoot` and the rest), then overwrites same-named keys with yours. That is why `command` can just be `node`, `python` or `npx`; conversely, do not expect writing one key in `env` to "clean out" the program's environment.

When a server fails to start, the status line on the MCP tab gives the reason with a Windows error code, e.g. `gitee: cannot start MCP server (error 87)` — 87 usually means an invalid environment block or startup argument, 2 means the exe path was not found.

---

## 7. System prompt　`system`

The text placed at the very front of every request. Good things to put there:

- role and tone ("you are my coding assistant, answer in Chinese, no pleasantries")
- output conventions ("give me a diff for code changes, do not paste whole files")
- working discipline ("read the file before changing it", "do not ask whether to proceed, just do it")

Leave it blank to use the built-in default.

**Keep it to a few hundred words.** It is sent with every request, which costs tokens and dilutes the weight of the actual task description. Another consequence of writing too much: when it conflicts with the built-in prompt, model behaviour starts to swing.

The program also appends `[SYSTEM ENVIRONMENT]` (machine information measured at startup), `[WORKSPACE]`, the skill list and the MCP tool list to the end of this message — none of which change within a session, so the prefix cache is unaffected. Session notes, the conversation log and global memory are by default **not** here (see `memory.on_demand`); query them with `memo_list` / `memory_list` when needed.

---

## 8. The other tabs

| Tab | Purpose | What you can change |
|---|---|---|
| **Appearance and language** | Four colour schemes (graphite / sandstone / porcelain / midnight, **sandstone light by default**) + font set + UI language | Clicking a swatch switches the theme and saves immediately (`ui_theme`); font set and language take effect on "Save & apply", writing `ui_font` / `ui_font_size` / `mono_font` / `chat_font_size` / `ui_lang`. Language also decides whether the system prompt uses `system` or `system_en` |
| **Tools** | Diagnostic overview, read-only | Startup info, runtime state (which limits are on, how much context is used, how many folds happened), system environment (cmd / cscript / PowerShell / bash / python / node available or not), the currently registered tool list (anything marked "read-only" still works in read-only mode) |
| **Skills** | Enable / disable individual skills, preview a skill body, install from a folder or ZIP | "Enable/disable selected" applies **immediately**, but only for this run — to disable something permanently, put the skill name in the `skills.disabled` array in the config file |
| **Memory** | Add and delete global memory entries, add and delete session notes (three lines at the top state the mechanics: global memory is injected every turn, session log/notes are on demand) | Edits save immediately; "Log every turn automatically" (`memory.auto_log`, on by default) takes effect on "Save & apply", and once off only manually written notes exist. The log keeps being written, but is not injected into the prompt by default — the model queries it with `memo_list` |
| **MCP** | Server status (ready / failed to load / not started), refresh, start all | Only these three actions; no per-server disable — put the server name in `mcp.disabled` in the config file. Tool names look like `mcp__<server>__<tool>` |
| **Schedules** | Run a prompt or a local command on a schedule; everything lands in one fixed "Scheduled tasks" conversation (**off by default**) | Add, edit and delete tasks, temporarily enable/disable, run now, and the "this turn only" switch. Stored in `<memory-root>/schedule.json` and **only active while WZXP is running** (polled every 20 seconds); no Windows scheduled task is registered. Runs in the background without switching the current conversation. See "Scheduled tasks" below |
| **Folder** | Give the current session its own folder | Affects only the current session; does not change the default folder above |

### Scheduled tasks　`schedule.json`

A small "do the work on time" scheduler. **Off by default**: unless "Schedules enabled" at the top of the tab is ticked, no task runs on schedule (tasks can still be edited and run now). **It only works while the program is running** — nothing runs when it is closed, and no Windows scheduled task is registered; on reopening only the **most recent** due task is caught up, so several runs missed while the machine was off are not all replayed (avoiding ten runs in a row on boot).

The left side of the tab lists tasks (name + frequency + state); the right side is the editor. Fields:

| Field | Notes |
|---|---|
| Name | Shown in the list; blank generates one from the frequency (e.g. "daily 09:00") |
| Type | **AI prompt**: sends the text as a user message on schedule and the model works with tools as usual; **Local command**: runs the command line directly on schedule |
| Repeat | Once / daily / weekdays (Mon–Fri) / weekly (pick days) / interval (every N minutes, counted from the last run) |
| Time | `HH:MM`, 24-hour. Not used by the interval type |
| Weekly | Appears only for "weekly", `1-7` (1 = Monday), comma separated e.g. `1,3,5` |
| Interval | Appears only for "interval", in minutes, positive integer |
| Content | Prompt text or command line, multi-line |
| Last run | Read-only, time plus success / failure reason |

Both kinds of task write **into the same fixed "Scheduled tasks" conversation** — the single entry in the sidebar, whose name is fixed (right-click rename is refused), so history stays contiguous instead of spawning a new conversation each run:

- Runs happen **on a background thread**: they do not switch the conversation you are viewing, do not occupy the main UI's busy state and do not stream into the chat area. Carry on with your work; when the run finishes the sidebar entry's timestamp and turn count update themselves.
- **Local command**: 120-second timeout by default, output truncated past 20,000 characters, stderr recorded too; the folder is that conversation's own.
- **AI prompt**: it runs that conversation's own agent, with the same tools and limits as sending a message by hand. **Without a usable API key, or when a turn is already running in that conversation** (including one you just sent), the run is skipped and **not recorded as having run** — the next 20-second tick tries again.
- **Approval is bypassed**: asking "confirm?" while nobody is watching would suspend the turn forever, so write-type tools do not prompt during that turn (manual conversations still prompt as usual).
- On failure a line `[scheduled task failed] …` is left in that conversation, so there is no need to dig through logs.

The **"prompt tasks carry only this turn (do not prepend that conversation's history)"** checkbox under the master switch controls context:

- **Unticked (default)**: on each run the model sees the whole conversation from the beginning — every earlier question, answer and tool result is in the prompt. The benefit is continuity between runs ("continue from that report last time"); the cost is context and expense growing linearly with the number of runs. A task running every 2 minutes reaches 80% of the window within half a day and then starts folding early content.
- **Ticked**: only `system + this prompt` is sent, with none of the previous runs. Suited to independent, repeated tasks such as "check free disk space and tell me" or "announce the current time" — constant context, no cross-talk, and no folding because the window never fills.
- **The record still lands in the conversation**: the question and answer are appended to the existing history, so the sidebar turn count, context usage and `messages.jsonl` remain one continuous line — the model simply could not see the earlier part during that run. Chatting in that conversation yourself (manual messages) is unaffected and still carries full context.
- Local command tasks ignore this switch (they never involve the model).
- The choice is stored as `solo` in `schedule.json` (written only when ticked, absent by default), applies immediately and survives a restart.

The **"Run now"** button really executes once for both types, taking **exactly the same path** as a scheduled trigger (prompt tasks therefore run in the background while the settings window stays usable), and the result lands in the same conversation. Below the button you get either "submitted" or the reason it did not run (e.g. "this task is disabled").

Tasks are recorded in `<memory-root>/schedule.json` (alongside `sessions/` and `global/`, i.e. the memory folder in the config). Besides the task array it holds a `session_id` — the conversation results are written to; if you deleted that conversation, the next run recreates one called "Scheduled tasks". With "this turn only" ticked there is also `"solo": true`. Deleting the file clears all tasks (the conversation itself stays); a corrupted JSON only produces a status-line message and affects nothing else.

### Interface language　`ui_lang`

The "Language" dropdown on the right of the Appearance and language tab, three options:

| Choice | Effect | Config file |
|---|---|---|
| Auto (follow system) | Chinese when the system display language is Chinese, English otherwise | no `ui_lang` (the key is removed) |
| Chinese | always Chinese | `"ui_lang": "zh"` |
| English | always English | `"ui_lang": "en"` |

It switches **the visible text**: buttons, labels, hints, menus, dialogs. Tool descriptions and anything already written into a conversation are untouched (the former are tool definitions sent to the model, the latter is data already on disk).

**The system prompt follows the language**: the Chinese version is stored in `system` and the English one in `system_en`, neither overwriting the other; an empty slot uses the built-in default for that language. At startup one is chosen by `ui_lang`, and switching language pushes it to every session's agent immediately — what you see and what the model receives are always the same text. Next to "System prompt" the settings page offers "Restore default" (fills the built-in default for the current language) and a label saying which language version you are editing; if you edit the prompt and then switch language in the same window, both drafts are kept.

How it takes effect: after "Save & apply" the **main window switches text immediately**; the settings window itself was built with the old strings and does not re-layout in place — close and reopen it for the new language (the status line says so). Closing the window normally saves once more, writing the language from the current runtime value so the old startup config cannot overwrite it.

Two more things follow the language: the five presets of the top-bar "purpose" (Chinese "通用对话" ↔ English `General chat`), and the display of the selected purpose — the stored value is the original text, mapped to the same entry through the Chinese/English table after switching, and anything unrecognised (custom) is shown as-is without rewriting the stored content.

> The Memory tab switch governs global memory only (`memory_add` / `memory_list` and the per-turn `[GLOBAL MEMORY]`). Reading and writing conversation history is unrelated: with memory off, old conversations in the sidebar still load and new ones are still saved.

> In English mode a few advanced pages (the Tools diagnostic panel, entry descriptions in the Skills / Memory / MCP lists) remain in Chinese — those are diagnostic text assembled from runtime data, not UI labels.

> The first stop when troubleshooting is the Tools tab: one line `limits steps/time/tokens/…` shows which guards are off, and `context window x / usable y / used z (n%)` shows whether the window is about to burst.

### Last selected session　`last_session`

A key maintained by the program, not a setting; there is no switch in the UI:

```json
"last_session": "20261106-150657-0363"
```

- **When written**: switching sessions in the sidebar, creating one with "+ New chat", deleting the current session (it then records the next one) — each writes once.
- **When read**: `RestoreSessions` prefers it at startup; the sidebar highlight and chat area both land on it instead of blindly jumping to the newest.
- **If it is stale**: when the directory for that ID does not exist (session deleted, another machine, old config without the key) the program falls back to "the newest one" without an error and without clearing the session list. Delete the line to return to default behaviour.
- An empty string is equivalent to absent: saving removes the key.

---

## 8.5. Advanced parameters available only in the config file

The two items below are read from `wzxp.json` only; the settings page has no input for them. Changes require a **restart**. Both follow the general numeric convention: **0 or absent means the default**, and a negative number is the only way to say "off".

### Network retry delay (seconds)　`net_retry_delay_seconds`

When a request in a conversation **fails for network reasons** (DNS resolution, connection refused, network down), wait this many seconds and resend once. Default **10**, range **0–300** (0 means the default 10).

**Two cases are retried**:
1. **No HTTP response at all** — DNS failure, connection refused, network down, TLS handshake failure (status 0).
2. **Transient 5xx** — `502` (the process behind the gateway died), `503` (temporary overload or maintenance), `504` (the gateway timed out waiting upstream). These usually clear in seconds and are where retrying helps most.

**Not retried**:
- `4xx` — 401 wrong key, 402 insufficient balance, 400 bad parameters: a hundred retries give the same answer.
- Other `5xx` (such as `500`) — usually a code problem, retrying is useless.
- Auxiliary requests such as balance queries and model listing — they have no "continue" semantics.
- Context compression and the wrap-up answer after the step limit — these are not retried either.

### Network retry count　`net_retry_times`

How many times at most. Default **3**, range **0–10** (0 means the default 3).

**To disable automatic retries, write a negative number** (e.g. `-1`) — writing `0` means the same as leaving it out, both use the default. This convention applies to every numeric item in the config file.

Once exhausted, the UI shows a red notice "N consecutive network errors: <reason>", where N is the count set here.

- While waiting to retry the UI shows a **yellow hint** (not a red error); the turn is not yet considered failed.
- Pressing "Stop" interrupts the wait immediately instead of sitting out the full delay — and it is treated as a stop, not a network error.

---

## 9. Common combinations

| Goal | How to set it |
|---|---|
| Just chat, no file access | Turn on **read-only mode**; leave approval on |
| Let it work freely without constant dialogs | Turn on **auto-approve**, make sure read-only mode is off, point the folder at the project |
| Large refactor / batch jobs | Max steps 150, turn duration 1800, token budget 90 |
| Control cost | Turn token cap 40000 (at most 40k per turn), conversation token cap 200000 |
| The model keeps re-reading the same file | Same result limit down to 3, same call limit down to 5 |
| The model keeps asking "shall I…" | Write into the system prompt: do not ask, just execute; when ambiguous pick the most reasonable option and say so |
| New key but still 401 | Tick "Clear saved key" → save → enter the new key → save again; if the config came from another machine, clear before entering |
| Nothing changed after saving | You typed 0 or left it blank — both mean "leave it"; the window redraws the effective value |

---

## 10. Troubleshooting

**The value did not change after saving?**
You typed 0 or left it blank. Both mean "leave it alone", and the window redraws the value currently in effect.

**Set max steps but it still stops after a few rounds?**
Check in order: (1) whether "Enable limits" is off (off means unlimited, nothing stops early); (2) the actual reason in the chat notice — steps exhausted, repeat blocked, or stale; (3) the turn duration defaults to 1800 seconds, and a very long task may hit that first, so raise it.

**Nothing works in read-only mode?**
By design: `shell`, `write_file`, `python` and `node` are all outside the whitelist. Turn read-only mode off to run commands.

**The conversation gets duller and starts repeating itself?**
The context window is set too small, or the model's window is small, and early messages were folded. Enlarge "Context window", or start a new conversation and put the conclusions into the system prompt.

**The sidebar "context xx%" stays high even after folding?**
The percentage is current context ÷ usable window. Folding removes history only; two fixed costs remain: the system prompt and tool definitions. If those already eat most of the window, the ratio cannot drop — what needs changing is "Context window" (fill in the model's real value, not a small one) or fewer enabled MCP servers / skills.

That percentage reflects the **prompt_tokens actually reported by the server**: the program calibrates its local estimate against it, so folding and the bar use the same ruler and the value always drops after folding. If it jumps back up afterwards, the server is usually exceeding the configured window to begin with.

**The sidebar "usage xx%" stays at 0%?**
The conversation token cap is still very large (say ten million), or the conversation really has not spent much. Set a realistic value such as 200000 to see a meaningful ratio. Usage and context fill are recomputed immediately on startup, session switch and clearing the conversation, without waiting for the next turn.

**Key errors after switching engines?**
Each engine's key is stored separately. If the switched-to engine has none, the field is left blank — fill it in once for that engine.

**Saving reports a failure?**
Usually the config file cannot be written (read-only, locked, folder permissions). The message carries the specific error; check the permissions of the folder holding `wzxp.json` (or the legacy `wzx.json`).
