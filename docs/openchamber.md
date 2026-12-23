# 接入 OpenChamber / OpenCode

OpenChamber 的模型列表来自 OpenCode 服务（`/api/provider`、`/api/model`）。把本地 qwen4 作为一个
`openai-compatible` provider 写进 `~/.config/opencode/opencode.json` 的 `providers` 即可。

## 配置

```json
{
  "providers": {
    "qwen4-local": {
      "name": "Qwen4 Local (Basalt)",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "http://127.0.0.1:8080/v1",
        "apiKey": "local",
        "chunkTimeout": false,
        "headerTimeout": 600000
      },
      "models": {
        "qwen4": {
          "name": "Qwen4-35B-A3B (Local 512K)",
          "capabilities": {
            "tools": true,
            "input": ["text", "image", "video"],
            "output": ["text"],
            "reasoning": { "supported": true, "effort": ["low", "high", "xhigh"] }
          },
          "limit": { "context": 524288, "output": 32768 }
        }
      }
    }
  }
}
```

要点：
- `chunkTimeout: false` + `headerTimeout: 600000`：本地模型首 token 可能很慢（长 prompt prefill 几十秒），
  不关超时会提前断开
- `limit.context` 是 OpenCode 侧限制，已同步为 524288（与服务端 `max-context` 一致）；改服务端上下文时记得同步这里
- OpenCode 会热读取配置，**不需要重启**；验证：
  - `~/.config/opencode/opencode.json` 写入后，OpenCode 的 `/api/provider` 立刻出现 `qwen4-local`
  - `/api/model` 出现 `qwen4`（capabilities、limit、reasoning variants 都正确）

## 端到端验证（OpenCode API）

OpenCode 服务有密码（进程环境 `OPENCODE_SERVER_PASSWORD`），用 Basic auth：
```bash
PW=$(cat /proc/$(pgrep -f '^OpenCode$')/environ 2>/dev/null | tr '\0' '\n' | grep ^OPENCODE_SERVER_PASSWORD= | cut -d= -f2)
curl -s -u "opencode:$PW" http://127.0.0.1:36123/api/provider   # 看到 qwen4-local
curl -s -u "opencode:$PW" http://127.0.0.1:36123/api/model      # 看到 qwen4
# 建 session → 发 prompt → 检查 tokens
SID=$(curl -s -u "opencode:$PW" -X POST http://127.0.0.1:36123/api/session \
  -H 'Content-Type: application/json' -d '{"title":"qwen4 test"}' | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["id"])')
curl -s -u "opencode:$PW" -X POST http://127.0.0.1:36123/api/session/$SID/prompt \
  -H 'Content-Type: application/json' -d '{"text":"回复数字42","model":{"providerID":"qwen4-local","modelID":"qwen4"}}'
curl -s -u "opencode:$PW" http://127.0.0.1:36123/api/session/$SID   # tokens.input/output/reasoning 非 0
```

实测返回：`tokens: {input: 10283, output: 2, reasoning: 66}`，cost 0 → 请求真的走通了本地 qwen4。

## 在 OpenChamber 里使用

模型选择器 → `Qwen4 Local (Basalt)` → `Qwen4-35B-A3B (Local 512K)`。

## Windows 侧的两个坑（Linux 复刻时参考）

1. **视频输入被 OpenCode 拦**：`openai-compatible` provider 映射为 `api: "chat-completions"`，
   而 OpenCode 服务端的视频白名单（`serve-*.mjs` 的 `wR = new Set(["generate-content","interactions"])`）
   不含它 → 视频被替换成 "this model does not support video input" 错误文本。
   修复：把 `"chat-completions"` 加入 `wR`（升级 OpenChamber 会覆盖，需重打）。
2. **长上下文压缩慢**：compaction 会把整个历史发给本地模型；`fit-max-tokens: true` 修掉 400 重试，
   `compaction.buffer` 调到 48000 让压缩更早触发。
