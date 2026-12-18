# syntax=docker/dockerfile:1

FROM nginxinc/nginx-unprivileged:1.27-alpine AS schemas

COPY --chown=101:101 . /tmp/src

RUN mkdir -p /tmp/schemas \
    && cd /tmp/src \
    && find . -type f ! -path '*/.*' \( -name '*.json' -o -name '*.yaml' -o -name '*.yml' -o -name '*.xsd' \) \
        -exec sh -eu -c 'for f; do d="/tmp/schemas/$(dirname "$f")"; mkdir -p "$d"; cp -p "$f" "/tmp/schemas/$f"; done' _ {} + \
    && test -f /tmp/schemas/integration.schema.json \
    && test -f /tmp/schemas/integration.metadata.schema.json

FROM nginxinc/nginx-unprivileged:1.27-alpine

COPY --chown=101:101 nginx.conf /etc/nginx/nginx.conf
COPY --from=schemas --chown=101:101 /tmp/schemas /srv/schemas

USER 101:101

RUN nginx -t

EXPOSE 8080

ENTRYPOINT []
CMD ["nginx", "-g", "daemon off;"]
