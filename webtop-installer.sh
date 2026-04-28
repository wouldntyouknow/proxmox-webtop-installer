#!/usr/bin/env bash
#
# create-webtop.sh v0.4 — Interactive Proxmox LXC container creator (webtop)
# Requires: whiptail (pre-installed), pct, pvesm (Proxmox VE), skopeo (for downloads)
# v0.3: Gateway, DNS, search domain, IP prefix & bridge are auto-detected from the host
# v0.4: Refactored — deduplicated detection, radio menus for cores/memory/swap,
#       input validation with re-prompt, GPU passthrough with per-distro GIDs,
#       TUN/VPN passthrough, template selection moved to start of wizard
#
set -euo pipefail

# ── Static defaults ───────────────────────────────────────────────────────────
DEFAULT_HOSTNAME="webtop"
DEFAULT_CORES=2
DEFAULT_MEMORY=2048
DEFAULT_ROOTFS_SIZE=8
DEFAULT_SWAP=512
DEFAULT_CIDR="24"

# Minimum PVE major version. OCI-archive support in `pct create` requires PVE 9+.
MIN_PVE_MAJOR=9

# ── Dynamic defaults (detected from host, with hardcoded fallbacks) ───────────

# Enumerate all vmbr* bridges on the host (sorted by number), one per line
enumerate_bridges() {
    local bridges=""
    bridges=$(ip -o link show type bridge 2>/dev/null \
        | awk -F'[ :]+' '/^[0-9]+[: ]+vmbr[0-9]+/ {print $2}' \
        | sort -t'r' -k2 -n)
    # Fallback: parse /etc/network/interfaces
    if [[ -z "$bridges" ]]; then
        bridges=$(awk '/^iface vmbr[0-9]+/ {print $2}' /etc/network/interfaces 2>/dev/null \
            | sort -t'r' -k2 -n)
    fi
    echo "$bridges"
}

# Gateway: read from a bridge stanza in /etc/network/interfaces
detect_gateway() {
    local bridge="$1" gw=""
    gw=$(awk -v br="$bridge" '
        $0 ~ "^iface "br" " { in_block=1; next }
        in_block && /^iface /  { exit }
        in_block && /^auto /   { exit }
        in_block && /^source / { exit }
        in_block && /^[[:space:]]*gateway[[:space:]]/ { print $2; exit }
    ' /etc/network/interfaces 2>/dev/null)
    # Fallback: default route via the bridge from the kernel routing table
    if [[ -z "$gw" ]]; then
        gw=$(ip route show default dev "$bridge" 2>/dev/null | awk '{print $3; exit}')
    fi
    echo "${gw:-}"
}

# DNS nameserver: first "nameserver" entry in /etc/resolv.conf
detect_nameserver() {
    local ns=""
    ns=$(awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf 2>/dev/null)
    echo "${ns:-9.9.9.9}"
}

# Search domain: first "search" entry in /etc/resolv.conf
detect_searchdomain() {
    local sd=""
    sd=$(awk '/^search/ {print $2; exit}' /etc/resolv.conf 2>/dev/null)
    echo "${sd:-}"
}

# IP prefix: derive from gateway by stripping the last octet
derive_ip_prefix() {
    local gw="$1"
    echo "${gw%.*}."
}

# Host timezone — try timedatectl, then /etc/timezone, then /etc/localtime symlink
detect_host_timezone() {
    local tz=""
    if command -v timedatectl &>/dev/null; then
        tz=$(timedatectl show -p Timezone --value 2>/dev/null)
    fi
    if [[ -z "$tz" && -f /etc/timezone ]]; then
        tz=$(< /etc/timezone)
    fi
    if [[ -z "$tz" && -L /etc/localtime ]]; then
        tz=$(readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||')
    fi
    echo "${tz:-UTC}"
}

# Enumerate IANA timezones. Prefers timedatectl (canonical list), falls back
# to /usr/share/zoneinfo with legacy single-name and posix/right entries filtered.
list_timezones() {
    if command -v timedatectl &>/dev/null; then
        timedatectl list-timezones 2>/dev/null && return
    fi
    find /usr/share/zoneinfo -type f \
        -not -path '*/right/*' \
        -not -path '*/posix/*' \
        2>/dev/null \
        | sed 's|^/usr/share/zoneinfo/||' \
        | grep -E '^(UTC|[A-Z][A-Za-z_+-]+/.+)$' \
        | sort
}

# Detect defaults at startup
DEFAULT_NAMESERVER=$(detect_nameserver)
DEFAULT_SEARCHDOMAIN=$(detect_searchdomain)
DEFAULT_TIMEZONE=$(detect_host_timezone)

# ── Registry ──────────────────────────────────────────────────────────────────
REGISTRY="docker://linuxserver/webtop"

# Supported webtop distros: tag → ostype
declare -A DISTRO_OSTYPE=(
    ["alpine-kde"]="alpine"
    ["arch-kde"]="archlinux"
    ["debian-kde"]="debian"
    ["fedora-kde"]="fedora"
    ["ubuntu-kde"]="ubuntu"
)

# Ordered list for consistent (alphabetical) menu display
DISTRO_TAGS=("alpine-kde" "arch-kde" "debian-kde" "fedora-kde" "ubuntu-kde")

# GPU passthrough GIDs per ostype: card0_gid  renderD128_gid
declare -A GPU_GID_CARD0=(
    ["alpine"]="27"
    ["archlinux"]="983"
    ["debian"]="44"
    ["fedora"]="39"
    ["ubuntu"]="44"
)
declare -A GPU_GID_RENDER=(
    ["alpine"]="115"
    ["archlinux"]="987"
    ["debian"]="990"
    ["fedora"]="105"
    ["ubuntu"]="991"
)

# whiptail dimensions
W_HEIGHT=12           # simple inputbox / msgbox
W_LIST_HEIGHT=20      # radiolist / menu windows
W_WIDTH=60
W_MENU_HEIGHT=8       # visible item count inside radiolists

# ── Helpers ───────────────────────────────────────────────────────────────────

die() { echo "Aborted: $*" >&2; exit 1; }

tag_to_filename() { echo "webtop_${1}.tar"; }

# Get the next free ID (first gap above 100, or max+1) — checks both CTs and VMs
next_ct_id() {
    local ids
    ids=$( {
        pct list 2>/dev/null | awk 'NR>1 {print $1}'
        qm list  2>/dev/null | awk 'NR>1 {print $1}'
    } | sort -un)
    if [[ -z "$ids" ]]; then
        echo 100
        return
    fi
    local candidate=100
    for id in $ids; do
        if (( candidate < id )); then
            echo "$candidate"
            return
        fi
        candidate=$(( id + 1 ))
    done
    echo "$candidate"
}
# Resolve the filesystem path for a storage's vztmpl content
storage_template_path() {
    local storage="$1"
    local full_path
    full_path=$(pvesm path "${storage}:vztmpl/dummy.tar" 2>/dev/null) || return 1
    dirname "$full_path"
}

# Prompt with whiptail inputbox; args: title, prompt, default
ask() {
    local title="$1" prompt="$2" default="${3:-}"
    whiptail --title "$title" --inputbox "$prompt" $W_HEIGHT $W_WIDTH "$default" 3>&1 1>&2 2>&3 \
        || die "cancelled at: $title"
}

# ── Preflight checks ─────────────────────────────────────────────────────────

check_pve_version() {
    local raw major
    raw=$(pveversion 2>/dev/null | awk -F'[/ ]' '/^pve-manager/ {print $2; exit}')
    major="${raw%%.*}"
    if ! [[ "$major" =~ ^[0-9]+$ ]] || (( major < MIN_PVE_MAJOR )); then
        whiptail --title "Unsupported Proxmox version" \
            --msgbox "This script requires Proxmox VE ${MIN_PVE_MAJOR} or newer (OCI-archive support in pct create).\n\nDetected: ${raw:-unknown}" \
            $W_HEIGHT $W_WIDTH
        die "PVE ${MIN_PVE_MAJOR}+ required (detected: ${raw:-unknown})"
    fi
}

check_skopeo() {
    if ! command -v skopeo &>/dev/null; then
        whiptail --title "Missing: skopeo" \
            --msgbox "skopeo is required to download webtop images from the registry but was not found on this host.\n\nInstall it on Proxmox VE with:\n  apt update && apt install -y skopeo\n\nThen re-run this script." \
            $((W_HEIGHT + 2)) $W_WIDTH
        die "skopeo not installed (run: apt update && apt install -y skopeo)"
    fi
}

# ── Screen 3: CT ID ──────────────────────────────────────────────────────────

screen_ct_id() {
    local suggested_id
    suggested_id=$(next_ct_id)

    while true; do
        ct_id=$(ask "Container ID" "Enter the CT ID:" "$suggested_id")
        # Numeric only
        if ! [[ "$ct_id" =~ ^[0-9]+$ ]]; then
            whiptail --title "Invalid CT ID" \
                --msgbox "CT ID must contain only digits." $W_HEIGHT $W_WIDTH
            continue
        fi
        # Valid Proxmox range
        if (( ct_id < 100 || ct_id > 999999999 )); then
            whiptail --title "Invalid CT ID" \
                --msgbox "CT ID must be between 100 and 999999999." $W_HEIGHT $W_WIDTH
            continue
        fi
        # Already used by an existing CT or VM
        if pct status "$ct_id" &>/dev/null || qm status "$ct_id" &>/dev/null; then
            whiptail --title "ID In Use" \
                --msgbox "ID $ct_id is already used by an existing CT or VM." $W_HEIGHT $W_WIDTH
            continue
        fi
        break
    done
}
# ── Screen 4: Hostname ───────────────────────────────────────────────────────

screen_hostname() {
    while true; do
        ct_name=$(ask "Hostname" "Enter the container hostname:" "$DEFAULT_HOSTNAME")
        if [[ -z "$ct_name" ]]; then
            whiptail --title "Invalid Hostname" \
                --msgbox "Hostname cannot be empty." $W_HEIGHT $W_WIDTH
            continue
        fi
        if (( ${#ct_name} > 24 )); then
            whiptail --title "Invalid Hostname" \
                --msgbox "Hostname must be 24 characters or fewer (got ${#ct_name})." $W_HEIGHT $W_WIDTH
            continue
        fi
        if ! [[ "$ct_name" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
            whiptail --title "Invalid Hostname" \
                --msgbox "Hostname may only contain a-z, 0-9, and hyphens.\nMust start and end with a letter or digit." $W_HEIGHT $W_WIDTH
            continue
        fi
        break
    done
}

# ── Screen 4b: Timezone (region → city) ──────────────────────────────────────

screen_timezone() {
    local all_tz
    all_tz=$(list_timezones)
    [[ -n "$all_tz" ]] || die "Could not enumerate timezones on the host"

    # Step 1: pick region (the part before the first '/').
    # Single-name zones (UTC) are listed as their own region with no children.
    local -a regions=()
    local r
    while IFS= read -r r; do
        [[ -n "$r" ]] && regions+=("$r")
    done < <(printf '%s\n' "$all_tz" | awk -F/ '{print $1}' | sort -u)

    local default_region="${DEFAULT_TIMEZONE%%/*}"
    local -a items=()
    for r in "${regions[@]}"; do
        items+=("$r" "")
    done

    local region
    region=$(whiptail --title "Timezone — Region" \
        --default-item "$default_region" \
        --menu "Select timezone region:" \
        $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
        "${items[@]}" 3>&1 1>&2 2>&3) \
        || die "cancelled at: Timezone Region"

    # If region has no '/' children (e.g. UTC), set directly and return.
    local children
    children=$(printf '%s\n' "$all_tz" | awk -F/ -v r="$region" '$1==r && NF>1 {print substr($0, length(r)+2)}')
    if [[ -z "$children" ]]; then
        ct_timezone="$region"
        return
    fi

    # Step 2: pick city (everything after the first '/').
    local -a cities=()
    local c
    while IFS= read -r c; do
        [[ -n "$c" ]] && cities+=("$c")
    done < <(printf '%s\n' "$children" | sort)

    local default_city=""
    if [[ "$DEFAULT_TIMEZONE" == "$region/"* ]]; then
        default_city="${DEFAULT_TIMEZONE#"$region"/}"
    fi

    items=()
    for c in "${cities[@]}"; do
        items+=("$c" "")
    done

    local city
    city=$(whiptail --title "Timezone — $region" \
        --default-item "$default_city" \
        --menu "Select city/zone in $region:" \
        $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
        "${items[@]}" 3>&1 1>&2 2>&3) \
        || die "cancelled at: Timezone City"

    ct_timezone="$region/$city"
}

# ── Screen 5: Select bridge ───────────────────────────────────────────────────

screen_bridge() {
    local -a bridges=()
    local br

    while IFS= read -r br; do
        [[ -n "$br" ]] && bridges+=("$br")
    done <<< "$(enumerate_bridges)"

    if (( ${#bridges[@]} == 0 )); then
        ct_bridge="vmbr0"
    elif (( ${#bridges[@]} == 1 )); then
        ct_bridge="${bridges[0]}"
    else
        local -a items=()
        local first=ON gw_hint label
        for br in "${bridges[@]}"; do
            gw_hint=$(detect_gateway "$br")
            label="${gw_hint:+gateway ${gw_hint}}"
            items+=("$br" "${label:-(no gateway)}" "$first")
            first=OFF
        done

        ct_bridge=$(whiptail --title "Select Bridge" \
            --radiolist "Choose the network bridge for the container:" \
            $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
            "${items[@]}" 3>&1 1>&2 2>&3) || die "cancelled at: Select Bridge"
    fi

    # Derive gateway and IP prefix from the selected bridge
    ct_gateway=$(detect_gateway "$ct_bridge")
    if [[ -n "$ct_gateway" ]]; then
        ct_ip_prefix=$(derive_ip_prefix "$ct_gateway")
    else
        ct_ip_prefix=""
    fi
}

# ── Screen 6: IP address ─────────────────────────────────────────────────────

screen_ip() {
    while true; do
        ct_ip=$(ask "IP Address" "Enter the container IP (without CIDR):" "$ct_ip_prefix")
        # Must match dotted-quad pattern
        if ! [[ "$ct_ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
            whiptail --title "Invalid IP Address" \
                --msgbox "Enter a valid IPv4 address (e.g. 192.168.0.50)." $W_HEIGHT $W_WIDTH
            continue
        fi
        # Validate each octet is 0-255
        local ok=true
        local i
        for i in 1 2 3 4; do
            if (( ${BASH_REMATCH[$i]} > 255 )); then
                ok=false
                break
            fi
        done

        if [[ "$ok" != true ]]; then
            whiptail --title "Invalid IP Address" \
                --msgbox "Each octet must be between 0 and 255." $W_HEIGHT $W_WIDTH
            continue
        fi
        break
    done
}

# ── Screen 7: CPU cores ──────────────────────────────────────────────────────

screen_cores() {
    ct_cores=$(whiptail --title "CPU Cores" \
        --radiolist "Select the number of CPU cores:" \
        $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
        "1" "1 Core"  "$([ "$DEFAULT_CORES" -eq 1 ] && echo ON || echo OFF)" \
        "2" "2 Cores" "$([ "$DEFAULT_CORES" -eq 2 ] && echo ON || echo OFF)" \
        "4" "4 Cores" "$([ "$DEFAULT_CORES" -eq 4 ] && echo ON || echo OFF)" \
        3>&1 1>&2 2>&3) || die "cancelled at: CPU Cores"
}

# ── Screen 8: Memory ─────────────────────────────────────────────────────────

screen_memory() {
    ct_memory=$(whiptail --title "Memory" \
        --radiolist "Select memory size:" \
        $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
        "2048" "(2 Gigs)" "$([ "$DEFAULT_MEMORY" -eq 2048 ] && echo ON || echo OFF)" \
        "3072" "(3 Gigs)" "$([ "$DEFAULT_MEMORY" -eq 3072 ] && echo ON || echo OFF)" \
        "4096" "(4 Gigs)" "$([ "$DEFAULT_MEMORY" -eq 4096 ] && echo ON || echo OFF)" \
        3>&1 1>&2 2>&3) || die "cancelled at: Memory"
}

# ── Screen 9: Swap ───────────────────────────────────────────────────────────

screen_swap() {
    ct_swap=$(whiptail --title "Swap" \
        --radiolist "Select swap size:" \
        $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
        "0"    "0 MB (disabled)" "$([ "$DEFAULT_SWAP" -eq 0 ]    && echo ON || echo OFF)" \
        "512"  "512 MB"          "$([ "$DEFAULT_SWAP" -eq 512 ]  && echo ON || echo OFF)" \
        "1024" "1024 MB"         "$([ "$DEFAULT_SWAP" -eq 1024 ] && echo ON || echo OFF)" \
        3>&1 1>&2 2>&3) || die "cancelled at: Swap"
}

# ── Screen 1: Select template storage ─────────────────────────────────────────

screen_select_tmpl_storage() {
    # Cache both calls upfront — no subprocess loops
    local pvesm_all pvesm_vztmpl
    pvesm_all=$(pvesm status 2>/dev/null)
    pvesm_vztmpl=$(pvesm status --content vztmpl 2>/dev/null)

    local -a storages=()
    local name
    while IFS= read -r name; do
        [[ -n "$name" ]] && storages+=("$name")
    done < <(awk 'NR>1 {print $1}' <<< "$pvesm_vztmpl")

    if (( ${#storages[@]} == 0 )); then
        die "No storages with 'CT Templates' content type found"
    fi

    # Auto-select if only one
    if (( ${#storages[@]} == 1 )); then
        ct_tmpl_storage="${storages[0]}"
        return
    fi

    # Build radiolist items from cached output
    local -a items=()
    local first=ON stype sstatus
    for s in "${storages[@]}"; do
        stype=$(awk -v n="$s" '$1==n {print $2}' <<< "$pvesm_all")
        sstatus=$(awk -v n="$s" '$1==n {print $3}' <<< "$pvesm_all")
        items+=("$s" "${stype:-unknown}  (${sstatus:-})" "$first")
        first=OFF
    done

    ct_tmpl_storage=$(whiptail --title "Template Storage" \
        --radiolist "Choose storage for CT templates:" \
        $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
        "${items[@]}" 3>&1 1>&2 2>&3) || die "cancelled at: Template Storage"
}

# ── Screen 10: Select container storage ───────────────────────────────────────

screen_select_rootfs_storage() {
    local pvesm_all pvesm_rootdir
    pvesm_all=$(pvesm status 2>/dev/null)
    pvesm_rootdir=$(pvesm status --content rootdir 2>/dev/null)

    local -a storages=()
    local name
    while IFS= read -r name; do
        [[ -n "$name" ]] && storages+=("$name")
    done < <(awk 'NR>1 {print $1}' <<< "$pvesm_rootdir")

    if (( ${#storages[@]} == 0 )); then
        die "No storages with 'Container' content type found"
    fi

    # Auto-select if only one
    if (( ${#storages[@]} == 1 )); then
        ct_rootfs_storage="${storages[0]}"
        return
    fi

    # Build radiolist items from cached output
    local -a items=()
    local first=ON stype sstatus
    for s in "${storages[@]}"; do
        stype=$(awk -v n="$s" '$1==n {print $2}' <<< "$pvesm_all")
        sstatus=$(awk -v n="$s" '$1==n {print $3}' <<< "$pvesm_all")
        items+=("$s" "${stype:-unknown}  (${sstatus:-})" "$first")
        first=OFF
    done

    ct_rootfs_storage=$(whiptail --title "Container Storage" \
        --radiolist "Choose storage for the container root disk:" \
        $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
        "${items[@]}" 3>&1 1>&2 2>&3) || die "cancelled at: Container Storage"
}

# ── Screen 11: Root disk size ─────────────────────────────────────────────────

screen_rootfs_size() {
    while true; do
        ct_rootfs_size=$(ask "Root Disk Size (GB)" "Enter root disk size in GB:" "$DEFAULT_ROOTFS_SIZE")
        if ! [[ "$ct_rootfs_size" =~ ^[0-9]+$ ]]; then
            whiptail --title "Invalid Disk Size" \
                --msgbox "Disk size must be a whole number." $W_HEIGHT $W_WIDTH
            continue
        fi
        if (( ct_rootfs_size < 6 )); then
            whiptail --title "Invalid Disk Size" \
                --msgbox "Minimum root disk size is 6 GB." $W_HEIGHT $W_WIDTH
            continue
        fi
        break
    done
}

# ── Screen 12: GPU passthrough ────────────────────────────────────────────────

screen_gpu_passthrough() {
    # Skip the prompt entirely if the host has no integrated/discrete GPU node.
    if [[ ! -e /dev/dri/card0 ]]; then
        whiptail --title "GPU Passthrough" \
            --msgbox "No /dev/dri/card0 found on the host.\nGPU passthrough will be skipped." \
            $W_HEIGHT $W_WIDTH
        ct_gpu=false
        return
    fi

    if whiptail --title "GPU Passthrough (Strongly recommended!)" \
        --yesno "Do you want to enable GPU passthrough?\n\nThe script will pass /dev/dri/card0 and /dev/dri/renderD128\nthrough to the container (GIDs matched for ${ct_ostype}).\n\nYou can change this after installation in Proxmox\nif necessary." \
        $((W_HEIGHT + 2)) $W_WIDTH 3>&1 1>&2 2>&3; then
        ct_gpu=true
    else
        ct_gpu=false
    fi
}

# ── Screen 13: TUN/VPN passthrough ───────────────────────────────────────────

screen_tun_passthrough() {
    if whiptail --title "TUN Device for VPN" \
        --yesno "Do you want to enable TUN device passthrough?\n\nThis is required if you plan to run a VPN client\ninside the container." \
        $W_HEIGHT $W_WIDTH 3>&1 1>&2 2>&3; then
        ct_tun=true
    else
        ct_tun=false
    fi
}

# ── Screen 2: Select / download template image ──────────────────────────────

# Download a webtop image with skopeo
download_template() {
    local tag="$1" tmpl_dir="$2"
    local fname dest src

    fname=$(tag_to_filename "$tag")
    dest="${tmpl_dir}/${fname}"
    src="${REGISTRY}:${tag}"

    # Confirm overwrite if file already exists
    if [[ -f "$dest" ]]; then
        local existing_size existing_date
        existing_size=$(du -h "$dest" | cut -f1)
        existing_date=$(stat -c '%y' "$dest" 2>/dev/null | cut -d' ' -f1)

        whiptail --title "Overwrite?" \
            --yesno "\"${fname}\" already exists:\n  Size: ${existing_size}\n  Date: ${existing_date}\n\nDownload and overwrite it?" \
            $W_HEIGHT $W_WIDTH 3>&1 1>&2 2>&3 \
            || return 1
    fi

    clear
    echo "══════════════════════════════════════════════════════════════"
    echo "  Downloading: ${src}"
    echo "  Destination: ${dest}"
    echo "══════════════════════════════════════════════════════════════"
    echo ""

    if ! skopeo copy "$src" "oci-archive:${dest}"; then
        echo ""
        echo "ERROR: skopeo download failed."
        echo "Press Enter to return to the template menu..."
        read -r
        return 1
    fi

    echo ""
    echo "Download complete: ${fname} ($(du -h "$dest" | cut -f1))"
    sleep 1
    return 0
}

# Show the distro picker for downloading a new image
screen_download_picker() {
    local tmpl_dir="$1"
    local -a items=()
    local tag fname fpath label

    for tag in "${DISTRO_TAGS[@]}"; do
        fname=$(tag_to_filename "$tag")
        fpath="${tmpl_dir}/${fname}"
        if [[ -f "$fpath" ]]; then
            label="${DISTRO_OSTYPE[$tag]}  (local copy exists)"
        else
            label="${DISTRO_OSTYPE[$tag]}"
        fi
        items+=("$tag" "$label" "OFF")
    done

    # Pre-select the first distro. items is laid out as triplets
    # (tag, label, status), so index 2 is the first entry's status slot.
    if (( ${#items[@]} >= 3 )); then
        items[2]="ON"
    fi

    dl_tag=$(whiptail --title "Download Webtop Image" \
        --radiolist "Select distro to download from registry:\n  ${REGISTRY}:<tag>" \
        $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
        "${items[@]}" 3>&1 1>&2 2>&3) || return 1
}

# Main template screen — unified: pick local image or download
screen_select_template() {
    local tmpl_dir
    tmpl_dir=$(storage_template_path "$ct_tmpl_storage") \
        || die "Could not resolve template path for storage '$ct_tmpl_storage'"

    while true; do
        # Scan local templates
        local -a local_tags=()
        local tag fname fpath
        for tag in "${DISTRO_TAGS[@]}"; do
            fname=$(tag_to_filename "$tag")
            fpath="${tmpl_dir}/${fname}"
            [[ -f "$fpath" ]] && local_tags+=("$tag")
        done

        # No local images → go straight to download
        if (( ${#local_tags[@]} == 0 )); then
            whiptail --title "No Local Images" \
                --msgbox "No webtop templates found in:\n  ${tmpl_dir}\n\nYou will now choose a distro to download." \
                $W_HEIGHT $W_WIDTH

            screen_download_picker "$tmpl_dir" || die "cancelled at: Download picker"
            download_template "$dl_tag" "$tmpl_dir" || true
            continue
        fi

        # Build unified radiolist: local images + download option
        local -a items=()
        local fsize fdate first=ON
        for tag in "${local_tags[@]}"; do
            fname=$(tag_to_filename "$tag")
            fpath="${tmpl_dir}/${fname}"
            fsize=$(du -h "$fpath" | cut -f1)
            fdate=$(stat -c '%y' "$fpath" 2>/dev/null | cut -d' ' -f1)
            items+=("$tag" "${DISTRO_OSTYPE[$tag]}  ${fsize}  ${fdate}" "$first")
            first=OFF
        done
        items+=("DOWNLOAD" ">> Download a new image..." "OFF")

        local choice
        choice=$(whiptail --title "Select Template" \
            --radiolist "Choose a local webtop image or download a new one:" \
            $W_LIST_HEIGHT $W_WIDTH $W_MENU_HEIGHT \
            "${items[@]}" 3>&1 1>&2 2>&3) || die "cancelled at: Select Template"

        if [[ "$choice" == "DOWNLOAD" ]]; then
            screen_download_picker "$tmpl_dir" || continue
            download_template "$dl_tag" "$tmpl_dir" || true
            continue
        fi

        # User picked a local image
        ct_image="${tmpl_dir}/$(tag_to_filename "$choice")"
        ct_ostype="${DISTRO_OSTYPE[$choice]}"
        return
    done
}

# ── Screen 14: Password ──────────────────────────────────────────────────────

screen_password() {
    while true; do
        ct_pw=$(whiptail --title "Root Password" \
            --passwordbox "Enter root password for the container:" \
            $W_HEIGHT $W_WIDTH 3>&1 1>&2 2>&3) \
            || die "cancelled at: Root Password"
        if [[ -z "$ct_pw" ]]; then
            whiptail --title "Invalid Password" \
                --msgbox "Password cannot be empty." $W_HEIGHT $W_WIDTH
            continue
        fi
        break
    done
}

# ── Screen 15: Summary & confirm ─────────────────────────────────────────────

screen_confirm() {
    local gpu_line tun_line
    if [[ "$ct_gpu" == true ]]; then gpu_line="yes"; else gpu_line="no"; fi
    if [[ "$ct_tun" == true ]]; then tun_line="yes"; else tun_line="no"; fi

    local summary
    summary="\
  CT ID:        ${ct_id}
  Hostname:     ${ct_name}
  Timezone:     ${ct_timezone}
  Tmpl storage: ${ct_tmpl_storage}
  Template:     $(basename "$ct_image")
  OS type:      ${ct_ostype}
  CT storage:   ${ct_rootfs_storage}
  Root disk:    ${ct_rootfs_size} GB
  IP:           ${ct_ip}/${DEFAULT_CIDR}
  Gateway:      ${ct_gateway:-(none)}
  Bridge:       ${ct_bridge}
  DNS:          ${DEFAULT_NAMESERVER}
  Cores:        ${ct_cores}
  Memory:       ${ct_memory} MB
  Swap:         ${ct_swap} MB
  Unprivileged: yes
  GPU passthru: ${gpu_line}
  TUN (VPN):    ${tun_line}"

    whiptail --title "Confirm Creation" \
        --yesno "$summary" $W_LIST_HEIGHT $W_WIDTH 3>&1 1>&2 2>&3 \
        || die "user declined"
}

# ── Execute ───────────────────────────────────────────────────────────────────

execute_create() {
    clear
    echo "Creating CT ${ct_id} (${ct_name})..."
    echo ""

    # Build net0 incrementally — include gw= only when a gateway was detected
    local net0="name=eth0,bridge=${ct_bridge},firewall=1"
    [[ -n "$ct_gateway" ]] && net0+=",gw=${ct_gateway}"
    net0+=",ip=${ct_ip}/${DEFAULT_CIDR},type=veth"

    # Build pct args — conditionally include optional flags
    local -a pct_args=(
        --arch amd64
        --hostname "$ct_name"
        --cores "$ct_cores"
        --memory "$ct_memory"
        --net0 "$net0"
        --storage "$ct_rootfs_storage"
        --rootfs "${ct_rootfs_storage}:${ct_rootfs_size}"
        --onboot 0
        --nameserver "$DEFAULT_NAMESERVER"
        --swap "$ct_swap"
        --features fuse=1,keyctl=1,nesting=1
        --unprivileged 1
        --ostype "$ct_ostype"
        --password="$ct_pw"
    )
    [[ -n "$DEFAULT_SEARCHDOMAIN" ]] && pct_args+=(--searchdomain "$DEFAULT_SEARCHDOMAIN")

    # GPU passthrough — GIDs depend on the distro's ostype
    if [[ "$ct_gpu" == true ]]; then
        local gid_card0="${GPU_GID_CARD0[$ct_ostype]}"
        local gid_render="${GPU_GID_RENDER[$ct_ostype]}"
        pct_args+=(--dev0 "/dev/dri/card0,gid=${gid_card0}")
        pct_args+=(--dev1 "/dev/dri/renderD128,gid=${gid_render}")
    fi

    pct create "$ct_id" "$ct_image" "${pct_args[@]}"

    # TUN device passthrough — append to LXC conf after creation
    if [[ "$ct_tun" == true ]]; then
        local conf_file="/etc/pve/lxc/${ct_id}.conf"
        echo "" >> "$conf_file"
        echo "lxc.cgroup2.devices.allow: c 10:200 rwm" >> "$conf_file"
        echo "lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file" >> "$conf_file"
        echo "TUN device passthrough enabled in ${conf_file}"
    fi

    echo ""
    echo "Container ${ct_id} (${ct_name}) created."
}

# ── Post-install ──────────────────────────────────────────────────────────────

# Boot the container, apply distro-specific group + startup-script setup,
# install the start hook, then shut it back down.
run_post_install() {
    echo ""
    echo "Running post-install steps..."

    pct start "$ct_id"

    # Wait for the container to become reachable via pct exec
    local tries=0
    while ! pct exec "$ct_id" -- true 2>/dev/null; do
        sleep 1
        tries=$((tries + 1))
        if (( tries > 60 )); then
            die "Container ${ct_id} did not become reachable after start"
        fi
    done

    # 1) Group memberships for /dev/dri access
    case "$ct_ostype" in
        alpine)
            pct exec "$ct_id" -- sh -c '
                addgroup -g 115 render
                addgroup abc video
                addgroup abc render
            '
            ;;
        archlinux|debian|fedora|ubuntu)
            pct exec "$ct_id" -- sh -c '
                usermod -aG video abc
                usermod -aG render abc
            '
            ;;
    esac

    # 2) Apply timezone. KDE's GUI timezone applet fails inside the container,
    #    so set it from the host before first user-visible boot. Mechanism varies:
    #    - Alpine:                /etc/timezone
    #    - Arch:                  /etc/localtime symlink
    #    - Debian/Fedora/Ubuntu:  symlink + /etc/timezone (works without systemd,
    #                             which the linuxserver/s6 image doesn't run)
    case "$ct_ostype" in
        alpine)
            pct exec "$ct_id" -- sh -c "echo '$ct_timezone' > /etc/timezone"
            ;;
        archlinux)
            pct exec "$ct_id" -- ln -sf "/usr/share/zoneinfo/$ct_timezone" /etc/localtime
            ;;
        debian|fedora|ubuntu)
            pct exec "$ct_id" -- sh -c "
                ln -sf '/usr/share/zoneinfo/$ct_timezone' /etc/localtime
                echo '$ct_timezone' > /etc/timezone
            "
            ;;
    esac

    # 3) Install /custom-cont-init.d/10-startup — run by the s6-overlay init
    #    on every container boot, as root, before services come up. The Alpine
    #    image also needs an /run/nginx pid placeholder; the others don't.
    local script_tmp conf_file
    script_tmp=$(mktemp)
    conf_file="/etc/pve/lxc/${ct_id}.conf"

    if [[ "$ct_ostype" == "alpine" ]]; then
        cat > "$script_tmp" <<'EOF'
#!/bin/sh
mkdir -p /dev/shm
mount -t tmpfs -o size=1G tmpfs /dev/shm
chmod 1777 /dev/shm
mkdir -p /run/nginx
touch /run/nginx/nginx.pid
exit 0
EOF
    else
        cat > "$script_tmp" <<'EOF'
mkdir -p /dev/shm
mount -t tmpfs -o size=1G tmpfs /dev/shm
chmod 1777 /dev/shm
EOF
    fi

    pct exec "$ct_id" -- mkdir -p /custom-cont-init.d
    pct push "$ct_id" "$script_tmp" /custom-cont-init.d/10-startup
    pct exec "$ct_id" -- chmod +x /custom-cont-init.d/10-startup
    rm -f "$script_tmp"

    # Shut the container down so it is in a clean state for the user
    echo ""
    echo "Shutting container down..."
    pct shutdown "$ct_id" --forceStop 1 --timeout 60

    # 4) Inject runtime environment variables required by the webtop image.
    #    These must be set after shutdown so they are present from the next
    #    boot onward. If the user later swaps the passthrough device to a
    #    different /dev/dri node, DRINODE / DRI_NODE must be updated too.
    {
        echo "lxc.environment.runtime: PIXELFLUX_WAYLAND=true"
        echo "lxc.environment.runtime: DRINODE=/dev/dri/renderD128"
        echo "lxc.environment.runtime: DRI_NODE=/dev/dri/renderD128"
    } >> "$conf_file"

    echo ""
    echo "Container ${ct_id} (${ct_name}) is ready."
    echo "  Start:    pct start ${ct_id}"
    echo "  Enter:    pct enter ${ct_id}"
    echo "  Connect:  https://${ct_ip}:3001"
}

# ── Main ──────────────────────────────────────────────────────────────────────

main() {
    check_pve_version
    check_skopeo
    screen_select_tmpl_storage
    screen_select_template   # sets ct_image, ct_ostype (needed for GPU GIDs)
    screen_ct_id
    screen_hostname
    screen_timezone
    screen_bridge
    screen_ip
    screen_cores
    screen_memory
    screen_swap
    screen_select_rootfs_storage
    screen_rootfs_size
    screen_gpu_passthrough
    screen_tun_passthrough
    screen_password          # last input — right before confirm
    screen_confirm
    execute_create
    run_post_install
}

main "$@"
