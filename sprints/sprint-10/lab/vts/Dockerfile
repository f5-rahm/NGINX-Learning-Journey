# Build nginx-module-vts as a dynamic module for the nginx that the lab runs.
# The rule for third-party dynamic modules: compile against the SAME nginx version, with --with-compat.
ARG NGINX_VERSION=1.31.11
ARG VTS_VERSION=v0.2.7

FROM nginx:${NGINX_VERSION}-otel AS build
ARG NGINX_VERSION
ARG VTS_VERSION
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
        build-essential curl ca-certificates libpcre2-dev zlib1g-dev libssl-dev >/dev/null
WORKDIR /src
RUN curl -fsSL https://nginx.org/download/nginx-${NGINX_VERSION}.tar.gz | tar xz \
 && curl -fsSL https://github.com/vozlt/nginx-module-vts/archive/refs/tags/${VTS_VERSION}.tar.gz | tar xz \
 && mv nginx-module-vts-* vts
WORKDIR /src/nginx-${NGINX_VERSION}
# --with-compat is all it takes to match the packaged binary's module ABI; the rest of
# the packaged build's configure arguments (nginx -V) don't matter for a dynamic module
RUN ./configure --with-compat --add-dynamic-module=/src/vts >/dev/null \
 && make modules >/dev/null \
 && mkdir /out && cp objs/ngx_http_vhost_traffic_status_module.so /out/

FROM scratch
COPY --from=build /out/ /
