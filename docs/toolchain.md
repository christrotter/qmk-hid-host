# Toolchain versions: what's supported, and how to check it (plan, 2026-12-21)

Not built yet. The idea is in the firmware's `improvements.md` (Ideas, Host and WLED). This is the context for the session that builds it.

## Why

Nothing in the repo says which Swift, Xcode or Rust it builds with; each Mac uses whatever it has. On 2026-12-21 the other Mac's `./pipeline.sh check` failed in `check-swift`:

```
macos/Layers.swift:355:13: error: the compiler is unable to type-check this expression in reasonable time
```

on `BaseLayer.differences`, one long `+` chain of `(0..<n).filter { ... }.map { ... }` arrays. Swift 6.4.2 (this Mac) type-checks it in under 50 ms; 6.2.4 (the other Mac) gives up. Fixed in `f2e0e00` by building the list with loops; the other Mac's `check` then passed.

Timing expressions on the newer compiler doesn't catch this: `swiftc -typecheck -Xfrontend -warn-long-expression-type-checking=50` on the old code flagged only `Keycodes.swift:9` (the generated table, ~240 ms), not the expression that failed. The only real check is compiling with the oldest supported compiler.

## The two Macs (2026-12-21)

| | this Mac (home base) | the other Mac |
|---|---|---|
| macOS | 27.0.1 | 27.2.1 |
| developer dir | `/Library/Developer/CommandLineTools` (Xcode.app also installed, Swift 6.4.4) | `/Library/Developer/CommandLineTools`, no Xcode |
| Swift | 6.4.2 (driver 1.168.6) | 6.2.4 (driver 1.127.15) |
| Command Line Tools | 6.4-era | 26.3.0 |
| Rust / cargo | 1.100.0 (Homebrew) | 1.93.1 (Homebrew) |

Rust 1.93.1 passed `cargo check` there, so nothing needs newer Rust yet. Both use Homebrew Rust, not rustup, so `cargo +<version>` isn't available without installing rustup.

Already pinned: the oldest macOS the app *runs* on, `MACOS_MIN=13.0` in `install.sh` (`swiftc -target`, `LSMinimumSystemVersion`). Since `f2e0e00`, `./pipeline.sh check` prints the Swift and developer dir it used (`swift 6.4.2 (/Library/Developer/CommandLineTools)`).

To read a Mac's versions:

```sh
sw_vers -productVersion; xcode-select -p; swiftc --version
xcodebuild -version 2>/dev/null; pkgutil --pkg-info=com.apple.pkg.CLTools_Executables 2>/dev/null | grep version
rustc --version; cargo --version
```

## The plan

1. **The spec**: a file in the repo (e.g. `toolchain.env`, sourced by the scripts) with the minimum Swift, Rust and the build Mac's macOS, the oldest of the Macs in use: Swift 6.2.4, Rust 1.93.1 from the table above. `MACOS_MIN` (the app's runtime minimum) stays where it is, or moves there too. Set `rust-version = "1.93"` in `Cargo.toml` so cargo refuses an older Rust itself. README says what's supported and links here.
2. **The install test**: a `./pipeline.sh toolchain` stage, the first thing `check` (and so `deploy`) runs, and also run by `install.sh` before it builds: compares `swiftc --version` and `rustc --version` with the spec and fails with "Swift X found, Y required" and how to update (`softwareupdate --list`, the Command Line Tools; `brew upgrade rust`). One line per the pipeline's rules, detail in `target/pipeline/toolchain.log`.
3. **Catching it ahead of time**: keep the oldest supported Command Line Tools installed on this Mac beside the current ones (developer.apple.com downloads, unpacked to their own folder), and have `check-swift` also type-check with them (`DEVELOPER_DIR=<path> swiftc -typecheck ...`, the path in the spec file; skipped with a note when it isn't installed). Same for Rust if it ever matters (rustup's `cargo +1.93.1 check`). Raising a minimum then means updating the other Mac's tools first.
