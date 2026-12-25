# How the speed estimate works

To write one token, a model reads nearly all of its weights from memory once. So on most machines the speed is set by how fast the memory is, not by how fast the chip counts.

```
seconds per token = bytes read per token / (memory bandwidth × 0.935) + layers × 0.00018
```

- **Bytes read per token** is the size of the tensors in the file. The word table isn't counted when the model has a separate output table, because only one row of it is read. For models with experts, only the share used per token counts.
- **Memory bandwidth** comes from Apple's specifications for the chip. Where one chip name covers two speeds (M3 Max, M4 Max, M5 Max), the number of graphics cores decides.
- **0.935 and 0.00018** were tuned on the first table below. On M5 and M6 the cost per layer is half, 0.00009.
- The popup shows **0.65 to 1.1 times** the result. On Intel it shows 0.4 to 1.0 times, with a bandwidth timed on the spot.

No estimate is shown for a chip Guffy doesn't know, or when part of the model has to run on the processor.

## Tuned on

[llama.cpp discussion 4167](https://github.com/ggml-org/llama.cpp/discussions/4167): one 7B model in three sizes (F16, Q8_0, Q4_0) on 34 Macs from M1 to M6, 96 results. Typical miss 4%, worst 25%, 89 inside the range.

## Checked on

[GPU-Benchmarks-on-LLM-Inference](https://github.com/XiongjieDai/GPU-Benchmarks-on-LLM-Inference): Llama 3 8B and 70B on four Macs, 11 results that weren't used for the two constants. Typical miss 8%, worst 91%, 10 inside the range.

One thing to know about this check: the cost was first a fixed amount per token. It became an amount per layer after the 70B results showed that larger models need more, so these results had a say in the form of the formula, though not in its numbers.

| Mac | Model | Measured | Estimated |
|---|---|---|---|
| M1 | 8B Q4_K_M | 9.7 | 12.0 (7.8 to 13.2) |
| M1 Max | 8B Q4_K_M | 34.5 | 52.9 (34.4 to 58.2) |
| M1 Max | 8B F16 | 18.4 | 20.5 (13.3 to 22.6) |
| M1 Max | 70B Q4_K_M | 4.1 | 7.8 (5.1 to 8.6) |
| M2 Ultra | 8B Q4_K_M | 76.3 | 81.1 (52.7 to 89.2) |
| M2 Ultra | 8B F16 | 36.2 | 36.7 (23.9 to 40.4) |
| M2 Ultra | 70B Q4_K_M | 12.1 | 14.0 (9.1 to 15.4) |
| M2 Ultra | 70B F16 | 4.7 | 4.9 (3.2 to 5.4) |
| M3 Max | 8B Q4_K_M | 50.7 | 52.9 (34.4 to 58.2) |
| M3 Max | 8B F16 | 22.4 | 20.5 (13.3 to 22.6) |
| M3 Max | 70B Q4_K_M | 7.5 | 7.8 (5.1 to 8.6) |

## What it leaves out

- **Long conversations.** The more there is to look back on, the slower it gets. The estimate is for the start of a chat.
- **Heat and other apps.** A MacBook Air slows down when it's warm. Benchmarks are run on quiet machines.
- **Reading your question.** Before the first word comes a wait that depends on how long your message is.
- **Small models on Intel.** They can fit in the chip's own cache and run several times faster than the estimate. On a Linux server with an Intel Xeon, a 0.5B model ran at 104 tokens a second against an estimate of 22 to 54. A 4B model (14.3 against 6 to 16) and an 8B model (6.6 against 3.2 to 7.9) were inside the range. No Intel Mac has been tried.

After each answer Guffy shows the speed llama.cpp measured. If yours is far outside the range, [open an issue](../../../issues) with the chip, the file name and both numbers.

`swift test --filter testSpeedEstimate` prints the figures on this page.
