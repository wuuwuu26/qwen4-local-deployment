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
- **file-cache 下限** 与 `ram-reserve-mib` 联动：`ram-reserve 1024` 时 → 4.1 GiB；`ram-reserve 0` 时 → ~0
- **`vision-cache-mib` 不是内存/显存开关**（实测 2026-12-24）：它是**磁盘缓存**预算（`SVE1` 文件，编码后的图片 embedding）。在 `ram-reserve-mib 0` 下，`vision-cache-mib` 设 16 / 256 / 1024 都是 `0.0 file cache`、`0.0 experts on SSD`、8.1–8.2 GiB RAM。**最终用回默认 1024**（最大图片缓存，零代价）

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
| `vision` | `dynamic` | 保留图片/视频（encoder 在 GPU 上按需借 slot，不常驻 VRAM）。实测 `vision: 0`（sidecar 常驻）能把首图 media_ms 从 1211ms 降到 94ms，但显存少 1.7 GiB → 796 专家回 SSD、ceiling 361472（<512K），不划算，保持 dynamic |
| `vision-cache-mib` | `1024` | 磁盘缓存预算（SVE1 文件）。`ram-reserve-mib 0` 下 16/256/1024 都无 SSD 代价；用回默认 1024 让重复图命中缓存（media_ms 0.5ms vs 新图 ~190ms） |
| `drafter` / `spec` | `mtp` / `4` | 实测 spec 4 比 spec 8 好（74.6 vs 67 t/s）；MTP 草稿加速 decode |
| `ple-io` | `direct` | n-gram 表从 SSD 按需读。实测（`gpu-plan --ple-io ram`）：表 = 160,003,584 行 × 72 B = **10.73 GiB**（`host.ple: 11,520,258,048`），本机可用内存仅 ~1.4–2 GiB，`ram` 模式直接 `verdict: no`，**放不进**，只能 `direct` |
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

## 日志里的 `ssd=0.2–0.4%` 不是驻留失败

启动日志说「0.0 GiB experts on SSD」，但每个请求的 `done` 行还有 `ssd=0.2–0.4%`。这两者不矛盾：

- **专家确实 0 个在 SSD**（三重证据）：`/metrics` 的 `engine.spill: None`；`/slots` 的专家查找分布 `VRAM 90.1% + CPU/RAM 9.9% = 100%，file/SSD 0%`；`experts_map` 采样 576 个专家全部在 VRAM 或 RAM。
- **残余 SSD 访问来自 PLE n-gram 表**（`ple-io: direct`）：这张 10.73 GiB 的投机解码查找表故意留在 SSD 上按需读（4 KiB/次），所以完全不占内存。引擎日志原话：`the SSD is kept awake while rows are read`。`disk_hist` 在请求期间的 187–501 KB/s 读取突发就是它。
- **短回复 SSD% 更高**是摊销效应：每请求有固定的 PLE 表读取开销，生成 token 越少占比越大（`tg=8` → 1.6%，`tg=912` → 0.3%）。引擎的 row-cache（默认 100 万行 ≈ 90 MiB）已把重复读压得很低。

## 常见改法

- **想保留更多内存余量**：`ram-reserve-mib` 改 256/512（SSD 专家回到 ~5-6 GiB，速度 ~62 t/s）
- **要 1M 上下文**：`max-context 1048576` + `kv-resident 20480`（6031 专家回 SSD，~38 t/s）
- **不要 vision**：`vision off` + `vision-cache-mib` 删掉（同样 0 SSD）
- **要 0 SSD 且 vision**：`vision dynamic` + `vision-cache-mib 16`
