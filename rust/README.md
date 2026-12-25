# Guffy for Windows and Linux

`core/` is a port of `Sources/GuffyCore`; `app/` is the window (Tauri), showing the same
`popup.html` as the Mac app. The Mac app stays Swift. When you change one core, change the other
and run `scripts/compare-cores.py`.

Build, on the system you're building for:

    scripts/get-engine-other.sh linux      # or windows
    cd rust/app && cargo tauri build       # needs: cargo install tauri-cli

State:

- Linux: not yet built or run on Linux. The engine box (`core/src/lock.rs`, Landlock and seccomp,
  kernel 5.13 or later) has to pass `scripts/check-box.py` before a release. Unlike the Mac box, it
  lets the engine start system programs, which stay inside the same box.
- Windows: shows what's in a file. Loading is off until an engine box exists for Windows.
- x86_64 only, processor only (no graphics card).
