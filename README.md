# Stitch Schemas (`stitch-schemas`)

Static schema repository and container image for Stitch integration definitions (JSON Schema, YAML schemas, XSDs, and OpenAPI specs).

## Container Image

The `Dockerfile` builds a minimal, non-root static Caddy image (`caddy:2.11-alpine`) configured via `Caddyfile` that serves **only** allowlisted schema files (`*.json`, `*.yaml`, `*.yml`, `*.xsd`) at their original repository paths over HTTP on port `8080` (TLS is terminated at the edge/ingress):

- **Non-root & read-only files**: runs as UID/GID `101:101` with `/srv/schemas` and `/etc/caddy/Caddyfile` owned by `0:0` and mode `0444`/`0555` (read-only).
- **Read-only root filesystem**: compatible with `readOnlyRootFilesystem: true` and a writable `/tmp` mount (`emptyDir` / `tmpfs`); Caddy config persistence (`persist_config off`) and the admin API (`admin off`) are disabled, with `XDG_CONFIG_HOME` and `XDG_DATA_HOME` pointed under `/tmp`.
- **Immutable precompression (no runtime compression)**: the builder stage generates deterministic Brotli (`brotli -q 11`), Zstandard (`zstd -19`), and Gzip (`gzip -9 -n`) sidecars for every allowlisted schema, verifies lossless decompression round trips against the source files, and reports raw/gzip/brotli/zstd sizes. At runtime, Caddy `file_server` negotiates `precompressed br zstd gzip` only (retaining uncompressed identity fallback) over HTTP/1.1 and `h2c` with `Vary: Accept-Encoding` and hides `.br`/`.zst`/`.gz` sidecars from direct requests (`404`).
- **MIME types**: explicit `application/json`, `application/yaml`, and `application/xml` (`charset=utf-8`).
- **Caching & conditional requests**: `Cache-Control: public, max-age=300, stale-while-revalidate=600`, `ETag` (`If-None-Match` → `304`), and `Last-Modified` (`If-Modified-Since` → `304`).
- **Security headers (including errors)**: sets `X-Content-Type-Options: nosniff`, `Content-Security-Policy`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, `Permissions-Policy`, `X-Permitted-Cross-Domain-Policies: none`, and `X-Robots-Tag: noindex, nofollow`, and strips `Server` across `200`, `304`, `404`, and `405` responses. HSTS is left to the TLS-terminating edge/ingress, and CORP is omitted so cross-origin schema consumers remain unrestricted.
- **Hardened surface**: directory listings disabled (`404`), non-schema/hidden/sidecar paths excluded or blocked (`404`), and only `GET`/`HEAD` methods allowed (`405` with `Allow: GET, HEAD` otherwise).
- **Probes**: `/integration.metadata.schema.json` on port `8080` (`GET`/`HEAD` → `200`).

## Local Smoke Test

Build the image and run the end-to-end verification suite (read-only rootfs, non-root UID, read-only permissions, disabled admin API, MIME types, precompressed `br`/`gzip` and identity negotiation, caching, `304` conditional requests, security headers on success and error responses, hidden sidecars, and `404`/`405` hardening):

```bash
bash tests/stitch-schemas.sh
```

## CI/CD & Image Publishing

Images are built, tested, and published exclusively by GitHub Actions (`.github/workflows/pipeline.yaml`), mirroring the standard `ShipitSmarter/actions` ECR publishing flow with public actions (since `stitch-schemas` is a public repository and cannot reference private composite actions) — do **not** manually build or push images to ECR:

- **Smoke test (`test`)**: runs `bash tests/stitch-schemas.sh` on both pull requests and pushes to `master`.
- **Publish (`publish`)**: after tests pass, builds and pushes a multi-arch (`linux/amd64`, `linux/arm64`) image via OIDC to:

  ```text
  528239395291.dkr.ecr.eu-central-1.amazonaws.com/viya/images/stitch-schemas:<version>
  ```

  - **Pull requests**: publishes a prerelease tag (`<version>-<pr>.<timestamp>-sha-<shortsha>` and `head-sha-<sha>`) and comments the published version on the PR.
  - **Pushes to `master`**: publishes semver tags (`<major>.<minor>.<patch>`, `<major>.<minor>`, and `sha-<shortsha>`) and creates the `v<version>` git tag.

## Deployment & Rollout (`aws-ng-apps`)

Deployment is managed separately via the shared `aws-ng-apps` Helm chart (not in this repository):

1. **Tag update in `aws-ng-apps`**: After a merge to `master` completes the publish workflow, update the `stitch-schemas` image tag in `aws-ng-apps` to the newly published `<version>` tag (for example `0.1.0`) to roll out the updated schemas.
2. **Chart workload configuration**:
   - Container port: `8080`
   - Readiness/liveness HTTP probes: `GET /integration.metadata.schema.json` on port `8080`
   - Security context: `runAsNonRoot: true` (UID/GID `101`), `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, drop all capabilities, and mount a writable `emptyDir` volume at `/tmp`.
3. **Endpoints**:
   - **Tenant internal access**: Exposed internally via the `stitch-schemas` Kubernetes Service and tenant alias configuration over HTTP at:

     ```text
     http://stitch-schemas
     ```

     For example: `http://stitch-schemas/integration.schema.json`.

   - **Anonymous HTTPS ingress**: Exposed externally via an anonymous HTTPS ingress at:

     ```text
     https://stitch-schemas.<internalDnsZone>
     ```

     For example: `https://stitch-schemas.<internalDnsZone>/integration.schema.json`.
