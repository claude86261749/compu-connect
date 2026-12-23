#!/usr/bin/env bash
set -euo pipefail
{

RAW="${COMPU_CONNECT_RAW:-https://raw.githubusercontent.com/claude86261749/compu-connect/HEAD}"

if ! exec 3</dev/tty; then
  echo "Interactive setup requires a terminal." >&2
  exit 1
fi

read -r -p "Domain (remote.example.com): " DOMAIN <&3
read -r -s -p "Cloudflare tunnel token: " TUNNEL_TOKEN <&3
printf '\n' >&2
read -r -p "Set up Rust + tch with CUDA 13.2? [y/N] " SETUP_RUST <&3
exec 3<&-

if [[ ! $DOMAIN =~ ^[A-Za-z0-9.-]+$ || $DOMAIN == .* || $DOMAIN == *. || $DOMAIN == *..* ]]; then
  echo "Enter a hostname only, like remote.example.com, without https:// or a path." >&2
  exit 1
fi
if [[ -z $TUNNEL_TOKEN || $TUNNEL_TOKEN == *[[:space:]]* ]]; then
  echo "Enter a valid Cloudflare tunnel token without spaces." >&2
  exit 1
fi

curl -fsSL "$RAW/start.sh" | TUNNEL_HOSTNAME="$DOMAIN" TUNNEL_TOKEN="$TUNNEL_TOKEN" bash
unset TUNNEL_TOKEN

if [[ $SETUP_RUST =~ ^[Yy]([Ee][Ss])?$ ]]; then
  curl -fsSL "$RAW/install-tch-cuda13.sh" | bash
fi

}
