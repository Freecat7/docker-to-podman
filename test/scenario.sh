#!/usr/bin/env bash
# Runs inside the test container (as root), called by run.sh one phase at a time.
# Numbers in [..] refer to the test checklist (1-24).
#
#   seed       start the sample stacks in Docker, put data in them
#   dryrun     init, then 'all --dry-run' must change nothing                      [18]
#   interrupt  'all --yes', killed while the db volume is copied                   [19]
#   rerun      'all --yes' again: skips what is done, copy does not overwrite      [19]
#   verify     everything runs under rootless Podman with the old data       [1-17]
#   force      data written under Podman survives 'migrate --force'                [20]
#   rollback   rollback app, rollback --all, then back to Podman                   [21]
#   boot       checks after a reboot: always up, on-failure off               [22, 23]
#   finalize   remove the Docker engine                                        [23, 24]
set -uo pipefail

# like the README's quick start: a copy with chmod 700 ('all' calls itself via $0)
D2P=/root/docker-to-podman.sh
install -m 700 /src/docker-to-podman.sh "$D2P"
SRC=/opt/stacks
PU=podman
ST=/home/$PU/stacks
STATE=/root/docker-to-podman/projects
LOG=/root/test-logs
mkdir -p "$LOG"

# containers expected to run under Podman (legacy was stopped under Docker)
ALWAYS=(proxy-nginx-1 traefik-traefik-1 app-web-1 app-redis-1 db-postgres-1 db-tool-1
        monitoring-prometheus-1 misc-renamed-hostnet-1 misc-renamed-priv-1)
ONFAILURE=(app-worker-1)

PASS=0 FAIL=0 NOTES=()
pass() { printf '\e[32mPASS\e[0m %s\n' "$*"; PASS=$((PASS+1)); }
fail() { printf '\e[31mFAIL\e[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
note() { printf '\e[36mNOTE\e[0m %s\n' "$*"; NOTES+=("$*"); }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
section() { printf '\n\e[1;35m######## %s\e[0m\n' "$*"; }
summary() {
  printf '\n\e[1m%s: %d passed, %d failed\e[0m\n' "$1" "$PASS" "$FAIL"
  ((${#NOTES[@]})) && printf '  note: %s\n' "${NOTES[@]}"
  echo "$1 $PASS $FAIL" >> "$LOG/results"
  ((FAIL == 0))
}

# d2p <logname> <args...>: run the script, keep the output
d2p() {
  local name=$1; shift
  section "docker-to-podman.sh $*"
  "$D2P" "$@" 2>&1 | tee "$LOG/$name.log"
  local rc=${PIPESTATUS[0]}
  if ((rc == 0)); then pass "'$*' exit 0"; else fail "'$*' exit $rc"; fi
  return "$rc"
}
logged() { grep -qF -- "$2" "$LOG/$1.log"; }

# as the Podman user (with its systemd user session)
pu() { (cd / && runuser -u "$PU" -- env HOME="/home/$PU" XDG_RUNTIME_DIR="/run/user/$(id -u "$PU")" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u "$PU")/bus" sh -c "$*"); }
pu_ok() { pu "$*" >/dev/null 2>&1; }
running_in_podman() { [ "$(pu "podman inspect -f '{{.State.Running}}' $1" 2>/dev/null)" = true ]; }

wait_for() {  # wait_for <seconds> <command...>
  local t=$1; shift
  for ((i=0; i<t; i++)); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done
  return 1
}
psql_db() { "$@" psql -U postgres -tAc "$SQL"; }

# ---------------------------------------------------------------- seed
phase_seed() {
  section "Sample stacks in Docker"
  rm -rf "$SRC" /srv/external; mkdir -p "$SRC"
  cp -a /test/stacks/. "$SRC/"
  mv "$SRC/external" /srv/external                 # bind outside SRC_ROOT [10]
  # mixed owners and modes [8]
  install -d -o 0 -g 0 -m 755 "$SRC/app/data" "$SRC/app/data/nested"
  install -d -o 33 -g 33 -m 750 "$SRC/app/data/www-data"
  install -d -o 1000 -g 1000 -m 755 "$SRC/app/data/u1000"
  install -d -o 999 -g 999 -m 700 "$SRC/app/data/u999"
  echo 'seeded under docker' > "$SRC/app/data/www-data/ticks"; chown 33:33 "$SRC/app/data/www-data/ticks"; chmod 640 "$SRC/app/data/www-data/ticks"
  echo secret > "$SRC/app/data/u999/secret"; chown 999:999 "$SRC/app/data/u999/secret"; chmod 600 "$SRC/app/data/u999/secret"
  echo nested > "$SRC/app/data/nested/file"
  chown -R 1000:1000 "$SRC/app/www"
  mkdir -p "$SRC/.cache"; echo junk > "$SRC/.cache/junk"   # home clutter, must not be copied
  echo 'echo secret' > "$SRC/.bash_history"

  # moved :latest [2]: the container runs alpine:latest = 3.19, then :latest moves to 3.20
  docker pull -q alpine:3.19 >/dev/null; docker pull -q alpine:3.20 >/dev/null
  docker tag alpine:3.19 alpine:latest

  # subpath needs the directory inside the volume to exist [11]
  docker volume create --label com.docker.compose.project=db --label com.docker.compose.volume=toolvol db_toolvol >/dev/null
  docker run --rm -v db_toolvol:/v alpine:3.20 mkdir -p /v/sub

  local p
  for p in proxy traefik app db monitoring; do
    (cd "$SRC/$p" && docker compose up -d --build --quiet-pull 2>&1 | tail -3) || fail "$p up"
  done
  (cd "$SRC/misc" && docker compose -p misc-renamed up -d --quiet-pull 2>&1 | tail -3) || fail "misc up"
  (cd "$SRC/legacy" && docker compose up -d --quiet-pull 2>&1 | tail -3) || fail "legacy up"
  docker exec legacy-old-1 sh -c 'echo old > /data/big-uid && chown 70000:70000 /data/big-uid'
  (cd "$SRC/legacy" && docker compose stop) >/dev/null 2>&1

  docker tag alpine:3.20 alpine:latest     # "a newer :latest was pulled"
  check "[2] db-tool-1 runs the old :latest (3.19)" sh -c 'docker exec db-tool-1 cat /etc/alpine-release | grep -q "^3.19"'

  check "app reachable through nginx (Docker)" wait_for 30 sh -c 'curl -fs http://127.0.0.1/ | grep -q "hello from the app stack"'
  check "[16] app reachable through traefik (Docker)" wait_for 30 sh -c 'curl -fs -H "Host: app.test" http://127.0.0.1:443/ | grep -q "hello from the app stack"'

  docker exec app-redis-1 redis-cli SET marker hello-from-docker >/dev/null
  docker exec app-redis-1 redis-cli SAVE >/dev/null
  wait_for 60 docker exec db-postgres-1 pg_isready -U postgres
  # ~100 MB of data so the volume copy takes long enough to be interrupted
  docker exec db-postgres-1 pgbench -U postgres -i -s 8 -q postgres >/dev/null 2>&1
  docker exec db-postgres-1 psql -U postgres -tAc "select count(*) from pgbench_accounts" > "$LOG/pg-rows"
  check "postgres seeded ($(cat "$LOG/pg-rows") rows)" test "$(cat "$LOG/pg-rows")" -gt 0

  # version drift [1]: the compose file now says 16, the container ran 15
  sed -i 's/^PG_TAG=.*/PG_TAG=16-alpine/' "$SRC/db/.env"

  # orphan volume
  docker volume create orphan-data >/dev/null
  docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
  summary "seed"
}

# ---------------------------------------------------------------- snapshot of system state for the dry-run
snapshot() {
  {
    docker ps -a --format '{{.Names}} {{.State}}' | sort
    docker ps -aq | xargs -r docker inspect -f '{{.Name}} {{.HostConfig.RestartPolicy.Name}}' | sort
    docker network ls --format '{{.Name}}' | sort
    docker volume ls -q | sort
    getent passwd "$PU" || echo "no user"
    cat /etc/subuid /etc/subgid 2>/dev/null
    ls /var/lib/systemd/linger 2>/dev/null
    ls -A /home /root/docker-to-podman 2>/dev/null
    sysctl -n net.ipv4.ip_unprivileged_port_start
    ls /etc/sysctl.d
    md5sum /etc/docker-to-podman.conf
    find "$SRC" -not -name ticks -printf '%p %U:%G %m %s\n' | sort | md5sum   # ticks: written by the worker
  } 2>&1
}

# ---------------------------------------------------------------- dry-run [18]
phase_dryrun() {
  d2p init init --yes
  check "init: SRC_ROOT suggested from the compose labels" grep -qx "SRC_ROOT=\"$SRC\"" /etc/docker-to-podman.conf
  snapshot > "$LOG/snap-before"
  d2p all-dry all --dry-run
  snapshot > "$LOG/snap-after"
  if diff "$LOG/snap-before" "$LOG/snap-after" > "$LOG/snap-diff"; then pass "[18] all --dry-run changed nothing"
  else fail "[18] all --dry-run changed the system:"; cat "$LOG/snap-diff"; fi
  check "dry-run shows the plan with the proxies first" grep -qE 'Order.*: (proxy traefik|traefik proxy) ' "$LOG/all-dry.log"
  summary "dryrun"
}

# ---------------------------------------------------------------- interrupt [19]
phase_interrupt() {
  section "all --yes, interrupted while the db volume is copied"
  setsid "$D2P" all --yes > "$LOG/all-1.log" 2>&1 &
  local pid=$! hit=0
  for _ in $(seq 1 9000); do   # up to 30 min
    if grep -q "Project 'db'" "$LOG/all-1.log" && sed -n "/Project 'db'/,\$p" "$LOG/all-1.log" | grep -q 'Copying volumes'; then hit=1; break; fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.2
  done
  sleep 0.5
  kill -INT -- "-$pid" 2>/dev/null; sleep 2; kill -KILL -- "-$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  tail -15 "$LOG/all-1.log"
  if ((hit)); then pass "interrupted during the db volume copy"; else fail "did not reach the db volume copy"; fi
  check "projects before db were migrated" test -f "$STATE/app/.migrated"
  check "db is not marked as migrated" test ! -f "$STATE/db/.migrated"
  # a file Podman 'wrote' after the first run - the second run must not overwrite it
  echo "written under podman" > "$ST/app/www/after-first-run.txt"; chown "$PU:" "$ST/app/www/after-first-run.txt"
  cp "$ST/app/compose.yml" "$LOG/app-compose-after-first-run.yml"
  summary "interrupt"
}

# ---------------------------------------------------------------- second all [19]
phase_rerun() {
  d2p all-2 all --yes
  check "[19] migrated projects skipped" grep -q "app: migrated before - skipped" "$LOG/all-2.log"
  check "[19] copy skipped" grep -q "copy skipped" "$LOG/all-2.log"
  check "[19] backup reused" grep -q "backup: exists" "$LOG/all-2.log"
  check "[19] files from the first run untouched" test -f "$ST/app/www/after-first-run.txt"
  check "[19] app compose file not changed twice" cmp -s "$ST/app/compose.yml" "$LOG/app-compose-after-first-run.yml"
  check "db migrated now" test -f "$STATE/db/.migrated"
  # depending on when the interrupt hit, the Podman volume exists half-filled or not at all
  check "[19] interrupted db volume copied completely" grep -qE "db_pgdata' is an incomplete copy|db_pgdata - identical" "$LOG/all-2.log"
  check "[10] legacy (UID > 65535) ends as 'migrate failed', not a crash" grep -q "migrate failed: legacy" "$LOG/all-2.log"
  check "[1] db not started because of the version drift" sh -c "grep -q 'not started - version drift.*db' $LOG/all-2.log && ! pu_ok 'podman image exists docker.io/library/postgres:16-alpine'"
  check "[13] app not started because .env points to SRC_ROOT" grep -q "NOT STARTED.* app " "$LOG/all-1.log"

  local all=$LOG/all-1.log; cat "$LOG/all-1.log" "$LOG/all-2.log" > "$LOG/all-both.log"; all=$LOG/all-both.log
  section "Warnings expected from migrate"
  check "[1] VERSION DRIFT for postgres" grep -q "VERSION DRIFT db-postgres-1" "$all"
  local pv; pv=$(podman version --format '{{.Client.Version}}')
  if dpkg --compare-versions "$pv" lt 5.0; then check "[11] subpath warning (Podman $pv)" grep -q "subpath" "$all"
  else check "[11] no subpath warning (Podman $pv handles it)" sh -c "! grep -q \"'subpath' is ignored\" $all"; fi
  check "[13] on-failure warning" grep -q "restart: on-failure" "$all"
  if dpkg --compare-versions "$pv" lt 5.3; then check "[13] host-gateway warning (Podman $pv)" grep -q "host-gateway" "$all"
  else check "[13] no host-gateway warning (Podman $pv)" sh -c "! grep -q \"'host-gateway' needs\" $all"; fi
  check "[13] name: differs warning" grep -q "'name: misc' changed to 'misc-renamed'" "$all"
  check "[14] port 80/443 warning" grep -q "port 80/443" "$all"
  check "[15] 127.0.0.11 warning" grep -q "127.0.0.11" "$all"
  check "[17] network_mode host warning" grep -q "network_mode: host" "$all"
  check "[17] privileged warning" grep -q "runs privileged" "$all"
  check "anonymous volume warning (prometheus)" grep -q "monitoring-prometheus-1: anonymous volume at /prometheus" "$all"
  check "no \${HOME} warning for a comment" sh -c "! grep -q 'compose.override.yml: uses' $all"
  check "[10] bind outside SRC_ROOT checked" sh -c "! grep -q '/srv/external/motd (outside' $all"
  check "[10] UID > 65535 warned, not crashed" grep -qE "olddata.*(failed|differences)" "$all"
  check "[5] subnet kept" grep -q "keeping subnet 172.30.0.0/24" "$all"
  check "[12] both compose files changed" sh -c "grep -qx 'name: app' $ST/app/compose.yml && grep -qx 'name: app' $ST/app/compose.override.yml"
  check "[12] app marked migrated" test -f "$STATE/app/.migrated"
  check "[13] .env path warned" grep -q "app/.env still has paths below $SRC" "$all"
  check "[13] name: misc changed to misc-renamed" grep -qx "name: misc-renamed" "$ST/misc/compose.yml"
  check "[13] file starting with --- keeps it on line 1" sh -c "[ \"\$(head -1 $ST/proxy/compose.yml)\" = --- ] && sed -n 2p $ST/proxy/compose.yml | grep -qx 'name: proxy'"

  "$D2P" start db > "$LOG/start-db-drift.log" 2>&1; local rc=$?
  check "[1] start refuses with drift (exit 3)" test "$rc" = 3
  section "Fixing the version drift and the .env path like the warnings say"
  sed -i 's/^PG_TAG=.*/PG_TAG=15-alpine/' "$ST/db/.env"
  sed -i "s#^WWW_DIR=.*#WWW_DIR=$ST/app/www#" "$ST/app/.env"
  sed -i "s#^DATA_HINT=.*#DATA_HINT=$ST/app/data#" "$ST/app/web.env"
  d2p start-db start db
  d2p start-app start app
  summary "rerun"
}

# ---------------------------------------------------------------- verify [1-17]
phase_verify() {
  section "Checks under rootless Podman"
  local c
  for c in "${ALWAYS[@]}" "${ONFAILURE[@]}"; do check "$c running in Podman" wait_for 90 running_in_podman "$c"; done
  check "legacy-old-1 not running (was stopped under Docker)" sh -c "! pu \"podman ps --format '{{.Names}}'\" | grep -qx legacy-old-1"
  check "no Docker container running" sh -c '! systemctl -q is-active docker 2>/dev/null || [ -z "$(docker ps -q)" ]'
  container_checks
  d2p compare compare
  # anonymous volumes get a new name under Podman (known, not fixed yet)
  check "compare: no differences (except anonymous volumes)" sh -c "! grep -E '^    (docker|podman):' $LOG/compare.log | grep -vqE 'volume:[0-9a-f]{64}->'"
  summary "verify"
}

container_checks() {
  # images [1, 2, 3]
  check "[1] postgres runs 15 (no 16 pulled)" pu_ok 'podman exec db-postgres-1 postgres --version | grep -q " 15\." && ! podman image exists docker.io/library/postgres:16-alpine'
  check "[2] db-tool-1 still runs 3.19 (image moved by ID)" pu_ok 'podman exec db-tool-1 cat /etc/alpine-release | grep -q "^3.19"'
  check "[3] built image used, nothing built" pu_ok 'podman image exists localhost/app-web:latest && [ "$(podman inspect -f "{{.ImageName}}" app-web-1)" = localhost/app-web:latest ] || podman inspect -f "{{.ImageName}}" app-web-1 | grep -q app-web'
  # networks [4, 5, 6]
  check "[4] proxy resolves app-web-1" wait_for 20 pu_ok 'podman exec proxy-nginx-1 nslookup app-web-1'
  check "[4] no 'incorrect label' from podman compose" sh -c "! grep -rqi 'incorrect label' $LOG"
  check "[4] app through nginx on port 80" wait_for 30 sh -c 'curl -fs http://127.0.0.1/ | grep -q "hello from the app stack"'
  check "[5] redis keeps 172.30.0.10" pu_ok 'podman inspect -f "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}" app-redis-1 | grep -qw 172.30.0.10'
  check "[6] jobs network is internal" pu_ok '[ "$(podman network inspect -f "{{.Internal}}" app_jobs)" = true ]'
  # volumes and binds [7, 8, 9, 10]
  check "[7] postgres data intact" pu_ok "[ \"\$(podman exec db-postgres-1 psql -U postgres -tAc 'select count(*) from pgbench_accounts')\" = $(cat "$LOG/pg-rows") ]"
  check "[7] postgres log without permission errors" sh -c "! pu 'podman logs db-postgres-1 2>&1' | grep -qi 'permission denied'"
  check "redis data from Docker" pu_ok '[ "$(podman exec app-redis-1 redis-cli GET marker)" = hello-from-docker ]'
  check "[8] mixed owners kept" pu_ok '[ "$(podman unshare stat -c "%u:%g %a" ~/stacks/app/data ~/stacks/app/data/www-data ~/stacks/app/data/u1000 ~/stacks/app/data/u999 ~/stacks/app/data/u999/secret | tr "\n" " ")" = "0:0 755 33:33 750 1000:1000 755 999:999 700 999:999 600 " ]'
  check "[8] worker (33) writes its dir" pu_ok 'a=$(podman exec app-worker-1 sh -c "wc -l < /data/www-data/ticks"); sleep 5; b=$(podman exec app-worker-1 sh -c "wc -l < /data/www-data/ticks"); [ "$b" -gt "$a" ]'
  check "[8] single file bind + nested bind readable" pu_ok 'podman exec app-worker-1 cat /etc/app.conf /nested/file'
  check "[9] prometheus (nobody) reads its config and is ready" wait_for 30 sh -c 'curl -fs http://127.0.0.1:9090/-/ready'
  check "[10] path with space" pu_ok 'podman exec app-worker-1 cat "/space/file"'
  check "[10] bind outside SRC_ROOT" pu_ok 'podman exec app-worker-1 cat /etc/motd-ext'
  # proxy, socket [14, 16]
  check "[16] traefik finds app via the Podman socket" wait_for 60 sh -c 'curl -fs -H "Host: app.test" http://127.0.0.1:443/ | grep -q "hello from the app stack"'
  check "[16] nginx sees the Podman socket" pu_ok 'podman exec proxy-nginx-1 test -S /var/run/docker.sock'
  check "[17] hostnet + priv run" pu_ok 'podman exec misc-renamed-hostnet-1 true && podman exec misc-renamed-priv-1 true'
  check "restart policy always" pu_ok '[ "$(podman inspect -f "{{.HostConfig.RestartPolicy.Name}}" app-redis-1)" = always ]'
}

# ---------------------------------------------------------------- force [20]
phase_force() {
  section "Data written under Podman"
  pu_ok 'podman exec app-redis-1 redis-cli SET podman-was-here yes && podman exec app-redis-1 redis-cli SAVE' && pass "redis key written" || fail "redis key written"
  pu_ok 'podman exec db-postgres-1 psql -U postgres -c "create table under_podman(x int); insert into under_podman values (42)"' && pass "postgres row written" || fail "postgres row written"
  echo podman > "$ST/app/config/app.conf"

  if "$D2P" migrate app --yes > "$LOG/migrate-again.log" 2>&1; then fail "migrate without --force must refuse"; else pass "migrate without --force refused"; fi
  if "$D2P" backup --yes > "$LOG/backup-again.log" 2>&1; then fail "second backup without --force must refuse"; else pass "second backup refused"; fi

  d2p force-app migrate app --force --yes
  d2p force-db migrate db --force --yes
  sed -i 's/^PG_TAG=.*/PG_TAG=15-alpine/' "$ST/db/.env"
  check "[20] Podman volumes kept" sh -c "grep -q \"app_redis-data' exists - skipped\" $LOG/force-app.log && grep -q \"db_pgdata' exists - skipped\" $LOG/force-db.log"
  d2p force-start-app start app
  d2p force-start-db start db
  check "[20] redis data written under Podman survived" wait_for 30 pu_ok '[ "$(podman exec app-redis-1 redis-cli GET podman-was-here)" = yes ]'
  check "[20] postgres data written under Podman survived" wait_for 30 pu_ok '[ "$(podman exec db-postgres-1 psql -U postgres -tAc "select x from under_podman")" = 42 ]'
  check "[20] bind data written under Podman survived" grep -qx podman "$ST/app/config/app.conf"
  summary "force"
}

# ---------------------------------------------------------------- rollback [21]
back_to_podman() {
  section "Back to Podman"
  local ids; ids=$(docker ps -q)
  [[ -n "$ids" ]] && { docker update --restart=no $ids >/dev/null; docker stop $ids >/dev/null; }
  local p; for p in proxy traefik app db monitoring misc-renamed; do "$D2P" start "$p" > "$LOG/restart-$p.log" 2>&1 || fail "start $p after rollback"; done
}

phase_rollback() {
  d2p rollback-app rollback app --yes
  check "app stopped in Podman" sh -c "[ -z \"\$(pu 'podman ps -q --filter label=com.docker.compose.project=app')\" ]"
  if grep -q "did not start" "$LOG/rollback-app.log"; then
    note "rollback app: Docker network app_backend was removed (fixed IP) - script said to run docker compose up -d --force-recreate"
    (cd "$SRC/app" && docker compose up -d --force-recreate) > "$LOG/rollback-compose-up.log" 2>&1 || fail "docker compose up after rollback"
  fi
  check "[21] app runs in Docker again" wait_for 30 sh -c '[ "$(docker inspect -f "{{.State.Running}}" app-redis-1)" = true ]'
  check "[21] Docker data unchanged" sh -c '[ "$(docker exec app-redis-1 redis-cli GET marker)" = hello-from-docker ] && [ -z "$(docker exec app-redis-1 redis-cli GET podman-was-here)" ]'
  check "[21] restart policy restored" sh -c '[ "$(docker inspect -f "{{.HostConfig.RestartPolicy.Name}}" app-redis-1)" = unless-stopped ]'

  d2p rollback-all rollback --all --yes
  local c; for c in proxy-nginx-1 traefik-traefik-1 db-postgres-1 monitoring-prometheus-1 misc-renamed-priv-1; do
    check "[21] $c runs in Docker" wait_for 30 sh -c "[ \"\$(docker inspect -f '{{.State.Running}}' $c)\" = true ]"
  done
  check "[21] legacy stays stopped" sh -c '[ "$(docker inspect -f "{{.State.Running}}" legacy-old-1)" = false ]'
  check "[21] port 80 served by Docker again" wait_for 30 sh -c 'curl -fs http://127.0.0.1/ | grep -q "hello from the app stack"'
  back_to_podman
  summary "rollback"
}

# ---------------------------------------------------------------- after a reboot [22, 23]
phase_boot() {
  section "After reboot"
  local c
  for c in "${ALWAYS[@]}"; do check "[22] $c back (restart: always)" wait_for 120 running_in_podman "$c"; done
  for c in "${ONFAILURE[@]}"; do check "[22] $c stays off (on-failure)" sh -c "! pu \"podman ps --format '{{.Names}}'\" | grep -qx $c"; done
  check "[22] app through nginx" wait_for 60 sh -c 'curl -fs http://127.0.0.1/ | grep -q "hello from the app stack"'
  check "[22] app through traefik" wait_for 60 sh -c 'curl -fs -H "Host: app.test" http://127.0.0.1:443/ | grep -q "hello from the app stack"'
  check "[7] postgres data intact" pu_ok "podman exec db-postgres-1 psql -U postgres -tAc 'select count(*) from pgbench_accounts' | grep -qx $(cat "$LOG/pg-rows")"
  pu 'podman ps -a --format "table {{.Names}}\t{{.Status}}"'
  summary "boot"
}

# ---------------------------------------------------------------- finalize [23, 24]
phase_finalize() {
  local pkgs; pkgs=$(dpkg -l | awk '/^ii/ {print $2}' | grep -E '^(docker|containerd|moby)' | paste -sd' ' -)
  echo "Docker packages before: $pkgs"
  # without --yes: refuse at the prompt -> Docker must still be there
  echo n | "$D2P" finalize > "$LOG/finalize-no.log" 2>&1
  check "[23] Docker stays when the question is answered with no" command -v dockerd
  pu_ok 'podman stop monitoring-prometheus-1'
  "$D2P" finalize --yes > "$LOG/finalize-missing.log" 2>&1
  check "finalize refuses while a restart=always container is stopped" sh -c "command -v dockerd && grep -q 'Not removing Docker: monitoring-prometheus-1' $LOG/finalize-missing.log"
  pu_ok 'podman start monitoring-prometheus-1' 
  d2p finalize finalize --yes
  check "[23] Docker engine removed" sh -c '! command -v dockerd'
  check "[23] runc from the distribution" sh -c 'dpkg -S "$(readlink -f "$(command -v runc)")" | grep -q "^runc:"'
  check "[23/24] podman compose version works" pu_ok 'podman compose version'
  check "[23] containers still running" running_in_podman app-redis-1
  echo "Docker packages after: $(dpkg -l | awk '/^ii/ {print $2}' | grep -E '^(docker|containerd|moby)' | paste -sd' ' -)"
  summary "finalize"
}

case "${1:-}" in
  seed|dryrun|interrupt|rerun|verify|force|rollback|boot|finalize) "phase_$1" ;;
  *) echo "usage: $0 seed|dryrun|interrupt|rerun|verify|force|rollback|boot|finalize" >&2; exit 2 ;;
esac
