# SPDX-License-Identifier: GPL-3.0-only
"""Keep build account names out of Rust file!() and panic locations."""

from pathlib import Path


def remap_rust_paths(env, root, *extra_flags):
    # Match Cargo's precedence. Encoded arguments also cover home directories
    # containing spaces, which cannot be represented in plain RUSTFLAGS.
    encoded = env.get("CARGO_ENCODED_RUSTFLAGS")
    if encoded is None:
        flags = env.get("RUSTFLAGS", "").split()
    else:
        flags = encoded.split("\x1f") if encoded else []
    flags.extend(extra_flags)
    home = Path.home()
    paths = [
        (home, "builder"),
        (Path(env.get("CARGO_HOME") or home / ".cargo"), "cargo"),
        (Path(env.get("RUSTUP_HOME") or home / ".rustup"), "rustup"),
        (root, "flashlink"),
    ]
    # rustc uses the last matching prefix, so the project may be under HOME.
    for directory, label in paths:
        directory = directory.resolve()
        if directory.parent != directory:
            flags.append(f"--remap-path-prefix={directory}={label}")
    env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(flags)
