#!/usr/bin/env bash
# Usage: scripts/smoke-test.sh IMAGE
# Starts IMAGE and checks that it becomes healthy, that the watchdog kills a
# frozen server, that it comes back after a restart, and that it stops cleanly.
set -euo pipefail

image="${1:?usage: $0 IMAGE}"
name=ts3-smoke

cleanup() { docker rm -f "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT

fail() {
  echo "::error::$*"
  docker logs "$name" 2>&1 | tail -n 60
  exit 1
}

state() { docker inspect -f "$1" "$name" 2>/dev/null || echo gone; }
logs_contain() { grep -q "$1" <<<"$(docker logs "$name" 2>&1)"; }

wait_healthy() {
  local status running
  for _ in $(seq 1 90); do
    status="$(state '{{.State.Health.Status}}')"
    running="$(state '{{.State.Running}}')"
    [[ "$status" == healthy ]] && return 0
    [[ "$running" == true ]] || fail "$1: container stopped (health=$status)"
    sleep 5
  done
  fail "$1: not healthy after 7.5 minutes (health=$status)"
}

wait_exited() {
  for _ in $(seq 1 60); do
    [[ "$(state '{{.State.Running}}')" == false ]] && return 0
    sleep 2
  done
  fail "$1: container still running"
}

cleanup
docker run -d --name "$name" \
  -e TS3_QUERY_ADMIN_PASSWORD=smoke-test \
  -e TS3_WATCHDOG_INTERVAL=5 -e TS3_WATCHDOG_FAILURES=2 \
  --health-interval=5s \
  "$image" >/dev/null

wait_healthy "first start"
echo "healthy"
# The watchdog arms on its own probe, which can lag Docker's healthcheck.
for _ in $(seq 1 30); do logs_contain 'watchdog armed' && break; sleep 2; done
logs_contain 'watchdog armed' || fail "first start: watchdog did not arm"

# SIGSTOP stands in for a hang: the process stays alive but stops answering.
docker exec "$name" bash -c \
  'for p in /proc/[0-9]*; do [[ "$(<"$p/comm")" == ts3server ]] && kill -STOP "${p#/proc/}"; done; true'
wait_exited "frozen server"
[[ "$(state '{{.State.ExitCode}}')" == 137 ]] \
  || fail "frozen server: expected exit 137 from the watchdog, got $(state '{{.State.ExitCode}}')"
logs_contain 'watchdog: server unresponsive' \
  || fail "frozen server: watchdog did not log the kill"
echo "watchdog killed the frozen server"

docker start "$name" >/dev/null
wait_healthy "restart after watchdog kill"
echo "healthy again after restart"

# Stopped mid-startup, TS3 dies from the SIGTERM (exit 143) instead of shutting
# down, and the voice port answers before startup is done.
for _ in $(seq 1 30); do
  (( $(grep -c 'listening for ssh query' <<<"$(docker logs "$name" 2>&1)") >= 2 )) && break
  sleep 2
done

start=$(date +%s)
docker stop -t 30 "$name" >/dev/null
took=$(( $(date +%s) - start ))
(( took < 25 )) || fail "docker stop took ${took}s; SIGTERM is not reaching the server"
logs_contain 'VirtualServerBase.*stopped' \
  || fail "docker stop: server did not shut down cleanly"
echo "stopped cleanly in ${took}s"
