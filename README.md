# Run self-hosted AmneziaVPN without sudo on the host

[English](README.md) | [Русский](README.ru.md)

Repository: [https://github.com/AleksandrVin/Amnezia_DID](https://github.com/AleksandrVin/Amnezia_DID)

These days it is hard to get by without a VPN. Many of us already have a VPS, a VDS, or a home or work server. There is probably already something important or sensitive running on it, and of course you still wanted a VPN server on the same machine.
There is a catch: you either set it up by hand and then copy keys around, send them to users, and so on, or you use a ready-made installer with a GUI. There are quite a few of those, and one that actually works is AmneziaVPN.

Another catch: AmneziaVPN wants passwordless sudo on your server. That means the program can do anything and reach any data, not to mention that it can break services that are already running.

I have hit this more than once, and friends kept asking for another way. One evening, talking to an LLM, I landed on the idea of giving the installer a container that itself runs inside another container on the VPS. Then it is happy, because inside it has administrator rights, but it does not get at the rest of the services on the VPS.

Below I go through a simple Dockerfile and a script that start AmneziaVPN in that container. You can clone the repo and bring the system up in a few minutes. Then you point the AmneziaVPN desktop app at that container, and it deploys the rest itself.

After that you can share access with friends and colleagues and use your own VPN server. Let's start.

## How it is put together

On your VPS, Docker starts one more small server. Inside it is ordinary Ubuntu: systemd, SSH, its own Docker, and user `amnezia` with passwordless sudo. To the desktop app this looks like a normal VPS. It SSHes in, installs what it wants, and starts protocol containers. All of that happens inside the sandbox, not on the host. It simply does not see your sites and services outside.

The picture:

![Host OS, amnezia-sandbox, and protocol containers inside](screenshots/diagram.png)

One important point: we do not mount the host Docker socket. If you give the container `/var/run/docker.sock`, it will start containers on the host, next to your real software, and the whole idea is gone. We need a second Docker inside the first, with its own `/var/lib/docker`.

This is still not a virtual machine. The container starts with `--privileged`, otherwise inner Docker and the VPN network device will not come up. The kernel is shared with the host. The installer does not get sudo on the VPS itself and does not touch host iptables. If you need a harder wall, take a separate server.

How Amnezia installs the server is in [How Amnezia works](https://docs.amnezia.org/documentation/how-amnezia-works/). The script [`install_docker.sh`](https://github.com/amnezia-vpn/amnezia-client/blob/dev/client/server_scripts/install_docker.sh) calls `sudo -n`; without that, setup just stops.

## Run it

You need Linux with Docker and the right to start privileged containers. Then three commands:

```bash
git clone https://github.com/AleksandrVin/Amnezia_DID.git
cd Amnezia_DID
bash deploy_amnezia_sandbox.sh
```

The script builds the image from the Dockerfile, starts `amnezia-sandbox`, waits until systemd, Docker and SSH are up inside, installs the key for user `amnezia`, and checks login to `127.0.0.1:2222`. If something did not come up in time, run it again; it is meant for that. It recreates the old container but keeps the key in `keys/` and the volume `amnezia_docker_data`, so you do not pull images again and do not change the key in the app. The first image build takes longer; later runs come from cache.

Rebuild the image from scratch if something went sideways:

```bash
FORCE_REBUILD=1 bash deploy_amnezia_sandbox.sh
```

Wipe inner Amnezia images as well:

```bash
docker rm -f amnezia-sandbox
docker volume rm amnezia_docker_data
bash deploy_amnezia_sandbox.sh
```

## Connect the desktop app

Open AmneziaVPN and add your own server over SSH. Not `root`, and not port 22 on the host, but what the script printed:

- public IP of your VPS, port `2222`
- user `amnezia`
- the full key, including BEGIN/END: `cat keys/amnezia_key`

![Amnezia server setup](screenshots/create_server.png)

In the protocol wizard use the same ports that are published outside. Otherwise the app starts a service on a port you cannot reach from the internet, and it looks like nothing works.

| Outside | Inside | Typical |
| --- | --- | --- |
| 2222/tcp | 22 | SSH from the app |
| 51820/udp | 51820 | AmneziaWG / WireGuard |
| 8443/tcp and udp | 8443 | OpenVPN, Cloak, Shadowsocks, XRay |
| 443/tcp | 443 | XRay Reality |

If port 443 on the host is already taken by sites, start it like this:

```bash
HTTPS_PORT=0 bash deploy_amnezia_sandbox.sh
```

Need another protocol port, publish it yourself: `EXTRA_PUBLISH="-p 8444:8444/tcp"`. You can also set `SSH_PORT`, `WG_PORT`, `SERVICE_PORT`. To keep the sandbox from eating CPU and memory on the same VPS:

```bash
MEMORY=1g CPUS=2 bash deploy_amnezia_sandbox.sh
```

Check that the host still has one container, and the protocols live inside it:

```bash
docker ps
docker exec amnezia-sandbox docker ps
```

## What I hit along the way

While putting this together I hit a few fairly stupid errors. They are already in the Dockerfile and the script, but if something falls over later, it is easier to know where to look.

The first one looked like `kex_exchange_identification: Connection reset by peer`. OpenSSH often skips sshd host keys when the image is built noninteractively, and the connection drops at once. The image runs `ssh-keygen -A` at build time.

The second: `mount source: "overlay" ... err: invalid argument`. Docker inside Docker tries overlay on overlay, some VPS kernels refuse that, the protocol image fails to build, and the app says the container never started. Inner Docker uses the vfs driver: layers are copied in full, which is slower and uses more disk, but Amnezia's small images can live with it. In newer Docker Engine, overlay tends to come back through the containerd snapshotter, so the image turns that off on purpose. If you want the background on vfs, see the [Docker docs](https://docs.docker.com/engine/storage/drivers/vfs-driver/).

The third error in the app itself is 202, `ServerContainerMissingError`. The client simply did not see that the protocol container had started. I got that from DNS inside, from a missing `apparmor_parser` (their script checks AppArmor in the kernel), and from the same overlay build. The image installs apparmor and pins DNS to 1.1.1.1 and 8.8.8.8.

systemd inside the container is a separate story. It needs `/run` and `/tmp` in memory and a usable cgroup tree, otherwise it never becomes PID 1 and SSH with Docker never start. That is why we run with `--privileged`, `--cgroupns=host`, and `/sys/fs/cgroup` mounted in. There is also a trap in popular "systemd in Docker" snippets: they wipe service autostart so udev does not hang, and if you enable ssh and docker first, then wipe, you disable exactly those two. The Dockerfile wipes first, then enables.

The `keys/` directory appears on the first run and is not tracked by git. Do not commit the key there.

## Disclaimer

This is not an advertisement for VPN, AmneziaVPN, or any other product. I am not asking anyone to install anything or to bypass anything. The text is from a personal setup: the server was already busy, I wanted my own VPN, I did not want to give the installer sudo on the whole host. If you do not need that, you do not have to run anything. Follow the laws of the country you are in.

## Links

- [How Amnezia works](https://docs.amnezia.org/documentation/how-amnezia-works/)
- [amnezia-client](https://github.com/amnezia-vpn/amnezia-client), [`install_docker.sh`](https://github.com/amnezia-vpn/amnezia-client/blob/dev/client/server_scripts/install_docker.sh)
- [Docker-in-Docker](https://hub.docker.com/_/docker), [storage drivers](https://docs.docker.com/engine/storage/drivers/select-storage-driver/)
- Jérôme Petazzoni, [Using Docker-in-Docker for your CI or testing environment? Think twice](https://jpetazzo.github.io/2015/09/03/do-not-use-docker-in-docker-for-ci/)
