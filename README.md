# Stitch Schemas (`stitch-schemas`)

Static schema repository and container image for Stitch integration definitions (JSON Schema, YAML schemas, XSDs, and OpenAPI specs).

## Container Image

The `Dockerfile` builds a minimal, non-root static NGINX image (`nginxinc/nginx-unprivileged:1.27-alpine`) that serves **only** schema files (`*.json`, `*.yaml`, `*.yml`, `*.xsd`) at their original repository paths on port `8080`:

- **Non-root**: runs as UID/GID `101:101`.
- **Read-only root filesystem**: compatible with `readOnlyRootFilesystem: true` and a writable `/tmp` mount (`emptyDir` / `tmpfs`).
- **MIME types**: explicit `application/json`, `application/yaml`, and `application/xml` (`charset=utf-8`).
- **Compression**: dynamic `gzip` compression with `Vary: Accept-Encoding`.
- **Caching & conditional requests**: `Cache-Control: public, max-age=300`, `ETag` (`If-None-Match` → `304`), and `Last-Modified` (`If-Modified-Since` → `304`).
- **Hardened surface**: directory listings disabled (`404`), non-schema and hidden/workflow files excluded from the image and blocked (`404`), and only `GET`/`HEAD` methods allowed (`405` otherwise).
- **Probes**: `/integration.metadata.schema.json` on port `8080` (`GET`/`HEAD` → `200`).

## Local Smoke Test

Build the image and run the end-to-end verification suite (read-only rootfs, non-root UID, MIME types, gzip, caching, `304` conditional requests, and `404`/`405` hardening):

```bash
bash tests/stitch-schemas.sh
```

## CI/CD & Image Publishing

Images are built, tested, and published exclusively by GitHub Actions (`.github/workflows/pipeline.yaml`) — do **not** manually build or push images to ECR:

- **Pull requests**: runs `bash tests/stitch-schemas.sh` with read-only permissions (`contents: read`).
- **Pushes to `master`**: runs `bash tests/stitch-schemas.sh` against the release tag, authenticates to ECR via OIDC (`ShipitSmarter/actions/oci-login@main`), and pushes that exact tested image to:

  ```text
  528239395291.dkr.ecr.eu-central-1.amazonaws.com/system/images/stitch-schemas:0.1.<github.run_number>
  ```

## Deployment & Rollout (`aws-ng-apps`)

Deployment is managed separately via the shared `aws-ng-apps` Helm chart (not in this repository):

1. **Tag update in `aws-ng-apps`**: After a merge to `master` completes the publish workflow, update the `stitch-schemas` image tag in `aws-ng-apps` to the newly published `0.1.<github.run_number>` tag to roll out the updated schemas.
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
