# Federation TLS material (gitignored, except this file)

Written by `maintenance/federation.sh tls ...` (docs/FEDERATION.md, "TLS between owners"):

- `node.crt`, `node.key`: this DGX's own self-signed certificate, made once by `tls init`.
- `peers/<name>.crt`: the certificate of each DGX this owner agreed to federate with, from `tls trust`.
- `trusted.pem`, `cert-members.map`: built from `peers/` for the gate (ui-gate's :8402).

Mounted read-only into vllm-proxy (`/app/federation/tls`) and ui-gate (`/etc/nginx/fedtls`).
This file is tracked so the directory exists before either container starts.
