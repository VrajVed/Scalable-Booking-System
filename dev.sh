#!/usr/bin/env bash
# One command for the whole local dev stack:
#   infra (docker compose) -> backend :3000 -> lb-proxy :8080 -> frontend :5173
#
# The frontend talks to the Rust load balancer (:8080), not the backend
# directly, so every request and the live-seat WebSocket go through P2C.
# Set DIRECT=1 to point the frontend straight at the backend instead.
#
# Logs from all three apps share this terminal, prefixed [backend]/[lb]/[web].
# Ctrl+C stops the apps; infra keeps running (stop it with
# `cd infra && docker compose down`).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

say() { printf '\033[1;36m[dev]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[dev]\033[0m %s\n' "$*" >&2; exit 1; }

for port in 3000 8080 5173; do
  if ss -ltn "sport = :$port" 2>/dev/null | grep -q LISTEN; then
    die "port $port is already in use -- stop whatever is on it first (fuser -k $port/tcp)"
  fi
done

# --- infra ------------------------------------------------------------------
[[ -f infra/.env ]] || { cp infra/.env.example infra/.env; say "created infra/.env from .env.example"; }
[[ -f backend/.env ]] || { cp backend/.env.example backend/.env; say "created backend/.env from .env.example"; }
[[ -f frontend/.env ]] || { cp frontend/.env.example frontend/.env; say "created frontend/.env from .env.example"; }

say "starting infra (postgres, kafka, debezium, redis, prometheus, grafana)..."
(cd infra && docker compose up -d >/dev/null)

say "waiting for postgres, kafka, redis and kafka-connect to be healthy..."
for svc in postgres kafka redis kafka-connect; do
  for _ in $(seq 1 90); do
    state="$(docker inspect -f '{{.State.Health.Status}}' "booking-system-$svc" 2>/dev/null || true)"
    [[ "$state" == "healthy" ]] && break
    sleep 2
  done
  [[ "$state" == "healthy" ]] || die "$svc never became healthy -- check: cd infra && docker compose logs $svc"
done

# --- deps -------------------------------------------------------------------
for app in backend frontend; do
  if [[ ! -d "$app/node_modules" ]]; then
    say "installing $app dependencies..."
    (cd "$app" && npm install --silent)
  fi
done

say "building lb-proxy (first build takes a minute)..."
(cd lb-proxy && cargo build --quiet)

# --- apps -------------------------------------------------------------------
# Job control puts each app in its own process group, so Ctrl+C can stop an
# app and everything it spawned (tsx watcher, vite, etc.) in one signal.
set -m
pids=()

run() {
  local tag="$1" color="$2"; shift 2
  ( "$@" 2>&1 | sed -u "s/^/$(printf '\033[%sm[%s]\033[0m ' "$color" "$tag")/" ) &
  pids+=("$!")
}

cleanup() {
  trap - INT TERM EXIT
  say "stopping apps..."
  for pid in "${pids[@]}"; do kill -TERM -- "-$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  say "stopped. infra is still running (cd infra && docker compose down to stop it)."
}
trap cleanup INT TERM EXIT

run backend "1;32" bash -c "cd backend && npm run dev"

for _ in $(seq 1 60); do
  curl -sf localhost:3000/health >/dev/null && break
  sleep 1
done
curl -sf localhost:3000/health >/dev/null || die "backend didn't come up on :3000 -- see [backend] logs above"

run lb "1;35" bash -c "cd lb-proxy && BACKEND_POOL=http://localhost:3000 ./target/debug/lb-proxy"

api_url="http://localhost:8080"
[[ "${DIRECT:-0}" == "1" ]] && api_url="http://localhost:3000"
# Vite gives already-set env vars precedence over frontend/.env.
run web "1;34" bash -c "cd frontend && VITE_API_URL=$api_url npm run dev -- --port 5173 --strictPort"

for _ in $(seq 1 30); do
  curl -sf localhost:8080/health >/dev/null && curl -sf localhost:5173 >/dev/null && break
  sleep 1
done

say "ready:"
say "  app        http://localhost:5173   (API via $api_url)"
say "  lb-proxy   http://localhost:8080/health   /metrics"
say "  backend    http://localhost:3000/health"
say "  grafana    http://localhost:3001    prometheus http://localhost:9090"
say "Ctrl+C to stop."

wait
