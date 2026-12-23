# Windows 侧调试过程分析（2026-12-21 ~ 12-23）

环境：RTX 4070 Laptop 8GB / 16GB RAM / Windows。
引擎：`basalt.exe`（Basalt-Ada v0.10.0-ada.2-windows-x64，sm_89，bin 里自带 `cublas64_13.dll` / `cublasLt64_13.dll`）。
模型：`models/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS.basalt`（27.93 GiB，sha256 `bf3734c5...254d`）。
配置：`basalt_config.json`；启动：`start-basalt.ps1`（先停 ComfyUI / 夸克云盘腾内存，再 `basalt.exe serve --config`）。

---

## 1. 性能调优（SPEED_TUNING.md）

**基线**：`mtp spec 4` + mmap 模式 → conv 54–57 t/s，prose 70–72 t/s。

**逐个试错（被否决的）**：

| 尝试 | 结果 |
|---|---|
| spec 6 | conv 52，prose 65（更差） |
| spec 8 | conv 58，prose 65（prose 更差） |
| route-prior 0.5 | conv 53，prose 67（更差） |
| route-tail-skip 2 + route-prior 0.5 | conv 83，prose 88（有损，收益小） |
| route-tail-skip bare | conv 57，prose 71（无收益） |
| kv-resident 0 | conv 55，prose 70（无速度收益；RAM 释放 1.4 GiB，但 RAM 专家仍 0） |
| adapt-swaps 160 / decay 0.75 + ts1+spec8 | conv 90，prose 91（不如纯 ts1+spec8） |

**赢家**：`--route-tail-skip 1 + --spec 8 + --drafter mtp`
- conv ~99±17，prose 81±1 t/s；accept 70.7% / 60.9%
- **代价**：`route-tail-skip` 丢弃最低排名的未命中专家 → 输出改变（lossy）。文档 `quality.md` 明确说会改输出，
  但没有 BF16 参考模型可做质量对比，所以只作记录、未作为默认。

**结论**：8GB 显存 + 65% 专家在 SSD 时，每一步 decode 都要从 SSD 读 miss 的专家；
100+ t/s 只在对话类文本能达到，prose 卡在 ~80 t/s。

## 2. 专家驻留失败分析（RAM_EXPERTS_WHY.md / RAM_RESERVE_EXPERIMENT.md / MEMORY_ANALYSIS.md）

**现象**：启动日志（200K 配置）：
```
RAM floor 4.3 GiB (4.1 file cache) of 4.3 GiB free, 2.3 GiB experts on SSD, RAM copy target 5.0 GiB
FileExpertSource: RAM room for the complement: 0.00 GiB (4.28 GiB pinnable minus 7 GiB reserve and the page tracking)
FileExpertSource: RAM budget 0.00 GiB: 0 of the 7.33 GiB of experts the GPU cache does not hold
```
RAM 专家区恒为 **0**，6632 个专家（7.3 GiB）永远在 SSD。

**公式推导**（来自 `docs/running.md` 的 Memory floors + 引擎字符串）：

1. `pinnable = min(加载时 free RAM, 45% × 总内存)`。Windows 16GB → 45% = **7.06 GiB 上限**；
   加载时实际 free 只有 4.28 GiB（其他程序占用）
2. 减去固定 **7 GiB**「reserve + page tracking」：
   `ram-reserve 1 GiB + 4.1 GiB file-cache 下限 + 1 GiB load-check watchdog + pin allowance`
3. `room = pinnable − 7 GiB = 0.00 GiB`

**关键发现 1**：45% 上限只在 **auto 路径**（不写 `resident-budget-gib`）生效，文档说
"An explicit `--resident-budget-gib` is not lowered by that roof"。配置里写了 `resident-budget-gib 5`，所以 45% 上限没触发。

**关键发现 2**：真正的阻塞是 **room 公式里的固定扣减**。
把 `ram-reserve-mib` 从 1024 降到 0：
```
RAM room = 4.09 GiB pinnable minus 3 GiB reserve = 0.67 GiB -> 477 experts
```
→ 只换来 0.67 GiB / 477 个专家（5%），但 **RAM guard 关闭**，请求后 free RAM 只剩 0.45 GiB，OOM 风险大。
**决定**：回退到 `ram-reserve-mib 1024`。

**关键发现 3**：引擎**只在加载时**算一次 RAM 专家区，之后即使 free RAM 上升也不会补。
（除非 expert-profile-save / adaptive swaps 把专家换出到 RAM；初始 complement 为空则无处可换。）

**结论**：16GB Windows + 8GB 显存 + 当前量化包，专家放不进 RAM 是**物理限制**：
- 10,240 专家共 11.33 GiB；显存放 ~3.9 GiB（3608 个）；剩 7.3 GiB 要放内存
- 需要 ≥4.1 GiB file-cache 下限 + ram-reserve + pinned buffers（KV stream 1.41 GiB、checkpoints 190 MiB、
  image encoder 864 MiB）→ 7.3 + 4.1 + ~3 系统 > 15.7 GiB 总内存
- 只能换更小的量化包（STQ 2.0/2.5bpw）或加内存

## 3. 上下文压缩慢（COMPACTION_ANALYSIS.md）

**现象**：OpenChamber 触发 compaction 时要等数分钟。

**根因**（证据来自 `logs/basalt_serve.log` + `engine.log` + `opencode.log`）：
1. 压缩请求 = 把整个历史发给本地模型：观测 `pp=143883 tokens → prefill 50.6s (2844 t/s) + 摘要 4030 tokens @ 50.4 t/s ≈ 80s` → 共 ~131s
2. **6 次 400 拒绝**反复触发压缩重试：
   - 4 次 `prompt + max tokens exceeds the context (200000)`（`prompt 170746 + max_tokens 32768`）
   - 2 次 prompt 单独超限：270173、213599 tokens（OpenCode 的 token 估计低于 Basalt 实际计数）
3. 压缩请求 0 提示缓存命中（`pp=143883/0c`）：OpenCode 为摘要裁剪工具输出 → 前缀分叉 → 全量 prefill

**修复**：
- `fit-max-tokens: true`（文档："Clamp max_tokens to the remaining context instead of a 400"）
  - A/B：修复前 `max_tokens=199999 + 30 tokens prompt → HTTP 400`；修复后日志 `max_tokens 199999 shortened to 199962` → 1.6s 成功
  - 效果：消除 4/6 的 400
- compaction buffer `32000 → 48000`（~152K tokens 触发压缩），让待摘要历史更短
- 用户决定：摘要模型保持本地（数据不出机器）

## 4. 视频输入被拦（VIDEO_INPUT_ISSUE.md）

**现象**：OpenChamber「视频摘要」会话传 mp4，模型回复「当前模型不支持视频输入」。

**根因**（逐层追踪 OpenCode 服务端代码）：
1. OpenChamber 模型 API 显示 qwen4 `capabilities.input = ['text','image','video']`，配置没问题
2. OpenCode 服务端 `opencode-server/chunks/serve-7hjkb1kn.mjs` 的 `xR()`（unsupportedParts）：
   - `wR = new Set(["generate-content","interactions"])` —— 视频只允许这两个 API 类型
   - qwen4-local 的 package 是 `@opencode/ai/providers/openai-compatible` → 映射为 `api: "chat-completions"` → 不在白名单
   - 命中后注入错误文本 `ERROR: Cannot read "..." (this model does not support video input)`，模型于是「以为自己不支持视频」
3. **Basalt 本身完全支持**：直接 POST `/v1/chat/completions` 带 `video_url` data URL（10MB mp4）→ 21s 正确总结
   - 日志证据：用户 00:00:25 发视频，Basalt 00:00:27 收到的首个请求只有 430 tokens（视频已被剥离）

**修复**：把 `wR = new Set(["generate-content","interactions"])` 改成加入 `"chat-completions"`。
（备份 `serve-7hjkb1kn.mjs.before-video-patch.bak`；升级 OpenChamber 会覆盖，需重打补丁）

## 5. 音频（VIDEO_AUDIO_NOTES.md）

**结论**：Basalt 的 Qwen4 视频接口**只抽帧、不读音频**（文档："Audio and rotation metadata are not read"）。
实测：含 AAC 旁白的 mp4 发给模型问能否听到旁白 → 回答 "NO AUDIO ACCESS"。

**搭的本地转写流程**（不联网）：
- 引擎：OpenChamber 自带 sherpa-onnx + Qwen3-ASR 0.6B int8
- 脚本：`transcribe_video.js <视频/音频> [分块秒数，默认30]` → `<文件>.transcript.txt`
- 实测：390s 视频转写成功，逐段输出英文旁白

## 6. Windows 侧最终配置要点（OPTIMIZATION.md）

- `max-context 262144`，`kv nvfp4`，`kv-resident 20480`（KV 其余从 pinned RAM 流式读取）
- `drafter mtp`，`spec 4`（比 spec 8 好）
- `ple-io direct`（n-gram 表在 SSD），`resident-experts true`，`resident-budget-gib 5`
- `prompt-cache 6` + `checkpoint-pool-mib 256`（prefix cache：重复 10k prompt 9.4s → 0.2s，TTFT 0.2s）
- `ram-reserve-mib 1024`，`vram-reserve-mib 512`
- `vision dynamic`（图片+视频；FFmpeg 走 GPAC avformat-60.dll）
- `expert-profile-save profiles/qwen4-8gb.prof`

**实测**：短 prompt decode 39–50 t/s；warm 400-token 74.6 t/s（hit ~94%，SSD 6%）；
prefill 2.4k ~780–810 t/s，10k ~1065–1114 t/s；重复 prompt prefix hit ~100%（10024/10029），TTFT 0.2s。

**Windows 极限**：16GB RAM + 8GB VRAM，6632/10240 专家（7.3 GiB）留在 SSD，
256K 上下文 + vision 是实用上限。
