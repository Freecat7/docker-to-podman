# docker-to-podman: migrate Docker Compose stacks to rootless Podman

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Bash](https://img.shields.io/badge/bash-script-4EAA25?logo=gnubash&logoColor=white)
![Tested on Ubuntu 24.04 and Debian 13](https://img.shields.io/badge/tested-Ubuntu%2024.04%20%7C%20Debian%2013-informational)
![Podman 4.7+ and 5.x](https://img.shields.io/badge/podman-4.7%2B%20%7C%205.x-892CA0?logo=podman&logoColor=white)

A bash script that moves running **Docker Compose** stacks to **rootless Podman** on a Linux server, one project at a time, without losing data: volumes, bind mounts with their file owners, the exact image versions, networks with fixed IPs, and your compose files. Every step has a dry run, a backup and a way back to Docker.

With Docker, the daemon runs as root. If someone breaks out of a container, they are root on your server. With rootless Podman, every container runs as one unprivileged user. A breakout lands as that user, not as root.

The script does the tedious and error-prone parts for you:

- a full backup before anything changes
- creating the rootless user (subuids, linger, low ports, services)
- copying your stack directory, **keeping the file owners the containers expect**
- moving the **exact image versions** that were running
- recreating networks (with fixed subnets where containers use fixed IPs) and volumes (verified file by file)
- adjusting your compose files (paths, `docker.sock`, restart policies, project name)
- warning about the traps listed below
- comparing Docker and Podman settings afterwards
- a way back for every project

You keep working with your compose files and `podman compose`. Nothing is started unless you ask for it, and Docker data is never deleted.

> **Use at your own risk.** Read this file first, run every step with `--dry-run` first, and keep the backup until everything has run fine for a while. Tested end to end on Ubuntu 24.04 (Podman 4.9, Docker CE 29) and Debian 13 (Podman 5.4, Debian's `docker.io`), see [Testing](#testing).

## Requirements

- Debian or Ubuntu (other distros work, but `finalize` only knows `apt`)
- Docker with the compose plugin, your stacks started with `docker compose`
- Podman **4.7 or newer** (for `podman compose`), plus `netavark`, `aardvark-dns`, `uidmap`, `jq`, `slirp4netns` (Podman 4) or `passt` (Podman 5) for the rootless network, and `nftables` (Podman 5: netavark sets up networks with `nft`)
- Root access
- Free disk space: about twice the size of your Docker volumes (backup + Podman copy)

```bash
apt install podman netavark aardvark-dns passt slirp4netns nftables uidmap dbus-user-session systemd-container jq crun
```

Do **not** install `runc` while Docker is installed: Docker's `containerd.io` package conflicts with it, and apt removes Docker to make room. `finalize` installs `runc` after the Docker engine is gone.

## Quick start

### All in one command

```bash
chmod 700 docker-to-podman.sh
./docker-to-podman.sh all --dry-run      # shows the plan, changes nothing
./docker-to-podman.sh all                # asks once, then runs every step
```

`all` runs `init` if there is no config yet, then `doctor` (stops if something is missing), shows the order of the projects and asks once. Then `backup`, `setup`, `copy`, `migrate` and `start` for every project (the ones publishing port 80/443, usually the reverse proxy, first), `compare`, and a summary.

- Only projects that ran under Docker are started. Stopped projects are migrated and stay stopped.
- A project with version drift or a `.env` path into `SRC_ROOT` is migrated, but not started (see [Version drift](#version-drift)).
- A failure in one project does not stop the others; it is listed in the summary.
- You can run it again: migrated projects are skipped, `copy` never overwrites, the backup is reused, and an interrupted volume copy is copied again.
- `all --finalize` also removes the Docker engine at the end, only if no project failed. Better: run `all`, reboot once, check your services, then run `finalize`.

### Step by step

```bash
chmod 700 docker-to-podman.sh
./docker-to-podman.sh init          # a few questions, writes /etc/docker-to-podman.conf
./docker-to-podman.sh doctor        # checks prerequisites and disk space
./docker-to-podman.sh backup        # inventory + backup, stops all Docker containers
./docker-to-podman.sh setup         # creates the rootless user
./docker-to-podman.sh copy          # copies your stack directory to that user
./docker-to-podman.sh list          # shows your compose projects

# per project, reverse proxy first:
./docker-to-podman.sh migrate <project> --dry-run
./docker-to-podman.sh migrate <project>
./docker-to-podman.sh start <project>

./docker-to-podman.sh compare       # Docker before vs. Podman now
./docker-to-podman.sh finalize      # checks everything, then removes the Docker engine
```

Run everything as root (`sudo -i`). To work as the Podman user, use `machinectl shell <user>@`, **not** `su` or `sudo -u`. Those leave out the systemd user session, and `systemctl --user` and `podman` then fail with "Failed to connect to bus".

## What each step does

| Command | What happens |
| --- | --- |
| `all` | All steps below in order, see [All in one command](#all-in-one-command). `--finalize` adds `finalize` at the end. |
| `init` | Asks for the Podman user name, the directory with your compose files (`SRC_ROOT`), the backup location and containers to leave out. Suggests `SRC_ROOT` from the compose labels. |
| `doctor` | Checks tools, Podman version, DNS plugins and disk space. Warns if Podman's `runc` comes from a Docker package (see [runc](#runc-disappears-with-docker)). |
| `backup` | Saves `docker inspect` of everything, the restart policies and which containers were running. Then stops **all** Docker containers (restart policy set to `no`), and saves `SRC_ROOT` and every Docker volume as tar. |
| `setup` | Creates the user with no password login, a free subuid range, linger, and the sysctl for ports below 1024 if you publish any. Enables `podman-restart` (autostart) and the Podman socket if a container used `docker.sock`. |
| `copy` | Copies `SRC_ROOT` to `~<user>/stacks`, without home-directory clutter like `.ssh` or `.bash_history`. Bind-mounted paths keep exactly the UID/GID the container saw (via `podman unshare`). Compose, `.env` and `.toml` files get `chmod 600`. |
| `migrate <project>` | See below. |
| `start <project>` | Runs `podman compose -p <project> up -d` as the Podman user, with all compose files of the project. Refuses while there is version drift or a `.env` file still points into `SRC_ROOT` (`--force` starts anyway). |
| `compare` | Compares image, ports, mounts, networks, restart policy and user per container, Docker before and Podman now. Expected differences are normalised: paths, socket, `docker.io/library/` and `unless-stopped`. |
| `orphans` / `import-orphans` | Lists or copies volumes no container uses (old projects). |
| `finalize` | Checks all migrated containers run under Podman and stops if one with `restart: always` does not (`--force` goes on anyway), then installs `crun`. Then removes the Docker engine, installs the distribution's `runc` and **keeps** the docker CLI and compose plugin, because `podman compose` uses them. `/var/lib/docker` is left for you to delete later. |
| `rollback <project>` / `rollback --all` | Stops the Podman containers, restores the restart policies and starts the Docker containers that were running. |
| `export-quadlets <project>` | Experimental: writes Quadlet units (systemd) instead of using Compose. |

### What `migrate` does

1. **Checks:** version drift, ports below the allowed minimum, 80/443 (client IP problem), `network_mode: host`, `privileged`, `docker.sock`, a hard-coded `127.0.0.11`.
2. **Stops** the project's Docker containers.
3. **Moves the images.** It takes the image each container actually ran, by ID, not by tag, and loads it into Podman under its full name. Images built from a Dockerfile are moved as `localhost/<name>`.
4. **Creates the networks** with the same labels as in Docker, so Compose accepts them. If a container uses a fixed IP, the subnet is kept, and the Docker network is removed after you confirm, because its bridge still holds the subnet.
5. **Copies the volumes** into Podman, with labels. It fixes the owner of the volume's top directory and compares owner and mode of every file.
6. **Copies the bind-mounted data again**, now that the containers are stopped.
7. **Edits the compose file copies:** paths become `SRC_ROOT` → `~/stacks`, `docker.sock` becomes the Podman socket, `restart: unless-stopped` becomes `always`, and `name: <project>` is added (a different `name:` is changed to the project name Docker used). The originals are saved in the backup directory. `.env` files are **not** rewritten: if one still has a path below `SRC_ROOT`, `migrate` warns and `start` refuses until you change it.

`migrate --dry-run` changes nothing and keeps its working files in a temporary directory. Running `migrate --force` on a project that was migrated before never overwrites Podman volumes or bind data that already exist, because they may hold data written under Podman. Delete them by hand if you really want a fresh copy from Docker. A volume copy that was interrupted (Ctrl+C, crash) is detected and copied again on the next run, as long as no Podman container uses it yet.

## Traps we ran into (and what to do)

### Real client IPs (reverse proxies, CrowdSec, fail2ban, geo blocking)

With Docker, a published port is a kernel NAT rule, and the container sees the visitor's IP. Rootless Podman cannot set firewall rules. On a user-defined network it forwards ports through the user-space proxy `rootlessport`, and the container sees an **internal 10.x address** instead of the visitor's. Access logs, CrowdSec, fail2ban, rate limiting and geo blocking all stop working. Geo blocking with "allow private ranges" lets everyone through.

**Fix: socket activation.** The user's systemd opens ports 80/443 and hands the open sockets to the proxy. There is no proxy process in between, and nothing runs as root. Traefik supports this (entry point name = `FileDescriptorName`). The proxy then runs as a Quadlet unit instead of from Compose. It can stay on the same Podman network as your apps.

`~/.config/systemd/user/proxy-web.socket` (and the same for 443 with `FileDescriptorName=websecure`):

```ini
[Socket]
ListenStream=203.0.113.10:80
FileDescriptorName=web
Service=proxy.service

[Install]
WantedBy=sockets.target
```

`~/.config/containers/systemd/proxy.container`:

```ini
[Unit]
Requires=proxy-web.socket proxy-websecure.socket
After=proxy-web.socket proxy-websecure.socket

[Container]
Image=docker.io/library/traefik:v3.8
ContainerName=traefik
Network=proxy
Volume=traefik_certs:/letsencrypt
Exec=--entrypoints.web.address=:80 --entrypoints.websecure.address=:443 ...

[Service]
Restart=always

[Install]
WantedBy=default.target
```

```bash
systemctl --user daemon-reload
systemctl --user enable --now proxy-web.socket proxy-websecure.socket
systemctl --user start proxy.service
podman exec traefik env | grep LISTEN     # LISTEN_FDS=2, LISTEN_FDNAMES=web:websecure
```

Remove the 80/443 entries from the proxy's compose service and run the compose project without it. Keep the sysctl for low ports, because the user's systemd opens them.

Once real IPs arrive, **allow your server's own IPs** in geo blocking and CrowdSec. Monitoring tools on the same host that call your public domains now show up with the server's public IP. If your provider's IP is geolocated to another country, they get blocked.

### The reverse proxy and `docker.sock`

A proxy that reads container labels needs the API socket. Whoever takes over the proxy can then control all containers of that user and read their data, though they are not root. Options: a filtering socket proxy, or move all routes to the proxy's file configuration and drop the socket altogether. `:ro` on the socket does **not** protect the API.

### runc disappears with Docker

On Debian/Ubuntu, Docker's `containerd.io` package ships `runc`. Podman may be using exactly that one. After `apt purge containerd.io`, every container stays in "Created" after the next reboot. Installing the distribution's `runc` beforehand does not work either: it conflicts with `containerd.io`, and apt removes Docker on the spot.

`finalize` does it in this order: install `crun`, remove the Docker engine, install `runc`. If you remove Docker yourself, keep that order.

### Version drift

Compose files often say an older tag than what ran, because someone updated the container through a UI or an update tool. If `podman compose` then pulls the old tag, a database or app gets **downgraded on data that was already migrated**. `migrate` warns with `VERSION DRIFT`, and `start` (also from `all`) refuses to start the project until the tag in the compose file or `.env` matches what ran.

### `subpath` volume mounts

```yaml
- type: volume
  source: logs
  target: /app/logs/access.log
  volume:
    subpath: access.log
```

Podman before 5.0 ignores `subpath` and mounts the whole volume, so `access.log` becomes a directory. Mount the volume as a directory instead (`logs:/app/logs:ro`), or bind the single file from the volume's path (`~/.local/share/containers/storage/volumes/<name>/_data/<file>`).

### nginx resolver `127.0.0.11`

Docker's embedded DNS is always `127.0.0.11`. Podman's DNS (aardvark-dns) runs on the network gateway, for example `10.89.1.1`. An nginx config with `resolver 127.0.0.11;` times out ("could not be resolved (110: Operation timed out)"). With the official nginx image, use templates and let it read the resolver from `/etc/resolv.conf`:

```nginx
resolver ${NGINX_LOCAL_RESOLVERS} valid=30s ipv6=off;
```

```yaml
environment:
  - NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1
```

This works on Docker and Podman alike.

### Fixed IPs

Services with `ipv4_address` need the same subnet in Podman. Podman refuses a subnet that is still used on the host, and the stopped Docker network's bridge still uses it. `migrate` keeps the subnet and removes the Docker network after asking. On rollback, `docker compose up -d --force-recreate` in the project directory recreates it (older Compose versions do not recreate the containers without `--force-recreate`).

### Restart policies

`podman-restart.service` starts only containers with `restart: always` after a reboot. `migrate` changes `unless-stopped` to `always`. `on-failure` and `no` do not come back after a reboot, the same as before.

### Native modules and old Node images

Rebuilding an image on a new base, for example `node:20` → `node:24`, can fail for packages with native code such as `better-sqlite3` or `sharp` if there is no prebuilt binary. Either update those packages, or add `python3 make g++` to the build stage only.

### All containers share one UID range

Rootless isolates your containers **from the host**, not from each other. Root in every container is the same host user. For separation between containers, look at `userns_mode: "auto"` (needs a larger subuid range) or one Podman user per stack.

## After the migration

| Task | Command (as the Podman user, in the compose file's directory) |
| --- | --- |
| start / apply changes | `podman compose -f stack.yml up -d` |
| stop | `podman compose -f stack.yml stop` |
| remove containers (volumes stay) | `podman compose -f stack.yml down` |
| status | `podman ps -a` |
| logs | `podman logs -f --tail 100 <name>` |
| update images | `podman compose -f stack.yml pull && podman compose -f stack.yml up -d` |
| back up a volume | `podman volume export <volume> -o <volume>.tar` |
| look at file owners in a volume | `podman unshare ls -ln <path>` |

When editing compose files:

- keep the `name:` line at the top, because volume and network names depend on it
- use `restart: always`
- publish ports on `127.0.0.1` unless they must be public
- use `/run/user/<uid>/podman/podman.sock` instead of `/var/run/docker.sock`
- write image names in full, for example `docker.io/library/nginx:1.29`
- set the owner of a new bind directory for a non-root container with `podman unshare chown -R <uid>:<gid> <dir>`

Never run `podman compose down -v`, `podman volume prune` or `podman system prune --volumes` unless you mean it. Never run `sudo podman`, which is a separate rootful Podman without your containers.

## Configuration

`/etc/docker-to-podman.conf` (written by `init`). Every value can also be set as an environment variable:

| Variable | Default | Meaning |
| --- | --- | --- |
| `PODMAN_USER` | `podman` | rootless user |
| `SRC_ROOT` | (asked) | directory with your compose files and bind data, mirrored to `STACKS` |
| `STACKS` | `~<user>/stacks` | target directory |
| `BACKUP_ROOT` | `/root/docker-to-podman` | backups and per-project state |
| `SKIP_CONTAINERS` | empty | container names to leave out |
| `COPY_EXCLUDE` | home clutter | top-level names in `SRC_ROOT` that are not copied |
| `STOP_TIMEOUT` | `120` | seconds Docker gives a container to shut down |

## Limitations

- Only containers started by Docker Compose are migrated. `finalize` warns about the others: they disappear with Docker.
- Anonymous volumes (a `VOLUME` in the image without a name in the compose file, for example Prometheus' `/prometheus`) are copied under their hash, but Podman creates a new empty one at start. `migrate` warns about them: give such volumes a name in the compose file before migrating if their data matters.
- Absolute paths in `.env` and `env_file` files are not rewritten; `migrate` warns and `start` refuses until you change them.
- Only bridge networks; `macvlan`/`ipvlan` and swarm overlay networks are skipped with a warning.
- Compose `secrets`/`configs` backed by files work through the copied files; environment-backed secrets are not handled.
- `export-quadlets` is experimental and does not convert health checks or `depends_on` conditions.
- Real client IPs need the manual socket activation step above.

## Testing

`test/` builds a throwaway server inside a privileged container: systemd as PID 1, Docker and Podman inside (nested containers). It starts seven sample compose projects that cover the traps above (version drift, a moved `:latest`, a built image, a shared proxy network, fixed IPs, an internal network, Postgres with a mode 700 volume, bind mounts with mixed owners, a single file bind, a path with a space, a bind outside `SRC_ROOT`, a UID above 65535, `subpath`, several compose files, a differing `name:`, `on-failure`, `host-gateway`, ports 80/443, Traefik on the Docker socket, `network_mode: host`, `privileged`). Then it runs the migration with `all` and checks the result:

```bash
test/run.sh                                     # Ubuntu 24.04, Docker CE, Podman 4.9 (about 40 minutes)
BASE=debian:trixie DOCKER=distro test/run.sh    # Debian 13, docker.io, Podman 5.4
test/run.sh verify                              # one phase again, with the current script
test/run.sh down                                # remove the test container
```

The full run covers `all --dry-run` (nothing may change), an `all` interrupted with Ctrl+C during a volume copy and run again, `migrate --force` on data written under Podman, `rollback` and `rollback --all`, a reboot before and after `finalize`, and `finalize` itself. Logs of every step: `docker exec d2p-test ls /root/test-logs`.

## Similar projects

| Project | What it does | Difference |
| --- | --- | --- |
| [fly-to-podman](https://github.com/Edu4rdSHL/fly-to-podman) | Moves Docker images, volumes, networks and containers to Podman for the user running it | Recreates single containers, not Compose projects; no backup, rollback, bind-mount owners or compose file changes |
| [podlet](https://github.com/containers/podlet) | Turns compose files and `podman run` commands into Quadlet units | Converts configuration only, moves no data |
| [wetsand24/Docker_to_Podman](https://github.com/wetsand24/Docker_to_Podman) | Commands, compose and Quadlet files from a home-lab migration video, plus a volume copy script | A walkthrough for one home lab, not a general tool |

Use this script if you run several Compose stacks on a server and want to keep using compose files, with the data and file owners exactly as they were, and a way back.

## FAQ

**How do I migrate Docker Compose to Podman?**
Run `./docker-to-podman.sh all --dry-run`, read the plan and the warnings, then `./docker-to-podman.sh all`. Your compose files keep working with `podman compose`.

**Does `podman compose` work with my existing docker-compose.yml?**
Yes. Podman 4.7+ runs the Docker Compose plugin against the rootless Podman socket. The script adjusts paths, the `docker.sock` mount, restart policies and the project name in copies of your files; the originals stay untouched.

**Will my volumes and bind mounts keep their permissions?**
Yes. Files keep the UID/GID the container saw (through `podman unshare`), and every file's owner and mode is compared after the copy.

**Can I go back to Docker?**
Yes, until you run `finalize`: `./docker-to-podman.sh rollback <project>` or `rollback --all`. Docker data is never deleted.

**Why do my containers see 10.x addresses instead of the visitor's IP?**
Rootless Podman forwards ports through a user-space proxy. See [Real client IPs](#real-client-ips-reverse-proxies-crowdsec-fail2ban-geo-blocking) for socket activation.

**Rootless containers fail with "could not find slirp4netns" or "unable to execute nft".**
Install `slirp4netns` (Podman 4) or `nftables` (Podman 5). `doctor` checks for both.

## Contributing

Shell scripts must keep Unix line endings, or bash stops with "syntax error near unexpected token". The repository's `.gitattributes` enforces this:

```
*.sh text eol=lf
```

## License

MIT
