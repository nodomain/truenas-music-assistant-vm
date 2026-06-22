# TrueNAS Music Assistant VM

Provision [Music Assistant](https://www.music-assistant.io/) (the media library
server) into a small **bhyve Linux VM** on **TrueNAS CORE 13.x** — one command
from your workstation, fully unattended via cloud-init.

## Why a VM (and not a jail)?

Unlike the [AdGuard jail](../truenas-adguard-jail), Music Assistant **cannot** run
in a FreeBSD iocage jail. MA only ships as a **Home Assistant add-on** or a
**Docker image** ([install docs](https://www.music-assistant.io/installation/)),
and it needs a real Linux kernel (host networking + the `SYS_ADMIN` /
`DAC_READ_SEARCH` caps and apparmor for SMB mounting and player discovery).
TrueNAS CORE has no Docker, so the way to offload MA from a strained Home
Assistant box onto the NAS is a **Linux VM running the MA container**.

> If the add-on is hammering your HA host, that's expected: MA does library
> scanning and ffmpeg transcoding/streaming, which is heavy on a small box.

## How it works

`setup-mass-vm.sh create`:

1. Reads config from `.env`, renders the cloud-init seed (`cloud-init/*.tmpl`).
2. Copies a payload to the NAS and runs it once as root via `ssh -t … sudo sh`.
   The payload:
   - caches the **Debian 13 (trixie) genericcloud** raw image (`fetch`),
   - creates a **zvol** and writes the image to it (`dd`) — only if the zvol
     doesn't exist yet (never overwrites a live disk),
   - builds a **NoCloud seed ISO** (`makefs`, volume label `CIDATA`) with the
     cloud-init user-data/meta-data/network-config,
   - creates the **bhyve VM** (`midclt`): UEFI, VirtIO disk/NIC bridged to the
     LAN, the seed ISO as CD-ROM, and starts it.
3. On first boot, **cloud-init** installs Docker and starts the Music Assistant
   container — no interactive OS install, no manual steps.

The VM gets a **static IP on the LAN bridge**, so it sits on the same flat
network as your players (MA requires this for mDNS/SSDP discovery; no VLANs).

## Requirements

- TrueNAS CORE 13.x with VM support (bhyve / `vmm.ko`) and free pool space (~20 GB)
- SSH access to the NAS as a user with `sudo` rights
- A **static IP outside the DHCP pool** (Fritzbox pool is `.20–.200`)
- An SSH **public** key for the VM login (for `logs` / `update`)

## Setup

```bash
cp .env.example .env
$EDITOR .env          # set TRUENAS_HOST, SSH_USER, VM_IP, VM_SSH_AUTHORIZED_KEY, …
chmod +x setup-mass-vm.sh
./setup-mass-vm.sh create
```

## Configuration (`.env`)

| Variable | Meaning | Default |
|---|---|---|
| `TRUENAS_HOST` | NAS IP/hostname | `192.168.10.10` |
| `SSH_USER` | SSH user with sudo | `youruser` |
| `VM_NAME` | bhyve VM name | `musicassistant` |
| `VM_IP` | static VM IP (outside DHCP, **must be free** — check `arp` first) | `192.168.10.13` |
| `VM_SUBNET_CIDR` / `VM_GATEWAY` | LAN subnet / gateway | `24` / `192.168.10.1` |
| `VM_DNS` / `VM_DNS_FALLBACK` | VM resolvers (point at AdGuard!) | `192.168.10.11` / `1.1.1.1` |
| `VM_NIC_ATTACH` | physical NIC the VM attaches to (TrueNAS bridges it) | `igb0` |
| `VM_VCPUS` / `VM_MEMORY_MB` / `VM_DISK_SIZE` | VM resources | `2` / `4096` / `20G` |
| `VM_POOL` / `VM_DATASET` | pool / dataset for zvol+seed+image | `tank` / `tank/vms` |
| `DEBIAN_IMAGE_URL` | Debian genericcloud **raw** image | trixie latest |
| `MASS_IMAGE` | Music Assistant container image | `ghcr.io/music-assistant/server:latest` |
| `VM_USER` | VM login user | `admin` |
| `VM_PASSWORD` | console/SSH password for `VM_USER` (serial console + SSH fallback) | `changeme` |
| `VM_SSH_AUTHORIZED_KEY` | your SSH **public** key for VM login | _(unset)_ |

## Commands

```bash
./setup-mass-vm.sh create    # create the VM + cloud-init (idempotent)
./setup-mass-vm.sh status    # VM state + whether the MA web UI responds
./setup-mass-vm.sh logs      # tail the MA container logs (needs VM SSH key)
./setup-mass-vm.sh update    # docker compose pull + up -d in the VM (needs VM SSH key)
./setup-mass-vm.sh destroy   # stop + delete the VM and its disk
```

## After `create` — go live

1. Wait a few minutes for first boot (Docker install + image pull). Check:
   ```bash
   ./setup-mass-vm.sh status
   ```
   The web UI comes up at `http://<VM_IP>:8095`.
2. In Home Assistant, add the **Music Assistant** integration pointing at
   `<VM_IP>`.
3. In the MA UI, add your music library as an **SMB share** (e.g.
   `//<TRUENAS_HOST>/music`) — MA mounts it inside the container.
4. Remove the Music Assistant **add-on** from Home Assistant to free its
   resources.

## Serial console / troubleshooting

If the VM pings but SSH (`:22`) and the MA web UI (`:8095`) stay closed, the
most likely cause is an **IP conflict** — another device already owns `VM_IP`,
so the VM never brought up its network. Verify from another host:

```bash
ping <VM_IP>            # TTL 64 = a Linux guest answered; TTL 255 = some other box
arp -n <VM_IP>          # MAC should be a bhyve OUI (00:a0:98 / 58:9c:fc)
```

If it's a conflict, pick a free `VM_IP` (check `arp` first) and re-create.

To get inside without SSH, open the VM's **serial console** in the TrueNAS UI
(Virtual Machines → the VM → *Serial Shell*) and log in with `VM_USER` /
`VM_PASSWORD`. Useful checks:

```bash
cloud-init status --long      # did provisioning finish?
ip -4 addr                    # did the static IP apply?
sudo docker ps                # is the MA container up?
sudo docker logs music-assistant-server --tail 50
```

## Updating

**Both layers update themselves — nothing to do.**

- **Music Assistant container:** a `mass-update.timer` (systemd) runs daily at
  ~03:00 and does `docker compose pull && up -d --remove-orphans && image prune`.
  Config persists in the `/opt/mass/data` volume across updates.
- **Base OS (Debian):** `unattended-upgrades` applies security + stable updates
  automatically and reboots at 04:00 when a kernel update needs it. MA comes
  back on its own (`restart: unless-stopped`).

Force an MA update now instead of waiting for the timer:

```bash
./setup-mass-vm.sh update                       # from your workstation
# or on the VM:
ssh <VM_USER>@<VM_IP> 'sudo systemctl start mass-update.service'
```

Pin a specific MA version (instead of auto-tracking `:latest`) by setting
`MASS_IMAGE=ghcr.io/music-assistant/server:<tag>` in `.env` and re-running
`create`.

## Caveats

- **DNS for the whole house does not depend on this VM** — but if the NAS
  reboots, Music Assistant is down until the VM boots again. That's fine for
  media; don't put critical infra here.
- **bhyve has quirks.** This provisioner uses Debian cloud image + cloud-init +
  `midclt`; the first `create` on a new box may need a round of tweaking
  (bhyve UEFI, `vm.*` schema, NIC naming). Re-running `create` is idempotent.
- bhyve VM management is best left to this tool / the TrueNAS UI; don't mix with
  `vm-bhyve`.

## Rollback

```bash
./setup-mass-vm.sh destroy
```

Removes the VM, its zvol and the seed ISO. The cached Debian image stays (for a
quick recreate). Re-enable the HA add-on if you came from there.

## License

MIT
