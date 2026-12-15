#!/usr/bin/env bash
# Prueba de carga simple, solo con bash y curl: manda REQUESTS pedidos con CONCURRENCY en paralelo y
# cuenta los códigos HTTP y las latencias. Sirve para ver las réplicas y los health checks bajo
# carga, y para disparar las alertas de latencia en la demo.
#
#   scripts/load-test.sh https://<dominio>                     # /api/health, sin token
#   TOKEN=<jwt> scripts/load-test.sh https://<dominio> /api/snippets
#   REQUESTS=500 CONCURRENCY=20 scripts/load-test.sh http://localhost:8080
set -euo pipefail

base=${1:?uso: scripts/load-test.sh <url base> [ruta]}
path=${2:-/api/health}
requests=${REQUESTS:-200}
concurrency=${CONCURRENCY:-10}

args=(-s -o /dev/null -w '%{http_code} %{time_total}\n' --max-time 30)
[ -z "${TOKEN:-}" ] || args+=(-H "Authorization: Bearer $TOKEN")

results=$(mktemp)
trap 'rm -f "$results"' EXIT

echo "GET $base$path: $requests pedidos, $concurrency en paralelo"
start=$(date +%s.%N)
seq "$requests" | xargs -P "$concurrency" -I{} curl "${args[@]}" "$base$path" > "$results"
elapsed=$(awk -v a="$(date +%s.%N)" -v b="$start" 'BEGIN { print a - b }')

echo "--- códigos HTTP"
cut -d' ' -f1 "$results" | sort | uniq -c | sort -rn

echo "--- latencia (s)"
sort -k2 -n "$results" | awk -v n="$requests" '
    { t[NR] = $2; sum += $2 }
    END {
        printf "min %.3f  p50 %.3f  p95 %.3f  p99 %.3f  max %.3f  media %.3f\n",
            t[1], t[int(NR * 0.50) ? int(NR * 0.50) : 1], t[int(NR * 0.95) ? int(NR * 0.95) : 1],
            t[int(NR * 0.99) ? int(NR * 0.99) : 1], t[NR], sum / NR
    }'
awk -v n="$requests" -v t="$elapsed" 'BEGIN { printf "--- %d pedidos en %.1f s (%.1f pedidos/s)\n", n, t, n / t }'
