# Qwen4-35B-A3B 本地部署实战：8GB 显存笔记本跑 35B MoE 大模型

[English](README.md)

> 在 **RTX 4070 Laptop 8GB 显存 + 14GB 内存** 的笔记本上，本地部署 **Qwen4-35B-A3B**（28GB `.basalt` 量化包）
> 的完整调试记录：从 Windows 到 Ubuntu 26.04，从「7GB 专家在 SSD 上」到「专家 100% 驻留显存+内存」，
> 从 200K 到 512K 上下文。

## 一、成果速览

| 指标 | 最终值 |
|---|---|
| 硬件 | RTX 4070 Laptop 8GB / i7-13650HX / 14GB RAM / NVMe SSD |
| 系统 | Ubuntu 26.04 LTS（同一台机器上还跑着 Windows） |
| 模型 | `Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS.basalt`（27.93 GiB，MoE 35B 激活 3B） |
| 引擎 | [Basalt-Ada](https://github.com/KurrynDev13/Basalt-Ada) v0.10.0-ada.2（NVIDIA Ada/sm_89 fork） |
| 专家分布 | **显存 6.7 GiB + 内存 8.1 GiB = 全部驻留，SSD 0 个** |
| 上下文 | **512K tokens**（`max-context 524288`，`kv nvfp4`，elastic KV ceiling 524288） |
| 生成速度 | **~100 t/s**（内存干净、0 SSD、spec 4；95–106 t/s） |
| prefill 速度 | ~2800–3520 t/s（长输入，39K+ tokens） |
| 视觉/视频 | 保留（`vision dynamic`，图片识别实测通过） |
| 接口 | OpenAI `/v1` + Anthropic `/v1/messages`，模型别名 `qwen4` |
| 客户端 | 接入 OpenChamber / OpenCode（`qwen4-local` provider） |

## 二、核心结论（为什么能成）

**三句话：**

1. **MoE + 量化 + 专家分层是前提**。35B 总参数里激活只有 3B（A3B），权重用 IQ3_XXS 量化到 27.93 GiB；
   引擎把「路由专家」分成三层：显存（GPU cache）→ 内存（page-locked RAM）→ SSD（mmap）。
   8GB 显存放不下全部，但只要**内存够，就能把 SSD 层清空**。
2. **引擎的「RAM 专家区」不是自动的，是一组启动参数算出来的**。`ram-reserve-mib`、`file cache` 下限、
   `vision-cache-mib`、`kv-resident` 都会参与「可用 room」的扣减公式。**调对这些参数，SSD 层从 7.0 GiB 降到 0**。
3. **Windows 和 Linux 的约束不同**：Windows 有「45% 总内存上限」和更大的固定扣减；Linux 没有 45% 上限，
   但引擎同样按 `MemFree` 类口径计算 room。**Linux 上最终能做到 Windows 上做不到的 0-SSD**。

## 三、调试过程（故事线）

### 3.1 Windows 侧（2026-12-21 ~ 12-23）

Windows 上先跑通了 Basalt-Ada（`basalt.exe`）+ Qwen4 模型，调试细节见
[`docs/windows-debugging.md`](docs/windows-debugging.md)。关键节点：

- **性能调优**：spec 4 比 spec 8 好（74.6 vs 67 t/s）；prefix cache 让 10k prompt 从 9.4s 降到 0.2s
- **专家驻留失败**：16GB Windows 机器上，RAM 专家区恒为 0（公式被 45% 上限 + 7 GiB 固定扣减吃光），
  6632 个专家（7.3 GiB）永远在 SSD
- **压缩慢**：`fit-max-tokens: true` 修掉 400 重试；compaction buffer 调到 48000
- **视频被拦**：OpenCode 服务端把 `chat-completions` 类型排除在视频白名单外，打了补丁
- **音频**：Basalt 视频只抽帧不读音频，用 sherpa-onnx + Qwen3-ASR 0.6B 搭了本地转写

### 3.2 Linux 侧（2026-12-23）

在 Ubuntu 26.04 上复刻并**超越** Windows 的成果，完整记录见 [`docs/linux-debugging.md`](docs/linux-debugging.md)。关键节点：

1. **引擎**：下载 Linux 预编译包 `basalt-v0.10.0-ada.2-linux-x64.tar.gz`（86MB）
2. **cuBLAS 缺失**：`basalt doctor` 报 `libcublasLt.so.13: cannot open shared object file`
   → **复用 `infer` conda 环境里已有的 CUDA 13 库**（`nvidia/cu13/lib`），无需 sudo 装系统包
3. **Python 依赖**：装 `uv` → `uv sync` 建 `.venv`（CPython 3.14，9 个锁定包）
4. **模型复用**：从 Windows 盘复制 28G `.basalt` + `mmproj` + `mtp-patch` + `basalt_config.json`
   （本机带宽只有 1-2 MB/s，重新下载要 8 小时）
5. **专家驻留优化**（本次最大收获）：
   - 初始：`cuda0=6.3GiB ram=0.9GiB`，**6324 个专家（7.0 GiB）在 SSD**，62 t/s
   - `ram-reserve-mib 0` → SSD 降到 1.6 GiB，77-87 t/s
   - `vision: off` → SSD **0 个**（但失去图片/视频）
   - `vision-cache-mib` 调回默认 1024：`ram-reserve-mib 0` 下 file-cache floor 已为 0，大 vision 缓存无代价 → **SSD 0 + 保留 vision**
6. **512K 上下文**：
   - 直接 `max-context 524288` → 引擎把 1.1 GiB KV 预留算进显存，挤掉 4030 专家回 SSD（38 t/s）
   - **`kv-resident: 0`** → KV 走 elastic 按需增长（3.7 GiB），专家全留，ceiling=524288
   - 实测 440,030 token 输入成功
7. **1M 尝试**：1M 需要 KV 7 GiB，显存只有 4.2 GiB room → `kv-resident 0` 时 ceiling 只有 589568；
   `kv-resident 20480` 能到 1048576 但 6031 专家回 SSD（38 t/s）。**结论：1M 与专家全驻留不可兼得**，最终保留 512K

## 四、关键配置

最终 `basalt_config.json`（每项为什么这样设，见 [`docs/configuration.md`](docs/configuration.md)）：

```json
{
  "models": [{
    "model": "models/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS.basalt",
    "alias": "qwen4",
    "gpu": 0,
    "kv": "nvfp4",
    "max-context": 524288,
    "kv-resident": 0,
    "max-running": 1,
    "drafter": "mtp",
    "spec": 4,
    "ple-io": "direct",
    "resident-experts": true,
    "resident-budget-gib": 8,
    "mmap-experts": false,
    "resident-cpu-experts": true,
    "prompt-cache": 6,
    "checkpoint-pool-mib": 256,
    "ram-reserve-mib": 0,
    "vram-reserve-mib": 128,
    "vision": "dynamic",
    "vision-cache-mib": 1024,
    "fit-max-tokens": true,
    "expert-profile-save": "profiles/qwen4-8gb.prof"
  }],
  "server": { "host": "127.0.0.1", "port": 8080 }
}
```

## 五、目录

```
docs/
├── windows-debugging.md   # Windows 侧调试过程与根因分析
├── linux-debugging.md     # Linux 侧调试过程与根因分析
├── configuration.md       # 配置项逐条解释（含公式）
└── openchamber.md         # 接入 OpenChamber / OpenCode
evidence/
├── linux-final-server-start.log   # 最终 512K 配置的启动日志（0 SSD / ceiling 524288）
├── linux-512k-long-context.log    # 44 万 token 长输入实测日志
└── ple-table-size.txt             # PLE n-gram 表 = 10.73 GiB（gpu-plan 实测）
config/
├── basalt_config.json              # 最终 512K 配置
└── start-basalt.sh                 # 启动脚本
```

## License

MIT — 见 [`LICENSE`](LICENSE)。

## 六、参考

- 引擎：[KurrynDev13/Basalt-Ada](https://github.com/KurrynDev13/Basalt-Ada)（Qwen4-35B-A3B 文档：`docs/models/qwen4-35b-a3b.md`）
- 模型包：`jesdga/Qwen4-35B-A3B-Basalt`（Hugging Face，社区 GSQ-RCO 量化）
- 模型 native 上下文：1,048,576（引擎上限 `max-context` 1,048,576）
