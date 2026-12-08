#!/usr/bin/env python3
"""Wrap executables and #! scripts in a relocated macOS Nix store with self-locating Mach-O launchers."""

import argparse
import os
import shutil
import stat
import sys
from pathlib import Path

MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce",
    b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf",
    b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe",
    b"\xbe\xba\xfe\xca",
}


def file_kind(path: Path) -> str:
    if path.is_symlink() or not path.is_file():
        return "other"
    mode = path.stat().st_mode
    if not (mode & (stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)):
        return "other"
    try:
        with path.open("rb") as f:
            head = f.read(4)
    except OSError:
        return "other"
    if head in MACHO_MAGICS:
        return "macho"
    if head.startswith(b"#!"):
        return "shebang"
    return "other"


def build_lib_farm(store_root: Path) -> Path:
    farm = store_root / ".reloc-libs"
    farm.mkdir(exist_ok=True)
    count = 0
    for root, _, files in os.walk(store_root):
        rpath = Path(root)
        if farm in rpath.parents or rpath == farm:
            continue
        for fname in sorted(files):
            if not fname.endswith(".dylib"):
                continue
            p = rpath / fname
            link = farm / fname
            if link.exists() or link.is_symlink():
                continue
            rel = os.path.relpath(p, farm)
            link.symlink_to(rel)
            count += 1
    print(f"[farm] linked {count} .dylib entries into {farm.relative_to(store_root)}")
    return farm


def wrap_store(
    store_root: Path,
    launcher_bin: Path,
    orig_prefix: str,
    use_lib_farm: bool,
    wrap_macho: bool,
) -> None:
    prefix = orig_prefix.rstrip("/") + "/"
    farm = build_lib_farm(store_root) if use_lib_farm else None

    candidates: list[tuple[Path, str]] = []
    for root, _, files in os.walk(store_root):
        rpath = Path(root)
        if farm and (farm in rpath.parents or rpath == farm):
            continue
        if rpath.name != "bin":
            continue
        for fname in sorted(files):
            if fname.startswith("."):
                continue
            p = rpath / fname
            k = file_kind(p)
            if k == "shebang" or (k == "macho" and wrap_macho):
                candidates.append((p, k))

    wrapped = 0
    for p, kind in candidates:
        parent = p.parent
        orig_mode = p.stat().st_mode
        if not (orig_mode & stat.S_IWUSR):
            p.chmod(orig_mode | stat.S_IWUSR)

        hidden = parent / f".{p.name}.real"
        cfg = parent / f".{p.name}.reloc"

        if kind == "shebang":
            first_line = p.read_bytes().splitlines()[0].decode("utf-8", errors="replace")
            shebang = first_line[2:].strip()
            parts = shebang.split(None, 1)
            interp = parts[0]
            interp_arg = parts[1] if len(parts) > 1 else ""
            if not interp.startswith(prefix):
                continue
            interp_rel_store = interp[len(prefix) :]
            interp_target = store_root / interp_rel_store
            # If the interpreter itself is being wrapped, keep pointing at its entrypoint
            interp_rel = os.path.relpath(interp_target, parent)
            p.rename(hidden)
            shutil.copy2(launcher_bin, p)
            p.chmod(0o755)
            lines = [
                "mode=script",
                f"target=.{p.name}.real",
                f"interp={interp_rel}",
            ]
            if interp_arg:
                lines.append(f"interp_arg={interp_arg}")
            if farm:
                lines.append(f"lib_dir={os.path.relpath(farm, parent)}")
            cfg.write_text("\n".join(lines) + "\n")
            print(f"[wrapped script] {p.relative_to(store_root)} -> interp={interp_rel}")
            wrapped += 1
        elif kind == "macho":
            p.rename(hidden)
            shutil.copy2(launcher_bin, p)
            p.chmod(0o755)
            lines = [
                "mode=bin",
                f"target=.{p.name}.real",
            ]
            if farm:
                lines.append(f"lib_dir={os.path.relpath(farm, parent)}")
            cfg.write_text("\n".join(lines) + "\n")
            print(f"[wrapped macho]  {p.relative_to(store_root)}")
            wrapped += 1

    print(f"Total wrapped entrypoints: {wrapped}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("store_root", type=Path)
    ap.add_argument("--launcher", type=Path, required=True)
    ap.add_argument("--orig-prefix", default="/nix/store")
    ap.add_argument("--scripts-only", action="store_true", help="Only wrap #! scripts (hybrid with @loader_path binaries)")
    ap.add_argument("--no-lib-farm", action="store_true", help="Do not set DYLD_LIBRARY_PATH")
    args = ap.parse_args()

    wrap_store(
        store_root=args.store_root.resolve(),
        launcher_bin=args.launcher.resolve(),
        orig_prefix=args.orig_prefix,
        use_lib_farm=not args.no_lib_farm,
        wrap_macho=not args.scripts_only,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
