# mac-relocatable-nix-launcher

Self-locating Mach-O userspace launchers (`_NSGetExecutablePath`) for relocatable Nix binaries and `#!` scripts on macOS.

Part of the [`smorinlabs/mac-relocatable-nix`](https://github.com/smorinlabs/mac-relocatable-nix) experiment series.

## Inspiration

This experiment is the macOS port of the TacoSprint 2026 userspace launcher approach developed alongside Farid Zakaria:

- [`alurm/relocatable-nix`](https://github.com/alurm/relocatable-nix) — Alan Urmancheev's self-locating launcher for Linux Nix executables and `#!` scripts
- [*TacoSprint 2026: making Nix more relocatable, fixing shebangs and sending my first kernel patch*](https://alurm.github.io/blog/2026-06-26-tacosprint.html) (Jun 26, 2026)
- Farid Zakaria's [*Nix needs relocatable binaries*](https://fzakaria.com/2026/06/21/nix-needs-relocatable-binaries) (Jun 21, 2026)

On Linux, `alurm/relocatable-nix` wraps every executable and `#!` script in a tiny binary that reads `/proc/self/exe` and runs `ld.so --library-path <symlink-farm> --argv0 <orig> <target>`, with the major caveat that `/proc/self/exe` then points to `ld.so`.

## Approach

`src/launcher.c` compiles into a single 34 KB signed Mach-O binary (`reloc-launcher`) that can be copied over any entrypoint in `bin/` without recompiling or re-signing target binaries:

1. `scripts/wrap_store.py` builds a relative `.reloc-libs/` symlink farm of `.dylib` files in the relocated store.
2. For each Mach-O binary in `bin/`, it moves `foo` to `.foo.real`, copies `reloc-launcher` to `foo`, and writes a tiny sidecar `.foo.reloc` specifying `mode=bin`, `target=.foo.real`, and `lib_dir=../../.reloc-libs`.
3. For each `#!` script pointing into the store prefix, it moves `demo.sh` to `.demo.sh.real`, copies `reloc-launcher` to `demo.sh`, and writes `.demo.sh.reloc` with `mode=script`, `interp=<relative path to interpreter>`, and optional `interp_arg`.
4. At runtime, `reloc-launcher` calls `_NSGetExecutablePath()` + `realpath()`, reads its adjacent `.reloc` sidecar, sets `DYLD_LIBRARY_PATH` to the resolved symlink farm, and calls `execv()` directly on the real binary or script interpreter.

Because macOS uses system `/usr/lib/dyld` and honors `DYLD_LIBRARY_PATH` ahead of absolute `LC_LOAD_DYLIB` paths for non-SIP binaries, this experiment requires **zero binary patching** (`install_name_tool` is never called).

## Running the Experiment

```bash
./run_all.sh
```

Or run each harness individually:

```bash
./synthetic/run_synthetic.sh   # Requires only Xcode Command Line Tools (no Nix needed)
./real-nix/run_real_nix.sh     # Copies jq and bash closures from local /nix/store
```

## Observed Results

Measured on **macOS 27.2.1** (`Darwin 27.2.0`, Apple Silicon `arm64`, `Nix 2.31.6`):

| Test Case | Outcome | Observed Detail |
|---|---|---|
| Synthetic unpatched binary (orig store deleted) | **PASS** (`exit=0`) | `otool -L .app.real` still points to the deleted original store, yet `dyld` loaded `libgreet.dylib` from the relocated store via `DYLD_LIBRARY_PATH`. |
| Synthetic `#!` script (orig store deleted) | **PASS** (`exit=0`) | Launcher resolved relative interpreter and ran cleanly. |
| Second move (`mv moved moved-again`) | **PASS** (`exit=0`) | Both wrapped binary and wrapped `#!` script worked immediately with no re-wrapping. |
| Real `/nix/store` `jq` + `bash` + `bashbug` + `demo.sh` (57 `.dylib` symlinks, 11 wrapped entrypoints) under `sandbox-exec` blocking `/nix/store` | **PASS** (`exit=0`) | Unpatched `jq` loaded only relocated `libjq.1.dylib` and `libonig.5.dylib` (**`real_nix_store_loads=0`**); `demo.sh` ran relocated `bash` and piped into relocated `jq`. |
| SIP boundary (`/bin/sh` child process) | **STRIPPED, THEN RECOVERED** | `/bin/sh` stripped `DYLD_LIBRARY_PATH` (`DYLD=STRIPPED`), as expected under SIP, but invoking the wrapped `jq` launcher from inside `/bin/sh` re-injected `DYLD_LIBRARY_PATH` and succeeded (`survived`). |
| Nested `#!` script (`caller.sh` -> `demo.sh` -> `bash`) | **PASS** (`exit=0`) | Because `demo.sh` was replaced by a real Mach-O launcher binary, XNU allowed another `#!` script to use `demo.sh` as its interpreter—bypassing XNU's prohibition on recursive `#!` scripts. |

## Takeaways & Trade-Offs

- **Cleaner than Linux `ld.so` wrapping:** `_NSGetExecutablePath()` points to `.app.real` (the real binary, not a dynamic linker) and `argv[0]` is preserved (`.../bin/app`).
- **Remaining caveats of pure `DYLD_LIBRARY_PATH`:**
  - A flat `.reloc-libs/` symlink farm risks filename collisions if two packages in one closure need different versions of the same `.dylib` soname.
  - `DYLD_LIBRARY_PATH` leaks to non-SIP child processes and gets stripped across SIP boundaries (`/bin/sh`, `/usr/bin/env`).
  - `_NSGetExecutablePath()` reports `.app.real` instead of `app`.
- **Best practical macOS hybrid:** combine [`mac-relocatable-nix-macho-rpath`](https://github.com/smorinlabs/mac-relocatable-nix-macho-rpath) (`@loader_path` for Mach-O binaries) with this repo's `--scripts-only --no-lib-farm` mode for `#!` scripts—eliminating both `DYLD_LIBRARY_PATH` and the symlink farm completely.
