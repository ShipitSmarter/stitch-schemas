#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

IMAGE_TAG="${IMAGE_TAG:-stitch-schemas:smoke-test}"
CONTAINER_NAME="stitch-schemas-smoke-$$"
TMP_DIR="$(mktemp -d)"

cleanup() {
    docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    if docker ps -a --format '{{.Names}}' | grep -qx "${CONTAINER_NAME}"; then
        echo "--- container logs ---" >&2
        docker logs "${CONTAINER_NAME}" >&2 || true
    fi
    exit 1
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="$3"
    if [[ "${actual}" != "${expected}" ]]; then
        fail "${msg}: expected '${expected}', got '${actual}'"
    fi
}

assert_contains() {
    local needle="$1"
    local haystack="$2"
    local msg="$3"
    if [[ "${haystack}" != *"${needle}"* ]]; then
        fail "${msg}: expected '${haystack}' to contain '${needle}'"
    fi
}

echo "==> Building image ${IMAGE_TAG}"
docker build -t "${IMAGE_TAG}" "${REPO_ROOT}"

echo "==> Verifying non-root image user"
IMAGE_USER="$(docker inspect --format '{{.Config.User}}' "${IMAGE_TAG}")"
if [[ -z "${IMAGE_USER}" || "${IMAGE_USER}" == "0" || "${IMAGE_USER}" == "0:0" || "${IMAGE_USER}" == "root" ]]; then
    fail "image must declare a non-root USER, got '${IMAGE_USER}'"
fi

echo "==> Starting hardened container (read-only rootfs, writable /tmp, port 8080)"
docker run -d \
    --name "${CONTAINER_NAME}" \
    --read-only \
    --tmpfs /tmp:rw,noexec,nosuid,size=16m \
    --cap-drop=ALL \
    --security-opt=no-new-privileges:true \
    -p 127.0.0.1::8080 \
    "${IMAGE_TAG}" >/dev/null

PORT="$(docker port "${CONTAINER_NAME}" 8080/tcp | head -n 1 | awk -F: '{print $NF}')"
[[ -n "${PORT}" ]] || fail "could not determine mapped host port for 8080/tcp"
BASE_URL="http://127.0.0.1:${PORT}"

echo "==> Waiting for readiness probe ${BASE_URL}/integration.metadata.schema.json"
READY=0
for _ in $(seq 1 30); do
    if curl -fsS -o /dev/null "${BASE_URL}/integration.metadata.schema.json" 2>/dev/null; then
        READY=1
        break
    fi
    sleep 0.2
done
[[ "${READY}" -eq 1 ]] || fail "container did not become ready on /integration.metadata.schema.json"

echo "==> Verifying runtime UID is non-root"
RUNTIME_UID="$(docker exec "${CONTAINER_NAME}" id -u)"
if [[ "${RUNTIME_UID}" == "0" ]]; then
    fail "container is running as UID 0"
fi

echo "==> Verifying only schema files exist in /srv/schemas"
NON_SCHEMA_FILES="$(docker exec "${CONTAINER_NAME}" find /srv/schemas -type f ! \( -name '*.json' -o -name '*.yaml' -o -name '*.yml' -o -name '*.xsd' \))"
if [[ -n "${NON_SCHEMA_FILES}" ]]; then
    fail "unexpected non-schema files in /srv/schemas: ${NON_SCHEMA_FILES}"
fi
HIDDEN_PATHS="$(docker exec "${CONTAINER_NAME}" find /srv/schemas -mindepth 1 -name '.*')"
if [[ -n "${HIDDEN_PATHS}" ]]; then
    fail "unexpected hidden files or directories in /srv/schemas: ${HIDDEN_PATHS}"
fi

check_schema() {
    local rel_path="$1"
    local expected_mime="$2"
    local hdr_file="${TMP_DIR}/headers.txt"
    local body_file="${TMP_DIR}/body.bin"

    local status
    status="$(curl -sS -D "${hdr_file}" -o "${body_file}" -w '%{http_code}' "${BASE_URL}/${rel_path}")"
    assert_eq "200" "${status}" "GET /${rel_path} status"

    local content_type
    content_type="$(grep -i '^content-type:' "${hdr_file}" | tr -d '\r' | head -n 1)"
    assert_contains "${expected_mime}" "${content_type}" "GET /${rel_path} Content-Type"

    cmp -s "${REPO_ROOT}/${rel_path}" "${body_file}" || fail "GET /${rel_path} body does not match source file"
}

echo "==> Checking schema files, paths, and MIME types"
check_schema "integration.metadata.schema.json" "application/json"
check_schema "integration.schema.json" "application/json"
check_schema "integration-set.schema.yaml" "application/yaml"
check_schema "document-template.schema.yaml" "application/yaml"
check_schema "carrier-gateway-xml-ordering-schema.xsd" "application/xml"
check_schema "preparsers/csv.schema.json" "application/json"
check_schema "aalbertshfc/schema.json" "application/json"
check_schema "generic/classic/shipment.xsd" "application/xml"
check_schema "solventum/milestone.xsd" "application/xml"

echo "==> Checking HEAD on probe endpoint"
HEAD_STATUS="$(curl -sS -I -o /dev/null -w '%{http_code}' "${BASE_URL}/integration.metadata.schema.json")"
assert_eq "200" "${HEAD_STATUS}" "HEAD /integration.metadata.schema.json status"

echo "==> Checking gzip compression"
for path in "integration.schema.json" "integration-set.schema.yaml" "carrier-gateway-xml-ordering-schema.xsd"; do
    hdr_file="${TMP_DIR}/gzip_headers.txt"
    gz_file="${TMP_DIR}/body.gz"
    status="$(curl -sS -H 'Accept-Encoding: gzip' -D "${hdr_file}" -o "${gz_file}" -w '%{http_code}' "${BASE_URL}/${path}")"
    assert_eq "200" "${status}" "gzip GET /${path} status"

    content_encoding="$(grep -i '^content-encoding:' "${hdr_file}" | tr -d '\r' | head -n 1)"
    assert_contains "gzip" "${content_encoding}" "gzip GET /${path} Content-Encoding"

    vary="$(grep -i '^vary:' "${hdr_file}" | tr -d '\r' | head -n 1)"
    assert_contains "Accept-Encoding" "${vary}" "gzip GET /${path} Vary"

    gzip -dc "${gz_file}" | cmp -s "${REPO_ROOT}/${path}" - || fail "gzip GET /${path} decompressed body mismatch"
done

echo "==> Checking caching headers and conditional requests (ETag & Last-Modified)"
CACHE_HDR="${TMP_DIR}/cache_headers.txt"
curl -fsS -D "${CACHE_HDR}" -o /dev/null "${BASE_URL}/integration.schema.json"

CACHE_CONTROL="$(grep -i '^cache-control:' "${CACHE_HDR}" | tr -d '\r' | head -n 1)"
assert_contains "public" "${CACHE_CONTROL}" "Cache-Control public"
assert_contains "max-age=" "${CACHE_CONTROL}" "Cache-Control max-age"

ETAG="$(grep -i '^etag:' "${CACHE_HDR}" | sed -E 's/^[^:]+:[[:space:]]*//' | tr -d '\r' | head -n 1)"
[[ -n "${ETAG}" ]] || fail "missing ETag header"

LAST_MODIFIED="$(grep -i '^last-modified:' "${CACHE_HDR}" | sed -E 's/^[^:]+:[[:space:]]*//' | tr -d '\r' | head -n 1)"
[[ -n "${LAST_MODIFIED}" ]] || fail "missing Last-Modified header"

STATUS_INM="$(curl -sS -o /dev/null -w '%{http_code}' -H "If-None-Match: ${ETAG}" "${BASE_URL}/integration.schema.json")"
assert_eq "304" "${STATUS_INM}" "If-None-Match conditional request"

STATUS_IMS="$(curl -sS -o /dev/null -w '%{http_code}' -H "If-Modified-Since: ${LAST_MODIFIED}" "${BASE_URL}/integration.schema.json")"
assert_eq "304" "${STATUS_IMS}" "If-Modified-Since conditional request"

echo "==> Checking no directory listings and non-schema paths return 404"
for blocked_path in \
    "/" \
    "/preparsers/" \
    "/preparsers" \
    "/generic/classic/" \
    "/AGENTS.md" \
    "/preparsers/AGENTS.md" \
    "/README.md" \
    "/Dockerfile" \
    "/nginx.conf" \
    "/tests/stitch-schemas.sh" \
    "/.github/workflows/pipeline.yaml"; do
    status="$(curl -sS -o /dev/null -w '%{http_code}' "${BASE_URL}${blocked_path}")"
    assert_eq "404" "${status}" "GET ${blocked_path} should be 404"
done

echo "==> Checking non-GET/HEAD methods return 405"
POST_STATUS="$(curl -sS -X POST -o /dev/null -w '%{http_code}' "${BASE_URL}/integration.schema.json")"
assert_eq "405" "${POST_STATUS}" "POST /integration.schema.json should be 405"

echo "PASS: all stitch-schemas smoke tests succeeded"
