# Amnezia в Docker-in-Docker

[English](README.md) | [Русский](README.ru.md)

Репозиторий: [https://github.com/AleksandrVin/Amnezia_DID](https://github.com/AleksandrVin/Amnezia_DID)

У меня VPS, на котором уже крутится своё: сайты, контейнеры, вещи которые жалко отдать чужому установщику. Amnezia с десктопа ставит VPN-сервер так: вы вводите адрес, логин и ключ, приложение заходит по SSH и дальше само ставит Docker, правит сеть и поднимает отдельный контейнер на каждый протокол. Для этого ей нужен sudo без пароля. Скрипт [`install_docker.sh`](https://github.com/amnezia-vpn/amnezia-client/blob/dev/client/server_scripts/install_docker.sh) вызывает `sudo -n`; если права нет, установка останавливается. Другого официального пути из приложения нет. Это описано у них в [How Amnezia works](https://docs.amnezia.org/documentation/how-amnezia-works/).

Я не утверждаю, что Amnezia что-то сломает или сделает со зла. Просто схема, где программа на ноутбуке получает полный sudo на рабочую машину, кажется мне небезопасной. Даже если авторы честные.

Идея такая: для приложения сервером становится не хост, а отдельный контейнер, внутри которого обычный Ubuntu. Там есть systemd, SSH, свой Docker и пользователь `amnezia` с правом sudo. Amnezia видит самый обычный VPS. На хосте в `docker ps` по-прежнему один контейнер, а контейнеры протоколов живут уже во внутреннем демоне.

```
Хост (то, что у вас уже работает)
  └── amnezia-sandbox     privileged, SSH снаружи на 2222
        ├── systemd, sshd, пользователь amnezia
        ├── свой dockerd
        └── amnezia-awg, amnezia-xray, ... уже здесь
```

Сокет хостового Docker специально не монтируется. Если отдать `/var/run/docker.sock`, новые контейнеры появятся рядом с вашими, и изоляции от установщика не будет. Для CI так часто и делают; Жером Петаццони как раз писал, что для сборки сокет обычно лучше, чем Docker внутри Docker ([статья](https://jpetazzo.github.io/2015/09/03/do-not-use-docker-in-docker-for-ci/)). Здесь нужен обратный вариант: второй демон и свой `/var/lib/docker`.

Это не виртуальная машина. Контейнер стартует с `--privileged`, иначе внутри не поднять `dockerd` и TUN. Ядро общее с хостом. На практике Amnezia не получает sudo хоста, не ходит в хостовый Docker и не пишет iptables на сам VPS. Нужна изоляция сильнее, берите отдельный сервер.

## Запуск

Linux, Docker, право запускать privileged-контейнеры. Пользователь в группе `docker` или sudo.

```bash
git clone https://github.com/AleksandrVin/Amnezia_DID.git
cd Amnezia_DID
bash deploy_amnezia_sandbox.sh
```

Скрипт можно гонять повторно, пока всё не поднимется. Он пересоздаёт контейнер `amnezia-sandbox`, но оставляет ключ в `keys/` и volume `amnezia_docker_data`, чтобы не качать внутренние образы заново и не менять ключ в приложении. Сборка образа идёт из `Dockerfile` в этом репозитории, повторные запуски почти целиком из кэша. После старта скрипт ждёт systemd, внутренний `docker info` и sshd, кладёт ключ пользователю `amnezia` и сам проверяет вход на `127.0.0.1:2222`.

Если ожидание оборвалось, запускаете ту же команду ещё раз. Собрать образ с нуля: `FORCE_REBUILD=1 bash deploy_amnezia_sandbox.sh`. Стереть ещё и внутренние образы:

```bash
docker rm -f amnezia-sandbox
docker volume rm amnezia_docker_data
bash deploy_amnezia_sandbox.sh
```

## Приложение

Self-hosted сервер по SSH. Не `root` и не порт 22 хоста.

- публичный IP VPS, порт `2222`
- пользователь `amnezia`
- ключ целиком, с BEGIN/END: `cat keys/amnezia_key`

![Настройка сервера в Amnezia](screenshots/create_server.png)

Дальше в мастере протоколов указываете те же порты, которые проброшены наружу. Иначе клиент поднимет сервис на порту, до которого с интернета не достучаться.

| Снаружи | Внутри | Обычно |
| --- | --- | --- |
| 2222/tcp | 22 | SSH из приложения |
| 51820/udp | 51820 | AmneziaWG / WireGuard |
| 8443/tcp и udp | 8443 | OpenVPN, Cloak, Shadowsocks, XRay |
| 443/tcp | 443 | XRay Reality |

Если 443 на хосте уже занят сайтами:

```bash
HTTPS_PORT=0 bash deploy_amnezia_sandbox.sh
```

Другой порт протокола пробрасываете сами: `EXTRA_PUBLISH="-p 8444:8444/tcp"`. Ещё есть `SSH_PORT`, `WG_PORT`, `SERVICE_PORT`. Чтобы песочница не отъедала CPU и память у остального на том же VPS:

```bash
MEMORY=1g CPUS=2 bash deploy_amnezia_sandbox.sh
```

Проверка, что на хосте один контейнер, а протоколы внутри:

```bash
docker ps
docker exec amnezia-sandbox docker ps
```

## Что уже поймано в образе

Сообщения sshd, Docker и приложения часто не совпадают с причиной. Ниже то, на чём я споткнулся, и что уже заложено в Dockerfile и скрипт.

`kex_exchange_identification: Connection reset by peer`. OpenSSH при неинтерактивной сборке образа часто не создаёт ключи самого sshd, и демон рвёт рукопожатие. В образе на сборке вызывается `ssh-keygen -A`.

`mount source: "overlay" ... err: invalid argument`. Docker внутри Docker пытается наложить overlay на overlay, часть ядер VPS это запрещает, сборка образа протокола падает. Внутреннему демону задан драйвер vfs: слои копируются целиком, это медленнее и жрёт диск, но на небольших Alpine-образах Amnezia с этим можно жить. Docker Engine 29 для новых установок включает containerd snapshotter и возвращает overlay даже при `storage-driver: vfs`, поэтому в образе snapshotter выключен явно. Подробнее про vfs: [документация Docker](https://docs.docker.com/engine/storage/drivers/vfs-driver/).

Ошибка 202, `ServerContainerMissingError`. Приложение не увидело контейнер протокола. У меня так было из-за DNS внутри nested Docker, из-за отсутствия `apparmor_parser` (их скрипт смотрит модуль AppArmor в ядре) и из-за той же сборки на overlay. В образе стоят apparmor, DNS прибит на 1.1.1.1 и 8.8.8.8.

systemd внутри контейнера не поднимается без tmpfs на `/run` и `/tmp` и без нормальных cgroup. Поэтому запуск с `--privileged`, `--cgroupns=host` и writable `/sys/fs/cgroup`. Популярные сниппеты «systemd в Docker» вычищают `*.wants/*`, чтобы не завис udev; если сначала сделать `systemctl enable ssh docker`, зачистка сносит как раз их. В Dockerfile сначала зачистка, потом enable.

`keys/` появляется при первом запуске и в git не попадает.

## Дисклеймер

Это не реклама VPN, Amnezia и любых других продуктов. Я никого не призываю что-то ставить или что-либо обходить. Текст из личного интереса: VPS уже был занят, свой VPN на нём хотелось, root хоста установщику отдавать не хотелось. Не нужно, не запускайте. Законы страны, в которой находитесь, соблюдаете сами.

Я не утверждаю, что Amnezia портит сервер, ворует данные или действует злонамеренно. Речь только о том, что «десктоп получает sudo на рабочий VPS» кажется мне небезопасным, даже когда авторы программы честные.

## Ссылки

- [How Amnezia works](https://docs.amnezia.org/documentation/how-amnezia-works/)
- [amnezia-client](https://github.com/amnezia-vpn/amnezia-client), [`install_docker.sh`](https://github.com/amnezia-vpn/amnezia-client/blob/dev/client/server_scripts/install_docker.sh)
- [Docker-in-Docker](https://hub.docker.com/_/docker), [выбор storage driver](https://docs.docker.com/engine/storage/drivers/select-storage-driver/)
- Jérôme Petazzoni, [Using Docker-in-Docker for your CI or testing environment? Think twice](https://jpetazzo.github.io/2015/09/03/do-not-use-docker-in-docker-for-ci/)
