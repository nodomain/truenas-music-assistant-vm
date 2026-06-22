#!/bin/bash
#
# Provision a Music Assistant VM on TrueNAS CORE (13.x).
#
# Music Assistant only ships as a Home Assistant add-on or a Docker image, and
# TrueNAS CORE has no Docker -- so (unlike the AdGuard jail) it cannot run in an
# iocage jail. This sets up a small bhyve Linux VM instead: a Debian cloud image
# is written to a zvol and a cloud-init seed (built with makefs) makes the VM
# install Docker and start the Music Assistant container on first boot. No
# interactive OS install.
#
# Runs from your workstation. Host-side work (zfs/dd/makefs/midclt) runs as root
# via `ssh -t … sudo sh` (single sudo prompt), exactly like the AdGuard script.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"
CI_DIR="${SCRIPT_DIR}/cloud-init"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_step()  { echo -e "${CYAN}[STEP]${NC} $1"; }

load_env() {
    if [[ ! -f "$ENV_FILE" ]]; then
        log_error ".env not found at $ENV_FILE — copy .env.example to .env and edit it."
        exit 1
    fi
    set -a; source "$ENV_FILE"; set +a

    : "${TRUENAS_HOST:?set TRUENAS_HOST in .env}"
    : "${SSH_USER:?set SSH_USER in .env}"
    : "${VM_NAME:=musicassistant}"
    : "${VM_IP:?set VM_IP in .env}"
    : "${VM_SUBNET_CIDR:=24}"
    : "${VM_GATEWAY:=192.168.10.1}"
    : "${VM_DNS:=192.168.10.1}"
    : "${VM_DNS_FALLBACK:=1.1.1.1}"
    : "${BRIDGE:=bridge0}"
    : "${VM_NIC_ATTACH:=igb0}"
    : "${VM_VCPUS:=2}"
    : "${VM_MEMORY_MB:=4096}"
    : "${VM_DISK_SIZE:=20G}"
    : "${VM_TIMEZONE:=Europe/Berlin}"
    : "${VM_POOL:=tank}"
    : "${VM_DATASET:=tank/vms}"
    : "${DEBIAN_IMAGE_URL:=https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.raw}"
    : "${MASS_IMAGE:=ghcr.io/music-assistant/server:latest}"
    : "${VM_USER:=admin}"
    : "${VM_SSH_AUTHORIZED_KEY:=}"
    # Console/SSH password for VM_USER (used by the serial console and as SSH
    # fallback). Change it from the default.
    : "${VM_PASSWORD:=changeme}"
    # cloud-init instance id; bump to force cloud-init to re-run on a reboot.
    : "${CLOUDINIT_INSTANCE:=v1}"

    IMG_BASENAME="${DEBIAN_IMAGE_URL##*/}"
}

ssh_sudo() { ssh -t "${SSH_USER}@${TRUENAS_HOST}" "sudo $1"; }
vm_ssh()   { ssh -o StrictHostKeyChecking=accept-new "${VM_USER}@${VM_IP}" "$1"; }

# Render the cloud-init templates into cloud-init/rendered/ (gitignored).
render_cloud_init() {
    local out="${CI_DIR}/rendered"
    mkdir -p "$out"
    # Quote the SSH key for the YAML list, or leave the list empty.
    local keyval=""
    [[ -n "${VM_SSH_AUTHORIZED_KEY}" ]] && keyval="\"${VM_SSH_AUTHORIZED_KEY}\""

    local f
    for f in user-data meta-data network-config; do
        VM_NAME="$VM_NAME" VM_TIMEZONE="$VM_TIMEZONE" VM_USER="$VM_USER" KEYVAL="$keyval" \
        VM_PASSWORD="$VM_PASSWORD" INSTANCE="$CLOUDINIT_INSTANCE" \
        MASS_IMAGE="$MASS_IMAGE" VM_IP="$VM_IP" VM_SUBNET_CIDR="$VM_SUBNET_CIDR" \
        VM_GATEWAY="$VM_GATEWAY" VM_DNS="$VM_DNS" VM_DNS_FALLBACK="$VM_DNS_FALLBACK" \
        awk '{
            gsub(/@@VM_NAME@@/,            ENVIRON["VM_NAME"]);
            gsub(/@@VM_TIMEZONE@@/,        ENVIRON["VM_TIMEZONE"]);
            gsub(/@@VM_USER@@/,            ENVIRON["VM_USER"]);
            gsub(/@@VM_SSH_AUTHORIZED_KEY@@/, ENVIRON["KEYVAL"]);
            gsub(/@@VM_PASSWORD@@/,        ENVIRON["VM_PASSWORD"]);
            gsub(/@@INSTANCE@@/,           ENVIRON["INSTANCE"]);
            gsub(/@@MASS_IMAGE@@/,         ENVIRON["MASS_IMAGE"]);
            gsub(/@@VM_IP@@/,              ENVIRON["VM_IP"]);
            gsub(/@@VM_SUBNET_CIDR@@/,     ENVIRON["VM_SUBNET_CIDR"]);
            gsub(/@@VM_GATEWAY@@/,         ENVIRON["VM_GATEWAY"]);
            gsub(/@@VM_DNS@@/,             ENVIRON["VM_DNS"]);
            gsub(/@@VM_DNS_FALLBACK@@/,    ENVIRON["VM_DNS_FALLBACK"]);
            print
        }' "${CI_DIR}/${f}.tmpl" > "${out}/${f}"
    done
    echo "$out"
}

# Remote payload (runs as root on the NAS). Expands local vars now; remote vars
# and command substitutions are escaped with \$.
generate_payload() {
cat <<REMOTE
set -e
VM_NAME="${VM_NAME}"
VM_DATASET="${VM_DATASET}"
VM_DISK_SIZE="${VM_DISK_SIZE}"
BRIDGE="${BRIDGE}"
VM_VCPUS="${VM_VCPUS}"
VM_MEMORY_MB="${VM_MEMORY_MB}"
DEBIAN_IMAGE_URL="${DEBIAN_IMAGE_URL}"
IMG_BASENAME="${IMG_BASENAME}"
NIC_ATTACH="${VM_NIC_ATTACH}"
USERDATA_B64="${USERDATA_B64}"
METADATA_B64="${METADATA_B64}"
NETCONFIG_B64="${NETCONFIG_B64}"

# 1. Dataset for images/seed/iso.
zfs list -H "\${VM_DATASET}" >/dev/null 2>&1 || zfs create -p "\${VM_DATASET}"
DSMNT="\$(zfs get -H -o value mountpoint \${VM_DATASET})"
mkdir -p "\${DSMNT}/_images"

# 2. Cache the Debian cloud image.
IMG="\${DSMNT}/_images/\${IMG_BASENAME}"
if [ ! -f "\${IMG}" ]; then
    echo "[remote] fetching \${IMG_BASENAME} (this can take a while)..."
    fetch -o "\${IMG}.part" "\${DEBIAN_IMAGE_URL}"
    mv "\${IMG}.part" "\${IMG}"
fi

# 3. Write the cloud-init seed + build the NoCloud ISO (label CIDATA).
SEEDDIR="\${DSMNT}/\${VM_NAME}-seed"
mkdir -p "\${SEEDDIR}"
echo "\${USERDATA_B64}"  | openssl base64 -d -A > "\${SEEDDIR}/user-data"
echo "\${METADATA_B64}"  | openssl base64 -d -A > "\${SEEDDIR}/meta-data"
echo "\${NETCONFIG_B64}" | openssl base64 -d -A > "\${SEEDDIR}/network-config"
SEED_ISO="\${DSMNT}/\${VM_NAME}-seed.iso"
rm -f "\${SEED_ISO}"
makefs -t cd9660 -o rockridge,label=CIDATA "\${SEED_ISO}" "\${SEEDDIR}"

# 4. zvol + image (only when the zvol does not exist — never overwrite a live disk).
ZVOL="\${VM_DATASET}/\${VM_NAME}"
if zfs list -H "\${ZVOL}" >/dev/null 2>&1; then
    echo "[remote] zvol \${ZVOL} exists — keeping the disk."
else
    echo "[remote] creating zvol + writing the image..."
    zfs create -s -V "\${VM_DISK_SIZE}" "\${ZVOL}"
    sleep 1
    dd if="\${IMG}" of="/dev/zvol/\${ZVOL}" bs=4m conv=sync
fi

# 5. Create the VM + devices if it does not exist yet.
EXIST="\$(midclt call vm.query '[["name","=","'"\${VM_NAME}"'"]]' | python3 -c 'import sys,json;print(len(json.load(sys.stdin)))')"
if [ "\${EXIST}" = "0" ]; then
    echo "[remote] creating VM \${VM_NAME}..."
    VMID="\$(midclt call vm.create '{"name":"'"\${VM_NAME}"'","description":"Music Assistant","vcpus":'"\${VM_VCPUS}"',"cores":1,"threads":1,"memory":'"\${VM_MEMORY_MB}"',"bootloader":"UEFI","autostart":true,"time":"LOCAL"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')"
    midclt call vm.device.create '{"vm":'"\${VMID}"',"dtype":"DISK","attributes":{"path":"/dev/zvol/'"\${ZVOL}"'","type":"VIRTIO"}}' >/dev/null
    midclt call vm.device.create '{"vm":'"\${VMID}"',"dtype":"CDROM","attributes":{"path":"'"\${SEED_ISO}"'"}}' >/dev/null
    midclt call vm.device.create '{"vm":'"\${VMID}"',"dtype":"NIC","attributes":{"type":"VIRTIO","nic_attach":"'"\${NIC_ATTACH}"'"}}' >/dev/null
else
    echo "[remote] VM \${VM_NAME} already exists — skipping create."
    VMID="\$(midclt call vm.query '[["name","=","'"\${VM_NAME}"'"]]' | python3 -c 'import sys,json;print(json.load(sys.stdin)[0]["id"])')"
fi

# 6. Start it.
echo "[remote] starting VM (id \${VMID})..."
midclt call vm.start "\${VMID}" >/dev/null 2>&1 || echo "[remote] (already running or start returned non-zero)"
echo "[remote] DONE."
REMOTE
}

cmd_create() {
    log_step "Provisioning Music Assistant VM '${VM_NAME}' (${VM_IP}) on ${TRUENAS_HOST}"
    [[ -n "${VM_SSH_AUTHORIZED_KEY}" ]] || log_warn "VM_SSH_AUTHORIZED_KEY is empty — you won't be able to SSH in for 'logs'/'update'."

    log_info "Rendering cloud-init seed..."
    local rendered; rendered="$(render_cloud_init)"
    USERDATA_B64="$(base64 < "${rendered}/user-data" | tr -d '\n')"
    METADATA_B64="$(base64 < "${rendered}/meta-data" | tr -d '\n')"
    NETCONFIG_B64="$(base64 < "${rendered}/network-config" | tr -d '\n')"

    local payload remote_path
    payload="$(mktemp)"; remote_path="/tmp/mass-vm-payload.sh"
    generate_payload > "$payload"

    log_info "Copying payload to NAS..."
    scp -q "$payload" "${SSH_USER}@${TRUENAS_HOST}:${remote_path}"
    rm -f "$payload"

    log_info "Running setup as root (enter your sudo password when prompted)..."
    ssh_sudo "sh ${remote_path}; rm -f ${remote_path}"

    echo
    log_info "✓ VM provisioning finished. First boot installs Docker + Music Assistant (a few minutes)."
    echo "    Web UI:   http://${VM_IP}:8095   (once cloud-init has run)"
    echo "    HA:       add the Music Assistant integration pointing at ${VM_IP}"
    echo "    Music:    add your library in the MA UI as an SMB share (e.g. //${TRUENAS_HOST}/music)"
}

cmd_status() {
    log_step "VM status on ${TRUENAS_HOST}"
    ssh_sudo "midclt call vm.query '[[\"name\",\"=\",\"${VM_NAME}\"]]' | python3 -c 'import sys,json; v=json.load(sys.stdin); print(\"not found\") if not v else print(\"state:\", v[0][\"status\"][\"state\"], \"| id:\", v[0][\"id\"])'"
    echo
    if curl -sf -m 4 -o /dev/null "http://${VM_IP}:8095"; then
        log_info "Music Assistant web UI is up at http://${VM_IP}:8095"
    else
        log_warn "MA web UI not reachable yet at http://${VM_IP}:8095 (still booting / installing?)"
    fi
}

cmd_logs() {
    log_step "Music Assistant container logs (via SSH to the VM)"
    vm_ssh "docker logs --tail 60 music-assistant-server"
}

cmd_update() {
    log_step "Updating Music Assistant container on ${VM_IP}"
    vm_ssh "cd /opt/mass && docker compose pull && docker compose up -d && docker image prune -f"
    log_info "✓ Music Assistant updated."
}

# Remote payload to tear the VM down (avoids deeply nested inline quoting).
generate_destroy_payload() {
cat <<REMOTE
set -e
VM_NAME="${VM_NAME}"
VM_DATASET="${VM_DATASET}"
VMID="\$(midclt call vm.query '[["name","=","'"\${VM_NAME}"'"]]' | python3 -c 'import sys,json; v=json.load(sys.stdin); print(v[0]["id"] if v else "")')"
if [ -n "\${VMID}" ]; then
    echo "[remote] stopping VM \${VMID}..."
    midclt call vm.stop "\${VMID}" '{"force":true}' >/dev/null 2>&1 || midclt call vm.stop "\${VMID}" true >/dev/null 2>&1 || true
    sleep 2
    echo "[remote] deleting VM \${VMID}..."
    midclt call vm.delete "\${VMID}" >/dev/null 2>&1 || true
fi
zfs destroy -r "\${VM_DATASET}/\${VM_NAME}" 2>/dev/null || true
DSMNT="\$(zfs get -H -o value mountpoint \${VM_DATASET} 2>/dev/null)"
[ -n "\${DSMNT}" ] && rm -f "\${DSMNT}/\${VM_NAME}-seed.iso"
echo "[remote] destroyed."
REMOTE
}

cmd_destroy() {
    log_warn "This STOPS and DELETES the VM '${VM_NAME}' and its disk (MA data is lost)."
    read -r -p "Type the VM name to confirm: " confirm
    [[ "$confirm" == "${VM_NAME}" ]] || { log_error "Aborted."; exit 1; }
    local payload remote_path
    payload="$(mktemp)"; remote_path="/tmp/mass-vm-destroy.sh"
    generate_destroy_payload > "$payload"
    scp -q "$payload" "${SSH_USER}@${TRUENAS_HOST}:${remote_path}"
    rm -f "$payload"
    ssh_sudo "sh ${remote_path}; rm -f ${remote_path}"
    log_info "Destroyed (the cached Debian image under ${VM_DATASET}/_images is kept)."
}

usage() {
cat <<EOF
Usage: $0 <command>

Commands:
  create     Create the bhyve VM + cloud-init (Docker + Music Assistant). Idempotent.
  status     Show VM state and whether the MA web UI responds
  logs       Tail the Music Assistant container logs (needs VM SSH key)
  update     Pull + restart the Music Assistant container (needs VM SSH key)
  destroy    Stop and delete the VM + its disk (rollback / clean retry)

Config comes from .env (see .env.example). Host operations run as root via
ssh + sudo; the VM is created with midclt (TrueNAS middleware CLI).
EOF
}

main() {
    load_env
    case "${1:-}" in
        create)  cmd_create ;;
        status)  cmd_status ;;
        logs)    cmd_logs ;;
        update)  cmd_update ;;
        destroy) cmd_destroy ;;
        *)       usage; exit 1 ;;
    esac
}

main "$@"
