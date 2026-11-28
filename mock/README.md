# mock —— 调试用的假模型

**中文** · [English](README.en.md)

开发期不花真钱跑接口：两个本地假服务 + 几份对好它们的配置。`tmp/check-*.sh`、
`tmp/run.sh`、`tokentest` / `modelstest` / `ctxlentest` 都靠这里的东西跑。

```
mock/
├── server/
│   ├── mock_server.py        假模型（SSE），127.0.0.1:8799
│   └── fake_llm.py           假模型（非流式 / /models），127.0.0.1:18321
├── config/
│   ├── mock.json             基础配置：引擎 mock → :8799，无 Key
│   ├── mock_key.json         同上 + 明文 api_key=sk-test（验「有 Key 才会自动发消息」）
│   ├── broken.json           api_key_enc 故意改坏一字节（验解密失败的降级路径）
│   ├── cache_gui.json        缓存命中率的界面验证：中文、关记忆、自动审批
│   └── en_check.json         英文界面验证：ui_lang=en、关记忆、自动审批
└── logs/
    └── mock_req.log          mock_server 每轮请求的上下文摘要（自动追加）
```

## 两个服务

| 服务 | 端口 | 干什么 | 谁在用 |
|---|---:|---|---|
| `server/mock_server.py` | 8799 | 完整对话端点：SSE 流式、工具调用、长文/慢速/死循环等模式 | `tmp/check-*.sh`、`tmp/run.sh`、手工联调 |
| `server/fake_llm.py` | 18321 | 只有 `/models` 与 token 计数，专门喂「读取模型」「上下文窗口推断」 | `tokentest` / `modelstest` / `ctxlentest` |

`mock_server.py` 的行为按发过去的关键词切换：

| 关键词 | 效果 |
|---|---|
| `md_test` | 回一段富文本（标题/列表/引用/代码块），看排版 |
| `long_test` | 回 40 段长正文，看折叠与滚动定位 |
| `slow_mode` / `slowlong` | 慢速流（每块 30ms），方便在流式中间点按钮、拖滚动条 |
| `死循环` / `loop_forever` | 带工具时反复调同一个工具，验四道熔断闸 |
| `python_test` / `node_test` | 回一个 `shell` 工具调用，验审批框与执行结果 |
| 含「记住」 | 回 `memory_add` 调用，验全局记忆是否真的落盘（`<memory-dir>/global/memory.jsonl`） |
| `memory_list_test` | 回 `memory_list` 调用，验全局记忆读取；须排在「记住」判断之前，测试语里常带「记住」 |
| system 里含「对话压缩助手」/ `You compress conversations` | 上下文压缩请求（不带 tools）回一份固定摘要，验「模型压缩」折叠 |

`fake_llm.py` 的 token 数按「请求体字节 × 0.45」算，故意比本地估算大 1.8 倍，
用来模拟「分词器和估算不在一把尺上」；`/deepseek` `/openrouter` `/vllm` `/litellm` `/str`
五个路径返回五种 `/models` 形态（顶层 `context_window`、`context_length`、`max_model_len`、
`model_info`、字符串 `128k` / `1M` / 千分位）。

## 起法

```sh
# 假对话端点（大多数 check 脚本会自己起，起了再起会占端口）
python mock/server/mock_server.py

# 假 /models 端点（跑 tokentest 之前手动起）
python mock/server/fake_llm.py
```

`tmp/run.sh` 发现 8799 没在听会自动拉起 `mock_server.py`；`tmp/check-*.sh` 一律先
`taskkill` 掉旧的再起，避免拿到上一个端口上的旧进程。

## 日志

`mock_server.py` 把每轮请求的 `msgs / roles / system 里注入了哪几段（[WORKSPACE]、
[GLOBAL MEMORY]、[SESSION MEMO] …）/ user、tool 摘要` 追加到 `logs/mock_req.log`。
`tmp/check-approve.sh`、`tmp/check-autolog.sh` 直接 grep 它判断「工具调用有没有发出去」
「记忆段有没有注入」，所以**路径是相对脚本自身算的**（`../logs/mock_req.log`），
不写死某台机器的绝对路径。

## 改端口 / 加配置时

- 端口写死在 `mock_server.py` 末尾与 `fake_llm.py` 的 `PORT`，改了要同步
  `config/*.json` 里的 `base_url` 和 `tmp/*.sh` 里的 `:8799` 探测。
- 新加配置一律放 `config/`，脚本里用相对路径 `mock/config/<名字>.json`；
  项目根目录 `wzxp.json` 是真实配置，别拿来当调试配置改。
