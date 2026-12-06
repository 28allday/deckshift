#!/bin/bash
# ==============================================================================
# DeckShift - Steam Deck Mode for Linux + Hyprland
#
# Forked from Super-Shift-S-Omarchy-Deck-Mode (v12.27) → renamed Omarchy Deck →
# renamed DeckShift. Targets Omarchy (Arch + Hyprland + greetd or SDDM). Extended with:
#   - NVIDIA GSP-aware driver branch selection (legacy 580xx for Pascal/Maxwell)
#   - omarchy-pkg-add idempotent package installs
#   - Optional Xbox Bluetooth controller support (xpadneo-dkms)
#   - Intel GPU support (Iris Xe / Arc / iGPU)
#   - Gaming Mode control panel as an omarchy-shell (Quickshell) plugin
#
# Omarchy 4 note: Hyprland now runs on Omarchy's Lua config provider — the
# *.conf files under ~/.config/hypr (bindings.conf, autostart.conf, ...) are
# NOT read any more. Keybind and autostart wiring below prefers the .lua
# override files when present and falls back to the legacy .conf files on
# pre-4 installs.
#
# This script transforms an Omarchy (Arch Linux + Hyprland) desktop into a
# dual-mode system: Desktop Mode (Hyprland) and Gaming Mode (Steam Big Picture
# inside Gamescope — the same compositor the Steam Deck uses).
#
# It handles everything needed for this transformation:
#   - Installing all Steam/gaming dependencies and GPU drivers
#   - Configuring NVIDIA DRM modeset (Omarchy modprobe + mkinitcpio)
#   - Setting up session switching between Hyprland and Gamescope via the
#     display manager (greetd on Omarchy 4.6+, SDDM before)
#   - Creating keybinds (Super+Shift+S to enter, Super+Shift+R to exit)
#   - Configuring NetworkManager handoff (iwd <-> NM) for Steam network access
#   - Setting up performance tuning (CPU governor, GPU power, kernel sysctl)
#   - Auto-mounting external drives with Steam libraries
#   - Configuring permissions (polkit, sudoers, udev) so it all works
#     without password prompts during gameplay
#
# The script is idempotent — running it again skips steps that are already done.
# ==============================================================================

set -Euo pipefail
# -E: ERR traps are inherited by functions, command substitutions, and subshells
# -u: Treat unset variables as errors (catches typos in variable names)
# -o pipefail: A pipeline fails if ANY command in it fails, not just the last one

DECKSHIFT_VERSION="0.2.4"

# Plugin id for the omarchy-shell control panel. Must match the "id" in
# plugins/<id>/manifest.json — the shell keys everything (shell.json entries,
# IPC target, bar widget registry) off this string.
DECKSHIFT_PLUGIN_ID="nosignal.deckshift"

# Resolve the directory this script lives in so we can find sibling files like
# plugins/nosignal.deckshift/ when the installer is run from the cloned repo.
SCRIPT_DIR=$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" &>/dev/null && pwd)

# Load configuration from /etc/gaming-mode.conf (system-wide) or
# ~/.gaming-mode.conf (user override). This lets users disable performance
# tuning by setting PERFORMANCE_MODE=disabled without editing the script.
CONFIG_FILE="/etc/gaming-mode.conf"
[[ -f "$HOME/.gaming-mode.conf" ]] && CONFIG_FILE="$HOME/.gaming-mode.conf"
source "$CONFIG_FILE" 2>/dev/null || true
: "${PERFORMANCE_MODE:=enabled}"

# Flags that track whether the user needs to reboot or re-login after setup.
# Various steps set these to 1 when they make changes that only take effect
# after a session restart (e.g. adding user groups, changing kernel params).
NEEDS_RELOGIN=0
NEEDS_REBOOT=0

# Logging helpers — consistent prefix makes it easy to spot installer output
# in a busy terminal. err() goes to stderr so it can be captured separately.
info(){ echo "[*] $*"; }
warn(){ echo "[!] $*"; }
err(){ echo "[!] $*" >&2; }

# Fatal error handler — logs to the system journal (journalctl -t gaming-mode)
# so failures can be diagnosed even after the terminal is closed.
die() {
  local msg="$1"; local code="${2:-1}"
  echo "FATAL: $msg" >&2
  logger -t gaming-mode "Installation failed: $msg"
  exit "$code"
}

# AUR helpers (yay, paru) can break after a major system update if their
# own dependencies change. This checks whether the helper actually runs,
# not just whether the binary exists on disk.
check_aur_helper_functional() {
  local helper="$1"
  if $helper --version &>/dev/null; then
    return 0
  else
    return 1
  fi
}

# If yay is broken (common after Go or glibc updates), this rebuilds it
# from scratch by cloning the AUR package and running makepkg. This avoids
# a chicken-and-egg problem where you need an AUR helper to install an
# AUR helper.
rebuild_yay() {
  info "Attempting to rebuild yay..."
  local tmp_dir
  tmp_dir=$(mktemp -d)
  pushd "$tmp_dir" >/dev/null || return 1
  if git clone https://aur.archlinux.org/yay.git && cd yay && makepkg -si --noconfirm; then
    popd >/dev/null || true
    rm -rf "$tmp_dir"
    info "yay rebuilt successfully"
    return 0
  else
    popd >/dev/null || true
    rm -rf "$tmp_dir"
    err "Failed to rebuild yay"
    return 1
  fi
}

# Sanity check — make sure we're actually running on an Omarchy system.
# pacman = Arch Linux, hyprctl = Hyprland compositor, ~/.config/hypr = config dir.
# If any of these are missing, the script can't do its job.
validate_environment() {
  command -v pacman  >/dev/null || die "pacman required"
  command -v hyprctl >/dev/null || die "hyprctl required"
  [ -d "$HOME/.config/hypr" ] || die "Hyprland config directory not found (~/.config/hypr)"
}

# Quick check if a pacman package is installed. Used throughout the script
# to avoid reinstalling things that are already present.
check_package() { pacman -Qi "$1" &>/dev/null; }

# Group membership: `id -nG USER` reads /etc/group, so it is correct right
# after usermod. Bare `id -nG` / `groups` is this login session and stays
# stale until logout.
user_in_group_db() {
  local user="${1:-$USER}"
  local grp="$2"
  id -nG "$user" 2>/dev/null | grep -qw "$grp"
}

user_in_group_session() {
  id -nG 2>/dev/null | grep -qw "$1"
}

# Distinguishes AMD integrated GPUs (iGPUs/APUs) from discrete AMD GPUs (dGPUs).
# This matters because Gaming Mode needs to target the RIGHT GPU — if you have
# both an AMD APU and an NVIDIA dGPU, we want to use the NVIDIA card for gaming,
# not the low-power APU that's driving your laptop display.
#
# It works by reading the PCI device info and matching against known AMD APU
# codenames (Phoenix, Rembrandt, Van Gogh, etc.). If the name matches an APU
# pattern, it returns 0 (true = this IS an iGPU). If it matches a discrete
# GPU pattern (Navi, RX, Vega 56/64), it returns 1 (false = this is a dGPU).
is_amd_igpu_card() {
  local card_path="$1"
  local device_path="$card_path/device"
  local pci_slot=""
  [[ -L "$device_path" ]] && pci_slot=$(basename "$(readlink -f "$device_path")")
  [[ -z "$pci_slot" ]] && return 1
  local device_info=$(/usr/bin/lspci -s "$pci_slot" 2>/dev/null)
  if echo "$device_info" | grep -iqE 'renoir|cezanne|barcelo|rembrandt|phoenix|raphael|lucienne|picasso|raven|vega.*mobile|vega.*integrated|radeon.*graphics|yellow.*carp|green.*sardine|cyan.*skillfish|vangogh|van gogh|mendocino|hawk.*point|strix.*point|strix.*halo|krackan|sarlak'; then
    return 0
  fi
  if echo "$device_info" | grep -iqE 'radeon rx|navi [0-9]|navi[0-9]|vega 56|vega 64|radeon vii|radeon pro|firepro|polaris|ellesmere|baffin|lexa|radeon [0-9]{3,4}[^0-9]'; then
    return 1
  fi
  return 1
}

# Intel-only GPU detection — Gaming Mode doesn't support Intel GPUs because
# Gamescope (the compositor) doesn't work well with Intel graphics.
# However, many laptops have Intel iGPU + NVIDIA/AMD dGPU — those are fine
# because we use the discrete GPU for gaming. This function only blocks
# systems where Intel is the ONLY GPU available.
check_intel_only() {
  # Returns 0 (true) if system has Intel GPU but NO AMD/NVIDIA GPU
  # Returns 1 (false) if system has AMD/NVIDIA (Intel iGPU + dGPU is OK)
  local card_name driver driver_link
  local has_intel=false
  local has_amd_nvidia=false

  for card_path in /sys/class/drm/card[0-9]*; do
    card_name=$(basename "$card_path")
    [[ "$card_name" == render* ]] && continue
    driver_link="$card_path/device/driver"
    [[ -L "$driver_link" ]] || continue
    driver=$(basename "$(readlink "$driver_link")")

    case "$driver" in
      i915|xe)
        has_intel=true
        ;;
      nvidia|amdgpu)
        has_amd_nvidia=true
        ;;
    esac
  done

  # Block only if Intel exists and no AMD/NVIDIA exists
  if $has_intel && ! $has_amd_nvidia; then
    return 0  # Intel-only, block it
  fi
  return 1  # Has AMD/NVIDIA (or no Intel), allow it
}

# Finds which monitors are physically connected to the discrete GPU.
# Gaming Mode needs to know which display output to use (e.g. HDMI-1, DP-2)
# and what resolution/refresh rate it supports.
#
# It scans /sys/class/drm/ for GPU cards, identifies the discrete GPU by its
# driver (nvidia or amdgpu), then checks each connector (HDMI, DP, etc.) to
# see if a monitor is plugged in. Resolution and refresh rate are read from
# the EDID data that the monitor reports to the system.
#
# Uses bash nameref variables (_monitors, _dgpu_card, _dgpu_type) so the
# caller gets the results without needing subshells or global variables.
detect_dgpu_monitors() {
  local -n _monitors=$1
  local -n _dgpu_card=$2
  local -n _dgpu_type=$3
  _monitors=()
  _dgpu_card=""
  _dgpu_type=""

  local lspci_output
  lspci_output=$(/usr/bin/lspci 2>/dev/null)
  if echo "$lspci_output" | grep -qi nvidia; then
    _dgpu_type="NVIDIA"
  elif echo "$lspci_output" | grep -iqE 'radeon rx|navi|vega 56|vega 64|radeon vii|radeon pro'; then
    _dgpu_type="AMD dGPU"
  fi

  # Two-pass: prefer a real dGPU (NVIDIA or AMD discrete). On systems with
  # only Intel — iGPU or Arc dGPU — fall back to i915/xe in the second pass.
  local pass
  for pass in dgpu intel; do
    for card_path in /sys/class/drm/card[0-9]*; do
      local card_name=$(basename "$card_path")
      [[ "$card_name" == render* ]] && continue
      local driver_link="$card_path/device/driver"
      [[ -L "$driver_link" ]] || continue
      local driver=$(basename "$(readlink "$driver_link")")
      local is_target=false

      if [[ "$pass" == "dgpu" ]]; then
        case "$driver" in
          nvidia)
            is_target=true
            [[ -z "$_dgpu_type" ]] && _dgpu_type="NVIDIA"
            ;;
          amdgpu)
            if ! is_amd_igpu_card "$card_path"; then
              is_target=true
              [[ -z "$_dgpu_type" ]] && _dgpu_type="AMD dGPU"
            fi
            ;;
        esac
      else
        # Intel pass — only used if first pass found nothing
        case "$driver" in
          i915|xe)
            is_target=true
            [[ -z "$_dgpu_type" ]] && _dgpu_type="Intel"
            ;;
        esac
      fi

      if $is_target; then
        _dgpu_card="$card_name"
        for connector in "$card_path"/"$card_name"-*/status; do
          [[ -f "$connector" ]] || continue
          local conn_dir=$(dirname "$connector")
          local conn_name=$(basename "$conn_dir")
          conn_name=${conn_name#card*-}
          [[ "$conn_name" == Writeback* ]] && continue
          local status=$(cat "$connector" 2>/dev/null)
          if [[ "$status" == "connected" ]]; then
            local resolution=""
            local mode_file="$conn_dir/modes"
            [[ -f "$mode_file" ]] && [[ -s "$mode_file" ]] && resolution=$(head -1 "$mode_file" 2>/dev/null)
            _monitors+=("$conn_name|$resolution")
          fi
        done
        break 2
      fi
    done
  done
}

# NVIDIA GPUs need DRM KMS (modeset) so Wayland compositors like Gamescope
# can take over the display. Omarchy enables this the same way on any
# bootloader: a modprobe option plus nvidia modules in the initramfs
# (see /usr/share/omarchy/install/hardware/nvidia.sh). A kernel cmdline
# nvidia-drm.modeset=1 also counts if the user set it on Limine, GRUB, or
# systemd-boot.
nvidia_modeset_is_enabled() {
  local modeset
  if [[ -r /sys/module/nvidia_drm/parameters/modeset ]]; then
    modeset=$(< /sys/module/nvidia_drm/parameters/modeset)
    [[ "$modeset" == [Yy1]* ]] && return 0
  fi
  if grep -rqsE '^[[:space:]]*options[[:space:]]+nvidia_drm[[:space:]].*modeset=1' /etc/modprobe.d 2>/dev/null; then
    return 0
  fi
  grep -qE "nvidia[-_]drm\.modeset=1" /proc/cmdline 2>/dev/null
}

# /boot is often 0700 on Omarchy (ESP), so tests under /boot use sudo.
# Limine is checked first because it is Omarchy's default, but GRUB and
# systemd-boot are valid if the user replaced it.
detect_bootloader() {
  if [[ -f /etc/default/limine ]] || [[ -d /etc/limine-entry-tool.d ]] \
    || sudo test -f /boot/limine.conf || sudo test -f /boot/limine/limine.conf; then
    echo limine
  elif sudo test -d /boot/loader/entries; then
    echo systemd-boot
  elif [[ -f /etc/default/grub ]]; then
    echo grub
  else
    echo unknown
  fi
}

check_nvidia_kernel_params() {
  local lspci_output
  lspci_output=$(/usr/bin/lspci 2>/dev/null)
  if ! echo "$lspci_output" | grep -qi nvidia; then
    return 0
  fi

  echo ""
  echo "================================================================"
  echo "  NVIDIA DRM MODESET CHECK"
  echo "================================================================"
  echo ""

  if nvidia_modeset_is_enabled; then
    info "NVIDIA DRM modeset is already enabled"
    return 0
  fi

  warn "NVIDIA DRM modeset is NOT SET - required for Gaming Mode!"
  echo ""

  local bootloader
  bootloader=$(detect_bootloader)
  info "Detected bootloader: $bootloader"
  echo ""
  echo "  Omarchy enables this via /etc/modprobe.d/nvidia.conf and"
  echo "  /etc/mkinitcpio.conf.d/nvidia.conf (works with any bootloader)."
  echo ""
  read -p "Enable NVIDIA DRM modeset (modprobe + mkinitcpio)? [Y/n]: " -n 1 -r
  echo
  if [[ ! $REPLY =~ ^[Nn]$ ]]; then
    configure_omarchy_nvidia_modeset "$bootloader"
  else
    warn "Skipping - you'll need to enable NVIDIA DRM modeset manually"
    show_manual_nvidia_instructions
  fi
}

# Writes the same two files as Omarchy's nvidia.sh, then rebuilds the
# initramfs. Limine/UKI uses limine-mkinitcpio; GRUB, systemd-boot, and
# unknown fall back to mkinitcpio -P. Does not edit bootloader cmdline.
configure_omarchy_nvidia_modeset() {
  local bootloader="$1"
  local modprobe_file="/etc/modprobe.d/nvidia.conf"
  local mkinit_file="/etc/mkinitcpio.conf.d/nvidia.conf"

  sudo mkdir -p /etc/modprobe.d /etc/mkinitcpio.conf.d || {
    err "Failed to create NVIDIA config directories"
    show_manual_nvidia_instructions
    return 1
  }

  if [[ -f "$modprobe_file" ]] && grep -qE '^[[:space:]]*options[[:space:]]+nvidia_drm[[:space:]].*modeset=1' "$modprobe_file"; then
    info "$modprobe_file already has modeset=1"
  elif [[ -f "$modprobe_file" ]]; then
    info "Appending modeset=1 to $modprobe_file..."
    printf '%s\n' 'options nvidia_drm modeset=1' | sudo tee -a "$modprobe_file" >/dev/null || {
      err "Failed to update $modprobe_file"
      show_manual_nvidia_instructions
      return 1
    }
  else
    info "Writing $modprobe_file..."
    printf '%s\n' 'options nvidia_drm modeset=1' | sudo tee "$modprobe_file" >/dev/null || {
      err "Failed to write $modprobe_file"
      show_manual_nvidia_instructions
      return 1
    }
  fi

  if [[ -f "$mkinit_file" ]] && grep -q 'nvidia_drm' "$mkinit_file"; then
    info "$mkinit_file already loads nvidia_drm"
  elif [[ -f "$mkinit_file" ]]; then
    info "Appending nvidia modules to $mkinit_file..."
    printf '%s\n' 'MODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)' | sudo tee -a "$mkinit_file" >/dev/null || {
      err "Failed to update $mkinit_file"
      show_manual_nvidia_instructions
      return 1
    }
  else
    info "Writing $mkinit_file..."
    printf '%s\n' 'MODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)' | sudo tee "$mkinit_file" >/dev/null || {
      err "Failed to write $mkinit_file"
      show_manual_nvidia_instructions
      return 1
    }
  fi

  if [[ "$bootloader" == "limine" ]] && command -v limine-mkinitcpio >/dev/null 2>&1; then
    info "Rebuilding initramfs with limine-mkinitcpio..."
    sudo limine-mkinitcpio || {
      err "limine-mkinitcpio failed"
      show_manual_nvidia_instructions
      return 1
    }
  else
    info "Rebuilding initramfs with mkinitcpio -P..."
    sudo mkinitcpio -P || {
      err "mkinitcpio -P failed"
      show_manual_nvidia_instructions
      return 1
    }
  fi

  info "NVIDIA DRM modeset configured — reboot required"
  echo ""
  echo "  ✓ /etc/modprobe.d/nvidia.conf"
  echo "  ✓ /etc/mkinitcpio.conf.d/nvidia.conf"
  echo "  ✓ initramfs rebuilt ($bootloader)"
  echo ""
  NEEDS_REBOOT=1
}

show_manual_nvidia_instructions() {
  cat <<'MSG'
  Manual configuration required:
    /etc/modprobe.d/nvidia.conf:
      options nvidia_drm modeset=1
    /etc/mkinitcpio.conf.d/nvidia.conf:
      MODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)
    Then rebuild: limine-mkinitcpio  (Limine/UKI)
                 mkinitcpio -P      (GRUB, systemd-boot, or other)

  A kernel cmdline nvidia-drm.modeset=1 on Limine, GRUB, or systemd-boot
  is also sufficient if you already set it that way.
MSG
  warn "Gaming Mode may not work correctly without NVIDIA DRM modeset"
}

# Sets NVIDIA-specific environment variables needed for Gamescope to work
# properly with NVIDIA GPUs. These tell the system to use the NVIDIA DRM
# backend for GBM (Generic Buffer Management), which is how Wayland
# compositors allocate GPU memory for rendering.
#
# GBM_BACKEND=nvidia-drm         — Use NVIDIA's DRM backend for buffer allocation
# __GLX_VENDOR_LIBRARY_NAME=nvidia — Use NVIDIA's GLX implementation
# __VK_LAYER_NV_optimus=NVIDIA_only — On Optimus laptops, force Vulkan to use NVIDIA
install_nvidia_deckmode_env() {
  local lspci_output
  lspci_output=$(/usr/bin/lspci 2>/dev/null)
  if ! echo "$lspci_output" | grep -qi nvidia; then
    info "No NVIDIA detected; skipping NVIDIA Deck-mode env."
    return 0
  fi

  local env_file="/etc/environment.d/90-nvidia-gamescope.conf"

  if [ -f "$env_file" ]; then
    info "NVIDIA gamescope env already present: $env_file"
    return 0
  fi

  info "Installing NVIDIA gamescope env (Deck-mode style)..."
  sudo mkdir -p /etc/environment.d

  sudo tee "$env_file" >/dev/null <<'EOF'
GBM_BACKEND=nvidia-drm
__GLX_VENDOR_LIBRARY_NAME=nvidia
__VK_LAYER_NV_optimus=NVIDIA_only
EOF

  info "Installed $env_file"
  NEEDS_RELOGIN=1
}

# Steam on Linux requires a LOT of dependencies — 32-bit libraries (lib32-*),
# Vulkan drivers, audio libraries, fonts, and GPU-specific drivers. This
# function checks for everything Steam needs and offers to install what's missing.
#
# It handles three categories:
#   1. Core deps — required for Steam to run at all (lib32 libs, Vulkan, audio)
#   2. GPU deps — driver packages specific to NVIDIA or AMD
#   3. Recommended — nice-to-haves like MangoHud (FPS overlay), Proton-GE, etc.
#
# The multilib repository must be enabled in pacman.conf for 32-bit packages
# to be available — Steam is a 32-bit application that needs 32-bit libraries.
check_steam_dependencies() {
  info "Checking Steam dependencies for Arch Linux..."

  info "Force refreshing package database from all mirrors..."
  sudo pacman -Syy || die "Failed to refresh package database"

  echo ""
  echo "================================================================"
  echo "  SYSTEM UPDATE RECOMMENDED"
  echo "================================================================"
  echo ""
  echo "  It's recommended to upgrade your system before installing"
  echo "  gaming dependencies to avoid package version conflicts."
  echo ""
  read -p "Upgrade system now? [Y/n]: " -n 1 -r
  echo
  if [[ ! $REPLY =~ ^[Nn]$ ]]; then
    info "Upgrading system..."
    # Omarchy blocks direct `pacman -Syu`; its updater adds snapshots and migrations.
    if command -v omarchy >/dev/null 2>&1; then
      info "If the update offers a reboot, run ./deckshift.sh again afterwards."
      omarchy update || die "Failed to upgrade system"
    else
      sudo pacman -Syu || die "Failed to upgrade system"
    fi
  fi
  echo ""

  local -a missing_deps=()
  local -a optional_deps=()

  local -a core_deps=(
    "lib32-vulkan-icd-loader"
    "vulkan-icd-loader"
    "lib32-mesa"
    "mesa"
    "lib32-glibc"
    "lib32-gcc-libs"
    "lib32-libx11"
    "lib32-libxss"
    "lib32-alsa-plugins"
    "lib32-libpulse"
    "lib32-nss"
    "lib32-libcups"
    "lib32-freetype2"
    "lib32-fontconfig"
    "lib32-libnm"
    "networkmanager"
    "gamemode"
    "lib32-gamemode"
    "ttf-liberation"
    "xdg-user-dirs"
    "kbd"
  )

  local gpu_vendor
  gpu_vendor=$(/usr/bin/lspci 2>/dev/null | grep -iE 'vga|3d|display' || echo "")

  local has_nvidia=false has_amd=false has_intel=false

  if echo "$gpu_vendor" | grep -qi nvidia; then
    has_nvidia=true
    info "Detected NVIDIA GPU"
  fi
  if echo "$gpu_vendor" | grep -iqE 'amd|radeon|advanced micro'; then
    has_amd=true
    info "Detected AMD GPU"
  fi
  if echo "$gpu_vendor" | grep -iq intel; then
    has_intel=true
    info "Detected Intel GPU"
  fi

  local -a gpu_deps=()

  if $has_nvidia; then
    # Pick modern (Turing+, GSP firmware) vs legacy 580xx (Maxwell/Pascal/Volta)
    # using Omarchy's hardware detection helpers.
    if omarchy-hw-nvidia-gsp; then
      info "NVIDIA driver branch: modern (nvidia-utils)"
      gpu_deps+=(
        "nvidia-utils"
        "nvidia-settings"
        "libva-nvidia-driver"
      )
      if ! check_package "nvidia" && ! check_package "nvidia-dkms" && ! check_package "nvidia-open-dkms"; then
        info "Note: You may need to install 'nvidia', 'nvidia-dkms', or 'nvidia-open-dkms' kernel module"
        optional_deps+=("nvidia-dkms")
      fi
    elif omarchy-hw-nvidia-without-gsp; then
      info "NVIDIA driver branch: legacy 580xx (Maxwell/Pascal/Volta)"
      gpu_deps+=(
        "nvidia-580xx-utils"
        "nvidia-settings"
        "libva-nvidia-driver"
      )
      if ! check_package "nvidia-580xx-dkms" && ! check_package "nvidia-580xx-open-dkms"; then
        info "Note: You may need to install 'nvidia-580xx-dkms' or 'nvidia-580xx-open-dkms' kernel module"
        optional_deps+=("nvidia-580xx-dkms")
      fi
    else
      info "NVIDIA detected but driver branch unrecognised; defaulting to modern (nvidia-utils)"
      gpu_deps+=(
        "nvidia-utils"
        "nvidia-settings"
        "libva-nvidia-driver"
      )
    fi
  fi

  if $has_amd; then
    gpu_deps+=(
      "vulkan-radeon"
      "libvdpau"
    )
  fi

  if $has_intel; then
    gpu_deps+=(
      "vulkan-intel"
      "intel-media-driver"
    )
  fi

  if ! $has_nvidia && ! $has_amd && ! $has_intel; then
    die "No NVIDIA/AMD/Intel GPU detected — Gaming Mode needs a supported GPU"
  fi

  gpu_deps+=(
    "vulkan-tools"
    "vulkan-mesa-layers"
  )

  local -a recommended_deps=(
    "gamescope"
    "mangohud"
    "lib32-mangohud"
    "proton-ge-custom-bin"
    "udisks2"
  )

  info "Checking core Steam dependencies..."
  for dep in "${core_deps[@]}"; do
    if ! check_package "$dep"; then
      missing_deps+=("$dep")
    fi
  done

  info "Checking GPU-specific dependencies..."
  for dep in "${gpu_deps[@]}"; do
    if ! check_package "$dep"; then
      missing_deps+=("$dep")
    fi
  done

  info "Checking recommended dependencies..."
  for dep in "${recommended_deps[@]}"; do
    if ! check_package "$dep"; then
      optional_deps+=("$dep")
    fi
  done

  # Packages can vanish from the repos between DeckShift releases — Arch
  # dropped lib32-openal, lib32-sdl2-compat and lib32-libvdpau from multilib
  # once the Steam runtime stopped needing them, and any hard-required package
  # that no longer exists turns into a fatal "target not found" on fresh
  # installs. Skip anything the repos no longer offer instead of dying.
  # (Repo packages only — AUR packages like proton-ge-custom-bin are in
  # optional_deps and never pass through this filter.)
  if ((${#missing_deps[@]})); then
    local -a available_deps=()
    for dep in "${missing_deps[@]}"; do
      if pacman -Si "$dep" &>/dev/null; then
        available_deps+=("$dep")
      else
        warn "Skipping '$dep' — not available in the package repos"
      fi
    done
    missing_deps=("${available_deps[@]}")
  fi

  echo ""
  echo "================================================================"
  echo "  STEAM DEPENDENCY CHECK RESULTS"
  echo "================================================================"
  echo ""

  if ((${#missing_deps[@]})); then
    echo "  MISSING REQUIRED PACKAGES (${#missing_deps[@]}):"
    for dep in "${missing_deps[@]}"; do
      echo "    - $dep"
    done
    echo ""

    read -p "Install missing required packages? [Y/n]: " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Nn]$ ]]; then
      info "Installing missing dependencies..."
      omarchy-pkg-add "${missing_deps[@]}" || die "Failed to install Steam dependencies"
      info "Required dependencies installed successfully"
    else
      die "Missing required Steam dependencies"
    fi
  else
    info "All required Steam dependencies are installed!"
  fi

  echo ""
  if ((${#optional_deps[@]})); then
    echo "  RECOMMENDED PACKAGES (${#optional_deps[@]}):"
    for dep in "${optional_deps[@]}"; do
      echo "    - $dep"
    done
    echo ""

    read -p "Install recommended packages? [y/N]: " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
      info "Syncing package database before installing..."
      sudo pacman -Sy || warn "Failed to sync package database"

      info "Installing recommended packages..."
      # Check which packages are available in repos vs need AUR
      local -a failed_deps=()
      local -a pacman_deps=()
      for dep in "${optional_deps[@]}"; do
        if pacman -Si "$dep" &>/dev/null; then
          pacman_deps+=("$dep")
        else
          failed_deps+=("$dep")
        fi
      done
      if ((${#pacman_deps[@]})); then
        omarchy-pkg-add "${pacman_deps[@]}" || warn "Some packages failed to install"
      fi

      # If some packages failed, try with an official Arch mirror as fallback
      if ((${#failed_deps[@]})); then
        local mirrorlist="/etc/pacman.d/mirrorlist"
        local fallback_mirror="Server = https://geo.mirror.pkgbuild.com/\$repo/os/\$arch"
        local added_fallback=false

        if ! grep -q "geo.mirror.pkgbuild.com" "$mirrorlist" 2>/dev/null; then
          info "Some packages not found in current repos. Adding official Arch mirror..."
          sudo sed -i "1i $fallback_mirror" "$mirrorlist"
          sudo pacman -Syy || warn "Failed to sync with official mirror"
          added_fallback=true
        fi

        # Retry failed packages with updated database
        local -a aur_optional=()
        local -a retry_pacman=()
        for dep in "${failed_deps[@]}"; do
          if pacman -Si "$dep" &>/dev/null; then
            retry_pacman+=("$dep")
          else
            aur_optional+=("$dep")
          fi
        done
        if ((${#retry_pacman[@]})); then
          info "Found packages in official repos: ${retry_pacman[*]}"
          omarchy-pkg-add "${retry_pacman[@]}" || warn "Some packages failed to install from official repos"
        fi

        # Remove the fallback mirror to restore original mirrorlist
        if $added_fallback; then
          sudo sed -i '/geo\.mirror\.pkgbuild\.com/d' "$mirrorlist"
          sudo pacman -Syy 2>/dev/null || true
          info "Removed fallback mirror, restored original mirrorlist"
        fi
      else
        local -a aur_optional=()
      fi

      if ((${#aur_optional[@]})); then
        echo ""
        info "The following packages are from AUR and need an AUR helper:"
        for dep in "${aur_optional[@]}"; do
          echo "    - $dep"
        done
        echo ""

        local aur_helper_available=""
        if command -v yay >/dev/null 2>&1; then
          if check_aur_helper_functional yay; then
            aur_helper_available="yay"
          else
            warn "yay is installed but broken (needs rebuild after system update)"
            read -p "Rebuild yay now? [Y/n]: " -n 1 -r
            echo
            REPLY=${REPLY:-Y}
            if [[ $REPLY =~ ^[Yy]$ ]] && rebuild_yay && check_aur_helper_functional yay; then
              aur_helper_available="yay"
            fi
          fi
        elif command -v paru >/dev/null 2>&1; then
          if check_aur_helper_functional paru; then
            aur_helper_available="paru"
          fi
        fi

        if [[ -n "$aur_helper_available" ]]; then
          read -p "Install AUR packages with $aur_helper_available? [y/N]: " -n 1 -r
          echo
          if [[ $REPLY =~ ^[Yy]$ ]]; then
            # Install AUR packages one at a time so a single failure doesn't block others
            for dep in "${aur_optional[@]}"; do
              info "Installing $dep..."
              $aur_helper_available -S --needed --noconfirm "$dep" || warn "Failed to install $dep from AUR"
            done
          fi
        else
          info "No functional AUR helper found (yay/paru). Install manually if desired."
        fi
      fi
    fi
  else
    info "All recommended packages are already installed!"
  fi

  echo ""
  echo "================================================================"

  check_steam_config

  # Bootstrap Steam via Omarchy's installer — idempotent and the canonical
  # path on AMD/Intel/NVIDIA. Handles lib32 GPU drivers + setsid gtk-launch
  # in one shot; previous homegrown gtk-launch call silently no-op'd on
  # AMD systems that lacked gtk3.
  if command -v omarchy-install-gaming-steam >/dev/null 2>&1; then
    info "Bootstrapping Steam via omarchy-install-gaming-steam..."
    omarchy-install-gaming-steam || warn "omarchy-install-gaming-steam returned non-zero"
  else
    warn "omarchy-install-gaming-steam not found — skipping Steam bootstrap"
  fi
}

# Checks that the user is in the right Linux groups for gaming:
#   - video:  Access to GPU hardware (required for rendering)
#   - input:  Access to controllers, gamepads, and keyboard input devices
#   - wheel:  Sudo/admin group, needed for NetworkManager control in gaming mode
#
# Also checks for some common performance tips like lowering vm.swappiness
# (reduces swap usage during gaming) and increasing the open file limit
# (needed for esync, a Steam/Proton feature that reduces CPU overhead).
check_steam_config() {
  info "Checking Steam configuration..."

  local missing_groups=()

  if ! user_in_group_db "$USER" video; then
    missing_groups+=("video")
  fi

  if ! user_in_group_db "$USER" input; then
    missing_groups+=("input")
  fi

  if ! user_in_group_db "$USER" wheel; then
    missing_groups+=("wheel")
  fi

  if ((${#missing_groups[@]})); then
    echo ""
    echo "================================================================"
    echo "  USER GROUP PERMISSIONS"
    echo "================================================================"
    echo ""
    echo "  Your user needs to be added to the following groups:"
    echo ""
    for group in "${missing_groups[@]}"; do
      case "$group" in
        video) echo "    - video  - Required for GPU hardware access" ;;
        input) echo "    - input  - Required for controller/gamepad support" ;;
        wheel) echo "    - wheel  - Required for NetworkManager control in gaming mode" ;;
      esac
    done
    echo ""
    echo "  NOTE: After adding groups, you MUST log out and log back in"
    echo ""
    read -p "Add user to ${missing_groups[*]} group(s)? [Y/n]: " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Nn]$ ]]; then
      local groups_to_add=$(IFS=,; echo "${missing_groups[*]}")
      info "Adding user to groups: $groups_to_add"
      if sudo usermod -aG "$groups_to_add" "$USER"; then
        info "Successfully added user to group(s): $groups_to_add"
        NEEDS_RELOGIN=1
      else
        err "Failed to add user to groups"
      fi
    fi
  else
    info "User is in video, input, and wheel groups - permissions OK"
  fi

  if [ -d "$HOME/.steam" ]; then
    info "Steam directory found at ~/.steam"
  fi

  if [ -d "$HOME/.local/share/Steam" ]; then
    info "Steam data directory found at ~/.local/share/Steam"
  fi

  if [ -f /proc/sys/vm/swappiness ]; then
    local swappiness
    swappiness=$(cat /proc/sys/vm/swappiness)
    if [ "$swappiness" -gt 10 ]; then
      info "Tip: Consider lowering vm.swappiness to 10 for better gaming performance"
    fi
  fi

  local max_files
  max_files=$(ulimit -n 2>/dev/null || echo "0")
  if [ "$max_files" -lt 524288 ]; then
    info "Tip: Increase open file limit for esync support"
  fi
}

# Sets up the permissions needed for Gaming Mode to tune system performance
# WITHOUT requiring a password prompt. This creates three things:
#
# 1. UDEV RULES — Make CPU governor and GPU performance files writable by
#    regular users. Normally these sysfs files are root-only, but udev rules
#    can relax permissions when the devices are detected at boot.
#
# 2. SUDOERS RULES — Allow members of the "video" group to run specific
#    nvidia-smi (persistence mode, power limit) and powerprofilesctl without
#    entering a password, with each argument pinned to the values the
#    gaming session actually passes.
#
# 3. MEMLOCK LIMITS — Increase the memory lock limit to 2GB. Games using
#    esync/fsync need to lock memory pages to avoid latency spikes.
#
# 4. PIPEWIRE CONFIG — Sets a lower audio quantum (buffer size) for reduced
#    audio latency during gaming. Lower = less delay but more CPU usage.
setup_performance_permissions() {
  local udev_rules_file="/etc/udev/rules.d/99-gaming-performance.rules"
  local sudoers_file="/etc/sudoers.d/gaming-mode-sysctl"
  local needs_setup=false

  # Rules from earlier versions ended in a bare "*", which also matches extra
  # arguments, and allowed sysctl -w. Replace them whatever is answered below:
  # declining passwordless controls must not leave the looser rules in place.
  if sudo grep -qE '/sysctl -w |nvidia-smi -p[ml] \*|powerprofilesctl set \*' "$sudoers_file" 2>/dev/null; then
    info "Replacing older performance sudoers rules with stricter ones..."
    write_performance_sudoers "$sudoers_file" || err "Could not replace $sudoers_file"
  fi

  # /etc/sudoers.d is readable only by root, so the sudoers file needs sudo to see.
  if [ ! -f "$udev_rules_file" ] || ! sudo test -f "$sudoers_file"; then
    needs_setup=true
  fi

  if [ "$needs_setup" = false ]; then
    info "Performance permissions already configured"
    return 0
  fi

  echo ""
  echo "================================================================"
  echo "  PERFORMANCE PERMISSIONS SETUP"
  echo "================================================================"
  echo ""
  echo "  To avoid sudo password prompts during gaming, we need to set"
  echo "  up permissions for CPU and GPU performance control."
  echo ""
  read -p "Set up passwordless performance controls? [Y/n]: " -n 1 -r
  echo

  if [[ $REPLY =~ ^[Nn]$ ]]; then
    info "Skipping permissions setup"
    return 0
  fi

  if [ ! -f "$udev_rules_file" ]; then
    info "Creating udev rules for CPU/GPU performance control..."

    if sudo tee "$udev_rules_file" > /dev/null <<'UDEV_RULES'
KERNEL=="cpu[0-9]*", SUBSYSTEM=="cpu", ACTION=="add", RUN+="/bin/chmod 666 /sys/devices/system/cpu/%k/cpufreq/scaling_governor"
KERNEL=="card[0-9]", SUBSYSTEM=="drm", DRIVERS=="amdgpu", ACTION=="add", RUN+="/bin/chmod 666 /sys/class/drm/%k/device/power_dpm_force_performance_level"
KERNEL=="card[0-9]", SUBSYSTEM=="drm", DRIVERS=="i915", ACTION=="add", RUN+="/bin/chmod 666 /sys/class/drm/%k/gt_boost_freq_mhz"
KERNEL=="card[0-9]", SUBSYSTEM=="drm", DRIVERS=="i915", ACTION=="add", RUN+="/bin/chmod 666 /sys/class/drm/%k/gt_min_freq_mhz"
KERNEL=="card[0-9]", SUBSYSTEM=="drm", DRIVERS=="i915", ACTION=="add", RUN+="/bin/chmod 666 /sys/class/drm/%k/gt_max_freq_mhz"
UDEV_RULES
    then
      info "Udev rules created successfully"
      sudo udevadm control --reload-rules || true
      sudo udevadm trigger --subsystem-match=cpu --subsystem-match=drm || true
    fi
  fi

  if sudo test -f "$sudoers_file"; then
    info "Performance sudoers already exist at $sudoers_file"
  else
    info "Creating sudoers rule for the performance controls..."

    if write_performance_sudoers "$sudoers_file"; then
      info "Performance sudoers created successfully"
    else
      err "Failed to create performance sudoers file"
    fi
  fi

  local memlock_file="/etc/security/limits.d/99-gaming-memlock.conf"
  if [ ! -f "$memlock_file" ]; then
    info "Creating memlock limits for gaming performance..."
    if sudo tee "$memlock_file" > /dev/null << 'MEMLOCKCONF'
* soft memlock 2147484
* hard memlock 2147484
MEMLOCKCONF
    then
      info "Memlock limits configured (2GB)"
    fi
  fi

  local pipewire_conf_dir="/etc/pipewire/pipewire.conf.d"
  local pipewire_conf="$pipewire_conf_dir/10-gaming-latency.conf"
  if [ ! -f "$pipewire_conf" ]; then
    info "Creating PipeWire low-latency audio configuration..."
    sudo mkdir -p "$pipewire_conf_dir"
    if sudo tee "$pipewire_conf" > /dev/null << 'PIPEWIRECONF'
context.properties = {
    default.clock.min-quantum = 256
}
PIPEWIRECONF
    then
      info "PipeWire gaming latency configured"
    fi
  fi

  info "Performance permissions configured"
  return 0
}

# Installs the performance sudoers rules. A broken file in /etc/sudoers.d can
# lock every user out of sudo, so the rules are checked with visudo first and
# moved into place in one step. sudo ignores names containing a dot, so the
# .new file is never read while it is being written.
write_performance_sudoers() {
  local sudoers_file="$1"
  local tmp status=0
  tmp=$(mktemp) || return 1
  cat > "$tmp" << 'SUDOERS_PERF'
# Arguments are pinned exactly: a bare "*" in sudoers also matches extra
# arguments (e.g. nvidia-smi -f <file>), which would allow writing files as root.
%video ALL=(root) NOPASSWD: /usr/bin/nvidia-smi -pm 0, /usr/bin/nvidia-smi -pm 1
%video ALL=(root) NOPASSWD: /usr/bin/nvidia-smi ^-pl [0-9]{1,4}$
%video ALL=(root) NOPASSWD: /usr/bin/powerprofilesctl set performance, /usr/bin/powerprofilesctl set balanced, /usr/bin/powerprofilesctl set power-saver
SUDOERS_PERF
  if ! visudo -cf "$tmp" > /dev/null; then
    err "New sudoers rules failed the visudo check; leaving $sudoers_file as it is"
    status=1
  elif ! sudo install -o root -g root -m 0440 "$tmp" "${sudoers_file}.new" \
      || ! sudo mv -f "${sudoers_file}.new" "$sudoers_file"; then
    sudo rm -f "${sudoers_file}.new"
    status=1
  fi
  rm -f "$tmp"
  return "$status"
}

# Configures shader cache settings for better gaming performance.
# When a game runs for the first time, the GPU driver compiles shaders
# (small programs that run on the GPU). This causes stuttering because
# compilation takes time. By caching these compiled shaders to disk
# (up to 12GB), the stuttering only happens once — next time the shader
# loads instantly from cache.
#
# MESA_SHADER_CACHE — AMD/Intel open-source driver cache
# __GL_SHADER_DISK_CACHE — NVIDIA proprietary driver cache
# DXVK_STATE_CACHE — Proton/Wine DirectX-to-Vulkan translation cache
# RADV_PERFTEST=gpl — AMD Vulkan: enables graphics pipeline library for
#                      faster shader compilation
setup_shader_cache() {
  local env_file="/etc/environment.d/99-shader-cache.conf"

  if [ -f "$env_file" ]; then
    info "Shader cache configuration already exists"
    return 0
  fi

  echo ""
  echo "================================================================"
  echo "  SHADER CACHE OPTIMIZATION"
  echo "================================================================"
  echo ""
  echo "  Configuring shader cache sizes for better gaming performance."
  echo "  This reduces stuttering in games by caching compiled shaders."
  echo ""
  read -p "Configure shader cache optimization? [Y/n]: " -n 1 -r
  echo

  if [[ $REPLY =~ ^[Nn]$ ]]; then
    info "Skipping shader cache configuration"
    return 0
  fi

  info "Creating shader cache configuration..."
  sudo mkdir -p /etc/environment.d || { warn "Failed to create /etc/environment.d"; return 0; }
  local tmp_shader
  tmp_shader=$(mktemp) || { warn "Failed to create temp file"; return 0; }

  cat > "$tmp_shader" << 'SHADERCACHE'
MESA_SHADER_CACHE_MAX_SIZE=12G
MESA_SHADER_CACHE_DISABLE_CLEANUP=1
RADV_PERFTEST=gpl
__GL_SHADER_DISK_CACHE=1
__GL_SHADER_DISK_CACHE_SIZE=12884901888
__GL_SHADER_DISK_CACHE_SKIP_CLEANUP=1
DXVK_STATE_CACHE=1
FCITX_NO_WAYLAND_DIAGNOSE=1
SHADERCACHE

  if sudo cp "$tmp_shader" "$env_file"; then
    rm -f "$tmp_shader"
    sudo chmod 644 "$env_file"
    info "Shader cache configured for all GPUs (AMD/NVIDIA + Proton)"
  else
    rm -f "$tmp_shader"
    warn "Failed to create shader cache configuration"
  fi
}

# Silences a harmless but annoying warning from fcitx5 (input method framework).
# fcitx5 complains about Wayland support on every login, even if you don't use
# it for input. This sets FCITX_NO_WAYLAND_DIAGNOSE=1 to suppress the warning
# in both Hyprland config and the user's environment.
setup_fcitx_silence() {
  local env_dir="$HOME/.config/environment.d"
  local env_file="$env_dir/90-fcitx-wayland.conf"
  local hypr_conf="$HOME/.config/hypr/hyprland.conf"

  if [[ -f "$hypr_conf" ]]; then
    if ! grep -q "FCITX_NO_WAYLAND_DIAGNOSE" "$hypr_conf" 2>/dev/null; then
      echo "" >> "$hypr_conf"
      echo "# Silence fcitx5 Wayland diagnose warning (gaming-mode installer)" >> "$hypr_conf"
      echo "env = FCITX_NO_WAYLAND_DIAGNOSE,1" >> "$hypr_conf"
      info "Added FCITX_NO_WAYLAND_DIAGNOSE to Hyprland config"
      NEEDS_RELOGIN=1
    fi
  fi

  if [[ ! -f "$env_file" ]] || ! grep -q "FCITX_NO_WAYLAND_DIAGNOSE=1" "$env_file" 2>/dev/null; then
    mkdir -p "$env_dir" || return 0
    cat > "$env_file" <<'EOF'
FCITX_NO_WAYLAND_DIAGNOSE=1
EOF
    info "Created fcitx Wayland silence config"
    NEEDS_RELOGIN=1
  fi
}

# Installs the core packages that the Gaming Mode scripts themselves need
# (as opposed to Steam's dependencies which are handled separately).
# These include:
#   - python-evdev: Reads raw keyboard input for the Super+Shift+R hotkey
#   - libcap: Sets Linux capabilities on gamescope (cap_sys_nice for priority)
#   - ntfs-3g: Mounts NTFS-formatted game drives (common for Windows dual-boot)
#   - xcb-util-cursor: X11 cursor support needed by some Proton games
#
# After installing packages, it also runs the sub-setup functions for
# performance permissions, shader cache, and gamescope capabilities.
setup_requirements() {
  local -a required_packages=("gamescope" "mangohud" "python" "python-evdev" "libcap" "gamemode" "curl" "pciutils" "ntfs-3g" "xcb-util-cursor")
  local -a packages_to_install=()
  for pkg in "${required_packages[@]}"; do
    check_package "$pkg" || packages_to_install+=("$pkg")
  done

  if ((${#packages_to_install[@]})); then
    info "The following packages are required: ${packages_to_install[*]}"
    read -p "Install missing packages? [Y/n]: " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Nn]$ ]]; then
      omarchy-pkg-add "${packages_to_install[@]}" || die "package install failed"
    else
      die "Required packages missing - cannot continue"
    fi
  else
    info "All required packages present."
  fi

  setup_performance_permissions
  setup_fcitx_silence
  setup_shader_cache

  if [[ "${PERFORMANCE_MODE,,}" == "enabled" ]] && command -v gamescope >/dev/null 2>&1; then
    local hook_path="/usr/share/libalpm/hooks/deckshift-gamescope-cap.hook"
    local needs_cap=false
    getcap "$(command -v gamescope)" 2>/dev/null | grep -q 'cap_sys_nice' || needs_cap=true

    if $needs_cap || ! sudo test -f "$hook_path"; then
      echo ""
      echo "================================================================"
      echo "  GAMESCOPE CAPABILITY REQUEST"
      echo "================================================================"
      echo ""
      echo "  Performance mode needs cap_sys_nice on gamescope (better frame"
      echo "  pacing + lower input latency). Pacman strips file capabilities"
      echo "  on every gamescope upgrade, so DeckShift also installs a pacman"
      echo "  hook that re-applies the cap automatically post-upgrade."
      echo ""
      read -p "Grant cap_sys_nice + install pacman hook? [Y/n]: " -n 1 -r
      echo
      if [[ ! $REPLY =~ ^[Nn]$ ]]; then
        if $needs_cap; then
          sudo setcap 'cap_sys_nice=eip' "$(command -v gamescope)" || warn "Failed to set capability"
          info "Capability granted to gamescope"
        fi
        install_gamescope_cap_hook
      fi
    else
      install_gamescope_cap_hook
    fi
  fi
}

# Pacman strips file capabilities (security.capability xattr) every time it
# replaces the gamescope binary on upgrade. Without cap_sys_nice the
# compositor thread loses its priority boost and performance mode silently
# regresses (no error surfaced). This hook re-applies the cap PostTransaction
# whenever gamescope is installed or upgraded. Idempotent — safe to re-run.
install_gamescope_cap_hook() {
  local hook_path="/usr/share/libalpm/hooks/deckshift-gamescope-cap.hook"
  sudo install -d -m 755 /usr/share/libalpm/hooks
  sudo tee "$hook_path" > /dev/null << 'HOOK'
# Managed by DeckShift — DO NOT EDIT.
# Re-applies cap_sys_nice to gamescope after every pacman upgrade. File
# capabilities live on the inode as a security.capability xattr and are lost
# when pacman replaces the binary.
[Trigger]
Type = Path
Operation = Install
Operation = Upgrade
Target = usr/bin/gamescope

[Action]
Description = DeckShift: re-applying cap_sys_nice to gamescope
When = PostTransaction
Exec = /usr/bin/setcap cap_sys_nice=eip /usr/bin/gamescope
HOOK
  sudo chmod 644 "$hook_path"
  info "Installed pacman hook: $hook_path"
}

# Optional: install Bluetooth Xbox controller support (xpadneo).
# Wired Xbox controllers work without this via the kernel's xpad driver.
# xpadneo-dkms gives proper button mapping and rumble for wireless controllers
# in Steam Big Picture / RetroArch. Mirrors omarchy-install-gaming-xbox-controllers
# but defers reboot/relogin to the installer's end-of-setup prompt instead of
# triggering its own.
setup_xbox_controllers() {
  echo ""
  echo "================================================================"
  echo "  XBOX BLUETOOTH CONTROLLER SUPPORT (optional)"
  echo "================================================================"
  echo ""
  echo "  Installs xpadneo-dkms for proper button mapping and rumble"
  echo "  with wireless Xbox controllers in Big Picture / RetroArch."
  echo ""
  echo "  Wired Xbox pads already work via the kernel's xpad driver and"
  echo "  do not need this step."
  echo ""
  read -p "Install Xbox Bluetooth controller support? [y/N]: " -n 1 -r
  echo
  if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    info "Skipping Xbox controller support"
    return 0
  fi

  info "Installing xpadneo-dkms..."
  omarchy-pkg-add linux-headers xpadneo-dkms || {
    warn "Failed to install Xbox controller packages"
    return 1
  }

  echo blacklist xpad | sudo tee /etc/modprobe.d/blacklist-xpad.conf >/dev/null
  echo hid_xpadneo | sudo tee /etc/modules-load.d/xpadneo.conf >/dev/null

  if ! user_in_group_db "$USER" input; then
    sudo usermod -aG input "$USER"
    NEEDS_RELOGIN=1
    info "Added $USER to the input group (login required to take effect)"
  fi

  if lsmod | grep -q '^xpad '; then
    sudo modprobe -r xpad 2>/dev/null || NEEDS_REBOOT=1
  fi
  sudo modprobe hid_xpadneo 2>/dev/null || warn "Could not load hid_xpadneo (may need reboot)"

  info "Xbox Bluetooth controller support installed"
  info "Pair controllers with Super+Ctrl+B (Omarchy Bluetooth menu)"
}

# Install the DeckShift control panel as an omarchy-shell plugin.
#
# Replaces the gum settings TUI that shipped up to v0.1.15. The panel does
# everything the TUI did — monitor / resolution / refresh rate / GPU /
# hide-monitor, buffered until Save — and adds a Launch Gaming Mode button, so
# entering Gaming Mode no longer depends on remembering a keybind.
#
# Installed per-user under ~/.config/omarchy/plugins (NOT system-wide): that is
# the only directory omarchy-shell scans for third-party plugins, and it has to
# be owned by the user whose shell loads it.
setup_shell_plugin() {
  echo ""
  echo "================================================================"
  echo "  GAMING MODE CONTROL PANEL"
  echo "================================================================"
  echo ""

  local plugin_src="${SCRIPT_DIR}/plugins/${DECKSHIFT_PLUGIN_ID}"
  local current_user="${SUDO_USER:-$USER}"
  local user_home
  user_home=$(getent passwd "$current_user" | cut -d: -f6)
  local plugin_dir="${user_home}/.config/omarchy/plugins"
  local plugin_dst="${plugin_dir}/${DECKSHIFT_PLUGIN_ID}"
  local shell_json="${user_home}/.config/omarchy/shell.json"

  if [[ ! -f "${plugin_src}/manifest.json" ]]; then
    warn "Panel plugin sources not found in ${plugin_src} — skipping"
    return 0
  fi

  if ! command -v omarchy-shell >/dev/null 2>&1; then
    warn "omarchy-shell not found — this build of Omarchy predates the Quickshell"
    warn "desktop, so the control panel can't be installed. Gaming Mode itself is"
    warn "unaffected: use Super+Shift+S to enter and Super+Shift+R to return."
    return 0
  fi

  info "Installing jq (panel dependency)..."
  omarchy-pkg-add jq || die "Failed to install jq"

  info "Installing panel plugin to $plugin_dst"
  sudo -u "$current_user" mkdir -p "$plugin_dir" || die "Failed to create plugins directory"
  # Copy, don't symlink: the installer's checkout may be a temporary clone.
  sudo -u "$current_user" rm -rf "$plugin_dst"
  sudo -u "$current_user" cp -r "$plugin_src" "$plugin_dst" || die "Failed to install panel plugin"

  # Wire the plugin into shell.json by editing it directly rather than calling
  # `omarchy plugin enable`. Two reasons: enable talks to a RUNNING shell over
  # IPC (the installer may run from a tty, or before the shell exists), and it
  # only appends the bar widget — the panel needs its own plugins[] entry or
  # every summon silently no-ops.
  if [[ -f "$shell_json" ]]; then
    info "Wiring panel into shell.json"
    sudo -u "$current_user" cp "$shell_json" "${shell_json}.bak.deckshift" 2>/dev/null || true
    local tmp_json
    tmp_json=$(sudo -u "$current_user" mktemp) || die "Failed to create temp file"
    # Piped through `tee` as the user rather than a plain `>` redirect: the
    # redirect would be performed by this shell (root when the installer is run
    # under sudo), which is exactly what SC2024 warns about.
    if sudo -u "$current_user" jq --arg id "$DECKSHIFT_PLUGIN_ID" '
        .plugins = ((.plugins // [])
          | if any(.id == $id) then . else . + [{"id": $id}] end)
        | .bar.layout.right = ((.bar.layout.right // [])
          | if any(.id == $id) then . else [{"id": $id}] + . end)
      ' "$shell_json" | sudo -u "$current_user" tee "$tmp_json" >/dev/null && [[ -s "$tmp_json" ]]; then
      sudo -u "$current_user" cp "$tmp_json" "$shell_json"
      info "Panel entry + bar icon added to shell.json"
    else
      warn "Couldn't edit shell.json — add these yourself:"
      warn "  plugins[]        : {\"id\": \"${DECKSHIFT_PLUGIN_ID}\"}"
      warn "  bar.layout.right : {\"id\": \"${DECKSHIFT_PLUGIN_ID}\"}"
    fi
    sudo -u "$current_user" rm -f "$tmp_json"
  else
    warn "No shell.json at $shell_json — start omarchy-shell once, then re-run this installer"
  fi

  # Pick up the new plugin folder. Harmless (and silent) when no shell is running.
  sudo -u "$current_user" omarchy plugin rescan >/dev/null 2>&1 || true

  # Panel toggle keybind. Same Lua-first, .conf-fallback rule as the Gaming Mode
  # bind above. SUPER+SHIFT+ALT+D is unclaimed by the Omarchy defaults, so unlike
  # SUPER+SHIFT+S it needs no hl.unbind() first. Earlier versions used
  # SUPER+ALT+G, which is also Omarchy's "Move window out of group": both fired,
  # so an existing bind on that key is moved. A bind on any other key was chosen
  # by the user and is left alone.
  local hypr_bindings_lua="${user_home}/.config/hypr/bindings.lua"
  local hypr_bindings_conf="${user_home}/.config/hypr/bindings.conf"
  if [[ -f "$hypr_bindings_lua" ]]; then
    if grep -q "\"SUPER + ALT + G\".*toggle ${DECKSHIFT_PLUGIN_ID}" "$hypr_bindings_lua" 2>/dev/null; then
      sudo -u "$current_user" sed -i --follow-symlinks "/toggle ${DECKSHIFT_PLUGIN_ID}/s/\"SUPER + ALT + G\"/\"SUPER + SHIFT + ALT + D\"/" "$hypr_bindings_lua"
      info "Moved panel keybind to Super+Shift+Alt+D in bindings.lua"
    elif grep -q "toggle ${DECKSHIFT_PLUGIN_ID}" "$hypr_bindings_lua" 2>/dev/null; then
      info "Panel keybind already exists in bindings.lua"
    else
      sudo -u "$current_user" tee -a "$hypr_bindings_lua" > /dev/null << HYPR_PANEL_LUA

-- DeckShift — toggle the Gaming Mode control panel
o.bind("SUPER + SHIFT + ALT + D", "Gaming Mode panel", "omarchy-shell shell toggle ${DECKSHIFT_PLUGIN_ID}")
HYPR_PANEL_LUA
      info "Added panel keybind (Super+Shift+Alt+D) to bindings.lua"
    fi
  elif [[ -f "$hypr_bindings_conf" ]]; then
    if grep -q "bindd = SUPER ALT, G,.*toggle ${DECKSHIFT_PLUGIN_ID}" "$hypr_bindings_conf" 2>/dev/null; then
      sed -i --follow-symlinks "/toggle ${DECKSHIFT_PLUGIN_ID}/s/bindd = SUPER ALT, G,/bindd = SUPER SHIFT ALT, D,/" "$hypr_bindings_conf"
      info "Moved panel keybind to Super+Shift+Alt+D in bindings.conf"
    elif grep -q "toggle ${DECKSHIFT_PLUGIN_ID}" "$hypr_bindings_conf" 2>/dev/null; then
      info "Panel keybind already exists in bindings.conf"
    else
      cat >> "$hypr_bindings_conf" << HYPR_PANEL

bindd = SUPER SHIFT ALT, D, Gaming Mode panel, exec, omarchy-shell shell toggle ${DECKSHIFT_PLUGIN_ID}
HYPR_PANEL
      info "Added panel keybind (Super+Shift+Alt+D) to bindings.conf"
    fi
  else
    warn "No bindings.lua or bindings.conf under ${user_home}/.config/hypr - skipping panel keybind"
  fi

  info "Control panel installed — open it from the bar icon or Super+Shift+Alt+D"
  info "Already-running shells need 'omarchy-restart-shell' to pick it up"
}

# Remove the pre-v0.2.0 settings TUI. Left behind by an upgrade it would show a
# second, stale "DeckShift Settings" entry in the app menu next to the panel —
# and it still writes with import-environment, which never propagated an edit.
remove_legacy_settings_tui() {
  local tui="/usr/local/bin/deckshift-settings"
  local desktop="/usr/share/applications/deckshift-settings.desktop"
  local removed=0

  [[ -e "$tui" ]] && { sudo rm -f "$tui" && removed=1; }
  [[ -e "$desktop" ]] && { sudo rm -f "$desktop" && removed=1; }

  if [[ $removed -eq 1 ]]; then
    if command -v update-desktop-database >/dev/null 2>&1; then
      sudo update-desktop-database /usr/share/applications 2>/dev/null || true
    fi
    info "Removed the old settings TUI — the control panel replaces it"
  fi
}

# ==============================================================================
# SESSION SWITCHING — The heart of the installer
#
# This is the biggest and most important function. It sets up everything needed
# to seamlessly switch between Desktop Mode (Hyprland) and Gaming Mode
# (Gamescope + Steam Big Picture).
#
# The switching mechanism works through the display/login manager (greetd on
# Omarchy 4.6 and later, SDDM before):
#   1. User presses Super+Shift+S in Hyprland
#   2. switch-to-gaming points the display manager's autologin at Gaming Mode
#   3. The display manager restarts and auto-logs into the Gaming Mode session
#   4. gamescope-session-nm-wrapper starts performance tuning, NetworkManager,
#      drive mounting, keybind monitor, then launches Gamescope + Steam
#   5. When done (Super+Shift+R or Steam > Exit to Desktop), the reverse happens
#
# This function creates ALL the scripts and config files needed for this flow:
#   - Session wrapper (gamescope-session-nm-wrapper)
#   - Switch scripts (switch-to-gaming, switch-to-desktop)
#   - Keybind monitor (Python daemon using evdev for Super+Shift+R)
#   - NetworkManager start/stop scripts (iwd <-> NM handoff)
#   - Steam library auto-mount daemon
#   - Display manager session entry and config (greetd or SDDM)
#   - Polkit and sudoers rules for passwordless operation
#   - Hyprland keybind for Super+Shift+S
#
# It also installs ChimeraOS's gamescope-session packages from AUR, which
# provide the base session framework that the Steam Deck uses.
# ==============================================================================

# Patch the installed gamescope-session-plus script to add a --nested-refresh
# fallback for CUSTOM_REFRESH_RATES.
#
# Why this exists:
#   - DeckShift installs `gamescope` from Arch's `extra` repo (upstream Valve
#     binary). That binary does NOT have `--custom-refresh-rates` — the flag is
#     a ChimeraOS-fork (gamescope-plus) addition that never landed upstream.
#   - The OpenGamingCollective (ex-ChimeraOS) `gamescope-session-plus` script
#     we install from AUR was written assuming gamescope-plus. It feature-
#     detects via `gamescope_has_option "--custom-refresh-rates"` and silently
#     drops the value when the flag is missing. Result: CUSTOM_REFRESH_RATES
#     reaches the script but never reaches gamescope, and Gaming Mode launches
#     at the EDID-preferred rate (usually 60 Hz) regardless of TUI selection.
#   - This patch adds an `elif` branch that falls back to `--nested-refresh`
#     (the older flag that exists in every gamescope version) with the highest
#     rate from the comma list as the launch rate.
#
# Idempotent: the patched line carries a `DECKSHIFT-NESTED-REFRESH-FALLBACK`
# marker so re-runs detect "already patched" and skip. Re-applied on every
# ./deckshift.sh run so pacman/AUR upgrades that clobber the script don't
# silently regress refresh-rate handling.
patch_gamescope_session_plus() {
  local gsp="/usr/share/gamescope-session-plus/gamescope-session-plus"
  if [[ ! -f "$gsp" ]]; then
    warn "$gsp not found — skipping refresh-rate fallback patch"
    return 0
  fi

  if grep -q "DECKSHIFT-NESTED-REFRESH-FALLBACK" "$gsp" 2>/dev/null; then
    info "gamescope-session-plus already has DeckShift refresh-rate fallback"
    return 0
  fi

  info "Patching gamescope-session-plus to add --nested-refresh fallback..."

  local tmp
  tmp=$(mktemp)
  if ! python3 - "$gsp" "$tmp" <<'PY'
import re, sys
src, dst = sys.argv[1], sys.argv[2]
with open(src) as f:
    content = f.read()

# Match the 4-line block exactly as it ships in gamescope-session-git r339.
# Group 1 = leading 3 lines (kept), group 2 = closing `fi` (kept). The new
# elif+body lines are inserted between them.
pattern = re.compile(
    r'(\tCUSTOM_REFRESH_RATES_OPTION=""\n'
    r'\tif \[ -n "\$CUSTOM_REFRESH_RATES" \] && gamescope_has_option "--custom-refresh-rates"; then\n'
    r'\t\tCUSTOM_REFRESH_RATES_OPTION="--custom-refresh-rates \$CUSTOM_REFRESH_RATES"\n'
    r')(\tfi\n)'
)

# Use a function as the replacement so re.sub doesn't process backslash escapes
# in our string — we need literal `\n` in the `tr "," "\n"` argument to reach
# the shell, and a string-form replacement would turn it into a real newline.
def _patch(m):
    return m.group(1) + (
        '\telif [ -n "$CUSTOM_REFRESH_RATES" ] && gamescope_has_option "--nested-refresh"; then  # DECKSHIFT-NESTED-REFRESH-FALLBACK\n'
        '\t\t_deckshift_rate=$(echo "$CUSTOM_REFRESH_RATES" | tr "," "\\n" | sort -nr | head -1)\n'
        '\t\tCUSTOM_REFRESH_RATES_OPTION="--nested-refresh $_deckshift_rate"\n'
    ) + m.group(2)

new = pattern.sub(_patch, content, count=1)
if new == content:
    sys.stderr.write("could not locate CUSTOM_REFRESH_RATES_OPTION block in expected shape\n")
    sys.exit(1)
with open(dst, "w") as f:
    f.write(new)
PY
  then
    warn "Could not patch $gsp — upstream may have changed shape"
    warn "Refresh-rate selection in the TUI will continue to be a no-op until this is resolved"
    rm -f "$tmp"
    return 1
  fi

  if ! grep -q "DECKSHIFT-NESTED-REFRESH-FALLBACK" "$tmp"; then
    warn "Patch produced output but marker is missing — aborting install"
    rm -f "$tmp"
    return 1
  fi

  sudo install -m 0755 "$tmp" "$gsp"
  rm -f "$tmp"
  info "Patched $gsp — CUSTOM_REFRESH_RATES now reaches gamescope via --nested-refresh"
}

setup_session_switching() {
  echo ""
  echo "================================================================"
  echo "  SESSION SWITCHING SETUP (Hyprland <-> Gamescope)"
  echo "  Using ChimeraOS gamescope-session packages"
  echo "================================================================"
  echo ""

  # Intel-only systems are supported but performance varies. Older Gen8/9
  # iGPUs (Skylake/Kaby Lake era) struggle with Vulkan — Tiger Lake Iris Xe
  # and Intel Arc are the realistic targets.
  if check_intel_only; then
    echo ""
    warn "Intel-only GPU detected — Gaming Mode performance varies by generation:"
    echo "    - Intel Arc (Alchemist, Battlemage):     good"
    echo "    - Tiger Lake / Alder Lake Iris Xe:       playable for indies"
    echo "    - Older Gen8/9 (Skylake, Kaby Lake):     expect slow/glitchy"
    echo ""
    read -p "Continue installation? [y/N]: " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
      die "Installation aborted"
    fi
  fi

  echo "  This will:"
  echo "    - Install gamescope-session-git and gamescope-session-steam-git from AUR"
  echo "    - Configure Super+Shift+S to switch to Gaming Mode"
  echo "    - Configure Steam's 'Exit to Desktop' to return to Hyprland"
  echo ""
  read -p "Set up session switching? [Y/n]: " -n 1 -r
  echo
  if [[ $REPLY =~ ^[Nn]$ ]]; then
    info "Skipping session switching setup"
    return 0
  fi

  local current_user="${SUDO_USER:-$USER}"
  local user_home
  user_home=$(eval echo "~$current_user")

  # GPU detection only — the installer no longer chooses a monitor, resolution
  # or refresh rate. Those are user choices, made later via the app menu → "DeckShift
  # Settings". This avoids stale OUTPUT_CONNECTOR values when displays are
  # unplugged and lets the user pick whatever fits their setup.
  local -a dgpu_monitors=()
  local dgpu_card=""
  local dgpu_type=""
  detect_dgpu_monitors dgpu_monitors dgpu_card dgpu_type

  if [[ -z "$dgpu_card" ]]; then
    if [[ "$dgpu_type" == "NVIDIA" ]]; then
      err "NVIDIA GPU detected but no DRM card found!"
      echo ""
      echo "  This usually means NVIDIA DRM modeset is not enabled."
      echo "  The installer will configure this - please complete the setup"
      echo "  and REBOOT before running this section again."
      echo ""
      NEEDS_REBOOT=1
      return 1
    fi
    # No dGPU - check for AMD APU as a viable Gaming Mode GPU
    local apu_card=""
    local card_name driver_link driver

    for card_path in /sys/class/drm/card[0-9]*; do
      card_name=$(basename "$card_path")
      [[ "$card_name" == render* ]] && continue
      driver_link="$card_path/device/driver"
      [[ -L "$driver_link" ]] || continue
      driver=$(basename "$(readlink "$driver_link")")

      if [[ "$driver" == "amdgpu" ]] && is_amd_igpu_card "$card_path"; then
        apu_card="$card_name"
        break
      fi
    done

    if [[ -n "$apu_card" ]]; then
      echo ""
      info "No discrete GPU found, but detected AMD APU ($apu_card)"
      echo ""
      read -p "  Set up Gaming Mode for APU? [Y/n]: " -n 1 -r
      echo
      if [[ ! $REPLY =~ ^[Nn]$ ]]; then
        dgpu_card="$apu_card"
        dgpu_type="AMD APU"
        info "Configuring Gaming Mode for AMD APU"
      else
        info "Skipping APU Gaming Mode setup"
        return 0
      fi
    else
      err "No discrete GPU (dGPU) or AMD APU found!"
      echo "  Gaming mode requires a supported GPU."
      return 1
    fi
  fi

  info "Found $dgpu_type on $dgpu_card"
  info "Display selection (monitor / resolution / refresh) is left to the user."
  info "After install, open the app menu (Super+Space) → 'DeckShift Settings' to configure."

  info "Checking for old custom session files to clean up..."

  local -a old_files=(
    "/usr/bin/gamescope-session"
    "/usr/share/wayland-sessions/gamescope-session.desktop"
    "/usr/bin/jupiter-biosupdate"
    "/usr/bin/steamos-update"
    "/usr/bin/steamos-select-branch"
    "/usr/bin/steamos-session-select"
  )

  local cleaned=false
  for old_file in "${old_files[@]}"; do
    if [[ -f "$old_file" ]]; then
      info "Removing old file: $old_file"
      sudo rm -f "$old_file" && cleaned=true
    fi
  done

  if $cleaned; then
    info "Old custom session files removed"
  else
    info "No old files to clean up"
  fi

  info "Checking for ChimeraOS gamescope-session packages..."

  local -a aur_packages=()
  local -a packages_to_remove=()

  if ! check_package "gamescope-session-git" && ! check_package "gamescope-session"; then
    aur_packages+=("gamescope-session-git")
  fi

  local steam_scripts_missing=false
  local -a required_steam_scripts=(
    "/usr/bin/steamos-session-select"
    "/usr/bin/steamos-update"
    "/usr/bin/jupiter-biosupdate"
    "/usr/bin/steamos-select-branch"
  )

  for script in "${required_steam_scripts[@]}"; do
    if [[ ! -f "$script" ]]; then
      steam_scripts_missing=true
      break
    fi
  done

  if ! check_package "gamescope-session-steam-git"; then
    if check_package "gamescope-session-steam"; then
      warn "gamescope-session-steam (non-git) is installed but missing Steam compatibility scripts"
      info "The -git version from ChimeraOS includes required scripts:"
      info "  - steamos-session-select, steamos-update, jupiter-biosupdate, steamos-select-branch"
      packages_to_remove+=("gamescope-session-steam")
    fi
    aur_packages+=("gamescope-session-steam-git")
  elif $steam_scripts_missing; then
    warn "gamescope-session-steam-git is installed but Steam compatibility scripts are missing!"
    info "Will reinstall package to restore missing files:"
    for script in "${required_steam_scripts[@]}"; do
      if [[ ! -f "$script" ]]; then
        info "  - Missing: $script"
      fi
    done
    packages_to_remove+=("gamescope-session-steam-git")
    aur_packages+=("gamescope-session-steam-git")
  fi

  if ((${#aur_packages[@]})); then
    echo ""
    echo "  The following AUR packages are required for ChimeraOS session:"
    for pkg in "${aur_packages[@]}"; do
      echo "    - $pkg"
    done
    if ((${#packages_to_remove[@]})); then
      echo ""
      echo "  The following packages need to be replaced:"
      for pkg in "${packages_to_remove[@]}"; do
        echo "    - $pkg (will be removed)"
      done
    fi
    echo ""

    local aur_helper=""
    if command -v yay >/dev/null 2>&1 && check_aur_helper_functional yay; then
      aur_helper="yay"
    elif command -v paru >/dev/null 2>&1 && check_aur_helper_functional paru; then
      aur_helper="paru"
    fi

    if [[ -n "$aur_helper" ]]; then
      read -p "Install ChimeraOS session packages with $aur_helper? [Y/n]: " -n 1 -r
      echo
      if [[ ! $REPLY =~ ^[Nn]$ ]]; then
        if ((${#packages_to_remove[@]})); then
          info "Removing conflicting packages: ${packages_to_remove[*]}"
          sudo pacman -Rns --noconfirm "${packages_to_remove[@]}" || {
            warn "Failed to remove old packages, trying to continue anyway..."
          }
        fi

        info "Installing ChimeraOS gamescope-session packages..."
        $aur_helper -S --needed --noconfirm --answeredit None --answerclean None --answerdiff None "${aur_packages[@]}" || {
          err "Failed to install gamescope-session packages"
          warn "You may need to install them manually: $aur_helper -S ${aur_packages[*]}"
        }
      fi
    else
      warn "No AUR helper found (yay/paru). Please install manually:"
      if ((${#packages_to_remove[@]})); then
        echo "    sudo pacman -Rns ${packages_to_remove[*]}"
      fi
      echo "    yay -S ${aur_packages[*]}"
      echo ""
      read -p "Press Enter to continue after installing, or Ctrl+C to abort..."
    fi
  else
    info "ChimeraOS gamescope-session packages already installed (correct -git versions)"
  fi

  # Patch the installed gamescope-session-plus to add --nested-refresh
  # fallback. Runs on every install so AUR upgrades that overwrite the file
  # get re-patched the next time the user re-runs ./deckshift.sh.
  patch_gamescope_session_plus

  # NetworkManager Integration
  #
  # Omarchy uses iwd (Intel Wireless Daemon) for WiFi, but Steam requires
  # NetworkManager for its network settings UI. These can't run simultaneously
  # without conflicts, so we create a managed handoff:
  #   - On gaming session start: NM starts, takes over networking from iwd
  #   - On gaming session exit: NM stops, iwd restarts and reconnects to WiFi
  #
  # If iwd is active, we configure NM to use iwd as its WiFi backend so they
  # cooperate instead of fighting. If systemd-networkd is also running, we
  # tell NM to leave ethernet interfaces alone to avoid conflicts.
  info "Setting up NetworkManager integration..."
  if systemctl is-active --quiet iwd; then
    info "Detected iwd is active - configuring NetworkManager to use iwd backend..."
    sudo mkdir -p /etc/NetworkManager/conf.d
    sudo tee /etc/NetworkManager/conf.d/10-iwd-backend.conf > /dev/null << 'NM_IWD_CONF'
[device]
wifi.backend=iwd
wifi.scan-rand-mac-address=no

[main]
plugins=ifupdown,keyfile

[ifupdown]
managed=false

[connection]
connection.autoconnect-slaves=0
NM_IWD_CONF
    info "Created NetworkManager iwd backend configuration"
  fi

  if systemctl is-active --quiet systemd-networkd; then
    info "Detected systemd-networkd - configuring NetworkManager to avoid conflicts..."
    sudo tee /etc/NetworkManager/conf.d/20-unmanaged-systemd.conf > /dev/null << 'NM_UNMANAGED'
[keyfile]
unmanaged-devices=interface-name:en*;interface-name:eth*
NM_UNMANAGED
    info "Configured NetworkManager to not manage ethernet interfaces"
  fi

  local nm_start_script="/usr/local/bin/gamescope-nm-start"
  sudo tee "$nm_start_script" > /dev/null << 'NM_START'
#!/bin/bash
NM_MARKER="/tmp/.gamescope-started-nm"
LOG_TAG="gamescope-nm"

log() { logger -t "$LOG_TAG" "$*"; echo "$*"; }

if ! systemctl is-active --quiet NetworkManager.service; then
    log "Starting NetworkManager service..."
    systemctl start NetworkManager.service
    if [ $? -eq 0 ]; then
        touch "$NM_MARKER"
        log "NetworkManager started successfully"
    else
        log "ERROR: Failed to start NetworkManager"
        exit 1
    fi
    log "Waiting for NetworkManager to initialize..."
    for i in {1..20}; do
        if nmcli general status &>/dev/null; then
            log "NetworkManager ready after ${i} attempts"
            break
        fi
        sleep 0.5
    done
    if nmcli general status 2>/dev/null | grep -q "connected"; then
        log "Network connected and ready"
    else
        log "WARNING: NetworkManager running but not connected"
    fi
else
    log "NetworkManager already running"
fi
nmcli general status 2>/dev/null || log "WARNING: nmcli status check failed"
NM_START
  sudo chmod +x "$nm_start_script"

  local nm_stop_script="/usr/local/bin/gamescope-nm-stop"
  sudo tee "$nm_stop_script" > /dev/null << 'NM_STOP'
#!/bin/bash
NM_MARKER="/tmp/.gamescope-started-nm"
LOG_TAG="gamescope-nm"
log() { logger -t "$LOG_TAG" "$*"; echo "$*"; }

if [ -f "$NM_MARKER" ]; then
    rm -f "$NM_MARKER"
    if systemctl is-active --quiet NetworkManager.service; then
        log "Stopping NetworkManager service..."
        systemctl stop NetworkManager.service 2>/dev/null || true
        sleep 1
    fi

    # Restart iwd to restore WiFi connection (must restart, not just start,
    # because iwd may be "active" but not managing the interface while NM had control)
    log "Restarting iwd to restore WiFi..."
    systemctl restart iwd.service 2>/dev/null || true
    sleep 3

    # Find the wireless interface dynamically
    WIFI_IFACE=$(iw dev 2>/dev/null | awk '/Interface/{print $2; exit}')
    if [ -z "$WIFI_IFACE" ]; then
        WIFI_IFACE=$(ls /sys/class/net/ 2>/dev/null | grep -E '^wl' | head -1)
    fi

    if [ -n "$WIFI_IFACE" ]; then
        # Verify WiFi restoration (iwd auto-connects to known networks)
        if iwctl station "$WIFI_IFACE" show 2>/dev/null | grep -qi "connected"; then
            log "WiFi restored on $WIFI_IFACE"
        else
            log "Triggering WiFi scan on $WIFI_IFACE..."
            iwctl station "$WIFI_IFACE" scan 2>/dev/null || true
            sleep 3
            if iwctl station "$WIFI_IFACE" show 2>/dev/null | grep -qi "connected"; then
                log "WiFi connected on $WIFI_IFACE after scan"
            else
                log "WiFi on $WIFI_IFACE may need manual reconnection via iwctl"
            fi
        fi
    else
        log "No wireless interface found - skipping WiFi verification"
    fi
else
    log "No marker file found - NetworkManager was not started by gaming session"
fi
NM_STOP
  sudo chmod +x "$nm_stop_script"
  info "Created NetworkManager start/stop scripts"

  # Steam Library Auto-Mount Daemon
  #
  # Many gamers have games spread across multiple drives (external SSDs,
  # NTFS partitions from a Windows dual-boot, etc.). This daemon:
  #   1. Scans all connected drives for Steam library folders (steamapps/)
  #   2. Mounts drives that contain Steam libraries via udisks2
  #   3. Unmounts drives that DON'T have Steam libraries (keeps it clean)
  #   4. Watches for hot-plugged drives (USB drives plugged in during gaming)
  #
  # It runs in the background during Gaming Mode and stops when you exit.
  local steam_mount_script="/usr/local/bin/steam-library-mount"
  info "Creating Steam library drive mount script..."
  sudo tee "$steam_mount_script" > /dev/null << 'STEAM_MOUNT'
#!/bin/bash
LOG_TAG="steam-library-mount"
MOUNT_BASE="/run/media/$USER"

log() { logger -t "$LOG_TAG" "$*"; }

check_steam_library() {
    local mount_point="$1"
    if [[ -d "$mount_point/steamapps" ]] || \
       [[ -d "$mount_point/SteamLibrary/steamapps" ]] || \
       [[ -d "$mount_point/SteamLibrary" ]] || \
       [[ -f "$mount_point/libraryfolder.vdf" ]] || \
       [[ -f "$mount_point/steamapps/libraryfolder.vdf" ]] || \
       [[ -f "$mount_point/SteamLibrary/libraryfolder.vdf" ]]; then
        return 0
    fi
    return 1
}

handle_device() {
    local device="$1"
    local part_name
    part_name=$(basename "$device")

    log "Checking device: $device"

    if findmnt -n "$device" &>/dev/null; then
        local existing_mount
        existing_mount=$(findmnt -n -o TARGET "$device" 2>/dev/null)
        if [[ -n "$existing_mount" ]] && check_steam_library "$existing_mount"; then
            log "Steam library already mounted at $existing_mount"
        else
            log "Device $device mounted at $existing_mount (no Steam library)"
        fi
        return
    fi

    [[ "$device" =~ [0-9]$ ]] || { log "Skipping whole disk: $device"; return; }

    local fstype
    fstype=$(lsblk -n -o FSTYPE --nodeps "$device" 2>/dev/null)
    case "$fstype" in
        ext4|ext3|ext2|btrfs|xfs|ntfs|vfat|exfat|f2fs) ;;
        crypto_LUKS) log "Skipping encrypted: $device"; return ;;
        swap) log "Skipping swap: $device"; return ;;
        "") log "Skipping $device - no filesystem"; return ;;
        *) log "Skipping $device - unsupported filesystem: $fstype"; return ;;
    esac

    if ! command -v udisksctl &>/dev/null; then
        log "udisksctl not found - cannot mount $device"
        return
    fi

    log "Attempting to mount $device..."
    local mount_output
    mount_output=$(udisksctl mount -b "$device" --no-user-interaction 2>&1)
    local mount_rc=$?

    if [[ $mount_rc -ne 0 ]]; then
        log "Could not mount $device: $mount_output"
        return
    fi

    local mount_point
    mount_point=$(findmnt -n -o TARGET "$device" 2>/dev/null)

    if [[ -z "$mount_point" ]]; then
        log "Could not determine mount point for $device"
        return
    fi

    if check_steam_library "$mount_point"; then
        log "Steam library found on $device at $mount_point - keeping mounted"
    else
        log "No Steam library on $device - unmounting"
        udisksctl unmount -b "$device" --no-user-interaction 2>/dev/null
    fi
}

log "Starting Steam library drive monitor..."

shopt -s nullglob
for dev in /dev/sd*[0-9]* /dev/nvme*p[0-9]*; do
    [[ -b "$dev" ]] && handle_device "$dev"
done
shopt -u nullglob

log "Initial device scan complete, watching for new devices..."

udevadm monitor --kernel --subsystem-match=block 2>/dev/null | while read -r line; do
    if [[ "$line" =~ ^KERNEL.*[[:space:]]add[[:space:]]+.*/([^/[:space:]]+)[[:space:]]+\(block\)$ ]]; then
        dev_name="${BASH_REMATCH[1]}"
        dev_path="/dev/$dev_name"
        if [[ "$dev_name" =~ [0-9]$ ]] && [[ -b "$dev_path" ]]; then
            sleep 1
            handle_device "$dev_path"
        fi
    fi
done
STEAM_MOUNT
  sudo chmod +x "$steam_mount_script"
  info "Created $steam_mount_script"

  # Polkit Rules
  #
  # Polkit is Linux's permission system for D-Bus actions. Steam communicates
  # with NetworkManager over D-Bus, but by default only root can control NM.
  # These rules allow members of the "wheel" group (admin users) to control
  # NetworkManager without a password prompt — otherwise Steam would show
  # a "permission denied" error when trying to access network settings.
  local polkit_rules="/etc/polkit-1/rules.d/50-gamescope-networkmanager.rules"

  if sudo test -f "$polkit_rules"; then
    info "Polkit rules already exist at $polkit_rules"
  else
    info "Creating Polkit rules for NetworkManager D-Bus access..."

    local polkit_output
    polkit_output=$(sudo tee "$polkit_rules" << 'POLKIT_RULES' 2>&1
polkit.addRule(function(action, subject) {
    if ((action.id == "org.freedesktop.NetworkManager.enable-disable-network" ||
         action.id == "org.freedesktop.NetworkManager.enable-disable-wifi" ||
         action.id == "org.freedesktop.NetworkManager.network-control" ||
         action.id == "org.freedesktop.NetworkManager.wifi.scan" ||
         action.id == "org.freedesktop.NetworkManager.settings.modify.system" ||
         action.id == "org.freedesktop.NetworkManager.settings.modify.own" ||
         action.id == "org.freedesktop.NetworkManager.settings.modify.hostname") &&
        subject.isInGroup("wheel")) {
        return polkit.Result.YES;
    }
});
POLKIT_RULES
)
    local polkit_exit=$?

    if [[ $polkit_exit -eq 0 ]]; then
      sudo chmod 644 "$polkit_rules"
      info "Polkit rules created successfully"
      sudo systemctl restart polkit.service 2>/dev/null || true
    else
      err "Failed to create polkit rules file (exit code: $polkit_exit)"
    fi
  fi

  # Udisks2 Polkit Rules — same concept as above but for drive mounting.
  # Allows the steam-library-mount daemon to mount/unmount drives without
  # a password prompt. Without this, plugging in a USB drive with games
  # would show a password dialog — not ideal in the middle of a gaming session.
  local udisks_polkit="/etc/polkit-1/rules.d/50-udisks-gaming.rules"

  if sudo test -f "$udisks_polkit"; then
    info "Udisks2 polkit rules already exist at $udisks_polkit"
  else
    info "Creating Polkit rules for external drive auto-mount..."
    sudo mkdir -p /etc/polkit-1/rules.d
    sudo tee "$udisks_polkit" > /dev/null << 'UDISKS_POLKIT'
polkit.addRule(function(action, subject) {
    if ((action.id == "org.freedesktop.udisks2.filesystem-mount" ||
         action.id == "org.freedesktop.udisks2.filesystem-mount-system" ||
         action.id == "org.freedesktop.udisks2.filesystem-unmount-others" ||
         action.id == "org.freedesktop.udisks2.encrypted-unlock" ||
         action.id == "org.freedesktop.udisks2.power-off-drive") &&
        subject.isInGroup("wheel")) {
        return polkit.Result.YES;
    }
});
UDISKS_POLKIT

    if [[ $? -eq 0 ]]; then
      sudo chmod 644 "$udisks_polkit"
      info "Udisks2 polkit rules created successfully"
      sudo systemctl restart polkit.service 2>/dev/null || true
    else
      err "Failed to create udisks2 polkit rules"
    fi
  fi

  # Gamescope Session Configuration
  #
  # The installer writes only GPU-specific and static keys here. Display keys
  # (SCREEN_WIDTH, SCREEN_HEIGHT, CUSTOM_REFRESH_RATES, OUTPUT_CONNECTOR) are
  # NOT written by the installer — they are owned by the user and managed via
  # the settings TUI (app menu → "DeckShift Settings"). This keeps existing user
  # selections intact across re-runs and avoids preselecting values that may
  # not match the user's setup.
  #
  # NVIDIA gets: VULKAN_ADAPTER + GBM_BACKEND=nvidia-drm
  # AMD gets:    ADAPTIVE_SYNC=1 + ENABLE_GAMESCOPE_HDR=1
  # Intel:       no extra display flags (adaptive sync / HDR unreliable on Intel)
  info "Updating gamescope-session-plus configuration..."
  local env_dir="${user_home}/.config/environment.d"
  local gamescope_conf="${env_dir}/gamescope-session-plus.conf"

  mkdir -p "$env_dir"
  touch "$gamescope_conf"

  # Legacy CUSTOM_REFRESH_RATES migration (added in v0.1.9).
  #
  # Pre-v0.1.8 the Settings TUI wrote CUSTOM_REFRESH_RATES as a single rate
  # (e.g. "165"). Gamescope's --custom-refresh-rates is a list of *switchable*
  # rates, not a launch-rate selector — and with no safe 60 Hz fallback in the
  # list, some DRM/NVIDIA paths drop to the EDID-preferred 60 Hz on first
  # launch. v0.1.8+ writes a comma list (e.g. "60,165") from the TUI, but
  # existing users still have the scalar in their conf. Rewrite it here so
  # re-running the installer is enough to fix Gaming Mode for them — no need
  # to re-open the TUI and re-pick the rate.
  local legacy_rate
  legacy_rate=$(grep -E '^CUSTOM_REFRESH_RATES=[0-9]+$' "$gamescope_conf" | head -1 | cut -d= -f2)
  if [[ -n "$legacy_rate" && "$legacy_rate" != "60" ]]; then
    info "Migrating CUSTOM_REFRESH_RATES=${legacy_rate} → 60,${legacy_rate} (v0.1.9 format)"
    sed -i "s|^CUSTOM_REFRESH_RATES=.*|CUSTOM_REFRESH_RATES=60,${legacy_rate}|" "$gamescope_conf"
    systemctl --user import-environment CUSTOM_REFRESH_RATES 2>/dev/null || true
  fi

  # Per-key updater — replaces in place if present, appends if missing.
  # Same shape as the TUI's flush_pending so the two never fight.
  set_conf_key() {
    local key="$1" value="$2"
    if grep -qE "^${key}=" "$gamescope_conf"; then
      sed -i "s|^${key}=.*|${key}=${value}|" "$gamescope_conf"
    else
      echo "${key}=${value}" >> "$gamescope_conf"
    fi
  }
  unset_conf_key() {
    sed -i "/^$1=/d" "$gamescope_conf"
  }

  # Static keys — apply on every install, every GPU.
  set_conf_key STEAM_ALLOW_DRIVE_UNMOUNT 1
  set_conf_key FCITX_NO_WAYLAND_DIAGNOSE 1
  set_conf_key SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS 0

  # GPU-specific keys — set the right ones, clear stale ones from a prior
  # install on a different GPU (e.g. user swapped NVIDIA → AMD).
  case "$dgpu_type" in
    "NVIDIA")
      local nvidia_device_id
      nvidia_device_id=$(/usr/bin/lspci -nn | grep -i nvidia | grep -oP '\[10de:\K[0-9a-fA-F]+' | head -1)
      [[ -n "$nvidia_device_id" ]] && set_conf_key VULKAN_ADAPTER "10de:${nvidia_device_id}"
      set_conf_key GBM_BACKEND nvidia-drm
      # Keep MangoApp repainting without showing the overlay. This prevents
      # stale Steam UI regions caused by missed damage updates on NVIDIA.
      set_conf_key MANGOHUD_CONFIG alpha=0,background_alpha=0
      unset_conf_key ADAPTIVE_SYNC
      unset_conf_key ENABLE_GAMESCOPE_HDR
      unset_conf_key DRI_PRIME
      ;;
    "Intel")
      unset_conf_key VULKAN_ADAPTER
      unset_conf_key GBM_BACKEND
      unset_conf_key MANGOHUD_CONFIG
      unset_conf_key ADAPTIVE_SYNC
      unset_conf_key ENABLE_GAMESCOPE_HDR
      ;;
    *)
      # AMD dGPU and AMD APU — adaptive sync (FreeSync) and HDR are well supported.
      set_conf_key ADAPTIVE_SYNC 1
      set_conf_key ENABLE_GAMESCOPE_HDR 1
      unset_conf_key VULKAN_ADAPTER
      unset_conf_key GBM_BACKEND
      unset_conf_key MANGOHUD_CONFIG
      ;;
  esac

  unset -f set_conf_key unset_conf_key

  info "Updated $gamescope_conf (display keys left for the TUI)"

  # NVIDIA Gamescope Wrapper
  #
  # NVIDIA GPUs need the --force-composition flag in Gamescope to avoid
  # rendering glitches. This wrapper script sits in front of the real
  # gamescope binary — when Gaming Mode starts, it calls this wrapper
  # instead, which adds the flag and then exec's the real gamescope.
  # It checks if the flag is actually supported first (older versions don't have it).
  info "Creating NVIDIA gamescope wrapper..."
  local nvidia_wrapper_dir="/usr/local/lib/gamescope-nvidia"
  local nvidia_wrapper="${nvidia_wrapper_dir}/gamescope"

  sudo mkdir -p "$nvidia_wrapper_dir"
  sudo tee "$nvidia_wrapper" > /dev/null << 'NVIDIA_WRAPPER'
#!/bin/bash
EXTRA_ARGS=""
if /usr/bin/gamescope --help 2>&1 | grep -q "force-composition"; then
    EXTRA_ARGS="--force-composition"
fi
exec /usr/bin/gamescope $EXTRA_ARGS "$@"
NVIDIA_WRAPPER

  sudo chmod +x "$nvidia_wrapper"
  info "Created $nvidia_wrapper"

  # Main Session Wrapper — gamescope-session-nm-wrapper
  #
  # This is the master script that runs when Gaming Mode starts. It's the
  # entry point for the entire gaming session and orchestrates everything:
  #
  #   1. Enables performance mode (CPU governor → performance, GPU max power)
  #   2. Points GAMESCOPE_BIN at the NVIDIA wrapper if needed
  #   3. Starts NetworkManager for Steam's network access
  #   4. Launches steam-library-mount daemon for external drive detection
  #   5. Starts the keybind monitor (listens for Super+Shift+R to exit)
  #   6. Sets Steam-specific environment variables
  #   7. Launches gamescope-session-plus (the actual Gamescope + Steam session)
  #
  # When the session ends (for any reason), the cleanup trap:
  #   - Kills the mount daemon and keybind monitor
  #   - Stops NetworkManager and restores iwd WiFi
  #   - Restores balanced power mode (CPU powersave, GPU defaults)
  #   - Removes the session marker file
  info "Creating NetworkManager session wrapper..."
  local nm_wrapper="/usr/local/bin/gamescope-session-nm-wrapper"

  sudo tee "$nm_wrapper" > /dev/null << 'NM_WRAPPER'
#!/bin/bash
log() { logger -t gamescope-wrapper "$*"; echo "$*"; }

SAVED_STATE_FILE="$HOME/.cache/deckshift/saved-state"
DECKSHIFT_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/nosignal.deckshift"
DECKSHIFT_CAPTURE="$DECKSHIFT_STATE/capture"
DECKSHIFT_CURRENT="$DECKSHIFT_STATE/current"
DECKSHIFT_LOG=""

deckshift_capture_on() {
    [[ -f "$DECKSHIFT_CAPTURE" ]]
}

deckshift_prune_logs() {
    shopt -s nullglob
    local files=("$DECKSHIFT_STATE"/session-*.log)
    local n=${#files[@]}
    (( n > 10 )) || return 0
    local sorted
    mapfile -t sorted < <(printf '%s\n' "${files[@]}" | sort)
    local drop=$(( ${#sorted[@]} - 10 ))
    local i
    for (( i = 0; i < drop; i++ )); do
        rm -f "${sorted[i]}"
    done
}

# Opt-in file log for the panel. switch-to-gaming creates the dated file and
# writes its path to `current`; we append. If this session started without
# that preamble (autologin still on Gaming Mode after a reboot), create one here.
deckshift_begin_session_log() {
    deckshift_capture_on || return 0
    mkdir -p "$DECKSHIFT_STATE" || return 0
    local log=""
    if [[ -f "$DECKSHIFT_CURRENT" ]]; then
        log=$(tr -d '\n' < "$DECKSHIFT_CURRENT")
    fi
    if [[ -z "$log" || ! -f "$log" ]]; then
        log="$DECKSHIFT_STATE/session-$(date +%Y%m%d-%H%M%S).log"
        printf '%s\n' "$log" > "$DECKSHIFT_CURRENT"
        {
            echo "=== DeckShift session ==="
            echo "started: $(date -Iseconds)"
            echo "user: ${USER:-}"
            echo "note: wrapper created this log (no switch-to-gaming current file)"
        } > "$log"
        deckshift_prune_logs
    fi
    {
        echo "=== gamescope session start ==="
        echo "started: $(date -Iseconds)"
    } >> "$log"
    DECKSHIFT_LOG="$log"
    exec >>"$log" 2>&1
}

deckshift_begin_session_log

# Capture the user's actual pre-Gaming-Mode CPU governor + power profile so we
# can restore those exact values on exit, instead of guessing "powersave/balanced"
# (which was wrong on systems whose default is schedutil or power-saver).
save_pre_gaming_state() {
    mkdir -p "$(dirname "$SAVED_STATE_FILE")"
    {
        echo "PRE_GAMING_CPU_GOVERNOR=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)"
        echo "PRE_GAMING_POWER_PROFILE=$(powerprofilesctl get 2>/dev/null)"
    } > "$SAVED_STATE_FILE"
    log "Saved pre-Gaming-Mode state to $SAVED_STATE_FILE"
}

enable_performance_mode() {
    log "Enabling performance mode..."
    save_pre_gaming_state

    # Set CPU governor to performance
    for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        echo performance > "$gov" 2>/dev/null
    done
    log "CPU governor set to performance"

    # NVIDIA dGPU performance mode
    if command -v nvidia-smi &>/dev/null; then
        sudo -n nvidia-smi -pm 1 2>/dev/null && log "NVIDIA persistence mode enabled"

        local max_power
        max_power=$(nvidia-smi --query-gpu=power.max_limit --format=csv,noheader,nounits 2>/dev/null | head -1 | cut -d'.' -f1)
        if [[ -n "$max_power" && "$max_power" -gt 0 ]]; then
            sudo -n nvidia-smi -pl "$max_power" 2>/dev/null && log "NVIDIA power limit set to ${max_power}W"
        fi

        for nvidia_pci in /sys/bus/pci/devices/*/power/control; do
            if [[ -f "${nvidia_pci%/power/control}/driver" ]]; then
                local drv=$(basename "$(readlink -f "${nvidia_pci%/power/control}/driver")" 2>/dev/null)
                if [[ "$drv" == "nvidia" ]]; then
                    echo on > "$nvidia_pci" 2>/dev/null && log "NVIDIA runtime suspend disabled"
                fi
            fi
        done
    fi

    # Set power profile to performance — sudo -n bypasses the polkit prompt
    # (NOPASSWD allowed for `powerprofilesctl set <profile>` in /etc/sudoers.d/gaming-mode-sysctl)
    if command -v powerprofilesctl &>/dev/null; then
        sudo -n powerprofilesctl set performance 2>/dev/null || \
            powerprofilesctl set performance 2>/dev/null && log "Power profile set to performance"
    fi
}

restore_balanced_mode() {
    log "Restoring pre-Gaming-Mode state..."

    # Read what the user's state actually was before Gaming Mode.
    #
    # A missing saved-state file does NOT mean "guess safe defaults" — it means
    # switch-to-desktop already consumed the file and restored the real values
    # on its way out. Writing powersave/balanced on top of that clobbers a
    # correct restore with a guess, which is wrong on any machine whose normal
    # state is something else (schedutil, or performance on a desktop). So the
    # governor and profile are only touched when we actually know the values.
    local saved_cpu_gov="" saved_pp="" have_saved_state=0
    if [[ -f "$SAVED_STATE_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$SAVED_STATE_FILE"
        saved_cpu_gov="${PRE_GAMING_CPU_GOVERNOR:-}"
        saved_pp="${PRE_GAMING_POWER_PROFILE:-}"
        have_saved_state=1
    fi

    local target_gov="${saved_cpu_gov:-powersave}"
    if (( have_saved_state )); then
        for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
            echo "$target_gov" > "$gov" 2>/dev/null
        done
    fi

    # NVIDIA dGPU restore
    if command -v nvidia-smi &>/dev/null; then
        local default_power
        default_power=$(nvidia-smi --query-gpu=power.default_limit --format=csv,noheader,nounits 2>/dev/null | head -1 | cut -d'.' -f1)
        if [[ -n "$default_power" && "$default_power" -gt 0 ]]; then
            sudo -n nvidia-smi -pl "$default_power" 2>/dev/null
        fi

        for nvidia_pci in /sys/bus/pci/devices/*/power/control; do
            if [[ -f "${nvidia_pci%/power/control}/driver" ]]; then
                local drv=$(basename "$(readlink -f "${nvidia_pci%/power/control}/driver")" 2>/dev/null)
                if [[ "$drv" == "nvidia" ]]; then
                    echo auto > "$nvidia_pci" 2>/dev/null
                fi
            fi
        done

        sudo -n nvidia-smi -pm 0 2>/dev/null
    fi

    # Restore power profile — same rule as the governor above.
    if (( have_saved_state )) && command -v powerprofilesctl &>/dev/null; then
        local target_pp="${saved_pp:-balanced}"
        sudo -n powerprofilesctl set "$target_pp" 2>/dev/null || \
            powerprofilesctl set "$target_pp" 2>/dev/null
    fi

    rm -f "$SAVED_STATE_FILE"
    if (( have_saved_state )); then
        log "Pre-Gaming-Mode state restored (governor=$target_gov profile=${saved_pp:-balanced})"
    else
        log "No saved state to restore (already restored by switch-to-desktop); GPU state reset only"
    fi
}

cleanup() {
    # Guard against re-entry. The trap fires on EXIT *and* on the signal that
    # caused the exit, so on a normal Gaming Mode exit this ran three times in
    # the same second — each later pass finding the saved-state file already
    # deleted by the first.
    [[ -n "${DECKSHIFT_CLEANUP_DONE:-}" ]] && return 0
    DECKSHIFT_CLEANUP_DONE=1

    pkill -f steam-library-mount 2>/dev/null || true
    pkill -f gaming-keybind-monitor 2>/dev/null || true
    sudo -n /usr/local/bin/gamescope-nm-stop 2>/dev/null || true
    restore_balanced_mode
    # switch-to-gaming masks the sleep targets for the hand-over. Only
    # switch-to-desktop (Super+Shift+R) used to unmask them, so leaving through
    # Steam > Exit to Desktop, or Steam quitting or crashing, kept the computer
    # from sleeping until the next reboot. Same three commands as there.
    sudo -n systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
    sudo -n systemctl unmask --runtime sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null || true
    sudo -n systemctl daemon-reload 2>/dev/null || true
    rm -f /tmp/.gaming-session-active
    # greetd has no Relogin=true: if this session ends without a switch (Steam
    # quit or crashed), go back to the desktop instead of the login screen.
    # A no-op after switch-to-desktop or Exit to Desktop, and with SDDM.
    sudo -n /usr/local/bin/gaming-session-switch return 2>/dev/null || true
    if [[ -n "$DECKSHIFT_LOG" ]]; then
        echo "=== gamescope session end ===" >> "$DECKSHIFT_LOG" 2>/dev/null || true
        sync -f "$DECKSHIFT_LOG" 2>/dev/null || sync
    fi
}
trap cleanup EXIT INT TERM

# Enable performance mode immediately on session start
enable_performance_mode

# gamescope-session-plus runs $GAMESCOPE_BIN (default /usr/bin/gamescope) and
# never looks gamescope up on PATH, so the wrapper has to be named here. A
# GAMESCOPE_BIN set in the user's sessions.d/steam is read later and still wins.
if /usr/bin/lspci 2>/dev/null | grep -qi nvidia && [[ -x /usr/local/lib/gamescope-nvidia/gamescope ]]; then
    export GAMESCOPE_BIN=/usr/local/lib/gamescope-nvidia/gamescope
    log "NVIDIA: gamescope runs through $GAMESCOPE_BIN (--force-composition)"
fi

sudo -n /usr/local/bin/gamescope-nm-start 2>/dev/null || {
    log "Warning: Could not start NetworkManager"
}

if [[ -x /usr/local/bin/steam-library-mount ]]; then
    /usr/local/bin/steam-library-mount &
    log "Steam library drive monitor started"
else
    log "Warning: steam-library-mount not found"
fi

echo "gamescope" > /tmp/.gaming-session-active

keybind_ok=true

if ! python3 -c "import evdev" 2>/dev/null; then
    log "WARNING: python-evdev not installed"
    keybind_ok=false
fi

if ! groups | grep -qw input; then
    log "WARNING: User not in 'input' group"
    keybind_ok=false
fi

if $keybind_ok && ! ls /dev/input/event* >/dev/null 2>&1; then
    log "WARNING: No input devices accessible"
    keybind_ok=false
fi

if $keybind_ok; then
    /usr/local/bin/gaming-keybind-monitor &
    log "Keybind monitor started (Super+Shift+R to exit)"
else
    log "Keybind monitor NOT started"
fi

export QT_IM_MODULE=steam
export GTK_IM_MODULE=Steam
export STEAM_DISABLE_AUDIO_DEVICE_SWITCHING=1
export STEAM_ENABLE_VOLUME_HANDLER=1

if command -v stdbuf >/dev/null 2>&1; then
    stdbuf -oL -eL /usr/share/gamescope-session-plus/gamescope-session-plus steam
else
    /usr/share/gamescope-session-plus/gamescope-session-plus steam
fi
rc=$?

exit $rc
NM_WRAPPER

  sudo chmod +x "$nm_wrapper"
  info "Created $nm_wrapper"

  # SDDM Session Entry
  #
  # SDDM (the login/display manager) needs a .desktop file to know about
  # Gaming Mode as a session option. This is what tells SDDM "when you
  # auto-login to the gaming session, run this script." It's placed in
  # /usr/share/wayland-sessions/ alongside the normal Hyprland session.
  info "Creating SDDM session entry..."
  local session_desktop="/usr/share/wayland-sessions/gamescope-session-steam-nm.desktop"

  sudo tee "$session_desktop" > /dev/null << 'SESSION_DESKTOP'
[Desktop Entry]
Name=Gaming Mode (ChimeraOS)
Comment=Steam Big Picture with ChimeraOS gamescope-session
Exec=/usr/local/bin/gamescope-session-nm-wrapper
Type=Application
DesktopNames=gamescope
SESSION_DESKTOP

  info "Created $session_desktop"

  # os-session-select — Steam's "Exit to Desktop" handler
  #
  # When you click Steam > Power > "Exit to Desktop" inside Gaming Mode,
  # Steam calls /usr/lib/os-session-select. On a real Steam Deck this
  # switches to Desktop Mode. Our version does the same thing — it points the
  # display manager (greetd or SDDM) back at Hyprland and restarts it.
  info "Creating session-select script..."
  local os_session_select="/usr/lib/os-session-select"

  sudo tee "$os_session_select" > /dev/null << 'OS_SESSION_SELECT'
#!/bin/bash
rm -f /tmp/.gaming-session-active
sudo -n /usr/local/bin/gaming-session-switch desktop 2>/dev/null || {
  echo "Warning: Failed to update session config"
}
timeout 5 steam -shutdown 2>/dev/null || true
sleep 1
if [[ $(/usr/local/bin/gaming-session-switch dm) == greetd ]]; then
  # The restart runs in its own unit and stops gamescope itself.
  sudo -n /usr/local/bin/gaming-session-switch restart
else
  nohup sudo -n systemctl restart sddm &>/dev/null &
  disown
fi
exit 0
OS_SESSION_SELECT

  sudo chmod +x "$os_session_select"
  info "Created $os_session_select"

  # switch-to-gaming — Called when Super+Shift+S is pressed in Hyprland
  #
  # This script handles the transition from Desktop to Gaming Mode:
  #   1. Masks suspend targets — prevents the system from sleeping when the
  #      monitor briefly disconnects during the display manager restart
  #   2. Points the display manager's autologin at the gaming session
  #   3. Kills any leftover gamescope processes from a previous session
  #   4. Restarts the display manager, which auto-logs into Gaming Mode.
  #      greetd restarts from its own unit; SDDM goes through VT8 first, which
  #      has no getty, so the switch shows black rather than a tty2 login
  info "Creating switch-to-gaming script..."
  local switch_script="/usr/local/bin/switch-to-gaming"

  sudo tee "$switch_script" > /dev/null << 'SWITCH_SCRIPT'
#!/bin/bash
# Opt-in session log for the nosignal.deckshift panel. The flag lives in the
# XDG state dir so it survives this Hyprland session dying at the display
# manager restart.
DECKSHIFT_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/nosignal.deckshift"
DECKSHIFT_CAPTURE="$DECKSHIFT_STATE/capture"
DECKSHIFT_CURRENT="$DECKSHIFT_STATE/current"
if [[ -f "$DECKSHIFT_CAPTURE" ]]; then
  mkdir -p "$DECKSHIFT_STATE"
  DECKSHIFT_LOG="$DECKSHIFT_STATE/session-$(date +%Y%m%d-%H%M%S).log"
  {
    echo "=== DeckShift switch-to-gaming ==="
    echo "started: $(date -Iseconds)"
    echo "user: ${USER:-}"
    ENV_CONF="$HOME/.config/environment.d/gamescope-session-plus.conf"
    if [[ -f "$ENV_CONF" ]]; then
      echo "--- gamescope-session-plus.conf ---"
      cat "$ENV_CONF"
      echo "---"
    fi
  } > "$DECKSHIFT_LOG"
  printf '%s\n' "$DECKSHIFT_LOG" > "$DECKSHIFT_CURRENT"
  shopt -s nullglob
  prune_files=("$DECKSHIFT_STATE"/session-*.log)
  prune_n=${#prune_files[@]}
  if (( prune_n > 10 )); then
    mapfile -t prune_sorted < <(printf '%s\n' "${prune_files[@]}" | sort)
    prune_drop=$(( ${#prune_sorted[@]} - 10 ))
    for (( prune_i = 0; prune_i < prune_drop; prune_i++ )); do
      rm -f "${prune_sorted[prune_i]}"
    done
  fi
  if command -v stdbuf >/dev/null 2>&1; then
    exec > >(stdbuf -oL tee -a "$DECKSHIFT_LOG") 2>&1
  else
    exec > >(tee -a "$DECKSHIFT_LOG") 2>&1
  fi
fi

# Inhibit suspend FIRST - prevents suspend when monitor detaches during switch
sudo -n systemctl mask --runtime sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null
sudo -n /usr/local/bin/gaming-session-switch gaming 2>/dev/null || {
  notify-send -u critical -t 3000 "Gaming Mode" "Failed to update session config" 2>/dev/null || true
}
notify-send -u normal -t 2000 "Gaming Mode" "Switching to Gaming Mode..." 2>/dev/null || true
pkill -9 gamescope 2>/dev/null || true
pkill -9 -f gamescope-session 2>/dev/null || true
sleep 1

# Multi-monitor handling — gamescope-session-plus picks an output by env, but
# with two monitors connected it sometimes lands on the wrong one (or refuses
# to start). If OUTPUT_CONNECTOR_TO_DISABLE is set in the user's env conf,
# disable those connectors via hyprctl while Hyprland is still alive so
# gamescope only sees the gaming display. The disable is runtime-only (no
# config edit) so when the user returns from Gaming Mode the new Hyprland
# reads its static config fresh and the monitor comes back automatically.
ENV_CONF="$HOME/.config/environment.d/gamescope-session-plus.conf"
if [[ -f "$ENV_CONF" ]]; then
  TO_DISABLE=$(awk -F= '$1=="OUTPUT_CONNECTOR_TO_DISABLE" { sub(/^[^=]*=/,""); v=$0 } END { print v }' "$ENV_CONF")
  if [[ -n "$TO_DISABLE" ]]; then
    IFS=',' read -ra DISABLE_LIST <<< "$TO_DISABLE"
    for conn in "${DISABLE_LIST[@]}"; do
      conn="${conn// /}"
      [[ -z "$conn" ]] && continue
      hyprctl keyword monitor "${conn},disable" 2>/dev/null || true
    done
    sleep 0.5
  fi
fi

sudo -n /usr/local/bin/gaming-session-switch restart
SWITCH_SCRIPT

  sudo chmod +x "$switch_script"
  info "Created $switch_script"

  # switch-to-desktop — Called when Super+Shift+R is pressed in Gaming Mode
  #
  # This script handles the transition back from Gaming to Desktop Mode:
  #   1. Unmasks suspend targets (re-enables sleep/hibernate)
  #   2. Restores Bluetooth (disabled during gaming to reduce interference)
  #   3. Gracefully shuts down Steam (timeout 5s, then force kill)
  #   4. Kills gamescope with SIGTERM first, then SIGKILL if it won't die
  #   5. Points the display manager back at the Hyprland session
  #   6. Restarts it, which auto-logs into Desktop Mode
  info "Creating switch-to-desktop script..."
  local switch_desktop_script="/usr/local/bin/switch-to-desktop"

  sudo tee "$switch_desktop_script" > /dev/null << 'SWITCH_DESKTOP'
#!/bin/bash
if [[ ! -f /tmp/.gaming-session-active ]]; then
  exit 0
fi
rm -f /tmp/.gaming-session-active

# Marker for the next Hyprland startup — tells deckshift-portal-recovery that
# we are returning from Gaming Mode and the xdg-desktop-portal stack needs a
# kick. /tmp survives the session switch; /run/user does not.
#
# This MUST be written before anything below touches gamescope. This script
# runs inside the gamescope session's scope (sddm-helper or greetd -> wrapper ->
# gaming-keybind-monitor -> here), so the `pkill gamescope` further down ends
# the very session it lives in: the wrapper exits, the display manager closes the session and
# systemd tears the scope down, killing this script with it. Written at the end
# (where it used to live) the touch was never reached, so the recovery helper
# saw no marker and no-oped on every single return.
touch /tmp/.deckshift-just-returned 2>/dev/null || true

# SYNCHRONOUS POWER RESTORE — done first because the trap-based restore in
# gamescope-session-nm-wrapper can be SIGKILL'd by the display manager restart
# before it completes, leaving CPU governor / power profile stuck at
# "performance". Reading the saved-state file first guarantees the user's
# pre-Gaming-Mode values are restored even if the wrapper's trap dies.
SAVED_STATE_FILE="$HOME/.cache/deckshift/saved-state"
if [[ -f "$SAVED_STATE_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$SAVED_STATE_FILE"
  for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    echo "${PRE_GAMING_CPU_GOVERNOR:-powersave}" > "$gov" 2>/dev/null
  done
  if command -v powerprofilesctl &>/dev/null && [[ -n "${PRE_GAMING_POWER_PROFILE:-}" ]]; then
    sudo -n powerprofilesctl set "$PRE_GAMING_POWER_PROFILE" 2>/dev/null || \
      powerprofilesctl set "$PRE_GAMING_POWER_PROFILE" 2>/dev/null
  fi
  rm -f "$SAVED_STATE_FILE"
fi

# Unmask both /etc and /run masking symlinks (the gaming-mode mask uses
# --runtime, which lives in /run; some systemd versions don't clear it via
# plain `unmask`). Then daemon-reload so logind's CanSuspend cache refreshes
# — without this, `systemctl suspend` returns "Access denied" via polkit even
# though the masks are gone.
sudo -n systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null
sudo -n systemctl unmask --runtime sleep.target suspend.target hibernate.target hybrid-sleep.target 2>/dev/null
sudo -n systemctl daemon-reload 2>/dev/null
sudo -n /usr/local/bin/gaming-session-switch desktop 2>/dev/null || true

# Re-enable Bluetooth
sudo -n /usr/bin/rfkill unblock bluetooth 2>/dev/null || true
sudo -n /usr/bin/systemctl start bluetooth.service 2>/dev/null || true

timeout 5 steam -shutdown 2>/dev/null || true
sleep 1

# greetd has no Relogin=true to bring the desktop back once gamescope dies, and
# killing gamescope ends this script's own session. So the restart is asked for
# first: it runs in its own unit, stops greetd (and with it this session),
# waits for gamescope to let go of the GPU and logs into the desktop.
if [[ $(/usr/local/bin/gaming-session-switch dm) == greetd ]]; then
  sudo -n /usr/local/bin/gaming-session-switch restart
  exit 0
fi

pkill -TERM gamescope 2>/dev/null || true
pkill -TERM -f gamescope-session 2>/dev/null || true

for _ in {1..6}; do
  pgrep -x gamescope >/dev/null 2>&1 || break
  sleep 0.5
done

if pgrep -x gamescope >/dev/null 2>&1; then
  pkill -9 gamescope 2>/dev/null || true
  pkill -9 -f gamescope-session 2>/dev/null || true
fi

sleep 2

# Fallback return path (SDDM). On a stock DeckShift install these lines are
# normally never reached: killing gamescope above ends this script's own SDDM
# session scope, and SDDM's `Relogin=true` (written by the installer into
# /etc/sddm.conf.d/zz-gaming-session.conf) logs straight back into the session
# name `gaming-session-switch desktop` already selected, so the desktop returns
# without any help from here.
#
# They are kept for installs where the session does not end on its own —
# without them the user would be left staring at gamescope's dead output. Do
# not background/disown the restart to "make it survive": on a Relogin=true
# system it would then fire a second time and kill the Hyprland session that
# just came up.
# Atomic restart — stop+start (with stop and start as separate sudo calls)
# was unreliable: stop/start aren't NOPASSWD-allowed individually (only
# `restart` is), and the disowned `start` could be killed by session teardown
# before SDDM actually came back up, leaving the user on a black screen.
# gaming-session-switch restart does VT8 and the restart for SDDM.
sudo -n /usr/local/bin/gaming-session-switch restart
exit 0
SWITCH_DESKTOP

  sudo chmod +x "$switch_desktop_script"
  info "Created $switch_desktop_script"

  # Keybind Monitor — Python daemon for Super+Shift+R in Gaming Mode
  #
  # Inside Gamescope, Hyprland isn't running so its keybinds don't work.
  # This Python script uses python-evdev to read raw keyboard input directly
  # from /dev/input/event* devices, bypassing the compositor entirely.
  #
  # It uses Linux's selector (epoll) interface to efficiently monitor multiple
  # keyboard devices simultaneously without busy-waiting. When it detects
  # Super+Shift+R, it calls switch-to-desktop to return to Hyprland.
  #
  # The user must be in the "input" group to read /dev/input/ devices.
  info "Creating gaming mode keybind monitor..."
  local keybind_monitor="/usr/local/bin/gaming-keybind-monitor"

  sudo tee "$keybind_monitor" > /dev/null << 'KEYBIND_MONITOR'
#!/usr/bin/env python3
import sys
import subprocess
import time
import syslog

def log(msg, error=False):
    print(msg, file=sys.stderr if error else sys.stdout)
    syslog.syslog(syslog.LOG_ERR if error else syslog.LOG_INFO, msg)

syslog.openlog("gaming-keybind-monitor", syslog.LOG_PID)

try:
    import evdev
    from evdev import ecodes
except ImportError:
    log("FATAL: python-evdev not installed", error=True)
    sys.exit(1)

def find_keyboards():
    keyboards = []
    devices_checked = 0
    permission_errors = 0
    for path in evdev.list_devices():
        devices_checked += 1
        try:
            device = evdev.InputDevice(path)
            caps = device.capabilities()
            if ecodes.EV_KEY in caps:
                keys = caps[ecodes.EV_KEY]
                if ecodes.KEY_A in keys and ecodes.KEY_R in keys:
                    keyboards.append(device)
        except PermissionError:
            permission_errors += 1
        except Exception:
            continue
    if permission_errors > 0 and not keyboards:
        log(f"FATAL: Permission denied on {permission_errors}/{devices_checked} input devices.", error=True)
    return keyboards

def monitor_keyboards(keyboards):
    meta_pressed = False
    shift_pressed = False
    from selectors import DefaultSelector, EVENT_READ
    selector = DefaultSelector()
    for kbd in keyboards:
        selector.register(kbd, EVENT_READ)
    log(f"Monitoring {len(keyboards)} keyboard(s) for Super+Shift+R...")
    try:
        while True:
            for key, mask in selector.select():
                device = key.fileobj
                try:
                    for event in device.read():
                        if event.type != ecodes.EV_KEY:
                            continue
                        if event.code in (ecodes.KEY_LEFTMETA, ecodes.KEY_RIGHTMETA):
                            meta_pressed = event.value > 0
                        elif event.code in (ecodes.KEY_LEFTSHIFT, ecodes.KEY_RIGHTSHIFT):
                            shift_pressed = event.value > 0
                        elif event.code == ecodes.KEY_R and event.value == 1:
                            if meta_pressed and shift_pressed:
                                log("Super+Shift+R detected! Switching to desktop...")
                                subprocess.run(['/usr/local/bin/switch-to-desktop'])
                                return
                except Exception as e:
                    log(f"Read error: {e}", error=True)
                    continue
    except KeyboardInterrupt:
        pass
    finally:
        selector.close()

def main():
    time.sleep(2)
    keyboards = find_keyboards()
    if not keyboards:
        log("FATAL: No accessible keyboards found!", error=True)
        sys.exit(1)
    monitor_keyboards(keyboards)

if __name__ == '__main__':
    main()
KEYBIND_MONITOR

  sudo chmod +x "$keybind_monitor"
  info "Created $keybind_monitor"

  # Portal Recovery Helper — runs at every Hyprland startup
  #
  # Symptom: after returning from Gaming Mode, "Share screen" in Chromium /
  # Firefox does nothing at all — the source picker never appears. Sharing a
  # tab still works, because tab capture bypasses the portal entirely.
  #
  # Cause (measured on Omarchy 4.0.0 / xdg-desktop-portal 1.22.1): the portal
  # teardown at session exit is correct — every portal unit is
  # PartOf=graphical-session.target and stops cleanly. Two seconds later,
  # while the gamescope session is coming up, *Steam* D-Bus-activates
  # xdg-desktop-portal. That instance starts with almost no environment (its
  # entire /proc/PID/environ is `XDG_RUNTIME_DIR=/run/user/1000` — no
  # XDG_CURRENT_DESKTOP, no WAYLAND_DISPLAY), so it cannot match a backend
  # from portals.conf and logs "Choosing gtk.portal ... as a last-resort
  # fallback"; the GTK backend then dies with "cannot open display".
  #
  # When Hyprland comes back that frontend is still `active`, so nothing
  # restarts it. It never re-reads portals.conf, never learns
  # XDG_CURRENT_DESKTOP=Hyprland, and therefore never activates
  # xdg-desktop-portal-hyprland — which stays `inactive (dead)` for the rest
  # of the session, leaving no screencast backend at all.
  #
  # It survives because the user manager is never torn down: the gamescope
  # session runs as the same user, so user@UID.service keeps running even
  # with Linger=no. For the same reason the pipewire graph is untouched by
  # the round-trip, which is why this helper no longer restarts it.
  #
  # The fix is to restart the *frontend*; it then re-activates the Hyprland
  # backend by itself. The helper triggers on the marker dropped by
  # switch-to-desktop, or — so a lost marker cannot silently disable the whole
  # mechanism — on directly detecting a poisoned frontend. No trigger = no-op.
  info "Creating portal recovery helper..."
  local portal_recovery="/usr/local/bin/deckshift-portal-recovery"

  sudo tee "$portal_recovery" > /dev/null << 'PORTAL_RECOVERY'
#!/bin/bash
# DeckShift — repair the xdg-desktop-portal stack after Gaming Mode.
# See the comment above this heredoc in deckshift.sh for the full analysis.

marker=/tmp/.deckshift-just-returned
returned=0
if [[ -f $marker ]]; then
  returned=1
  rm -f "$marker"
fi

# Wait for uwsm/Hyprland to publish the session env to the user manager,
# rather than guessing with a fixed sleep.
for _ in {1..20}; do
  systemctl --user show-environment 2>/dev/null \
    | grep -q '^HYPRLAND_INSTANCE_SIGNATURE=' && break
  sleep 0.5
done

# A healthy xdg-desktop-portal inherits XDG_CURRENT_DESKTOP from the session
# and, under Hyprland, the current HYPRLAND_INSTANCE_SIGNATURE. One activated
# by Steam inside gamescope has neither.
#
# Checking the frontend's own environment rather than "frontend up, backend
# down" matters: the latter is briefly true during every normal login, while
# this signature is unambiguous and never fires on a clean boot.
portal_poisoned() {
  local pid xdp_his
  pid=$(systemctl --user show -p MainPID --value xdg-desktop-portal.service 2>/dev/null)
  [[ -n $pid && $pid != 0 && -r /proc/$pid/environ ]] || return 1

  tr '\0' '\n' < "/proc/$pid/environ" | grep -q '^XDG_CURRENT_DESKTOP=' || return 0

  if [[ -n ${HYPRLAND_INSTANCE_SIGNATURE:-} ]]; then
    xdp_his=$(tr '\0' '\n' < "/proc/$pid/environ" \
              | sed -n 's/^HYPRLAND_INSTANCE_SIGNATURE=//p')
    [[ $xdp_his != "$HYPRLAND_INSTANCE_SIGNATURE" ]] && return 0
  fi
  return 1
}

if (( ! returned )) && ! portal_poisoned; then
  exit 0
fi

# Push the live session vars into the systemd/D-Bus activation environment.
# HYPRLAND_INSTANCE_SIGNATURE is included deliberately: Omarchy's screen-share
# picker (hyprland-preview-share-picker, wired up via xdph.conf's
# custom_picker_binary) opens the Hyprland IPC socket itself and exits without
# ever drawing a window if that variable is missing.
VARS="WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE XDG_SESSION_DESKTOP HYPRLAND_INSTANCE_SIGNATURE"
# shellcheck disable=SC2086
systemctl --user import-environment $VARS 2>/dev/null || true
# shellcheck disable=SC2086
dbus-update-activation-environment --systemd $VARS 2>/dev/null || true

# Stop the backends, then restart the frontend. On restart it re-reads
# portals.conf with a correct XDG_CURRENT_DESKTOP and D-Bus-activates the
# Hyprland backend. The GTK backend is included because gamescope-side
# activation leaves it failed ("cannot open display", status=1/FAILURE), and
# it is the fallback for every interface xdph does not implement
# (hyprland-portals.conf: default=hyprland;gtk).
systemctl --user stop \
  xdg-desktop-portal-hyprland.service \
  xdg-desktop-portal-gtk.service 2>/dev/null || true
systemctl --user reset-failed \
  xdg-desktop-portal.service \
  xdg-desktop-portal-hyprland.service \
  xdg-desktop-portal-gtk.service 2>/dev/null || true
systemctl --user restart xdg-desktop-portal.service 2>/dev/null || true

# Nudge the Hyprland backend up in case nothing has requested a portal yet.
sleep 1
systemctl --user start xdg-desktop-portal-hyprland.service 2>/dev/null || true
PORTAL_RECOVERY

  sudo chmod +x "$portal_recovery"
  info "Created $portal_recovery"

  # Hyprland autostart hook for portal recovery. Omarchy 4's Lua config
  # provider ignores autostart.conf, so wire through autostart.lua when it
  # exists; fall back to the legacy exec-once on pre-4 installs.
  local hypr_autostart_lua="${user_home}/.config/hypr/autostart.lua"
  local hypr_autostart="${user_home}/.config/hypr/autostart.conf"
  if [[ -f "$hypr_autostart_lua" ]]; then
    if grep -q "deckshift-portal-recovery" "$hypr_autostart_lua" 2>/dev/null; then
      info "Portal recovery already wired into autostart.lua"
    else
      sudo -u "$current_user" tee -a "$hypr_autostart_lua" > /dev/null << 'HYPR_PORTAL_LUA'

-- DeckShift — restart xdg-desktop-portal stack after returning from Gaming Mode
o.launch_on_start("/usr/local/bin/deckshift-portal-recovery")
HYPR_PORTAL_LUA
      info "Added portal recovery launch_on_start to $hypr_autostart_lua"
    fi
  elif [[ -f "$hypr_autostart" ]]; then
    if grep -q "deckshift-portal-recovery" "$hypr_autostart" 2>/dev/null; then
      info "Portal recovery already wired into autostart.conf"
    else
      sudo -u "$current_user" tee -a "$hypr_autostart" > /dev/null << 'HYPR_PORTAL'

# DeckShift — restart xdg-desktop-portal stack after returning from Gaming Mode
exec-once = /usr/local/bin/deckshift-portal-recovery
HYPR_PORTAL
      info "Added portal recovery exec-once to $hypr_autostart"
    fi
  else
    warn "No autostart.lua or autostart.conf under ${user_home}/.config/hypr — portal recovery not auto-wired"
    warn "Add manually to autostart.lua: o.launch_on_start(\"/usr/local/bin/deckshift-portal-recovery\")"
  fi

  # Display Manager Session Switching
  #
  # Gaming Mode is a separate login session, so switching means telling the
  # display manager which session to auto-login into next and restarting it.
  # Omarchy 4.6 replaced SDDM with greetd; older installs still run SDDM. The
  # gaming-session-switch helper below handles both, picking whichever one is
  # display-manager.service at the time it runs.
  #
  # SDDM: /etc/sddm.conf.d/zz-gaming-session.conf holds an [Autologin] block
  # whose Session= the helper flips between hyprland-uwsm and
  # gamescope-session-steam-nm. Relogin=true brings the session back after the
  # restart. The "zz-" prefix makes it load last and override other autologin
  # settings.
  #
  # greetd: greetd has no session selection. Its [initial_session] (autologin)
  # runs one command, once per boot (tracked by /run/greetd.run). The helper
  # swaps that command between the desktop session Omarchy wrote and
  # /usr/local/bin/deckshift-gaming-session, deletes the runfile and restarts
  # greetd from a transient systemd unit, so the restart survives the session
  # it ends. Without autologin configured, a temporary [initial_session] is
  # added for Gaming Mode and removed again on the way back to the desktop.
  local display_manager
  display_manager=$(systemctl show -p Id --value display-manager.service 2>/dev/null)
  local sddm_gaming_conf="/etc/sddm.conf.d/zz-gaming-session.conf"

  case "$display_manager" in
    greetd.service)
      info "Display manager: greetd"
      sudo install -d -m 755 /var/lib/deckshift
      if [[ -f "$sddm_gaming_conf" ]]; then
        # Left over from an SDDM-era install. SDDM is no longer the display
        # manager, so this file does nothing but mislead.
        sudo rm -f "$sddm_gaming_conf"
        info "Removed $sddm_gaming_conf (SDDM is no longer the display manager)"
      fi
      ;;
    sddm.service)
      info "Display manager: SDDM"
      info "Creating SDDM session switching config..."

      local autologin_user="$current_user"
      if [[ -f /etc/sddm.conf.d/autologin.conf ]]; then
        autologin_user=$(sed -n 's/^User=//p' /etc/sddm.conf.d/autologin.conf 2>/dev/null | head -1)
        [[ -z "$autologin_user" ]] && autologin_user="$current_user"
      fi

      sudo tee "$sddm_gaming_conf" > /dev/null << SDDM_GAMING
[Autologin]
User=${autologin_user}
Session=hyprland-uwsm
Relogin=true
SDDM_GAMING

      info "Created $sddm_gaming_conf"
      ;;
    *)
      warn "No supported display manager found (display-manager.service is '${display_manager:-none}')"
      warn "Gaming Mode switching needs greetd or SDDM; the scripts are installed but switching will fail"
      ;;
  esac

  # greetd's autologin command while Gaming Mode is selected. It plays the
  # part of gamescope-session-steam-nm.desktop, which only SDDM reads.
  local greetd_gaming_session="/usr/local/bin/deckshift-gaming-session"
  sudo tee "$greetd_gaming_session" > /dev/null << 'GREETD_GAMING_SESSION'
#!/bin/bash
# greetd's [initial_session] command while DeckShift's Gaming Mode is selected.
# It stands in for gamescope-session-steam-nm.desktop, which only SDDM reads:
# the session identity SDDM took from that file is set here. greetd runs this
# on the login console, so its output goes to the journal instead.
export XDG_SESSION_TYPE="${XDG_SESSION_TYPE:-wayland}"
export XDG_CURRENT_DESKTOP=gamescope
export XDG_SESSION_DESKTOP=gamescope
exec systemd-cat --identifier=deckshift-session /usr/local/bin/gamescope-session-nm-wrapper
GREETD_GAMING_SESSION
  sudo chmod 755 "$greetd_gaming_session"
  info "Created $greetd_gaming_session"

  info "Creating session switching helper script..."
  local session_helper="/usr/local/bin/gaming-session-switch"

  sudo tee "$session_helper" > /dev/null << 'SESSION_HELPER'
#!/bin/bash
# DeckShift session switching. Everything but `dm` runs as root, through the
# NOPASSWD rule in /etc/sudoers.d/gaming-session-switch.
#
#   gaming-session-switch gaming    log into Gaming Mode on the next login
#   gaming-session-switch desktop   log into the desktop on the next login
#   gaming-session-switch restart   restart the display manager into that session
#   gaming-session-switch return    back to the desktop when a Gaming Mode
#                                   session ended without switching (greetd)
#   gaming-session-switch dm        print the display manager: greetd, sddm, none
#
# Works with greetd (Omarchy 4.6 and later) and SDDM (earlier Omarchy), going by
# whichever unit display-manager.service points at.

set -uo pipefail

SDDM_CONF=/etc/sddm.conf.d/zz-gaming-session.conf
GREETD_CONF=/etc/greetd/config.toml
GREETD_RUNFILE=/run/greetd.run
STATE_DIR=/var/lib/deckshift
DESKTOP_CMD_FILE=$STATE_DIR/greetd-desktop-command
GAMING_CMD=/usr/local/bin/deckshift-gaming-session
OMARCHY_DESKTOP_CMD=/usr/share/omarchy/default/splash/login-session
TEMP_MARK="# deckshift: temporary autologin for Gaming Mode"
HANDOFF_UNIT=deckshift-session-handoff

die() { echo "gaming-session-switch: $*" >&2; exit 1; }

display_manager() {
  case $(systemctl show -p Id --value display-manager.service 2>/dev/null) in
    greetd.service) echo greetd ;;
    sddm.service) echo sddm ;;
    *) echo none ;;
  esac
}

# ------------------------------------------------------------------- greetd

# A key of one section of config.toml, unquoted. greetd's config is written by
# omarchy-system-login (or by hand) as plain `key = "value"` lines.
greetd_get() { # greetd_get <section> <key>
  awk -v sec="[$1]" -v key="$2" '
    /^[[:space:]]*\[/ { in_sec = ($0 ~ "^[[:space:]]*\\" sec "[[:space:]]*$"); next }
    in_sec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, "")
      gsub(/^"|"$/, ""); print; exit
    }' "$GREETD_CONF"
}

greetd_has_initial() {
  grep -Eq '^[[:space:]]*\[initial_session\][[:space:]]*$' "$GREETD_CONF"
}

# Write config.toml in one rename, so greetd never reads half a file.
greetd_write() { # stdin: the new config
  local tmp
  tmp=$(mktemp "$GREETD_CONF.deckshift.XXXXXX") || die "cannot write next to $GREETD_CONF"
  cat >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$GREETD_CONF"
}

greetd_set_initial_command() { # greetd_set_initial_command <command>
  local cmd=$1
  awk -v cmd="$cmd" '
    /^[[:space:]]*\[/ { in_sec = ($0 ~ /^[[:space:]]*\[initial_session\][[:space:]]*$/) }
    in_sec && /^[[:space:]]*command[[:space:]]*=/ { print "command = \"" cmd "\""; next }
    { print }' "$GREETD_CONF" | greetd_write
}

greetd_gaming() {
  [[ -f $GREETD_CONF ]] || die "$GREETD_CONF not found"
  if greetd_has_initial; then
    local current
    current=$(greetd_get initial_session command)
    [[ $current == "$GAMING_CMD" ]] && return 0
    # Remember the desktop session autologin ran, to put it back later.
    install -d -m 755 "$STATE_DIR"
    printf '%s\n' "$current" >"$DESKTOP_CMD_FILE"
    greetd_set_initial_command "$GAMING_CMD"
  else
    # No autologin configured: add one just for Gaming Mode, as SDDM's
    # [Autologin] block did, and take it out again in greetd_desktop.
    local user=${SUDO_USER:-}
    [[ -n $user && $user != root ]] || die "no user to log into Gaming Mode (run through sudo)"
    { cat "$GREETD_CONF"
      printf '\n%s\n[initial_session]\ncommand = "%s"\nuser = "%s"\n' "$TEMP_MARK" "$GAMING_CMD" "$user"
    } | greetd_write
  fi
}

greetd_desktop() {
  [[ -f $GREETD_CONF ]] || return 0
  if grep -Fxq "$TEMP_MARK" "$GREETD_CONF"; then
    # Drop the marker and the [initial_session] block it introduced.
    awk -v mark="$TEMP_MARK" '
      $0 == mark { skip = 1; next }
      skip && /^[[:space:]]*\[/ && !/^[[:space:]]*\[initial_session\]/ { skip = 0 }
      !skip { print }' "$GREETD_CONF" | cat -s | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' | greetd_write
    return 0
  fi
  greetd_has_initial || return 0
  [[ $(greetd_get initial_session command) == "$GAMING_CMD" ]] || return 0
  local desktop=""
  [[ -s $DESKTOP_CMD_FILE ]] && desktop=$(<"$DESKTOP_CMD_FILE")
  if [[ -z $desktop || $desktop == "$GAMING_CMD" ]]; then
    desktop=$OMARCHY_DESKTOP_CMD
  fi
  greetd_set_initial_command "$desktop"
}

greetd_is_gaming() {
  [[ -f $GREETD_CONF ]] && greetd_has_initial &&
    [[ $(greetd_get initial_session command) == "$GAMING_CMD" ]]
}

# Hand the seat to the session now selected. Runs inside its own transient
# unit (see greetd_restart): stopping greetd ends the session that asked for
# the switch, and everything in that session's scope goes with it.
greetd_handoff() {
  # Whose compositor to wait for: the user on seat0 (the session being left),
  # read before greetd stops and takes the session with it. A temporary
  # Gaming Mode autologin is already gone from the config by now.
  local user
  user=$(loginctl list-sessions --no-legend 2>/dev/null | awk '$4 == "seat0" && $3 != "greeter" { print $3; exit }')
  [[ -n $user ]] || user=$(greetd_get initial_session user)

  systemctl stop greetd.service

  # The session's compositor can outlive greetd for a moment. Gamescope and
  # Hyprland both hold the GPU, so the next one cannot start until they let go.
  if [[ -n $user ]]; then
    local _
    for _ in {1..10}; do
      pgrep -u "$user" -x 'gamescope|gamescope-wl|Hyprland' >/dev/null || break
      sleep 0.5
    done
    pkill -TERM -u "$user" -x 'gamescope|gamescope-wl|Hyprland' 2>/dev/null
    for _ in {1..6}; do
      pgrep -u "$user" -x 'gamescope|gamescope-wl|Hyprland' >/dev/null || break
      sleep 0.5
    done
    pkill -KILL -u "$user" -x 'gamescope|gamescope-wl|Hyprland' 2>/dev/null
  fi

  # greetd runs [initial_session] only when the runfile is missing.
  rm -f "$GREETD_RUNFILE"
  systemctl reset-failed greetd.service 2>/dev/null
  systemctl start greetd.service
}

greetd_restart() {
  # One handoff at a time: a second request while one runs would stop the
  # session the first one just started.
  if systemctl is-active --quiet "$HANDOFF_UNIT.service"; then
    return 0
  fi
  systemctl reset-failed "$HANDOFF_UNIT.service" 2>/dev/null
  systemd-run --unit="$HANDOFF_UNIT" --collect --quiet --no-block \
    --description="DeckShift: switch the greetd session" \
    /usr/local/bin/gaming-session-switch __handoff
}

# --------------------------------------------------------------------- SDDM

sddm_set() { # sddm_set <session>
  [[ -f $SDDM_CONF ]] || die "config file not found: $SDDM_CONF"
  sed -i "s/^Session=.*/Session=$1/" "$SDDM_CONF"
}

sddm_restart() {
  # VT8 has no getty, so the switch shows black rather than a tty2 login.
  chvt 8 2>/dev/null || true
  sleep 0.3
  systemctl restart sddm.service
}

# --------------------------------------------------------------------- main

dm=$(display_manager)

case "${1:-}" in
  dm)
    echo "$dm"
    ;;
  gaming)
    case $dm in
      greetd) greetd_gaming ;;
      sddm) sddm_set gamescope-session-steam-nm ;;
      *) die "no supported display manager (greetd or SDDM)" ;;
    esac
    echo "Session set to: gaming mode"
    ;;
  desktop)
    case $dm in
      greetd) greetd_desktop ;;
      sddm) sddm_set hyprland-uwsm ;;
      *) die "no supported display manager (greetd or SDDM)" ;;
    esac
    echo "Session set to: desktop mode"
    ;;
  restart)
    case $dm in
      greetd) greetd_restart ;;
      sddm) sddm_restart ;;
      *) die "no supported display manager (greetd or SDDM)" ;;
    esac
    ;;
  return)
    # greetd has no Relogin=true: a Gaming Mode session that ends on its own
    # (Steam quit or crashed) would leave the login screen. Not while the
    # machine shuts down, so a reboot from Gaming Mode boots back into it, as
    # it does with SDDM.
    [[ $dm == greetd ]] || exit 0
    greetd_is_gaming || exit 0
    case $(systemctl is-system-running 2>/dev/null) in
      stopping) exit 0 ;;
    esac
    greetd_desktop
    greetd_restart
    ;;
  __handoff)
    [[ $dm == greetd ]] || exit 0
    # Only from the transient unit greetd_restart starts, never straight
    # through the sudo rule: a process can't move itself into that unit's
    # cgroup.
    grep -q "/$HANDOFF_UNIT\.service\$" /proc/self/cgroup ||
      die "__handoff runs only from $HANDOFF_UNIT.service"
    greetd_handoff
    ;;
  *)
    echo "Usage: $0 {gaming|desktop|restart|return|dm}" >&2
    exit 1
    ;;
esac
SESSION_HELPER

  sudo chmod +x "$session_helper"
  info "Created $session_helper"

  # Sudoers Rules for Session Switching
  #
  # The session switching scripts need to run several commands as root
  # (restart SDDM, start/stop NetworkManager, control Bluetooth, etc.).
  # These sudoers rules allow members of the "video" and "wheel" groups
  # to run ONLY these specific commands without a password.
  #
  # This is much safer than giving blanket NOPASSWD sudo — each rule
  # is scoped to a specific binary path. An attacker can't leverage
  # these rules to run arbitrary commands as root.
  local sudoers_session="/etc/sudoers.d/gaming-session-switch"

  if [[ -f "$sudoers_session" ]]; then
    info "Removing old sudoers rules to update..."
    sudo rm -f "$sudoers_session"
  fi

  info "Creating sudoers rules for session switching..."

  local switch_output
  switch_output=$(sudo tee "$sudoers_session" << 'SUDOERS_SWITCH' 2>&1
%video ALL=(ALL) NOPASSWD: /usr/local/bin/gaming-session-switch
%video ALL=(ALL) NOPASSWD: /usr/bin/systemctl restart sddm
%video ALL=(ALL) NOPASSWD: /usr/bin/chvt
%video ALL=(ALL) NOPASSWD: /usr/bin/systemctl mask --runtime sleep.target suspend.target hibernate.target hybrid-sleep.target
%video ALL=(ALL) NOPASSWD: /usr/bin/systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target
%video ALL=(ALL) NOPASSWD: /usr/bin/systemctl unmask --runtime sleep.target suspend.target hibernate.target hybrid-sleep.target
%video ALL=(ALL) NOPASSWD: /usr/bin/systemctl daemon-reload
%wheel ALL=(ALL) NOPASSWD: /usr/bin/systemctl start NetworkManager.service
%wheel ALL=(ALL) NOPASSWD: /usr/bin/systemctl stop NetworkManager.service
%video ALL=(ALL) NOPASSWD: /usr/bin/systemctl start bluetooth.service
%video ALL=(ALL) NOPASSWD: /usr/bin/rfkill unblock bluetooth
%wheel ALL=(ALL) NOPASSWD: /usr/local/bin/gamescope-nm-start
%wheel ALL=(ALL) NOPASSWD: /usr/local/bin/gamescope-nm-stop
SUDOERS_SWITCH
)
  local switch_exit=$?

  if [[ $switch_exit -eq 0 ]]; then
    sudo chmod 0440 "$sudoers_session"
    info "Sudoers rules created successfully"
  else
    err "Failed to create sudoers file (exit code: $switch_exit)"
  fi

  info "Adding Hyprland keybind..."
  local hypr_bindings_lua="${user_home}/.config/hypr/bindings.lua"
  local hypr_bindings_conf="${user_home}/.config/hypr/bindings.conf"

  if [[ -f "$hypr_bindings_lua" ]]; then
    # Omarchy 4: bindings live in Lua; bindings.conf is ignored. Omarchy's
    # defaults claim SUPER+SHIFT+S, and duplicate Hyprland binds BOTH fire,
    # so the default must be unbound before taking the key.
    if grep -q "switch-to-gaming" "$hypr_bindings_lua" 2>/dev/null; then
      info "Gaming Mode keybind already exists in bindings.lua"
    else
      sudo -u "$current_user" tee -a "$hypr_bindings_lua" > /dev/null << 'HYPR_GAMING_LUA'

-- DeckShift — reclaim SUPER+SHIFT+S from the Omarchy default, bind Gaming Mode
hl.unbind("SUPER + SHIFT + S")
o.bind("SUPER + SHIFT + S", "Gaming Mode", "/usr/local/bin/switch-to-gaming")
HYPR_GAMING_LUA
      info "Added Gaming Mode keybind to bindings.lua"
    fi
  elif [[ -f "$hypr_bindings_conf" ]]; then
    if grep -q "switch-to-gaming" "$hypr_bindings_conf" 2>/dev/null; then
      info "Gaming Mode keybind already exists in bindings.conf"
    else
      cat >> "$hypr_bindings_conf" << 'HYPR_GAMING'

bindd = SUPER SHIFT, S, Gaming Mode, exec, /usr/local/bin/switch-to-gaming
HYPR_GAMING
      info "Added Gaming Mode keybind to bindings.conf"
    fi
  else
    warn "No bindings.lua or bindings.conf under ${user_home}/.config/hypr - skipping keybind setup"
    warn "Add manually to bindings.lua: o.bind(\"SUPER + SHIFT + S\", \"Gaming Mode\", \"/usr/local/bin/switch-to-gaming\")"
  fi

  info "Steam compatibility scripts provided by gamescope-session-steam-git"

  info "Verifying NetworkManager integration..."
  echo ""

  local nm_test_ok=true
  local iwd_was_active=false
  systemctl is-active --quiet iwd.service && iwd_was_active=true

  if ! systemctl is-active --quiet NetworkManager.service; then
    info "Testing NetworkManager startup..."
    if sudo systemctl start NetworkManager.service 2>/dev/null; then
      sleep 2
      if nmcli general status &>/dev/null; then
        info "NetworkManager started successfully"
        if nmcli general status 2>/dev/null | grep -qE "connected|connecting"; then
          info "NetworkManager can see network - Steam network access should work"
        else
          warn "NetworkManager running but shows disconnected"
          warn "This is expected if iwd/systemd-networkd manages your connection"
          info "Steam should still be able to use the network via D-Bus"
        fi
        sudo systemctl stop NetworkManager.service 2>/dev/null || true
        if $iwd_was_active; then
          info "Restoring iwd WiFi connection..."
          sudo systemctl restart iwd.service 2>/dev/null || true
          sleep 2
        fi
      else
        nm_test_ok=false
        err "NetworkManager started but nmcli not responding"
        sudo systemctl stop NetworkManager.service 2>/dev/null || true
        if $iwd_was_active; then
          sudo systemctl restart iwd.service 2>/dev/null || true
        fi
      fi
    else
      nm_test_ok=false
      err "Failed to start NetworkManager for testing"
    fi
  else
    info "NetworkManager already running - integration should work"
  fi

  echo ""
  echo "================================================================"
  echo "  SESSION SWITCHING CONFIGURED (ChimeraOS)"
  echo "================================================================"
  echo ""
  echo "  Usage:"
  echo "    - Press Super+Shift+S in Hyprland to switch to Gaming Mode"
  echo "    - Press Super+Shift+R in Gaming Mode to return to Hyprland"
  echo "    - (Steam's Power > Exit to Desktop also works as fallback)"
  echo ""
  echo "  ChimeraOS packages installed:"
  echo "    - gamescope-session-git (base session framework)"
  echo "    - gamescope-session-steam-git (Steam session)"
  echo ""
  echo "  Files created/modified:"
  echo "    - ~/.config/environment.d/gamescope-session-plus.conf"
  echo "    - /usr/local/bin/gamescope-session-nm-wrapper"
  echo "    - /usr/share/wayland-sessions/gamescope-session-steam-nm.desktop"
  echo "    - /usr/lib/os-session-select"
  echo "    - /usr/local/bin/switch-to-gaming"
  echo "    - /usr/local/bin/switch-to-desktop"
  echo "    - /usr/local/bin/gaming-keybind-monitor (Super+Shift+R)"
  echo "    - ~/.config/hypr/bindings.lua (keybind added; bindings.conf on pre-Omarchy-4)"
  echo ""
  echo "  NetworkManager integration (Steam network access):"
  echo "    - /usr/local/bin/gamescope-nm-start"
  echo "    - /usr/local/bin/gamescope-nm-stop"
  echo "    - /etc/polkit-1/rules.d/50-gamescope-networkmanager.rules"
  echo "    - /etc/sudoers.d/gaming-session-switch (NM rules added)"

  if [[ -f /etc/NetworkManager/conf.d/10-iwd-backend.conf ]]; then
    echo "    - /etc/NetworkManager/conf.d/10-iwd-backend.conf (iwd backend)"
  fi
  if [[ -f /etc/NetworkManager/conf.d/20-unmanaged-systemd.conf ]]; then
    echo "    - /etc/NetworkManager/conf.d/20-unmanaged-systemd.conf (systemd-networkd coexistence)"
  fi
  echo ""

  if [[ "$nm_test_ok" != "true" ]]; then
    echo "  WARNING: NetworkManager test failed!"
    echo "  Steam may not have network access in Gaming Mode."
    echo ""
    echo "  Troubleshooting:"
    echo "    1. Ensure NetworkManager is installed: pacman -S networkmanager"
    echo "    2. Check if iwd is running: systemctl status iwd"
    echo "    3. Try manually: sudo systemctl start NetworkManager && nmcli general"
    echo "    4. Check logs: journalctl -u NetworkManager -n 50"
    echo ""
  fi

  if command -v hyprctl >/dev/null 2>&1 && hyprctl monitors >/dev/null 2>&1; then
    hyprctl reload >/dev/null 2>&1 && info "Hyprland config reloaded" || true
  fi

  return 0
}

# Comprehensive verification — checks every file, permission, package, group,
# and service that Gaming Mode depends on. This is the --verify mode that
# users can run to diagnose problems without re-running the full installer.
#
# It checks:
#   - All installed files exist and have correct permissions
#   - Hyprland keybind is configured
#   - ChimeraOS AUR packages are installed
#   - Steam library mount script and udisks2 are ready
#   - python-evdev works and user is in the input group
#   - Gamescope session config exists
#   - User is in required groups (video, input, wheel)
#   - Service states (NM should be inactive, iwd should be active)
#   - Sudo permissions work without password
verify_installation() {
  echo ""
  echo "================================================================"
  echo "  GAMING MODE INSTALLATION VERIFICATION"
  echo "================================================================"
  echo ""

  local all_ok=true
  local missing_files=()
  local permission_issues=()

  declare -A expected_files=(
    ["/usr/local/bin/gamescope-session-nm-wrapper"]="755:ChimeraOS session with NM wrapper"
    ["/usr/local/lib/gamescope-nvidia/gamescope"]="755:NVIDIA gamescope wrapper (--force-composition)"
    ["/usr/local/bin/gaming-session-switch"]="755:Session switching helper (gaming/desktop)"
    ["/usr/lib/os-session-select"]="755:Steam Exit to Desktop handler"
    ["/usr/local/bin/switch-to-gaming"]="755:Hyprland to Gaming Mode switcher"
    ["/usr/local/bin/switch-to-desktop"]="755:Gaming Mode to Desktop switcher (Super+Shift+R)"
    ["/usr/local/bin/gaming-keybind-monitor"]="755:Keybind monitor for Super+Shift+R"
    ["/usr/local/bin/deckshift-portal-recovery"]="755:xdg-desktop-portal restart helper (post-Gaming-Mode)"
    ["/usr/local/bin/gamescope-nm-start"]="755:NetworkManager start script"
    ["/usr/local/bin/gamescope-nm-stop"]="755:NetworkManager stop script"
    ["/usr/local/bin/steam-library-mount"]="755:Steam library drive auto-mount script"
    ["/usr/bin/steamos-session-select"]="755:Steam compatibility (from AUR package)"
    ["/usr/bin/steamos-update"]="755:Steam compatibility (from AUR package)"
    ["/usr/bin/jupiter-biosupdate"]="755:Steam compatibility (from AUR package)"
    ["/usr/bin/steamos-select-branch"]="755:Steam compatibility (from AUR package)"
    ["/usr/share/wayland-sessions/gamescope-session-steam-nm.desktop"]="644:Gaming Mode session entry (read by SDDM)"
    ["/usr/local/bin/deckshift-gaming-session"]="755:Gaming Mode autologin command (greetd)"
    ["/usr/share/gamescope-session-plus/gamescope-session-plus"]="755:ChimeraOS session launcher (from AUR)"
    ["/etc/polkit-1/rules.d/50-gamescope-networkmanager.rules"]="644:Polkit NM rules"
    ["/etc/polkit-1/rules.d/50-udisks-gaming.rules"]="644:Polkit udisks2 rules (external drive mount)"
    ["/etc/sudoers.d/gaming-session-switch"]="440:Sudoers rules"
    ["/etc/NetworkManager/conf.d/10-iwd-backend.conf"]="644:NM iwd backend config (optional)"
    ["/etc/NetworkManager/conf.d/20-unmanaged-systemd.conf"]="644:NM systemd coexistence (optional)"
    ["/etc/udev/rules.d/99-gaming-performance.rules"]="644:Udev performance rules"
    ["/etc/sudoers.d/gaming-mode-sysctl"]="440:Performance sudoers"
    ["/etc/security/limits.d/99-gaming-memlock.conf"]="644:Memlock limits"
    ["/etc/pipewire/pipewire.conf.d/10-gaming-latency.conf"]="644:PipeWire low-latency"
    ["/etc/environment.d/99-shader-cache.conf"]="644:Shader cache config"
    ["/usr/share/libalpm/hooks/deckshift-gamescope-cap.hook"]="644:Pacman hook re-applies cap_sys_nice on gamescope upgrade (optional)"
  )
  # SDDM switches sessions through its own config file; greetd's is edited in
  # place by gaming-session-switch, so there is no extra file to check.
  if [[ $(systemctl show -p Id --value display-manager.service 2>/dev/null) == sddm.service ]]; then
    expected_files["/etc/sddm.conf.d/zz-gaming-session.conf"]="644:SDDM session switching config"
  fi
  echo "  FILE STATUS:"
  echo "  ------------"
  echo ""

  for file in "${!expected_files[@]}"; do
    local expected_perm="${expected_files[$file]%%:*}"
    local description="${expected_files[$file]#*:}"
    local is_optional=false

    [[ "$description" == *"(optional)"* ]] && is_optional=true

    if sudo test -f "$file" 2>/dev/null; then
      local actual_perm
      actual_perm=$(sudo stat -c "%a" "$file" 2>/dev/null)

      if [[ "$actual_perm" == "$expected_perm" ]]; then
        printf "  ✓ %-55s [%s] OK\n" "$file" "$actual_perm"
      else
        printf "  ⚠ %-55s [%s] (expected %s)\n" "$file" "$actual_perm" "$expected_perm"
        permission_issues+=("$file: has $actual_perm, expected $expected_perm")
        all_ok=false
      fi
    else
      if $is_optional; then
        printf "  - %-55s [SKIPPED] %s\n" "$file" "(optional)"
      else
        printf "  ✗ %-55s [MISSING]\n" "$file"
        missing_files+=("$file: $description")
        all_ok=false
      fi
    fi
  done

  echo ""
  echo "  HYPRLAND KEYBIND:"
  echo "  -----------------"
  local hypr_bindings_lua="$HOME/.config/hypr/bindings.lua"
  local hypr_bindings="$HOME/.config/hypr/bindings.conf"
  if [[ -f "$hypr_bindings_lua" ]]; then
    if grep -q "switch-to-gaming" "$hypr_bindings_lua" 2>/dev/null; then
      echo "  ✓ Gaming Mode keybind (Super+Shift+S) configured in bindings.lua"
    else
      echo "  ✗ Gaming Mode keybind NOT found in bindings.lua (Omarchy 4 ignores bindings.conf)"
      all_ok=false
    fi
  elif [[ -f "$hypr_bindings" ]]; then
    if grep -q "switch-to-gaming" "$hypr_bindings" 2>/dev/null; then
      echo "  ✓ Gaming Mode keybind (Super+Shift+S) configured"
    else
      echo "  ✗ Gaming Mode keybind NOT found in bindings.conf"
      all_ok=false
    fi
  else
    echo "  ⚠ no bindings.lua or bindings.conf - keybind needs manual setup"
  fi

  echo ""
  echo "  CONTROL PANEL (omarchy-shell plugin):"
  echo "  -------------------------------------"
  local plugin_dst="$HOME/.config/omarchy/plugins/${DECKSHIFT_PLUGIN_ID}"
  local shell_json="$HOME/.config/omarchy/shell.json"
  if [[ -f "${plugin_dst}/manifest.json" && -f "${plugin_dst}/Panel.qml" ]]; then
    echo "  ✓ panel plugin installed at ~/.config/omarchy/plugins/${DECKSHIFT_PLUGIN_ID}"
  else
    echo "  ✗ panel plugin NOT installed"
    all_ok=false
  fi
  # A plugin present on disk but absent from plugins[] loads its bar icon and
  # then no-ops on every summon — check the wiring, not just the files.
  if [[ -f "$shell_json" ]] && command -v jq >/dev/null 2>&1; then
    if jq -e --arg id "$DECKSHIFT_PLUGIN_ID" \
         '[.plugins[]?.id] | index($id) != null' "$shell_json" >/dev/null 2>&1; then
      echo "  ✓ panel registered in shell.json plugins[]"
    else
      echo "  ✗ panel NOT in shell.json plugins[] — summoning it will do nothing"
      all_ok=false
    fi
    if jq -e --arg id "$DECKSHIFT_PLUGIN_ID" \
         '[.bar.layout[]?[]?.id] | index($id) != null' "$shell_json" >/dev/null 2>&1; then
      echo "  ✓ bar icon present in shell.json bar layout"
    else
      echo "  ⚠ no bar icon — open the panel with Super+Shift+Alt+D (optional)"
    fi
  else
    echo "  ⚠ no shell.json (or jq) — can't verify panel wiring"
  fi
  if [[ -f "$hypr_bindings_lua" ]] && grep -q "toggle ${DECKSHIFT_PLUGIN_ID}" "$hypr_bindings_lua" 2>/dev/null; then
    echo "  ✓ panel keybind (Super+Shift+Alt+D) configured in bindings.lua"
  elif [[ -f "$hypr_bindings" ]] && grep -q "toggle ${DECKSHIFT_PLUGIN_ID}" "$hypr_bindings" 2>/dev/null; then
    echo "  ✓ panel keybind (Super+Shift+Alt+D) configured in bindings.conf"
  else
    echo "  ⚠ panel keybind not found — bar icon still works (optional)"
  fi
  if [[ -e /usr/local/bin/deckshift-settings ]]; then
    echo "  ⚠ old settings TUI still present at /usr/local/bin/deckshift-settings"
    echo "    (superseded by the panel — re-run the installer to remove it)"
  fi

  echo ""
  echo "  SESSION LOG CAPTURE:"
  echo "  --------------------"
  local wrapper_bin="/usr/local/bin/gamescope-session-nm-wrapper"
  local switch_bin="/usr/local/bin/switch-to-gaming"
  if [[ -f "$wrapper_bin" ]] && grep -q "omarchy/nosignal.deckshift" "$wrapper_bin" \
       && grep -q 'DECKSHIFT_CAPTURE' "$wrapper_bin"; then
    echo "  ✓ session wrapper honors opt-in capture under ~/.local/state/omarchy/nosignal.deckshift"
  else
    echo "  ✗ session wrapper is missing capture logging — re-run the installer"
    all_ok=false
  fi
  if [[ -f "$switch_bin" ]] && grep -q "omarchy/nosignal.deckshift" "$switch_bin" \
       && grep -q 'DECKSHIFT_CAPTURE' "$switch_bin"; then
    echo "  ✓ switch-to-gaming starts a dated session log when capture is on"
  else
    echo "  ✗ switch-to-gaming is missing capture logging — re-run the installer"
    all_ok=false
  fi

  echo ""
  echo "  PORTAL RECOVERY AUTOSTART:"
  echo "  --------------------------"
  local hypr_autostart_lua="$HOME/.config/hypr/autostart.lua"
  local hypr_autostart="$HOME/.config/hypr/autostart.conf"
  if [[ -f "$hypr_autostart_lua" ]]; then
    if grep -q "deckshift-portal-recovery" "$hypr_autostart_lua" 2>/dev/null; then
      echo "  ✓ portal recovery wired into autostart.lua"
    else
      echo "  ✗ portal recovery NOT wired into autostart.lua (Omarchy 4 ignores autostart.conf)"
      all_ok=false
    fi
  elif [[ -f "$hypr_autostart" ]] && grep -q "deckshift-portal-recovery" "$hypr_autostart" 2>/dev/null; then
    echo "  ✓ portal recovery wired into autostart.conf"
  else
    echo "  ✗ portal recovery NOT wired into Hyprland autostart"
    all_ok=false
  fi

  echo ""
  echo "  CHIMERAOS PACKAGES:"
  echo "  -------------------"
  if check_package "gamescope-session-git" || check_package "gamescope-session"; then
    echo "  ✓ gamescope-session installed"
  else
    echo "  ✗ gamescope-session NOT installed"
    all_ok=false
  fi
  if check_package "gamescope-session-steam-git" || check_package "gamescope-session-steam"; then
    echo "  ✓ gamescope-session-steam installed"
  else
    echo "  ✗ gamescope-session-steam NOT installed"
    all_ok=false
  fi

  echo ""
  echo "  STEAM LIBRARY DRIVE SUPPORT:"
  echo "  -----------------------------"
  if [[ -x "/usr/local/bin/steam-library-mount" ]]; then
    echo "  ✓ steam-library-mount script installed"
  else
    echo "  ✗ steam-library-mount NOT found - external Steam libraries will not auto-mount"
    all_ok=false
  fi
  if check_package "udisks2"; then
    echo "  ✓ udisks2 installed (mount backend)"
  else
    echo "  ✗ udisks2 NOT installed"
    all_ok=false
  fi
  if sudo test -f "/etc/polkit-1/rules.d/50-udisks-gaming.rules" 2>/dev/null; then
    echo "  ✓ udisks2 polkit rules configured"
  else
    echo "  ✗ udisks2 polkit rules NOT found"
    all_ok=false
  fi

  echo ""
  echo "  KEYBIND MONITOR (Super+Shift+R):"
  echo "  ---------------------------------"
  local keybind_ok=true

  if check_package "python-evdev"; then
    echo "  ✓ python-evdev installed"
  else
    echo "  ✗ python-evdev NOT installed"
    keybind_ok=false
    all_ok=false
  fi

  if python3 -c "import evdev" 2>/dev/null; then
    echo "  ✓ python-evdev importable"
  else
    echo "  ✗ python-evdev cannot be imported"
    keybind_ok=false
    all_ok=false
  fi

  if user_in_group_db "$USER" input; then
    if user_in_group_session input; then
      echo "  ✓ User in 'input' group"
    else
      echo "  ✓ User in 'input' group (log out for this session to pick it up)"
    fi
  else
    echo "  ✗ User NOT in 'input' group (required for keybind)"
    keybind_ok=false
    all_ok=false
  fi

  if ls /dev/input/event* >/dev/null 2>&1; then
    local test_device=$(ls /dev/input/event* 2>/dev/null | head -1)
    if [[ -r "$test_device" ]]; then
      echo "  ✓ Can read input devices"
    else
      echo "  ✗ Cannot read $test_device (permission denied)"
      echo "    (May need to log out/in after adding to input group)"
      keybind_ok=false
      all_ok=false
    fi
  else
    echo "  ⚠ No /dev/input/event* devices found"
  fi

  if $keybind_ok; then
    echo "  → Super+Shift+R keybind should work"
  else
    echo "  → Super+Shift+R keybind will NOT work (use Steam > Power > Exit to Desktop)"
  fi

  echo ""
  echo "  USER CONFIG:"
  echo "  ------------"
  local user_conf="$HOME/.config/environment.d/gamescope-session-plus.conf"
  if [[ -f "$user_conf" ]]; then
    echo "  ✓ gamescope-session-plus.conf exists"
  else
    echo "  ✗ gamescope-session-plus.conf NOT found"
    all_ok=false
  fi

  echo ""
  echo "  USER GROUPS:"
  echo "  ------------"
  local needs_logout=false
  for grp in video input wheel; do
    if user_in_group_db "$USER" "$grp"; then
      if user_in_group_session "$grp"; then
        printf "  ✓ User is in '%s' group\n" "$grp"
      else
        printf "  ✓ User is in '%s' group (log out for this session to pick it up)\n" "$grp"
        needs_logout=true
      fi
    else
      printf "  ✗ User is NOT in '%s' group\n" "$grp"
      all_ok=false
    fi
  done
  if $needs_logout; then
    echo "  → Group membership is saved; Super+Shift+R / passwordless session"
    echo "    switch need a new login before they apply."
  fi

  echo ""
  echo "  SERVICE STATUS:"
  echo "  ---------------"
  echo "  NetworkManager: $(systemctl is-active NetworkManager.service 2>/dev/null || echo 'inactive') (should be inactive until gaming mode)"
  echo "  iwd:            $(systemctl is-active iwd.service 2>/dev/null || echo 'inactive')"
  echo "  systemd-networkd: $(systemctl is-active systemd-networkd.service 2>/dev/null || echo 'inactive')"
  echo "  polkit:         $(systemctl is-active polkit.service 2>/dev/null || echo 'inactive')"

  echo ""
  echo "  SUDO PERMISSIONS TEST:"
  echo "  ----------------------"
  if sudo -n true 2>/dev/null; then
    echo "  ✓ sudo -n works (passwordless sudo available)"
    if sudo -n -l /usr/local/bin/gamescope-nm-start &>/dev/null; then
      echo "  ✓ Can run gamescope-nm-start without password"
    else
      echo "  ✗ Cannot run gamescope-nm-start without password"
      all_ok=false
    fi
  else
    echo "  ⚠ sudo -n test skipped (requires recent sudo auth)"
    echo "    Run: sudo -v && sudo -n -l /usr/local/bin/gamescope-nm-start"
  fi

  echo ""
  echo "================================================================"
  if $all_ok; then
    echo "  ✓ ALL CHECKS PASSED - Gaming Mode should work correctly"
  else
    echo "  ⚠ SOME ISSUES DETECTED"
    echo ""
    if ((${#missing_files[@]})); then
      echo "  Missing files (${#missing_files[@]}):"
      for f in "${missing_files[@]}"; do
        echo "    - $f"
      done
    fi
    if ((${#permission_issues[@]})); then
      echo ""
      echo "  Permission issues (${#permission_issues[@]}):"
      for p in "${permission_issues[@]}"; do
        echo "    - $p"
      done
    fi
    echo ""
    echo "  Re-run the installer to fix these issues."
  fi
  echo "================================================================"
  echo ""

  $all_ok && return 0 || return 1
}

# Main orchestrator — runs the full installation process in order.
# Each step builds on the previous one:
#   1. Authenticate sudo (and clear cached credentials first for a fresh prompt)
#   2. Validate we're on an Omarchy system
#   3. Install Steam dependencies and GPU drivers
#   4. Configure NVIDIA DRM modeset (if applicable)
#   5. Set NVIDIA environment variables (if applicable)
#   6. Install script requirements and performance permissions
#   7. Set up session switching (the big one — all the scripts and configs)
#   8. Optionally install Xbox Bluetooth controller support (xpadneo)
#   9. Install the Gaming Mode settings TUI + app menu launcher
#  10. Prompt for reboot/relogin if needed
#  11. Optionally run verification to confirm everything worked
execute_setup() {
  sudo -k
  sudo -v || die "sudo authentication required"

  validate_environment

  echo ""
  echo "================================================================"
  echo "  DECKSHIFT INSTALLER v${DECKSHIFT_VERSION}"
  echo "  Dependencies & GPU Configuration"
  echo "================================================================"
  echo ""

  check_steam_dependencies
  check_nvidia_kernel_params
  install_nvidia_deckmode_env
  setup_requirements
  setup_session_switching
  setup_xbox_controllers
  remove_legacy_settings_tui
  setup_shell_plugin

  if [ "$NEEDS_REBOOT" -eq 1 ]; then
    echo ""
    echo "================================================================"
    echo "  IMPORTANT: REBOOT REQUIRED"
    echo "================================================================"
    echo ""
    echo "  Boot-time configuration was updated (NVIDIA DRM modeset and/or drivers)."
    echo "  You MUST reboot for it to take effect."
    echo ""
    if [ "$NEEDS_RELOGIN" -eq 1 ]; then
      echo "  Additionally, user groups were updated (video/input/wheel)."
    fi
    echo ""
    read -p "Reboot now? [y/N]: " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
      info "Rebooting..."
      sleep 2
      systemctl reboot
    else
      echo ""
      echo "  Remember to reboot before continuing!"
      echo ""
    fi
  elif [ "$NEEDS_RELOGIN" -eq 1 ]; then
    echo ""
    echo "================================================================"
    echo "  IMPORTANT: LOG OUT REQUIRED"
    echo "================================================================"
    echo ""
    echo "  User groups have been updated. You MUST log out and log back in"
    echo "  for the changes to take effect."
    echo ""
    read -r -p "Press Enter to exit (remember to log out)..."
  else
    echo ""
    echo "================================================================"
    echo "  SETUP COMPLETE"
    echo "================================================================"
    echo ""
    echo "  Dependencies, GPU configuration, and session switching are ready."
    echo ""
    echo "  To switch to Gaming Mode: Press Super+Shift+S"
    echo "  To return to Desktop:     Press Super+Shift+R"
    echo ""
  fi

  echo ""
  read -p "Run installation verification? [Y/n]: " -n 1 -r
  echo
  if [[ ! $REPLY =~ ^[Nn]$ ]]; then
    verify_installation
  fi
}

show_help() {
  echo "DeckShift Installer v${DECKSHIFT_VERSION}"
  echo ""
  echo "Usage: $0 [OPTIONS]"
  echo ""
  echo "Options:"
  echo "  --help, -h      Show this help message"
  echo "  --verify, -v    Run verification only (check all files and permissions)"
  echo "  --version       Show version number"
  echo ""
  echo "Without options, runs the full installation/setup process."
  echo ""
}

# Command-line argument parsing — determines what mode to run in.
# With no arguments, runs the full installation. Otherwise:
#   --help/-h:    Show usage information
#   --verify/-v:  Only check if everything is installed correctly
#   --version:    Print version number
case "${1:-}" in
  --help|-h)
    show_help
    exit 0
    ;;
  --verify|-v)
    echo "Running verification only..."
    verify_installation
    exit $?
    ;;
  --version)
    echo "DeckShift Installer v${DECKSHIFT_VERSION}"
    exit 0
    ;;
  "")
    execute_setup
    ;;
  *)
    echo "Unknown option: $1"
    echo "Use --help for usage information."
    exit 1
    ;;
esac
