# Context folding: local summary and model compression

Applies to version 1.4.10 (`fold_mode` / `fold_percent` and the "model compression" mode were added in this version; local summary has existed since 1.0).
Reference source: `src/wxcontext.pas` (thresholds, cut point, summary text), `src/wxagent.pas` (the three gates and the two folding paths), `src/wxdialogs.pas` (the two settings rows), `src/wxchatview.pas` (display of the summary block).

[中文](上下文折叠说明.md) · **English**

The longer a conversation runs, the larger the `messages` array sent to the model, until it hits the model's context window. The program has two lines of defence: first **fold early conversation into a summary** (the subject of this document), and if that still leaves the request over the window, **hard-trim** it (drop the earliest messages outright).

Folding has two sources, switched under "Settings → Context fold":

| | Local summary `local` | Model compression `model` |
|---|---|---|
| Who writes the summary | The program assembles it (first 60 characters of each message) | A request is sent first and the model writes it |
| Extra requests | 0 | 1 |
| Cost and latency | none / microseconds | billed as that request / seconds to tens of seconds |
| Shape of the summary | a table of contents (what was discussed) | minutes (goal / done / key facts / todo) |
| Can it fail | no | yes (empty reply, over window, stopped, not shorter than the original) |

Both paths **share the cut-point algorithm, the gain check, archiving and array rebuilding**; only where the summary comes from differs. This is a deliberate constraint: changing the folding mode should not fold more or less.

---

## 1. Common precondition: when folding happens

### 1.1 A gate runs before every request

`TAgent.PreflightLocked` (`src/wxagent.pas:1087`) runs **before every model call** — not just at the start of a turn. Every time the tool loop asks for a tool and calls the model again, the gate runs again. Ten tool calls in one turn therefore grow and shrink the context as it goes.

### 1.2 The relationship of three numbers

```
window  win         ← "Context window" in settings, or inferred from the model name
reserve             ← win × 20%, at most 16384 (space kept for the answer)
usable = win − reserve
trigger             ← usable × 80% (ctxFoldAt)
```

With a window of 20000 and a reserve of 4000, usable = 16000, and folding triggers at **12800**. **The "80%" is relative to usable, not to the configured window** — the most commonly miscalculated part.

### 1.3 total takes the larger of two estimates

`total = tool definitions + all messages` is a local estimate (`EstimateAllLocked`), and the program takes the larger of that and the previous turn's server-reported `prompt_tokens` (`FUsedTokens`). The local tokenizer estimates as "ASCII/4 + wide chars × 3/4", which can undercount when Chinese dominates; if the threshold undercounts too, the reading hovers just above 80% and folding never triggers. Taking the larger value is the fuse.

When no window is configured (`win <= 0`) the program only measures and returns without acting.

---

## 2. Overall flow: three gates

```mermaid
flowchart TD
    A["Before each turn / each tool call<br/>PreflightLocked"] --> B["total = tools + messages estimate<br/>vs. last turn's prompt_tokens, take larger"]
    B --> C{"Window configured?"}
    C -- "no" --> C1["Measure only, no folding<br/>FLastEst = total"]
    C -- "yes" --> D["usable = window − output reserve"]
    D --> E{"total > usable × 80%"}
    E -- "no" --> H{"total > usable"}
    E -- "yes" --> F{"fold_mode"}
    F -- "model" --> F1["CompactByModelLocked<br/>ask the model for a summary first, then fold N% at once"]
    F -- "local" --> F2["CompactLocked<br/>assemble the summary in place, fold 50%"]
    F1 -- "success" --> G["Notice: compressed N messages<br/>total = after"]
    F1 -- "failed / dropped=0" --> F3["Fall back to CompactLocked<br/>Notice: failed (reason), using local summary"]
    F2 --> G2["Notice: folded N messages<br/>total = after"]
    F3 --> G2
    G --> H
    G2 --> H
    H -- "yes" --> I["HardTrimLocked<br/>drop the earliest messages<br/>originals go to archive.jsonl"]
    H -- "no" --> J["Send normally"]
    I --> K{"Still > usable?"}
    K -- "yes" --> K1["Warn only: the server may reject this request<br/>consider a larger window or a new conversation"]
    K -- "no" --> J
    K1 --> J
```

The three gates divide the work:

1. **Folding** (triggered at 80%): preserve as much information as possible by turning early conversation into a summary.
2. **Hard trim** (only above 100%): if folding was not enough, drop the earliest messages outright — even the summary no longer fits, so something must go.
3. **Warning** (still over after trimming): the system prompt plus the latest turn already fill the budget and nothing more can be done; the program only suggests a larger window or a new conversation.

The hard-trim notice is detailed only on the first and second occurrence (`FTrimNotices`); afterwards it accumulates silently to avoid flooding every turn.

---

## 3. Local summary (`local`, the original behaviour)

### Steps

```mermaid
flowchart TD
    A["Trigger: total > usable × 80%"] --> B["Pick cut point<br/>target = usable × 50%"]
    B --> C["Accumulate tokens from the tail backwards"]
    C --> D["Stop once the sum exceeds target<br/>and ctxMinKeep=4 messages are kept"]
    D --> E["If the cut point is not a user message<br/>walk back to the nearest user message"]
    E --> F["FoldSummary assembles in place<br/>60 chars each / over 16 rounds keep the first + last 15"]
    F --> G{"after < before × 90%"}
    G -- "no" --> G1["Give up: the summary itself costs tokens<br/>saving under 10% is not worth rebuilding the array"]
    G -- "yes" --> H["Write the whole original block to archive.jsonl"]
    H --> I["Rebuild FMsgs =<br/>system, user summary, kept items…"]
    I --> J["Inc(FFoldTimes)<br/>notice: how many folded, how many tokens"]
```

### What the summary looks like

`FoldSummary` (`src/wxcontext.pas:344` onwards) lays the folded block out as:

```
[history summary] To keep the context within limits, the earlier 16 messages were folded into the points below.
The complete originals are kept in the local session archive archive.jsonl.

- user: help me fix the encoding in this script…
  assistant: first let me see whether the file is GBK or…
- user: …
```

Rules:

- each message keeps only its **first 60 characters** (`foldClip`), with an ellipsis when truncated;
- beyond 16 rounds (`maxFoldRounds`) only round 1 plus the last 15 are kept, with a line "… (N rounds omitted in between)";
- if the folded block already contains an older summary, only its body (at most 1200 characters) is merged in, without nesting headers again;
- the header format is produced solely by `FoldHeadFor(total, byModel)` and shared by both modes — otherwise `IsFoldSummary`, which recognises the prefix, and `FoldedCountOf`, which parses "the earlier N messages", would both break on differing formats.

### Characteristics

- **0 extra requests, no cost, microseconds**, and fully predictable: the same input always yields the same summary.
- Information is **lost**. It merely excerpts the beginning of each message without any abstraction — the model receives a "table of contents", not "minutes". Why plan B was finally chosen is usually not in the first 60 characters.
- The ratio is fixed at 50% (the constant `ctxFoldTarget`) and **does not read the "fold ratio" setting** (see section 9).

---

## 4. Model compression (`model`, new)

The only difference from local summary is that **the model writes the summary**. It inserts one extra request; every other step is shared.

### Steps

```mermaid
flowchart TD
    A["Trigger: total > usable × 80%<br/>fold_mode = model"] --> B["Post a notice first<br/>'this costs one extra request'"]
    B --> C["Pick cut point<br/>target = usable × fold_percent (default 50)"]
    C --> D["FoldTranscript renders numbered text<br/>at most 4000 chars per item"]
    D --> E["Request 1: compression<br/>system=compression assistant / user=transcript<br/>tools=nil, notices only"]
    E --> F{"Body non-empty?"}
    F -- "empty / error / stopped" --> R["Fall back to local summary<br/>Notice: failed (reason), using local summary"]
    F -- "has content" --> G["Over 3000 chars truncated to 3000"]
    G --> H{"after < before?"}
    H -- "no" --> R
    H -- "yes" --> I["Add header → summary<br/>originals written to archive.jsonl"]
    I --> J["Rebuild FMsgs =<br/>system, user summary, kept items…"]
    J --> K["Usage merged into FUsage, emit evUsage"]
    K --> L["Inc(FFoldTimes)<br/>emit evFold → UI inserts the summary block"]
    R --> M["CompactLocked<br/>fold the same block by local-summary rules"]
```

### The first request's payload

```
system : Conversation compression assistant. Compress the transcript below into a structured summary…
         (four blocks: goal / done / key facts / todo; only what the transcript contains;
          mark anything uncertain as "unconfirmed"; do not invent; do not say "here is the summary")
user   : [1] user: …\nassistant: … (then called tool shell)\ntool shell returned: …
         [2] user: …
tools  : none (nil, so it cannot call tools)
```

`FoldTranscript` numbers the rounds and keeps only **the tool name plus the first 4000 characters** of a tool result (`foldMsgClip`). A tool output tens of thousands of characters long would otherwise blow the window before compression even starts.

The streaming callback `SilentEmit` **lets notices through only**; body and reasoning are discarded — otherwise the summary text would stream into the assistant bubble currently on screen.

### Three checks and the fallback

After the reply arrives:

| Check | If it fails |
|---|---|
| Body non-empty | Fall back to local summary, notice "the model returned no summary" |
| At most 3000 characters (`foldSummaryMax`) | Truncate to 3000 and continue |
| `after < before` (genuinely shorter) | Fall back to local summary, notice "not shorter than the original" |

Pressing "Stop" during compression, a request error or an invalid cut point also falls back. **The window must still be protected**, so refusal by the model never lets the request overrun.

The fallback still goes through `CompactLocked` and folds **the same block** (the cut-point algorithm is shared); only the summary is assembled locally, and the notice carries the reason:

> Model compression failed (the model returned no summary); using a local summary instead: the earliest 16 messages were folded into a summary (about 15292 → 8054 tokens), originals still kept in the local archive.jsonl.

### Where the summary lands

On success the array is:

```
FMsgs[0] = system (unchanged)
FMsgs[1] = user  [history summary] To keep the context within limits, the earlier 16 messages were folded into the points below.
                 (prepared by model compression) The complete originals are kept in the local session archive archive.jsonl.
                 Goal: … / Done: … / Key facts: … / Todo: …
FMsgs[2..] = the few most recent kept messages
```

The summary has the `user` role and sits at `FMsgs[1]`, so **in the next request it comes right after system** — that is how "the summary is prepended to the first turn after folding" is implemented, with no extra injection logic.

### Characteristics

- **High fidelity**: it preserves "why it was decided this way" and "which pitfalls were hit", which a local summary cannot.
- **Costs one more request in money and time**, and that request occupies the prompt itself: in the extreme (16 messages at 4000 characters each) the compression request is about 50–60k tokens, so **a small-window model may exceed the window on the compression request itself** and then fall back — one request wasted.
- **Wording is not guaranteed to be consistent**; it occasionally disobeys (missing blocks, pleasantries), which is why the header and length are enforced by the program.
- **Usage is not lost**: that request's prompt / completion / total / cache hits merge into `FUsage` and emit `evUsage`, so the sidebar numbers and the conversation cap stay consistent.
- **Nested accumulation**: if the folded block already contains an older summary, `FoldedCount` includes its N too (`totalMsg = this round's count + the old summary's N − 1`), so the sidebar total never shrinks.

---

## 5. Cut-point algorithm (shared)

One diagram explains "which messages get folded":

```mermaid
flowchart LR
    A["usable × ratio<br/>target"] --> B["Accumulate tokens from the last message backwards"]
    B --> C{"Sum > target<br/>and at least 4 kept"}
    C -- "no" --> B
    C -- "yes" --> D["Cut point = current position"]
    D --> E{"Is it a user message?"}
    E -- "no" --> F["Walk back to the nearest user message"]
    E -- "yes" --> G["Settle"]
    F --> G
    G --> H["Fold: first message ~ one before the cut<br/>Keep: cut ~ last message"]
```

Why it must retreat to a user message: the fold boundary has to fall at the start of a "round" so the model sees a complete conversation. Cutting inside an assistant message leaves the kept first message as an assistant reply with no matching question.

Ratios: local summary is fixed at 50% (`ctxFoldTarget`); model compression reads `fold_percent` (default 50, clamped to 20–80, with five steps 30/40/50/60/70 in the settings page).

---

## 6. Comparison and choice

| | Local summary | Model compression |
|---|---|---|
| Extra requests | 0 | 1 (may fail) |
| Latency | microseconds | one model round trip (seconds to tens of seconds) |
| Cost | 0 | billed as the compression request's tokens |
| Shape | a 60-character-per-message table of contents | structured minutes (goal / done / key facts / todo) |
| Fidelity | low, only "what was discussed" | high, preserves "why it was decided" |
| Predictability | fully deterministic | wording differs each time, occasionally disobeys |
| How much is folded | fixed 50% | 20–80% per settings |
| Failure handling | — | fall back to local summary + reason in the notice |
| Prefix cache | folded once, system unchanged afterwards | same (the summary also sits at `FMsgs[1]`) |

How to choose:

- **Long conversations, heavy tool output, plans revised repeatedly**: model compression. What gets lost is exactly "why the plan changed", which a local summary cannot keep.
- **Just a long chat with repetitive content**: local summary is cheaper — the tokens saved by one fold may be less than the compression request costs.
- **Window below 32K**: prefer local summary; the compression request alone easily fills the window.
- **Unstable network / per-call billing**: local summary, since a failed compression request is money wasted.

---

## 7. Configuration and switches

### Settings page

On the Settings tab, two rows follow "Context window":

| UI item | Config key | Values |
|---|---|---|
| Context fold | `fold_mode` | `Local summary` / `Model compression`, local summary by default |
| Fold ratio (%) | `fold_percent` | 30 / 40 / 50 / 60 / 70, default 50 |

The notes on the right read:

> Model compression: the model summarizes the early messages first, then folds in one go (costs one extra request)

> How many messages are folded at once when triggered; the summary is prepended to the context of the first turn after folding

The "currently in effect: …" line at the bottom ends with a conclusion such as:

```
Currently in effect: usable window 50,000 (window 60,000 − 10,000 reserved) / fold model compression 60%
```

**It only takes effect once saved**, as with every other setting.

### Persistence policy

Both keys follow "write only when set": an empty `fold_mode` and a zero `fold_percent` are not written and are read back as `local` + `50`. An upgraded old config therefore does not gain two lines for nothing; they appear only after you actually change the folding mode.

### Delivery at runtime

`THub.AttachSessionLocked` calls `s.Agent.SetFoldPolicy(FCfg.FoldMode, FCfg.FoldPct)` when assembling a session; on saving settings, `THub.Apply` broadcasts once to **every session** when these two change.

`SetFoldPolicy` uses `TryEnter` rather than `Enter`: the whole `Run` holds `FMu`, so writing a setting must not block. If the lock is unavailable the values go into pending slots (`FPendFoldSet` / `FPendFoldMode` / `FPendFoldPct`) and are merged by `ConsumePending` on the next turn or step. The same rule applies to changing the window size and the thinking mode, keeping the worker and UI threads from waiting on each other.

---

## 8. Display: summaries expand inline

When folding happens the worker thread emits `evFold` (`Ev.Text` is the whole summary); the main form's `HandleEvent` turns it into `FChat.AddFoldBlock(title, body)` and appends a `bkFold` block to the chat area.

- **Expanded by default** (`b.Collapsed := False`): the point is to see what the model kept, not to have one more thing to click. Long content still scrolls inside the block.
- Reopening a session goes through the same rule in `RenderHistory`, so summaries expand directly instead of first showing thousands of characters of raw `[history summary]` text.
- The old title-only `AddFold` API has been removed (it had no callers).

---

## 9. Caveats and known inconsistencies

**1. "Fold ratio" currently applies to model compression only.**
Local summary always uses the constant `ctxFoldTarget = 50`; `CompactLocked` never reads `fold_percent`. The settings note says "how many messages are folded at once when triggered" without distinguishing modes — picking local summary and then changing the ratio has no effect. Unifying it only needs the target in `CompactLocked` changed to `usable * SanitizeFoldPct(FFoldPct) div 100`, but that would change behaviour for existing users after an upgrade (from a fixed 50% to, say, 60%), so it has been left alone.

**2. Small window + large transcript = the compression request itself overflows.**
Folding 16 messages at 4000 characters each makes the compression request about 50–60k tokens. Models with windows below 32K should use local summary.

**3. The summary length limit is 3000 characters, header included.**
`foldSummaryMax` truncates the model's body; the header is added on top. A very verbose model gets cut off, possibly mid-sentence.

**4. Compression request tokens count toward session usage.**
The sidebar token statistics therefore jump once more, which is correct — the money was really spent. The conversation cap budget is consumed a little by it too.

**5. Folding happens before a request, never mid-stream.**
Nothing folds inside a turn while the model is answering, however long the output already is. The granularity of folding is the request.

---

## 10. How to investigate

| What you want to see | How |
|---|---|
| Which messages this request actually carried | `memory/sessions/<id>/messages.jsonl` (on-disk snapshot) |
| The originals of folded messages | `memory/sessions/<id>/archive.jsonl` (every folded or trimmed original) |
| Token counts before and after folding | the notice in the chat area, or the fold count in the sidebar |
| Whether the summary block lays out correctly | start with `WXD_DUMP=1` to write chat-area data to `wxdump.txt` and look at `kind=6 Y= H= len=` — an `H` clearly above 24 means the body was laid out |
| How many requests were sent, in what order | run `mock/server/mock_server.py`; `mock/logs/mock_req.log` has one `msgs=N roles=system,user,…` line per request |

The compression request is recognisable in the mock log by `msgs=2 roles=system,user` (no tools), much smaller than a normal conversation's `msgs=`, and appearing one line before the folding request. Identify it by "conversation compression assistant" in the system message. Including the keyword `nosummary_probe` makes it return an empty body, to exercise the fallback path.

---

## 11. Constant reference

| Constant | Value | Meaning |
|---|---|---|
| `ctxFoldAt` | 80 | Percentage of usable at which folding triggers |
| `ctxFoldTarget` | 50 | Ratio folded by local summary (fixed) |
| `ctxFoldPctDef` | 50 | Default ratio for model compression |
| `ctxFoldPctMin` / `Max` | 20 / 80 | Clamp range for the ratio |
| `ctxMinKeep` | 4 | Minimum messages kept |
| `ctxFoldMinGain` | 10 | Do not fold if less than 10% is saved |
| `ctxReservePct` / `Max` | 20 / 16384 | Output reserve: 20% of the window, at most 16384 |
| `maxFoldRounds` | 16 | Maximum rounds kept by local summary (first + last 15) |
| `foldClip` | 60 | Characters kept per message by local summary |
| `foldMsgClip` | 4000 | Characters per item when building the compression transcript |
| `foldSummaryMax` | 3000 | Maximum characters of a model summary |
| `foldSummaryHead` | `[history summary]` | Prefix of the summary message, used for recognition and counting |
