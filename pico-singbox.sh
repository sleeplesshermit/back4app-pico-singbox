#!/bin/sh
# pico-singbox — pico design with sing-box as the core instead of xray.
# Fetches pinned cloudflared + sing-box, renders a VLESS-WS inbound config,
# supervises both processes.
# Env: UUID (required), AGN (required), AGK (tunnel token), VMPT (default 8001)
set -u
PICO_HOME="${PICO_HOME:-$HOME/.pico-singbox}"
BIN="$PICO_HOME/bin"
VMPT="${VMPT:-8001}"
SB_VER="1.14.7"
CF_VER="2026.10.7"
log() { printf '%s [pico-sb] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { log "FATAL: $*"; exit 1; }
[ -n "${UUID:-}" ] || die "UUID is not set"
[ -n "${AGN:-}" ] || die "AGN is not set"
mkdir -p "$BIN" "$PICO_HOME"
case "$(uname -m)" in
  x86_64|amd64) SB_TGZ="sing-box-$SB_VER-linux-amd64-glibc.tar.gz"; CFBIN="cloudflared-linux-amd64"; CF_SHA="1f99fb518b83dec2ba8d870a7cc991d82a77e6196295a3d2754ba17ab9f91872" ;;
  aarch64|arm64) SB_TGZ="sing-box-$SB_VER-linux-arm64-glibc.tar.gz"; CFBIN="cloudflared-linux-arm64"; CF_SHA="3df43aedc9ff291d1735b5cb576cb97e0b157488796db2e32b28aecabb445775" ;;
  *) die "unsupported arch: $(uname -m)" ;;
esac
fetch() { curl -fsSL --retry 2 -o "$2" "$1" || wget -q -O "$2" "$1"; }
if [ ! -x "$BIN/sing-box" ]; then
  log "downloading sing-box $SB_VER"
  fetch "https://github.com/SagerNet/sing-box/releases/download/v$SB_VER/$SB_TGZ" "$PICO_HOME/sb.tgz" || die "sing-box download failed"
  tar -xzf "$PICO_HOME/sb.tgz" -C "$PICO_HOME" || die "sing-box extract failed"
  cp "$PICO_HOME/sing-box-$SB_VER-linux-"*/sing-box "$BIN/sing-box" && chmod +x "$BIN/sing-box"
fi
if [ ! -x "$BIN/cloudflared" ]; then
  log "downloading cloudflared $CF_VER"
  fetch "https://github.com/cloudflare/cloudflared/releases/download/$CF_VER/$CFBIN" "$BIN/cloudflared" || die "cloudflared download failed"
  echo "$CF_SHA  $BIN/cloudflared" | sha256sum -c - >/dev/null 2>&1 || die "cloudflared sha256 mismatch"
  chmod +x "$BIN/cloudflared"
fi
cat > "$PICO_HOME/config.json" <<JSON
{
  "log": { "level": "info", "timestamp": true },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-in",
      "listen": "127.0.0.1",
      "listen_port": $VMPT,
      "users": [ { "uuid": "$UUID" } ],
      "transport": { "type": "ws", "path": "/sbws" }
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ],
  "route": { "final": "direct" }
}
JSON
log "starting sing-box on 127.0.0.1:$VMPT (vless-ws /sbws)"
"$BIN/sing-box" run -c "$PICO_HOME/config.json" &
SB_PID=$!
if [ -n "${AGK:-}" ]; then
  log "starting cloudflared tunnel"
  "$BIN/cloudflared" tunnel --no-autoupdate run --token "$AGK" &
  CF_PID=$!
else
  log "AGK empty — local test mode, no tunnel"
  CF_PID=""
fi
# supervise: exit if either dies (the Node supervisor restarts this script)
while :; do
  kill -0 $SB_PID 2>/dev/null || { log "sing-box exited"; exit 1; }
  [ -n "$CF_PID" ] && { kill -0 $CF_PID 2>/dev/null || { log "cloudflared exited"; exit 1; }; }
  sleep 5
done
