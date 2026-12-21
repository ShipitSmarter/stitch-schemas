# Stitch Schemas (`stitch-schemas`)

Static schema repository for Stitch integration definitions (JSON Schema, YAML schemas, XSDs, and OpenAPI specs).

## CI/CD & S3 Publishing

Schemas are validated and published by GitHub Actions (`.github/workflows/pipeline.yaml`):

- **Validate (`validate`)**: Runs on pull requests and pushes to `master`. Verifies all allowlisted schema files (`*.json`, `*.yaml`, `*.yml`, `*.xsd`) parse cleanly as JSON, YAML, or XML.
- **Publish (`publish`)**: On pushes to `master` (or manual `workflow_dispatch`), stages only allowlisted schema files and syncs them to `s3://viya-static/stitch-schemas/` in `eu-central-1` with explicit UTF-8 `Content-Type` headers and `--delete` to prune removed schemas. Caching (`Cache-Control`) is managed centrally by the `viya-static` `nginx-s3-gateway` reverse proxy.

## Public URLs

Files in `viya-static` are served read-only on each cluster by the shared `viya-static` `nginx-s3-gateway` (`aws-ng-apps/apps/shared/viya-static/extras`) at:

- Production: `https://static.viya.me/stitch-schemas/<schema-file>`
- Testing: `https://static.test.viyatest.it/stitch-schemas/<schema-file>`
- Validation: `https://static.validation.viyatest.it/stitch-schemas/<schema-file>`

For example: `https://static.viya.me/stitch-schemas/integration.schema.json`.
