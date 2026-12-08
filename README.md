# mac-relocatable-nix-launcher

**Outcome:** A single 34,528-byte self-locating Mach-O launcher binary (`reloc-launcher`) relocates both unmodified Nix Mach-O executables and `#!` scripts on stock Apple Silicon macOS without editing target binaries or changing the kernel. Across a real `jq` and `bash` closure copied out of `/nix/store`, all 11 wrapped entrypoints—including `#!` scripts and a nested `#!` script—ran cleanly under a kernel sandbox blocking `/nix/store`. However, using a flat `.reloc-libs` symlink farm with `DYLD_LIBRARY_PATH` introduces library filename-collision risk and environment leakage to non-SIP child processes.

This repository is Experiment 2 of five in the [`smorinlabs/mac-relocatable-nix`](https://github.com/smorinlabs/mac-relocatable-nix) series, which tests whether Linux relocatable-Nix strategies work on macOS.

## Inspiration and Context

This experiment is the macOS port of the TacoSprint 2026 userspace launcher approach developed by Alan Urmancheev alongside Farid Zakaria:

- [`alurm/relocatable-nix`](https://github.com/alurm/relocatable-nix), the Linux tool that replaces Nix executables and `#!` scripts with tiny self-locating launchers.
- [*TacoSprint 2026: making Nix more relocatable, fixing shebangs and sending my first kernel patch*](https://alurm.github.io/blog/2026-06-26-tacosprint.html) (June 26, 2026), Alan Urmancheev's write-up comparing kernel `$ORIGIN` patches against userspace launchers.
- [*Nix needs relocatable binaries*](https://fzakaria.com/2026/06/21/nix-needs-relocatable-binaries) (June 21, 2026), Farid Zakaria's problem statement.

On Linux, `alurm/relocatable-nix` reads `/proc/self/exe` (the kernel symlink to the running executable) and executes `ld.so --library-path <symlink-farm> --argv0 <orig> <target>`. Because Linux runs the dynamic linker as the main image, `/proc/self/exe` points to `ld.so` instead of the real binary, which breaks self-locating programs.

On macOS, `dyld` (the fixed system dynamic linker) checks `DYLD_LIBRARY_PATH` (the environment variable listing directories to search before linked library paths) ahead of absolute `LC_LOAD_DYLIB` paths for non-SIP binaries. That lets the macOS launcher call `execv` directly on the real binary instead of invoking a dynamic linker.

## How the Experiment Works

`src/launcher.c` compiles into one 34,528-byte (about 34 KB) Mach-O binary (`reloc-launcher`) that is small enough to copy across entrypoints without recompiling or re-signing target binaries. The setup script `scripts/wrap_store.py` prepares a relocated store in three steps:

1. Builds a relative `.reloc-libs/` symlink farm containing symlinks to every `.dylib` shared library in the relocated store.
2. For each Mach-O binary in `bin/`, renames `foo` to `.foo.real`, copies `reloc-launcher` to `foo`, and writes a sidecar configuration file `.foo.reloc` containing `mode=bin`, `target=.foo.real`, and `lib_dir=../../.reloc-libs`.
3. For each `#!` script in `bin/` whose interpreter starts with the store prefix, renames `demo.sh` to `.demo.sh.real`, copies `reloc-launcher` to `demo.sh`, and writes `.demo.sh.reloc` containing `mode=script`, `target=.demo.sh.real`, `interp=<relative path to interpreter>`, and optional `interp_arg`.

The sequence below shows how a call flows at runtime without patching the target binary's Mach-O headers.

```text
[Caller] --execv(".../bin/jq")--> [reloc-launcher at bin/jq]
                                       |
      1. _NSGetExecutablePath() + realpath() finds own directory
      2. Reads adjacent sidecar bin/.jq.reloc
      3. Prepends resolved .reloc-libs/ to DYLD_LIBRARY_PATH
                                       |
                                       +--execv(".../bin/.jq.real", orig argv[0])--> [Real unpatched jq]
```

Reading: `install_name_tool` is never invoked, `argv[0]` stays `.../bin/jq`, and `_NSGetExecutablePath()` inside the target points to `.../bin/.jq.real` (the real binary rather than a dynamic linker, though its basename has the `.real` suffix).

## Prerequisites and Verification

The experiment includes two test harnesses:

- **Synthetic store fixture (`synthetic/run_synthetic.sh`):** Requires only macOS Xcode Command Line Tools (`clang`, `otool`, and `python3`). It builds a mock store tree, moves it once, deletes the original store, wraps it, runs both the binary and `#!` script, and then moves the wrapped tree a second time (`mv moved moved-again`) to prove location independence.
- **Real Nix closure fixture (`real-nix/run_real_nix.sh`):** Additionally requires Nix and existing `jq` and `bash-interactive` packages in `/nix/store`. Every check runs inside `sandbox-exec` (the macOS Seatbelt sandbox CLI) denying both `file-read*` and `process-exec*` on `/nix/store`, and verifies zero `/nix/store` loads via `DYLD_PRINT_LIBRARIES=1`.

Run both harnesses with one command, or run either harness individually:

```bash
./run_all.sh
./synthetic/run_synthetic.sh
./real-nix/run_real_nix.sh
```

How success is observed: the command exits with status `0`, `otool -L` confirms the hidden `.app.real` binary still contains the deleted original path, `DYLD_PRINT_LIBRARIES=1` reports `real_nix_store_loads=0`, and both the wrapped `#!` script and nested `#!` script print valid JSON output.

## Observed Results

All measurements below were observed on **macOS 27.2.1** (`Darwin 27.2.0`, Apple Silicon `arm64`, System Integrity Protection enabled, `Nix 2.31.6`). The table answers how well self-locating Mach-O launchers handle unpatched binaries, `#!` scripts, store moves, and SIP boundaries.

| Test case | Expected | Observed outcome | Key evidence |
|---|---|---|---|
| Synthetic unpatched binary after deleting original store | Pass | Pass (`exit=0`) | `otool -L .app.real` still referenced the deleted store, but `dyld` loaded `libgreet.dylib` from the relocated `.reloc-libs` farm. |
| Synthetic `#!` script after deleting original store | Pass | Pass (`exit=0`) | Launcher resolved the relative interpreter path from `_NSGetExecutablePath()` and executed it. |
| Second relocation (`mv moved moved-again`) | Pass | Pass (`exit=0`) | Both wrapped binary and wrapped `#!` script ran immediately without re-wrapping. |
| Real `/nix/store` `jq`, `bash`, `bashbug`, and `demo.sh` under `sandbox-exec` (57 `.dylib` symlinks linked; 11 entrypoints wrapped) | Pass | Pass (`exit=0`) | Unpatched `jq` loaded only relocated `libjq.1.dylib` and `libonig.5.dylib` (`real_nix_store_loads=0`). Wrapped `demo.sh` invoked wrapped `bash` and piped into wrapped `jq`. |
| SIP child-process boundary (`/bin/sh` invoked inside relocated `bash`) | Stripped, then recovered | Stripped, then recovered (`exit=0`) | SIP-protected `/bin/sh` cleared `DYLD_LIBRARY_PATH` (`DYLD=STRIPPED`), but invoking the wrapped `jq` launcher from inside `/bin/sh` re-injected `DYLD_LIBRARY_PATH` and printed `survived`. |
| Nested `#!` script (`caller.sh` -> `#!demo.sh` -> `bash`) | Pass | Pass (`exit=0`) | Because `demo.sh` was replaced by a real Mach-O binary, XNU accepted `demo.sh` as a `#!` interpreter—bypassing XNU's prohibition on recursive `#!` scripts. |

Reading: self-locating Mach-O launchers relocate both unmodified binaries and `#!` scripts on stock macOS, recover cleanly across SIP `/bin/sh` boundaries when calling wrapped entrypoints, and uniquely restore recursive `#!` support on XNU.

## Trade-Offs and Limits

- **Flat symlink farm collisions:** Placing all `.dylib` symlinks into one `.reloc-libs/` directory fails if two packages inside the same closure require different versions of a shared library that share the same filename.
- **Environment leakage:** Setting `DYLD_LIBRARY_PATH` exposes the store's shared libraries to any non-SIP child process spawned by the wrapped binary.
- **Executable basename change:** Inside the target process, `_NSGetExecutablePath()` reports `.foo.real` instead of `foo`, which can affect tools that inspect their own executable filename (rather than `argv[0]`).
- **Hardcoded data strings:** Launchers do not rewrite absolute `/nix/store` data or config paths compiled into binaries.

## Recommended Hybrid Usage

To eliminate both `DYLD_LIBRARY_PATH` and the flat `.reloc-libs/` farm completely, combine [`smorinlabs/mac-relocatable-nix-macho-rpath`](https://github.com/smorinlabs/mac-relocatable-nix-macho-rpath) (`@loader_path` for Mach-O binaries) with this script's `--scripts-only --no-lib-farm` flags so only `#!` scripts receive compiled Mach-O launchers.
