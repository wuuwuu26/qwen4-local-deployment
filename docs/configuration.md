# 配置参考：每一项为什么这样设

> 适用于 Qwen4-35B-A3B + Basalt-Ada v0.10.0-ada.2，8GB 显存 / 14GB 内存 / Linux。
> 所有数值都经本机实测（2026-12-23）。

## 核心公式：引擎如何决定专家放哪

启动时引擎把权重分成三层并算一次（**只算一次，之后不补**）：

```
显存 experts  ←  GPU cache（受显存总量 − reserve − KV − 固定开销 限制）
内存 experts  ←  RAM room = pinnable − (ram-reserve + file-cache 下限 + 页跟踪)
SSD  experts  ←  剩下的，走 mmap
```

- `pinnable` ≈ 加载时的 free RAM（Linux 没有 Windows 的 45% 上限）
- **file-cache 下限** 与 `ram-reserve-mib` 联动：`ram-reserve 1024` 时 → 4.1 GiB；`ram-reserve 0` 时 → ~0（还受 vision / vision-cache 影响）
- `vision: dynamic` 默认 `vision-cache-mib 1024` 时要预留 ~1.2 GiB file-cache 预算 → 设 `16` 后几乎为 0

## 逐项解释

| 配置 | 值 | 为什么 |
|---|---|---|
| `kv` | `nvfp4` | 7.0 KB/token（int8 是 11.8）。512K KV 满时占 3.5 GiB。质量比 int8 差 +0.004~0.008 KLD（可接受） |
| `max-context` | `524288` | 模型 native 到 1,048,576；512K 是「0 SSD + 可用」的平衡点（1M 要 KV 7 GiB，放不下） |
| `kv-resident` | `0` | **关键**：让 KV 走 elastic（显存按需增长），不预留 1.1 GiB 显存 → 专家不被挤回 SSD |
| `resident-experts` | `true` | 让 GPU 放不下的专家进 page-locked RAM |
| `resident-budget-gib` | `8` | 内存专家区上限 GiB（实际受 available 限制，本机 ~7.8 GiB） |
| `mmap-experts` | `false` | 不用文件映射代替内存拷贝（要「内存驻留」就得关） |
| `resident-cpu-experts` | `true` | 配合 mmap-experts=false 保持 RAM 驻留 |
| `ram-reserve-mib` | `0` | **关键**：把 overhead 从 5.2 GiB 降到 0.2 GiB，RAM 专家区从 0.9 → 7.8 GiB。代价：RAM guard 关闭 |
| `vram-reserve-mib` | `128` | Linux 最小值，多让出 ~0.4 GiB 显存给专家 |
| `vision` | `dynamic` | 保留图片/视频（encoder 在 GPU 上按需借 slot，不常驻 VRAM） |
| `vision-cache-mib` | `16` | **关键**：默认 1024 会预留 ~1.2 GiB file-cache → 2000 个专家回 SSD；16 后归零 |
| `drafter` / `spec` | `mtp` / `4` | 实测 spec 4 比 spec 8 好（74.6 vs 67 t/s）；MTP 草稿加速 decode |
| `ple-io` | `direct` | n-gram 表从 SSD 按需读（`ram` 模式要额外锁 10.7 GiB 内存，本机受不了） |
| `prompt-cache` / `checkpoint-pool-mib` | `6` / `256` | 前缀缓存：重复 prompt 从 9.4s → 0.2s |
| `fit-max-tokens` | `true` | 超长请求时钳制 max_tokens 而不是 400（Windows 侧验证） |
| `max-running` | `1` | 单并发（省显存） |
| `expert-profile-save` | `profiles/qwen4-8gb.prof` | 保存专家热布局（本机写不出该文件，不影响运行） |

## 资源账（最终配置）

| 项 | 大小 |
|---|---|
| 模型权重 | 13.3 GiB |
| 显存：cuda0 | 6.7 GiB |
| 内存：ram | 8.1 GiB |
| SSD 专家 | **0** |
| KV（512K 满） | 3.7 GiB（elastic） |
| 显存总计 | 8.0 GiB（系统占 ~0.5，专家+KV+开销） |

## 常见改法

- **想保留更多内存余量**：`ram-reserve-mib` 改 256/512（SSD 专家回到 ~5-6 GiB，速度 ~62 t/s）
- **要 1M 上下文**：`max-context 1048576` + `kv-resident 20480`（6031 专家回 SSD，~38 t/s）
- **不要 vision**：`vision off` + `vision-cache-mib` 删掉（同样 0 SSD）
- **要 0 SSD 且 vision**：`vision dynamic` + `vision-cache-mib 16`
