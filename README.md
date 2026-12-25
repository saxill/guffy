<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/wordmark-dark.png">
  <img src="docs/wordmark-light.png" width="380" alt="Guffy">
</picture>

<hr>

![test](https://github.com/saxill/guffy/actions/workflows/test.yml/badge.svg)
![license MIT](https://img.shields.io/badge/license-MIT-97ca00)
![macOS 13.3+](https://img.shields.io/badge/macOS-13.3%2B-black?logo=apple)
![Windows unfinished](https://img.shields.io/badge/Windows-unfinished-lightgrey)
![Linux unfinished](https://img.shields.io/badge/Linux-unfinished-lightgrey)

**The double-click for `.gguf` files. See if it fits, look inside, start talking.**

<a href="docs/demo.mp4"><img src="docs/demo.gif" width="560" alt="Guffy opens a model, shows that it fits, looks inside, loads it and chats"></a>

[Watch the full recording](docs/demo.mp4)

</div>

You download a model, double-click it, and macOS has no idea what to do. Guffy opens a small window that answers the first questions anyone has:

- **Does it fit?** The model, the conversation and the working space, against the memory your Mac can give.
- **How fast?** A range in tokens a second, marked as an estimate, then the measured speed after each answer.
- **What is it?** Size, quantization, license, context length, chat template, every tensor and field.

Then press **Load and chat**. The file runs where it is, and nothing you type leaves your Mac. If a file is too big, cut short, missing a part or really a web page, Guffy says so.

## Install

```sh
git clone https://github.com/saxill/guffy && cd guffy
scripts/build-app.sh --install
```

Needs Apple's command line tools (`xcode-select --install`). llama.cpp is packed inside. Then double-click any `.gguf`. If another app already opens them, choose **Guffy > Open GGUF Files with Guffy by Default**.

> Early version. Tried on an Intel Mac (macOS 26). On Apple Silicon the tests and a tiny model pass on GitHub's virtual Macs; the window hasn't been tried on a real one yet.

## Screenshots

| Open it | Does it fit? |
|:---:|:---:|
| ![Welcome window](docs/screenshots/7-welcome.png) | ![The model fits this Mac](docs/screenshots/1-fit.png) |
| **Look inside** | **Loading** |
| ![Overview of the model](docs/screenshots/2-inside.png) | ![A cat runs after a .gguf file](docs/screenshots/3-loading.png) |
| **Loaded** | **Ready** |
| ![The cat lands happy](docs/screenshots/4-loaded.png) | ![Ready for a question](docs/screenshots/5-ready.png) |
| **Chat** | |
| ![A question and the answer](docs/screenshots/6-chat.png) | |

## Files from strangers

- **Looking is safe.** Guffy's own reader checks every length, count and offset against the real file before using it, and runs nothing in it. The tests feed it 15,000 damaged files.
- **Loading is boxed in.** llama.cpp runs in a macOS sandbox. It has no internet, can't write to your files, and can read nothing in your home folder except the model and itself.
- **Text stays text.** The page that shows model text has no network and can't run anything from a file. Hidden and direction-changing characters are written out, so a license can't pretend to say something else.

## Plans

Nothing here has a date.

- **Apple Silicon:** try the window on a real Mac.
- **Linux:** run the app and its sandbox for the first time.
- **Windows:** make loading a model work, with the engine locked down like on the Mac.
- **A ready-made download:** so nobody has to build it. Signing it for macOS needs an Apple developer account.
- **Later:** downloads, saved chats, pictures, and a preview on the space bar in Finder. That last one is where I'd most like help.

## More

<details>
<summary><b>In the terminal</b></summary>

The same check without a window. It works on Linux too.

```console
$ /Applications/Guffy.app/Contents/MacOS/Guffy look SmolLM2-135M-Instruct-Q4_K_M.gguf
Smollm2 135M 8k Lc100K Mix1 Ep2

  Kind             llama
  Parameters       135 million
  Quantization     Q4_K_M
  ...
  4,096 tokens      needs 520 MB   Fits     about 48 to 120 tokens a second (estimate)
  8,192 tokens      needs 620 MB   Fits     about 48 to 120 tokens a second (estimate)
```

`Guffy json FILE` prints everything as JSON.

</details>

<details>
<summary><b>How good are the numbers?</b></summary>

**Memory:** close. For six common model shapes at two conversation lengths, the conversation memory matches what llama.cpp reports, and the working space is within 16 MB. Models with unusual attention can need less than Guffy says.

**Speed:** good enough to choose a file, not to compare Macs. Most of the time goes into reading the model from memory once per token, so the estimate is the model's size over the chip's memory speed, plus a small cost per layer.

| Checked against | Typical miss | Worst miss | Inside the range shown |
|---|---|---|---|
| 96 llama.cpp results it was tuned on, M1 to M6 | 4% | 25% | 89 of 96 |
| 11 results it had never seen, M1 to M3 | 8% | 91% | 10 of 11 |

The worst miss was a 70B model on an M1 Max: it ran at half the speed Guffy expects. On Intel Macs Guffy times the memory itself and shows a wider range, and on the one Intel Mac tried so far a 1.7B model ran a little faster than that range (9.8 tokens a second against 3.5 to 8.7). [docs/SPEED.md](docs/SPEED.md) has the formula, the sources and what it leaves out.

</details>

<details>
<summary><b>How it compares</b></summary>

| | Opens on a double-click | Look inside | Fit and speed first | Chat |
|---|---|---|---|---|
| **Guffy** | yes | yes | yes | yes |
| [FreeChat](https://github.com/psugihara/FreeChat) | yes | | | yes |
| [Netron](https://github.com/lutzroeder/netron) | yes | yes, as a graph | | |
| [Llama](https://github.com/ggml-org/Llama-macOS), from llama.cpp | | | picks models that fit | yes |
| [Ollama](https://github.com/ollama/ollama) | | | | yes, after an import |
| [llmfit](https://github.com/AlexsJones/llmfit) | | | yes, for models in its list | |

For many models, saved chats or pictures, use one of the bigger apps. Guffy is for the file in front of you. The double-click column comes from each project's own code on December 25, 2026. If it's out of date, open an issue.

</details>

<details>
<summary><b>How it's built</b></summary>

- `Sources/GuffyCore` reads files, does the sums and runs the engine. It has no window code, so it builds and is tested on Linux as well.
- `Sources/Guffy` is the Mac window, about 300 lines, around one local page: `ui/popup.html`.
- `scripts/get-engine.sh` fetches the official llama.cpp build b13171 and checks its checksum. That is the last release with an Intel Mac build. If a model is newer than that, Guffy uses the llama.cpp from Homebrew when it's there.

`swift test` runs the tests. `Tests/window` runs the real page in WebKit on Linux, joined to the real engine.

</details>

<details>
<summary><b>Windows and Linux (unfinished)</b></summary>

[rust/](rust/README.md) has a second version of the app, in Rust with Tauri, that shares the same window. It is unfinished: the Linux app and its sandbox have never been run, and Windows can't load models yet.

</details>

MIT license. llama.cpp is MIT too, see [THIRD_PARTY.md](THIRD_PARTY.md).
