#!/usr/bin/env bash
# Applies the reference solution to the running lab (./lab.sh reset first for a clean start).
set -euo pipefail
LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$LAB"
export KUBECONFIG="$LAB/.kube/config"
helm upgrade ngf oci://ghcr.io/nginx/charts/nginx-gateway-fabric --version 2.9.2 -n nginx-gateway \
  -f ngf-values.yaml -f solution/ngf-settings.yaml --wait
kubectl -n transit create secret generic dispatch-users --from-file=auth=secrets/htpasswd --dry-run=client -o yaml | kubectl apply -f -
kubectl -n fares create secret tls fares-tls --cert=certs/fares.crt --key=certs/fares.key --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f solution/referencegrant.yaml -f solution/gateway.yaml -f solution/transit.yaml -f solution/fares.yaml -f solution/arrivals-v1.yaml
kubectl -n transit rollout status deploy/arrivals-v1 --timeout=120s
kubectl -n edge wait --for=condition=Programmed gateway/copperline --timeout=60s
kubectl -n edge rollout status deploy/copperline-nginx --timeout=120s
kubectl get gateway,listenerset,httproute,grpcroute -A
