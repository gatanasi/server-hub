FROM caddy:2.11.9-builder@sha256:debf8261e1329521375b2b780e854f0fd0f34d47d866df1cd31647f21b139257 AS builder

# renovate: datasource=go depName=github.com/caddy-dns/cloudflare
ARG CADDY_DNS_CLOUDFLARE_VERSION=v0.2.4

RUN xcaddy build \
    --with github.com/caddy-dns/cloudflare@${CADDY_DNS_CLOUDFLARE_VERSION}

FROM caddy:2.11.9@sha256:05d7be1eb161002c57802c6e55758fb833decec4de0ad085a91306d42c7dba41

COPY --from=builder /usr/bin/caddy /usr/bin/caddy
