# syntax=docker/dockerfile:1

FROM alpine:3.21 AS schemas

RUN apk add --no-cache brotli gzip zstd

COPY . /tmp/src

RUN set -eu; \
    mkdir -p /tmp/schemas; \
    cd /tmp/src; \
    find . -type f ! -path '*/.*' ! -path './charts/*' \( -name '*.json' -o -name '*.yaml' -o -name '*.yml' -o -name '*.xsd' \) \
        | LC_ALL=C sort > /tmp/schema-files.list; \
    while IFS= read -r rel; do \
        f="${rel#./}"; \
        d="/tmp/schemas/$(dirname "$f")"; \
        mkdir -p "$d"; \
        cp -p "$f" "/tmp/schemas/$f"; \
    done < /tmp/schema-files.list; \
    test -f /tmp/schemas/integration.schema.json; \
    test -f /tmp/schemas/integration.metadata.schema.json; \
    total_raw=0; total_gz=0; total_br=0; total_zst=0; count=0; \
    echo "==> Precompressing allowlisted schemas (brotli -q 11, zstd -19, gzip -9 -n) and verifying round trips"; \
    cd /tmp/schemas; \
    while IFS= read -r rel; do \
        f="${rel#./}"; \
        brotli -f -q 11 -o "${f}.br" -- "$f"; \
        zstd -q -f -19 -o "${f}.zst" -- "$f"; \
        gzip -9 -n -c -- "$f" > "${f}.gz"; \
        touch -r "$f" "${f}.br" "${f}.zst" "${f}.gz"; \
        brotli -dc -- "${f}.br" > /tmp/roundtrip.out; \
        cmp -s -- "$f" /tmp/roundtrip.out; \
        zstd -q -dc -- "${f}.zst" > /tmp/roundtrip.out; \
        cmp -s -- "$f" /tmp/roundtrip.out; \
        gzip -dc -- "${f}.gz" > /tmp/roundtrip.out; \
        cmp -s -- "$f" /tmp/roundtrip.out; \
        rm -f /tmp/roundtrip.out; \
        raw_sz="$(wc -c < "$f" | tr -d ' ')"; \
        gz_sz="$(wc -c < "${f}.gz" | tr -d ' ')"; \
        br_sz="$(wc -c < "${f}.br" | tr -d ' ')"; \
        zst_sz="$(wc -c < "${f}.zst" | tr -d ' ')"; \
        total_raw=$((total_raw + raw_sz)); \
        total_gz=$((total_gz + gz_sz)); \
        total_br=$((total_br + br_sz)); \
        total_zst=$((total_zst + zst_sz)); \
        count=$((count + 1)); \
        printf "  %-55s raw=%9d  gz=%9d  br=%9d  zst=%9d\n" "$f" "$raw_sz" "$gz_sz" "$br_sz" "$zst_sz"; \
    done < /tmp/schema-files.list; \
    rm -f /tmp/schema-files.list; \
    printf "==> Precompression summary: files=%d total_raw=%d total_gz=%d total_br=%d total_zst=%d\n" "$count" "$total_raw" "$total_gz" "$total_br" "$total_zst"

FROM caddy:2.11-alpine

ENV HOME=/tmp \
    XDG_CONFIG_HOME=/tmp/caddy/config \
    XDG_DATA_HOME=/tmp/caddy/data

COPY --chown=0:0 Caddyfile /etc/caddy/Caddyfile
COPY --from=schemas --chown=0:0 /tmp/schemas /srv/schemas

RUN install -m 0555 /usr/bin/caddy /tmp/caddy \
    && mv /tmp/caddy /usr/bin/caddy \
    && chmod 0444 /etc/caddy/Caddyfile \
    && find /srv/schemas -type d -exec chmod 0555 {} + \
    && find /srv/schemas -type f -exec chmod 0444 {} +

USER 101:101

RUN caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile

EXPOSE 8080

ENTRYPOINT []
CMD ["caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
