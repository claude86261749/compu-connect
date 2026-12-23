# compu-connect

**Remote Compute**: a small MCP server that gives a Claude Code session (one that can only reach the web over
HTTPS) a shell on a machine you own. It can run commands, start long jobs and read their logs, and move files
both ways. It sits behind a Cloudflare tunnel (anonymous quick tunnel by default, or a named tunnel you
supply), and everything through it is encrypted end to end.

On the machine (bare Ubuntu/Debian or Amazon Linux 2/2023 is fine):

```sh
curl -fsSL https://raw.githubusercontent.com/claude86261749/compu-connect/HEAD/start.sh | bash
```

or, from a checkout, `bash start.sh`. It installs python3, curl, tar and python3's `cryptography` package if
they're missing, downloads cloudflared, starts the server and the tunnel, and prints two lines to hand to Claude:

```
REMOTE_COMPUTE_URL=https://<random>.trycloudflare.com/mcp
REMOTE_COMPUTE_TOKEN=<token>
```

On Claude's side, `client.py` (which also needs `cryptography`) does the encryption:

```sh
python3 client.py run 'nvidia-smi'
```

The server takes nothing in plain text, so an MCP client can't use the URL directly. To get the tools as MCP
tools, run `client.py mcp` as a local stdio MCP server, which encrypts and forwards:

```sh
claude mcp add remote-compute -e REMOTE_COMPUTE_URL=… -e REMOTE_COMPUTE_TOKEN=… -- python3 /path/to/client.py mcp
```

`bash ~/.remote-compute/start.sh status` shows whether it's running; `… stop` stops it. If you ran it from a
checkout, use that checkout's `start.sh` instead.

## Named tunnel (stable URL)

The default quick tunnel is anonymous and gets a new `trycloudflare.com` URL on every start. To use a stable
hostname on a domain in your Cloudflare account instead, create the named tunnel and DNS route yourself once:

```sh
cloudflared tunnel login
cloudflared tunnel create compu-connect
cloudflared tunnel route dns compu-connect remote.example.com
```

Then pass its name (or UUID) and hostname to `start.sh`:

```sh
TUNNEL_NAME=compu-connect TUNNEL_HOSTNAME=remote.example.com bash start.sh
```

The script only runs the existing tunnel; it does not log in, create tunnels, or change DNS. It prints
`REMOTE_COMPUTE_URL=https://remote.example.com/mcp`. Pass `TUNNEL_HOSTNAME` to `start.sh status` to show that
URL; `stop` needs no tunnel variables. The Remote Compute token and end-to-end encryption are unchanged.

### Dashboard tunnel token

To avoid `cloudflared tunnel login` on this machine, create a remotely managed tunnel in the Cloudflare
dashboard and copy its token. A Cloudflare account is still required. Configure the tunnel's public hostname to
route to `http://127.0.0.1:8765` (or the port set by `PORT`), then provide the token without putting it in shell
history:

```sh
read -rsp "Cloudflare tunnel token: " TUNNEL_TOKEN; echo
export TUNNEL_TOKEN
TUNNEL_HOSTNAME=remote.example.com bash start.sh
unset TUNNEL_TOKEN
```

Set `TUNNEL_HOSTNAME` to that public hostname and do not set `TUNNEL_NAME` in this mode. The script passes
`TUNNEL_TOKEN` to cloudflared through the environment, not its command line, and does not save or print it.
Cloudflared uses the tunnel's dashboard ingress rules.

## Safety

- Nothing secret is in this repo. The token is made on the machine at first start (32 random bytes), kept in
  `~/.remote-compute/token` with mode 600, and printed only to the terminal you ran `start.sh` in.
- The server listens on 127.0.0.1 only, so the tunnel is the only way in.
- **Encrypted end to end, inside HTTPS.** Cloudflare ends TLS at its edge, and so may a proxy on Claude's side
  (a Claude Code cloud session's egress proxy does). So client and server encrypt again themselves, with
  AES-256-GCM under two keys (one each way) derived from the token with HKDF-SHA256. What they see is random
  bytes: not the token, which is never sent, and not commands, output or files. Details are in `server.py`,
  above `seal()`.
- Only a request that decrypts with the token is taken; anything else gets 401, after a one-second delay. A
  request carries a timestamp and is taken once, within 5 minutes of it, so a recorded request can't be played
  again. Each reply decrypts only for the request it answers, so replies can't be swapped or replayed either.
- **Whoever has the token has a shell as the user who ran `start.sh`**, which means root if you ran it as root.
  Keep the token private and stop the server when you're done. To rotate it, delete `~/.remote-compute/token`
  and start again.
- A quick tunnel's URL changes every time it starts; a named tunnel keeps its configured hostname. The Remote
  Compute token stays until you delete it.
- Requests the server turns away (wrong token, wrong path, a body it won't read) close the connection, so an
  unread body can't be taken for a second request on a connection cloudflared reuses. Bodies must have a
  `Content-Length` of at most 32 MB, idle connections drop after 120 s, and control characters in request lines
  are escaped in `server.log`.

What you still trust:

- **Cloudflare and proxies, for metadata only.** They can't read or change the traffic, but they see when you
  use it, roughly how much you send, and the tunnel URL. They can also drop or delay requests.
- **Your clocks.** Machine and client must agree to within 5 minutes, or requests are turned down as stale.
- **This repo and GitHub.** `curl … | bash` runs whatever `start.sh` is on the default branch, and a start
  without a checkout fetches `server.py` from there again. To pin a version, set
  `COMPU_CONNECT_RAW=https://raw.githubusercontent.com/claude86261749/compu-connect/<commit>`, or run from a
  checkout you've read. cloudflared comes from Cloudflare's latest GitHub release, over HTTPS, without a pinned
  checksum; install it from your package manager first if you'd rather.
- **Wherever the token goes.** Handing it to Claude puts it in that conversation. Rotate it (delete
  `~/.remote-compute/token`, start again) once you're done.

## Files

| file | what it is |
|---|---|
| `start.sh` | starts, stops and reports on the server and the tunnel |
| `server.py` | the MCP server (Python 3.7+ and `cryptography`): `run`, `spawn`, `job`, `jobs`, `kill`, `read_file`, `write_file`, `list_dir`, `info` |
| `client.py` | the client: from the command line, or as a local stdio MCP server (`client.py mcp`). It reads the two lines from the environment or from `~/.remote-compute.env` |
