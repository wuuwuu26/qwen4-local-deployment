# Linux（Ubuntu 26.04）侧调试过程分析（2026-12-23）

环境：RTX 4070 Laptop 8GB / **14GB RAM**（`free` total 15.5GB）/ Ubuntu 26.04 / 驱动 620.73.04 / CUDA UMD 13.5。
目标：把 Windows 上跑通的 Qwen4-35B-A3B（Basalt-Ada）复刻到 Ubuntu，并把专家全部放进显存+内存。

---

## 1. 引擎与服务环境

```bash
# 1. 下载 Linux 预编译包（官方 release）
curl -L -o basalt-v0.10.0-ada.2-linux-x64.tar.gz \
  https://github.com/KurrynDev13/Basalt-Ada/releases/download/v0.10.0-ada.2/basalt-v0.10.0-ada.2-linux-x64.tar.gz
tar xzf basalt-v0.10.0-ada.2-linux-x64.tar.gz

# 2. cuBLAS 缺失
$ basalt doctor
error: cuBLAS 13 did not load (libcublasLt.so.13: cannot open shared object file)
# 本机没有系统 CUDA toolkit，但 infer conda 环境里有 CUDA 13 库：
export LD_LIBRARY_PATH=~/miniconda3/envs/infer/lib/python3.12/site-packages/nvidia/cu13/lib
# 再试 → "cuBLAS 13.1.1 (.../libcublas.so.13)" 通过

# 3. Python 依赖（doctor 要求严格匹配 uv.lock）
curl -LsSf https://astral.sh/uv/install.sh | sh
cd basalt-v0.10.0-ada.2-linux-x64 && uv sync   # 建 .venv（CPython 3.14）+ 9 个锁定包

# 4. 模型复用（本机带宽 1-2MB/s，重下 28G 要 8 小时 → 直接从 Windows 盘复制）
cp /run/media/dwyane/Windows/Users/25227/Documents/qwen4/models/* ~/qwen/models/
cp /run/media/dwyane/Windows/Users/25227/Documents/qwen4/basalt_config.json ~/qwen/

# 5. doctor → no problems found，启动
nohup ~/qwen/start-basalt.sh > ~/qwen/logs/server.log 2>&1 &
```

`start-basalt.sh` 要点：设置 `LD_LIBRARY_PATH`（cuBLAS）和 `PATH`（uv），`cd` 到 `~/qwen` 再 `serve --config`。

## 2. 初始状态（从 Windows 照搬配置）

```
[server] placed   ram 0.9GiB
[server] placed   cuda0 6.3GiB
[server] warning: 6324 experts on SSD (7.0 GiB) · free 7.0 GiB RAM
[server] loaded   7.2GiB 13.7s  cuda0=6.3GiB ram=0.9GiB
```
→ 6324 个专家在 SSD，实测 62 t/s。

## 3. 专家驻留优化（SSD 7.0 GiB → 0）

**背景**：模型权重 13.3 GiB。显存 8GB 放不下全部 → 引擎把专家分层：
显存（GPU cache）→ 内存（page-locked RAM）→ SSD（mmap 文件映射）。

**引擎启动时按 free RAM 算「RAM 专家区」**，公式涉及几个参数。逐项实测：

| 配置 | `ram floor` | RAM 专家 | SSD 专家 | 速度 |
|---|---|---|---|---|
| 原配置（`ram-reserve-mib 1024`, `mmap-experts true`, `vision dynamic`） | 4.1 file cache | 0.9 GiB | **6324 个 / 7.0 GiB** | 62 t/s |
| `ram-reserve-mib 0` + `mmap-experts false` + `resident-budget-gib 7` | 1.0 file cache | 6.0 GiB | 1634–1768 个 / ~1.8 GiB | 76–84 t/s |
| 再加 `vision: off` | **0.0 file cache** | 8.0 GiB | **0 个** | 72–88 t/s |
| 加 `vision-cache-mib: 16`（保留 `vision: dynamic`） | **0.0 file cache** | 7.8 GiB | **0 个** | 69–87 t/s |

**关键根因**：

1. **`ram-reserve-mib` 会联动 file-cache 下限**。原 `ram-reserve 1024` 时引擎报
   `ram floor 5.2 GiB (4.1 file cache)`，把可用空间吃光，RAM 专家区 = 0.9 GiB。
   降到 0 后 overhead 从 5.2 GiB 降到 ~1.0 GiB，6.0 GiB 专家进内存。
   （中间值如 512 仍有 3.4 GiB file cache，收益很小 → 要么 0 要么 1024）
2. **`vision: off` 是让 file cache 下限归零的决定性开关**（floor 0.2 GiB / 0.0 file cache）。
   但代价是失去图片/视频输入。
3. **`vision-cache-mib` 修正（2026-12-24 实测）**：当初在 `ram-reserve-mib 1024` 下把
   `vision-cache-mib` 从 1024 调到 16 才拿到 0 SSD；但 `ram-reserve-mib 0` 之后 file-cache floor 已为 0，
   **16 / 256 / 1024 实测都是 `0.0 file cache`、`0.0 experts on SSD`、8.1–8.2 GiB RAM**。
   它是**磁盘缓存**预算（SVE1 编码 embedding），不是内存/显存开关 → 用回默认 **1024**。
   图片实测：新图 ~190ms 编码（首图 1.1–1.2s 加载编码器 864 MiB），重复图 media_ms 0.5ms（缓存命中）。
   图片识别：白底红圆 → 正确描述「红色圆形」，86.7 t/s。
   **首图编码器加载无法优化**：`vision: 0`（sidecar 常驻）能把首图 media_ms 从 1211ms 降到 94ms，
   但显存 6.7→5.0 GiB、796 专家回 SSD、ceiling 361472（<512K），代价太大 → 保持 `dynamic`。
4. 其它：`vram-reserve-mib 128`（Linux 最小值）→ 显存多让 0.3 GiB；
   `resident-budget-gib 8`、`resident-experts true`、`mmap-experts false`、`resident-cpu-experts true`。

**最终启动日志**：
```
[server] ram      floor 0.2 GiB (0.0 file cache) of 7.2 GiB free, 0.0 GiB experts on SSD
[server] placed   ram 7.8GiB 2.6s
[server] placed   cuda0 6.6GiB 3.1s
[server] loaded   14.4GiB 18.0s  cuda0=6.6GiB ram=7.8GiB
[server] weights  loaded, ctx=200000 images=on
```

**代价**：`ram-reserve-mib 0` 关闭 RAM guard（`RAM guard off: low RAM can stop the engine or the machine`），
内存 available ~2.5 GiB；`vision-cache-mib` 已用回默认 1024（磁盘缓存预算，不占内存），重复图直接命中（media_ms 0.5ms）。

## 4. 512K 上下文

**直接改 `max-context 524288`**（`kv-resident` 还是 20480）：
```
[server] placed   ram 2.6GiB
[server] placed   cuda0 6.6GiB
[server] warning: 4477 experts on SSD (5.0 GiB)
[server] kv       0.2/1.1GiB cuda0 elastic slots=1 ceiling=524288
```
→ 引擎把 1.1 GiB KV 预留算进显存，挤掉 4477 个专家回 SSD → **38.7 t/s**（SSD 19.6%）。不可接受。

**`kv-resident: 0`**（KV 全部走 elastic，按需增长）：
```
[server] placed   ram 8.1GiB
[server] placed   cuda0 6.7GiB
[server] loaded   14.8GiB 16.6s  cuda0=6.7GiB ram=8.1GiB
[server] kv       0.1/3.7GiB cuda0 elastic slots=1 ceiling=524288
[server] weights  loaded, ctx=524288 images=on
```
→ **0 个专家在 SSD**，ceiling=524288，速度恢复 ~100 t/s。

**实测长上下文**：
- 240,030 token 输入成功（prefill 74s，3234 t/s）
- 440,030 token 输入成功（prefill 159s）
- 短请求 decode ~100 t/s（内存干净、0 SSD、spec 4 实测 95–106 t/s）

**spec 4/6/8 A/B（Linux，干净内存 0 SSD，256-token 生成 × 4 次平均）**：

| spec | 平均 decode | acc | dl |
|---|---|---|---|
| **4** | **101.8 t/s** | 61–70% | 2.0–2.3 |
| 6 | 101.3 t/s | — | — |
| 8 | 100.2 t/s | 61–70% | 2.2–2.6 |

→ Linux 侧同样 spec 4 略快，与 Windows 结论一致，保留 spec 4。

**pool-workers / suffix-draft A/B（`basalt-bench -t conv,struct,prose`，0 SSD）**：

| pool-workers | conv | struct | prose |
|---|---|---|---|
| 5 | 101 | 158 | 100 |
| 7 | 106 | 158 | 99.5 |
| 9 | 104 | 159 | 96.7 |
| 11 | 108 | 158 | 96 |
| 13 (auto) | 106±0 (2 reps) | 159±0 | 97±7 |
| 15 | 106±1 (2 reps) | 159±0 | 97±2 |
| p-cores | 109 | 158 | 92 |

→ 单次噪声较大；2 次重复下 13（auto）与 15 无差别，**保持 auto（13）**。
`suffix-draft` 3 / 0 / 8 在 bench 固定 prompt（无重复内容）上无差别（conv 107/101/108，prose 91/98/94），保持默认 3。
`pool-affinity p-cores` 略慢（prose 92），不采用。

**内存是速度的隐形开关**：引擎加载时的可用内存决定 RAM 专家区大小。
- 桌面程序占内存 → 加载时 available 只有 ~6 GiB → 只拿到 6.5 GiB RAM → 950 专家回 SSD（ssd=2.2%）
- 关掉浏览器/清干净 → available 10–12 GiB → 8.1–8.3 GiB RAM、0 SSD → ~100 t/s
- 另发现：引擎被 SIGTERM 杀掉自动重启时，旧引擎内存未释放 → 可用仅 4.2 GiB → 退化到 7381 专家在 SSD、ceiling 368384。重启服务即可恢复。

## 5. 1M 上下文尝试（放弃）

1M 需要 KV 7 GiB（nvfp4 7 KB/token）。实测：

| 配置 | ceiling | SSD 专家 | 速度 |
|---|---|---|---|
| `max-context 1048576` + `kv-resident 0` | **589,568**（警告：elastic KV room 不足） | 0 | 75–85 t/s |
| `max-context 1048576` + `kv-resident 20480` | **1,048,576** | 6031 个（6.7 GiB） | ~38 t/s |

- `kv-resident 0`：KV 走显存 elastic，显存最多给 4.2 GiB KV room（≈589K tokens），到不了 1M
- `kv-resident 20480`：KV 中一部分放 pinned 内存（1.8 GiB），能到 1M，但引擎把 RAM 预算压到最低
  （file cache 下限 4.1 GiB），6031 专家回 SSD
- 中间值（`kv-resident` 4096 / 8192 / 16384）都一样：`ceiling=1048576` 但 6031 专家回 SSD
- `resident-budget-gib` 调小（6/7）也只影响内存专家数，仍 4.2 GiB KV room（KV 走显存）

**结论**：1M 和「专家全驻留」在这台机器上不可兼得。**保留 512K**（0 SSD + 高速度 + 大上下文）。

## 6. 接入 OpenChamber / OpenCode

在 `~/.config/opencode/opencode.json` 的 `providers` 加 `qwen4-local`（照搬 Windows 配置）：
```json
"qwen4-local": {
  "name": "Qwen4 Local (Basalt)",
  "package": "@opencode/ai/providers/openai-compatible",
  "settings": { "baseURL": "http://127.0.0.1:8080/v1", "apiKey": "local",
                "chunkTimeout": false, "headerTimeout": 600000 },
  "models": { "qwen4": {
      "name": "Qwen4-35B-A3B (Local 200K)",
      "capabilities": { "tools": true, "input": ["text","image","video"], "output": ["text"],
        "reasoning": { "supported": true, "effort": ["low","high","xhigh"] } },
      "limit": { "context": 200000, "output": 32768 } } }
}
```
- OpenCode 服务热读取了配置（无需重启）：`/api/provider` 返回 `qwen4-local`，`/api/model` 返回 `qwen4`
- 端到端验证：OpenCode API 建 session → 发 prompt → tokens 正常（input 10283 / output 2 / reasoning 66），cost 0
- OpenChamber 模型选择器选 `Qwen4 Local (Basalt)` → `Qwen4-35B-A3B (Local 200K)`

## 7. 未解决的问题

- **`expert-profile-save` 写不出文件**：`write_expert_profile: cannot create profiles/qwen4-8gb.prof.tmp`
  （目录存在、可写，用 strace 看不到 openat 尝试；不影响运行，只影响退出时保存专家热布局）
- **CPU 无 AVX-512**：`this CPU has no AVX-512: the expert kernels run on AVX-2`，不影响功能
- **内存余量紧**：`ram-reserve-mib 0` 下 available ~2.5 GiB（512K 满时 ~2 GiB），别同时开大量程序

## 8. 最终部署目录

```
~/qwen/
├── basalt-v0.10.0-ada.2-linux-x64/   # 引擎 + .venv
├── models/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS.basalt   # 28G 模型（从 Windows 复制）
├── models/mmproj-Qwen4-35B-A3B-BF16.gguf
├── basalt_config.json                # 最终配置（512K + 0 SSD）
├── start-basalt.sh                   # 启动脚本（含 LD_LIBRARY_PATH）
├── logs/server.log
├── profiles/
└── README-LOCAL.md
```
