# Amnezia in Docker-in-Docker

[English](README.md) | [Русский](README.ru.md)

Repository: [https://github.com/AleksandrVin/Amnezia_DID](https://github.com/AleksandrVin/Amnezia_DID)

I have a VPS that already runs my own stuff: sites, containers, things I do not want to hand to someone else's installer. Amnezia from the desktop sets up a VPN server like this: you type address, login and key, the app SSHes in and then installs Docker, changes networking and starts a separate container per protocol. It needs passwordless sudo for that. [`install_docker.sh`](https://github.com/amnezia-vpn/amnezia-client/blob/dev/client/server_scripts/install_docker.sh) calls `sudo -n`; if that right is missing, setup stops. There is no official path from the app without root on the other side. They describe it in [How Amnezia works](https://docs.amnezia.org/documentation/how-amnezia-works/).

I am not saying Amnezia will break anything or do harm on purpose. I just dislike the scheme where a program on a laptop gets full sudo on a working machine. Even if the authors are honest.

The idea is to make the "server" a container, not the host. Inside it there is a normal Ubuntu: systemd, SSH, its own Docker, user `amnezia` with sudo. Amnezia sees an ordinary VPS. On the host, `docker ps` still shows one container, and the protocol containers live in the inner daemon.

```
Host (whatever you already run)
  └── amnezia-sandbox     privileged, SSH on 2222 from outside
        ├── systemd, sshd, user amnezia
        ├── its own dockerd
        └── amnezia-awg, amnezia-xray, ... live here
```

The host Docker socket is not mounted. If you give the container `/var/run/docker.sock`, new containers appear next to yours, and there is no isolation from the installer. That is the usual CI trick; Jérôme Petazzoni wrote that for builds the socket is often better than Docker-in-Docker ([article](https://jpetazzo.github.io/2015/09/03/do-not-use-docker-in-docker-for-ci/)). Here we need the opposite: a second daemon and its own `/var/lib/docker`.

This is not a virtual machine. The container starts `--privileged`, otherwise inner `dockerd` and TUN do not work. The kernel is still the host kernel. In practice Amnezia does not get host sudo, does not talk to host Docker, and does not write iptables on the VPS itself. Need a stronger wall, take another server.

## Run it

Linux, Docker, right to start privileged containers. User in the `docker` group, or sudo.

```bash
git clone https://github.com/AleksandrVin/Amnezia_DID.git
cd Amnezia_DID
bash deploy_amnezia_sandbox.sh
```

You can run the script again until it comes up. It recreates `amnezia-sandbox` but keeps the key in `keys/` and the volume `amnezia_docker_data`, so inner images are not pulled again and you do not change the key in the app. The image is built from the `Dockerfile` in this repo; later runs are mostly cache. After start it waits for systemd, inner `docker info` and sshd, installs the key for user `amnezia`, and checks login to `127.0.0.1:2222`.

If the wait times out, run the same command again. Rebuild from scratch: `FORCE_REBUILD=1 bash deploy_amnezia_sandbox.sh`. Wipe inner images too:

```bash
docker rm -f amnezia-sandbox
docker volume rm amnezia_docker_data
bash deploy_amnezia_sandbox.sh
```

## Desktop app

Self-hosted server over SSH. Not `root`, not host port 22.

- public IP of the VPS, port `2222`
- user `amnezia`
- full key, with BEGIN/END: `cat keys/amnezia_key`

![Amnezia server setup](screenshots/create_server.png)

In the protocol wizard use the same ports that are published outside. Otherwise the client starts a service on a port that is not reachable from the internet.

| Outside | Inside | Typical |
| --- | --- | --- |
| 2222/tcp | 22 | SSH from the app |
| 51820/udp | 51820 | AmneziaWG / WireGuard |
| 8443/tcp and udp | 8443 | OpenVPN, Cloak, Shadowsocks, XRay |
| 443/tcp | 443 | XRay Reality |

If the host already uses 443 for sites:

```bash
HTTPS_PORT=0 bash deploy_amnezia_sandbox.sh
```

Publish another protocol port yourself: `EXTRA_PUBLISH="-p 8444:8444/tcp"`. Also `SSH_PORT`, `WG_PORT`, `SERVICE_PORT`. To keep the sandbox from eating CPU and RAM on the same VPS:

```bash
MEMORY=1g CPUS=2 bash deploy_amnezia_sandbox.sh
```

Check that the host still has one container, and protocols live inside it:

```bash
docker ps
docker exec amnezia-sandbox docker ps
```

## What the image already accounts for

Messages from sshd, Docker and the app often do not match the cause. These are the ones I hit, and they are already in the Dockerfile and the script.

`kex_exchange_identification: Connection reset by peer`. OpenSSH in a noninteractive image build often skips sshd host keys, and the daemon drops the handshake. The image runs `ssh-keygen -A` at build time.

`mount source: "overlay" ... err: invalid argument`. Docker inside Docker tries overlay on overlay, some VPS kernels refuse it, the protocol image fails to build. Inner daemon uses vfs: layers are copied in full, slower and heavier on disk, fine for Amnezia's small Alpine images. Docker Engine 29 turns the containerd snapshotter on for fresh installs and brings overlay back even with `storage-driver: vfs`, so the image turns that feature off. More on vfs: [Docker docs](https://docs.docker.com/engine/storage/drivers/vfs-driver/).

Error 202, `ServerContainerMissingError`. The app did not see the protocol container. I got that from DNS inside nested Docker, from a missing `apparmor_parser` (their script checks the AppArmor kernel module), and from the same overlay build. The image installs apparmor and pins DNS to 1.1.1.1 and 8.8.8.8.

systemd inside the container does not come up without tmpfs on `/run` and `/tmp` and a usable cgroup tree. Hence `--privileged`, `--cgroupns=host`, writable `/sys/fs/cgroup`. Popular "systemd in Docker" snippets wipe `*.wants/*` so udev does not hang; if you `systemctl enable ssh docker` first, the wipe removes exactly those. The Dockerfile wipes first, then enables.

`keys/` is created on first run and is gitignored.

## Disclaimer

This is not an ad for VPN, Amnezia, or anything else. I am not asking anyone to install or bypass anything. The text comes from a personal setup: the VPS was already busy, I wanted my own VPN on it, I did not want to give host root to the installer. If you do not need that, do not run it. Follow the laws of the country you are in.

I am not claiming Amnezia breaks servers, steals data, or acts in bad faith. The only point is that "the desktop app gets sudo on a working VPS" feels unsafe to me, even when the authors are honest.

## Links

- [How Amnezia works](https://docs.amnezia.org/documentation/how-amnezia-works/)
- [amnezia-client](https://github.com/amnezia-vpn/amnezia-client), [`install_docker.sh`](https://github.com/amnezia-vpn/amnezia-client/blob/dev/client/server_scripts/install_docker.sh)
- [Docker-in-Docker](https://hub.docker.com/_/docker), [storage drivers](https://docs.docker.com/engine/storage/drivers/select-storage-driver/)
- Jérôme Petazzoni, [Using Docker-in-Docker for your CI or testing environment? Think twice](https://jpetazzo.github.io/2015/09/03/do-not-use-docker-in-docker-for-ci/)
