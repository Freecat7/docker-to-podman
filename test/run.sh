#!/usr/bin/env bash
# Test docker-to-podman.sh in a throwaway Ubuntu container with systemd,
# Docker CE and rootless Podman inside (nested containers).
#
#   test/run.sh            full run (fresh container): seed, dryrun, interrupt, rerun,
#                          verify, force, rollback, reboot+boot, finalize, reboot+boot
#   test/run.sh up         build and boot the test container only
#   test/run.sh <phase>    one phase: seed|dryrun|interrupt|rerun|verify|force|rollback|boot|finalize
#   test/run.sh clientip   [14] which client IP does the proxy see from outside?
#   test/run.sh reboot     restart the test container (systemd boots again)
#   test/run.sh shell      root shell in the test container
#   test/run.sh down       remove container and its volumes
#
# BASE=debian:trixie DOCKER=distro test/run.sh   Debian's docker.io, Podman 5   [24]
# Logs of every step: docker exec d2p-test ls /root/test-logs
# Every phase copies the current script in: edit it, then run a phase again.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
BASE=${BASE:-ubuntu:24.04}
DOCKER=${DOCKER:-ce}
NAME=${NAME:-d2p-test}
IMAGE="d2p-test:${BASE//[:\/]/-}-$DOCKER"

build() { docker build --build-arg "BASE=$BASE" --build-arg "DOCKER=$DOCKER" -t "$IMAGE" "$HERE"; }

wait_boot() {
  local s
  for _ in $(seq 1 90); do
    s=$(docker exec "$NAME" systemctl is-system-running 2>/dev/null || true)
    case "$s" in running|degraded) break ;; esac
    sleep 1
  done
  echo "systemd: ${s:-no answer}"
  [[ "$s" == degraded ]] && docker exec "$NAME" systemctl --failed --no-legend || true
  # Docker is gone after finalize
  if docker exec "$NAME" sh -c 'command -v dockerd' >/dev/null 2>&1; then
    for _ in $(seq 1 120); do docker exec "$NAME" docker info >/dev/null 2>&1 && return 0; sleep 1; done
    echo "dockerd did not come up" >&2; return 1
  fi
}

up() {
  docker inspect "$NAME" >/dev/null 2>&1 && { echo "$NAME exists already - 'test/run.sh down' for a fresh start"; return; }
  build
  # privileged: dockerd, netavark and user namespaces need it.
  # Own volumes for /var/lib/docker and /home: overlayfs cannot sit on the outer overlayfs.
  docker run -d --name "$NAME" --hostname "$NAME" \
    --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock --tmpfs /tmp \
    -v "$NAME-docker:/var/lib/docker" \
    -v "$NAME-containerd:/var/lib/containerd" \
    -v "$NAME-home:/home" \
    -v "$NAME-containers:/var/lib/containers" \
    "$IMAGE" >/dev/null
  wait_boot
}

down() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker volume rm "$NAME-docker" "$NAME-containerd" "$NAME-home" "$NAME-containers" >/dev/null 2>&1 || true
  echo "removed $NAME"
}

# copy script and tests in (no bind mounts: they break when the repo is moved)
sync() {
  docker exec "$NAME" sh -c 'rm -rf /src /test && mkdir -p /src /test'
  docker cp -q "$REPO/docker-to-podman.sh" "$NAME:/src/docker-to-podman.sh"
  docker cp -q "$HERE/." "$NAME:/test/"
  docker exec "$NAME" chown -R root:root /src /test
}
phase() { sync; docker exec "$NAME" /test/scenario.sh "$1"; }

# [14] request /ip from outside the test container: Docker NAT shows this host's
# bridge address, rootless Podman shows an internal one
clientip() {
  local ip; ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$NAME")
  local seen; seen=$(curl -fs --max-time 5 "http://$ip/ip" || echo "no answer")
  local gw; gw=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' "$NAME")
  echo "[14] client IP seen by the proxy: $seen (real client: $gw)"
}

reboot() {
  echo "==> rebooting $NAME"
  docker restart "$NAME" >/dev/null
  wait_boot
}

all() {
  down; up
  local failed=() p
  phase seed || failed+=(seed)
  clientip
  for p in dryrun interrupt rerun verify; do phase "$p" || failed+=("$p"); done
  clientip
  for p in force rollback; do phase "$p" || failed+=("$p"); done
  reboot; phase boot || failed+=(boot-before-finalize)
  phase finalize || failed+=(finalize)
  reboot; phase boot || failed+=(boot-after-finalize)
  echo
  docker exec "$NAME" cat /root/test-logs/results | awk '{printf "  %-12s %3d passed %3d failed\n", $1, $2, $3}'
  if ((${#failed[@]})); then echo "FAILED phases: ${failed[*]}  (logs: docker exec $NAME ls /root/test-logs)"; exit 1; fi
  echo "ALL PHASES PASSED"
}

case "${1:-all}" in
  all) all ;;
  up) up ;;
  down) down ;;
  build) build ;;
  reboot) reboot ;;
  shell) docker exec -it "$NAME" bash ;;
  clientip) clientip ;;
  seed|dryrun|interrupt|rerun|verify|force|rollback|boot|finalize) phase "$1" ;;
  *) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
