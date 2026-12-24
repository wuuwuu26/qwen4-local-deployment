# Running Qwen4-35B-A3B Locally on an 8GB Laptop — Windows + Ubuntu Debugging Log

> **Qwen4-35B-A3B** (28 GB `.basalt` quant) running locally on an **RTX 4070 Laptop 8GB / 14GB RAM**
> laptop, on Ubuntu 26.04 — full debugging record from "7 GB of experts on SSD" to
> "**experts 100% resident in VRAM + RAM**", and from 200K to **512K context**.

[中文版 / Chinese](README.zh-CN.md)

## At a Glance

| Metric | Final value |
|---|---|
| Hardware | RTX 4070 Laptop 8GB / i7-13650HX / 14GB RAM / NVMe SSD |
| OS | Ubuntu 26.04 LTS (same machine also runs Windows) |
| Model | `Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS.basalt` (27.93 GiB, MoE 35B total / 3B active) |
| Engine | [Basalt-Ada](https://github.com/KurrynDev13/Basalt-Ada) v0.10.0-ada.2 (NVIDIA Ada/sm_89 fork) |
| Expert layout | **VRAM 6.7 GiB + RAM 8.1 GiB = all resident, SSD 0** |
| Context | **512K tokens** (`max-context 524288`, `kv nvfp4`, elastic KV ceiling 524288) |
| Decode speed | **~100 t/s** (clean RAM, 0 SSD, spec 4; 95–106 t/s) |
| Prefill speed | ~2800–3520 t/s (long inputs, 39K+ tokens) |
| Vision/video | Kept (`vision dynamic`; image recognition verified) |
| API | OpenAI `/v1` + Anthropic `/v1/messages`, model alias `qwen4` |
| Client | OpenChamber / OpenCode (`qwen4-local` provider) |

## Key Takeaways (Why It Works)

1. **MoE + quantization + expert tiering are the prerequisites.** Only 3B of the 35B parameters are active
   (A3B), and weights are quantized to 27.93 GiB with IQ3_XXS. The engine splits routed experts into three
   tiers: VRAM (GPU cache) → RAM (page-locked) → SSD (mmap). 8GB VRAM cannot hold everything, but **as long
   as RAM is enough, the SSD tier can be emptied**.
2. **The engine's "RAM expert area" is not automatic — it is computed from startup parameters.**
   `ram-reserve-mib`, the `file cache` floor and `kv-resident` all feed the
   "available room" deduction formula. **Tuning these took the SSD tier from 7.0 GiB down to 0.**
3. **Windows and Linux have different constraints.** Windows has a "45% of total RAM" cap and a larger fixed
   deduction; Linux does not have the 45% cap, but still computes room from a `MemFree`-like reading.
   **Linux ultimately achieved 0-SSD, which Windows could not.**

## Debugging Story

### Windows (2026-12-21 ~ 12-23)

Basalt-Ada (`basalt.exe`) + Qwen4 ran on Windows first; details in
[`docs/windows-debugging.md`](docs/windows-debugging.md). Key points:

- **Performance tuning**: spec 4 beat spec 8 (74.6 vs 67 t/s); prefix cache cut a 10k prompt from 9.4s to 0.2s
- **Expert residency failed**: on a 16GB Windows box the RAM expert area was always 0 (the formula was eaten
  by the 45% cap + 7 GiB fixed deduction); 6632 experts (7.3 GiB) stayed on SSD forever
- **Slow compaction**: `fit-max-tokens: true` removed the 400 retries; compaction buffer raised to 48000
- **Video blocked**: the OpenCode server excluded `chat-completions` from the video whitelist — patched
- **Audio**: Basalt's video path only extracts frames, no audio — built a local transcription pipeline with
  sherpa-onnx + Qwen3-ASR 0.6B

### Linux (2026-12-23)

Replicated and **surpassed** Windows on Ubuntu 26.04; full record in
[`docs/linux-debugging.md`](docs/linux-debugging.md). Key points:

1. **Engine**: downloaded the Linux prebuilt `basalt-v0.10.0-ada.2-linux-x64.tar.gz` (86MB)
2. **cuBLAS missing**: `basalt doctor` reported `libcublasLt.so.13: cannot open shared object file`
   → **reused the CUDA 13 library already present in the `infer` conda env** (`nvidia/cu13/lib`), no sudo needed
3. **Python deps**: installed `uv` → `uv sync` created `.venv` (CPython 3.14, 9 locked packages)
4. **Model reuse**: copied the 28G `.basalt` + `mmproj` + `mtp-patch` + `basalt_config.json` from the Windows
   disk (local bandwidth is only 1-2 MB/s; re-downloading would take 8 hours)
5. **Expert residency optimization** (the biggest win):
   - Initial: `cuda0=6.3GiB ram=0.9GiB`, **6324 experts (7.0 GiB) on SSD**, 62 t/s
   - `ram-reserve-mib 0` → SSD down to 1.6 GiB, 77-87 t/s
   - `vision: off` → SSD **0** (but loses image/video)
   - `vision-cache-mib` raised back to 1024 (default): with `ram-reserve-mib 0` the file-cache floor is already 0, so a large vision cache is free → **SSD 0 + vision kept**
6. **512K context**:
   - Setting `max-context 524288` directly made the engine reserve 1.1 GiB KV in VRAM, pushing 4030 experts
     back to SSD (38 t/s)
   - **`kv-resident: 0`** → KV grows elastically on demand (3.7 GiB), experts stay, ceiling=524288
   - Verified with a 440,030-token input
7. **1M attempt**: 1M needs 7 GiB of KV, while VRAM only offers 4.2 GiB room → with `kv-resident 0` the
   ceiling is only 589568; `kv-resident 20480` reaches 1048576 but 6031 experts go to SSD (38 t/s).
   **Conclusion: 1M and full expert residency are mutually exclusive on this machine**; kept 512K.

## Key Configuration

Final `basalt_config.json` (why each setting, see [`docs/configuration.md`](docs/configuration.md)):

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

## Repository Layout

```
docs/
├── windows-debugging.md   # Windows debugging notes & root-cause analysis
├── linux-debugging.md     # Linux debugging notes & root-cause analysis
├── configuration.md       # Setting-by-setting explanation (with the room formula)
└── openchamber.md         # OpenChamber / OpenCode integration
evidence/
├── linux-final-server-start.log   # Final 512K startup log (0 SSD / ceiling 524288)
├── linux-512k-long-context.log    # 440K-token long input run
└── ple-table-size.txt             # PLE n-gram table = 10.73 GiB (gpu-plan measurement)
config/
├── basalt_config.json              # Final 512K config
└── start-basalt.sh                 # Start script
```

## References

- Engine: [KurrynDev13/Basalt-Ada](https://github.com/KurrynDev13/Basalt-Ada)
  (model doc: `docs/models/qwen4-35b-a3b.md`)
- Model pack: `jesdga/Qwen4-35B-A3B-Basalt` (Hugging Face, community GSQ-RCO quant)
- Model native context: 1,048,576 (engine `max-context` cap 1,048,576)

## License

MIT — see [`LICENSE`](LICENSE).
