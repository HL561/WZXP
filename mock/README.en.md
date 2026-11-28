# mock — fake models for debugging

Run the API during development without spending real money: two local fake services plus configs already pointed at them. `tmp/check-*.sh`, `tmp/run.sh`, `tokentest`, `modelstest` and `ctxlentest` all rely on what is here.

[中文](README.md) · **English**

```
mock/
├── server/
│   ├── mock_server.py        fake model (SSE), 127.0.0.1:8799
│   └── fake_llm.py           fake model (non-streaming / /models), 127.0.0.1:18321
├── config/
│   ├── mock.json             base config: engine mock → :8799, no key
│   ├── mock_key.json         same + plaintext api_key=sk-test (checks "auto-send only with a key")
│   ├── broken.json           api_key_enc deliberately corrupted by one byte (decryption fallback)
│   ├── cache_gui.json        cache-hit display check: Chinese, memory off, auto-approve
│   └── en_check.json         English UI check: ui_lang=en, memory off, auto-approve
└── logs/
    └── mock_req.log          per-request context summary from mock_server (appended automatically)
```

## The two services

| Service | Port | What it does | Used by |
|---|---:|---|---|
| `server/mock_server.py` | 8799 | Full chat endpoint: SSE streaming, tool calls, long/slow/infinite-loop modes | `tmp/check-*.sh`, `tmp/run.sh`, manual debugging |
| `server/fake_llm.py` | 18321 | Only `/models` and token counting, feeding "fetch models" and "infer context window" | `tokentest` / `modelstest` / `ctxlentest` |

`mock_server.py` switches behaviour on keywords in the request:

| Keyword | Effect |
|---|---|
| `md_test` | Returns rich text (headings/lists/quotes/code blocks) to check layout |
| `long_test` | Returns 40 long paragraphs to check folding and scroll positioning |
| `slow_mode` / `slowlong` | Slow stream (30 ms per chunk) so you can click buttons and drag scrollbars mid-stream |
| `死循环` / `loop_forever` | Repeatedly calls the same tool when tools are offered, exercising the four guards |
| `python_test` / `node_test` | Returns a `shell` tool call, checking the approval dialog and execution result |
| contains `记住` | Returns a `memory_add` call, checking whether global memory really lands on disk (`<memory-dir>/global/memory.jsonl`) |
| `memory_list_test` | Returns a `memory_list` call, checking global memory reads; must be checked before the "remember" branch, since test phrases often contain `记住` |
| system contains `对话压缩助手` / `You compress conversations` | Returns a fixed summary for a context-compression request (no tools), checking "model compression" folding |

`fake_llm.py` computes tokens as "request body bytes × 0.45", deliberately 1.8× the local estimate, to simulate "tokenizer and estimate are not on the same ruler". The paths `/deepseek`, `/openrouter`, `/vllm`, `/litellm` and `/str` return five shapes of `/models` (top-level `context_window`, `context_length`, `max_model_len`, `model_info`, and string forms `128k` / `1M` / thousands-separated).

## Starting them

```sh
# fake chat endpoint (most check scripts start it themselves; starting twice occupies the port)
python mock/server/mock_server.py

# fake /models endpoint (start by hand before running tokentest)
python mock/server/fake_llm.py
```

`tmp/run.sh` starts `mock_server.py` automatically when nothing is listening on 8799; `tmp/check-*.sh` always `taskkill`s the old process first, so a stale process on the port is never reused.

## Logs

`mock_server.py` appends each request's `msgs / roles / which sections were injected into system ([WORKSPACE], [GLOBAL MEMORY], [SESSION MEMO] …) / user and tool summary` to `logs/mock_req.log`. `tmp/check-approve.sh` and `tmp/check-autolog.sh` grep it to decide "was the tool call sent" and "was the memory section injected", so **the path is resolved relative to the script** (`../logs/mock_req.log`) rather than hard-coded to one machine.

## Changing ports / adding configs

- Ports are hard-coded at the end of `mock_server.py` and in `PORT` in `fake_llm.py`; changing them means updating `base_url` in `config/*.json` and the `:8799` probes in `tmp/*.sh` too.
- New configs go in `config/` and are referenced as `mock/config/<name>.json`; `wzxp.json` at the project root is the real config — do not use it as a debug config.

> The `tmp/` scripts mentioned above are development-only files on the author's machine and are not part of this repository. Everything under `mock/server/` and `mock/config/` is.
