# Test host for docker-to-podman.sh: systemd as PID 1, Docker and Podman.
#   DOCKER=ce      Docker CE from download.docker.com (runc comes from containerd.io)
#   DOCKER=distro  docker.io + docker-compose(-v2) from the distribution
ARG BASE=ubuntu:24.04
FROM ${BASE}
ARG DOCKER=ce

ENV DEBIAN_FRONTEND=noninteractive container=docker

RUN apt-get update && apt-get install -y --no-install-recommends \
      systemd systemd-sysv dbus dbus-user-session systemd-container \
      ca-certificates curl gnupg iproute2 iptables procps less vim-tiny \
      podman netavark aardvark-dns passt slirp4netns nftables uidmap jq crun fuse-overlayfs \
 && . /etc/os-release \
 && if [ "$DOCKER" = ce ]; then \
      install -m 0755 -d /etc/apt/keyrings \
   && curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc \
   && echo "deb [signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
        > /etc/apt/sources.list.d/docker.list \
   && apt-get update && apt-get install -y --no-install-recommends \
        docker-ce docker-ce-cli containerd.io docker-compose-plugin; \
    else \
      apt-get install -y --no-install-recommends docker.io \
   && (apt-get install -y --no-install-recommends docker-cli || true) \
   && (apt-get install -y --no-install-recommends docker-compose-v2 \
       || apt-get install -y --no-install-recommends docker-compose); \
    fi \
 && apt-get clean && rm -rf /var/lib/apt/lists/*

# systemd in a container: no getty, no units that need real hardware
RUN systemctl mask getty.target systemd-firstboot.service systemd-udevd.service \
      systemd-udev-trigger.service systemd-modules-load.service \
      sys-kernel-config.mount sys-kernel-debug.mount sys-kernel-tracing.mount \
 && systemctl enable docker.service

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
