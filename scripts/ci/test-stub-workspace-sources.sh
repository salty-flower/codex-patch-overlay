#!/usr/bin/env bash
set -euo pipefail

script="${1:-scripts/ci/stub-workspace-sources.py}"
script="$(realpath "$script")"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
export CARGO_HOME="$tmp_dir/cargo-home"
mkdir -p "$CARGO_HOME"

ws="$tmp_dir/ws"
mkdir -p \
  "$ws/alpha/src/bin" \
  "$ws/alpha-macros/src" \
  "$ws/custom-lib"

cat > "$ws/Cargo.toml" <<'EOF'
[workspace]
members = ["alpha", "alpha-macros", "custom-lib"]
resolver = "2"
EOF

cat > "$ws/alpha/Cargo.toml" <<'EOF'
[package]
name = "codex-alpha"
version = "0.1.0"
edition = "2024"
build = "build.rs"

[dependencies]
codex-alpha-macros = { path = "../alpha-macros" }
codex-custom-lib = { path = "../custom-lib" }

[[bin]]
name = "codex-alpha-bin"
path = "src/bin/runner.rs"
EOF

cat > "$ws/alpha/build.rs" <<'EOF'
fn main() {
    compile_error!("real build.rs must be replaced in Stage 1");
}
EOF
cat > "$ws/alpha/src/lib.rs" <<'EOF'
mod extra;
pub fn real() {
    compile_error!("real lib.rs must be replaced in Stage 1");
}
EOF
cat > "$ws/alpha/src/extra.rs" <<'EOF'
compile_error!("unreferenced sibling module must be removed in Stage 1");
EOF
cat > "$ws/alpha/src/bin/runner.rs" <<'EOF'
fn main() {
    compile_error!("real bin must be replaced in Stage 1");
}
EOF

cat > "$ws/alpha-macros/Cargo.toml" <<'EOF'
[package]
name = "codex-alpha-macros"
version = "0.1.0"
edition = "2024"

[lib]
proc-macro = true
EOF
cat > "$ws/alpha-macros/src/lib.rs" <<'EOF'
compile_error!("real proc-macro must be replaced in Stage 1");
EOF

cat > "$ws/custom-lib/Cargo.toml" <<'EOF'
[package]
name = "codex-custom-lib"
version = "0.1.0"
edition = "2024"

[lib]
path = "lib.rs"
EOF
cat > "$ws/custom-lib/lib.rs" <<'EOF'
compile_error!("real custom lib path must be replaced in Stage 1");
EOF

cargo generate-lockfile --manifest-path "$ws/Cargo.toml" --offline 2>/dev/null || \
  cat > "$ws/Cargo.lock" <<'EOF'
version = 4

[[package]]
name = "codex-alpha"
version = "0.1.0"
dependencies = [
 "codex-alpha-macros",
 "codex-custom-lib",
]

[[package]]
name = "codex-alpha-macros"
version = "0.1.0"

[[package]]
name = "codex-custom-lib"
version = "0.1.0"
EOF

meta="$tmp_dir/local-packages.json"
python3 "$script" stub --workspace "$ws" --metadata-out "$meta"

test ! -e "$ws/alpha/src/extra.rs"
test -f "$ws/custom-lib/lib.rs"
cargo build --offline --release --manifest-path "$ws/Cargo.toml"

# Seed synthetic third-party entries with prefix-colliding names (`codex-alpha-ext` vs `codex-alpha`)
# to verify clean-target removes only exact local workspace crates and preserves third-party crates.
hash="0123456789abcdef"
mkdir -p \
  "$ws/target/release/.fingerprint/codex-alpha-ext-${hash}" \
  "$ws/target/release/build/codex-alpha-ext-${hash}"
touch \
  "$ws/target/release/deps/libcodex_alpha_ext-${hash}.rlib" \
  "$ws/target/release/deps/libserde-${hash}.rlib"

python3 "$script" clean-target --target-dir "$ws/target" --metadata "$meta"

# Prefix-colliding third-party artifacts must survive untouched.
test -d "$ws/target/release/.fingerprint/codex-alpha-ext-${hash}"
test -d "$ws/target/release/build/codex-alpha-ext-${hash}"
test -f "$ws/target/release/deps/libcodex_alpha_ext-${hash}.rlib"
test -f "$ws/target/release/deps/libserde-${hash}.rlib"

# Local workspace fingerprints, build dirs, rlibs, proc-macros, and binaries must be gone.
test ! -e "$ws/target/release/codex-alpha-bin"
for pattern in \
  "$ws/target/release/.fingerprint/codex-alpha-"* \
  "$ws/target/release/.fingerprint/codex-alpha-macros-"* \
  "$ws/target/release/.fingerprint/codex-custom-lib-"* \
  "$ws/target/release/build/codex-alpha-"* \
  "$ws/target/release/deps/libcodex_alpha-"* \
  "$ws/target/release/deps/libcodex_alpha_macros-"* \
  "$ws/target/release/deps/libcodex_custom_lib-"* \
  "$ws/target/release/deps/codex_alpha_bin-"*; do
  case "$pattern" in
    *codex-alpha-ext* | *codex_alpha_ext*) continue ;;
  esac
  if [[ -e "$pattern" ]]; then
    echo "FAIL: local artifact survived clean-target: $pattern" >&2
    exit 1
  fi
done

echo "PASS: stub-workspace-sources.py stubbing, build, and collision-safe target pruning verified"
