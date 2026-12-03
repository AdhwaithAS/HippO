# Security Policy

## Reporting a Vulnerability

Please do **not** open a public GitHub issue for security vulnerabilities,
especially issues affecting:

- End-to-end encryption (`Ed25519` / `X25519` / `HKDF-SHA256` / `ChaCha20-Poly1305`)
- Pairing verification (`PairingBundle` / `pairing_proof_b64`)
- Workspace path jail isolation (`resolve_jailed_path`)
- Self-update checksum verification or Android APK `FileProvider` confinement

Instead, report vulnerabilities privately via
[GitHub Security Advisories](https://github.com/adhwaithAS/hippo/security/advisories/new)
with steps to reproduce and affected versions.

## Supported Versions

| Component | Supported |
| --- | --- |
| `hippo` (Rust daemon) | Latest `0.1.x` / `main` |
| `hippo-app` (Flutter mobile) | Latest `0.1.x` / `main` |
| `hippo-relay` | Latest `0.1.x` / `main` |
