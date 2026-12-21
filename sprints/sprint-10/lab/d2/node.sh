#!/bin/sh
# Sprint 10 Day 2: an edge node. NGINX starts as a daemon; keepalived runs in the foreground as
# PID 1, so NGINX can die while the node (the container, and keepalived) stays up.
# NODE_CONF: the NGINX configuration (the Plus extension sets work/plus/d2.conf)
nginx -p /lab/ -c "${NODE_CONF:-work/d2/nginx.conf}" -e "logs/d2-error-$(hostname).log"
exec keepalived --dont-fork --log-console --use-file "/lab/work/d2/keepalived-$(hostname).conf"
