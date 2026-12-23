#!/usr/bin/env bash
set -euo pipefail
{

if [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
  echo "This installer supports Linux x86_64 only." >&2
  exit 1
fi
if ! command -v apt-get >/dev/null; then
  echo "This installer requires apt-get (Ubuntu/Debian)." >&2
  exit 1
fi
if ! command -v nvidia-smi >/dev/null || ! nvidia-smi >/dev/null 2>&1; then
  echo "A working NVIDIA driver with CUDA 13 support is required." >&2
  exit 1
fi

SUDO=()
if [[ $(id -u) -ne 0 ]]; then
  command -v sudo >/dev/null || { echo "Run as root or install sudo." >&2; exit 1; }
  SUDO=(sudo)
fi
"${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get update -qq < /dev/null
"${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
  build-essential curl ca-certificates unzip pkg-config < /dev/null

if [[ ! -x "$HOME/.cargo/bin/cargo" ]]; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
fi
source "$HOME/.cargo/env"

LIBTORCH_ROOT="${LIBTORCH_ROOT:-$HOME/libtorch-2.13.0-cu130}"
if [[ ! -f "$LIBTORCH_ROOT/libtorch/lib/libtorch_cuda.so" ]]; then
  mkdir -p "$LIBTORCH_ROOT"
  ARCHIVE="$LIBTORCH_ROOT/libtorch-cu130.zip"
  curl -fL 'https://download.pytorch.org/libtorch/cu130/libtorch-shared-with-deps-2.13.0%2Bcu130.zip' \
    -o "$ARCHIVE"
  unzip -q "$ARCHIVE" -d "$LIBTORCH_ROOT"
  rm -f "$ARCHIVE"
fi
export LIBTORCH="$LIBTORCH_ROOT/libtorch"
export LD_LIBRARY_PATH="$LIBTORCH/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

PROJECT_DIR="${1:-$HOME/tch-cu130}"
if [[ ! -f "$PROJECT_DIR/Cargo.toml" ]]; then
  cargo new "$PROJECT_DIR"
fi
cd "$PROJECT_DIR"
cargo add tch@0.26.0
cargo build

cat <<EOF

Project ready: $PROJECT_DIR
For future shells, add these lines to your shell RC:
  export LIBTORCH="$LIBTORCH"
  export LD_LIBRARY_PATH="\$LIBTORCH/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
EOF

}
