# Guffy on Windows and Linux

Status: draft, waiting for approval.

## Intent
Guffy does on Windows and Linux what it does on Mac: double-click a `.gguf`, see whether it fits and roughly how fast it will be, look inside, load and chat.

## Goals
- Same UI: one `popup.html` used by the Swift app and the Rust app.
- Same answers: the same file gives the same report and fit numbers in both.
- Same safety promises: looking runs nothing; the engine has no internet and can read only the model.

## Not doing
Rewriting the Mac app. Downloading models, saved chats or other new features.

## Approaches
1. Rust for all three systems: one codebase, but replaces a Mac app that already passes its checks.
2. **Swift on Mac, Rust on Windows and Linux (chosen):** the Mac app stays as it is. The reader, fit check and engine handling exist twice and can drift.
3. Swift everywhere: Swift builds on Linux and Windows, but the window layer there is weak.

Speed: tokens per second comes from llama.cpp, so the app's language makes little difference. Swift is kept because the Mac app already works.

## Design
- Rust with Tauri, in `rust/` beside the Swift code.
- The page talks to the app through one small bridge with the same messages on both sides.
- Shared test files with expected results, run by both the Swift and Rust tests, catch drift.
- Official llama.cpp builds, pinned by checksum.
- Per system: hardware and memory detection, `.gguf` file association, and a lock on the engine.
- Order: Linux, then Windows. x86_64 first.

## Left to the builder
The Linux and Windows locking mechanisms, chosen by a short trial each. A system does not ship until its lock passes the same checks `check-mac.py` runs.

## Testing
Automated tests run on Linux and Windows. The windows also need checking by hand on a real machine of each; until then they are marked untested.
