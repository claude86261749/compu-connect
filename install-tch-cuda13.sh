#!/usr/bin/env bash
set -euo pipefail
{

RUST_VERSION="1.100.1"
TCH_VERSION="0.28.0"
TORCH_VERSION="2.16.0+cu132"
TORCH_INDEX="https://download.pytorch.org/whl/cu132"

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
  build-essential curl ca-certificates python3 python3-venv pkg-config < /dev/null

if [[ ! -x "$HOME/.cargo/bin/rustup" ]]; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | \
    sh -s -- -y --profile minimal --default-toolchain "$RUST_VERSION"
fi
source "$HOME/.cargo/env"
export PATH="$HOME/.cargo/bin:$PATH"
rustup toolchain install "$RUST_VERSION" --profile minimal

TORCH_VENV="${TORCH_VENV:-$HOME/tch-cu132-venv}"
if [[ ! -x "$TORCH_VENV/bin/python" ]]; then
  python3 -m venv "$TORCH_VENV"
fi
export VIRTUAL_ENV="$TORCH_VENV"
export PATH="$VIRTUAL_ENV/bin:$PATH"
"$VIRTUAL_ENV/bin/python" -m pip install --index-url "$TORCH_INDEX" "torch==$TORCH_VERSION"
"$VIRTUAL_ENV/bin/python" -c 'import torch, sys; print("Torch:", torch.__version__); sys.exit(torch.__version__ != sys.argv[1])' "$TORCH_VERSION"

export LIBTORCH_USE_PYTORCH=1
TORCH_LIB="$("$VIRTUAL_ENV/bin/python" -c 'import torch; from pathlib import Path; print(Path(torch.__file__).parent / "lib")')"
export LD_LIBRARY_PATH="$TORCH_LIB${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

PROJECT_DIR="${1:-$HOME/tch-cu132}"
if [[ ! -f "$PROJECT_DIR/Cargo.toml" ]]; then
  cargo new "$PROJECT_DIR"
fi
cat > "$PROJECT_DIR/rust-toolchain.toml" <<EOF
[toolchain]
channel = "$RUST_VERSION"
profile = "minimal"
EOF
cd "$PROJECT_DIR"
cargo add "tch@=$TCH_VERSION"
cargo build

cat <<EOF

Project ready: $PROJECT_DIR
$(rustc --version)
$(cargo --version)
tch: $TCH_VERSION
For future shells, add these lines to your shell RC:
  export VIRTUAL_ENV="$VIRTUAL_ENV"
  export PATH="$HOME/.cargo/bin:$VIRTUAL_ENV/bin:\$PATH"
  export LIBTORCH_USE_PYTORCH=1
  export LD_LIBRARY_PATH="$TORCH_LIB\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
EOF

}
