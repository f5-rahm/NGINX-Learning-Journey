# Sprint 10 Day 2: an edge node = NGINX + keepalived in one container (image s10-ha:local, built by lab.sh).
# The start script is lab/d2/node.sh, mounted with the lab directory.
ARG BASE=nginx:1.31.11
FROM ${BASE}
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends keepalived iproute2 procps curl >/dev/null \
 && rm -rf /var/lib/apt/lists/*
CMD ["/lab/d2/node.sh"]
