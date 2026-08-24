#!/usr/bin/env bash
# Build and start the Amnezia Docker-in-Docker sandbox.
# Safe to re-run. The container is recreated; the SSH key and inner Docker
# volume are kept, so Amnezia protocol images survive a retry.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CONTAINER_NAME="${CONTAINER_NAME:-amnezia-sandbox}"
IMAGE_NAME="${IMAGE_NAME:-amnezia-sandbox-node:latest}"
SANDBOX_USER="${SANDBOX_USER:-amnezia}"
VOLUME_NAME="${VOLUME_NAME:-amnezia_docker_data}"
KEY_DIR="${KEY_DIR:-${SCRIPT_DIR}/keys}"
KEY_PATH="${KEY_PATH:-${KEY_DIR}/amnezia_key}"

SSH_PORT="${SSH_PORT:-2222}"
WG_PORT="${WG_PORT:-51820}"
SERVICE_PORT="${SERVICE_PORT:-8443}"
# Set HTTPS_PORT=0 if the host already binds 443 (nginx, Caddy, ...).
HTTPS_PORT="${HTTPS_PORT:-443}"

# Optional limits, e.g. MEMORY=1g CPUS=2
MEMORY="${MEMORY:-}"
CPUS="${CPUS:-}"

# Extra `docker run` publish flags, e.g. EXTRA_PUBLISH="-p 40000:40000/udp"
EXTRA_PUBLISH="${EXTRA_PUBLISH:-}"

WAIT_ATTEMPTS="${WAIT_ATTEMPTS:-45}"
WAIT_SLEEP="${WAIT_SLEEP:-2}"

log() { printf '%s\n' "$*"; }
die() { printf '%s\n' "$*" >&2; exit 1; }

on_err() {
    local ec=$?
    printf '\nDeploy failed (exit %s). Last sandbox logs:\n' "${ec}" >&2
    "${DOCKER[@]}" logs --tail 80 "${CONTAINER_NAME}" >&2 2>/dev/null || true
    exit "${ec}"
}

wait_until() {
    local desc="$1"
    shift
    local i=1
    while (( i <= WAIT_ATTEMPTS )); do
        if "$@" >/dev/null 2>&1; then
            log "  ${desc}: ok"
            return 0
        fi
        sleep "${WAIT_SLEEP}"
        i=$((i + 1))
    done
    log "  ${desc}: timed out after $((WAIT_ATTEMPTS * WAIT_SLEEP))s" >&2
    "${DOCKER[@]}" logs --tail 80 "${CONTAINER_NAME}" >&2 2>/dev/null || true
    exit 1
}

container_is_running() {
    local state
    state="$("${DOCKER[@]}" inspect -f '{{.State.Running}}' "${CONTAINER_NAME}" 2>/dev/null || echo false)"
    [[ "${state}" == "true" ]]
}

detect_docker() {
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        DOCKER=(docker)
        return
    fi
    if command -v docker >/dev/null 2>&1 && sudo -n docker info >/dev/null 2>&1; then
        DOCKER=(sudo docker)
        return
    fi
    die "Cannot talk to Docker. Install Docker Engine, then either add your user to the docker group or run this script with sudo."
}

public_ip() {
    curl -4 -fsS --max-time 3 https://ifconfig.me/ip 2>/dev/null \
        || curl -4 -fsS --max-time 3 https://api.ipify.org 2>/dev/null \
        || true
}

# --- start ---

[[ -f "${SCRIPT_DIR}/Dockerfile" ]] || die "Dockerfile not found next to this script (${SCRIPT_DIR})"
command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen is required on the host (openssh-client)"
command -v ssh >/dev/null 2>&1 || die "ssh is required on the host (openssh-client)"

detect_docker
trap on_err ERR

log "=== [1/6] Removing previous sandbox container (volume and keys stay) ==="
"${DOCKER[@]}" rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
"${DOCKER[@]}" volume create "${VOLUME_NAME}" >/dev/null

log "=== [2/6] Building image ${IMAGE_NAME} ==="
build_args=(-t "${IMAGE_NAME}" "${SCRIPT_DIR}")
if [[ "${FORCE_REBUILD:-}" == "1" ]]; then
    build_args=(--no-cache "${build_args[@]}")
fi
"${DOCKER[@]}" build "${build_args[@]}"

log "=== [3/6] Starting sandbox container ==="
run_args=(
    run -d
    --name "${CONTAINER_NAME}"
    --restart unless-stopped
    --privileged
    --cgroupns=host
    --device /dev/net/tun
    --cap-add=NET_ADMIN
    --security-opt apparmor=unconfined
    --sysctl net.ipv4.ip_forward=1
    --sysctl net.ipv4.conf.all.src_valid_mark=1
    --tmpfs /tmp
    --tmpfs /run
    --tmpfs /run/lock
    --dns 1.1.1.1
    --dns 8.8.8.8
    -v /sys/fs/cgroup:/sys/fs/cgroup:rw
    -v "${VOLUME_NAME}:/var/lib/docker"
    -p "${SSH_PORT}:22"
    -p "${WG_PORT}:${WG_PORT}/udp"
    -p "${SERVICE_PORT}:${SERVICE_PORT}/tcp"
    -p "${SERVICE_PORT}:${SERVICE_PORT}/udp"
)

if [[ -n "${HTTPS_PORT}" && "${HTTPS_PORT}" != "0" ]]; then
    run_args+=(-p "${HTTPS_PORT}:443/tcp")
fi
if [[ -n "${MEMORY}" ]]; then
    run_args+=(--memory "${MEMORY}")
fi
if [[ -n "${CPUS}" ]]; then
    run_args+=(--cpus "${CPUS}")
fi

# Unquoted on purpose: EXTRA_PUBLISH is a host-controlled string of docker flags.
# shellcheck disable=SC2086
"${DOCKER[@]}" "${run_args[@]}" ${EXTRA_PUBLISH} "${IMAGE_NAME}" >/dev/null

log "=== [4/6] Waiting for systemd, sshd, and inner Docker ==="
wait_until "container running" container_is_running
wait_until "inner Docker" "${DOCKER[@]}" exec "${CONTAINER_NAME}" docker info
wait_until "sshd listening" "${DOCKER[@]}" exec "${CONTAINER_NAME}" sh -c 'ss -lnt | grep -qE ":22[[:space:]]"'

log "=== [5/6] Installing SSH key for ${SANDBOX_USER} ==="
mkdir -p "${KEY_DIR}"
chmod 700 "${KEY_DIR}"
if [[ ! -f "${KEY_PATH}" ]]; then
    log "  generating ${KEY_PATH}"
    ssh-keygen -t ed25519 -N "" -f "${KEY_PATH}"
elif [[ ! -f "${KEY_PATH}.pub" ]]; then
    ssh-keygen -y -f "${KEY_PATH}" > "${KEY_PATH}.pub"
fi
chmod 600 "${KEY_PATH}"

"${DOCKER[@]}" exec "${CONTAINER_NAME}" install -d -m 700 -o "${SANDBOX_USER}" -g "${SANDBOX_USER}" \
    "/home/${SANDBOX_USER}/.ssh"
"${DOCKER[@]}" cp "${KEY_PATH}.pub" "${CONTAINER_NAME}:/home/${SANDBOX_USER}/.ssh/authorized_keys"
"${DOCKER[@]}" exec "${CONTAINER_NAME}" bash -c \
    "chown ${SANDBOX_USER}:${SANDBOX_USER} /home/${SANDBOX_USER}/.ssh/authorized_keys && chmod 600 /home/${SANDBOX_USER}/.ssh/authorized_keys"

log "=== [6/6] Checking SSH from the host ==="
wait_until "SSH login" ssh \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o IdentitiesOnly=yes \
    -o ConnectTimeout=5 \
    -i "${KEY_PATH}" \
    -p "${SSH_PORT}" \
    "${SANDBOX_USER}@127.0.0.1" \
    true

HOST_IP="$(public_ip)"
[[ -n "${HOST_IP}" ]] || HOST_IP="<public IP of this machine>"

cat <<EOF

Amnezia sandbox is up. Point the desktop app at this SSH server:

  Server IP   : ${HOST_IP}
  Port        : ${SSH_PORT}
  User        : ${SANDBOX_USER}
  Private key : ${KEY_PATH}

Published VPN ports (set the same numbers in the Amnezia app):
  ${WG_PORT}/udp  WireGuard / AmneziaWG
  ${SERVICE_PORT}/tcp+udp  OpenVPN, Cloak, Shadowsocks, XRay
EOF

if [[ -n "${HTTPS_PORT}" && "${HTTPS_PORT}" != "0" ]]; then
    echo "  ${HTTPS_PORT}/tcp  XRay Reality (or skip if the host already owns 443)"
else
    echo "  443 not published (HTTPS_PORT=0). Pick another port in the app and pass EXTRA_PUBLISH."
fi

cat <<EOF

Copy the private key into the app:

  cat ${KEY_PATH}

Re-run this script if anything timed out. The inner Docker volume (${VOLUME_NAME})
is kept. To wipe protocol containers and images as well:

  ${DOCKER[*]} rm -f ${CONTAINER_NAME}
  ${DOCKER[*]} volume rm ${VOLUME_NAME}

Optional limits on the next run:

  MEMORY=1g CPUS=2 bash ${SCRIPT_DIR}/deploy_amnezia_sandbox.sh
EOF
