#!/bin/bash
# Run from the monorepo or server directory. Fixed offline host tools on the Apple Silicon builder.
set -eu
umask 077
: "${ZIG_BIN:?absolute path to the approved zig 0.14.1 binary required}"
[[ "$ZIG_BIN" = /* && "$("$ZIG_BIN" version)" = 0.14.1 ]] || { echo "Invalid toolchain, build mode or output directory" >&2; exit 2; }
[[ "$(rustc --version)" == 'rustc 1.97.1 '* ]] || { echo "Invalid toolchain, build mode or output directory" >&2; exit 2; }
[[ $# -ge 1 && $# -le 2 && "$1" = /* && ! -e "$1" && ! -L "$1" ]] || { echo "Invalid toolchain, build mode or output directory" >&2; exit 2; }
[[ $# -eq 1 || "$2" = --node-only || "$2" = --worker-only || "$2" = --handoff ]] || { echo "Invalid toolchain, build mode or output directory" >&2; exit 2; }
out=$1
work=$(mktemp -d /private/tmp/oa-network-cross.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
export ZIG_LOCAL_CACHE_DIR="$work/local" ZIG_GLOBAL_CACHE_DIR="$work/global"
export CC_x86_64_unknown_linux_musl="$work/cc" AR_x86_64_unknown_linux_musl="$work/ar"
cat > "$work/cc" <<'WRAPPER'
#!/bin/bash
args=()
for a in "$@"; do [[ "$a" = --target=x86_64-unknown-linux-musl ]] || args+=("$a"); done
exec "$ZIG_BIN" cc -target x86_64-linux-musl "${args[@]}"
WRAPPER
printf '#!/bin/bash\nexec "$ZIG_BIN" ar "$@"\n' > "$work/ar"
chmod 700 "$work/cc" "$work/ar"
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER="$(rustc --print sysroot)/lib/rustlib/aarch64-apple-darwin/bin/rust-lld"
# Keep build roots out of the operator test binaries.
workspace=$(cd "$(dirname "$0")/../.." && pwd -P)
[[ -f "$workspace/core/agent-runtime/Cargo.toml" && -f "$workspace/services/worker/Cargo.toml" ]] || exit 2
cd "$workspace"
cargo_home=${CARGO_HOME:-"$HOME/.cargo"}
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C linker-flavor=ld.lld -C strip=symbols --remap-path-prefix=$work=/orange-build --remap-path-prefix=$cargo_home=/cargo --remap-path-prefix=$PWD=/orange"
export CFLAGS_x86_64_unknown_linux_musl="-ffile-prefix-map=$work=/orange-build -ffile-prefix-map=$cargo_home=/cargo -ffile-prefix-map=$PWD=/orange"
export CARGO_NET_OFFLINE=true CARGO_INCREMENTAL=0 CARGO_BUILD_JOBS=2 CARGO_PROFILE_DEV_DEBUG=0
export CARGO_TARGET_DIR="$work/target"
target=x86_64-unknown-linux-musl
if [[ "${2:-}" = --handoff ]]; then
  cargo build --offline --locked -p orange-worker --bin orange-worker --bin orange-personal-node --target "$target"
  artifacts=(orange-worker orange-personal-node)
elif [[ "${2:-}" = --node-only ]]; then
  cargo build --offline --locked -p orange-worker --bin orange-personal-node --target "$target"
  artifacts=(orange-personal-node)
elif [[ "${2:-}" = --worker-only ]]; then
  cargo build --offline --locked -p orange-worker --bin orange-worker --target "$target"
  artifacts=(orange-worker)
else
  cargo build --offline --locked -p network-coordinator --bin network-coordinator --example owned-link --target "$target"
  artifacts=(network-coordinator examples/owned-link)
fi
mkdir -m 700 "$out"
names=()
for rel in "${artifacts[@]}"; do
  binary="$CARGO_TARGET_DIR/$target/debug/$rel"
  if LC_ALL=C grep -aFq -e "$work/" -e "$HOME/" -e "$PWD/" "$binary"; then
    echo 'Unexpected developer path in Linux executable' >&2
    exit 1
  fi
  cp -n "$binary" "$out/"
  names+=("${rel##*/}")
done
(cd "$out"; shasum -a 256 "${names[@]}")
