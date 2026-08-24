FROM ubuntu:24.04

ENV container=docker
ENV DEBIAN_FRONTEND=noninteractive
ENV LANG=C.UTF-8
ENV LC_ALL=C.UTF-8

# systemd, SSH, sudo, TUN/iptables helpers, AppArmor (Amnezia's installer checks for it)
RUN apt-get update \
    && apt-get install -y \
        systemd \
        systemd-sysv \
        dbus \
        openssh-server \
        sudo \
        curl \
        ca-certificates \
        iptables \
        iproute2 \
        kmod \
        apparmor \
        apparmor-utils \
    && rm -rf /var/lib/apt/lists/*

# Docker Engine inside the sandbox. Amnezia talks to this daemon, not the host's.
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
    && chmod a+r /etc/apt/keyrings/docker.asc \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" \
        > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -y docker-ce docker-ce-cli containerd.io \
    && rm -rf /var/lib/apt/lists/*

# vfs avoids nested overlayfs ("invalid argument" on docker build).
# Docker Engine 29+ defaults to the containerd snapshotter, which would bring overlay back.
# Public DNS so inner pulls/builds do not inherit a broken host resolver.
RUN mkdir -p /etc/docker \
    && printf '%s\n' \
        '{' \
        '  "storage-driver": "vfs",' \
        '  "features": { "containerd-snapshotter": false },' \
        '  "dns": ["1.1.1.1", "8.8.8.8"]' \
        '}' \
        > /etc/docker/daemon.json

# Amnezia's installer runs `sudo -n`. There is no supported install path without sudo.
RUN useradd -m -s /bin/bash amnezia \
    && usermod -aG sudo,docker amnezia \
    && echo 'amnezia ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/amnezia \
    && chmod 440 /etc/sudoers.d/amnezia

# openssh-server in a noninteractive image does not always generate host keys.
# Missing host keys make sshd drop the handshake: kex_exchange_identification.
RUN ssh-keygen -A \
    && mkdir -p /run/sshd \
    && printf '%s\n' \
        'PasswordAuthentication no' \
        'PermitRootLogin no' \
        'PubkeyAuthentication yes' \
        > /etc/ssh/sshd_config.d/amnezia.conf

# Drop units that hang under Docker. Keep tmpfiles-setup so /run is populated.
# Enable ssh/docker AFTER the wipe, or the enablement symlinks get deleted.
RUN rm -f /lib/systemd/system/multi-user.target.wants/* \
          /etc/systemd/system/*.wants/* \
          /lib/systemd/system/local-fs.target.wants/* \
          /lib/systemd/system/sockets.target.wants/*udev* \
          /lib/systemd/system/sockets.target.wants/*initctl* \
          /lib/systemd/system/systemd-update-utmp* \
    && systemctl enable docker.service containerd.service ssh.service

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
