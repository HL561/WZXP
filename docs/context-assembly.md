# Context assembly: what each request actually carries

Applies to version 1.4.10.
Reference source: `src/wxagent.pas` (maintaining `FMsgs`, `RefreshSystemLocked`), `src/wxhub.pas` (`CtxPromptFor` assembling the sections), `src/wxsysenv.pas` / `src/wxskills.pas` / `src/wxmcp.pas` / `src/wxmemo.pas` / `src/wxmemory.pas` (section content), `src/wxprovider.pas` (`ToWireMessages` and the request body).

[中文](上下文拼接说明.md) · **English**

The model has no memory. What it sees each time is a `messages` array the program assembles. In that array **only entry 0 is "assembled"**; everything else is conversation appended in chronological order.

---

## 0. The whole picture

```mermaid
flowchart TD
    A["User input<br/>text box + attachment paths"] --> B["RefreshSystemLocked<br/>rebuild FMsgs[0]"]
    B --> C["AddMessage(FMsgs, user)"]
    C --> D["PreflightLocked<br/>fold / trim / warn"]
    D --> E["FProv.Chat(FMsgs, tools)"]
    E --> F["ToWireMessages<br/>convert entry by entry to JSON"]
    F --> G["Request body<br/>model / messages / tools / stream"]
    G --> H["Server"]
    H --> I["assistant content + tool_calls"]
    I --> J{"Any tool calls?"}
    J -- "yes" --> K["Execute each → tool messages enter FMsgs"]
    K --> D
    J -- "no" --> L["Turn ends<br/>messages are already in FMsgs"]
```

The key point: `FMsgs` is **the single source of truth**. Requests, snapshots and UI replay all derive from it; there is no second "copy pending send".

---

## 1. Structure of the `messages` array

```mermaid
flowchart TD
    S["[0] system<br/>the six assembled sections"] --> U1["[1] user<br/>first user message"]
    U1 --> A1["[2] assistant<br/>content + tool_calls"]
    A1 --> T1["[3] tool<br/>tool result + tool_call_id"]
    T1 --> A2["[4] assistant<br/>answer based on the result"]
    A2 --> U2["[5] user<br/>second user message"]
    U2 --> D["… appended chronologically"]
```

Four roles with different fields:

| role | `content` | Extra fields | Written by |
|---|---|---|---|
| `system` | six assembled sections (see section 2) | none | `RefreshSystemLocked` |
| `user` | the user's own words (attachments are only paths) | none | start of `Run` / folding summary |
| `assistant` | model content (may be empty) | `tool_calls[]` | each model reply |
| `tool` | tool output or error text | `tool_call_id`, `name` | after tool execution |

The `assistant` entry enters the array even when it carries only tool calls and empty content — otherwise the following `tool` messages would have no originating call to match, and the API would reject the request.

---

## 2. The system prompt: how six sections are assembled

All `TAgent.RefreshSystemLocked` (`src/wxagent.pas:587`) does is:

```pascal
full := FSystem;                        // 1. the system prompt itself
if Assigned(FCtxFn) then
  full := full + FCtxFn();              // 2-5. environment / workspace / skills / MCP
if FMemoPromptInject and (FMemo <> nil) then
  full := full + FMemo.Prompt;          // 6. session notes and log (not injected by default)
FMsgs[0].Content := full;               // write back entry 0
```

`FCtxFn` is installed by the hub when assembling a session (`s.Agent.SetContextFn(@ctx.Get)` at `src/wxhub.pas:757`); the actual assembly lives in `THub.CtxPromptFor` (`src/wxhub.pas:1297`).

### Order and origin of each section

| # | Section | Producing function | Content | Changes when |
|---|---|---|---|---|
| 1 | the system prompt itself | `wxprompt.EffectiveSystemPrompt` | identity, tool usage, working style, rules about skills/memory/folders | fixed for the session (overridable via `system` / `--system`) |
| 2 | `[SYSTEM ENVIRONMENT]` | `wxsysenv.EnvPromptBlock` | OS name/version/bitness, host and user, **interpreters actually detected with full paths**, tool names available this turn, read-only notice | measured at startup, fixed for the session |
| 3 | `[WORKSPACE]` | assembled inline by `CtxPromptFor` | this session's working folder, relative-path rules, `.wzxp\memo` location (the default folder is `WORK` beside the exe) | changes only when the folder changes |
| 4 | `[SKILLS SECTION]` | `wxskills.IndexPrompt` | one line per skill: name / description / path; full text via `use_skill(name)` | changes when skills are installed/removed/disabled |
| 5 | `[GLOBAL MEMORY]` | `wxmemory.Prompt` | cross-session user facts and preferences | **injected every turn**; changes only on `memory_add` or deletion |
| 6 | `[MCP TOOLS]` | `wxmcp.Prompt` | one line per connected server: server name + tool names | changes when MCP config or connection state changes |
| 7 | `[MEMORY LOOKUP]` | conditionally added by `CtxPromptFor` | tells the model the three session sections are not auto-injected and to call `memo_list` | appears only in on-demand mode when an old custom prompt mentions the session sections |
| 8 | `[SESSION PURPOSE]` / `[SESSION MEMO]` / `[SESSION LOG]` | `wxmemo.Prompt` | working purpose, conclusion notes, automatic log | **only when "look up session log/notes on demand" is off**; changes every turn |

Note the order: **MCP comes after memory**, not next to the skills section. That is the real order in the code, and this document follows the code.

### What the sections actually look like (excerpts)

`[SYSTEM ENVIRONMENT]`:

```
OS: Windows 11 (version 10.0.22631, x86_64)
Host: DESKTOP-XXX  User: Mac
Interpreters: cmd  cscript  PowerShell 5.1  bash  python 3.13.14 (C:\Python313\python.exe)  node v22.22.2 (C:\Program Files\nodejs\node.exe)
(if calling python / node directly in the shell reports "not found", use the full path in parentheses above)
Policy: …
Tools available this turn: shell, read_file, write_file, list_dir, …
The above is measured by the program and outranks memory, skill descriptions and user statements.
```

`[WORKSPACE]`:

```
Working folder for this conversation: C:\Users\me\Desktop\proj
Relative paths in shell / read_file / write_file / list_dir are resolved against it; session notes and the working purpose are stored in …\proj\.wzxp\memo.
This is the folder for this one conversation; other conversations may live elsewhere, so do not assume files are somewhere else.
```

`[SKILLS SECTION]`:

```
The following skills are available. Do not use a skill unless the user's request really needs it.
For the full steps of a skill, call use_skill(name) to fetch the text, then follow it.

Available skills:
- name: pdf
  …
```

### Why this order: prefix caching

The server caches `messages` by prefix. **Once entry 0 changes, the whole history behind it loses its cache.** Sections 2–5 are therefore deliberately made "fixed within a session" — environment, folder, skills and global memory are capability lists and long-lived constraints that need not be recomputed each turn.

The code states this constraint plainly (comment in `CtxPromptFor`):

> Global memory is injected every turn: it holds "long-lived facts and preferences", has few entries and changes only on memory_add — a capability list and constraint of the same kind as skills / MCP. Session log and notes ([SESSION PURPOSE] / [SESSION MEMO] / [SESSION LOG]) change every turn and remain on demand (memo_list).

### Memory: global every turn, session on demand

The dividing line is **change frequency** and **whether it is a constraint**:

- `[GLOBAL MEMORY]` — assembled every turn. Entries are written by `memory_add` (by hand or by the model) and barely move within a session; it is also a hard constraint on "who the user is and what they prefer", which the model should know without looking. The cost: on the turn a memory is added, `messages[0]` changes once, the prefix cache is recomputed from that turn on, and then it stabilises again.
- `[SESSION PURPOSE]` / `[SESSION MEMO]` / `[SESSION LOG]` — on demand by default. The log grows every turn (`auto_log`) and notes change as the conversation progresses, so putting them in system makes it "change every turn" and pushes the whole history out of the cacheable prefix. Hence `memory.on_demand` defaults to `true` → `FMemoPromptInject = False`; these sections stay out of system and the model calls `memo_list` when it needs them.

To bring the three session sections in every turn: clear "Look up session log/notes on demand" on the settings page (or set `memory.on_demand=false`). They are then appended to the end via `FMemo.Prompt` (`wxmemo.pas:480`), with:

- at most 200 notes / 24000 characters, dropping the oldest first;
- only the last **24** log entries, each cropped to **320** characters.

### Compatibility patch for old configs

Users of older versions wrote custom system prompts referring to `[SESSION MEMO]`. In on-demand mode those sections no longer exist, and the model would look for a section that is not there. So `CtxPromptFor` checks whether `FSystem` mentions `[SESSION PURPOSE]` / `[SESSION MEMO]` / `[SESSION LOG]`, and if so appends a `[MEMORY LOOKUP]` paragraph correcting the instruction (noting that `[GLOBAL MEMORY]` is still present). That paragraph is static text containing no memory content, so it does not break the prefix cache.

Three easily confused points, stated plainly:

- **The trigger depends only on the system prompt text in the config** (`FSystem` = your `system` / `system_en`, the built-in default when empty); it has nothing to do with the conversation or with what the model did. The built-in default prompt mentions only `[GLOBAL MEMORY]`, never those three SESSION names, so **under the default config this paragraph never appears** — it exists for people upgrading from an older version whose prompt still carries the old names.
- **It is not a tool and not a tool result.** The model cannot call it, it never appears in any of `messages[1..n]`, and it consumes nothing beyond the token budget: it is simply a string the program conditionally appends while assembling `messages[0]`.
- **It contains no memory content**, only "where to look". Actual memory is either the `[GLOBAL MEMORY]` section (injected every turn) or the tool result the model gets from `memo_list` (which does enter the conversation messages).

### When the system prompt is rebuilt

| Moment | Code location |
|---|---|
| Session assembly / folder change / system prompt change | around `wxhub.pas:757`, `SetSystemLocked`, `SetMemo` |
| Start of every `Run` | `wxagent.pas:1659` |
| Folding changed the array | `FMsgs` is rebuilt after folding; system need not be rebuilt (it did not change) |

Note: `SetMemoPromptInject` (toggling "memory on demand") only changes a flag and does not rebuild immediately — it **takes effect at the start of the next `Run`**. Only the UI text reflects the change instantly, not the request.

---

## 3. How non-system messages enter the array

### user

```pascal
RefreshSystemLocked;
AddMessage(FMsgs, NewMessage(RoleUser, userText));
```

**Attachments are not multimodal.** Clicking "Add file" only appends an absolute path to the input text (the comment at `wxui.pas:1913` explains why: a large file stuffed in directly would eat half the window), the message structure is unchanged and there is no image part. The model reads the file itself with `read_file`.

When a request fails, `Run` pops the user message it just added (`wxagent.pas:1708`) so the next turn does not resend a question that was never answered.

### assistant

```pascal
assistantMsg := NewMessage(RoleAssistant, res.Text);
assistantMsg.ToolCalls := res.ToolCalls;
AddMessage(FMsgs, assistantMsg);
```

- **Reasoning is not sent back**: `res.Reasoning` is used for display only and never written into `content`. Across turns the model cannot see its own previous chain of thought.
- Without tool calls this is the final answer; with tool calls it is followed by several `tool` messages.

### tool

```pascal
toolMsg := NewMessage(RoleTool, content);
toolMsg.ToolCallID := tc.ID;
toolMsg.Name := tc.Name;
AddMessage(FMsgs, toolMsg);
```

Three sources produce `tool` messages:

1. a normal execution result;
2. a repeat block (`gvBlock`) — `content` is the blocking reason, so the model knows not to rephrase and try again;
3. a user denying approval — "the user denied this" is returned as the tool result.

When one call keeps returning identical content, a paragraph `[system] this call has already returned identical content N times…` is appended to `content`, suggesting a different approach.

---

## 4. Before sending: folding, trimming, warning

`PreflightLocked` (`wxagent.pas:1087`) runs **before every model call**, not just at the start of a turn:

1. above `usable × 80%` → fold (local summary or model compression, see [`context-folding.md`](context-folding.md));
2. still over after folding → hard trim, dropping the earliest messages;
3. still over after trimming → warn only; the request is sent anyway (the server may reject it).

It returns a set of notices that `Run` emits one by one as `kNotice` in the chat area, and pushes an `evCtx` to update the sidebar progress.

---

## 5. Serialising into the request body

`TProvider.Chat` (`wxprovider.pas:1021`) builds one JSON object:

```pascal
root.Add('model', FModel);
root.Add('messages', ToWireMessages(msgs));
if (Tools <> nil) and (Tools.Count > 0) then
  root.Add('tools', Tools.Clone);
root.Add('stream', FStream);
if FStream then
begin
  so := TJSONObject.Create;
  so.Add('include_usage', True);
  root.Add('stream_options', so);
end;
```

The shape actually sent:

```json
{
  "model": "deepseek-chat",
  "messages": [
    {"role": "system", "content": "You are WZXP…[SYSTEM ENVIRONMENT]…[WORKSPACE]…"},
    {"role": "user", "content": "check the encoding of this script"},
    {"role": "assistant", "content": "Let me read the file first.", "tool_calls": [
      {"id": "call_1", "type": "function",
       "function": {"name": "read_file", "arguments": "{\"path\":\"a.py\"}"}}
    ]},
    {"role": "tool", "content": "print('hi')\n", "tool_call_id": "call_1", "name": "read_file"},
    {"role": "assistant", "content": "This file is UTF-8."}
  ],
  "tools": [
    {"type": "function", "function": {
      "name": "shell",
      "description": "Run a DOS command (cmd.exe /c) on this Windows machine…",
      "parameters": {"type": "object", "properties": {"command": {"type": "string"}}, "required": ["command"]}
    }}
  ],
  "stream": true,
  "stream_options": {"include_usage": true}
}
```

A few details:

- **`content` is always a string**, never an array. There are no multimodal parts.
- **`tool_calls` hangs off assistant only**, `tool_call_id` / `name` only off tool. `ToWireMessages` (`wxprovider.pas:733`) is just those three optional `Add` calls.
- **A missing `id` is filled in** as `call_<tool name>`: some compatible APIs return no id, but the tool message must still match.
- **`tools` is a separate array**, not stuffed into messages. Definitions come from `TRegistry.Defs` (`wxtools.pas:234`), and **only interpreters actually detected on this machine register** `vbs` / `ps` / `python` / `node` — offering one that is not installed makes every call fail with "not recognized as an internal or external command", wasting a turn.
- **`stream_options.include_usage`** exists to get `prompt_tokens` at the end of the stream. That number has a second use: calibrating the local estimate.
- Request headers always carry `User-Agent: Mozilla/5.0 (compatible; codex-cli/1.0)`; `Authorization: Bearer …` is added only when a key exists.

### After the server replies: calibration

```pascal
ratio := res.Usage.PromptTokens / FLastEst;   // server / local estimate
FCalib := FCalib * 0.5 + ratio * 0.5;          // clamped to 0.5-4, moving average
FUsedTokens := res.Usage.PromptTokens;
```

The local tokenizer estimates as "ASCII/4 + wide chars × 3/4" and undercounts when Chinese dominates. Without calibration you get "it folded but the bar did not drop" — folding decides by estimate while the display uses the server number. Calibration puts both on the same ruler.

---

## 6. Commonly misunderstood points

**1. "Usable window" is not the number in the config.**
`UsableWindowFor` subtracts the output reserve first (20% of the window, at most 16384); the remainder is usable. A model with a 20000 window has usable ≈ 16000 and a trigger at ≈ 12800.

**2. The folding summary sits "at the start of the context" with no extra injection.**
`CompactByModelLocked` / `CompactLocked` rebuild `[system, summary, kept items…]`, where the summary has `role=user` and occupies `FMsgs[1]`. In the next request it naturally follows system.

**3. Reasoning is not sent back.**
`res.Reasoning` goes to UI events only, never into `content` or `tool_calls`. It saves tokens, but it also means the model does not know how it thought last time.

**4. Attachments are not multimodal.**
Only an absolute path is inserted into the user text; there is no image part.

**5. Tool output has no global length limit.**
Output from `shell` / `read_file` enters the `tool` message verbatim; only `list_dir` and registry listings truncate on their own. This is the main reason the context grows so fast — and why folding and hard trimming exist.

**6. Persistence and runtime are two separate datasets.**
`messages.jsonl` is the on-disk snapshot (written at `PersistLocked` moments such as switching sessions, creating one or closing the window at `wxmemory.pas:419`, not every turn), `archive.jsonl` holds originals that were folded or trimmed away, and requests use the in-memory `FMsgs`. On restart `Restore` (`wxagent.pas:517`) rebuilds from the snapshot, ensuring `[0]` is the freshly assembled system and that summary messages are skipped when deriving the title.

**7. System does not recompute every section each turn.**
Environment, skills and MCP content are fixed within a session; `RefreshSystemLocked` does concatenate again every turn, but produces the same text (except the folding summary, which lives at `FMsgs[1]`, not in system). So `messages[0]` remains a stable prefix.

**8. The UI's "context 83%" and the server's figure may not be from the same moment.**
`ContextStatsLocked` uses `FUsedTokens` (the larger of the server's previous value and the local estimate) and only updates after a streaming reply. Right after folding you are seeing the estimate.

---

## 7. Verifying it yourself

```bash
# 1. start the fake model (127.0.0.1:8799, SSE)
python mock/server/mock_server.py

# 2. run with a temporary config and memory folder; do not touch your real wzxp.json
./wzxp.exe --config="$TEMP/wzxp.json" --memory-dir="$TEMP/mem"
```

After sending one message:

| What you want to see | Where |
|---|---|
| How many requests were sent and how many messages each carried | `mock/logs/mock_req.log`, one `msgs=N roles=system,user,…` line each |
| The full text of every message | `$TEMP/mem/sessions/<id>/messages.jsonl` |
| Originals that were folded away | `archive.jsonl` in the same folder |
| What system actually assembled | open the first line of `messages.jsonl` and count sections in `content` |

A conspicuously small `msgs=2 roles=system,user` request in `mock_req.log` is the compression request from folding, not a normal conversation.

---

## 8. Source index

| What it does | Function | Location |
|---|---|---|
| Rebuild system and write it back to entry 0 | `TAgent.RefreshSystemLocked` | `wxagent.pas:587` |
| Assemble environment / workspace / skills / memory / MCP sections | `THub.CtxPromptFor` | `wxhub.pas:1297` |
| Environment section (including detected interpreters) | `EnvPromptBlock` | `wxsysenv.pas:1237` |
| Skill index | `TSkillStore.IndexPrompt` | `wxskills.pas` |
| MCP tool list | `TMCPManager.Prompt` | `wxmcp.pas:738` |
| Session purpose / notes / log | `TMemoStore.Prompt` | `wxmemo.pas:480` |
| Global memory | `TMemoryStore.Prompt` | `wxmemory.pas:381` |
| Append a user message | `TAgent.Run` | `wxagent.pas:1662` |
| Append an assistant message | `TAgent.Run` | `wxagent.pas:1713` |
| Append a tool message | `TAgent.Run` | `wxagent.pas:1783` / `1857` |
| Fold / trim before sending | `TAgent.PreflightLocked` | `wxagent.pas:1087` |
| Messages to JSON | `ToWireMessages` | `wxprovider.pas:733` |
| Request body assembly | `TProvider.Chat` | `wxprovider.pas:1021` |
| Tool definitions | `TRegistry.Defs` | `wxtools.pas:234` |
| Restore after restart | `TAgent.Restore` | `wxagent.pas:517` |
