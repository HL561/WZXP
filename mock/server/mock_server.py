# 假模型端点（SSE）：wzxp 调试与 check-*.sh 联调都用它，端口 8799。
# 用关键词切换行为：md_test（富文本样例）、long_test（超长正文）、
# slow_mode / slowlong（慢流，方便在流式中间操作界面）、死循环 / loop_forever（配工具）。
# 归档说明见 ../README.md。
import json
import os
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

# 请求日志落到 mock/logs/mock_req.log：脚本要 grep 它，路径必须跟本文件走，
# 不能像原件那样写死某台机器上的绝对路径。
LOG_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        os.pardir, "logs", "mock_req.log")


def sse(obj):
    return ("data: " + json.dumps(obj, ensure_ascii=False) + "\n\n").encode("utf-8")


# 排版自检用的富文本样例：关键词 md_test 触发，不走工具调用。
MD_SAMPLE = """# 排版自检

这是一段正文，含 **粗体**、`行内代码` 和 [链接](https://example.com)。
混排中文与 English words 看看折行是否正常，长单词 supercalifragilisticexpialidocious 也要能切断。

## 列表

- 第一项：检查左侧竖线与缩进
- 第二项：`wxdraw.pas` 负责分词与折行
- 第三项：超长行要在气泡内换行，不能顶出边界

> 引用块：这里应该是弱化的灰色文字。

```pascal
procedure TForm1.Button1Click(Sender: TObject);
begin
  ShowMessage('代码块要用等宽字体，底色比气泡更深');
end;
```

最后一行，确认气泡高度随内容增长。
"""


# 长回答样例：关键词 long_test 触发，用来验证「超长正文折叠 / 展开」与滚动定位。
LONG_SAMPLE = (chr(10)+chr(10)).join(
    "%d. 第 %d 段：这一段是用来把气泡撑长的正文，含 **粗体** 与 `行内代码`，"
    "长度足够越过折叠阈值，方便验证底部的「展开全文」条。" % (i, i)
    for i in range(1, 41)
)


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        try:
            req = json.loads(body.decode("utf-8"))
        except Exception:
            req = {}
        msgs = req.get("messages", [])
        stream = req.get("stream", True)
        tools = req.get("tools", []) or []
        tool_names = [t.get("function", {}).get("name", "") for t in tools]

        has_tool = bool(msgs) and msgs[-1].get("role") == "tool"
        user_text = ""
        for m in reversed(msgs):
            if m.get("role") == "user":
                user_text = m.get("content") or ""
                break
        last_tool = ""
        for m in reversed(msgs):
            if m.get("role") == "tool":
                last_tool = m.get("content") or ""
                break

        usage = {"prompt_tokens": 30, "completion_tokens": 12, "total_tokens": 42}

        # 调试用：把每轮请求的上下文结构追加到 mock/logs/mock_req.log，
        # 不依赖截图也能确认「多轮是否带上、记忆段是否注入」
        try:
            _sys = ""
            for m in msgs:
                if m.get("role") == "system":
                    _sys = m.get("content") or ""
                    break
            # 段落名必须是「独占一行」才算真的注入：系统提示正文里经常提到
            # [SESSION MEMO] / [GLOBAL MEMORY] 这些名字（说明文字、[MEMORY LOOKUP]
            # 纠正块），按子串匹配会全部误报成「已注入」。
            _lines = set(l.strip() for l in _sys.splitlines())
            _marks = [k for k in ("[SYSTEM ENVIRONMENT]", "[WORKSPACE]",
                                  "[GLOBAL MEMORY]", "[SESSION PURPOSE]",
                                  "[SESSION MEMO]", "[SESSION LOG]",
                                  "[MEMORY LOOKUP]")
                      if k in _lines]
            with open(LOG_PATH, "a", encoding="utf-8") as _f:
                _f.write("=== %s\n" % time.strftime("%H:%M:%S"))
                _f.write("msgs=%d roles=%s\n" % (
                    len(msgs), ",".join(m.get("role", "") for m in msgs)))
                _f.write("system_chars=%d sections=%s\n" % (
                    len(_sys), "|".join(_marks) if _marks else "(none)"))
                # 工具清单也记一行：关掉「启用记忆 / 启用技能库」后
                # memory_* / use_skill 应该整条从 tools 里消失
                _f.write("tools=%d %s\n" % (
                    len(tool_names), ",".join(tool_names)))
                for m in msgs:
                    if m.get("role") == "user":
                        _f.write("  user: %s\n" % (m.get("content") or "")[:60].replace(chr(10), " "))
                    elif m.get("role") == "tool":
                        _f.write("  tool(%s): %s\n" % (
                            m.get("name") or "?",
                            (m.get("content") or "")[:80].replace(chr(10), " ")))
                _f.write("last_user=%s\n" % user_text[:60].replace(chr(10), " "))
        except Exception:
            pass

        # 死循环模式：无论已经拿到多少工具结果，都坚持用同一参数调同一个工具，
        # 用来验证 Agent 的重复闸 / 停滞闸 / 软着陆是否生效。
        # 软着陆请求不带 tools（tool_names 为空），这里会自动落回正常分支。
        # 同时支持 ASCII 关键词 loop_forever，避免在 Windows 控制台传中文时被转成 GBK。
        loop_mode = ("死循环" in user_text or "loop_forever" in user_text.lower()) and bool(tool_names)

        # 慢速模式：模拟一个迟迟不返回的模型，用来验证「停止」按钮是否真的能打断这一轮
        if "slow_mode" in user_text.lower():
            time.sleep(8)

        if loop_mode:
            args_str = json.dumps({"command": "dir /b"}, ensure_ascii=False)
            tool_calls = [{"id": "call_loop", "type": "function",
                           "function": {"name": "shell", "arguments": args_str}}]
            choices_msg = {"role": "assistant", "content": "", "tool_calls": tool_calls}
            finish = "tool_calls"
        elif has_tool:
            reply = "工具已执行。输出如下：\n" + last_tool.strip()
            choices_msg = {"role": "assistant", "content": reply, "reasoning_content": ""}
            finish = "stop"
            tool_calls = None
        else:
            low = user_text.lower()
            tname, args = None, None
            # 上下文压缩请求：wzxp 的「模型压缩」折叠方式会单独发一次不带 tools 的
            # 请求，system 开头是这句。回一份固定摘要，才好验证「先汇总再折叠」。
            _sys_all = ""
            for m in msgs:
                if m.get("role") == "system":
                    _sys_all = m.get("content") or ""
                    break
            if (not tool_names) and ("对话压缩助手" in _sys_all or
                                     "You compress conversations" in _sys_all):
                # nosummary_probe：回空正文，用来验证「模型没给摘要 -> 回落本地摘要」
                if "nosummary_probe" in user_text:
                    choices_msg = {"role": "assistant", "content": "",
                                   "reasoning_content": ""}
                else:
                    choices_msg = {"role": "assistant",
                                   "content": "**目标**：验证模型压缩折叠\n"
                                              "- 已确认：mock 摘要已生成\n"
                                              "- 关键事实：这是一段被折叠的早期对话\n"
                                              "- 待办：继续原任务",
                                   "reasoning_content": ""}
                finish = "stop"
                tool_calls = None
                tname = None
            elif user_text.strip() == "__system_prompt__":
                # 调试用：把收到的 system prompt 原样回显，验证注入内容
                sysmsg = ""
                for m in msgs:
                    if m.get("role") == "system":
                        sysmsg = m.get("content") or ""
                        break
                choices_msg = {"role": "assistant", "content": sysmsg}
                finish = "stop"
                tool_calls = None
            elif "md_test" in low:
                # 调试用：回一份富文本，验证标题/粗体/列表/引用/代码块的排版
                choices_msg = {"role": "assistant", "content": MD_SAMPLE,
                               "reasoning_content": ""}
                finish = "stop"
                tool_calls = None
            elif "slowlong" in low:
                # 调试用：超长回答 + 慢速吐字，造一个持续十几秒的「任务进行中」窗口
                choices_msg = {"role": "assistant",
                               "content": LONG_SAMPLE + chr(10) + chr(10) + LONG_SAMPLE,
                               "reasoning_content": ""}
                finish = "stop"
                tool_calls = None
            elif "long_test" in low:
                # 调试用：回一份超长回答，验证长正文折叠
                choices_msg = {"role": "assistant", "content": LONG_SAMPLE,
                               "reasoning_content": ""}
                finish = "stop"
                tool_calls = None
            elif "ctx_probe" in low:
                # 调试用：回显本轮请求的上下文结构，用来验证多轮记忆与记忆注入
                sysmsg = ""
                roles = []
                userturns = []
                for m in msgs:
                    r = m.get("role", "")
                    roles.append(r)
                    if r == "system" and sysmsg == "":
                        sysmsg = m.get("content") or ""
                    if r == "user":
                        userturns.append((m.get("content") or "")[:40])
                marks = [k for k in ("[SYSTEM ENVIRONMENT]", "[WORKSPACE]",
                                     "[GLOBAL MEMORY]", "[SESSION PURPOSE]",
                                     "[SESSION MEMO]", "[SKILLS SECTION]")
                         if k in sysmsg]
                info = ["messages=%d" % len(msgs),
                        "roles=" + ",".join(roles),
                        "system_chars=%d" % len(sysmsg),
                        "sections=" + ("|".join(marks) if marks else "(none)"),
                        "userturns=%d" % len(userturns)]
                for i, t in enumerate(userturns):
                    info.append("  u%d: %s" % (i, t))
                # 顺带把 GLOBAL MEMORY / SESSION MEMO 段原文截出来
                for k in ("[GLOBAL MEMORY]", "[SESSION MEMO]"):
                    pos = sysmsg.find(k)
                    if pos >= 0:
                        seg = sysmsg[pos:pos + 300].replace(chr(10), " / ")
                        info.append(k + " => " + seg)
                choices_msg = {"role": "assistant", "content": chr(10).join(info),
                               "reasoning_content": ""}
                finish = "stop"
                tool_calls = None
            elif "memory_list_test" in low:
                # 调试用：让模型查一次全局记忆，验证 memory_list 读的是同一份文件
                # （必须排在下面「记住」分支之前：测试语里常带「记住」两个字）
                tname, args = "memory_list", {}
            elif "记住" in user_text:
                tname, args = "memory_add", {"memory": "用户叫张三，偏好中文、简洁回答"}
            elif "技能" in user_text or "skill" in low:
                tname, args = "use_skill", {"name": "file-server-guard"}
            elif "mcp" in low or "外部" in user_text:
                tname, args = "mcp__mock__echo", {"text": "mcp hello"}
            elif "vbs" in low:
                tname, args = "vbs", {"script": 'WScript.Echo "hello from VBS"'}
            elif "cwd" in low:
                # 验证「每个会话的工作目录」：cmd 的 cd 无参数时打印当前目录
                tname, args = "shell", {"command": "cd"}
            elif "powershell" in low or "ps_test" in low:
                tname, args = "ps", {"script": "Write-Output ('PS_' + (1 + 1))"}
            elif "python_test" in low:
                tname, args = "python", {"code": "import sys\nprint('PY_' + str(1 + 1))\nprint(sys.version.split()[0])"}
            elif "node_test" in low:
                tname, args = "node", {"code": "console.log('NODE_' + (3 * 14)); console.log(process.version)"}
            else:
                tname, args = "shell", {"command": "echo hello & ver"}

            if tname is None:
                pass
            else:
                # 仅当该工具真的在工具表里才发起调用（否则模型侧会报未知工具）
                if tool_names and tname not in tool_names:
                    choices_msg = {"role": "assistant",
                                   "content": "（mock）请求的工具 %s 不在可用列表中：%s"
                                              % (tname, ",".join(tool_names))}
                    finish = "stop"
                    tool_calls = None
                else:
                    args_str = json.dumps(args, ensure_ascii=False)
                    tool_calls = [{"id": "call_1", "type": "function",
                                   "function": {"name": tname, "arguments": args_str}}]
                    choices_msg = {"role": "assistant", "content": "", "tool_calls": tool_calls}
                    finish = "tool_calls"

        # ---------- 非流式：直接返回 JSON ----------
        if not stream:
            resp = {"choices": [{"message": choices_msg, "finish_reason": finish}], "usage": usage}
            data = json.dumps(resp, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return

        # ---------- 流式：SSE ----------
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()

        if tool_calls:
            tc = tool_calls[0]
            name = tc["function"]["name"]
            args_str = tc["function"]["arguments"]
            self.wfile.write(sse({"choices": [{"delta": {"tool_calls": [
                {"index": 0, "id": "call_1", "type": "function",
                 "function": {"name": name, "arguments": ""}}]}}]}))
            self.wfile.flush()
            time.sleep(0.03)
            half = len(args_str) // 2
            self.wfile.write(sse({"choices": [{"delta": {"tool_calls": [
                {"index": 0, "function": {"arguments": args_str[:half]}}]}}]}))
            self.wfile.flush()
            time.sleep(0.03)
            self.wfile.write(sse({"choices": [{"delta": {"tool_calls": [
                {"index": 0, "function": {"arguments": args_str[half:]}}]}}]}))
            self.wfile.flush()
            time.sleep(0.03)
            self.wfile.write(sse({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}))
            self.wfile.write(sse({"choices": [], "usage": usage}))
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
        else:
            reply = choices_msg.get("content") or ""
            # slowlong：每块 30ms，20k 字的回答能持续十几秒，方便在流式中间操作界面
            chunk_delay = 0.03 if "slowlong" in user_text.lower() else 0.005
            for ch in [reply[i:i + 8] for i in range(0, len(reply), 8)]:
                self.wfile.write(sse({"choices": [{"delta": {"content": ch}}]}))
                self.wfile.flush()
                time.sleep(chunk_delay)
            self.wfile.write(sse({"choices": [{"delta": {}, "finish_reason": "stop"}]}))
            self.wfile.write(sse({"choices": [], "usage": usage}))
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(b"mock ok")


if __name__ == "__main__":
    os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
    print("[mock] listening on 8799, log -> %s" % os.path.normpath(LOG_PATH), flush=True)
    HTTPServer(("127.0.0.1", 8799), H).serve_forever()
