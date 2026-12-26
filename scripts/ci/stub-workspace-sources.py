#!/usr/bin/env python3
"""Stub local workspace Rust sources for a dependency-only Cargo build and prune dummy outputs.

Stage 1 (`codex-cargo-deps`) runs `stub` after patching Cargo manifests so Cargo compiles the
exact third-party dependency graph without depending on workspace `.rs` sources, then runs
`clean-target` before archiving `target/` so Stage 2 (`codex-patched`) recompiles every real
workspace crate against the prebuilt third-party artifacts.
"""

import argparse
import json
import re
import shutil
import subprocess
import sys
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path
from typing import cast

EXECUTABLE_TARGET_KINDS = frozenset({"bin", "custom-build", "example", "test", "bench"})
CARGO_HASH_SUFFIX = r"[0-9a-f]{16}"


@dataclass(frozen=True)
class LocalPackage:
    name: str
    crate_idents: tuple[str, ...]
    target_names: tuple[str, ...]


class StubArgs(argparse.Namespace):
    command: str = "stub"
    workspace: Path = Path()
    metadata_out: Path = Path()


class CleanArgs(argparse.Namespace):
    command: str = "clean-target"
    target_dir: Path = Path()
    metadata: Path = Path()


def as_table(value: object, context: str) -> Mapping[str, object]:
    if not isinstance(value, dict):
        sys.exit(f"{context}: expected a table")
    table = cast("dict[object, object]", value)
    return {str(key): item for key, item in table.items()}


def as_list(value: object, context: str) -> list[object]:
    if not isinstance(value, list):
        sys.exit(f"{context}: expected a list")
    return list(cast("list[object]", value))


def as_str(table: Mapping[str, object], key: str, context: str) -> str:
    value = table.get(key)
    if not isinstance(value, str):
        sys.exit(f"{context}: missing string field {key!r}")
    return value


def as_str_list(table: Mapping[str, object], key: str, context: str) -> list[str]:
    values: list[str] = []
    for index, raw in enumerate(as_list(table.get(key), f"{context}.{key}")):
        if not isinstance(raw, str):
            sys.exit(f"{context}.{key}[{index}]: expected string")
        values.append(raw)
    return values


def stub_source_for(kinds_and_types: set[str]) -> str:
    if "proc-macro" in kinds_and_types:
        return "#![allow(unused)]\n"
    if kinds_and_types & EXECUTABLE_TARGET_KINDS:
        return "#![allow(unused)]\npub fn main() {}\n"
    return "#![allow(unused)]\n"


def stub_workspace(workspace: Path, metadata_out: Path) -> None:
    workspace_root = workspace.resolve()
    proc = subprocess.run(
        ["cargo", "metadata", "--offline", "--format-version", "1"],
        cwd=workspace_root,
        check=True,
        capture_output=True,
        text=True,
    )
    payload = as_table(cast("object", json.loads(proc.stdout)), "cargo metadata")

    target_files: dict[Path, set[str]] = {}
    local_packages: list[LocalPackage] = []

    for index, raw_pkg in enumerate(as_list(payload.get("packages"), "packages")):
        pkg_ctx = f"packages[{index}]"
        pkg = as_table(raw_pkg, pkg_ctx)
        if pkg.get("source") is not None:
            continue
        manifest_path = Path(as_str(pkg, "manifest_path", pkg_ctx)).resolve()
        if not manifest_path.is_relative_to(workspace_root):
            continue

        pkg_name = as_str(pkg, "name", pkg_ctx)
        crate_idents: set[str] = {pkg_name.replace("-", "_")}
        target_names: set[str] = {pkg_name}

        for t_idx, raw_target in enumerate(
            as_list(pkg.get("targets"), f"{pkg_ctx}.targets")
        ):
            target_ctx = f"{pkg_ctx}.targets[{t_idx}]"
            target = as_table(raw_target, target_ctx)
            target_name = as_str(target, "name", target_ctx)
            src_path = Path(as_str(target, "src_path", target_ctx)).resolve()
            kinds = set(as_str_list(target, "kind", target_ctx))
            crate_types = set(as_str_list(target, "crate_types", target_ctx))

            crate_idents.add(target_name.replace("-", "_"))
            target_names.add(target_name)
            target_files.setdefault(src_path, set()).update(kinds | crate_types)

        local_packages.append(
            LocalPackage(
                name=pkg_name,
                crate_idents=tuple(sorted(crate_idents)),
                target_names=tuple(sorted(target_names)),
            )
        )

    if not local_packages:
        sys.exit(f"no local Cargo packages discovered under {workspace_root}")

    skip_roots = {workspace_root / "target", workspace_root / ".cargo"}
    for rs_file in workspace_root.rglob("*.rs"):
        resolved = rs_file.resolve()
        if any(resolved.is_relative_to(skip) for skip in skip_roots):
            continue
        if resolved not in target_files:
            rs_file.unlink()

    for src_path, kinds_and_types in sorted(target_files.items()):
        src_path.parent.mkdir(parents=True, exist_ok=True)
        _ = src_path.write_text(stub_source_for(kinds_and_types), encoding="utf-8")

    metadata_out.parent.mkdir(parents=True, exist_ok=True)
    serialized = {
        "packages": [
            {
                "name": pkg.name,
                "crate_idents": list(pkg.crate_idents),
                "target_names": list(pkg.target_names),
            }
            for pkg in sorted(local_packages, key=lambda item: item.name)
        ]
    }
    _ = metadata_out.write_text(
        json.dumps(serialized, indent=2) + "\n", encoding="utf-8"
    )


def load_local_packages(metadata_path: Path) -> list[LocalPackage]:
    payload = as_table(
        cast("object", json.loads(metadata_path.read_text(encoding="utf-8"))),
        str(metadata_path),
    )
    packages: list[LocalPackage] = []
    for index, raw_pkg in enumerate(as_list(payload.get("packages"), "packages")):
        ctx = f"packages[{index}]"
        pkg = as_table(raw_pkg, ctx)
        packages.append(
            LocalPackage(
                name=as_str(pkg, "name", ctx),
                crate_idents=tuple(as_str_list(pkg, "crate_idents", ctx)),
                target_names=tuple(as_str_list(pkg, "target_names", ctx)),
            )
        )
    return packages


def remove_path(path: Path) -> None:
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.is_dir():
        shutil.rmtree(path)


def discover_profile_dirs(target_dir: Path) -> list[Path]:
    candidates: list[Path] = []
    for child in target_dir.iterdir():
        if not child.is_dir():
            continue
        if (child / ".fingerprint").is_dir() or (child / "deps").is_dir():
            candidates.append(child)
        for grandchild in child.iterdir():
            if grandchild.is_dir() and (
                (grandchild / ".fingerprint").is_dir() or (grandchild / "deps").is_dir()
            ):
                candidates.append(grandchild)
    return candidates


def clean_target(target_dir: Path, metadata_path: Path) -> None:
    resolved_target = target_dir.resolve()
    if not resolved_target.is_dir():
        sys.exit(f"target directory does not exist: {resolved_target}")

    packages = load_local_packages(metadata_path)
    pkg_names = "|".join(re.escape(pkg.name) for pkg in packages)
    dep_stems = "|".join(
        re.escape(stem)
        for pkg in packages
        for stem in (*pkg.crate_idents, *pkg.target_names)
    )
    pkg_dir_re = re.compile(rf"^(?:{pkg_names})-{CARGO_HASH_SUFFIX}$")
    dep_artifact_re = re.compile(
        rf"^(?:lib)?(?:{dep_stems})-{CARGO_HASH_SUFFIX}(?:\..+)?$"
    )

    top_level_names: set[str] = set()
    for pkg in packages:
        for target_name in pkg.target_names:
            top_level_names.update(
                {target_name, f"{target_name}.d", f"{target_name}.exe"}
            )
        for ident in pkg.crate_idents:
            top_level_names.update(
                {
                    f"lib{ident}.rlib",
                    f"lib{ident}.rmeta",
                    f"lib{ident}.so",
                    f"lib{ident}.dylib",
                    f"lib{ident}.a",
                    f"lib{ident}.d",
                }
            )

    remove_path(resolved_target / ".cargo-lock")
    for profile_dir in discover_profile_dirs(resolved_target):
        remove_path(profile_dir / ".cargo-lock")
        remove_path(profile_dir / "incremental")

        for subdir_name in (".fingerprint", "build"):
            subdir = profile_dir / subdir_name
            if not subdir.is_dir():
                continue
            for entry in subdir.iterdir():
                if pkg_dir_re.match(entry.name):
                    remove_path(entry)

        deps_dir = profile_dir / "deps"
        if deps_dir.is_dir():
            for entry in deps_dir.iterdir():
                if dep_artifact_re.match(entry.name):
                    remove_path(entry)

        examples_dir = profile_dir / "examples"
        if examples_dir.is_dir():
            shutil.rmtree(examples_dir)

        for name in top_level_names:
            candidate = profile_dir / name
            if candidate.exists() or candidate.is_symlink():
                remove_path(candidate)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    stub_parser = subparsers.add_parser(
        "stub", help="Replace local package .rs files with stubs."
    )
    _ = stub_parser.add_argument("--workspace", type=Path, required=True)
    _ = stub_parser.add_argument("--metadata-out", type=Path, required=True)

    clean_parser = subparsers.add_parser(
        "clean-target",
        help="Remove dummy local workspace fingerprints and outputs from Cargo target/.",
    )
    _ = clean_parser.add_argument("--target-dir", type=Path, required=True)
    _ = clean_parser.add_argument("--metadata", type=Path, required=True)

    raw_args = parser.parse_args()
    match cast("str", raw_args.command):
        case "stub":
            args = cast("StubArgs", raw_args)
            stub_workspace(args.workspace, args.metadata_out)
        case "clean-target":
            args = cast("CleanArgs", raw_args)
            clean_target(args.target_dir, args.metadata)
        case other:
            sys.exit(f"unknown subcommand: {other}")


if __name__ == "__main__":
    main()
