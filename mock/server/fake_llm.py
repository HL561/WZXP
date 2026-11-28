# 假 LLM：只用于本地验证 token 预算/折叠行为，端口 18321。
# 规律：prompt_tokens = 请求体字节数 * 0.45（≈ 每个汉字 1.35 token），
# 比本地 EstimateTokens（汉字 0.75）大 1.8 倍，用来模拟「分词器和估算不在一把尺上」。
# 用法：python mock/server/fake_llm.py，然后 tokentest / modelstest / ctxlentest 连 18321。
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 18321
STATE = {"calls": 0, "last_prompt": 0}


# 各家 /models 的真实形态（字段名与嵌套都照抄，方便对照）
DEFAULT_MODELS = [
    {"id": "deepseek-chat", "object": "model"},
    {"id": "deepseek-reasoner", "object": "model"},
    {"id": "custom-7b"},
    {"name": "third-party-model"},
    {"id": "deepseek-chat"},
]

MODEL_SETS = {
    # DeepSeek：顶层 context_window / max_output_tokens
    "deepseek": [
        {"id": "deepseek-flash", "object": "model", "name": "DeepSeek-V4.1-Flash",
         "context_window": 1048576, "max_output_tokens": 393216},
        {"id": "deepseek-v4-pro", "object": "model",
         "context_window": 1048576, "max_output_tokens": 393216},
    ],
    # OpenRouter：顶层 context_length，输出上限藏在 top_provider 里
    "openrouter": [
        {"id": "google/gemini-omni-1.2-flash", "context_length": 131072,
         "top_provider": {"context_length": 131072, "max_completion_tokens": 65536}},
    ],
    # vLLM / SGLang：max_model_len，没有输出上限字段
    "vllm": [
        {"id": "qwen2.5-7b-instruct", "max_model_len": 32768},
        {"id": "no-len-model"},
    ],
    # LiteLLM 代理：元信息在 model_info 里
    "litellm": [
        {"id": "claude-sonnet", "model_info": {"max_input_tokens": 200000,
                                              "max_output_tokens": 8192}},
    ],
    # 字符串写法 + 千分位
    "str": [
        {"id": "m-128k", "context_length": "128k"},
        {"id": "m-1m", "context_window": "1M"},
        {"id": "m-comma", "max_model_len": "131,072"},
        {"id": "m-bad", "context_length": "unknown"},
        {"id": "m-huge", "context_length": 99999999999},
    ],
}


def MODELS_OF(path):
    for key, data in MODEL_SETS.items():
        if "/%s/" % key in path:
            return data
    return DEFAULT_MODELS


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n)
        STATE["calls"] += 1
        # 模拟真实分词器：汉字 0.85 token、ASCII 0.3 token，再加固定的工具定义开销。
        # 比本地 EstimateTokens（汉字 0.75 / ASCII 0.25）略贵一点点，正是线上的常见情况。
        txt = body.decode("utf-8", "replace")
        cjk = sum(1 for ch in txt if ord(ch) >= 128)
        asc = len(txt) - cjk
        prompt = int(cjk * 0.85 + asc * 0.3) + 700
        STATE["last_prompt"] = prompt
        print(f"[fake] call={STATE['calls']} bytes={len(body)} prompt_tokens={prompt}", flush=True)

        chunk = "data: " + json.dumps({
            "choices": [{"index": 0, "delta": {"content": "好的，已收到。"},
                         "finish_reason": "stop"}],
            "usage": {"prompt_tokens": prompt, "completion_tokens": 6,
                      "total_tokens": prompt + 6},
        }, ensure_ascii=False) + "\n\n"
        chunk += "data: [DONE]\n\n"
        raw = chunk.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(raw)
        self.wfile.flush()

    def do_GET(self):
        # 各路径的 /models 返回不同形态，用来验证上下文长度的多种写法。
        # /v1/models 保持原样（无上下文信息），免得影响 token 那批测试。
        p = self.path.split("?")[0].rstrip("/")
        if p.endswith("/models"):
            auth = self.headers.get("Authorization") or ""
            print(f"[fake] GET {p} auth={auth!r}", flush=True)
            if auth != "Bearer test-key":
                raw = json.dumps({"error": {"message": "invalid api key"}}).encode()
                self.send_response(401)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
            data = MODELS_OF(p)
            raw = json.dumps({"object": "list", "data": data}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        raw = json.dumps(STATE).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


print(f"[fake] listening on {PORT}", flush=True)
ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
