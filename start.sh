#!/usr/bin/env bash
# Start this machine's Remote Compute MCP server behind a Cloudflare tunnel; print the URL and token.
#
#     bash start.sh          start (or restart) both, print URL and token
#     bash start.sh stop     stop both
#     bash start.sh status   are they running, and the URL
#
# The default is an anonymous quick tunnel. To use a named tunnel instead, set TUNNEL_HOSTNAME and either
# TUNNEL_NAME (a name or UUID) or TUNNEL_TOKEN (a dashboard-managed tunnel token):
#
#     TUNNEL_NAME=compu-connect TUNNEL_HOSTNAME=remote.example.com bash start.sh
#
# The named tunnel and its DNS route are created separately; this script only runs it.
#
# Or without a checkout:
#
#     curl -fsSL https://raw.githubusercontent.com/claude86261749/compu-connect/HEAD/start.sh | bash
#
# Runs on a bare Ubuntu/Debian or Amazon Linux 2/2023: python3, curl, tar, CA certificates and python3's
# cryptography package are installed with apt-get, dnf or yum (or pip, for cryptography) if they are missing. cloudflared is downloaded into
# ~/.remote-compute if it isn't installed. A quick tunnel's URL changes every time it starts; a named tunnel's does not.
#
# Nothing secret is in this repo. The token is made here, on first start, and kept in ~/.remote-compute/token
# (readable only by you); it stays until you delete that file. The server listens on 127.0.0.1 only, so the
# tunnel is the one way in. Every request and reply is sealed end to end with keys made from the token, which
# itself is never sent, so neither Cloudflare nor a proxy on the way can read them.
set -euo pipefail

# The whole script is one block, so bash reads all of it before running any: a download cut short (curl | bash)
# is a syntax error that runs nothing, not a half script that runs.
{

RAW="${COMPU_CONNECT_RAW:-https://raw.githubusercontent.com/claude86261749/compu-connect/HEAD}"
HOME_DIR="${REMOTE_COMPUTE_HOME:-$HOME/.remote-compute}"
PORT="${PORT:-8765}"
WORKDIR="${WORKDIR:-$HOME}"
TUNNEL_NAME="${TUNNEL_NAME:-}"
TUNNEL_TOKEN="${TUNNEL_TOKEN:-}"
TUNNEL_HOSTNAME="${TUNNEL_HOSTNAME:-}"
# Empty when the script comes in on stdin (curl | bash).
SRC="${BASH_SOURCE[0]:-}"
HERE=""
[[ -n $SRC && -f $SRC ]] && HERE="$(cd "$(dirname "$SRC")" && pwd)"

(umask 077 && mkdir -p "$HOME_DIR")
chmod 700 "$HOME_DIR"
cd "$HOME_DIR"

# Is the process in NAME.pid still ours? A pid left from before a reboot may since belong to something else.
alive() {
  local pid want
  [[ -f $1.pid ]] || return 1
  pid="$(cat "$1.pid")"
  [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  case $1 in server) want=server.py ;; tunnel) want=cloudflared ;; esac
  [[ ! -r /proc/$pid/cmdline ]] || tr '\0' ' ' < "/proc/$pid/cmdline" | grep -q "$want"
}

stop() {
  for p in server tunnel; do
    if alive $p; then
      kill "$(cat $p.pid)" && echo "stopped $p"
    fi
    rm -f $p.pid
  done
}

url() {
  if [[ -n $TUNNEL_HOSTNAME ]]; then
    printf 'https://%s' "$TUNNEL_HOSTNAME"
  else
    grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' tunnel.log 2>/dev/null | tail -1
  fi
}

case "${1:-start}" in
  stop)
    stop
    exit 0
    ;;
  status)
    for p in server tunnel; do
      if alive $p; then echo "$p: running"; else echo "$p: stopped"; fi
    done
    if alive tunnel; then echo "url: $(url)/mcp"; fi
    exit 0
    ;;
  start) ;;
  *)
    echo "usage: $0 [start|stop|status]" >&2
    exit 2
    ;;
esac

if [[ -n $TUNNEL_NAME && -n $TUNNEL_TOKEN ]]; then
  echo "set either TUNNEL_NAME or TUNNEL_TOKEN, not both" >&2
  exit 2
fi
if [[ -n $TUNNEL_NAME || -n $TUNNEL_TOKEN || -n $TUNNEL_HOSTNAME ]] &&
  [[ -z $TUNNEL_HOSTNAME || ( -z $TUNNEL_NAME && -z $TUNNEL_TOKEN ) ]]; then
  echo "set TUNNEL_HOSTNAME with either TUNNEL_NAME or TUNNEL_TOKEN" >&2
  exit 2
fi

# ---------- what a bare machine is missing ----------

have_certs() {
  [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/pki/tls/certs/ca-bundle.crt || -s /etc/ssl/cert.pem ]]
}

# install PACKAGE... with apt-get, dnf or yum, as root or through sudo; false if it can't.
install() {
  local sudo=""
  if [[ $(id -u) -ne 0 ]]; then
    command -v sudo >/dev/null || { echo "missing: $*, and this isn't root and there is no sudo to install them" >&2; return 1; }
    sudo="sudo"
  fi
  echo "installing: $*"
  if command -v apt-get >/dev/null; then
    $sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq < /dev/null &&
      $sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$@" < /dev/null >/dev/null
  elif command -v dnf >/dev/null; then
    # Amazon Linux 2023 ships curl-minimal, which conflicts with the curl package; either one does here.
    $sudo dnf install -y -q --allowerasing "$@" < /dev/null >/dev/null
  elif command -v yum >/dev/null; then
    $sudo yum install -y -q "$@" < /dev/null >/dev/null
  else
    echo "missing: $*, and there is no apt-get, dnf or yum here to install them" >&2
    return 1
  fi
}

need=()
command -v python3 >/dev/null || need+=(python3)
command -v curl >/dev/null || need+=(curl)
command -v tar >/dev/null || need+=(tar)
have_certs || need+=(ca-certificates)
if [[ ${#need[@]} -gt 0 ]]; then install "${need[@]}" || exit 1; fi

if ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 7))'; then
  echo "server.py needs Python 3.7 or later; this is $(python3 --version 2>&1)" >&2
  exit 1
fi

# The server seals everything end to end with AES-GCM, from the cryptography package: the system's, or pip's.
have_crypto() { python3 -c 'from cryptography.hazmat.primitives.ciphers.aead import AESGCM' 2>/dev/null; }
if ! have_crypto; then
  install python3-cryptography || true
  if ! have_crypto; then
    echo "installing cryptography with pip, for this user"
    python3 -m pip --version >/dev/null 2>&1 || install python3-pip || true
    python3 -m pip install -q --user cryptography 2>/dev/null ||
      python3 -m pip install -q --user --break-system-packages cryptography || true
  fi
  have_crypto || { echo "could not install the cryptography package for python3; install it and start again" >&2; exit 1; }
fi

# ---------- the server, from this checkout or from the repo ----------

if [[ -n $HERE && -f $HERE/server.py ]]; then
  SERVER="$HERE/server.py"
  SELF="$HERE/start.sh"
else
  for f in server.py client.py start.sh; do
    if curl -fsSL -o "$f.new" "$RAW/$f"; then
      mv "$f.new" "$f"
    else
      rm -f "$f.new"
      [[ -f $f ]] || { echo "could not download $RAW/$f" >&2; exit 1; }
      echo "could not refresh $f; using the copy from last time" >&2
    fi
  done
  SERVER="$HOME_DIR/server.py"
  SELF="$HOME_DIR/start.sh"
fi

stop >/dev/null

if [[ ! -s token ]]; then
  (umask 077 && python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > token)
fi
chmod 600 token

CF="$(command -v cloudflared || true)"
if [[ -z $CF ]]; then
  CF="$HOME_DIR/cloudflared"
  if [[ ! -x $CF ]]; then
    case "$(uname -m)" in
      x86_64 | amd64) arch=amd64 ;;
      aarch64 | arm64) arch=arm64 ;;
      armv7l | armv6l) arch=arm ;;
      *) echo "no cloudflared build for $(uname -m)" >&2; exit 1 ;;
    esac
    echo "downloading cloudflared ($arch)…"
    curl -fsSL -o "$CF.new" "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$arch"
    chmod +x "$CF.new"
    mv "$CF.new" "$CF"
  fi
fi

REMOTE_COMPUTE_HOME="$HOME_DIR" nohup python3 "$SERVER" --port "$PORT" --token-file "$HOME_DIR/token" --cwd "$WORKDIR" \
  > server.log 2>&1 < /dev/null &
echo $! > server.pid
up=""
for _ in $(seq 20); do
  kill -0 "$(cat server.pid)" 2>/dev/null || break
  if curl -fsS -o /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null; then up=1; break; fi
  sleep 0.5
done
if [[ -z $up ]]; then
  echo "the server did not come up on 127.0.0.1:$PORT:" >&2
  cat server.log >&2
  stop >/dev/null
  exit 1
fi

: > tunnel.log
if [[ -n $TUNNEL_TOKEN ]]; then
  TUNNEL_TOKEN="$TUNNEL_TOKEN" nohup "$CF" tunnel --no-autoupdate run > tunnel.log 2>&1 < /dev/null &
elif [[ -n $TUNNEL_NAME ]]; then
  nohup "$CF" tunnel --no-autoupdate run --url "http://127.0.0.1:$PORT" "$TUNNEL_NAME" > tunnel.log 2>&1 < /dev/null &
else
  nohup "$CF" tunnel --no-autoupdate --url "http://127.0.0.1:$PORT" > tunnel.log 2>&1 < /dev/null &
fi
echo $! > tunnel.pid

# The URL alone does not mean the tunnel reached Cloudflare; it only works once a connection is registered.
connected() { [[ -n $(url) ]] && grep -q 'Registered tunnel connection' tunnel.log; }
for _ in $(seq 60); do
  connected && break
  kill -0 "$(cat tunnel.pid)" 2>/dev/null || break
  sleep 1
done
if ! connected; then
  echo "the tunnel did not come up; see $HOME_DIR/tunnel.log" >&2
  tail -20 tunnel.log >&2
  if [[ -n $TUNNEL_NAME ]]; then
    echo "check that the named tunnel exists, its credentials are in ~/.cloudflared, and $TUNNEL_HOSTNAME is routed to it" >&2
  elif [[ -n $TUNNEL_TOKEN ]]; then
    echo "check that the tunnel token is valid and $TUNNEL_HOSTNAME matches its dashboard configuration" >&2
  fi
  stop >/dev/null
  exit 1
fi

cat <<EOF

MCP server is up. Give Claude these two lines:

  REMOTE_COMPUTE_URL=$(url)/mcp
  REMOTE_COMPUTE_TOKEN=$(cat token)

Everything is sealed end to end with keys made from the token, which itself is never sent: use client.py, or
"client.py mcp" as a local MCP server. Neither Cloudflare nor a proxy on the way can read the traffic.

Anyone with the token has a shell here as $(id -un). Stop with: bash $SELF stop
Logs: $HOME_DIR/server.log, $HOME_DIR/tunnel.log, jobs in $HOME_DIR/jobs/
EOF
exit 0
}
