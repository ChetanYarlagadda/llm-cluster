<!-- header:start -->
<div align="center">

<img src=".github/assets/banner.png" alt="Two laptops pooled to run one larger model Scripts that split one llama.cpp model across a Windows and a Kali Linux laptop over Ethernet." width="100%">

<br>

![engine: llama.cpp RPC](https://img.shields.io/badge/engine-llama.cpp_RPC-1b1b1f?style=flat-square)
![GPU: CUDA](https://img.shields.io/badge/GPU-CUDA-1b1b1f?style=flat-square)
![scripts: PowerShell + Bash](https://img.shields.io/badge/scripts-PowerShell_%2B_Bash-1b1b1f?style=flat-square)
![API: OpenAI-compatible](https://img.shields.io/badge/API-OpenAI--compatible-1b1b1f?style=flat-square)
[![license: MIT](https://img.shields.io/badge/license-MIT-1b1b1f?style=flat-square)](LICENSE)

**[This build](#this-build)** · **[Set expectations first](#set-expectations-first)** · **[Picking a model](#picking-a-model)** · **[Troubleshooting](#troubleshooting)**

</div>
<!-- header:end -->

## What this is

Some AI language models are too large for the graphics memory of one laptop. This project joins two laptops with a network cable so they share memory and run a single model together, with a chat page and an API on top.

It is a **working setup on real hardware**, with scripts for both machines, live memory monitoring and a troubleshooting guide. It is also honest about the cost: splitting a model this way is **slower than one GPU**, so it only pays off when the model cannot fit otherwise.

Pool the memory of both laptops so you can run a single model that neither
machine fits on its own. Built on **llama.cpp's RPC backend**, which is the
only mature option for a mixed Linux/Windows NVIDIA pair.

```
        Windows laptop (head)                 Kali laptop (worker)
   +-----------------------------+       +--------------------------+
   |  llama-server               |  TCP  |  ggml-rpc-server         |
   |  - local CUDA GPU           |<----->|  - local CUDA GPU        |
   |  - local RAM                | :50052|  - local RAM             |
   |  - web UI + OpenAI API :8080|       |     192.168.50.2         |
   +-----------------------------+       +--------------------------+
              ^
              | http://<windows-ip>:8080
        you / Kali / any client
```

---

## This build

Measured on the actual machines, not theory:

| | Windows (head) | Kali (worker) |
|---|---|---|
| Host | CHETAN, Win 11 | kali, Rolling |
| CPU | Intel Core 7 240H (10c/16t) | Ryzen 5 4600H (6c/12t) |
| GPU | RTX 4050 Laptop, 6 GB (5.0 free) | GTX 1650, 4 GB (3.8 free) |
| RAM | 15.7 GB | 15 GB + 12 GB swap |
| CUDA | 13.3 runtime, driver 610.88 | toolkit 12.4, driver 550.163 |
| Link | Ethernet 1 Gbps, 0.9 ms RTT | 192.168.50.2 |
| llama.cpp | b10333 (prebuilt) | b10333 (source, CUDA) |

**Pooled VRAM: ~8.7 GB.** The GTX 1650 is Turing without tensor cores, so it
is the slower half by a wide margin.

---

## Set expectations first

Read this before you spend an evening on it.

**What this buys you.** One model, larger than either laptop's memory,
running locally. Two 8 GB GPUs let you load a model that wants ~14 GB.

**What it does not buy you.** Speed. The RPC backend is explicitly *not* a
parallel-speedup mechanism — layers run sequentially, one machine at a time,
with activations crossing the wire between them. Expect roughly:

| Setup | Relative speed |
|---|---|
| Model fits entirely in one GPU | **fastest** — don't use RPC |
| Split across 2 GPUs over 1 GbE | ~0.3–0.6× the single-GPU rate |
| Split across GPU + system RAM on one box | often *faster* than RPC |

So: **only reach for this when the model genuinely does not fit on one
laptop.** If your target model fits on the Windows GPU alone, skip the whole
thing and just run `llama-server` there.

**Security.** The RPC protocol has no authentication or encryption, and
upstream calls it "fragile and insecure — never run on an open network."
A direct laptop-to-laptop link is the intended use case. See
[Locking it down](#locking-it-down) for the SSH-tunnel variant.

---

## Order of operations

| # | Where | Command |
|---|---|---|
| 1 | Kali | `bash 01-detect-hardware.sh 192.168.50.1` |
| 1 | Windows | `powershell -ExecutionPolicy Bypass -File .\01-detect-hardware.ps1` |
| 2 | Windows | `powershell -ExecutionPolicy Bypass -File .\03-setup-windows-head.ps1` |
| 3 | Kali | `bash 02-setup-kali-worker.sh --service` (use the tag from step 2) |
| 4 | Windows | `.\04-run-cluster.ps1` |
| 5 | Kali | `bash 05-smoke-test.sh 192.168.50.1` |

PowerShell blocks unsigned scripts by default. Either prefix each call with
`powershell -ExecutionPolicy Bypass -File .\script.ps1`, or unblock the whole
session once:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

Run the two hardware reports first and look at them together — they tell you
which machine should be the head and which model size is realistic.

### The one rule that will bite you

**Both machines must run the exact same llama.cpp version.** The GGML wire
format changes between releases; a mismatch hangs at the handshake or crashes
mid-inference with no useful error. The Windows script prints its tag and
writes it to `cluster.json`; pass the same one to Kali:

```bash
LLAMA_TAG=b9897 bash 02-setup-kali-worker.sh --service
```

Verify anytime with `cat ~/llama.cpp/.cluster-version` on Kali.

---

## Which laptop should be the head?

The head node holds the KV cache and runs the sampler, and its devices are
listed first. Put the head on **the machine with the bigger GPU**.

The scripts assume Windows is the head. To flip it, run
`02-setup-kali-worker.sh --build-only` on Kali, build with RPC on Windows,
then start `ggml-rpc-server.exe -H 0.0.0.0 -p 50052 -c` on Windows and on
Kali run:

```bash
~/llama.cpp/build/bin/llama-server -hf <repo> -ngl 99 \
    --rpc 192.168.50.1:50052 --host 0.0.0.0 --port 8080
```

---

## Picking a model

Add up the memory you can actually give to weights: **VRAM on both GPUs**,
plus system RAM you're willing to spend. Leave ~2 GB headroom per GPU for
the KV cache and CUDA context, more at long context.

| Combined budget | Reasonable target (Q4_K_M) |
|---|---|
| 8–12 GB | 7–9B dense (Qwen3 8B, Llama 3.1 8B) |
| 12–20 GB | 12–14B dense, or a 20–30B MoE |
| 20–32 GB | 27–32B dense (Gemma 3 27B, Qwen3 32B) |
| 32–48 GB | 70B at Q4 — this is where a two-laptop cluster earns its keep |

**MoE models are the sweet spot for this setup.** A mixture-of-experts model
like Qwen3-30B-A3B activates only ~3B parameters per token, so far less data
crosses the network per step than with a dense model of the same footprint.
If you're going to eat the RPC latency, eat it with an MoE.

Quantization: `Q4_K_M` is the default sane choice. `Q5_K_M` if you have room,
`Q3_K_M` only if you're desperate — quality falls off noticeably below Q4.

### Memory stats inside the web UI

```powershell
.\08-dashboard.ps1 -Open
```

Opens `http://localhost:8081`: live VRAM/RAM bars for both machines across the
top, llama.cpp's chat UI embedded below. Start the model server (04 or 06)
first — the dashboard doesn't launch it.

The chat pane is an iframe pointing straight at llama-server, so chat traffic
never passes through this script and streaming is unaffected. Stats come from
a `/stats` endpoint the script serves, polled every 2 s.

It binds to `localhost` only, which avoids needing Administrator. That means
the dashboard is reachable from the Windows laptop but not from Kali — open
`http://192.168.50.1:8080` there for the plain chat UI.

### Watching memory in the terminal

Run in a second window while the server works:

```powershell
.\07-monitor.ps1
```

Live bars for VRAM and RAM on both machines, plus a **pooled VRAM** bar — the
number that actually decides whether a model fits. Green under 70%, yellow to
90%, red above.

Kali's numbers come over SSH, so set up a key once (you'll be asked for your
Kali password on the second line only):

```powershell
ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\id_ed25519" -N '""'
type "$env:USERPROFILE\.ssh\id_ed25519.pub" | ssh kali@192.168.50.2 `
    "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
```

Use `-NoRemote` to skip Kali, or `-Once` for a single snapshot.

### Switching models from the browser (router mode)

`04-run-cluster.ps1` loads one model and that's what you get until you restart.
If you'd rather pick from a **dropdown in the web UI**, use router mode:

```powershell
.\06-run-router.ps1 -ImportDownloads
```

Start it with no model loaded; the web UI lists everything in `models\` and
loads whichever you select on demand. Switching unloads the previous one.

`-ImportDownloads` hardlinks anything previously fetched with `-hf` into
`models\`, so the dropdown shows downloads and manual drops together. Hardlinks
use no extra disk space.

**`-ModelsMax` defaults to 1 here, deliberately.** llama.cpp's own default is 4
— it will happily try to hold four models in VRAM at once, which with ~8.7 GB
pooled means an immediate OOM. Leave it at 1 unless you're running tiny models.

Expect a 30–90 s pause the first time you select a model, while weights are
distributed to both GPUs. Router mode passes `--rpc` down to each model
process, so the split still happens — confirm on first load that the log shows
both `CUDA0` and the `RPC` device.

### Adding models

Drop any `.gguf` file into the **`models\`** folder next to the scripts. It
shows up automatically:

```powershell
.\04-run-cluster.ps1 -List     # what do I have?
.\04-run-cluster.ps1           # menu picker
.\04-run-cluster.ps1 -Model qwen   # match by partial filename
```

The picker shows each model's size and whether it fits your pooled VRAM.
Multi-part models (`model-00001-of-00003.gguf`) work — put all the parts in
the folder and pick the first; llama.cpp loads the rest.

Or let it download for you:

```powershell
.\04-run-cluster.ps1 -HfRepo "bartowski/Qwen2.5-Coder-14B-Instruct-GGUF:Q4_K_M"
```

Downloads land in `%LOCALAPPDATA%\llama.cpp\models` and are picked up by the
menu too. See `models\README.txt` for quant guidance.

---

## Tuning

**Check where the layers actually went.** On startup, `llama-server` prints
one line per device with its assigned layers and buffer size. If the split is
lopsided, force it:

```powershell
# 60% of weights local, 40% on Kali. Order = the order in --list-devices,
# local devices first, then RPC devices.
.\04-run-cluster.ps1 -TensorSplit "0.6,0.4"
```

Confirm device order with `llama-server.exe --list-devices`.

**Enable the worker cache.** `ggml-rpc-server -c` caches tensors on the
worker's disk, so the second and later loads of the same model skip the
network transfer entirely. The setup script enables this. Cache lives in
`~/.cache/llama.cpp/rpc`.

**Keep context modest.** The KV cache lives on the head node and grows fast.
Start at 8192 and raise it only if you need to.

**Wired, not wireless.** A direct Ethernet cable between the two laptops is
worth more than any flag here. If both NICs are 2.5 GbE, use a cable rated
for it. Check the negotiated speed in the hardware reports.

---

## Locking it down

The RPC server is unauthenticated: anything that can reach TCP/50052 can make
the worker allocate memory and execute GGML graphs. On an isolated
laptop-to-laptop link this is acceptable. On anything shared, tunnel it.

On Kali, bind to loopback only:

```bash
bash 02-setup-kali-worker.sh --localhost
```

From Windows, forward the port over SSH, then point at localhost:

```powershell
ssh -N -L 50052:127.0.0.1:50052 youruser@192.168.50.2
.\04-run-cluster.ps1 -KaliIP 127.0.0.1
```

Now the traffic is encrypted and the port is never exposed on the LAN.

---

## Using it

Once `04-run-cluster.ps1` is running:

- **Web UI** — `http://localhost:8080` on Windows, or
  `http://<windows-ip>:8080` from Kali.
- **OpenAI-compatible API** — point any client at
  `http://<windows-ip>:8080/v1` with any dummy API key. Works with the
  `openai` Python package, Open WebUI, Continue, aider, LangChain, etc.

```python
from openai import OpenAI
client = OpenAI(base_url="http://192.168.50.1:8080/v1", api_key="none")
r = client.chat.completions.create(
    model="local", messages=[{"role": "user", "content": "hello"}]
)
print(r.choices[0].message.content)
```

---

## Troubleshooting

**`Cannot reach 192.168.50.2:50052`**
Worker isn't running, or a firewall is in the way. On Kali:
`systemctl status ggml-rpc` and `ss -tlnp | grep 50052`. Confirm it's bound
to `0.0.0.0`, not `127.0.0.1` — that's the default and the most common miss.

**Connects, then hangs or crashes during load**
Version mismatch. Compare `~/llama.cpp/.cluster-version` on Kali against the
`tag` in `%LOCALAPPDATA%\llama.cpp\cluster.json`. Rebuild the odd one out.

**`Failed to find RPC backend`**
That build didn't have `-DGGML_RPC=ON`. On Windows, re-run
`03-setup-windows-head.ps1 -FromSource`.

**Windows: `Available devices: (none)`**
The llama.cpp binaries and the CUDA runtime DLLs came from different CUDA
branches — e.g. cuda-13.3 binaries with `cudart64_12.dll`. Run
`.\fix-cudart.ps1`; it downloads only the matching runtime (~370 MB) and
re-verifies. Second suspect is a missing VC++ redistributable:
`winget install --id Microsoft.VCRedist.2015+.x64 -e`.

**Windows: `script is not digitally signed`**
Execution policy. See the note under *Order of operations*.

**Kali: service dies with `status=226/NAMESPACE`**
systemd sandboxing, not llama.cpp. Every path in `ReadWritePaths=` must exist
before the unit starts, and `ProtectSystem=strict` needs all writable paths
enumerated. Create `~/.cache/llama.cpp` and use `ProtectSystem=full`. Never
add `PrivateDevices=true` — it hides `/dev/nvidia*` and kills CUDA.

**Kali: `unsupported GNU version` during build**
Kali Rolling's GCC outruns what CUDA accepts (12.4 caps at GCC 13). The setup
script detects this and passes `-DCMAKE_CUDA_HOST_COMPILER=/usr/bin/g++-13`.
If you build by hand, add that flag yourself.

**Kali: `suboptimal performance due to a lack of tensor cores`**
Expected on GTX 16-series (Turing without tensor cores). Informational, not an
error. Rebuilding with `-DGGML_CUDA_FORCE_MMQ=ON` sometimes helps — measure
before and after rather than assuming.

**Out of memory on one node**
Lower `-CtxSize`, drop to a smaller quant, or shift the split with
`-TensorSplit` toward the machine with more free memory.

**Painfully slow**
Check the negotiated link speed, then check whether the model would simply
fit on one machine. Also try an MoE model — much less data per token crosses
the wire. And make sure `-ngl 99` is actually offloading; if layers silently
fell back to CPU, the CUDA build isn't working.

**Ping fails from Kali to Windows**
Windows Defender Firewall blocks ICMP by default on Public profiles. Set the
adapter to Private, or add an inbound ICMPv4 rule.

**Model downloads are slow or fail**
Pre-download the GGUF with `huggingface-cli download` and pass
`-ModelPath D:\models\file.gguf` instead of `-HfRepo`.

---

## The alternative: exo

[exo](https://github.com/exo-explore/exo) does automatic peer discovery and
topology-aware placement, which is nicer ergonomically than hand-managing RPC
endpoints. It's actively maintained. Its strongest support is on Apple
Silicon via MLX, so for a Windows+Linux NVIDIA pair llama.cpp RPC is the more
predictable choice — but exo is worth a look if the RPC route frustrates you.

---

## Sources

- [llama.cpp RPC backend README](https://github.com/ggml-org/llama.cpp/blob/master/tools/rpc/README.md)
- [llama.cpp build docs](https://github.com/ggml-org/llama.cpp/blob/master/docs/build.md)
- [Multi-GPU and Distributed Inference — DeepWiki](https://deepwiki.com/ggml-org/llama.cpp/8.4-multi-gpu-and-distributed-inference)
- [llama.cpp releases](https://github.com/ggml-org/llama.cpp/releases)
- [exo](https://github.com/exo-explore/exo)

---

<div align="center">
<sub>Built by <a href="https://chetansaiyarlagadda.com">Chetan Sai Yarlagadda</a> · <a href="https://github.com/ChetanYarlagadda">more projects</a></sub>
</div>
