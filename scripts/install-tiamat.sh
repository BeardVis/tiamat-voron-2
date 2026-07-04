#!/usr/bin/env bash
#
# install-tiamat.sh
#
# Automated host setup for the Tiamat Voron 2.4 CoreXY build
# (BTT CB1 / Manta M8P, Armbian, CAN bus, Klipper via KIAUH, Cartographer probe).
#
# Expected to live at <repo>/scripts/install-tiamat.sh, with tracked
# Klipper/Moonraker/Mainsail config at <repo>/config — that folder gets
# symlinked into ~/printer_data/config so config changes are git changes.
#
# Design notes:
#   - Idempotent: every phase checks a state marker before acting, so this
#     script is safe to re-run after a failure, reboot, or partial run.
#   - KIAUH itself is NOT driven programmatically. It's an interactive TUI
#     with no stable non-interactive interface, and its menu structure
#     changes across releases. Scripting around it with `expect` would be
#     fragile and could silently make the wrong selection on a future
#     KIAUH update. Instead, this script prepares everything KIAUH needs,
#     pauses for you to run it once by hand, then continues once
#     Klipper/Moonraker are detected on disk.
#
# Usage:
#   ./install-tiamat.sh --hostname tiamat
#   ./install-tiamat.sh --status          # show phase progress
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Config / defaults (override via flags)
# ---------------------------------------------------------------------------
HOSTNAME_NEW="tiamat"
CAN_BITRATE=1000000
DO_STATUS=false

# Repo layout: this script lives at <repo>/scripts/install-tiamat.sh, and
# printer config lives at <repo>/config. Resolved relative to the script's
# own location (via symlink-safe readlink) so it works regardless of cwd.
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "${SCRIPT_PATH}")"
REPO_DIR="$(dirname "${SCRIPT_DIR}")"
CONFIG_SRC_DIR="${REPO_DIR}/config"

STATE_DIR="${HOME}/.tiamat-setup"
LOG_FILE="${STATE_DIR}/install.log"
KLIPPER_DIR="${HOME}/klipper"
KLIPPY_ENV="${HOME}/klippy-env"
KIAUH_DIR="${HOME}/kiauh"
CARTOGRAPHER_FW_DIR="${HOME}/cartographer_firmware"
PRINTER_CONFIG_DIR="${HOME}/printer_data/config"

mkdir -p "${STATE_DIR}"

# ---------------------------------------------------------------------------
# Logging / helpers
# ---------------------------------------------------------------------------
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "${LOG_FILE}"; }
warn() { log "WARN: $*"; }
die()  { log "ERROR: $*"; exit 1; }

phase_done() { [[ -f "${STATE_DIR}/${1}.done" ]]; }
mark_done()  { touch "${STATE_DIR}/${1}.done"; log "Phase '${1}' complete."; }

require_not_root() {
    [[ "${EUID}" -ne 0 ]] || die "Run this as your normal user (it calls sudo itself), not as root."
}

# ---------------------------------------------------------------------------
# Phase: hostname
# ---------------------------------------------------------------------------
phase_hostname() {
    local phase="hostname"
    phase_done "${phase}" && { log "Skipping ${phase} (already done)."; return; }

    local current
    current="$(cat /etc/hostname)"
    if [[ "${current}" == "${HOSTNAME_NEW}" ]]; then
        log "Hostname already set to ${HOSTNAME_NEW}."
    else
        log "Setting hostname: ${current} -> ${HOSTNAME_NEW}"
        sudo hostnamectl set-hostname "${HOSTNAME_NEW}"
        sudo sed -i "s/\b${current}\b/${HOSTNAME_NEW}/g" /etc/hosts
    fi
    mark_done "${phase}"
}

# ---------------------------------------------------------------------------
# Phase: CAN0 systemd unit
# ---------------------------------------------------------------------------
phase_can0() {
    local phase="can0"
    phase_done "${phase}" && { log "Skipping ${phase} (already done)."; return; }

    local unit=/etc/systemd/system/can0.service
    log "Writing ${unit}"
    sudo tee "${unit}" >/dev/null <<EOF
[Unit]
Description=CAN0 Interface Initialization
Wants=sys-subsystem-net-devices-can0.device
After=sys-subsystem-net-devices-can0.device

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=/sbin/ip link set can0 type can bitrate ${CAN_BITRATE}
ExecStartPre=/sbin/ip link set can0 txqueuelen 1024
ExecStart=/sbin/ip link set can0 up
ExecStop=/sbin/ip link set can0 down

[Install]
WantedBy=multi-user.target
EOF

    sudo systemctl daemon-reload
    sudo systemctl enable can0.service
    sudo systemctl restart can0.service

    if ip link show can0 2>/dev/null | grep -q 'UP'; then
        log "can0 is UP."
    else
        warn "can0 does not report UP yet. If the toolhead isn't powered/wired, this is expected until it is."
    fi

    mark_done "${phase}"
}

# ---------------------------------------------------------------------------
# Phase: base system dependencies (git + numpy build deps up front,
# so the later numpy workaround phase has nothing left to install)
# ---------------------------------------------------------------------------
phase_system_deps() {
    local phase="system-deps"
    phase_done "${phase}" && { log "Skipping ${phase} (already done)."; return; }

    log "Updating package list and installing base dependencies..."
    sudo apt update
    sudo apt install -y git python3-numpy python3-matplotlib libopenblas-dev

    mark_done "${phase}"
}

# ---------------------------------------------------------------------------
# Phase: clone KIAUH, then pause for the manual/interactive install
# ---------------------------------------------------------------------------
phase_kiauh_clone() {
    local phase="kiauh-clone"
    phase_done "${phase}" && { log "Skipping ${phase} (already done)."; return; }

    if [[ -d "${KIAUH_DIR}" ]]; then
        log "KIAUH already cloned at ${KIAUH_DIR}."
    else
        log "Cloning KIAUH..."
        git clone https://github.com/dw-0/kiauh.git "${KIAUH_DIR}"
    fi

    mark_done "${phase}"
}

phase_kiauh_manual_gate() {
    local phase="kiauh-manual-install"
    phase_done "${phase}" && { log "Skipping ${phase} (already done)."; return; }

    if [[ -d "${KLIPPER_DIR}" && -d "${KLIPPY_ENV}" ]]; then
        log "Klipper and klippy-env already present — treating manual KIAUH install as complete."
        mark_done "${phase}"
        return
    fi

    cat <<'EOP'

=====================================================================
 MANUAL STEP REQUIRED — run KIAUH interactively now
=====================================================================
Run:
    ~/kiauh/kiauh.sh

In the menu, install (in this order):
    1) Klipper        - 1 instance
    2) Moonraker
    3) Mainsail        (accept the recommended Mainsail config)
    4) TMC Autotune extension

Once done, exit KIAUH and re-run this script to continue automatically
with the numpy workaround and Cartographer plugin install.
=====================================================================

EOP
    exit 0
}

# ---------------------------------------------------------------------------
# Step: archive stray KIAUH-generated files out of printer_data/config
#
# Not a tracked phase (no .done marker) — it's cheap and self-limiting:
# once everything present is one of our symlinks, there's nothing left to
# move, so it's safe to run on every invocation (including after a future
# KIAUH update regenerates some default file). Nothing is deleted, only
# moved aside, so it's recoverable if something unexpected gets swept up.
#
# moonraker.secrets is deliberately never archived: it holds live
# credentials, isn't tracked in the repo, and has no replacement to
# symlink in — sweeping it away would break moonraker.conf's reference
# to it.
#
# mainsail.cfg is also preserved: it's the recommended Mainsail config
# KIAUH offers to generate during install, not disposable scaffolding —
# it lives in printer_data/config as a real file unless you choose to
# fork it into the repo yourself.
# ---------------------------------------------------------------------------
clean_stray_printer_config_files() {
    [[ -d "${PRINTER_CONFIG_DIR}" ]] || return 0

    local preserve=("moonraker.secrets" "mainsail.cfg")
    local stray=()
    local f name skip_it

    while IFS= read -r -d '' f; do
        name="$(basename "${f}")"
        skip_it=false
        for p in "${preserve[@]}"; do
            [[ "${name}" == "${p}" ]] && { skip_it=true; break; }
        done
        ${skip_it} || stray+=("${f}")
    done < <(find "${PRINTER_CONFIG_DIR}" -mindepth 1 -maxdepth 1 -not -type l -print0)

    [[ ${#stray[@]} -gt 0 ]] || { log "No stray KIAUH-generated files in ${PRINTER_CONFIG_DIR}."; return 0; }

    local backup_dir="${PRINTER_CONFIG_DIR}.kiauh-backup-$(date +%Y%m%d%H%M%S)"
    mkdir -p "${backup_dir}"
    log "Archiving ${#stray[@]} stray item(s) from ${PRINTER_CONFIG_DIR} -> ${backup_dir} (nothing deleted):"
    for f in "${stray[@]}"; do
        log "  - $(basename "${f}")"
        mv "${f}" "${backup_dir}/"
    done
}

# ---------------------------------------------------------------------------
# Phase: symlink repo /config into ~/printer_data/config
#
# Klipper/Moonraker/Mainsail configs are tracked in git, in <repo>/config,
# and linked into place rather than copied — so edits made in place are
# edits to the repo, and `git status` in the repo reflects live config
# drift. Any regular file KIAUH drops in printer_data/config (its default
# printer.cfg etc.) is backed up once rather than clobbered silently.
# ---------------------------------------------------------------------------
phase_symlink_configs() {
    local phase="symlink-configs"
    phase_done "${phase}" && { log "Skipping ${phase} (already done)."; return; }
    [[ -d "${CONFIG_SRC_DIR}" ]] || die "Config source dir not found: ${CONFIG_SRC_DIR} (expected <repo>/config next to <repo>/scripts)"

    mkdir -p "${PRINTER_CONFIG_DIR}"
    log "Symlinking config files from ${CONFIG_SRC_DIR} into ${PRINTER_CONFIG_DIR}..."

    while IFS= read -r -d '' src; do
        local rel="${src#"${CONFIG_SRC_DIR}"/}"
        local dest="${PRINTER_CONFIG_DIR}/${rel}"
        mkdir -p "$(dirname "${dest}")"

        if [[ -L "${dest}" ]]; then
            if [[ "$(readlink -f "${dest}")" == "$(readlink -f "${src}")" ]]; then
                continue
            fi
            log "Re-pointing existing symlink: ${dest}"
            rm "${dest}"
        elif [[ -e "${dest}" ]]; then
            local backup="${dest}.orig-$(date +%Y%m%d%H%M%S)"
            warn "Existing non-symlink file at ${dest} — backing up to ${backup}"
            mv "${dest}" "${backup}"
        fi

        ln -s "${src}" "${dest}"
        log "Linked ${dest} -> ${src}"
    done < <(find "${CONFIG_SRC_DIR}" -type f -print0)

    mark_done "${phase}"
}

# ---------------------------------------------------------------------------
# Phase: numpy workaround for the Cartographer plugin build
# (see https://github.com/Cartographer3D/cartographer-klipper/issues/260)
# ---------------------------------------------------------------------------
phase_numpy_workaround() {
    local phase="numpy-workaround"
    phase_done "${phase}" && { log "Skipping ${phase} (already done)."; return; }
    [[ -x "${KLIPPY_ENV}/bin/pip" ]] || die "klippy-env not found at ${KLIPPY_ENV} — run the KIAUH Klipper install first."

    log "Pinning numpy inside klippy-env..."
    "${KLIPPY_ENV}/bin/pip" install numpy

    mark_done "${phase}"
}

# ---------------------------------------------------------------------------
# Phase: Cartographer plugin + firmware repo
#
# NOTE: your draft references Cartographer3D/cartographer-klipper (the old
# plugin repo, source of the numpy issue). Current official docs install a
# different, actively maintained repo: cartographer3d-plugin, via its own
# installer script. Using that one here — flagging in case you specifically
# wanted the legacy plugin.
# ---------------------------------------------------------------------------
phase_cartographer() {
    local phase="cartographer"
    phase_done "${phase}" && { log "Skipping ${phase} (already done)."; return; }
    [[ -d "${KLIPPER_DIR}" ]] || die "~/klipper not found — run the KIAUH Klipper install first."

    log "Installing Cartographer Klipper plugin (cartographer3d-plugin)..."
    curl -s -L https://raw.githubusercontent.com/Cartographer3D/cartographer3d-plugin/refs/heads/main/scripts/install.sh \
        | bash -s -- --klipper "${KLIPPER_DIR}" --klippy-env "${KLIPPY_ENV}"

    if [[ -d "${CARTOGRAPHER_FW_DIR}" ]]; then
        log "Cartographer firmware repo already cloned."
    else
        log "Cloning Cartographer firmware repo..."
        git clone https://github.com/Cartographer3D/cartographer_firmware.git "${CARTOGRAPHER_FW_DIR}"
    fi

    cat <<'EOP'

NOTE: moonraker.conf is symlinked from the repo's /config folder, so add
the [update_manager cartographer_plugin] and [update_manager Cartographer
Firmware] entries directly in the repo file and commit them — no need to
template them here.

Still deliberately NOT auto-generated: [mcu cartographer] / [cartographer]
/ [bed_mesh] sections in printer.cfg. These need your specific offsets
and CAN UUID — add them to the repo's printer.cfg by hand per
https://docs.cartographer3d.com

EOP

    mark_done "${phase}"
}

# ---------------------------------------------------------------------------
# Status / arg parsing / main
# ---------------------------------------------------------------------------
print_status() {
    echo "Tiamat setup phase status (${STATE_DIR}):"
    for p in hostname can0 system-deps kiauh-clone kiauh-manual-install symlink-configs numpy-workaround cartographer; do
        if phase_done "${p}"; then
            echo "  [x] ${p}"
        else
            echo "  [ ] ${p}"
        fi
    done
}

usage() {
    cat <<EOF
Usage: $0 [options]
  (run from <repo>/scripts/; expects <repo>/config to exist)
  --hostname NAME       Hostname to set (default: ${HOSTNAME_NEW})
  --status                Print phase completion status and exit
  -h, --help              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --hostname) HOSTNAME_NEW="$2"; shift 2 ;;
        --status) DO_STATUS=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
done

require_not_root

if ${DO_STATUS}; then
    print_status
    exit 0
fi

log "=== Tiamat host setup starting ==="
phase_hostname
phase_can0
phase_system_deps
phase_kiauh_clone
phase_kiauh_manual_gate
clean_stray_printer_config_files
phase_symlink_configs
phase_numpy_workaround
phase_cartographer
log "=== All automated phases complete ==="
print_status