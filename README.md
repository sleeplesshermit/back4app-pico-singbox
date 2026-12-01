# pico-singbox
The pico tunnel-node design with sing-box as the core instead of xray:
cloudflared dials out to a Cloudflare tunnel; sing-box serves a VLESS-WS
inbound on 127.0.0.1:$VMPT (default 8001), path /sbws.
Env: UUID, AGN, AGK (tunnel token), VMPT.
