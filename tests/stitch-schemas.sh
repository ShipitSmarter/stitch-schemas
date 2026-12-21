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

get_header() {
    local name="$1"
    local hdr_file="$2"
    grep -i "^${name}:" "${hdr_file}" | tr -d '\r' | head -n 1 || true
}

check_security_headers() {
    local hdr_file="$1"
    local context="$2"

    local xcto csp xfo rp pp xpcdp xrt srv
    xcto="$(get_header "x-content-type-options" "${hdr_file}")"
    csp="$(get_header "content-security-policy" "${hdr_file}")"
    xfo="$(get_header "x-frame-options" "${hdr_file}")"
    rp="$(get_header "referrer-policy" "${hdr_file}")"
    pp="$(get_header "permissions-policy" "${hdr_file}")"
    xpcdp="$(get_header "x-permitted-cross-domain-policies" "${hdr_file}")"
    xrt="$(get_header "x-robots-tag" "${hdr_file}")"
    srv="$(get_header "server" "${hdr_file}")"

    assert_contains "nosniff" "${xcto}" "${context} X-Content-Type-Options"
    assert_contains "default-src 'none'" "${csp}" "${context} Content-Security-Policy"
    assert_contains "frame-ancestors 'none'" "${csp}" "${context} Content-Security-Policy"
    assert_contains "DENY" "${xfo}" "${context} X-Frame-Options"
    assert_contains "no-referrer" "${rp}" "${context} Referrer-Policy"
    assert_contains "camera=()" "${pp}" "${context} Permissions-Policy"
    assert_contains "none" "${xpcdp}" "${context} X-Permitted-Cross-Domain-Policies"
    assert_contains "noindex" "${xrt}" "${context} X-Robots-Tag"

    if [[ -n "${srv}" ]]; then
        fail "${context}: Server header must be stripped, got '${srv}'"
    fi
}

echo "==> Building image ${IMAGE_TAG}"
docker build --load -t "${IMAGE_TAG}" "${REPO_ROOT}"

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

echo "==> Verifying Caddy admin API is disabled (port 2019 not listening)"
if docker exec "${CONTAINER_NAME}" sh -eu -c 'grep -qi ":07E3 " /proc/net/tcp /proc/net/tcp6 2>/dev/null'; then
    fail "Caddy admin API port 2019 appears to be listening"
fi

echo "==> Verifying only allowlisted schemas and .br/.zst/.gz sidecars exist in /srv/schemas with read-only permissions"
NON_SCHEMA_FILES="$(docker exec "${CONTAINER_NAME}" find /srv/schemas -type f ! \( \
    -name '*.json' -o -name '*.json.br' -o -name '*.json.zst' -o -name '*.json.gz' \
    -o -name '*.yaml' -o -name '*.yaml.br' -o -name '*.yaml.zst' -o -name '*.yaml.gz' \
    -o -name '*.yml' -o -name '*.yml.br' -o -name '*.yml.zst' -o -name '*.yml.gz' \
    -o -name '*.xsd' -o -name '*.xsd.br' -o -name '*.xsd.zst' -o -name '*.xsd.gz' \
\))"
if [[ -n "${NON_SCHEMA_FILES}" ]]; then
    fail "unexpected non-schema files in /srv/schemas: ${NON_SCHEMA_FILES}"
fi
HIDDEN_PATHS="$(docker exec "${CONTAINER_NAME}" find /srv/schemas -mindepth 1 -name '.*')"
if [[ -n "${HIDDEN_PATHS}" ]]; then
    fail "unexpected hidden files or directories in /srv/schemas: ${HIDDEN_PATHS}"
fi
MISSING_SIDECARS="$(docker exec "${CONTAINER_NAME}" sh -eu -c '
    find /srv/schemas -type f \( -name "*.json" -o -name "*.yaml" -o -name "*.yml" -o -name "*.xsd" \) | while IFS= read -r f; do
        test -f "${f}.br" || echo "missing ${f}.br"
        test -f "${f}.zst" || echo "missing ${f}.zst"
        test -f "${f}.gz" || echo "missing ${f}.gz"
    done
')"
if [[ -n "${MISSING_SIDECARS}" ]]; then
    fail "missing precompressed sidecars: ${MISSING_SIDECARS}"
fi
WRITABLE_FILES="$(docker exec "${CONTAINER_NAME}" find /srv/schemas /etc/caddy/Caddyfile -perm /0222)"
if [[ -n "${WRITABLE_FILES}" ]]; then
    fail "expected read-only permissions on /srv/schemas and /etc/caddy/Caddyfile, found writable: ${WRITABLE_FILES}"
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
    content_type="$(get_header "content-type" "${hdr_file}")"
    assert_contains "${expected_mime}" "${content_type}" "GET /${rel_path} Content-Type"
    assert_contains "charset=utf-8" "${content_type}" "GET /${rel_path} Content-Type charset"

    local content_encoding
    content_encoding="$(get_header "content-encoding" "${hdr_file}")"
    if [[ -n "${content_encoding}" ]]; then
        fail "GET /${rel_path} identity request returned unexpected Content-Encoding: ${content_encoding}"
    fi

    local vary
    vary="$(get_header "vary" "${hdr_file}")"
    assert_contains "Accept-Encoding" "${vary}" "GET /${rel_path} Vary"

    check_security_headers "${hdr_file}" "GET /${rel_path}"

    cmp -s "${REPO_ROOT}/${rel_path}" "${body_file}" || fail "GET /${rel_path} body does not match source file"
}

echo "==> Checking schema files, paths, MIME types, identity, and security headers"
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
HEAD_HDR="${TMP_DIR}/head_headers.txt"
HEAD_STATUS="$(curl -sS -I -D "${HEAD_HDR}" -o /dev/null -w '%{http_code}' "${BASE_URL}/integration.metadata.schema.json")"
assert_eq "200" "${HEAD_STATUS}" "HEAD /integration.metadata.schema.json status"
check_security_headers "${HEAD_HDR}" "HEAD /integration.metadata.schema.json"

echo "==> Checking precompressed Brotli, Gzip, preference, and identity negotiation"
for path in "integration.schema.json" "integration-set.schema.yaml" "carrier-gateway-xml-ordering-schema.xsd"; do
    # 1. Brotli
    hdr_file="${TMP_DIR}/br_headers.txt"
    br_file="${TMP_DIR}/body.br"
    br_ref="${TMP_DIR}/ref.br"
    status="$(curl -sS -H 'Accept-Encoding: br' -D "${hdr_file}" -o "${br_file}" -w '%{http_code}' "${BASE_URL}/${path}")"
    assert_eq "200" "${status}" "br GET /${path} status"

    content_encoding="$(get_header "content-encoding" "${hdr_file}")"
    assert_contains "br" "${content_encoding}" "br GET /${path} Content-Encoding"

    vary="$(get_header "vary" "${hdr_file}")"
    assert_contains "Accept-Encoding" "${vary}" "br GET /${path} Vary"
    check_security_headers "${hdr_file}" "br GET /${path}"

    docker exec "${CONTAINER_NAME}" cat "/srv/schemas/${path}.br" > "${br_ref}"
    cmp -s "${br_ref}" "${br_file}" || fail "br GET /${path} response does not match precompressed /srv/schemas/${path}.br"
    if command -v brotli >/dev/null 2>&1; then
        brotli -dc "${br_file}" | cmp -s "${REPO_ROOT}/${path}" - || fail "br GET /${path} decompressed body mismatch"
    fi

    # 2. Prefer Brotli over Gzip when client accepts both
    pref_hdr="${TMP_DIR}/pref_headers.txt"
    pref_status="$(curl -sS -H 'Accept-Encoding: gzip, br' -D "${pref_hdr}" -o /dev/null -w '%{http_code}' "${BASE_URL}/${path}")"
    assert_eq "200" "${pref_status}" "gzip,br GET /${path} status"
    pref_ce="$(get_header "content-encoding" "${pref_hdr}")"
    assert_contains "br" "${pref_ce}" "gzip,br GET /${path} should prefer br"

    # 2b. Zstandard
    hdr_file="${TMP_DIR}/zst_headers.txt"
    zst_file="${TMP_DIR}/body.zst"
    zst_ref="${TMP_DIR}/ref.zst"
    status="$(curl -sS -H 'Accept-Encoding: zstd' -D "${hdr_file}" -o "${zst_file}" -w '%{http_code}' "${BASE_URL}/${path}")"
    assert_eq "200" "${status}" "zstd GET /${path} status"

    content_encoding="$(get_header "content-encoding" "${hdr_file}")"
    assert_contains "zstd" "${content_encoding}" "zstd GET /${path} Content-Encoding"

    vary="$(get_header "vary" "${hdr_file}")"
    assert_contains "Accept-Encoding" "${vary}" "zstd GET /${path} Vary"
    check_security_headers "${hdr_file}" "zstd GET /${path}"

    docker exec "${CONTAINER_NAME}" cat "/srv/schemas/${path}.zst" > "${zst_ref}"
    cmp -s "${zst_ref}" "${zst_file}" || fail "zstd GET /${path} response does not match precompressed /srv/schemas/${path}.zst"

    # 3. Gzip
    hdr_file="${TMP_DIR}/gzip_headers.txt"
    gz_file="${TMP_DIR}/body.gz"
    gz_ref="${TMP_DIR}/ref.gz"
    status="$(curl -sS -H 'Accept-Encoding: gzip' -D "${hdr_file}" -o "${gz_file}" -w '%{http_code}' "${BASE_URL}/${path}")"
    assert_eq "200" "${status}" "gzip GET /${path} status"

    content_encoding="$(get_header "content-encoding" "${hdr_file}")"
    assert_contains "gzip" "${content_encoding}" "gzip GET /${path} Content-Encoding"

    vary="$(get_header "vary" "${hdr_file}")"
    assert_contains "Accept-Encoding" "${vary}" "gzip GET /${path} Vary"
    check_security_headers "${hdr_file}" "gzip GET /${path}"

    docker exec "${CONTAINER_NAME}" cat "/srv/schemas/${path}.gz" > "${gz_ref}"
    cmp -s "${gz_ref}" "${gz_file}" || fail "gzip GET /${path} response does not match precompressed /srv/schemas/${path}.gz"
    gzip -dc "${gz_file}" | cmp -s "${REPO_ROOT}/${path}" - || fail "gzip GET /${path} decompressed body mismatch"

    # 4. Explicit identity
    id_hdr="${TMP_DIR}/id_headers.txt"
    id_file="${TMP_DIR}/body.id"
    id_status="$(curl -sS -H 'Accept-Encoding: identity' -D "${id_hdr}" -o "${id_file}" -w '%{http_code}' "${BASE_URL}/${path}")"
    assert_eq "200" "${id_status}" "identity GET /${path} status"
    id_ce="$(get_header "content-encoding" "${id_hdr}")"
    if [[ -n "${id_ce}" ]]; then
        fail "identity GET /${path} returned unexpected Content-Encoding: ${id_ce}"
    fi
    cmp -s "${REPO_ROOT}/${path}" "${id_file}" || fail "identity GET /${path} body mismatch"
done

echo "==> Checking caching headers and conditional requests (ETag & Last-Modified)"
CACHE_HDR="${TMP_DIR}/cache_headers.txt"
curl -fsS -D "${CACHE_HDR}" -o /dev/null "${BASE_URL}/integration.schema.json"

CACHE_CONTROL="$(get_header "cache-control" "${CACHE_HDR}")"
assert_contains "public" "${CACHE_CONTROL}" "Cache-Control public"
assert_contains "max-age=300" "${CACHE_CONTROL}" "Cache-Control max-age=300"

ETAG="$(get_header "etag" "${CACHE_HDR}" | sed -E 's/^[^:]+:[[:space:]]*//')"
[[ -n "${ETAG}" ]] || fail "missing ETag header"

LAST_MODIFIED="$(get_header "last-modified" "${CACHE_HDR}" | sed -E 's/^[^:]+:[[:space:]]*//')"
[[ -n "${LAST_MODIFIED}" ]] || fail "missing Last-Modified header"

INM_HDR="${TMP_DIR}/inm_headers.txt"
STATUS_INM="$(curl -sS -D "${INM_HDR}" -o /dev/null -w '%{http_code}' -H "If-None-Match: ${ETAG}" "${BASE_URL}/integration.schema.json")"
assert_eq "304" "${STATUS_INM}" "If-None-Match conditional request"
check_security_headers "${INM_HDR}" "304 If-None-Match"

IMS_HDR="${TMP_DIR}/ims_headers.txt"
STATUS_IMS="$(curl -sS -D "${IMS_HDR}" -o /dev/null -w '%{http_code}' -H "If-Modified-Since: ${LAST_MODIFIED}" "${BASE_URL}/integration.schema.json")"
assert_eq "304" "${STATUS_IMS}" "If-Modified-Since conditional request"
check_security_headers "${IMS_HDR}" "304 If-Modified-Since"

BR_CACHE_HDR="${TMP_DIR}/br_cache_headers.txt"
curl -fsS -H 'Accept-Encoding: br' -D "${BR_CACHE_HDR}" -o /dev/null "${BASE_URL}/integration.schema.json"
BR_ETAG="$(get_header "etag" "${BR_CACHE_HDR}" | sed -E 's/^[^:]+:[[:space:]]*//')"
[[ -n "${BR_ETAG}" ]] || fail "missing ETag header on br response"
BR_INM_HDR="${TMP_DIR}/br_inm_headers.txt"
STATUS_BR_INM="$(curl -sS -D "${BR_INM_HDR}" -o /dev/null -w '%{http_code}' -H 'Accept-Encoding: br' -H "If-None-Match: ${BR_ETAG}" "${BASE_URL}/integration.schema.json")"
assert_eq "304" "${STATUS_BR_INM}" "br If-None-Match conditional request"
check_security_headers "${BR_INM_HDR}" "304 br If-None-Match"

echo "==> Checking no directory listings, hidden sidecars, and non-schema paths return 404 with security headers"
for blocked_path in \
    "/" \
    "/preparsers/" \
    "/preparsers" \
    "/generic/classic/" \
    "/AGENTS.md" \
    "/preparsers/AGENTS.md" \
    "/README.md" \
    "/Dockerfile" \
    "/Caddyfile" \
    "/tests/stitch-schemas.sh" \
    "/charts/stitch-schemas/Chart.yaml" \
    "/charts/stitch-schemas/values.yaml" \
    "/.github/workflows/pipeline.yaml" \
    "/nonexistent.json" \
    "/integration.schema.json.br" \
    "/integration.schema.json.zst" \
    "/integration.schema.json.gz" \
    "/integration-set.schema.yaml.br" \
    "/integration-set.schema.yaml.zst" \
    "/integration-set.schema.yaml.gz" \
    "/carrier-gateway-xml-ordering-schema.xsd.br" \
    "/carrier-gateway-xml-ordering-schema.xsd.zst" \
    "/carrier-gateway-xml-ordering-schema.xsd.gz"; do
    err_hdr="${TMP_DIR}/err404_headers.txt"
    status="$(curl -sS -D "${err_hdr}" -o /dev/null -w '%{http_code}' "${BASE_URL}${blocked_path}")"
    assert_eq "404" "${status}" "GET ${blocked_path} should be 404"
    check_security_headers "${err_hdr}" "404 GET ${blocked_path}"
    err_cc="$(get_header "cache-control" "${err_hdr}")"
    if [[ -n "${err_cc}" ]]; then
        fail "404 GET ${blocked_path} should not set Cache-Control, got '${err_cc}'"
    fi
done

echo "==> Checking non-GET/HEAD methods return 405 with Allow and security headers"
for method in POST PUT DELETE; do
    err_hdr="${TMP_DIR}/err405_headers.txt"
    status="$(curl -sS -X "${method}" -D "${err_hdr}" -o /dev/null -w '%{http_code}' "${BASE_URL}/integration.schema.json")"
    assert_eq "405" "${status}" "${method} /integration.schema.json should be 405"
    allow_hdr="$(get_header "allow" "${err_hdr}")"
    assert_contains "GET" "${allow_hdr}" "405 ${method} Allow header"
    assert_contains "HEAD" "${allow_hdr}" "405 ${method} Allow header"
    check_security_headers "${err_hdr}" "405 ${method} /integration.schema.json"
done

echo "PASS: all stitch-schemas smoke tests succeeded"
