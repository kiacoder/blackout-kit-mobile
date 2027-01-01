# Phase 0 acceptance — frozen release baseline

Accepted 2026-12-02 under the existing Phase 0 gate in [v1.20.0 plan](V1_20_0_PLAN.md): freeze the published baseline, version source, evidence ledger and agent guidance. This is not acceptance of a later release or of all repository/release engineering.

| Gate | Recorded evidence |
| --- | --- |
| Published baseline | [v1.19.4](https://github.com/kiacoder/blackout-kit-mobile/releases/tag/v1.19.4), published 2026-11-27T09:54:43Z, GitHub latest-release metadata confirms non-draft/non-prerelease |
| Immutable source | Annotated tag v1.19.4 resolves to `43c6d912b4dab21221ca89b47502119e57eda887`; tagged pubspec version `1.19.4+2064` |
| Development source | [Draft PR #29](https://github.com/kiacoder/blackout-kit-mobile/pull/29), stacked on docs/release-catalog-refresh; branch release/v1.20.0-blackout-expansion, pubspec `1.20.0+2065` |
| Publication boundary | No local or origin v1.20.0 tag at the audit; no merge or publication requested or executed |
| Evidence ledger | [Current status](../CURRENT_STATUS.md), [engineering acceptance](ENGINEERING_ACCEPTANCE.md), [engine acceptance](OPENVPN_MIHOMO_ACCEPTANCE.md), [release security](RELEASE_SECURITY.md), [release history](RELEASE_HISTORY.md) |
| Agent guidance | [AGENTS.md](../AGENTS.md), [llms.txt](../llms.txt), published-vs-private engine matrix in [ENGINE_SUPPORT.md](../ENGINE_SUPPORT.md) |

## Published artifacts

SHA-256 digests and byte counts recorded from GitHub release asset metadata on 2026-12-02. These are remote metadata observations, not fresh local downloads or signature verification.

| Asset | Bytes | SHA-256 |
| --- | ---: | --- |
| blackout-kit-v1.19.4-arm64-v8a.apk | 49062215 | e234858d6596e4f931a8453e77c270273b4446692a41f23aecbf213bcbf1881c |
| blackout-kit-v1.19.4-armeabi-v7a.apk | 49595121 | a9825af16b301b56dc5ebdd3cf1b582cfe99ff931cceca085edbbf7e7c764b98 |
| blackout-kit-v1.19.4-universal.apk | 95546730 | 2b2d7e15830ca7c09d28a06275f4f1bce681041a584835538cf8a59f6ea521a8 |
| blackout-kit-v1.19.4-ios-unsigned.ipa | 76329036 | a42c39cb8b686f4f10562864c390247fbc31d6143fabbefa145924e37f065706 |
| APK_INVENTORY.json | 5458 | e4b034db84f12b20837d84d697c3e3ac019ce81ae898dd28e06228fdd517528a |
| MOBSF_REPORT.json | 3611422 | 49c753a6f6ffb09ae0dcfa894d3abf49659e2e86525bce1fcbd31921d22f6f8d |
| SECURITY_REPORT.json | 7581 | 990f8ec4cb4b3ffc63f4d4c4313f69512fb4ca9fc5909f60949e031e7ce88d6c |
| SBOM.spdx.json | 3179707 | f5499e1bf49a20b3182fade7669b2a7993ac014686e97ed52904357dbfca4ea8 |
| SHA256SUMS.txt | 305 | f26503c13eb69ea41e9734cb91f202553487da6128a6a6eb646ea19d26bc5521 |

## Private development checkpoint

The retained local test APKs at source `77c9c46` were rehashed on 2026-12-02:

| ABI | Bytes | SHA-256 |
| --- | ---: | --- |
| ARM64 | 139817940 | eceede9bcf321fec2b59959c32ef1058e4f4363fa1a939106bed5fb57b04eff5 |
| ARMv7 | 134194751 | 7ffce77713866504b49765d4be75c10be534df4a3b97e82596fbaa6dc9986553 |

Maintainer reported successful general use of the ARM64 private candidate on Redmi 13. It is not a recorded protocol-by-protocol acceptance matrix. No public promotion of OpenVPN, Mihomo or independent Rust core is implied. Current production vault is still Hive AES-CBC. Release scans, independent security audit, production signing, full CI, device performance and release acceptance remain separate open gates.

## Recheck procedure

Run the following read-only checks from the development checkout:

```powershell
git rev-parse 'v1.19.4^{}'
git show v1.19.4:pubspec.yaml
git ls-remote origin 'refs/tags/v1.20.0*'
gh release view --json tagName,isDraft,isPrerelease,publishedAt,assets
gh pr view 29 --json baseRefName,headRefName,headRefOid,isDraft
git status --short --branch
```

If a baseline changes, record a new dated checkpoint instead of rewriting historical test or release evidence. Phase 0 is complete only for the frozen v1.19.4-to-v1.20.0 planning baseline.
