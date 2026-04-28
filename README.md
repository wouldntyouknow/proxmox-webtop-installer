# Webtop in Proxmox LXC (No Docker)

> **⚠️ Disclaimer:** The [linuxserver.io webtop image](https://docs.linuxserver.io/images/docker-webtop/) is designed to run in Docker. Running it directly inside a Proxmox LXC **without Docker is unsupported** by the image creators. If you need to report a bug upstream, please reproduce it in a proper Docker environment first.

> **🤖 AI Disclaimer:** This script has been reviewed and modified with the assistance of Claude Opus 4.7.

---

## What Is This?

A bash script that pulls and installs a [linuxserver.io webtop](https://docs.linuxserver.io/images/docker-webtop/) image directly into a Proxmox LXC container — no Docker required. It automates the full setup, including hardware configuration and post-install steps to get everything working smoothly.

---

## Why?

### Advantages
- **Better performance** — cuts out the Docker layer, reducing overhead and resource consumption
- **Native package management** — install and update apps with `apt`/`pacman`/etc. directly; no need for `proot-apps`
- **Persistent changes** — modifications survive reboots and aren't tied to container lifecycles *(taking a snapshot before major updates is recommended)*

### Disadvantages
- **No official support** — the image creators don't support this setup; feel free to open a discussion here instead
- **Selkies wiring can't be updated in-place** — updating the internal Selkies components requires pulling and recreating the container from scratch

---

## Why KDE Only?

Only KDE-flavored webtop images are offered by this script. The most performant rendering path — **zero-copy rendering under Wayland** — currently only works with KDE. Other desktop environments may be added in the future if support improves.

---

## What the Script Does

1. **Pulls and installs** your chosen webtop OS flavor into a new Proxmox LXC container
   - Lets you set initial hardware properties (cores, RAM, storage, etc.) during setup
2. **Runs post-install steps**, including:
   - Configuring group memberships for VGA passthrough
   - Setting up `/dev/shm` via a hook script

---

## Requirements

- A working **Proxmox VE** host
- Internet access from the Proxmox shell (to pull the image)
- Sufficient storage for the container

### Recommended Minimum Resources

| Resource | Minimum |
|----------|---------|
| CPU Cores | 2 |
| RAM | 2 GB |
| Storage | *(depends on chosen flavor)* |

You can adjust any LXC property after installation via the Proxmox UI or `pct` command.

---

## Usage

Run the script from your **Proxmox host shell**:

```bash
bash <(curl -s https://raw.githubusercontent.com/wouldntyouknow/proxmox-webtop-installer/main/webtop-installer.sh)
```

Follow the prompts to select your webtop flavor and configure the initial hardware.

---

## Accessing the Container

Once installation is complete:

```bash
# Enter the container from the Proxmox shell (replace XXX with your container ID)
pct enter XXX

# Switch to the webtop user
su - abc
```

The Webtop desktop environment will be accessible via your browser at the container's IP on the configured port (default: `3000` for HTTP, `3001` for HTTPS).

---

## Post-Install Tips

- **Snapshots** — take a snapshot before running system updates; `sudo apt update && sudo apt upgrade` (or distro equivalent) works natively
- **Hardware changes** — tweak cores, RAM, or any other LXC setting freely after install via `pct set XXX -cores 4 -memory 4096` or the Proxmox web UI
- **VGA passthrough** — group memberships are configured during install; GPU passthrough can be set up manually in the LXC config afterward
- **Changing the passthrough GPU device** — the installer wires the container to `/dev/dri/card0` + `/dev/dri/renderD128` and sets matching environment variables. If you later swap the passed-through device to a different DRI node (e.g. `card1`/`renderD129`) under **Resources → Device Passthrough** in the Proxmox UI, you must also update the matching environment variables under **Options → Environment** so they point at the new node:

  | Variable  | Must match |
  |-----------|------------|
  | `DRINODE`  | the new `/dev/dri/renderD*` path |
  | `DRI_NODE` | the new `/dev/dri/renderD*` path |

  Without this update the webtop renderer will still try to open the old node and fall back to software rendering (or fail outright).

---

## Supported Images

| Flavor | Base OS |
|--------|---------|
| KDE | Alpine |
| KDE | Arch |
| KDE | Debian |
| KDE | Fedora |
| KDE | Ubuntu |

*(Only KDE variants are supported — see [Why KDE Only?](#why-kde-only) above)*

---

## Contributing & Support

Since this setup is unsupported by linuxserver.io, this repository is the right place to ask questions or share feedback. Feel free to:

- Open an **Issue** for bugs or problems
- Start a **Discussion** for questions, tips, or improvements
- Submit a **Pull Request** for fixes or enhancements

---

## License

MIT — see [LICENSE](LICENSE) for details.
