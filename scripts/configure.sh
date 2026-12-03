#!/bin/bash
# configure.sh – Post-installation configuration for Shani OS.
# This script configures system settings (locale, keyboard, timezone, hostname,
# machine-id, user accounts, secure boot, and bootloader entries) in the installed system.
# It also mounts all required Btrfs subvolumes to establish the full system hierarchy.

set -Eeuo pipefail
IFS=$'\n\t'

# --- Cleanup stack for unwinding mounts/mapper devices on failure ----------
# Every mount performed by this script pushes its own undo command here
# immediately on success (see mount_tracked() below). On any die()/ERR-trap
# failure, run_cleanup_stack() unwinds everything *this run* actually set
# up, in reverse (LIFO) order — since mounts are pushed in the same
# chronological order they were created, unwinding in reverse naturally
# unmounts children before parents. A normal successful exit never calls
# this — configure.sh intentionally leaves the target mounted for whatever
# runs next.
declare -a _CLEANUP_STACK=()
_push_cleanup() { _CLEANUP_STACK+=("$1"); }
run_cleanup_stack() {
  local i
  for (( i=${#_CLEANUP_STACK[@]}-1; i>=0; i-- )); do
    log_warn "Cleanup: ${_CLEANUP_STACK[i]}"
    eval "${_CLEANUP_STACK[i]}" || true
  done
  _CLEANUP_STACK=()
}
# Run a mount command; on success, remember how to undo it.
#   mount_tracked <mountpoint-to-unmount-on-cleanup> <mount command...>
mount_tracked() {
  local mountpoint="$1"; shift
  "$@" || return 1
  _push_cleanup "sudo umount -R '${mountpoint}' 2>/dev/null || sudo umount -Rl '${mountpoint}' 2>/dev/null || true"
}

trap 'ec=$?; echo "[CONFIG][ERROR] Error at line ${LINENO}: ${BASH_COMMAND}" >&2; run_cleanup_stack; exit "$ec"' ERR

### Configuration variables
OS_NAME="${OSI_OS_NAME:-shanios}"
ROOTLABEL="${OSI_ROOT_LABEL:-shani_root}"
BOOTLABEL="${OSI_BOOT_LABEL:-shani_boot}"
CMDLINE_FILE_CURRENT="${OSI_KERNEL_CMDLINE_CURRENT:-/etc/kernel/install_cmdline_blue}"
CMDLINE_FILE_CANDIDATE="${OSI_KERNEL_CMDLINE_CANDIDATE:-/etc/kernel/install_cmdline_green}"
UKI_BOOT_ENTRY="${OSI_UKI_BOOT_ENTRIES:-/boot/efi/loader/entries}"

# The installer exports skip_user/skip_region (config) as 1/0; a direct run
# may not have them, so fall back to the config file. Accept yes/true too.
_is_yes() { [[ "${1:-}" == "1" || "${1:-}" == "yes" || "${1:-}" == "true" ]]; }

# Read installer configuration for skip flags
CONFIG_FILE="${CONFIG_FILE:-/etc/os-installer/config.yaml}"
SKIP_USER="${OSI_SKIP_USER:-}"
SKIP_REGION="${OSI_SKIP_REGION:-}"
if [[ -z "${SKIP_USER}" || -z "${SKIP_REGION}" ]] && [[ -f "${CONFIG_FILE}" ]]; then
  # Assumes a simple YAML with lines like "skip_user: yes"
  [[ -z "${SKIP_USER}" ]] && SKIP_USER=$(grep -E '^skip_user:' "${CONFIG_FILE}" | awk '{print $2}')
  [[ -z "${SKIP_REGION}" ]] && SKIP_REGION=$(grep -E '^skip_region:' "${CONFIG_FILE}" | awk '{print $2}')
fi

if _is_yes "${SKIP_USER}"; then
  export OSI_USER_NAME=""
  export OSI_USER_PASSWORD=""
  export OSI_USER_AUTOLOGIN=""
fi

if _is_yes "${SKIP_REGION}"; then
  export OSI_LOCALE=""
  export OSI_FORMATS=""
  export OSI_TIMEZONE=""
fi


# Environment variables (allowed to be not set)
required_vars=(
  OSI_LOCALE
  OSI_DEVICE_PATH
  OSI_DEVICE_IS_PARTITION
  OSI_DEVICE_EFI_PARTITION
  OSI_USE_ENCRYPTION
  OSI_USER_NAME
  OSI_USER_AUTOLOGIN
  OSI_FORMATS
  OSI_TIMEZONE
  OSI_KEYBOARD_LAYOUT
)
for var in "${required_vars[@]}"; do
  if [ -z "${!var:-}" ]; then
    echo "[CONFIG][WARN] Environment variable '$var' is not set" >&2
  fi
done

# Warn if encryption is enabled but no encryption PIN is provided.
if [[ "${OSI_USE_ENCRYPTION:-}" == "1" && -z "${OSI_ENCRYPTION_PIN:-}" ]]; then
  echo "[CONFIG][ERROR] OSI_USE_ENCRYPTION is enabled but OSI_ENCRYPTION_PIN is not set — a passphrase is required" >&2
  exit 1
fi

# Logging functions (consistent with install.sh)
log_info() { echo "[CONFIG][INFO] $*"; }
log_warn() { echo "[CONFIG][WARN] $*" >&2; }
log_error() { echo "[CONFIG][ERROR] $*" >&2; }
die() { log_error "$*"; run_cleanup_stack; exit 1; }


TARGET="/mnt"
ACTIVE_SLOT="blue"  # Default; mount_target() confirms this — declared global for set -u

# Function: mount_target
# Mount the active system subvolume and necessary pseudo-filesystems.
mount_target() {
  # configure.sh is the installer — blue is always the initial active slot.
  # Never read a stale current-slot from a previous install on @data; always
  # start fresh with blue. shani-deploy owns slot switching after first boot.
  ACTIVE_SLOT="blue"

  # install.sh formats shani_root (mkfs.btrfs) and shani_boot (mkfs.fat) by
  # label, but mkfs tools don't emit a block uevent, so udev only creates
  # /dev/disk/by-label/<label> on a (re)scan. Trigger that scan and wait once
  # before either by-label mount below — otherwise the symlink can still be
  # missing and mount fails with "Can't lookup blockdev". Same class of race as
  # install.sh's ESP mount (which now does this inline). Safe here: configure.sh
  # only runs once, during install, never on a live booted system. No udevd
  # (container test harness)? Both lines are harmless no-ops, and the by-label
  # symlinks are created there by other means (see shani-testbed/lib/disk.sh).
  sudo udevadm trigger --action=change --subsystem-match=block 2>/dev/null || true
  sudo udevadm settle 2>/dev/null || sleep 3
  log_info "Mounting active system subvolume (@${ACTIVE_SLOT}) at ${TARGET}"
  mount_tracked "${TARGET}" sudo mount -o "subvol=@${ACTIVE_SLOT}" /dev/disk/by-label/"${ROOTLABEL}" "${TARGET}" || die "Active slot mount failed"

  for fs in proc sys dev run; do
    mount_tracked "${TARGET}/$fs" sudo mount --rbind "/$fs" "${TARGET}/$fs" || die "Failed to mount /$fs"
  done
  if [[ -d "/sys/firmware/efi/efivars" ]]; then
    mount_tracked "${TARGET}/sys/firmware/efi/efivars" sudo mount --rbind "/sys/firmware/efi/efivars" "${TARGET}/sys/firmware/efi/efivars" \
      || log_warn "Failed to bind-mount efivars — Secure Boot features will be unavailable"
  fi
  mount_tracked "${TARGET}/boot/efi" sudo mount /dev/disk/by-label/"${BOOTLABEL}" "${TARGET}/boot/efi" || die "EFI partition mount failed"
}

# Function: mount_additional_subvols
# Mount the remaining Btrfs subvolumes to their designated mount points.
mount_additional_subvols() {
  local device="/dev/disk/by-label/${ROOTLABEL}"

  # Define the subvolumes with target paths and additional mount options.
  declare -A subvols=(
    ["@root"]="/root|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@home"]="/home|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@data"]="/data|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@nix"]="/nix|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@cache"]="/var/cache|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@log"]="/var/log|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@flatpak"]="/var/lib/flatpak|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@snapd"]="/var/lib/snapd|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@waydroid"]="/var/lib/waydroid|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@containers"]="/var/lib/containers|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@machines"]="/var/lib/machines|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@lxc"]="/var/lib/lxc|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@lxd"]="/var/lib/lxd|rw,noatime,compress=zstd,autodefrag,space_cache=v2"
    ["@qemu"]="/var/lib/qemu|rw,noatime,nodatacow,nospace_cache"
    ["@libvirt"]="/var/lib/libvirt|rw,noatime,nodatacow,nospace_cache"
    ["@swap"]="/swap|rw,noatime,nodatacow,nospace_cache"
  )

  local target=""
  local options=""
  # Loop through each subvolume in the associative array.
  for subvol in "${!subvols[@]}"; do
    # Split the array value into target path and mount options using the '|' delimiter.
    IFS='|' read -r target options <<< "${subvols[$subvol]}"
    log_info "Mounting subvolume ${subvol} to ${TARGET}${target} with options: ${options}"
    sudo mkdir -p "${TARGET}${target}" 2>/dev/null || true
    mount_tracked "${TARGET}${target}" sudo mount -t btrfs -o "subvol=${subvol},${options}" "$device" "${TARGET}${target}" \
      || log_warn "Failed to mount subvolume ${subvol} to ${TARGET}${target}"
  done
}

# Function: mount_overlay
# Configure an overlay mount for /etc and /var, then setup bind mounts for persistent service state.
mount_overlay() {
  log_info "Configuring overlay for /etc and /var"

  #############################
  # Configure overlay for /etc
  #############################
  # Create necessary overlay directories for /etc in the data subvolume

  sudo mkdir -p "${TARGET}/data/overlay/etc/lower" \
               "${TARGET}/data/overlay/etc/upper" \
               "${TARGET}/data/overlay/etc/work"

  sudo chmod 0755 "${TARGET}/data/overlay/etc/lower" \
              "${TARGET}/data/overlay/etc/upper" \
              "${TARGET}/data/overlay/etc/work"

  # Mount the overlay using the correct lower, upper, and work directories
  log_info "Mounting overlay on /etc"
  mount_tracked "${TARGET}/etc" sudo mount -t overlay overlay -o "lowerdir=${TARGET}/etc,upperdir=${TARGET}/data/overlay/etc/upper,workdir=${TARGET}/data/overlay/etc/work,index=off,metacopy=off,redirect_dir=follow,xino=off" "${TARGET}/etc" || die "Overlay mount failed"

  #############################
  # Configure overlay for /var
  #############################
  # /var on the read-only root is not writable. An overlay is required here so
  # that chroot commands during install (localectl, timedatectl, dracut, etc.)
  # can write to /var. This is an install-time chroot mount only — at runtime
  # systemd.volatile=state in the kernel cmdline provides a tmpfs for /var
  # instead, so this overlay is never active on the booted system.
  sudo mkdir -p "${TARGET}/data/overlay/var/upper" \
               "${TARGET}/data/overlay/var/lower" \
               "${TARGET}/data/overlay/var/work"
  sudo chmod 0755 "${TARGET}/data/overlay/var/upper" \
                  "${TARGET}/data/overlay/var/lower" \
                  "${TARGET}/data/overlay/var/work"

  log_info "Mounting overlay on /var (install-time chroot only)"
  mount_tracked "${TARGET}/var" sudo mount -t overlay overlay -o "lowerdir=${TARGET}/var,upperdir=${TARGET}/data/overlay/var/upper,workdir=${TARGET}/data/overlay/var/work,index=off,metacopy=off,redirect_dir=follow,xino=off" "${TARGET}/var" || die "Overlay mount failed for /var"
  #############################
  # Setup bind mounts for persistent service state
  #############################
  log_info "Setting up bind mounts for persistent service state"

  # /var/lib service directories should already exist from install.sh
  local varlib_dirs=(
    # Core System Services (Required)
    "dbus"
    "systemd"
    "fontconfig"
    # Network & Connectivity
    "NetworkManager"
    "bluetooth"
    "firewalld"
    # File Sharing & Network Services
    "samba"
    "nfs"
    # Remote Access & VPN Services
    "caddy"
    "tailscale"
    "cloudflared"
    "geoclue"
    # Display Managers
    "gdm"
    "sddm"
    "plasmalogin"
    # Audio & Peripherals
    "colord"
    "pipewire"
    "rtkit"
    "cups"
    "sane"
    "upower"
    # User Authentication & Security
    "fprint"
    "AccountsService"
    "boltd"
    "sudo"
    "sshd"
    "polkit-1"
    # Hardware & Firmware
    "fwupd"
    "tpm2-tss"
    # Data Protection & Persistence
    "fail2ban"
    "restic"
    "rclone"
    "appimage"
  )

  local source=""
  local target=""

  for service in "${varlib_dirs[@]}"; do
    source="${TARGET}/data/varlib/${service}"
    target="${TARGET}/var/lib/${service}"

    # Only proceed if source exists (created by install.sh)
    if [[ ! -d "${source}" ]]; then
      log_info "Skipping /var/lib/${service}: source directory not found (created by install.sh but may be optional)"
      continue
    fi

    # Check if target exists in the root filesystem
    # Some services may not be installed (e.g., sddm in GNOME, gdm in KDE)
    if [[ ! -d "${target}" ]]; then
      log_info "Skipping /var/lib/${service}: not present in root filesystem (service not installed)"
      continue
    fi

    # Both source and target exist, create bind mount
    log_info "Bind mounting /var/lib/${service}"
    mount_tracked "${target}" sudo mount --bind "${source}" "${target}" || log_warn "Failed to bind mount /var/lib/${service}"
  done

  # /var/spool service directories should already exist from install.sh
  local varspool_dirs=(
    # Job Scheduling Spool
    "anacron"
    "cron"
    "at"
    # Print & Mail Spools
    "cups"
    "samba"
    "postfix"
  )

  for service in "${varspool_dirs[@]}"; do
    source="${TARGET}/data/varspool/${service}"
    target="${TARGET}/var/spool/${service}"

    # Only proceed if source exists (created by install.sh)
    if [[ ! -d "${source}" ]]; then
      log_info "Skipping /var/spool/${service}: source directory not found (created by install.sh but may be optional)"
      continue
    fi

    # Check if target exists in the root filesystem
    if [[ ! -d "${target}" ]]; then
      log_info "Skipping /var/spool/${service}: not present in root filesystem (service not installed)"
      continue
    fi

    # Both source and target exist, create bind mount
    log_info "Bind mounting /var/spool/${service}"
    mount_tracked "${target}" sudo mount --bind "${source}" "${target}" || log_warn "Failed to bind mount /var/spool/${service}"
  done
}

# Function: run_in_target
# Execute a command in the mounted target environment.
#
# Any extra arguments after the command string are passed through untouched
# as $1, $2, ... inside the chroot's bash -c — they are never re-parsed as
# shell syntax, so this is the safe way to pass installer-provided values
# (e.g. OSI_USER_NAME) into a command instead of interpolating them directly
# into the command string, which would let a value containing a quote break
# out of its intended context and inject arbitrary commands.
run_in_target() {
  local cmd="$1"; shift
  sudo chroot "${TARGET}" /bin/bash -c "$cmd" _ "$@"
}

# Function: setup_machine_id_target
setup_machine_id_target() {
  # A repair keeps the installed machine-id: changing it would orphan the
  # journal, the network identity and anything keyed to it.
  if [[ "${OSI_REPAIR:-0}" == "1" ]]; then
    log_info "Repair: keeping the existing machine-id"
    return 0
  fi
  # No variable is required for machine-id setup; always execute.
  log_info "Generating new machine-id"
  # The base image ships a non-empty /etc/machine-id created during the
  # image build (build-base-image.sh commits one early). 'machine-id-setup
  # --commit' treats an existing non-empty ID as final and keeps it, which
  # would give every installed system the build host's identity (breaking
  # journal uniqueness, DHCP client-id, etc.).
  #
  # Truncate first so a fresh ID is generated for this installation.
  # Plain 'systemd-machine-id-setup' writes /etc/machine-id directly,
  # which is what works inside a chroot: '--commit' only converts a
  # TRANSIENT id from a running PID 1 (/run/machine-id), which does not
  # exist here — verified live in the test harness (it fails with
  # "Failed to read machine ID back" under nspawn/chroot).
  run_in_target ": > /etc/machine-id && systemd-machine-id-setup"
}

# Function: setup_hostname_target
setup_hostname_target() {
  local hostname="${OSI_HOSTNAME:-${OS_NAME:-}}"
  # A trailing * (config.yaml's default, `shanios-*`) means "let the machine
  # name itself": shani-first-boot gives a machine with no /etc/hostname a
  # unique shanios-xxxx - on this install and again after a factory reset,
  # which wipes /etc's overlay. A name the person typed is written here.
  if [[ "${hostname}" == *'*' ]]; then
    log_info "Hostname left to the first boot (${hostname})"
    return 0
  fi
  if [ -n "${hostname}" ]; then
    log_info "Setting hostname to ${hostname}"
    run_in_target 'echo "$1" > /etc/hostname && hostnamectl set-hostname "$1"' "${hostname}"
  else
    log_info "Hostname variable not provided, skipping hostname configuration."
  fi
}

# Function: parse_keyboard_layout
# Parses OSI_KEYBOARD_LAYOUT into the four canonical localectl fields:
#   x11_layouts  — comma-separated layout list  (e.g. "in,us")
#   x11_model    — keyboard model               (almost always "")
#   x11_variant  — comma-separated variant list (e.g. "hin,")
#   x11_options  — comma-separated option list  (e.g. "grp:alt_shift_toggle")
#   vconsole_map — single keymap for TTY / vconsole.conf (first layout, no variant)
#
# Supported input formats (comma joins independent layouts; '+' attaches a
# variant, or an x11 option if it matches a known option-group keyword):
#   Simple       "us"                  → layouts=us
#   Variant      "de+nodeadkeys"       → layouts=de  variant=nodeadkeys
#   Multi        "us,in"               → layouts=us,in           (auto-adds toggle option)
#   Multi+variant "in+eng,us"          → layouts=in,us  variant=eng,  (auto-adds toggle option)
#   Plus-option  "us+grp:caps_toggle"  → layouts=us  options+=grp:caps_toggle
#   Full         "in+eng+grp:win"      → layouts=in  variant=eng  options+=grp:win
parse_keyboard_layout() {
  local raw="$1"
  x11_layouts=""
  x11_model=""
  x11_variant=""
  x11_options=""
  vconsole_map=""

  # os-installer's frontend (keyboard_layout_provider.py) sources layout IDs from
  # GNOME's XkbInfo / org.gnome.desktop.input-sources, whose convention is
  # "layout" or "layout+variant" — a SINGLE layout with at most ONE variant,
  # joined by '+' (e.g. "de+nodeadkeys", "fr+oss", "in+eng"). It never emits
  # multiple stacked layouts and never uses ':'. Comma is still honored here
  # for any caller that pre-builds a genuine multi-layout string (e.g. "us,in").
  local option_groups="grp|ctrl|caps|lv3|lv5|compose|terminate|numpad|kpdl|nbsp|f|shift|ibus"

  local comma_groups
  IFS=',' read -ra comma_groups <<< "$raw"

  local all_layouts=()
  local all_variants=()
  local option_tokens=()

  for group in "${comma_groups[@]}"; do
    local plus_tokens
    IFS='+' read -ra plus_tokens <<< "$group"

    local layout="${plus_tokens[0]}"
    local variant=""

    for token in "${plus_tokens[@]:1}"; do
      if [[ "$token" == *":"* ]]; then
        local lhs="${token%%:*}"
        if [[ "$lhs" =~ ^(${option_groups})$ ]]; then
          option_tokens+=("$token")
          continue
        fi
      fi
      # Anything else after the first '+' is THIS layout's variant, not a
      # new layout (matches the layout+variant convention above).
      variant="${variant:+${variant},}${token}"
    done

    all_layouts+=("$layout")
    all_variants+=("$variant")
  done

  # Build x11_layouts and x11_variant as comma-separated strings
  local layout_count="${#all_layouts[@]}"
  for (( i=0; i<layout_count; i++ )); do
    if [[ $i -gt 0 ]]; then
      x11_layouts+=","
      x11_variant+=","
    fi
    x11_layouts+="${all_layouts[$i]}"
    x11_variant+="${all_variants[$i]}"
  done

  # If more than one layout, ensure a group-switch option is present
  if [[ $layout_count -gt 1 ]]; then
    local has_grp=0
    for opt in "${option_tokens[@]}"; do
      [[ "$opt" == grp:* ]] && has_grp=1 && break
    done
    [[ $has_grp -eq 0 ]] && option_tokens+=("grp:alt_shift_toggle")
  fi

  # Build x11_options as comma-separated string
  x11_options="$(IFS=','; echo "${option_tokens[*]}")"

  # vconsole / TTY: use only the first layout, no variant
  vconsole_map="${all_layouts[0]}"
}

# Function: setup_keyboard_target
# Parses OSI_KEYBOARD_LAYOUT via parse_keyboard_layout() and applies:
#   - /etc/vconsole.conf + localectl set-keymap  for TTY (primary layout only)
#   - localectl set-x11-keymap for X11 (full multi-layout + variant + options)
#
# OSI_KEYBOARD_LAYOUT, as actually sent by os-installer's GTK frontend
# (verified against upstream's keyboard_layout_provider.py / envvar_creator.py),
# is always a SINGLE layout, optionally with ONE '+variant' suffix — e.g. "us",
# "de+nodeadkeys", "in+eng". It never contains ':' and never stacks multiple
# layouts or x11 options; the picker UI has no concept of either.
#
# parse_keyboard_layout() also accepts comma-joined multi-layout and explicit
# "+grp:*" x11-option tokens as a defensive superset, for any caller other
# than the stock GTK frontend that pre-builds such a string directly (e.g. a
# hand-authored config.yaml override). Those forms are not produced by
# upstream today.
setup_keyboard_target() {
  if [ -n "${OSI_KEYBOARD_LAYOUT:-}" ] && [ "${OSI_KEYBOARD_LAYOUT,,}" != "none" ]; then
    log_info "Configuring keyboard layout: ${OSI_KEYBOARD_LAYOUT}"

    # Parse into canonical fields (sets x11_layouts, x11_model, x11_variant,
    # x11_options, vconsole_map as local vars via parse_keyboard_layout)
    local x11_layouts x11_model x11_variant x11_options vconsole_map
    parse_keyboard_layout "${OSI_KEYBOARD_LAYOUT}"

    log_info "Parsed keyboard: layouts='${x11_layouts}' variant='${x11_variant}' options='${x11_options}' vconsole='${vconsole_map}'"

    # Apply TTY / console keymap (single layout only). Values are parsed from
    # installer-provided OSI_KEYBOARD_LAYOUT, so pass them as real positional
    # arguments rather than interpolating into the command string.
    # localectl set-keymap writes KEYMAP alone and may rewrite the file, so
    # call it first, then write the whole file with the XKB fields Plymouth
    # uses for its early-boot keymap. Values are positional arguments, never
    # interpolated into the command string.
    run_in_target 'localectl set-keymap "$1" || true; printf "KEYMAP=%s\nXKBLAYOUT=%s\nXKBMODEL=%s\nXKBVARIANT=%s\nXKBOPTIONS=%s\n" "$1" "$2" "$3" "$4" "$5" > /etc/vconsole.conf' \
      "$vconsole_map" "$x11_layouts" "$x11_model" "$x11_variant" "$x11_options" \
      || log_error "Failed to write console keymap to /etc/vconsole.conf — the disk passphrase at boot will use the default layout"

    # The Plymouth LUKS prompt uses this keymap (rd.vconsole.keymap + dracut's
    # vconsole module), so a keymap the target does not ship is a real problem:
    # the passphrase typed at install time would not match at boot.
    if ! run_in_target 'localectl list-keymaps 2>/dev/null | grep -qx "$1"' "$vconsole_map"; then
      log_warn "Console keymap '${vconsole_map}' is not present in the target — the boot passphrase prompt may fall back to 'us'"
    fi

    # Apply X11 keymap (full localectl call with all four fields)
    run_in_target 'localectl set-x11-keymap "$1" "$2" "$3" "$4"' \
      "$x11_layouts" "$x11_model" "$x11_variant" "$x11_options" \
      || log_warn "Failed to set X11 keymap: layouts='${x11_layouts}' variant='${x11_variant}' options='${x11_options}'"
  else
    log_info "Keyboard layout variable not provided or set to 'none', skipping keyboard configuration."
  fi
}

# Function: setup_locale_target
setup_locale_target() {
  if [ -n "${OSI_LOCALE:-}" ] && [ "${OSI_LOCALE,,}" != "none" ]; then
    log_info "Configuring locale to ${OSI_LOCALE}"
    run_in_target 'echo "LANG=$1" > /etc/locale.conf && localectl set-locale LANG="$1"' "$OSI_LOCALE"
  else
    log_info "Locale variable not provided or set to 'none', skipping locale configuration."
  fi
}



# Function: setup_formats_target
setup_formats_target() {
  if [ -n "${OSI_FORMATS:-}" ] && [ "${OSI_FORMATS,,}" != "none" ]; then
    log_info "Configuring formats: ${OSI_FORMATS}"
    # OSI_FORMATS is a bare locale (e.g. "de_DE.UTF-8"), but `localectl
    # set-locale` requires VARIABLE=value assignments — apply it to the
    # regional formatting categories, distinct from the interface language
    # (OSI_LOCALE/LANG). Passed as a positional argument to avoid injection.
    run_in_target 'localectl set-locale LC_TIME="$1" LC_NUMERIC="$1" LC_MONETARY="$1" LC_MEASUREMENT="$1" LC_PAPER="$1"' \
      "$OSI_FORMATS"
  else
    log_info "Formats variable not provided or set to 'none', skipping formats configuration."
  fi
}

# Function: setup_timezone_target
setup_timezone_target() {
  if [ -n "${OSI_TIMEZONE:-}" ] && [ "${OSI_TIMEZONE,,}" != "none" ]; then
    log_info "Setting timezone to ${OSI_TIMEZONE}"
    run_in_target 'ln -sf "/usr/share/zoneinfo/$1" /etc/localtime && echo "$1" > /etc/timezone && timedatectl set-timezone "$1"' \
      "$OSI_TIMEZONE"
  else
    log_info "Timezone variable not provided or set to 'none', skipping timezone configuration."
  fi
}

# Function: setup_user_target
setup_user_target() {
  # OSI_USER_NAME is the free-text display name; OSI_USER_USERNAME is the
  # sanitized Unix login name (either explicitly entered or auto-generated
  # by the installer from the display name) — useradd needs the latter, a
  # raw display name (spaces, uppercase, unicode) would make useradd fail.
  if [ -n "${OSI_USER_NAME:-}" ] && [ -n "${OSI_USER_USERNAME:-}" ]; then
    # A repair must not try to create the account again.
    if [[ "${OSI_REPAIR:-0}" == "1" ]] && run_in_target 'id "$1" >/dev/null 2>&1' "${OSI_USER_USERNAME}"; then
      log_info "Repair: user ${OSI_USER_USERNAME} already exists, skipping creation"
      return 0
    fi
    log_info "Creating primary user: ${OSI_USER_NAME} (${OSI_USER_USERNAME})"

    # Read the canonical group list from the image — single source of truth
    # shared with shani-user-setup and the useradd/adduser wrappers.
    local extra_groups
    extra_groups=$(run_in_target "cat /etc/shani-extra-groups 2>/dev/null | tr -d '[:space:]'")
    if [[ -z "$extra_groups" ]]; then
      log_warn "setup_user_target: /etc/shani-extra-groups is missing or empty — adding wheel only"
    fi

    # wheel is installer-specific (sudo access); it is intentionally absent from
    # shani-extra-groups because shani-user-setup must not grant sudo to users
    # added post-install. Add it here only, for the primary installer-created user.
    local groups_str="wheel${extra_groups:+,${extra_groups}}"

    # Groups the installer's config asked for (default: wheel, already there).
    # The image's canonical list stays authoritative; these are added on top.
    local extra_group
    for extra_group in ${OSI_USER_GROUPS:-}; do
      [[ ",${groups_str}," == *",${extra_group},"* ]] || groups_str="${groups_str},${extra_group}"
    done

    # Ensure every group exists before useradd — some may be absent on minimal profiles.
    # groups_str is built from /etc/shani-extra-groups (a fixed system file), not
    # installer input, but every value here is passed as a real positional argument
    # regardless — never interpolated into shell syntax.
    IFS=',' read -ra groups_arr <<< "$groups_str"
    for group in "${groups_arr[@]}"; do
      if ! run_in_target 'getent group "$1" >/dev/null 2>&1' "$group"; then
        run_in_target 'groupadd "$1"' "$group" || log_warn "Failed to create group ${group}"
      fi
    done

    # Call useradd via the ShaniOS wrapper so group-merging logic is consistent.
    # OSI_USER_USERNAME is installer-provided — pass it as a real positional
    # argument, not interpolated into the command string, so a value
    # containing a quote can't break out and inject commands.
    run_in_target 'PATH=/usr/local/bin:$PATH useradd -m -s /bin/zsh -G "$1" "$2"' \
      "$groups_str" "$OSI_USER_USERNAME" \
      || die "User creation failed"

    if [ -n "${OSI_USER_PASSWORD:-}" ]; then
      printf "%s:%s" "${OSI_USER_USERNAME}" "${OSI_USER_PASSWORD}" | run_in_target "chpasswd" \
        || die "Failed to set user password"
    else
      log_warn "No user password provided, user account created without a password."
    fi

    # Chronoa model storage lives on the @shani-chronoa subvolume mounted at
    # /var/lib/shani-chronoa. It must be writable by the primary user so the
    # setup wizard can download models there without root.
    run_in_target 'chown -R "$1:$1" /var/lib/shani-chronoa' "$OSI_USER_USERNAME" \
      || log_warn "Could not chown /var/lib/shani-chronoa; models may need manual permission fix"
  else
    log_info "User name variable not provided, skipping user configuration."
  fi
}

# Function: setup_autologin_target
setup_autologin_target() {
  if [ -n "${OSI_USER_AUTOLOGIN:-}" ] && [ -n "${OSI_USER_USERNAME:-}" ] && [ "${OSI_USER_AUTOLOGIN}" == "1" ]; then
    # OSI_USER_USERNAME is the sanitized Unix login name (see setup_user_target)
    # — every branch below passes it as a real positional argument ($1 inside
    # the chroot), never interpolated into the command string, so a value
    # containing a quote can't break out and inject commands.
    if run_in_target "command -v gdm >/dev/null"; then
      log_info "Configuring GDM autologin for ${OSI_USER_USERNAME}"
      run_in_target 'mkdir -p /etc/gdm && printf "[daemon]\nAutomaticLoginEnable=True\nAutomaticLogin=%s\n" "$1" > /etc/gdm/custom.conf' "$OSI_USER_USERNAME"
    elif run_in_target "command -v plasmalogin >/dev/null"; then
      # Plasma's own login manager (plasma-login-manager; the plasma image has
      # no sddm). Without this branch a Plasma install fell through to the
      # getty fallback below: a text-console autologin on tty1 instead of a
      # graphical one. The daemon reads group [Autologin] (keys User/Session,
      # mainconfig.kcfg) from /etc/plasmalogin.conf.d/*.conf; Session is the
      # wayland-sessions/plasma.desktop basename.
      log_info "Configuring Plasma Login Manager autologin for ${OSI_USER_USERNAME}"
      run_in_target 'mkdir -p /etc/plasmalogin.conf.d && printf "[Autologin]\nUser=%s\nSession=plasma\n" "$1" > /etc/plasmalogin.conf.d/20-autologin.conf' "$OSI_USER_USERNAME"
    elif run_in_target "command -v sddm >/dev/null"; then
      log_info "Configuring SDDM autologin for ${OSI_USER_USERNAME}"
      run_in_target 'mkdir -p /etc/sddm.conf.d && printf "[Autologin]\nUser=%s\nSession=plasma\n" "$1" > /etc/sddm.conf.d/autologin.conf' "$OSI_USER_USERNAME"
    elif run_in_target "command -v greetd >/dev/null"; then
      log_info "Configuring greetd autologin for ${OSI_USER_USERNAME}"
      # greetd's autologin is an [initial_session]: run once at boot, as that
      # user, before the greeter. (This used to rewrite `user =` in config.toml
      # - the [default_session] line, i.e. the user the GREETER runs as - and
      # the niri desktop's greetd does not even read config.toml: its drop-in
      # starts greetd with /etc/greetd/shani-niri.toml.) Only a desktop whose
      # session command is known gets one; otherwise the greeter is kept.
      # OSI_USER_USERNAME is passed as data ($1), never spliced into the
      # program text.
      run_in_target 'f=/etc/greetd/config.toml
        [ -f /etc/greetd/shani-niri.toml ] && f=/etc/greetd/shani-niri.toml
        if command -v niri-session >/dev/null; then cmd=niri-session; else
          echo "greetd: no known session command - autologin not set, the greeter stays" >&2; exit 0; fi
        [ -f "$f" ] || printf "[terminal]\nvt = 1\n" > "$f"
        awk -v u="$1" -v c="$cmd" '"'"'
          /^\[/ { skip = ($0 == "[initial_session]") }
          !skip { print }
          END { print ""; print "[initial_session]"; print "command = \"" c "\""; print "user = \"" u "\"" }
        '"'"' "$f" > "$f.tmp" && mv "$f.tmp" "$f"' "$OSI_USER_USERNAME"
    elif run_in_target "command -v lightdm >/dev/null"; then
      log_info "Configuring LightDM autologin for ${OSI_USER_USERNAME}"
      # See greetd branch above for why this is awk -v, not sed with the
      # username spliced into the program text.
      run_in_target 'f=/etc/lightdm/lightdm.conf
        awk -v u="$1" '"'"'{ if ($0 ~ /^#*autologin-user=.*/) print "autologin-user=" u; else print }'"'"' "$f" > "$f.tmp" && mv "$f.tmp" "$f"' "$OSI_USER_USERNAME"
    elif run_in_target "command -v lxdm >/dev/null"; then
      log_info "Configuring LXDM autologin for ${OSI_USER_USERNAME}"
      # See greetd branch above for why this is awk -v, not sed with the
      # username spliced into the program text.
      run_in_target 'f=/etc/lxdm/lxdm.conf
        awk -v u="$1" '"'"'{ if ($0 ~ /^#*autologin=.*/) print "autologin=" u; else print }'"'"' "$f" > "$f.tmp" && mv "$f.tmp" "$f"' "$OSI_USER_USERNAME"
    else
      log_info "Configuring getty autologin for ${OSI_USER_USERNAME}"
      run_in_target 'mkdir -p /etc/systemd/system/getty@tty1.service.d && printf "[Service]\nExecStart=\nExecStart=-/usr/bin/agetty --autologin %s --noclear %%I \$TERM\n" "$1" > /etc/systemd/system/getty@tty1.service.d/autologin.conf' "$OSI_USER_USERNAME"
    fi
  else
    log_info "Autologin not enabled or required variables not provided, skipping autologin configuration."
  fi
}


# Function: set_root_password
set_root_password() {
  if [ -n "${OSI_ROOT_PASSWORD:-}" ]; then
    log_info "Setting root password"
    printf "root:%s" "${OSI_ROOT_PASSWORD}" | run_in_target "chpasswd"
  else
    log_info "No root password provided, skipping root password configuration."
    # Alternatively, you might choose to lock the root account if that is preferred:
    # run_in_target "passwd --lock root"
  fi
}

# Plymouth theme: shani-osk (shani-settings), the same splash the initramfs
# draws, so boot, the LUKS prompt and shutdown/reboot look the same.
setup_plymouth_theme_target() {
  log_info "Configuring Plymouth theme to shani-osk"
  run_in_target "mkdir -p /etc/plymouth && { echo '[Daemon]'; echo 'Theme=shani-osk'; } > /etc/plymouth/plymouthd.conf"
}

# Function: generate_mok_keys_target
generate_mok_keys_target() {
  log_info "Verifying MOK keys"
  # Keys are normally baked into the image by build-base-image.sh.
  # If they are missing (custom build, keys wiped, etc.) generate a fresh set.
  # NOTE: if the image's EFI binaries were already signed with build-time keys,
  # generating new keys here will produce a mismatch — sbverify will fail in
  # sign_efi_binary. In that case the image must be rebuilt with the new keys.
  if run_in_target "test -f /etc/secureboot/keys/MOK.key && \
                    test -f /etc/secureboot/keys/MOK.crt && \
                    test -f /etc/secureboot/keys/MOK.der" 2>/dev/null; then
    log_info "Build-time MOK keys present — validating keypair and MOK.der"

    # Verify MOK.key and MOK.crt are a matching keypair.
    # A mismatch causes sbsign to fail deep in dracut with an opaque OpenSSL error.
    local key_pub cert_pub
    key_pub=$(run_in_target  "openssl rsa  -in /etc/secureboot/keys/MOK.key -pubout 2>/dev/null | openssl md5 | awk '{print \$2}'" 2>/dev/null || true)
    cert_pub=$(run_in_target "openssl x509 -in /etc/secureboot/keys/MOK.crt -pubkey -noout 2>/dev/null | openssl md5 | awk '{print \$2}'" 2>/dev/null || true)
    if [[ -z "$key_pub" || -z "$cert_pub" || "$key_pub" != "$cert_pub" ]]; then
      log_warn "MOK.key/MOK.crt keypair mismatch or unreadable (key=$key_pub cert=$cert_pub) — regenerating all MOK keys"
      run_in_target "rm -f /etc/secureboot/keys/MOK.key /etc/secureboot/keys/MOK.crt /etc/secureboot/keys/MOK.der"
    else
      log_info "MOK keypair validated (fingerprint: $key_pub)"

      # Validate MOK.der — regenerate from MOK.crt if corrupt or missing.
      # mokutil rejects an invalid DER with:
      #   "Abort!!! ... is not a valid x509 certificate in DER format"
      if ! run_in_target "openssl x509 -in /etc/secureboot/keys/MOK.der -inform DER -noout" &>/dev/null 2>&1; then
        log_warn "MOK.der is missing or not a valid DER certificate — regenerating from MOK.crt"
        run_in_target "openssl x509 -in /etc/secureboot/keys/MOK.crt -outform DER \
          -out /etc/secureboot/keys/MOK.der" \
          || die "Failed to regenerate MOK.der from MOK.crt"
        log_info "MOK.der regenerated"
      else
        log_info "MOK.der is valid"
      fi

      return 0
    fi
  fi

  log_warn "MOK keys not found — generating new keys (image EFI binaries will be re-signed)"
  run_in_target "
    mkdir -p /etc/secureboot/keys
    openssl req -newkey rsa:2048 -nodes \
      -keyout /etc/secureboot/keys/MOK.key \
      -new -x509 -sha256 -days 3650 \
      -out /etc/secureboot/keys/MOK.crt \
      -subj '/CN=Shani OS Secure Boot Key/' || exit 1
    openssl x509 \
      -in  /etc/secureboot/keys/MOK.crt \
      -outform DER \
      -out /etc/secureboot/keys/MOK.der  || exit 1
    chmod 0600 /etc/secureboot/keys/MOK.key
  " || die "MOK key generation failed"
  log_info "MOK keys generated"
}

# Function: install_secureboot_components_target
install_secureboot_components_target() {
  log_info "Installing secure boot components"
  # Staged and renamed, like every other boot-critical write in this repo.
  # Lower severity than the loader.conf case - on a FIRST install these paths do
  # not exist yet, so `cp` creates rather than truncates - but the hazard is the
  # same shape: a cut mid-copy leaves a PARTIAL file at a path the firmware
  # reads. BOOTX64.EFI in particular is the fallback bootloader, so a partial
  # one is exactly the file whose corruption is unrecoverable without a USB
  # stick. Staging costs one mv and removes the window.
  run_in_target "mkdir -p /boot/efi/EFI/BOOT && \
    cp /usr/share/shim-signed/shimx64.efi /boot/efi/EFI/BOOT/.BOOTX64.EFI.tmp && \
    mv -f /boot/efi/EFI/BOOT/.BOOTX64.EFI.tmp /boot/efi/EFI/BOOT/BOOTX64.EFI && \
    cp /usr/share/shim-signed/mmx64.efi /boot/efi/EFI/BOOT/.mmx64.efi.tmp && \
    mv -f /boot/efi/EFI/BOOT/.mmx64.efi.tmp /boot/efi/EFI/BOOT/mmx64.efi && \
    cp /etc/secureboot/keys/MOK.der /boot/efi/EFI/BOOT/.MOK.der.tmp && \
    mv -f /boot/efi/EFI/BOOT/.MOK.der.tmp /boot/efi/EFI/BOOT/MOK.der && \
    cp /usr/lib/systemd/boot/efi/systemd-bootx64.efi /boot/efi/EFI/BOOT/.grubx64.efi.tmp && \
    mv -f /boot/efi/EFI/BOOT/.grubx64.efi.tmp /boot/efi/EFI/BOOT/grubx64.efi"

  sign_efi_binary "/boot/efi/EFI/BOOT/grubx64.efi"
}

# Function: sign_efi_binary
# Signs an EFI binary inside the chroot using MOK keys.
# Uses a tmp+backup+verify pattern matching gen-efi.sh so a signing failure
# never leaves the original binary corrupted or partially overwritten.
sign_efi_binary() {
  local binary="$1"
  log_info "Signing EFI binary ${binary}"

  # Skip if already signed with the current key — avoids unnecessary re-signing.
  if run_in_target "sbverify --cert /etc/secureboot/keys/MOK.crt ${binary}" &>/dev/null 2>&1; then
    log_info "$(basename "${binary}") already signed with current key — skipping"
    return 0
  fi

  # Sign to a .tmp file, verify the signature on the TMP file BEFORE it
  # ever replaces the live binary, then atomically replace the original.
  # Previously this verified the *live* file only after the mv (restoring
  # from backup if that failed) — functionally safe on the happy path,
  # but it left a real, if narrow, window where the live binary could be
  # observed already-replaced but not yet confirmed valid (e.g. a crash
  # between the mv and that check). Moved the check before the mv instead
  # — the live file is now never touched by anything that hasn't already
  # been proven valid — matching shani-deploy/scripts/gen-efi.sh's own
  # sign_efi_binary(), which uses this exact ordering for this exact
  # reason. The old post-mv verify+restore is removed as redundant: it
  # was checking byte-identical content to what this new check already
  # confirmed before the mv.
  local tmp_signed="${binary}.signed.tmp"
  local tmp_backup="${binary}.orig.tmp"

  run_in_target "cp ${binary} ${tmp_backup}" \
    || { run_in_target "rm -f ${tmp_signed} ${tmp_backup}"; die "Failed to backup ${binary} before signing"; }

  if ! run_in_target "sbsign --key /etc/secureboot/keys/MOK.key \
      --cert /etc/secureboot/keys/MOK.crt \
      --output ${tmp_signed} ${binary}"; then
    run_in_target "rm -f ${tmp_signed} ${tmp_backup}"
    die "sbsign failed for ${binary}"
  fi

  if ! run_in_target "sbverify --cert /etc/secureboot/keys/MOK.crt ${tmp_signed}" &>/dev/null 2>&1; then
    run_in_target "rm -f ${tmp_signed} ${tmp_backup}"
    die "sbverify failed for signed output of ${binary} — live file left unchanged"
  fi

  run_in_target "mv ${tmp_signed} ${binary}" \
    || { run_in_target "rm -f ${tmp_signed} ${tmp_backup}"; die "Failed to move verified signed file into place for ${binary}"; }
  run_in_target "rm -f ${tmp_backup}"
  log_info "EFI binary signed and verified: ${binary}"
}



# Function: detect_luks_uuid
# Detect the LUKS UUID once and cache it in LUKS_UUID (global).
# Called from main() before generate_crypttab_target and generate_uki_entry so
# both callers share one cryptsetup invocation rather than each running their own.
LUKS_UUID=""
detect_luks_uuid() {
  if [[ "${OSI_USE_ENCRYPTION:-}" != "1" ]]; then
    return 0
  fi
  log_info "Detecting LUKS UUID for /dev/mapper/${ROOTLABEL}"
  local underlying
  underlying=$(run_in_target "cryptsetup status /dev/mapper/${ROOTLABEL} | sed -n 's/^ *device: *//p'" | tr -d '\n' | xargs | awk '{print $NF}')
  if [[ -z "$underlying" ]]; then
    die "Failed to determine underlying device for /dev/mapper/${ROOTLABEL}"
  fi
  LUKS_UUID=$(run_in_target "cryptsetup luksUUID ${underlying}" | tr -d '\n')
  if [[ -z "$LUKS_UUID" ]]; then
    die "Failed to retrieve LUKS UUID from ${underlying}"
  fi
  log_info "LUKS UUID: ${LUKS_UUID}"
}

# Function: generate_crypttab_target
# Uses the pre-detected LUKS_UUID set by detect_luks_uuid().
generate_crypttab_target() {
  if [[ "${OSI_USE_ENCRYPTION:-}" == "1" ]]; then
    log_info "Generating /etc/crypttab in the target system"

    if [[ -z "$LUKS_UUID" ]]; then
      die "LUKS_UUID is not set — ensure detect_luks_uuid() ran successfully"
    fi

    # Passphrase-only system — credential field is always 'none'.
    # TPM2 auto-unlock is an additive post-install enrollment (gen-efi enroll-tpm2)
    # and does not require a keyfile entry here.
    local entry="${ROOTLABEL} UUID=${LUKS_UUID} none luks,discard"
    run_in_target "echo '${entry}' > /etc/crypttab"
    log_info "/etc/crypttab generated with entry: ${entry}"
  else
    log_info "Encryption not enabled; skipping /etc/crypttab generation"
  fi
}

# Function: crypt_dracut_conf
crypt_dracut_conf() {
  if [[ "${OSI_USE_ENCRYPTION:-}" == "1" ]]; then
    log_info "Configuring dracut for encryption"
    # Passphrase-only: only /etc/crypttab needed in initramfs.
    run_in_target "echo 'install_items+=\" /etc/crypttab \"' > /etc/dracut.conf.d/99-crypt-key.conf"
  else
    log_info "Encryption not enabled; skipping dracut for encryption config generation"
  fi
}

# Function: get_kernel_version
get_kernel_version() {
  run_in_target "ls -1 /usr/lib/modules | grep -E '^[0-9]+\.[0-9]+\.[0-9]+' | sort -V | tail -n1"
}

# Function: generate_uki_entry
# Generate a Unified Kernel Image (UKI) and bootloader entry for a given slot.
# Args: $1 = slot (blue|green), $2 = active_slot (blue|green)
# active_slot is passed in from main() — do not re-read from the chroot here
# because the slot file may not be written yet when this function is called.
generate_uki_entry() {
  local slot="$1"
  local active_slot="$2"

  # Retrieve the filesystem UUID from the partition labeled with ROOTLABEL.
  local fs_uuid
  fs_uuid=$(run_in_target "blkid -s UUID -o value /dev/disk/by-label/${ROOTLABEL}" | tr -d '\n')

  # Use the pre-detected LUKS_UUID from detect_luks_uuid() — no second cryptsetup call.
  if [[ "${OSI_USE_ENCRYPTION:-}" == "1" && -z "$LUKS_UUID" ]]; then
    die "LUKS_UUID is not set — ensure detect_luks_uuid() ran before generate_uki_entry()"
  fi

  # Determine the root device: if encryption is enabled, use the decrypted mapping;
  # otherwise, use the filesystem UUID.
  local rootdev
  if [[ "${OSI_USE_ENCRYPTION:-}" == "1" ]]; then
    rootdev="/dev/mapper/${ROOTLABEL}"
  else
    rootdev="UUID=${fs_uuid}"
  fi

  # Build encryption parameters if needed.
  local encryption_params=""
  if [[ "${OSI_USE_ENCRYPTION:-}" == "1" ]]; then
    encryption_params=" rd.luks.uuid=${LUKS_UUID} rd.luks.name=${LUKS_UUID}=${ROOTLABEL} rd.luks.options=${LUKS_UUID}=tpm2-device=auto"
  fi

  local cmdline="quiet splash loglevel=3 rd.udev.log_level=3 udev.log_level=3 rd.systemd.show_status=false systemd.show_status=false vt.global_cursor_default=0 systemd.volatile=state ro lsm=landlock,lockdown,yama,integrity,apparmor,bpf lockdown=confidentiality panic=10 rootfstype=btrfs rootflags=subvol=@${slot},ro,noatime,compress=zstd,space_cache=v2,autodefrag${encryption_params} root=${rootdev}"

  # Append keyboard mapping parameter if OSI_KEYBOARD_LAYOUT is provided.
  # Use parse_keyboard_layout to extract the vconsole_map (primary layout only)
  # since rd.vconsole.keymap does not accept compound/multi-layout formats.
  if [[ -n "${OSI_KEYBOARD_LAYOUT:-}" ]]; then
    local x11_layouts x11_model x11_variant x11_options vconsole_map
    parse_keyboard_layout "${OSI_KEYBOARD_LAYOUT}"
    cmdline="${cmdline} rd.vconsole.keymap=${vconsole_map}"
  fi

  # For resume settings, choose the appropriate UUID.
  local resume_uuid
  if [[ "${OSI_USE_ENCRYPTION:-}" == "1" ]]; then
    resume_uuid="${LUKS_UUID}"
  else
    resume_uuid="${fs_uuid}"
  fi

  # If a swapfile exists, determine its offset and append resume parameters.
  if run_in_target "[ -f /swap/swapfile ]"; then
    local swap_offset btrfs_out
    btrfs_out=$(run_in_target "btrfs inspect-internal map-swapfile -r /swap/swapfile 2>/dev/null || echo ''" | tr -d '\n')
    # Try parsing "resume_offset: <num>" first (new btrfs-progs), fallback to last numeric field
    swap_offset=$(
      echo "$btrfs_out" \
      | awk -F'[: \t]+' '/resume_offset/ {print $2; found=1} END {if (!found) exit 1}' 2>/dev/null \
      || echo "$btrfs_out" | awk 'NF {last=$NF} END {print last+0}' 2>/dev/null \
      || echo ""
    )
    if [[ -n "$swap_offset" && "$swap_offset" != "0" ]]; then
      cmdline+=" resume=UUID=${resume_uuid} resume_offset=${swap_offset}"
    else
      log_warn "Swapfile exists but failed to determine valid swap offset — resume will not be configured"
    fi
  fi

  # Determine which cmdline file to update.
  local cmdfile
  if [[ "$slot" == "$active_slot" ]]; then
    cmdfile="${CMDLINE_FILE_CURRENT}"
  else
    cmdfile="${CMDLINE_FILE_CANDIDATE}"
  fi

  run_in_target "echo '${cmdline}' > ${cmdfile}"

  # active_slot   = blue, boots first, Active label, `+3-0` marked entry
  # candidate_slot = green, mirror, Candidate label, plain .conf
  local suffix=""
  if [[ "$slot" == "$active_slot" ]]; then
      suffix=" (Active)"
  else
      suffix=" (Candidate)"
  fi

  # Generate the bootable EFI image.
  local kernel_version
  kernel_version=$(get_kernel_version)
  local uki_path="/boot/efi/EFI/${OS_NAME}/${OS_NAME}-${slot}.efi"
  run_in_target "mkdir -p /boot/efi/EFI/${OS_NAME}/"
  run_in_target "dracut --force --uefi --kver ${kernel_version} --kernel-cmdline \"${cmdline}\" ${uki_path}"
  sign_efi_binary "${uki_path}"

  # Clean up any stale entries for this slot before writing - matches
  # the cleanup shani-deploy's finalize_boot_entries performs. Both the marked
  # and plain forms are removed so a rename cannot leave an orphan behind.
  run_in_target "rm -f ${UKI_BOOT_ENTRY}/${OS_NAME}-${slot}+*.conf ${UKI_BOOT_ENTRY}/${OS_NAME}-${slot}.conf" 2>/dev/null || true

  # The ACTIVE slot carries a `+3-0` suffix; the candidate is a plain entry.
  #
  # The suffix is a MARKER, not a working counter - but it is NOT decoration,
  # and dropping it disarms the only recovery mechanism this platform has.
  # Both halves of that are measured, not assumed:
  #
  #   1. The COUNTING is inert. On a real firmware boot of a machine whose ESP
  #      carried `shanios-green+3-0.conf` and BOOTED IT (rootflags=subvol=@green),
  #      LoaderBootCountPath was ABSENT. systemd-boot does not decrement
  #      tries-left here (systemd/systemd#40405), and systemd-bless-boot is gated
  #      behind ConditionPathExists=.../LoaderBootCountPath, so the entry is
  #      never sealed either. It never falls back on its own.
  #
  #      Note what this does NOT mean, because an earlier revision of this
  #      comment asserted the opposite and was wrong: a frozen counter cannot
  #      run out, so the entry is never marked bad. There is no permanent
  #      self-demotion here. Writing the counter costs nothing.
  #
  #   2. The MARKER is the ONLY trigger the failover hook has. The dracut
  #      pre-mount hook guards on "the current default carries a tries counter,
  #      which is exactly how a deploy marks an unproven candidate"
  #      (shanios-boot-failure-hook.sh). With no suffix the hook declines to
  #      act: it will not rewrite loader.conf, will not arm the in-boot
  #      recovery unit, and the machine stays black across every reboot.
  #
  # Removing this suffix was tried, on the theory that an inert counter is
  # dead weight. A real boot of a real ESP written by this script with the
  # suffix removed produced, verbatim:
  #
  #     shanios-hook: prior failure (@unknown) but default 'shanios-green.conf'
  #     carries no tries counter - not an unproven candidate, leaving it
  #
  # That is the reported symptom - a machine broken from its very first
  # installation - caused by the change that was meant to help it. An inert
  # counter is harmless. Its absence is not.
  if [[ "$slot" == "$active_slot" ]]; then
    entry_filename="${OS_NAME}-${slot}+3-0.conf"
  else
    entry_filename="${OS_NAME}-${slot}.conf"
  fi
  # Staged and renamed, like loader.conf above and like shani-deploy's own
  # entries. This one was a plain truncating redirect, found by
  # shani-testbed/tests/critical-writes.sh rather than by a boot: a cut during
  # this printf leaves a PARTIAL boot entry on the ESP, and systemd-boot reads
  # that file on the next boot. Half an entry is not an entry the loader skips -
  # it is a file with no `efi` line.
  #
  # The key is "uki" when the systemd-boot on the ESP is 258 or newer, else
  # "efi" - same rule and reason as shani-deploy's _uki_entry_key(): only a
  # "uki" entry gets boot counting (an "efi" entry's +3-0 is never decremented,
  # systemd/systemd#40405), and a systemd-boot older than 258 cannot read "uki".
  local entry_key
  entry_key=$(uki_entry_key)
  run_in_target "mkdir -p ${UKI_BOOT_ENTRY} && printf 'title   ${OS_NAME}-${slot}${suffix}\n${entry_key}     /EFI/${OS_NAME}/${OS_NAME}-${slot}.efi\n' > ${UKI_BOOT_ENTRY}/.${entry_filename}.tmp && mv -f ${UKI_BOOT_ENTRY}/.${entry_filename}.tmp ${UKI_BOOT_ENTRY}/${entry_filename}"
}

# Function: uki_entry_key
# "uki" when the systemd-boot this install puts on the ESP is 258 or newer,
# else "efi". The entries are written BEFORE generate_loader_conf copies
# systemd-boot to the ESP, so read the binary it copies (the target's own),
# not the ESP. Same rule as shani-deploy's _uki_entry_key(), which reads the
# ESP because there systemd-boot is already in place.
uki_entry_key() {
  local f="${TARGET}/usr/lib/systemd/boot/efi/systemd-bootx64.efi" v
  # Counting only when the image can bless a good boot (shani-deploy's ESP-
  # mounting bless-boot and its drop-in, 2026-11-19); otherwise a counted entry
  # is never blessed and falls back after three good boots. Measured: a counted
  # boot of a 2026-09 image failed systemd-bless-boot.service.
  if [[ ! -f "${TARGET}/usr/lib/systemd/system/systemd-bless-boot.service.d/10-shani.conf" ]]; then
    echo efi; return
  fi
  v=$(sudo grep -a -o -m1 '#### LoaderInfo: systemd-boot [0-9]*' "$f" 2>/dev/null | head -1 | grep -o '[0-9]*$' || true)
  if [[ -n "$v" && "$v" -ge 258 ]]; then echo uki; else echo efi; fi
}

# Function: generate_loader_conf
generate_loader_conf() {
  local slot="$1"
  # The entry ID is shanios-<slot>.conf — literally this, NOT a glob, and NOT a
  # +3-0 filename. This comment previously said "use a glob pattern", which is
  # the one thing that must not be done here: `shanios-deploy.sh`'s
  # finalize_boot_entries() spells out why, having rejected it deliberately —
  # neither `shanios-blue+3-0.conf` nor `shanios-blue+*.conf` equals the ID.
  #
  # Why the base ID is the durable choice: a tries entry `shanios-blue+3-0.conf`
  # has entry ID `shanios-blue.conf` (boot.c's boot_entry_parse_tries strips the
  # +N-M counter and keeps the .conf), so naming the base ID matches the tries
  # file however many boots have elapsed. A hardcoded +3-0 would stop matching
  # once the counter changed.
  #
  # bootctl set-default is intentionally omitted — it requires efivarfs which is
  # unreliable inside a chroot, and loader.conf already sets the default. Note
  # this makes a fresh install differ from a post-deploy machine: shani-deploy
  # DOES call bootctl set-default (best-effort), which persists
  # LoaderEntryDefault — and systemd-boot reads that BEFORE loader.conf.
  # The default names the BASE ID (`${OS_NAME}-${slot}.conf`), not the marked
  # filename, and that is deliberate - and now verified against upstream rather
  # than assumed, because this workspace contained two comments asserting
  # opposite things about it.
  #
  # systemd commit 4301ad0 ("boot: Strip boot counter from entry id", fixes
  # #38813, merged 2025-09-11) changed `boot_entry_parse_tries()` to SET
  # `entry->id` with the counter removed:
  #
  #     entry->id = xasprintf("%.*ls%ls", (int) prefix_len - 1, file, suffix);
  #
  # Before it, the id was the whole filename and `+N-M` stayed in it. So on the
  # systemd this image ships (v262) the entry `shanios-blue+3-0.conf` has
  # id `shanios-blue.conf`, and loader.conf's default is matched against the id
  # with efi_fnmatch - so the base ID is what matches, and writing the marked
  # filename would match NOTHING and silently fall through to "the first
  # suitable entry".
  #
  # I wrote the opposite of this (a marked default), on the strength of a
  # comment in the dracut hook that predates 4301ad0 and describes pre-fix
  # behaviour. That change is reverted here.
  # Written to a temp file in the SAME directory and renamed into place, not
  # written straight to loader.conf.
  #
  # This installer runs on a machine that may lose power at any instant, and
  # `> loader.conf` truncates before it writes: a cut during this printf leaves a
  # partial file. There is no deploy and no prior loader.conf to fall back on,
  # so a truncated default means systemd-boot finds no `default` line and falls
  # through to "the first suitable entry" - which on a two-slot ESP may well be
  # the candidate. That is the reported failure mode, reached by cutting power
  # during installation rather than during an update.
  #
  # `rename(2)` within one directory is atomic, so the file on the ESP is always
  # either absent or complete. Same reason shani-deploy stages both of its boot
  # entries through a temp before renaming them.
  run_in_target "mkdir -p /boot/efi/loader && printf 'default ${OS_NAME}-${slot}.conf\ntimeout menu-hidden\nconsole-mode max\neditor 0\nauto-entries 0\nbeep 0\n' > /boot/efi/loader/.loader.conf.tmp && mv -f /boot/efi/loader/.loader.conf.tmp /boot/efi/loader/loader.conf"
}

# Helper: _mokutil_stage_via_hash
# Stage MOK enrollment via mokutil --import --hash-file.
#
# The MokManager confirmation password is the well-known literal "shanios",
# identical on every shani install. It has to be — the user must be able to
# answer MokManager's prompt on first boot with something they can know
# ahead of time, so it can't be random-per-install. (An earlier version of
# this script logged the password in plaintext via log_info; that was the
# actual bug — anyone reading the installer log learned every machine's
# enrollment password. The literal is unchanged; the logging is gone.)
#
# One residual, mokutil-imposed exposure remains: mokutil's own CLI has no
# non-argv way to feed it the password to hash (only --generate-hash=PASSWORD
# or an interactive tty prompt), so the literal is briefly visible via
# `ps aux` to that one mokutil process — see the comment at the
# `mokutil --generate-hash` call below.
_mokutil_stage_via_hash() {
    local der_file="$1"

    # The installer chooses how the one-time MokManager password is set:
    #   OSI_MOK_ROOT_PW=1  the installed system's root password, read from
    #                      the target's /etc/shadow by mokutil itself
    #   otherwise          a separate password the user typed on the
    #                      Secure Boot page (default: the historical one)
    # Both are only a hash in the firmware's MokManager prompt; neither is
    # stored on the installed system.
    if [[ "${OSI_MOK_ROOT_PW:-0}" == "1" ]]; then
        if run_in_target "mokutil --import '${der_file}' --root-pw >/dev/null 2>&1"; then
            log_info "MOK enrollment staged — confirm with the root password in MokManager on first boot"
        else
            log_warn "mokutil --root-pw staging failed — MOK.der is present on the ESP for manual enrollment"
        fi
        return 0
    fi

    local mok_password="${OSI_MOK_PASSWORD:-shanios}"
    if run_in_target '
        set -e
        set +x
        mokutil --generate-hash="$1" > /run/.mok-enroll-hash 2>/dev/null
        mokutil --import "$2" --hash-file /run/.mok-enroll-hash >/dev/null 2>&1
        rm -f /run/.mok-enroll-hash
    ' "$mok_password" "$der_file"; then
        log_info "MOK enrollment staged — confirm with password 'shanios' in MokManager on first boot"
    else
        run_in_target "rm -f /run/.mok-enroll-hash" 2>/dev/null || true
        log_warn "mokutil hash-file staging failed — MOK.der is present in EFI partition for manual enrollment on first boot"
    fi
}

setup_secureboot() {
    local mok_der="/etc/secureboot/keys/MOK.der"
    local efivars="/sys/firmware/efi/efivars"

    # The installer's Secure Boot page can turn enrollment off entirely.
    if [[ "${OSI_MOK_ENROLL:-1}" == "0" ]]; then
        log_info "MOK enrollment disabled by the installer"
        return 0
    fi

    # Check for UEFI system
    if [[ ! -d "/sys/firmware/efi" ]]; then
        log_warn "Secure Boot setup skipped: not a UEFI system"
        return 0
    fi

    # efivarfs is rbind-mounted from the host into the chroot by mount_target(),
    # so mokutil calls here talk to the live EFI variable store.
    if ! run_in_target "mountpoint -q '${efivars}'" >/dev/null 2>&1; then
        log_warn "efivarfs not accessible in chroot — Secure Boot setup skipped"
        return 0
    fi

    local sb_state=""
    sb_state=$(run_in_target "mokutil --sb-state" 2>&1) || true
    log_info "Secure Boot state: ${sb_state}"

    # Always stage MOK enrollment regardless of whether Secure Boot is currently
    # enabled. If the user installs with SB off and enables it later, the key must
    # already be enrolled — otherwise the system will not boot.
    if [[ -f "${TARGET}${mok_der}" ]]; then
        _mokutil_stage_via_hash "${mok_der}"
        log_info "MOK enrollment staged — user will confirm in MokManager on first boot"
    else
        log_warn "MOK.der not found at ${TARGET}${mok_der} — skipping MOK enrollment"
    fi

    return 0
}


# Function: enroll_tpm_target
# Enroll the TPM now, against the target's LUKS mapper (it is open while the
# install runs). This uses gen-efi's literal PCR policy for a booted system:
# Secure Boot enabled -> 0+7 (firmware + Secure Boot state), otherwise 0.
# The PIN slot stays, so a failed auto-unlock never locks the user out.
#
# A pcrlock policy is deliberately not used here: it is only usable if the
# initramfs carries it, and the freshly built one is guaranteed to understand
# the literal mask. `gen-efi.sh enroll-tpm2` can move to a pcrlock policy
# after first boot.
tpm2_literal_pcrs() {
    local sb_state
    sb_state=$(mokutil --sb-state 2>/dev/null || true)
    if [[ "$sb_state" == *"SecureBoot enabled"* ]]; then
        echo "0+7"
    else
        echo "0"
    fi
}

enroll_tpm_target() {
    if ! _is_yes "${OSI_USE_TPM:-0}"; then
        log_info "TPM auto-unlock not requested"
        return 0
    fi

    if [[ -z "${OSI_ENCRYPTION_PIN:-}" ]]; then
        log_warn "TPM auto-unlock requested but no encryption PIN was provided — skipping"
        return 0
    fi
    if ! command -v systemd-cryptenroll &>/dev/null; then
        log_warn "systemd-cryptenroll not found — skipping TPM enrollment"
        return 0
    fi

    local mapper="/dev/mapper/${ROOTLABEL}"
    if [[ ! -b "$mapper" ]]; then
        log_warn "No LUKS mapper ${mapper} — skipping TPM enrollment"
        return 0
    fi
    if ! systemd-cryptenroll --tpm2-device=list 2>/dev/null | grep -q .; then
        log_warn "No TPM2 device found — skipping TPM enrollment"
        return 0
    fi

    local pcrs
    pcrs=$(tpm2_literal_pcrs)
    log_info "Enrolling TPM2 for ${mapper} (PCR ${pcrs})"
    local -a pin_args=()
    if _is_yes "${OSI_USE_TPM_PIN:-0}" && [[ -n "${OSI_TPM_PIN:-}" ]]; then
        pin_args=(--tpm2-with-pin=yes)
        export NEWPIN="${OSI_TPM_PIN}"
        log_info "TPM2 PIN will be required at boot"
    fi

    local part
    part=$(luks_partition)
    if [[ -z "$part" ]]; then
        log_warn "Could not find the LUKS partition under ${mapper} — skipping TPM enrollment"
        return 0
    fi
    if PASSWORD="${OSI_ENCRYPTION_PIN}" systemd-cryptenroll \
            --tpm2-device=auto --tpm2-pcrs="${pcrs}" "${pin_args[@]}" "${part}"; then
        log_info "TPM2 enrolled — the disk unlocks automatically on this machine"
        run_in_target "mkdir -p /etc/shani && printf 'use_tpm=1\n' > /etc/shani/tpm2-enroll" \
            || log_warn "Could not record the TPM choice in /etc/shani/tpm2-enroll"
    else
        log_warn "TPM2 enrollment failed — the disk will still unlock with the PIN"
    fi
    return 0
}

# Function: luks_partition
# The LUKS partition under the opened root (/dev/mapper/${ROOTLABEL}).
# cryptsetup luksAddKey and systemd-cryptenroll need the partition, which holds
# the LUKS header; given the opened mapping they fail ("is not a valid LUKS
# device" / "Failed to load LUKS2 superblock", measured 2026-11-19 with a loop
# device in the builder container). Same lookup gen-efi.sh uses.
luks_partition() {
    sudo cryptsetup status "/dev/mapper/${ROOTLABEL}" 2>/dev/null | sed -n 's/^ *device: *//p' | head -1 | xargs
}

# Function: install_recovery_key
# The installer generated a recovery key (OSI_RECOVERY_KEY) and the PIN is the
# existing passphrase: add it as a LUKS keyslot, then leave the key where the
# UI can show it once (/run is a tmpfs, so a reboot removes it).
install_recovery_key() {
    [[ -n "${OSI_RECOVERY_KEY:-}" ]] || return 0
    if [[ -z "${OSI_ENCRYPTION_PIN:-}" ]]; then
        log_warn "No encryption PIN — skipping the recovery key"
        return 0
    fi
    local keyfile="/run/os-installer/recovery-key"
    mkdir -p /run/os-installer
    printf '%s' "${OSI_RECOVERY_KEY}" > "${keyfile}"
    chmod 600 "${keyfile}"
    local part
    part=$(luks_partition)
    if [[ -z "$part" ]]; then
        rm -f "${keyfile}"
        log_warn "Could not find the LUKS partition under /dev/mapper/${ROOTLABEL} — skipping the recovery key"
        return 0
    fi
    if printf '%s\n' "${OSI_ENCRYPTION_PIN}" | sudo cryptsetup luksAddKey \
            --new-keyfile "${keyfile}" "${part}" 2>/dev/null \
       && sudo cryptsetup open --test-passphrase "${part}" --key-file "${keyfile}" 2>/dev/null; then
        # tested before it is shown: a key that does not open the disk must not
        # be handed to a person to keep
        chmod 644 "${keyfile}"
        log_info "LUKS recovery key added and tested"
    else
        rm -f "${keyfile}"
        log_warn "Could not add the LUKS recovery key"
    fi
    return 0
}

# Function: setup_time_sync
setup_time_sync() {
    if ! _is_yes "${OSI_TIME_SYNC:-1}"; then
        log_info "Time sync not requested"
        return 0
    fi
    run_in_target "systemctl enable systemd-timesyncd" \
        || log_warn "Could not enable systemd-timesyncd"
    return 0
}

# Function: copy_network
# The live session is where the user connected to Wi-Fi; carry the profile to
# the installed system so the first boot is online.
copy_network() {
    if ! _is_yes "${OSI_COPY_NETWORK:-1}"; then
        return 0
    fi
    # The live session's connections (a Wi-Fi joined on the installer's
    # internet page), so the installed system starts online. Both directories
    # are root's (system-connections is 0700) and this script runs as the live
    # user: unprivileged, the copy always failed - silently, under `|| true` -
    # while the log said "Copied".
    local src="/etc/NetworkManager/system-connections"
    local dst="${TARGET}/etc/NetworkManager/system-connections"
    sudo test -d "${src}" || return 0
    local n
    n=$(sudo sh -c 'mkdir -p "$2" && chmod 700 "$2" && n=0
        for f in "$1"/*.nmconnection; do
          [ -f "$f" ] || continue
          install -m 600 -o root -g root "$f" "$2/" && n=$((n + 1))
        done; echo "$n"' _ "${src}" "${dst}") || n=0
    if [[ "${n:-0}" -gt 0 ]]; then
        log_info "Copied ${n} network connection(s) from the live session"
    else
        log_info "No network connections in the live session to copy"
    fi
    return 0
}

# Main configuration function
main() {
  mount_target
  install_recovery_key
  mount_additional_subvols
  mount_overlay

  setup_hostname_target
  setup_machine_id_target
  # The keyboard is the installer's own concern: the disk passphrase at boot is
  # typed with it.
  setup_keyboard_target

  # skip_region: language, formats and timezone belong to the first-boot setup.
  # It is the one place they are set - a factory reset wipes /data, and the
  # /etc overlay with it, so anything written here would be gone after one,
  # while the first-boot setup runs again.
  if _is_yes "${SKIP_REGION:-}"; then
    log_info "Skipping locale, formats and timezone as per config (the first-boot setup sets them)."
  else
    setup_locale_target
    setup_formats_target
    setup_timezone_target
  fi

  # If SKIP_USER is set, skip user configuration.
  if _is_yes "${SKIP_USER:-}"; then
    log_info "Skipping user configuration as per config."
  else
    setup_user_target
    setup_autologin_target
  fi

  set_root_password
  setup_plymouth_theme_target
  # The KDE Connect and Waydroid firewall openings are the image's
  # (shani-network's install script): set here they lived in /etc's overlay,
  # which a factory reset wipes.
  generate_mok_keys_target
  install_secureboot_components_target
  detect_luks_uuid
  generate_crypttab_target
  crypt_dracut_conf

  # active_slot is already known from mount_target() via $ACTIVE_SLOT — use it
  # directly rather than re-reading from the chroot, which may not have the
  # slot file written yet at this point.
  local active_slot="${ACTIVE_SLOT}"
  local candidate_slot
  if [ "${active_slot}" == "blue" ]; then
      candidate_slot="green"
  else
      candidate_slot="blue"
  fi

  # Write slot markers BEFORE generating UKIs — generate_uki_entry needs
  # active_slot to select the correct cmdline file and boot entry filename.
  run_in_target "echo '${active_slot}' > /data/current-slot"
  run_in_target "echo '${candidate_slot}' > /data/previous-slot"
  # Signal shani-user-setup.service to run on first boot — same marker that
  # shani-deploy writes on every slot switch. Install is the first slot activation.
  run_in_target "touch /data/user-setup-needed"
  log_info "Slot markers written: current=${active_slot}, previous=${candidate_slot}"

  # Pass active_slot explicitly — generate_uki_entry must not re-read it from
  # the chroot since that code path has now been removed.
  generate_uki_entry "${active_slot}" "${active_slot}"
  generate_uki_entry "${candidate_slot}" "${active_slot}"
  generate_loader_conf "${active_slot}"

  setup_time_sync
  copy_network
  enroll_tpm_target
  setup_secureboot
  log_info "Configuration completed successfully!"
}

main
