#!/usr/bin/env bash
# =============================================================================
# docker-to-podman.sh - move Docker Compose stacks to rootless Podman
#
# Moves running Docker Compose projects to rootless Podman, one project at a
# time. Docker data is never deleted. Containers are never started without
# you asking for it. Run everything as root.
#
# Typical order:
#   ./docker-to-podman.sh init                 answer a few questions, writes the config
#   ./docker-to-podman.sh doctor               check prerequisites
#   ./docker-to-podman.sh backup               inventory + full backup (stops Docker containers)
#   ./docker-to-podman.sh setup                create the Podman user, linger, ports, services
#   ./docker-to-podman.sh copy                 copy the stack directory to the Podman user
#   ./docker-to-podman.sh list                 show Compose projects
#   ./docker-to-podman.sh migrate <project> --dry-run
#   ./docker-to-podman.sh migrate <project>    images, networks, volumes, bind data, compose files
#   ./docker-to-podman.sh start <project>      podman compose up -d (as the Podman user)
#   ./docker-to-podman.sh compare [project]    compare Docker and Podman settings
#   ./docker-to-podman.sh finalize             check everything, then remove the Docker engine
#
# Or everything in one go (backup, setup, copy, migrate + start every project, compare):
#   ./docker-to-podman.sh all --dry-run
#   ./docker-to-podman.sh all                  asks once, then runs all steps
#   ./docker-to-podman.sh all --finalize       also removes the Docker engine at the end
#
# Other commands:
#   orphans                list volumes no container uses
#   import-orphans         copy those volumes to Podman as well
#   rollback <project>     stop the Podman project and start the Docker containers again
#   export-quadlets <project>   (experimental) write Quadlet units instead of using Compose
#
# Options:
#   --dry-run      show what would happen, change nothing
#   --yes          do not ask for confirmation
#   --force        migrate a project again / allow a second backup
#   --finalize     with "all": run finalize at the end
#
# Config: /etc/docker-to-podman.conf (written by "init"). Values that are not in
# the config file can also be set as environment variables.
#
# Requires: docker (with the compose plugin), podman >= 4.7, jq, tar,
#           runuser, loginctl. Tested on Ubuntu 24.04 (Podman 4.9) and
#           Debian 13 (Podman 5.4).
# License: MIT. No warranty. Read the README before running it on a server
#          you care about.
# =============================================================================
set -Eeuo pipefail
trap 'echo "ERROR in line $LINENO: $BASH_COMMAND" >&2' ERR

CONFIG_FILE="${CONFIG_FILE:-/etc/docker-to-podman.conf}"
# shellcheck disable=SC1090
[[ -r "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

PODMAN_USER="${PODMAN_USER:-podman}"
SRC_ROOT="${SRC_ROOT:-}"
BACKUP_ROOT="${BACKUP_ROOT:-/root/docker-to-podman}"
SKIP_CONTAINERS="${SKIP_CONTAINERS-}"
COPY_EXCLUDE="${COPY_EXCLUDE:-.ssh .gnupg .cache .local .config .docker .npm .bash_history .bash_logout .bashrc .profile .lesshst .viminfo .wget-hsts .python_history .sudo_as_admin_successful}"
STOP_TIMEOUT="${STOP_TIMEOUT:-120}"
DRY_RUN=0
ASSUME_YES=0
FORCE=0
FINALIZE=0
DOCTOR_MISS=0
WARNINGS=()

# ---------------------------------------------------------------- helpers
log()  { printf '\n\e[1;34m==>\e[0m \e[1m%s\e[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    \e[32m✓\e[0m %s\n' "$*"; }
warn() { printf '    \e[1;33m!\e[0m %s\n' "$*" >&2; WARNINGS+=("$*"); }
die()  { printf '\e[1;31mERROR:\e[0m %s\n' "$*" >&2; exit 1; }

run() {
  if ((DRY_RUN)); then printf '    [dry-run]'; printf ' %q' "$@"; printf '\n'; else "$@"; fi
}

# in_list <value> "<space separated list>"
in_list() { local x=$1 e; for e in $2; do [[ "$e" == "$x" ]] && return 0; done; return 1; }

print_warnings() {
  if ((${#WARNINGS[@]})); then
    printf '\n    \e[1;33mWarnings (%d):\e[0m\n' "${#WARNINGS[@]}"
    printf '      - %s\n' "${WARNINGS[@]}"
  fi
}

confirm() {
  ((ASSUME_YES || DRY_RUN)) && return 0
  local a; read -r -p "    $1 [y/N] " a
  [[ "$a" =~ ^[yYjJ]$ ]] || die "Aborted."
}

ask() {  # ask <variable> <question> <default>
  local var=$1 q=$2 def=$3 a
  if ((ASSUME_YES)); then printf -v "$var" '%s' "$def"; return; fi
  read -r -p "    $q [$def] " a
  printf -v "$var" '%s' "${a:-$def}"
}

need_root() { [[ $EUID -eq 0 ]] || die "Please run as root (sudo -i)."; }

load_user() {
  if id "$PODMAN_USER" >/dev/null 2>&1; then
    USER_UID=$(id -u "$PODMAN_USER")
    USER_HOME=$(getent passwd "$PODMAN_USER" | cut -d: -f6)
  else
    USER_UID=""
    USER_HOME="/home/$PODMAN_USER"
  fi
  STACKS="${STACKS:-$USER_HOME/stacks}"
  SOCK="/run/user/${USER_UID:-UID}/podman/podman.sock"
  STATE="$BACKUP_ROOT/projects"
}

user_env() {
  echo HOME="$USER_HOME" XDG_RUNTIME_DIR="/run/user/$USER_UID" \
       DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$USER_UID/bus"
}
# run as the Podman user (always, also in dry-run - read-only things only)
user_exec() {
  # shellcheck disable=SC2046
  (cd / && runuser -u "$PODMAN_USER" -- env $(user_env) "$@")
}
# run as the Podman user, only print in dry-run
as_user() {
  if ((DRY_RUN)); then printf '    [dry-run as %s]' "$PODMAN_USER"; printf ' %q' "$@"; printf '\n'; else user_exec "$@"; fi
}

podman_version() { podman version --format '{{.Client.Version}}' 2>/dev/null || echo 0.0.0; }
podman_at_least() {  # podman_at_least <major> <minor>
  local v maj min; v=$(podman_version); maj=${v%%.*}; min=${v#*.}; min=${min%%.*}
  (( maj > $1 || (maj == $1 && min >= $2) ))
}

latest_backup() { [[ -L "$BACKUP_ROOT/latest" ]] && readlink -f "$BACKUP_ROOT/latest" || true; }

# path below SRC_ROOT -> same path below STACKS
map_path() {
  local p=$1
  if [[ -n "$SRC_ROOT" && ( "$p" == "$SRC_ROOT" || "$p" == "$SRC_ROOT"/* ) ]]; then echo "$STACKS${p#"$SRC_ROOT"}"; else echo "$p"; fi
}

# short image names -> fully qualified (Podman asks otherwise)
full_image() {
  local i=$1 first=${1%%/*}
  if [[ "$i" == */* ]]; then
    if [[ "$first" == *.* || "$first" == *:* || "$first" == localhost ]]; then echo "$i"; else echo "docker.io/$i"; fi
  else
    echo "docker.io/library/$i"
  fi
}
with_tag() { local i=$1; [[ "${i##*/}" == *:* || "$i" == *@* ]] && echo "$i" || echo "$i:latest"; }

project_cids() { docker ps -aq --filter "label=com.docker.compose.project=$1"; }

# ---------------------------------------------------------------- preflight
preflight() {
  need_root
  local c
  for c in docker podman jq runuser loginctl tar; do command -v "$c" >/dev/null || die "'$c' is missing."; done
  docker compose version >/dev/null 2>&1 || die "'docker compose' (plugin) is missing."
  [[ -n "$SRC_ROOT" ]] || die "SRC_ROOT is not set. Run: $0 init"
  [[ -n "$USER_UID" ]] || die "User '$PODMAN_USER' does not exist. Run: $0 setup"
  grep -q "^$PODMAN_USER:" /etc/subuid && grep -q "^$PODMAN_USER:" /etc/subgid \
    || die "No subuid/subgid entry for '$PODMAN_USER'. Run: $0 setup"
  podman_at_least 4 7 || die "Podman $(podman_version) is too old - 'podman compose' needs 4.7 or newer."
  [[ "$(loginctl show-user "$PODMAN_USER" -p Linger --value 2>/dev/null)" == "yes" ]] \
    || die "Linger is off for '$PODMAN_USER'. Run: $0 setup"
  [[ -d /run/user/$USER_UID ]] || die "/run/user/$USER_UID is missing - check 'loginctl enable-linger $PODMAN_USER'."
}

# ---------------------------------------------------------------- init
cmd_init() {
  need_root
  command -v docker >/dev/null || die "Docker is not installed - nothing to migrate."
  log "Setup questions (press Enter to accept the default)"

  # suggest SRC_ROOT: common parent of all compose working directories
  local wds def_src=""
  wds=$(docker ps -aq | xargs -r docker inspect | jq -r '.[].Config.Labels["com.docker.compose.project.working_dir"] // empty' | sort -u)
  if [[ -n "$wds" ]]; then
    info "Compose projects were started from:"
    printf '%s\n' "$wds" | sed 's/^/      /'
    def_src=$(printf '%s\n' "$wds" | awk 'NR==1{p=$0; next} {while (index($0"/", p"/")!=1) {sub("/[^/]*$","",p)}} END{print p}')
    [[ -z "$def_src" ]] && def_src="/"
  fi
  [[ -n "$SRC_ROOT" ]] && def_src=$SRC_ROOT

  local a_user a_src a_backup a_skip
  ask a_user   "Name of the new rootless Podman user:" "$PODMAN_USER"
  ask a_src    "Directory that holds your compose files and bind-mounted data (copied to the Podman user):" "${def_src:-/opt/stacks}"
  ask a_backup "Where should backups and migration state go?" "$BACKUP_ROOT"
  ask a_skip   "Containers to leave out (space separated, empty = migrate all):" "$SKIP_CONTAINERS"

  [[ -d "$a_src" ]] || die "$a_src does not exist."
  [[ "$a_src" == "/" ]] && die "SRC_ROOT=/ is not allowed. Use the directory that contains your stacks."

  if ((!DRY_RUN)); then
    umask 077
    cat > "$CONFIG_FILE" <<EOF
# written by docker-to-podman.sh init
PODMAN_USER="$a_user"
SRC_ROOT="$a_src"
BACKUP_ROOT="$a_backup"
SKIP_CONTAINERS="$a_skip"
EOF
    ok "Config written: $CONFIG_FILE"
  fi
  info "Next: $0 doctor"
}

# ---------------------------------------------------------------- doctor
cmd_doctor() {
  need_root
  log "Checking prerequisites"
  local c miss=0
  for c in docker podman jq runuser loginctl tar; do
    if command -v "$c" >/dev/null; then ok "$c"; else warn "$c is missing"; miss=1; fi
  done
  docker compose version >/dev/null 2>&1 && ok "docker compose plugin" || { warn "docker compose plugin is missing"; miss=1; }
  if command -v podman >/dev/null; then
    if podman_at_least 4 7; then ok "podman $(podman_version)"; else warn "podman $(podman_version) - 4.7 or newer is needed"; miss=1; fi
  fi
  for c in netavark aardvark-dns; do
    if command -v "$c" >/dev/null || [[ -x /usr/lib/podman/$c || -x /usr/libexec/podman/$c ]]; then ok "$c"; else warn "$c is missing (container name resolution will not work)"; miss=1; fi
  done
  command -v machinectl >/dev/null && ok "machinectl" || warn "machinectl is missing (package systemd-container) - needed to switch to the Podman user cleanly"
  command -v newuidmap >/dev/null && ok "newuidmap" || { warn "newuidmap is missing (package uidmap)"; miss=1; }
  # rootless network: Podman 4 uses slirp4netns by default, Podman 5 pasta (package passt).
  # Ubuntu/Debian only recommend them - without them every rootless container fails to start.
  if command -v podman >/dev/null; then
    local netcmd; if podman_at_least 5 0; then netcmd=pasta; else netcmd=slirp4netns; fi
    if command -v "$netcmd" >/dev/null || [[ -x /usr/libexec/podman/$netcmd || -x /usr/lib/podman/$netcmd ]]; then ok "$netcmd (rootless network)"
    else warn "$netcmd is missing (package ${netcmd/pasta/passt}) - rootless Podman $(podman_version) cannot start containers without it"; miss=1; fi
    # netavark of Podman 5 (Debian 13, Ubuntu 25.04+) sets up networks with nftables
    if podman_at_least 5 0 && ! command -v nft >/dev/null && ! grep -qsE '^[[:space:]]*firewall_driver[[:space:]]*=[[:space:]]*"iptables"' /etc/containers/containers.conf; then
      warn "nft is missing (package nftables) - netavark cannot create networks, containers on a compose network do not start"; miss=1
    else ok "firewall tool for netavark"; fi
  fi

  # OCI runtime must not come from the Docker packages (they take it with them)
  local rt rtpath
  if command -v podman >/dev/null; then
    rt=$(podman info --format '{{.Host.OCIRuntime.Name}}' 2>/dev/null || true)
    rtpath=$(podman info --format '{{.Host.OCIRuntime.Path}}' 2>/dev/null || true)
    if [[ -n "$rtpath" ]] && command -v dpkg >/dev/null; then
      local owner; owner=$(dpkg -S "$rtpath" 2>/dev/null | cut -d: -f1 || true)
      if [[ "$owner" == containerd.io* || "$owner" == docker* ]]; then
        warn "Podman uses $rt from the Docker package '$owner'. 'finalize' installs crun before and runc after removing Docker. Do not install runc while Docker is installed - apt would remove containerd.io and docker-ce."
      else
        ok "OCI runtime $rt ($rtpath${owner:+, package $owner})"
      fi
    fi
  fi

  if [[ -n "$SRC_ROOT" ]]; then ok "SRC_ROOT=$SRC_ROOT"; else warn "SRC_ROOT not set - run: $0 init"; fi
  load_user
  [[ -n "$USER_UID" ]] && ok "user $PODMAN_USER (uid $USER_UID)" || info "user $PODMAN_USER does not exist yet - '$0 setup' creates it"

  local need avail
  need=$(du -sb /var/lib/docker/volumes 2>/dev/null | cut -f1 || echo 0)
  [[ -n "$SRC_ROOT" && -d "$SRC_ROOT" ]] && need=$(( need + $(du -sb "$SRC_ROOT" | cut -f1) ))
  # measure at the nearest existing directory - doctor creates nothing (also not in a dry-run)
  local at=$BACKUP_ROOT; while [[ ! -d "$at" && "$at" != / ]]; do at=$(dirname "$at"); done
  avail=$(df -B1 --output=avail "$at" 2>/dev/null | tail -1 || echo 0)
  info "Space: backup needs about $((need/1024/1024/1024)) GB, Podman copies the same again; $((avail/1024/1024/1024)) GB free at $BACKUP_ROOT"
  (( avail > need * 2 )) || warn "Probably not enough free space for backup plus Podman copy."

  DOCTOR_MISS=$miss
  ((miss)) && info "On Debian/Ubuntu: apt install podman netavark aardvark-dns passt slirp4netns nftables uidmap dbus-user-session systemd-container jq crun"
  print_warnings
}

# ---------------------------------------------------------------- backup
cmd_backup() {
  need_root
  [[ -n "$SRC_ROOT" && -d "$SRC_ROOT" ]] || die "SRC_ROOT is not set or missing. Run: $0 init"
  if [[ -n "$(latest_backup)" ]] && ((!FORCE)); then
    die "A backup exists already ($(latest_backup)). Its containers are stopped now - a new backup would record them as stopped, and 'rollback' could no longer start them. Use --force only if you really want a second one."
  fi
  local dir; dir="$BACKUP_ROOT/backup-$(date +%Y%m%d-%H%M%S)"
  log "Backup to $dir"
  info "1. Inventory of all containers, networks, volumes and images"
  info "2. All Docker containers stop (restart policy set to 'no' so they stay stopped)"
  info "3. $SRC_ROOT and every Docker volume are saved as tar"
  confirm "Continue?"
  ((DRY_RUN)) && { info "[dry-run] nothing done"; return; }

  install -d -m 700 "$dir" "$dir/volumes"
  local ids; mapfile -t ids < <(docker ps -aq)
  if ((${#ids[@]})); then docker inspect "${ids[@]}" > "$dir/containers.json"; else echo '[]' > "$dir/containers.json"; fi
  docker network ls -q | xargs -r docker network inspect > "$dir/networks.json"
  docker volume ls -q | xargs -r docker volume inspect > "$dir/volumes.json"
  docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' > "$dir/images.txt"
  jq -r '.[] | select(.State.Running) | .Name | ltrimstr("/")' "$dir/containers.json" > "$dir/running.txt"
  jq -r '.[] | "\(.Name | ltrimstr("/")) \(.HostConfig.RestartPolicy.Name // "no")"' "$dir/containers.json" > "$dir/restart-policies.txt"
  chmod 600 "$dir"/*.json
  ok "inventory: ${#ids[@]} containers, $(wc -l < "$dir/running.txt") running"

  log "Stopping Docker containers"
  if ((${#ids[@]})); then
    docker update --restart=no "${ids[@]}" >/dev/null
    mapfile -t ids < <(docker ps -q)
    ((${#ids[@]})) && docker stop -t "$STOP_TIMEOUT" "${ids[@]}" >/dev/null
  fi
  ok "all stopped"

  log "Saving $SRC_ROOT"
  tar --numeric-owner -czpf "$dir/source.tar.gz" -C "$(dirname "$SRC_ROOT")" "$(basename "$SRC_ROOT")"
  ok "$(du -h "$dir/source.tar.gz" | cut -f1)  source.tar.gz"

  log "Saving Docker volumes"
  local v mp n=0
  while read -r v; do
    [[ -z "$v" ]] && continue
    mp=$(docker volume inspect -f '{{.Mountpoint}}' "$v")
    tar --numeric-owner -cpf "$dir/volumes/$v.tar" -C "$mp" .
    n=$((n+1)); info "$v ($(du -h "$dir/volumes/$v.tar" | cut -f1))"
  done < <(docker volume ls -q)
  ok "$n volumes saved"
  ln -sfn "$dir" "$BACKUP_ROOT/latest"
  info "Undo everything: $0 rollback --all"
  info "Next: $0 setup"
}

# ---------------------------------------------------------------- setup
cmd_setup() {
  need_root
  log "Setting up the rootless Podman user '$PODMAN_USER'"
  command -v podman >/dev/null || die "Podman is not installed. Debian/Ubuntu: apt install podman netavark aardvark-dns passt slirp4netns nftables uidmap dbus-user-session systemd-container jq crun"

  if ! id "$PODMAN_USER" >/dev/null 2>&1; then
    run useradd -m -s /bin/bash "$PODMAN_USER"
    run passwd -l "$PODMAN_USER" >/dev/null
    ok "user created (no password login)"
  else
    ok "user exists"
  fi
  ((DRY_RUN)) || load_user

  if ! grep -q "^$PODMAN_USER:" /etc/subuid || ! grep -q "^$PODMAN_USER:" /etc/subgid; then
    local start
    start=$(cat /etc/subuid /etc/subgid 2>/dev/null | awk -F: 'NF>=3 {e=$2+$3; if (e>m) m=e} END {print (m>100000 ? m : 100000)}')
    run usermod --add-subuids "$start-$((start + 65535))" --add-subgids "$start-$((start + 65535))" "$PODMAN_USER"
  fi
  ok "subuid: $(grep "^$PODMAN_USER:" /etc/subuid 2>/dev/null || echo 'will be added')"

  run loginctl enable-linger "$PODMAN_USER"
  ok "linger on (containers run without login and start at boot)"

  # lowest published host port of all Docker containers
  local low inv; inv=$(latest_backup)
  if [[ -n "$inv" ]]; then low=$(jq -r '.[].HostConfig.PortBindings // {} | to_entries[] | .value[]? | .HostPort | select(. != "") | tonumber' "$inv/containers.json" | sort -n | head -1)
  else low=$(docker ps -aq | xargs -r docker inspect | jq -r '.[].HostConfig.PortBindings // {} | to_entries[] | .value[]? | .HostPort | select(. != "") | tonumber' | sort -n | head -1); fi
  if [[ -n "$low" ]] && (( low < 1024 )); then
    info "A container publishes port $low. Rootless users may only open ports from 1024 up by default."
    confirm "Allow unprivileged ports from $low up (sysctl net.ipv4.ip_unprivileged_port_start=$low)?"
    run sh -c "echo 'net.ipv4.ip_unprivileged_port_start=$low' > /etc/sysctl.d/99-rootless-ports.conf && sysctl -q --system"
    ok "ports from $low allowed"
  fi

  if ((!DRY_RUN)); then
    install -d -o "$PODMAN_USER" -g "$PODMAN_USER" -m 700 "$USER_HOME/.config" "$USER_HOME/.config/containers" "$STACKS"
    for _ in {1..20}; do [[ -d /run/user/$USER_UID ]] && break; sleep 0.5; done
    if [[ "$(user_exec podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" == "true" ]]; then
      ok "rootless Podman works"
    else
      warn "'podman info' as $PODMAN_USER failed - try: machinectl shell $PODMAN_USER@ then 'podman info'"
    fi
    if user_exec systemctl --user enable podman-restart.service >/dev/null 2>&1; then ok "podman-restart enabled (starts restart=always containers at boot)"
    else warn "could not enable podman-restart.service - containers will not come back after a reboot"; fi
    local socks; socks=$( { [[ -n "$inv" ]] && cat "$inv/containers.json" || docker ps -aq | xargs -r docker inspect; } | jq -r '[.[].Mounts[]? | .Source | select(test("docker\\.sock$"))] | length')
    if [[ "${socks:-0}" != "0" ]]; then
      user_exec systemctl --user enable --now podman.socket >/dev/null 2>&1 && ok "podman.socket enabled (containers that mounted docker.sock get this one)"
    fi
    if user_exec podman compose version >/dev/null 2>&1; then ok "podman compose works"
    else warn "'podman compose' found no provider. Keep the docker compose plugin installed, or install podman-compose."; fi
  fi
  info "Switch to the user like this (not with su or sudo -u): machinectl shell $PODMAN_USER@"
  info "Next: $0 copy"
  print_warnings
}

# ---------------------------------------------------------------- bind sources
# copy_bind <source below SRC_ROOT>: copy with the exact UIDs the container saw
copy_bind() {
  local s=$1 rel dst diffs
  rel=${s#"$SRC_ROOT"/}; dst="$STACKS/$rel"
  [[ "$s" == "$SRC_ROOT"/* && "$dst" == "$STACKS"/* ]] || { warn "copy_bind: $s is not below $SRC_ROOT"; return 1; }
  [[ -e "$s" ]] || { warn "bind source $s does not exist - skipped"; return 1; }
  ((DRY_RUN)) && { info "[dry-run] $rel - copy with original UIDs"; return 0; }
  user_exec podman unshare rm -rf "$dst"
  install -d -o "$PODMAN_USER" -g "$PODMAN_USER" "$(dirname "$dst")"
  if [[ -d "$s" ]]; then
    install -d -o "$PODMAN_USER" -g "$PODMAN_USER" "$dst"
    tar -C "$s" --numeric-owner -cpf - . | user_exec podman unshare tar -C "$dst" --numeric-owner -xpf -
  else
    tar -C "$(dirname "$s")" --numeric-owner -cpf - "$(basename "$s")" \
      | user_exec podman unshare tar -C "$(dirname "$dst")" --numeric-owner -xpf -
  fi
  diffs=$(diff <(cd "$(dirname "$s")" && find "$(basename "$s")" -printf '%U:%G %m %p\n' | sort) \
               <(user_exec podman unshare sh -c 'cd "$1" && find "$2" -printf "%U:%G %m %p\n" | sort' _ "$(dirname "$dst")" "$(basename "$dst")") \
          | grep -c '^[<>]' || true)
  if [[ "$diffs" == "0" ]]; then ok "$rel ($(stat -c '%u:%g' "$s"))"; return 0; fi
  warn "$rel - $diffs differences in owner/mode. Check: podman unshare ls -lnR $dst"; return 1
}

# ---------------------------------------------------------------- copy
cmd_copy() {
  preflight
  [[ -d "$SRC_ROOT" ]] || die "$SRC_ROOT does not exist."
  log "$SRC_ROOT -> $STACKS"
  local names=() e b
  shopt -s dotglob
  for e in "$SRC_ROOT"/*; do
    [[ -e "$e" ]] || continue
    b=$(basename "$e"); in_list "$b" "$COPY_EXCLUDE" && continue
    names+=("$b")
  done
  shopt -u dotglob
  ((${#names[@]})) || die "Nothing to copy in $SRC_ROOT."
  info "copying: ${names[*]}"
  info "not copying: $COPY_EXCLUDE"
  confirm "Copy?"
  run install -d -o "$PODMAN_USER" -g "$PODMAN_USER" -m 700 "$STACKS"
  if ((DRY_RUN)); then info "[dry-run] tar | tar, chown -R $PODMAN_USER"
  else
    tar -C "$SRC_ROOT" -cpf - "${names[@]}" | tar -C "$STACKS" -xpf -
    chown -R "$PODMAN_USER:$PODMAN_USER" "$STACKS"
  fi
  ok "copied (all files now belong to $PODMAN_USER = root inside containers)"

  log "Keeping the original owners of bind-mounted paths"
  local srcs s
  mapfile -t srcs < <(docker ps -aq | xargs -r docker inspect | jq -r --arg h "$SRC_ROOT/" '.[].Mounts[] | select(.Type=="bind") | .Source | select(startswith($h))' | sort -u)
  for s in "${srcs[@]}"; do copy_bind "$s" || true; done
  ((${#srcs[@]})) || info "no bind mounts below $SRC_ROOT"

  if ((!DRY_RUN)); then
    find "$STACKS" -type f -user "$PODMAN_USER" \( -name '*.yml' -o -name '*.yaml' -o -name '.env' -o -name '*.env' -o -name '*.toml' \) -exec chmod 600 {} +
    chmod 700 "$USER_HOME" "$STACKS"
  fi
  ok "compose, .env and .toml files set to chmod 600"
  info "$SRC_ROOT stays untouched. migrate copies bind data again after stopping each project."
  info "Next: $0 list"
  print_warnings
}

# ---------------------------------------------------------------- list / orphans
cmd_list() {
  need_root
  local src
  if [[ -n "$(latest_backup)" ]]; then src="$(latest_backup)/containers.json"
  else src=$(mktemp); docker ps -aq | xargs -r docker inspect > "$src"; [[ -s "$src" ]] || echo '[]' > "$src"; fi
  log "Compose projects"
  jq -r '
    group_by(.Config.Labels["com.docker.compose.project"] // "(no compose)")[]
    | "\(.[0].Config.Labels["com.docker.compose.project"] // "(no compose)")\t\(length)\t\([.[] | .Name | ltrimstr("/")] | join(", "))"
  ' "$src" | (printf 'PROJECT\tCOUNT\tCONTAINERS\n'; cat) | column -t -s $'\t'
  [[ -n "$SKIP_CONTAINERS" ]] && info "left out: $SKIP_CONTAINERS"
  info "Containers without a compose project are not migrated by this script."
  info "Migrate the project with the reverse proxy first, then the ones behind it."
}

orphan_volumes() {
  comm -23 <(docker volume ls -q | sort) \
           <(docker ps -aq | xargs -r docker inspect | jq -r '.[].Mounts[] | select(.Type=="volume") | .Name' | sort -u)
}

cmd_orphans() {
  need_root
  log "Volumes no container uses (migrate does not copy them)"
  local v
  while read -r v; do
    [[ -n "$v" ]] && printf '    %-45s %s\n' "$v" "$(du -sh "$(docker volume inspect -f '{{.Mountpoint}}' "$v")" 2>/dev/null | cut -f1)"
  done < <(orphan_volumes)
  info "Copy all of them: $0 import-orphans"
}

# ---------------------------------------------------------------- volumes
# copy_volume <name>: stream a Docker volume into Podman (with labels), verify.
# A marker in $BACKUP_ROOT/volumes-copied says the copy finished. A Podman volume
# without it is an interrupted copy: copied again if no Podman container uses it yet.
copy_volume() {
  local v=$1 mp pmp diffs args done_mark="$BACKUP_ROOT/volumes-copied/$1"
  if user_exec podman volume exists "$v" 2>/dev/null; then
    if [[ -f "$done_mark" ]]; then warn "Podman volume '$v' exists - skipped, nothing overwritten."; return 0; fi
    if [[ -n "$(user_exec podman ps -aq --filter "volume=$v" 2>/dev/null)" ]]; then
      warn "Podman volume '$v' exists, but its copy was never completed, and a Podman container uses it. Kept as it is. If its data is complete: touch $done_mark - else remove the container and the volume and run migrate again."
      return 1
    fi
    if ((DRY_RUN)); then info "[dry-run] $v: incomplete copy from an interrupted run - would be removed and copied again"; return 0; fi
    warn "Podman volume '$v' is an incomplete copy (interrupted run) - removed and copied again."
    user_exec podman volume rm "$v" >/dev/null || { warn "could not remove Podman volume '$v'"; return 1; }
  fi
  mp=$(docker volume inspect -f '{{.Mountpoint}}' "$v")
  info "$v ($(du -sh "$mp" 2>/dev/null | cut -f1))"
  args=(podman volume create)
  while IFS= read -r l; do [[ -n "$l" ]] && args+=(--label "$l"); done \
    < <(docker volume inspect "$v" | jq -r '.[0].Labels // {} | to_entries[] | "\(.key)=\(.value)"')
  as_user "${args[@]}" "$v" >/dev/null
  ((DRY_RUN)) && return 0
  if ! tar --numeric-owner -C "$mp" -cpf - . | user_exec podman volume import "$v" -; then
    warn "import of '$v' failed (UIDs above the subuid range?) - the incomplete Podman volume is removed"
    user_exec podman volume rm "$v" >/dev/null 2>&1 || true
    return 1
  fi
  pmp=$(user_exec podman volume inspect -f '{{.Mountpoint}}' "$v")
  # podman volume import leaves the top directory alone - copy owner and mode
  user_exec podman unshare sh -c 'chown "$1" "$3" && chmod "$2" "$3"' _ "$(stat -c '%u:%g' "$mp")" "$(stat -c '%a' "$mp")" "$pmp"
  install -d -m 700 "$BACKUP_ROOT/volumes-copied" && touch "$done_mark"
  diffs=$(diff <(cd "$mp" && find . -printf '%U:%G %m %p\n' | sort) \
               <(user_exec podman unshare sh -c 'cd "$1" && find . -printf "%U:%G %m %p\n" | sort' _ "$pmp") | grep -c '^[<>]' || true)
  if [[ "$diffs" == "0" ]]; then ok "$v - identical"; return 0; fi
  warn "$v - $diffs differences. Check: podman unshare ls -lnR $pmp"; return 1
}

cmd_import_orphans() {
  preflight
  local vols v failed=()
  mapfile -t vols < <(orphan_volumes)
  ((${#vols[@]})) || { info "No volumes without containers."; return; }
  log "Copying ${#vols[@]} unused volumes to Podman"
  confirm "Copy all?"
  for v in "${vols[@]}"; do copy_volume "$v" || failed+=("$v"); done
  ((${#failed[@]})) && info "with problems: ${failed[*]}"
  print_warnings
}

# ---------------------------------------------------------------- images
# transfer_image <container json> <built 0|1>: move the exact image a container ran to Podman
transfer_image() {
  local cjson=$1 built=$2 name ref id target out loaded tagid
  name=$(jq -r '.Name | ltrimstr("/")' <<<"$cjson")
  ref=$(jq -r '.Config.Image' <<<"$cjson")
  id=$(jq -r '.Image' <<<"$cjson")
  if ((built)); then target="localhost/$(with_tag "${ref##*/}")"   # built from a Dockerfile
  else target=$(with_tag "$(full_image "$ref")"); fi
  if user_exec podman image exists "$target" 2>/dev/null; then
    info "$name: image $target already in Podman"; return 0
  fi
  ((DRY_RUN)) && { info "[dry-run] $name: docker save $ref -> podman load -> $target"; return 0; }
  # save by tag if the tag still points to the image the container ran, else by ID
  tagid=$(docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null || true)
  if [[ "$tagid" == "$id" ]]; then out=$(docker save "$ref" | user_exec podman load 2>&1) || { warn "$name: image transfer failed"; return 1; }
  else out=$(docker save "$id" | user_exec podman load 2>&1) || { warn "$name: image transfer failed"; return 1; }; fi
  loaded=$(sed -nE 's/^Loaded image(\(s\)|s)?: *//p' <<<"$out" | tr ',' '\n' | head -1)
  [[ -n "$loaded" ]] || loaded=${id#sha256:}
  if [[ "$loaded" != "$target" ]]; then
    user_exec podman tag "$loaded" "$target"
    [[ "$loaded" == localhost/* ]] && user_exec podman untag "$loaded" >/dev/null 2>&1 || true
  fi
  ok "$name: $target"
}

# ---------------------------------------------------------------- compose files
# prepare_compose <project> <files...>: edit the copies below STACKS for Podman
prepare_compose() {
  local project=$1; shift
  local f nm
  for f in "$@"; do
    [[ -f "$f" ]] || { warn "$f is missing - run: $0 copy"; continue; }
    if ((DRY_RUN)); then info "[dry-run] $f"; continue; fi
    install -d -m 700 "$STATE/$project/original-compose"
    [[ -f "$STATE/$project/original-compose/$(basename "$f")" ]] || cp -p "$f" "$STATE/$project/original-compose/"
    local before; before=$(mktemp); cp -p "$f" "$before"
    # paths, docker.sock, restart policy
    local esc_src; esc_src=$(printf '%s' "$SRC_ROOT" | sed 's/[][\.*^$+?(){}|#]/\\&/g')
    sed -i -E \
      -e "s#${esc_src}(/|[\"' :]|\$)#${STACKS}\\1#g" \
      -e "s#(^|[[:space:]\"'-])/(var/)?run/docker\\.sock:#\\1${SOCK}:#" \
      -e "s#(source:[[:space:]]*[\"']?)/(var/)?run/docker\\.sock#\\1${SOCK}#" \
      -e "s#^([[:space:]]*restart:[[:space:]]*[\"']?)unless-stopped#\\1always#" \
      "$f"
    # project name, so 'podman compose' finds the same volumes and networks
    nm=$(grep -m1 -E '^name:' "$f" | sed -E "s/^name:[[:space:]]*[\"']?([^\"']*)[\"']?[[:space:]]*$/\\1/" || true)
    if [[ -z "$nm" ]]; then
      if [[ "$(head -1 "$f")" == "---" ]]; then sed -i "1a name: $project" "$f"; else sed -i "1i name: $project" "$f"; fi
    elif [[ "$nm" != "$project" ]]; then
      # Docker ran it as '$project' (docker compose -p): its volumes and networks carry that name
      sed -i -E "0,/^name:/s/^name:.*/name: $project/" "$f"
      warn "$(basename "$f"): 'name: $nm' changed to '$project' - Docker ran the project under that name, and its volumes and networks are called ${project}_*."
    fi
    if cmp -s "$before" "$f"; then ok "$(basename "$f") - unchanged"
    else ok "$(basename "$f") - changed:"; diff "$before" "$f" | grep '^[<>]' | sed 's/^/        /' || true; fi
    rm -f "$before"
    chown "$PODMAN_USER:$PODMAN_USER" "$f"
    # known traps
    grep -nE '^[[:space:]]*subpath:' "$f" >/dev/null && ! podman_at_least 5 0 \
      && warn "$(basename "$f"): volume 'subpath' is ignored by Podman $(podman_version) - the whole volume gets mounted. Mount the volume as a directory instead (see README)."
    grep -nE 'restart:[[:space:]]*["'"'"']?on-failure' "$f" >/dev/null \
      && warn "$(basename "$f"): restart: on-failure does not start after a reboot (podman-restart only handles 'always')."
    grep -nE 'host-gateway' "$f" >/dev/null && ! podman_at_least 5 3 \
      && warn "$(basename "$f"): 'host-gateway' needs Podman 5.3 - use host.containers.internal instead."
    grep -vE '^[[:space:]]*#' "$f" | grep -qE '\$\{?(HOME|USER|LOGNAME|UID)\b' \
      && warn "$(basename "$f"): uses \${HOME}/\${USER}/\${UID} - these are now the values of $PODMAN_USER."
  done
  return 0
}

# version_drift <containers.json> <compose config json>: "name<TAB>compose image<TAB>image that ran"
version_drift() {
  local name svc img_c img_r
  while IFS=$'\t' read -r name svc img_r; do
    [[ -z "$svc" ]] && continue
    jq -e --arg s "$svc" '.services[$s].build' "$2" >/dev/null 2>&1 && continue
    img_c=$(jq -r --arg s "$svc" '.services[$s].image // empty' "$2")
    [[ -z "$img_c" ]] && continue
    if [[ "$(with_tag "$(full_image "$img_c")")" != "$(with_tag "$(full_image "$img_r")")" ]]; then
      printf '%s\t%s\t%s\n' "$name" "$img_c" "$img_r"
    fi
  done < <(jq -r '.[] | [(.Name|ltrimstr("/")), (.Config.Labels["com.docker.compose.service"] // ""), .Config.Image] | @tsv' "$1")
}

# env_files_with_src <dir>: .env / *.env files below the project copy that still name SRC_ROOT
# (compose reads them for variables and env_file - they are not rewritten)
env_files_with_src() {
  [[ -d "$1" ]] || return 0
  find "$1" -maxdepth 2 -type f \( -name .env -o -name '*.env' \) -exec grep -lF -- "$SRC_ROOT/" {} + 2>/dev/null || true
}

# ---------------------------------------------------------------- migrate
cmd_migrate() {
  local project=$1
  preflight
  local inv; inv=$(latest_backup)
  local cids; mapfile -t cids < <(project_cids "$project")
  ((${#cids[@]})) || die "No containers in compose project '$project'. See: $0 list"

  local dir="$STATE/$project" rerun=0
  [[ -f "$dir/.migrated" ]] && rerun=1
  if ((rerun)) && ((!DRY_RUN)) && ((!FORCE)); then
    die "Project '$project' was migrated already ($dir). Use --force to run again (existing Podman volumes and bind data are never overwritten)."
  fi
  install -d -m 700 "$dir"
  echo "$project" > "$dir/project"

  # inspect data from before any change: from the backup if there is one
  local cj="$dir/containers.json"
  if [[ -n "$inv" ]]; then
    jq --arg p "$project" '[.[] | select(.Config.Labels["com.docker.compose.project"] == $p)]' "$inv/containers.json" > "$cj"
  else
    [[ -f "$cj" ]] || docker inspect "${cids[@]}" > "$cj"
    warn "No backup found - run '$0 backup' first if you want a way back."
  fi
  chmod 600 "$cj"
  local skip_json; skip_json=$( (for x in $SKIP_CONTAINERS; do echo "$x"; done) | jq -R . | jq -s .)

  log "Project '$project' - ${#cids[@]} containers"
  jq -r '.[] | "    \(.Name | ltrimstr("/"))  \(.Config.Image)"' "$cj"

  # compose files and working directory
  local wd cfgs files f fargs=() mfiles=()
  wd=$(jq -r '[.[].Config.Labels["com.docker.compose.project.working_dir"] // empty] | unique | .[0] // empty' "$cj")
  cfgs=$(jq -r '[.[].Config.Labels["com.docker.compose.project.config_files"] // empty | split(",")[]] | unique | join(",")' "$cj")
  [[ -n "$wd" && -n "$cfgs" ]] || die "Compose files of '$project' not found in the container labels."
  [[ "$wd" == "$SRC_ROOT" || "$wd" == "$SRC_ROOT"/* ]] || die "$wd is outside SRC_ROOT ($SRC_ROOT). Run '$0 init' with a directory that contains it."
  IFS=',' read -ra files <<<"$cfgs"
  for f in "${files[@]}"; do fargs+=(-f "$f"); mfiles+=("$(map_path "$f")"); done
  info "compose files: ${files[*]}"
  local owner ouid; owner=$(stat -c '%U' "$wd"); ouid=$(stat -c '%u' "$wd")
  (cd "$wd" && env HOME="$(getent passwd "$owner" | cut -d: -f6)" USER="$owner" LOGNAME="$owner" UID="$ouid" \
      docker compose -p "$project" "${fargs[@]}" config --format json) > "$dir/compose.json" 2>"$dir/compose-config.log" \
    || die "'docker compose config' failed, see $dir/compose-config.log"
  chmod 600 "$dir/compose.json"

  # ---------------------------------------------- checks before touching anything
  log "Checks"
  local name img_c img_r
  while IFS=$'\t' read -r name img_c img_r; do
    [[ -n "$name" ]] && warn "VERSION DRIFT $name: compose file says '$img_c', the container ran '$img_r'. Update the compose file (or .env) to '$img_r' before 'start', or a different version will run on your data. 'start' refuses until then."
  done < <(version_drift "$cj" "$dir/compose.json")

  local min_port low_ports
  min_port=$(sysctl -n net.ipv4.ip_unprivileged_port_start 2>/dev/null || echo 1024)
  low_ports=$(jq -r '.[].HostConfig.PortBindings // {} | to_entries[] | .value[]? | .HostPort | select(. != "")' "$cj" | sort -un | awk -v m="$min_port" '$1 < m' | paste -sd, -)
  [[ -n "$low_ports" ]] && warn "ports $low_ports are below $min_port - rootless Podman cannot open them. Run '$0 setup' again or set net.ipv4.ip_unprivileged_port_start."
  if jq -e '[.[].HostConfig.PortBindings // {} | to_entries[] | .value[]? | .HostPort] | any(. == "80" or . == "443")' "$cj" >/dev/null; then
    warn "This project publishes port 80/443. With rootless Podman the reverse proxy sees an internal IP instead of the visitor's IP (CrowdSec, fail2ban, geo blocking and logs break). See README: 'Real client IPs'."
  fi
  while read -r name; do [[ -n "$name" ]] && warn "$name uses network_mode: host - rootless this is the user's network namespace."; done \
    < <(jq -r '.[] | select(.HostConfig.NetworkMode=="host") | .Name | ltrimstr("/")' "$cj")
  while IFS=$'\t' read -r name v; do
    [[ -n "$name" ]] && warn "$name: anonymous volume at $v - Podman creates a new empty one at start, the copied data stays unused. Give it a name in the compose file (volumes: - <name>:$v) before migrating."
  done < <(jq -r --argjson skip "$skip_json" '.[] | select((.Name|ltrimstr("/")) as $n | $skip | index($n) | not) | (.Name|ltrimstr("/")) as $n | .Mounts[]? | select(.Type=="volume" and (.Name|test("^[0-9a-f]{64}$"))) | "\($n)\t\(.Destination)"' "$cj")
  while read -r name; do [[ -n "$name" ]] && warn "$name runs privileged - rootless it only gets the user's privileges."; done \
    < <(jq -r '.[] | select(.HostConfig.Privileged) | .Name | ltrimstr("/")' "$cj")
  while read -r name; do [[ -n "$name" ]] && info "$name mounts docker.sock - it gets the Podman socket instead (full control over this user's containers, not root)."; done \
    < <(jq -r '.[] | select([.Mounts[]? | .Source | test("docker\\.sock$")] | any) | .Name | ltrimstr("/")' "$cj")
  local mwd; mwd=$(map_path "$wd")
  if [[ -d "$mwd" ]]; then
    local hits; hits=$(grep -rIl --exclude-dir={node_modules,.git,vendor,dist,build} '127\.0\.0\.11' "$mwd" 2>/dev/null | head -5 || true)
    [[ -n "$hits" ]] && warn "Docker's DNS address 127.0.0.11 is hard-coded in: $(paste -sd' ' <<<"$hits"). Podman's DNS runs on the network gateway - see README: 'nginx resolver'."
  fi
  ok "done"

  # ---------------------------------------------- stop
  log "Stopping the Docker containers of '$project'"
  confirm "Stop project '$project' in Docker?"
  run docker update --restart=no "${cids[@]}" >/dev/null
  local running; mapfile -t running < <(docker ps -q --filter "label=com.docker.compose.project=$project")
  ((${#running[@]})) && run docker stop -t "$STOP_TIMEOUT" "${running[@]}" >/dev/null
  ok "stopped"

  # ---------------------------------------------- images
  log "Moving images (the exact versions that ran)"
  local c built
  while IFS= read -r c; do
    in_list "$(jq -r '.Name|ltrimstr("/")' <<<"$c")" "$SKIP_CONTAINERS" && continue
    svc=$(jq -r '.Config.Labels["com.docker.compose.service"] // ""' <<<"$c")
    built=0; jq -e --arg s "$svc" '.services[$s].build' "$dir/compose.json" >/dev/null 2>&1 && built=1
    transfer_image "$c" "$built" || true
  done < <(jq -c '.[]' "$cj")

  # ---------------------------------------------- networks
  log "Creating networks"
  local nets net nj args static sub gw
  mapfile -t nets < <(jq -r --argjson skip "$skip_json" '.[] | select((.Name|ltrimstr("/")) as $n | $skip | index($n) | not) | .NetworkSettings.Networks | keys[]' "$cj" | sort -u | grep -vxE 'bridge|host|none' || true)
  for net in "${nets[@]}"; do
    if user_exec podman network exists "$net" 2>/dev/null; then ok "$net exists"; continue; fi
    nj=$(docker network inspect "$net" 2>/dev/null | jq '.[0]' || echo null)
    [[ "$nj" == "null" ]] && { warn "Docker network $net not found - created without options"; as_user podman network create "$net" >/dev/null; continue; }
    [[ "$(jq -r '.Driver' <<<"$nj")" == "bridge" ]] || { warn "network $net uses driver $(jq -r .Driver <<<"$nj") - skipped"; continue; }
    args=(podman network create)
    [[ "$(jq -r '.Internal' <<<"$nj")" == "true" ]] && args+=(--internal)
    [[ "$(jq -r '.EnableIPv6' <<<"$nj")" == "true" ]] && args+=(--ipv6)
    while IFS= read -r l; do [[ -n "$l" ]] && args+=(--label "$l"); done < <(jq -r '.Labels // {} | to_entries[] | "\(.key)=\(.value)"' <<<"$nj")
    static=$(jq -r --arg n "$net" '[.[].NetworkSettings.Networks[$n].IPAMConfig.IPv4Address? // empty | select(. != "")] | length' "$cj")
    if (( static > 0 )); then
      sub=$(jq -r '.IPAM.Config[0].Subnet // empty' <<<"$nj"); gw=$(jq -r '.IPAM.Config[0].Gateway // empty' <<<"$nj")
      [[ -n "$sub" ]] && args+=(--subnet "$sub"); [[ -n "$gw" ]] && args+=(--gateway "$gw")
      info "$net: containers use fixed IPs - keeping subnet $sub"
      # Docker's bridge still holds that subnet on the host -> remove the Docker network if nothing else uses it
      if [[ -n "$(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' "$net" 2>/dev/null)" ]]; then
        local users; users=$(docker ps --filter "network=$net" --format '{{.Names}}' | paste -sd' ' -)
        if [[ -n "$users" ]]; then warn "$net: still used by running Docker containers ($users) - cannot free subnet $sub yet. Migrate those first, then run with --force."; continue; fi
      fi
      confirm "Remove the Docker network $net to free subnet $sub? (docker compose up recreates it if you roll back)"
      if ((!DRY_RUN)); then
        local x; for x in $(docker network inspect -f '{{range $k,$v := .Containers}}{{$k}} {{end}}' "$net" 2>/dev/null); do docker network disconnect -f "$net" "$x" 2>/dev/null || true; done
        docker network rm "$net" >/dev/null 2>&1 || warn "could not remove Docker network $net"
      fi
    fi
    if as_user "${args[@]}" "$net" >/dev/null; then ok "$net"; else warn "could not create network $net"; fi
  done

  # ---------------------------------------------- volumes
  log "Copying volumes"
  local vols v failed=()
  mapfile -t vols < <(jq -r --argjson skip "$skip_json" '.[] | select((.Name|ltrimstr("/")) as $n | $skip | index($n) | not) | .Mounts[] | select(.Type=="volume") | .Name' "$cj" | sort -u)
  for v in "${vols[@]}"; do
    if [[ -n "$(docker ps -q --filter "volume=$v")" ]]; then warn "volume $v is used by a running Docker container of another project - skipped"; failed+=("$v"); continue; fi
    copy_volume "$v" || failed+=("$v")
  done
  ((${#vols[@]})) || info "no volumes"

  # ---------------------------------------------- bind data
  local binds b
  mapfile -t binds < <(jq -r --arg h "$SRC_ROOT/" '.[].Mounts[] | select(.Type=="bind") | .Source | select(startswith($h))' "$cj" | sort -u)
  if ((${#binds[@]})); then
    log "Copying bind-mounted data again (containers are stopped now)"
    for b in "${binds[@]}"; do
      if ((rerun)) && [[ -e "$(map_path "$b")" ]]; then
        warn "$(map_path "$b") exists - not copied again (it may hold data written under Podman). Delete it by hand to copy it from Docker again."
        continue
      fi
      copy_bind "$b" || true
    done
  fi
  while read -r b; do
    [[ -z "$b" || "$b" == */docker.sock ]] && continue
    user_exec test -r "$b" 2>/dev/null || warn "bind source $b (outside $SRC_ROOT) is not readable for $PODMAN_USER"
  done < <(jq -r --arg h "$SRC_ROOT/" '.[].Mounts[] | select(.Type=="bind") | .Source | select(startswith($h) | not)' "$cj" | sort -u)

  # ---------------------------------------------- compose files
  log "Preparing the compose files in $STACKS"
  prepare_compose "$project" "${mfiles[@]}"
  while IFS= read -r f; do
    [[ -n "$f" ]] && warn "$f still has paths below $SRC_ROOT - Podman would use the Docker originals there. Change them to $STACKS. 'start' refuses until then."
  done < <(env_files_with_src "$mwd")

  if ((${#failed[@]})) && ((!DRY_RUN)); then
    log "Not finished: $project"
    warn "volumes with problems: ${failed[*]} - fix them (see above), then run: $0 migrate $project"
    print_warnings
    exit 1
  fi
  ((DRY_RUN)) || touch "$dir/.migrated"
  log "Done: $project"
  ((DRY_RUN)) && info "(dry-run - nothing was changed)"
  info "Start it:   $0 start $project"
  info "Or by hand: machinectl shell $PODMAN_USER@  then  cd $mwd && podman compose $(for f in "${mfiles[@]}"; do printf -- '-f %s ' "${f#"$mwd"/}"; done)up -d"
  print_warnings
}

# ---------------------------------------------------------------- start
cmd_start() {
  local project=$1
  preflight
  local cj="$STATE/$project/containers.json"
  [[ -f "$cj" ]] || die "Project '$project' was not migrated yet."
  local wd cfgs files f fargs=()
  wd=$(map_path "$(jq -r '[.[].Config.Labels["com.docker.compose.project.working_dir"] // empty] | .[0]' "$cj")")
  cfgs=$(jq -r '[.[].Config.Labels["com.docker.compose.project.config_files"] // empty | split(",")[]] | unique | join(",")' "$cj")
  IFS=',' read -ra files <<<"$cfgs"
  # -p: the Docker project name decides the volume and network names, not a 'name:' in the file
  fargs=(-p "$project")
  for f in "${files[@]}"; do fargs+=(-f "$(map_path "$f")"); done

  # do not start on data from another image version or with paths to the Docker originals
  local blocked=0 name img_c img_r cfg
  if ((!DRY_RUN)); then
    cfg=$(mktemp)
    if user_exec sh -c 'cd "$1" && shift && podman compose "$@" config --format json' _ "$wd" "${fargs[@]}" > "$cfg" 2>/dev/null && jq -e .services "$cfg" >/dev/null 2>&1; then
      while IFS=$'\t' read -r name img_c img_r; do
        [[ -n "$name" ]] && { warn "VERSION DRIFT $name: compose file says '$img_c', the container ran '$img_r'."; blocked=1; }
      done < <(version_drift "$cj" "$cfg")
    else
      warn "could not read the compose configuration as $PODMAN_USER - version drift not checked"
    fi
    rm -f "$cfg"
  fi
  while IFS= read -r f; do
    [[ -n "$f" ]] && { warn "$f still has paths below $SRC_ROOT - change them to $STACKS."; blocked=1; }
  done < <(env_files_with_src "$wd")
  if ((blocked)) && ((!FORCE)); then
    print_warnings
    printf '\e[1;31mNOT STARTED:\e[0m %s - fix the above, then run start again (--force starts anyway).\n' "$project" >&2
    exit 3
  fi

  log "Starting '$project' as $PODMAN_USER"
  as_user sh -c 'cd "$1" && shift && podman compose "$@" up -d && podman compose "$@" ps' _ "$wd" "${fargs[@]}"
}

# ---------------------------------------------------------------- compare
# normalise docker/podman inspect output into comparable lines "name|field|value"
NORM_JQ='
def nimg: sub("^docker\\.io/library/";"") | sub("^docker\\.io/";"") | sub("^localhost/";"")
          | (if test(":[^/]+$") or test("@") then . else . + ":latest" end);
def npath: (if startswith($src + "/") then $dst + .[($src|length):] else . end)
           | sub("^/(var/)?run/docker\\.sock$";"SOCKET") | sub("^/run/user/[0-9]+/podman/podman\\.sock$";"SOCKET");
.[] | (.Name|ltrimstr("/")) as $n |
( "\($n)|image|\(.Config.Image|nimg)",
  "\($n)|user|\(.Config.User // "")",
  "\($n)|privileged|\(.HostConfig.Privileged // false)",
  "\($n)|restart|\((.HostConfig.RestartPolicy.Name // "") | if . == "unless-stopped" then "always" elif . == "" then "no" else . end)",
  ( [.HostConfig.PortBindings // {} | to_entries[] | .key as $k | .value[]? | "\((.HostIp // "") | if . == "0.0.0.0" then "" else . end):\(.HostPort)->\($k)"] | sort[] | "\($n)|port|\(.)" ),
  ( [.Mounts[]? | "\(.Type):\(if .Type == "volume" then .Name else (.Source|npath) end)->\(.Destination)\(if .RW then "" else ":ro" end)"] | sort[] | "\($n)|mount|\(.)" ),
  ( [.NetworkSettings.Networks // {} | keys[]] | sort[] | "\($n)|network|\(.)" ) )'

cmd_compare() {
  preflight
  local projects=("$@") p
  if ((${#projects[@]} == 0)); then mapfile -t projects < <(find "$STATE" -mindepth 2 -maxdepth 2 -name .migrated -printf '%h\n' 2>/dev/null | xargs -rn1 basename | sort); fi
  ((${#projects[@]})) || die "No migrated projects yet."
  local total=0
  for p in "${projects[@]}"; do
    local cj="$STATE/$p/containers.json" names pj
    [[ -f "$cj" ]] || { warn "$p: not migrated"; continue; }
    log "Comparing '$p' (Docker before -> Podman now)"
    mapfile -t names < <(jq -r '.[].Name | ltrimstr("/")' "$cj")
    pj=$(user_exec podman inspect "${names[@]}" 2>/dev/null || echo '[]')
    local missing; missing=$(comm -23 <(printf '%s\n' "${names[@]}" | sort) <(jq -r '.[].Name | ltrimstr("/")' <<<"$pj" | sort))
    [[ -n "$missing" ]] && { warn "$p: not in Podman: $(paste -sd' ' <<<"$missing")"; total=$((total+1)); }
    local d; d=$(diff <(jq -r --arg src "$SRC_ROOT" --arg dst "$STACKS" "$NORM_JQ" "$cj" | sort) \
                      <(jq -r --arg src "$SRC_ROOT" --arg dst "$STACKS" "$NORM_JQ" <<<"$pj" | sort) | grep '^[<>]' || true)
    if [[ -z "$d" ]]; then ok "identical (image, ports, mounts, networks, restart, user)"
    else
      total=$((total+1))
      printf '%s\n' "$d" | sed -e 's/^</    docker:/' -e 's/^>/    podman:/'
    fi
  done
  ((total)) && info "Lines only under 'podman' with networks are often fine: Docker showed only the networks a stopped container still had."
  print_warnings
}

# ---------------------------------------------------------------- finalize
cmd_finalize() {
  preflight
  log "Is everything running under Podman?"
  compgen -G "$STATE/*/containers.json" >/dev/null || die "No migrated projects yet."
  local expected running miss
  expected=$(cat "$STATE"/*/containers.json 2>/dev/null | jq -rs --argjson skip "$( (for x in $SKIP_CONTAINERS; do echo "$x"; done) | jq -R . | jq -s .)" \
    '[.[][] | select(.HostConfig.RestartPolicy.Name != "no" or .State.Running) | .Name | ltrimstr("/") | select(. as $n | $skip | index($n) | not)] | unique[]')
  running=$(user_exec podman ps --format '{{.Names}}' | sort)
  miss=$(comm -23 <(printf '%s\n' "$expected" | sort) <(printf '%s\n' "$running"))
  # containers with restart always/unless-stopped must run - the others may be stopped after a reboot
  local always_names missing_always
  always_names=$(cat "$STATE"/*/containers.json 2>/dev/null | jq -rs '[.[][] | select(.HostConfig.RestartPolicy.Name == "always" or .HostConfig.RestartPolicy.Name == "unless-stopped") | .Name | ltrimstr("/")] | unique[]')
  missing_always=$(comm -12 <(printf '%s\n' "$miss" | sort) <(printf '%s\n' "$always_names" | sort) | sed '/^$/d')
  if [[ -n "$miss" ]]; then warn "not running in Podman: $(paste -sd' ' <<<"$miss")"; else ok "all migrated containers are running"; fi
  if [[ -n "$missing_always" ]] && ((!FORCE)); then
    print_warnings
    die "Not removing Docker: $(paste -sd' ' <<<"$missing_always") should run (restart: always) but do not. Start them (podman compose up -d as $PODMAN_USER) or run finalize --force."
  fi
  local inv nc; inv=$(latest_backup)
  if [[ -n "$inv" ]]; then
    nc=$(jq -r --argjson skip "$( (for x in $SKIP_CONTAINERS; do echo "$x"; done) | jq -R . | jq -s .)" \
      '.[] | select(.Config.Labels["com.docker.compose.project"] == null) | .Name | ltrimstr("/") | select(. as $n | $skip | index($n) | not)' "$inv/containers.json" | paste -sd' ' -)
    [[ -n "$nc" ]] && warn "not migrated (no compose project) - gone with Docker unless you move them by hand: $nc"
  fi
  [[ -n "$(docker ps -q)" ]] && warn "Docker still runs containers: $(docker ps --format '{{.Names}}' | paste -sd' ' -)"

  log "OCI runtime"
  local rtpath owner
  rtpath=$(podman info --format '{{.Host.OCIRuntime.Path}}' 2>/dev/null || true)
  owner=$(command -v dpkg >/dev/null && dpkg -S "$rtpath" 2>/dev/null | cut -d: -f1 || true)
  if [[ "$owner" == containerd.io* || "$owner" == docker* ]] || ! command -v runc >/dev/null; then
    info "Podman uses $rtpath${owner:+ from '$owner'}. Removing Docker would remove it."
    # crun first: it does not conflict with containerd.io. runc from the distribution
    # conflicts with containerd.io - apt would remove Docker right here, so it comes after the purge.
    if command -v apt-get >/dev/null; then run apt-get update -q; run apt-get install -y crun; ok "crun from the distribution installed (runc follows after Docker is removed)"
    else warn "Install crun from your distribution before removing Docker."; fi
  else ok "$rtpath${owner:+ (package $owner)}"; fi

  log "Remove the Docker engine?"
  if ! command -v dpkg >/dev/null; then info "Not a Debian/Ubuntu system - remove the Docker engine with your package manager, keep the docker CLI and compose plugin (podman compose uses them)."; print_warnings; return; fi
  local pk engine=() keep=()
  for pk in $(dpkg -l | awk '/^ii/ {print $2}' | grep -E '^(docker|containerd|moby)' || true); do
    case "$pk" in
      docker-ce-cli|docker-compose-plugin|docker-compose-v2|docker-compose|docker-cli) keep+=("$pk") ;;
      *) engine+=("$pk") ;;
    esac
  done
  ((${#engine[@]})) || { ok "no Docker engine packages installed"; print_warnings; return; }
  info "would remove: ${engine[*]}"
  info "keeps:        ${keep[*]:-(none)}  (podman compose uses the compose plugin)"
  info "/var/lib/docker stays - delete it yourself after a while: rm -rf /var/lib/docker /var/lib/containerd"
  # runc must be installable after the purge - check before anything is removed
  if command -v apt-get >/dev/null; then
    run apt-get update -q || warn "apt-get update failed"
    if ((!DRY_RUN)) && [[ "$(apt-cache policy runc 2>/dev/null | awk '/Candidate:/ {print $2}')" =~ ^(|\(none\))$ ]]; then
      die "The distribution's runc is not available (apt-cache policy runc). Docker is not removed - fix the package sources first."
    fi
  fi
  confirm "Remove the Docker engine now?"
  run systemctl disable --now docker.service docker.socket containerd.service 2>/dev/null || true
  run apt-get purge -y "${engine[@]}"
  ((${#keep[@]})) && run apt-mark manual "${keep[@]}"
  # containers created with runc need a runc again - the distribution's one can be installed now
  run apt-get install -y runc || warn "could not install runc - containers created with runc will not start. Run: apt-get install runc"
  if ((!DRY_RUN)); then
    getent group docker >/dev/null && groupdel docker 2>/dev/null || true
    if user_exec podman compose version >/dev/null 2>&1; then ok "podman compose still works"
    else warn "podman compose has no provider now - install the docker compose plugin or podman-compose."; fi
    [[ -n "$(user_exec podman ps -q)" ]] && ok "containers still running"
  fi
  info "Reboot once and check that everything comes back: podman ps -a (as $PODMAN_USER)"
  print_warnings
}

# ---------------------------------------------------------------- rollback
cmd_rollback() {
  need_root
  local inv; inv=$(latest_backup)
  local target=$1 p names=()
  [[ -n "$inv" ]] || die "No backup found - cannot restore restart policies."
  if [[ "$target" == "--all" ]]; then mapfile -t names < <(jq -r '.[].Name | ltrimstr("/")' "$inv/containers.json")
  else mapfile -t names < <(jq -r --arg p "$target" '.[] | select(.Config.Labels["com.docker.compose.project"] == $p) | .Name | ltrimstr("/")' "$inv/containers.json"); fi
  ((${#names[@]})) || die "Nothing found for '$target'."
  log "Rollback: ${names[*]}"
  confirm "Stop these containers in Podman and start them in Docker again?"
  load_user
  if [[ -n "$USER_UID" ]]; then as_user podman stop --ignore "${names[@]}" >/dev/null 2>&1 || true; fi
  local n pol
  for n in "${names[@]}"; do
    pol=$(awk -v n="$n" '$1==n {print $2}' "$inv/restart-policies.txt")
    run docker update --restart="${pol:-no}" "$n" >/dev/null || true
    if grep -qx "$n" "$inv/running.txt"; then
      run docker start "$n" >/dev/null 2>&1 || warn "$n did not start - a removed network? Run 'docker compose up -d --force-recreate' in its project directory (volumes stay)."
    fi
  done
  ok "done"
  print_warnings
}

# ---------------------------------------------------------------- export-quadlets (experimental)
sd_esc()   { local s=${1//%/%%}; printf '%s' "${s//\$/\$\$}"; }
sd_quote() { local s=$1; s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//%/%%}; s=${s//\$/\$\$}; printf '"%s"' "$s"; }

cmd_export_quadlets() {
  local project=$1
  need_root; load_user
  local dir="$STATE/$project" cfg cj out envout
  cfg="$dir/compose.json"; cj="$dir/containers.json"; out="$dir/quadlets"; envout="$dir/quadlet-env"
  [[ -f "$cfg" && -f "$cj" ]] || die "Run '$0 migrate $project' first."
  rm -rf "$out" "$envout"; install -d -m 700 "$out" "$envout"
  local envdir="$STACKS/.quadlet-env"
  log "Writing Quadlet units for '$project' to $out (experimental)"
  local -A SVC2NAME=() NETS=() VOLS=()
  local svc name sj f img k v t src tgt ro i
  while IFS=$'\t' read -r svc name; do [[ -n "$svc" ]] && SVC2NAME[$svc]=$name; done \
    < <(jq -r '.[] | [(.Config.Labels["com.docker.compose.service"] // ""), (.Name | ltrimstr("/"))] | @tsv' "$cj")
  for svc in $(printf '%s\n' "${!SVC2NAME[@]}" | sort); do
    name=${SVC2NAME[$svc]}
    in_list "$name" "$SKIP_CONTAINERS" && continue
    sj=$(jq -c --arg s "$svc" '.services[$s] // empty' "$cfg"); [[ -z "$sj" ]] && continue
    f="$out/$name.container"
    {
      echo "# generated by docker-to-podman.sh - project '$project', service '$svc'"
      echo "[Unit]"; echo "Description=$project: $svc"
      while read -r k; do
        [[ -n "$k" && -n "${SVC2NAME[$k]:-}" ]] && { echo "Requires=${SVC2NAME[$k]}.service"; echo "After=${SVC2NAME[$k]}.service"; }
      done < <(jq -r '.depends_on // {} | if type=="array" then .[] else keys[] end' <<<"$sj")
      echo; echo "[Container]"
      if jq -e '.build' <<<"$sj" >/dev/null; then img="localhost/$(with_tag "$(jq -r --arg n "$name" '.[] | select((.Name|ltrimstr("/"))==$n) | .Config.Image' "$cj" | sed 's#.*/##')")"
      else img=$(with_tag "$(full_image "$(jq -r '.image' <<<"$sj")")"); fi
      echo "Image=$(sd_esc "$img")"; echo "ContainerName=$name"
      v=$(jq -r '.user // empty' <<<"$sj"); [[ -n "$v" ]] && echo "User=$v"
      local nm; nm=$(jq -r '.network_mode // empty' <<<"$sj")
      if [[ -n "$nm" ]]; then echo "Network=${nm/service:/container:}"
      else
        while IFS=$'\t' read -r k v; do
          [[ -z "$k" ]] && continue; echo "Network=$k.network"; NETS[$k]=1
        done < <(jq -r --arg p "$project" --slurpfile c "$cfg" '.networks // {"default": null} | to_entries[] | [($c[0].networks[.key].name // ($p + "_" + .key)), ""] | @tsv' <<<"$sj")
        echo "PodmanArgs=--network-alias=$svc"
      fi
      while read -r v; do [[ -n "$v" ]] && echo "PublishPort=$v"; done < <(jq -r '.ports // [] | .[] | select(.published != null and .published != "") | "\(if (.host_ip // "") == "" then "" elif (.host_ip | contains(":")) then "[" + .host_ip + "]:" else .host_ip + ":" end)\(.published):\(.target)/\(.protocol // "tcp")"' <<<"$sj")
      while IFS=$'\t' read -r t src tgt ro; do
        [[ -z "$t" ]] && continue; local opt=""; [[ "$ro" == "true" ]] && opt=":ro"
        case "$t" in
          volume) [[ -z "$src" ]] && continue; v=$(jq -r --arg k "$src" --arg p "$project" '.volumes[$k].name // ($p + "_" + $k)' "$cfg"); VOLS[$v]=1; echo "Volume=$v.volume:$(sd_esc "$tgt")$opt" ;;
          bind) if [[ "$src" == */docker.sock ]]; then echo "Volume=%t/podman/podman.sock:$tgt$opt"; else echo "Volume=$(sd_esc "$(map_path "$src")"):$(sd_esc "$tgt")$opt"; fi ;;
          tmpfs) echo "Tmpfs=$tgt" ;;
        esac
      done < <(jq -r '.volumes // [] | .[] | [.type, (.source // ""), .target, ((.read_only // false) | tostring)] | @tsv' <<<"$sj")
      jq -r '.environment // {} | if type=="array" then .[] else (to_entries[] | select(.value != null) | "\(.key)=\(.value)") end' <<<"$sj" > "$envout/$name.env"
      if [[ -s "$envout/$name.env" ]]; then echo "EnvironmentFile=$(sd_esc "$envdir/$name.env")"; else rm -f "$envout/$name.env"; fi
      jq -r '.labels // {} | if type=="array" then .[] else (to_entries[] | "\(.key)=\(.value)") end' <<<"$sj" > "$envout/$name.labels"
      if [[ -s "$envout/$name.labels" ]]; then echo "PodmanArgs=$(sd_quote "--label-file=$envdir/$name.labels")"; else rm -f "$envout/$name.labels"; fi
      while read -r v; do [[ -n "$v" ]] && echo "AddCapability=$v"; done < <(jq -r '.cap_add // [] | .[]' <<<"$sj")
      while read -r v; do [[ -n "$v" ]] && echo "DropCapability=$v"; done < <(jq -r '.cap_drop // [] | .[]' <<<"$sj")
      if jq -e '.command' <<<"$sj" >/dev/null; then
        local line="Exec="
        if jq -e '.command | type=="string"' <<<"$sj" >/dev/null; then line+=$(sd_esc "$(jq -r '.command' <<<"$sj")")
        else local n; n=$(jq '.command | length' <<<"$sj"); for ((i=0; i<n; i++)); do line+="$(sd_quote "$(jq -r --argjson i "$i" '.command[$i]' <<<"$sj")") "; done; fi
        echo "${line% }"
      fi
      echo; echo "[Service]"
      v=$(jq -r '.restart // "no"' <<<"$sj")
      case "$v" in always|unless-stopped) echo "Restart=always" ;; on-failure*) echo "Restart=on-failure" ;; *) echo "Restart=no" ;; esac
      echo "TimeoutStartSec=900"
      [[ "$v" != "no" ]] && { echo; echo "[Install]"; echo "WantedBy=default.target"; }
    } > "$f"
    ok "$name.container"
  done
  for k in "${!NETS[@]}"; do printf '[Network]\nNetworkName=%s\n' "$k" > "$out/$k.network"; done
  for k in "${!VOLS[@]}"; do printf '[Volume]\nVolumeName=%s\n' "$k" > "$out/$k.volume"; done
  info "Covers image, user, networks, ports, volumes, environment, labels, caps, command and restart."
  info "Healthchecks, depends_on conditions and other keys are not converted - review before use."
  info "Install: copy $out/* to $USER_HOME/.config/containers/systemd/ and $envout/* to $envdir/ (chmod 600),"
  info "         stop the compose project, then: systemctl --user daemon-reload && systemctl --user start <name>"
}

# ---------------------------------------------------------------- all
# project_order <containers.json>: compose projects, the ones publishing 80/443 (reverse proxy) first
project_order() {
  jq -r '
    [.[] | select(.Config.Labels["com.docker.compose.project"] != null)]
    | group_by(.Config.Labels["com.docker.compose.project"])[]
    | (if ([.[].HostConfig.PortBindings // {} | to_entries[] | .value[]? | .HostPort] | any(. == "80" or . == "443")) then 0 else 1 end) as $o
    | "\($o)\t\(.[0].Config.Labels["com.docker.compose.project"])"' "$1" | sort -t $'\t' -k1,1n -k2,2 | cut -f2
}
# was_running <containers.json> <project>: did any container of the project run before the backup?
was_running() {
  [[ "$(jq -r --arg p "$2" '[.[] | select(.Config.Labels["com.docker.compose.project"] == $p) | .State.Running] | any' "$1")" == "true" ]]
}

cmd_all() {
  need_root
  local self; self=$(readlink -f "$0")
  local flags=()
  ((DRY_RUN)) && flags+=(--dry-run)
  ((FORCE)) && flags+=(--force)

  if [[ -z "$SRC_ROOT" ]]; then
    ((DRY_RUN)) && die "No config yet. Run '$0 init' first (a dry-run does not write it)."
    if ((ASSUME_YES)); then "$self" init --yes; else "$self" init; fi
    exec "$self" all "${MAIN_ARGS[@]}"
  fi

  cmd_doctor
  ((DOCTOR_MISS)) && die "Prerequisites are missing (see above). Install them, then run '$0 all' again."
  WARNINGS=()

  # inventory from before any change: the backup if there is one, else Docker now
  local inv src; inv=$(latest_backup)
  if [[ -n "$inv" ]]; then src="$inv/containers.json"
  else src=$(mktemp); docker ps -aq | xargs -r docker inspect > "$src"; [[ -s "$src" ]] || echo '[]' > "$src"; fi
  local projects nocompose
  mapfile -t projects < <(project_order "$src")
  ((${#projects[@]})) || die "No Compose projects found."
  nocompose=$(jq -r '.[] | select(.Config.Labels["com.docker.compose.project"] == null) | .Name | ltrimstr("/")' "$src" | paste -sd' ' -)

  log "Migrate everything"
  info "Order (reverse proxy first): ${projects[*]}"
  if [[ -n "$inv" ]]; then info "1. backup: exists ($inv) - used as is"
  else info "1. backup: inventory, stops ALL Docker containers, saves $SRC_ROOT and all volumes"; fi
  info "2. setup, 3. copy $SRC_ROOT -> $STACKS (skipped if projects were migrated before)"
  info "4. migrate every project, start it if it ran under Docker"
  info "5. compare"
  if ((FINALIZE)); then info "6. finalize - removes the Docker engine (asks again unless --yes)"; fi
  if [[ -n "$nocompose" ]]; then warn "not migrated (no compose project): $nocompose"; fi
  confirm "Start?"
  local orig_yes=$ASSUME_YES; ASSUME_YES=1

  local all_warn=()
  if [[ -z "$inv" ]]; then cmd_backup; all_warn+=("${WARNINGS[@]}"); WARNINGS=(); fi
  cmd_setup; all_warn+=("${WARNINGS[@]}"); WARNINGS=()
  load_user
  if [[ -z "$USER_UID" ]]; then
    info "[dry-run] user $PODMAN_USER does not exist yet - copy and migrate can be shown only after 'setup'."
    return 0
  fi
  if compgen -G "$STATE/*/.migrated" >/dev/null || [[ -n "$(ls -A "$STACKS" 2>/dev/null)" ]]; then
    info "$STACKS has content already - copy skipped (it would overwrite files Podman may use)."
  else
    cmd_copy; all_warn+=("${WARNINGS[@]}"); WARNINGS=()
  fi

  # each project in its own process: one failure does not stop the others,
  # and 'set -e' keeps working inside (it would be off in an 'if ( ... )' subshell)
  local p rc done_p=() fail_m=() fail_s=() not_started=() skipped=() held=() start_flags=()
  ((DRY_RUN)) && start_flags+=(--dry-run)
  for p in "${projects[@]}"; do
    if [[ -f "$STATE/$p/.migrated" ]] && ((!FORCE)); then info "$p: migrated before - skipped"; skipped+=("$p"); continue; fi
    if ! "$self" migrate "$p" --yes "${flags[@]}"; then fail_m+=("$p"); continue; fi
    if ! was_running "$src" "$p"; then not_started+=("$p"); continue; fi
    # no --force for start: it would start projects with version drift
    rc=0; "$self" start "$p" "${start_flags[@]}" || rc=$?
    if ((rc == 0)); then done_p+=("$p"); elif ((rc == 3)); then held+=("$p"); else fail_s+=("$p"); fi
  done

  if ((${#done_p[@]})) && ((!DRY_RUN)); then "$self" compare "${done_p[@]}" || true; fi

  log "Summary"
  if ((${#done_p[@]})); then ok "running under Podman: ${done_p[*]}"; fi
  if ((${#not_started[@]})); then info "migrated, not started (were stopped under Docker): ${not_started[*]}"; fi
  if ((${#skipped[@]})); then info "skipped (migrated before, use --force): ${skipped[*]}"; fi
  if ((${#held[@]})); then all_warn+=("not started - version drift or paths to the Docker originals: ${held[*]} - fix the compose file or .env, then: $0 start <project>"); fi
  if ((${#fail_m[@]})); then all_warn+=("migrate failed: ${fail_m[*]} - see the output above, then: $0 migrate <project>"); fi
  if ((${#fail_s[@]})); then all_warn+=("start failed: ${fail_s[*]} - check: podman compose logs (as $PODMAN_USER), or: $0 rollback <project>"); fi
  WARNINGS=("${all_warn[@]}")

  if ((FINALIZE)) && ((!DRY_RUN)); then
    if ((${#fail_m[@]} + ${#fail_s[@]})); then
      warn "finalize skipped - fix the failed projects first, then: $0 finalize"
    else
      print_warnings; WARNINGS=()
      ASSUME_YES=$orig_yes; cmd_finalize; return 0
    fi
  else
    info "Check your services, reboot once, then remove Docker: $0 finalize"
  fi
  print_warnings
}

# ---------------------------------------------------------------- main
usage() { awk 'NR>1 && /^# =+$/ {n++; if (n==2) exit; next} NR>1 {sub(/^# ?/, ""); print}' "$0"; exit 1; }

cmd=${1:-}; shift || true
MAIN_ARGS=("$@")
args=()
for a in "$@"; do
  case "$a" in
    --dry-run) DRY_RUN=1 ;;
    --yes|-y)  ASSUME_YES=1 ;;
    --force)   FORCE=1 ;;
    --finalize) FINALIZE=1 ;;
    --all)     args+=("--all") ;;
    -h|--help) usage ;;
    -*)        die "Unknown option: $a" ;;
    *)         args+=("$a") ;;
  esac
done
load_user

case "$cmd" in
  init)            cmd_init ;;
  doctor)          cmd_doctor ;;
  backup)          cmd_backup ;;
  setup)           cmd_setup ;;
  copy)            cmd_copy ;;
  list)            cmd_list ;;
  orphans)         cmd_orphans ;;
  import-orphans)  cmd_import_orphans ;;
  migrate)         [[ ${#args[@]} -eq 1 ]] || usage; cmd_migrate "${args[0]}" ;;
  start)           [[ ${#args[@]} -eq 1 ]] || usage; cmd_start "${args[0]}" ;;
  compare)         cmd_compare "${args[@]}" ;;
  finalize)        cmd_finalize ;;
  all)             cmd_all ;;
  rollback)        [[ ${#args[@]} -eq 1 ]] || usage; cmd_rollback "${args[0]}" ;;
  export-quadlets) [[ ${#args[@]} -eq 1 ]] || usage; cmd_export_quadlets "${args[0]}" ;;
  *)               usage ;;
esac