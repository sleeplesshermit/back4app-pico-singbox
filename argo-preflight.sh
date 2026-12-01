#!/bin/bash
# argo-preflight.sh v3 — decide in SECONDS whether a host can run a
# Cloudflare (Argo) tunnel at all, BEFORE deploying any tunnel-based stack.
#
# v2 (2026-11-09, after community/official prior-art research): v1 waited
# out fixed 50 s + 40 s quick-tunnel runs. That was reinventing what
# cloudflared now does itself. Since cloudflared 2026.5.2 the binary runs
# built-in connectivity prechecks on every `tunnel run` (DNS for
# region1/2.v2.argotunnel.com, UDP/QUIC + TCP/HTTP2 on 7844,
# api.cloudflare.com:443) and prints a parseable verdict line
# ("precheck complete hard_fail=... suggested_protocol=..."), and its
# metrics server serves GET /ready = 200 only when actually connected.
# Healthy quick tunnels register in 1-7 s, so v2 races the signals with a
# 15 s deadline: first conclusive signal wins.
#
# Signals raced (any one settles it):
#   PASS  /ready returns 200 with readyConnections>=1, or the log shows
#         "Registered tunnel connection"
#   FAIL  log shows "hard_fail=true", or BOTH transport prechecks FAIL,
#         or the process exits early (token errors land here too)
# The trycloudflare URL printed at startup is NOT a signal: it is issued
# before registration and appears on fully blocked hosts too.
#
# Run INSIDE the target host (panel shell / container / SSH):
#   bash argo-preflight.sh [path-to-cloudflared]
# Optional env:
#   ARGO_PREFLIGHT_TOKEN=<tunnel token>  test the named tunnel instead of
#                                        a quick tunnel (token errors are
#                                        separated as TOKEN-INVALID)
#   ARGO_PREFLIGHT_DEADLINE=<seconds>    default 15
#   ARGO_PREFLIGHT_CHECKS_ONLY=1         only the DNS/TCP control checks
#
# Verdicts (last line of output, with elapsed seconds):
#   ARGO-OK              connected (see suggested_protocol in evidence)
#   ARGO-OK-HTTP2-ONLY   UDP/QUIC failed but a connection registered via
#                        HTTP/2: deploy with --protocol http2 pinned
#   ARGO-BLOCKED         API reachable, DNS fine, both transports failed
#                        (the MWS / Bot-Hosting signature)
#   ARGO-BLOCKED-DNS     argotunnel DNS resolution failed (test SRV too:
#                        discovery is _v2-origintunneld._tcp.argotunnel.com)
#   NO-DIRECT-EGRESS     even api.cloudflare.com:443 failed: proxy-only or
#                        no egress (the Simular signature; stock cloudflared
#                        ignores proxy env vars for its edge dial)
#   TOKEN-INVALID        named-tunnel token rejected (NOT a block)
#   INCONCLUSIVE         no conclusive signal inside the deadline
#
# v3 (2026-11-11, after the Memoh probe): two-phase race. v2's single
# auto-protocol run burned its whole deadline failing QUIC on UDP-dead
# hosts and stamped INCONCLUSIVE even when the precheck had already said
# hard_fail=false / suggested_protocol=http2 — the host was deployable,
# the probe just never gave HTTP/2 its own run (Memoh registered in ~4 s
# once pinned). Phase 1 now breaks early when the completed precheck
# shows UDP fail + TCP pass + hard_fail=false, and phase 2 re-races with
# --protocol http2 pinned under a fresh deadline. The evidence block also
# gains a best-effort egress-country line.

set -u
T0=$(date +%s)
LOGDIR=$(mktemp -d 2>/dev/null || echo /tmp/argo-preflight.$$)
mkdir -p "$LOGDIR"
say() { echo "$*"; }
elapsed() { echo "$(( $(date +%s) - T0 ))"; }
DEADLINE="${ARGO_PREFLIGHT_DEADLINE:-15}"
METRICS="${ARGO_PREFLIGHT_METRICS:-}"

# ---------- locate cloudflared ----------
CF="${1:-}"
if [ -z "$CF" ]; then
  for c in ./cloudflared "$(command -v cloudflared 2>/dev/null)" \
           "$HOME/.tunnel-pico/bin/cloudflared" ./.tunnel-pico/bin/cloudflared \
           /usr/local/bin/cloudflared; do
    if [ -n "$c" ] && [ -x "$c" ]; then CF="$c"; break; fi
  done
fi
if [ -z "$CF" ] && [ -z "${ARGO_PREFLIGHT_CHECKS_ONLY:-}" ]; then
  ARCH=$(uname -m)
  case "$ARCH" in
    x86_64|amd64)  B=cloudflared-linux-amd64 ;;
    aarch64|arm64) B=cloudflared-linux-arm64 ;;
    *) B="" ;;
  esac
  if [ -n "$B" ]; then
    URL="https://github.com/cloudflare/cloudflared/releases/download/2026.10.7/$B"
    if command -v curl >/dev/null 2>&1; then curl -sL --max-time 60 -o "$LOGDIR/cloudflared" "$URL";
    elif command -v wget >/dev/null 2>&1; then wget -q -T 60 -O "$LOGDIR/cloudflared" "$URL"; fi
    if [ -s "$LOGDIR/cloudflared" ]; then chmod +x "$LOGDIR/cloudflared"; CF="$LOGDIR/cloudflared"; fi
  fi
fi
if [ -n "$CF" ]; then
  VER_LINE=$("$CF" --version 2>/dev/null | head -1)
  say "cloudflared: $CF ($VER_LINE)"
  VER=$(echo "$VER_LINE" | grep -oE '[0-9]{4}\.[0-9]+\.[0-9]+' | head -1)
  if [ -n "$VER" ]; then
    VMAJ=$(echo "$VER" | cut -d. -f1); VMIN=$(echo "$VER" | cut -d. -f2); VPAT=$(echo "$VER" | cut -d. -f3)
    if [ "$VMAJ" -lt 2026 ] || { [ "$VMAJ" -eq 2026 ] && [ "$VMIN" -lt 5 ]; } || \
       { [ "$VMAJ" -eq 2026 ] && [ "$VMIN" -eq 5 ] && [ "$VPAT" -lt 2 ]; }; then
      say "NOTE: cloudflared < 2026.5.2 has no built-in prechecks; verdict will rely on /ready + registration lines only."
    fi
  fi
else
  say "cloudflared: NOT FOUND (tunnel test will be skipped)"
fi

# ---------- helpers ----------
run_timed() {
  if command -v timeout >/dev/null 2>&1; then timeout "$1" "${@:2}"; return $?; fi
  "$@" & local pid=$!; local n=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; n=$((n+1)); [ "$n" -ge "$1" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; }
  done
  wait "$pid"; return $?
}
tcp_ok() { run_timed 6 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }
resolve_ok() {
  if command -v getent >/dev/null 2>&1 && getent hosts "$1" >/dev/null 2>&1; then return 0; fi
  if command -v nslookup >/dev/null 2>&1 && nslookup "$1" >/dev/null 2>&1; then return 0; fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import socket,sys; socket.gethostbyname(sys.argv[1])" "$1" >/dev/null 2>&1; return $?
  fi
  return 1
}
ready_now() { # 0 if /ready says >=1 connection
  local out=""
  if command -v curl >/dev/null 2>&1; then out=$(curl -s -m 2 "http://$METRICS/ready" 2>/dev/null);
  elif command -v wget >/dev/null 2>&1; then out=$(wget -q -T 2 -O - "http://$METRICS/ready" 2>/dev/null); fi
  echo "$out" | grep -qE '"readyConnections": *[1-9]'
}
port_free() { # 0 if nothing listens on 127.0.0.1:$1 (a pinned --metrics port
               # makes cloudflared exit on bind collision — sbx1 lesson,
               # 2026-11-09: the node's own cloudflared already held 20241)
  ! run_timed 1 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1" 2>/dev/null
}
pick_metrics() {
  local p
  for p in 20241 20242 20243 20244 20245 39241 39242; do
    if port_free "$p"; then echo "127.0.0.1:$p"; return 0; fi
  done
  echo "127.0.0.1:20241"
}

# ---------- control checks (only when asked; the run itself is the test) ----------
if [ -n "${ARGO_PREFLIGHT_CHECKS_ONLY:-}" ]; then
  say "--- control checks ---"
  DNS_API=FAIL; DNS_R1=FAIL; DNS_R2=FAIL; TCP443=FAIL
  resolve_ok api.cloudflare.com        && DNS_API=OK
  resolve_ok region1.v2.argotunnel.com && DNS_R1=OK
  resolve_ok region2.v2.argotunnel.com && DNS_R2=OK
  tcp_ok api.cloudflare.com 443        && TCP443=OK
  say "DNS api.cloudflare.com=$DNS_API region1=$DNS_R1 region2=$DNS_R2"
  say "TCP api.cloudflare.com:443=$TCP443"
  if command -v dig >/dev/null 2>&1; then
    say "SRV _v2-origintunneld._tcp.argotunnel.com: $(dig +short SRV _v2-origintunneld._tcp.argotunnel.com 2>/dev/null | tr '\n' ' ')"
  fi
  say "VERDICT: CHECKS-ONLY (tunnel run skipped) — elapsed $(elapsed)s"
  exit 0
fi
if [ -z "$CF" ]; then say "VERDICT: INCONCLUSIVE (no cloudflared binary) — elapsed $(elapsed)s"; exit 2; fi

# ---------- one run, raced signals ----------
[ -z "$METRICS" ] && METRICS=$(pick_metrics)
LOG="$LOGDIR/run.log"
if [ -n "${ARGO_PREFLIGHT_TOKEN:-}" ]; then
  MODE="named"
  "$CF" tunnel --no-autoupdate --metrics "$METRICS" run --token "$ARGO_PREFLIGHT_TOKEN" > "$LOG" 2>&1 &
else
  MODE="quick"
  "$CF" tunnel --no-autoupdate --metrics "$METRICS" --hello-world > "$LOG" 2>&1 &
fi
PID=$!
say "--- $MODE run started (pid $PID, deadline ${DEADLINE}s, metrics $METRICS) ---"

verdict=""; i=0; ticks=$(( DEADLINE * 4 ))
while [ $i -lt $ticks ]; do
  if ready_now || grep -q "Registered tunnel connection" "$LOG" 2>/dev/null; then verdict="PASS"; break; fi
  if grep -q "hard_fail=true" "$LOG" 2>/dev/null; then verdict="FAIL"; break; fi
  if grep -qi "Provided Tunnel token is not valid" "$LOG" 2>/dev/null; then verdict="TOKEN"; break; fi
  # both transports failed in the precheck table = conclusive even pre-hard_fail
  if grep -qE 'component="UDP Connectivity".*status=fail' "$LOG" 2>/dev/null \
     && grep -qE 'component="TCP Connectivity".*status=fail' "$LOG" 2>/dev/null; then verdict="FAIL"; break; fi
  # v3: precheck complete, UDP dead but HTTP/2 viable -> stop wasting the
  # window on QUIC; phase 2 re-races with http2 pinned
  if grep -q "precheck complete" "$LOG" 2>/dev/null && grep -q "hard_fail=false" "$LOG" 2>/dev/null \
     && grep -qE 'component="UDP Connectivity".*status=fail' "$LOG" 2>/dev/null \
     && grep -qE 'component="TCP Connectivity".*status=pass' "$LOG" 2>/dev/null; then verdict="PHASE2"; break; fi
  if ! kill -0 "$PID" 2>/dev/null; then verdict="EXITED"; break; fi
  sleep 0.25 2>/dev/null || sleep 1
  i=$((i+1))
done
[ -z "$verdict" ] && verdict="TIMEOUT"

# ---------- evidence ----------
grep -E "precheck|Registered tunnel connection|trycloudflare|ERR|error" "$LOG" 2>/dev/null | head -20
SUGGESTED=$(grep -oE 'suggested_protocol=[a-z0-9]+' "$LOG" 2>/dev/null | head -1 | cut -d= -f2)
UDP_FAIL=0; TCP_FAIL=0; DNS_FAIL=0; API_FAIL=0
grep -qE 'component="UDP Connectivity".*status=fail|UDP Connectivity .*FAIL' "$LOG" 2>/dev/null && UDP_FAIL=1
grep -qE 'component="TCP Connectivity".*status=fail|TCP Connectivity .*FAIL' "$LOG" 2>/dev/null && TCP_FAIL=1
grep -qE 'component="DNS Resolution".*status=fail|DNS Resolution .*FAIL' "$LOG" 2>/dev/null && DNS_FAIL=1
grep -qE 'component="Cloudflare API".*status=fail|Cloudflare API .*FAIL' "$LOG" 2>/dev/null && API_FAIL=1
kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null

# ---------- v3 phase 2: http2-pinned re-race (QUIC-dead but viable hosts) ----------
if { [ "$verdict" = "TIMEOUT" ] || [ "$verdict" = "PHASE2" ]; } \
   && [ "$UDP_FAIL" = 1 ] && [ "$TCP_FAIL" = 0 ] && [ "$DNS_FAIL" = 0 ] && [ "$API_FAIL" = 0 ]; then
  say "--- phase 2: re-racing with --protocol http2 pinned (deadline ${DEADLINE}s) ---"
  sleep 1
  LOG2="$LOGDIR/run2.log"
  if [ "$MODE" = "named" ]; then
    "$CF" tunnel --no-autoupdate --metrics "$METRICS" --protocol http2 run --token "${ARGO_PREFLIGHT_TOKEN:-}" > "$LOG2" 2>&1 &
  else
    "$CF" tunnel --no-autoupdate --metrics "$METRICS" --protocol http2 --hello-world > "$LOG2" 2>&1 &
  fi
  PID2=$!
  i=0
  while [ $i -lt $ticks ]; do
    if ready_now || grep -q "Registered tunnel connection" "$LOG2" 2>/dev/null; then verdict="PASS"; break; fi
    if grep -q "hard_fail=true" "$LOG2" 2>/dev/null; then break; fi
    if grep -qi "Provided Tunnel token is not valid" "$LOG2" 2>/dev/null; then verdict="TOKEN"; break; fi
    if ! kill -0 "$PID2" 2>/dev/null; then verdict="EXITED"; break; fi
    sleep 0.25 2>/dev/null || sleep 1
    i=$((i+1))
  done
  grep -E "precheck|Registered tunnel connection|ERR|error" "$LOG2" 2>/dev/null | head -10
  kill "$PID2" 2>/dev/null; wait "$PID2" 2>/dev/null
  [ "$verdict" = "PHASE2" ] && verdict="TIMEOUT"
fi

# ---------- egress country (best effort, informational) ----------
EGRESS_CC=""
if command -v curl >/dev/null 2>&1; then EGRESS_CC=$(curl -s -m 3 https://ipinfo.io/country 2>/dev/null | tr -d '[:space:]'); fi
if ! echo "$EGRESS_CC" | grep -qE '^[A-Z]{2}$'; then EGRESS_CC="unknown"; fi
say "egress country: $EGRESS_CC"

# ---------- classify ----------
case "$verdict" in
  PASS)
    if [ "$UDP_FAIL" = 1 ]; then
      say "VERDICT: ARGO-OK-HTTP2-ONLY (UDP failed, registered via HTTP/2 — pin --protocol http2) — elapsed $(elapsed)s"
    else
      say "VERDICT: ARGO-OK${SUGGESTED:+ (suggested_protocol=$SUGGESTED)} — elapsed $(elapsed)s"
    fi ;;
  TOKEN)
    say "VERDICT: TOKEN-INVALID (credential problem, not a block) — elapsed $(elapsed)s" ;;
  FAIL|EXITED|TIMEOUT)
    if [ "$DNS_FAIL" = 1 ]; then
      say "VERDICT: ARGO-BLOCKED-DNS (argotunnel DNS failed; check the SRV record _v2-origintunneld._tcp.argotunnel.com and resolver behaviour) — elapsed $(elapsed)s"
    elif [ "$UDP_FAIL" = 1 ] && [ "$TCP_FAIL" = 1 ] && [ "$API_FAIL" = 1 ]; then
      say "VERDICT: NO-DIRECT-EGRESS (transports and API all failed; look for a platform HTTP proxy — stock cloudflared does not honour proxy env vars) — elapsed $(elapsed)s"
    elif [ "$UDP_FAIL" = 1 ] && [ "$TCP_FAIL" = 1 ]; then
      say "VERDICT: ARGO-BLOCKED (both transports failed on 7844, API fine — do not deploy a tunnel shape here) — elapsed $(elapsed)s"
    elif [ "$verdict" = TIMEOUT ]; then
      say "VERDICT: INCONCLUSIVE (no conclusive signal; healthy registration takes 1-7 s, so this leans blocked — see evidence lines above) — elapsed $(elapsed)s"
    elif grep -qi "failed to request quick Tunnel" "$LOG" 2>/dev/null; then
      say "VERDICT: NO-DIRECT-EGRESS (quick-tunnel provisioning call to api.trycloudflare.com failed before any precheck could run — the management/API path is broken or TLS-intercepted, e.g. a forced proxy; stock cloudflared cannot work through it) — elapsed $(elapsed)s"
    else
      grep -m3 -iE "failed to dial|no recent network activity|unable to establish|error" "$LOG" 2>/dev/null || true
      say "VERDICT: INCONCLUSIVE (process exited without a classifiable precheck result; see evidence) — elapsed $(elapsed)s"
    fi ;;
esac
exit 0
