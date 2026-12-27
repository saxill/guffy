# Guffy for Windows and Linux

`core/` is a port of `Sources/GuffyCore`; `app/` is the window (Tauri), showing the same
`popup.html` as the Mac app. The Mac app stays Swift. When you change one core, change the other
and run `scripts/compare-cores.py`.

Build, on the system you're building for:

    scripts/get-engine-other.sh linux      # or windows
    cd rust/app && cargo tauri build       # needs: cargo install tauri-cli

State:

- Linux: tried on one Ubuntu 26.04 laptop. The engine box (`core/src/lock.rs`, Landlock and seccomp,
  kernel 5.13 or later) passes `scripts/check-box.py`. Unlike the Mac box, it lets the engine start
  system programs, which stay inside the same box.
- On Linux the graphics card is used through Vulkan. For that the box lets the engine open the
  graphics devices that compute (not the ones that drive the screen), which gives a hostile model
  file more of the system to attack. If the engine dies while loading, Guffy tries once more without
  the card.
- Windows: shows what's in a file. Loading is off until an engine box exists for Windows.
- x86_64 only. On Windows, processor only.
