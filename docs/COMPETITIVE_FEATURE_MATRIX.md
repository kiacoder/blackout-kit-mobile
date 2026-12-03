# Competitive feature matrix — Project Blackout

Updated 2026-12-02. This is a planning ledger, not an audited comparison or release capability claim. The maintainer reported successful use of the private ARM64 dual-engine test APK at 77c9c46 on Redmi 13; no per-engine acceptance matrix was recorded. Published and development capabilities are distinguished in [engine support](../ENGINE_SUPPORT.md). Prioritize OpenVPN and Mihomo before the remaining expansion.

| Feature | Blackout Kit Mobile status |
| --- | --- |
| Xray / VLESS / VMess / Trojan / Shadowsocks | Existing runtime; preserve regressions |
| sing-box / Hysteria2 / TUIC / AnyTLS | Maintainer reports working; exact build and protocol evidence required for release |
| Native WireGuard and AmneziaWG | Maintainer reports working; this branch still has a debug acceptance gate |
| OpenVPN | Private Android native candidate; controlled real-server TLS/TCP/UDP and Android IPv6 traffic evidence; broader profile and device acceptance open |
| Mihomo | Private direct-TUN candidate; controlled Android IPv4/IPv6 TCP, UDP, DNS and handover evidence; providers, full performance and security acceptance open |
| Tor, Psiphon, Geph, Lantern, WARP/MASQUE | Planned or catalogue-only; feasibility and licensing review required |
| Independent Rust core | Experimental; not a complete replacement |
| FLUX, scanning, failover, site checks | Existing functionality; retain regression coverage |
| Split tunneling, DNS-only, DNS catalogue, kill switch | Existing implementation; verify per-engine behavior |
| Nexus adaptive routes and network learning | Planned |
| Pulse diagnostics, Sentinel, Engine Hub 2.0 | Planned |
| Config Studio, gaming optimization | Planned |
| Comparative benchmarks | Planned; controlled, reproducible testing required |

Reference competitor: [MLM VPN](https://github.com/mlmvpn/mlmvpn_android). Competitor claims and latest releases must be independently checked before publication. Do not infer security, speed, or full protocol support from catalogue entries. See [engine acceptance](OPENVPN_MIHOMO_ACCEPTANCE.md) and [v1.20.0 plan](V1_20_0_PLAN.md).
