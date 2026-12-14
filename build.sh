#!/bin/bash
# Arch Linux ARM64 Cloud Image Builder
# Uses direct installation method (no ISO, no VM boot)
# Based on arch-boxes methodology
#
# Requirements:
# - Run as root on ARM64 system
# - pacstrap, arch-chroot, genfstab (arch-install-scripts package)
# - qemu-img (qemu package)
# - losetup, partprobe, blockdev (util-linux package)
# - sfdisk (util-linux package)
# - truncate (coreutils package)
# - curl, pacman-key, pacman-conf (curl and pacman packages)
# - gpg, gpgconf (gnupg package), shred, od (coreutils package), awk (gawk package)

set -euo pipefail

# Configuration
IMAGE_NAME="Arch-Linux-ARM64-cloudimg-$(date +%Y%m%d)"
IMAGE_SIZE="10G"
BUILD_DIR="$(mktemp -d)"
OUTPUT_DIR="./output"
MOUNT_DIR="/mnt/arch-build"

# Package lists
BASE_PACKAGES="base linux-aarch64 linux-firmware archlinuxarm-keyring"
CLOUD_PACKAGES="cloud-init cloud-guest-utils"
BOOT_PACKAGES="grub efibootmgr"
NETWORK_PACKAGES="dhcpcd openssh"
UTILITY_PACKAGES="sudo vim"

# Arch Linux ARM package signing key ("Arch Linux ARM Build System"). The file is the one in the
# archlinuxarm-keyring package, at a fixed commit; only the key with this exact fingerprint is trusted.
ALARM_KEY_FPR="68B3537F39A313B3E574D06777193F152BDBE6A6"
ALARM_KEY_URL="https://raw.githubusercontent.com/archlinuxarm/PKGBUILDs/ae2857c9688a4bf41b0e26358aeb3ee096baee66/core/archlinuxarm-keyring/archlinuxarm.gpg"

# Signature policy for every package pacstrap installs: signed, by a key the build keyring trusts. Database
# signatures stay optional: Arch Linux ARM does not sign its repository databases, and its packaged pacman.conf
# says "SigLevel = Required DatabaseOptional".
BUILD_SIGLEVEL="PackageRequired PackageTrustedOnly DatabaseOptional DatabaseTrustedOnly"

# First-boot keyring unit and its helper (see write_keyring_init_unit)
KEYRING_INIT_UNIT="pacman-keyring-init.service"
KEYRING_INIT_HELPER="/usr/local/sbin/pacman-keyring-firstboot"
# Units that use the keyring: they start only once the first-boot unit has succeeded or found a complete keyring
KEYRING_CONSUMERS="archlinux-keyring-wkd-sync.service cloud-config.service cloud-final.service"

# Set by check_target_keyring_absent alone, when it passes: the image's keyring was checked gone in this run
TARGET_KEYRING_VERIFIED=0

# Functions
log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*"
}

error() {
    echo "[ERROR] $*" >&2
    cleanup
    exit 1
}

# Runs at most once (error calls it, then the EXIT trap calls it again) and never calls error. Whatever fails here
# is logged and cleanup goes on: it always unmounts, detaches and removes the build keyring.
cleanup() {
    [ -z "${CLEANUP_DONE:-}" ] || return 0
    CLEANUP_DONE=1
    log "Cleaning up..."

    # A raw image is kept after a failure only if its keyring was checked gone in this run: by
    # check_target_keyring_absent, or here, by removing it and running the same check while the image is mounted.
    # In every other case it is removed below.
    local keep_raw=0 why=""
    if [ "${TARGET_KEYRING_VERIFIED}" = 1 ]; then
        keep_raw=1
    elif mountpoint -q "${MOUNT_DIR}" 2>/dev/null; then
        # Kill any processes using the mount point
        fuser -km "${MOUNT_DIR}" 2>/dev/null || true
        sleep 1
        if remove_target_keyring && scan_target_keyring; then
            keep_raw=1
            log "No pacman keyring or secret key in the image"
        else
            why="its pacman keyring could not be removed, or the check for secret keys did not pass"
        fi
    else
        why="the image is not mounted, so its pacman keyring was never checked in this run"
    fi

    # Sync before unmounting
    sync

    # Try recursive unmount, fall back to lazy unmount if needed
    if ! umount -R "${MOUNT_DIR}" 2>/dev/null; then
        log "Normal unmount failed, trying lazy unmount..."
        umount -l "${MOUNT_DIR}" 2>/dev/null || true
    fi

    # Detach loop device if set
    if [ -n "${LOOP_DEV:-}" ]; then
        losetup -d "${LOOP_DEV}" 2>/dev/null || true
    fi

    # The build keyring and its configuration go whether or not the raw image is kept
    remove_build_keyring || log "Could not remove all of the build keyring under ${BUILD_DIR}"

    if [ -f "${RAW_IMAGE:-/nonexistent}" ] && [ "${keep_raw}" = 0 ]; then
        log "Removing the raw image: ${why}"
        rm -f "${RAW_IMAGE}" || log "Could not remove the raw image ${RAW_IMAGE}"
    fi

    # Keep BUILD_DIR only while it holds a raw image kept above
    if [ ! -f "${RAW_IMAGE:-/nonexistent}" ]; then
        rm -rf "${BUILD_DIR}" || log "Could not remove ${BUILD_DIR}"
    fi
}

# The private build keyring holds a secret key made for this build alone: removed whenever the build exits
remove_build_keyring() {
    local gpg_dir="${BUILD_DIR:?}/gnupg"
    if [ -d "${gpg_dir}" ]; then
        gpgconf --homedir "${gpg_dir}" --kill all 2>/dev/null || true
        rm -rf "${gpg_dir}"
    fi
    rm -f "${BUILD_DIR:?}/pacman.conf" "${BUILD_DIR:?}/archlinuxarm.gpg"
}

# Write pacstrap's configuration: the host's, with the build keyring in place of the host's and the signature
# policy set, not inherited. Every SigLevel line goes, in [options] and in each repository.
write_build_pacman_conf() {
    local host_conf="$1" gpg_dir="$2" out="$3"
    sed -e '/^[[:space:]]*GPGDir[[:space:]]*=/d' \
        -e '/^[[:space:]]*SigLevel[[:space:]]*=/d' \
        -e "s|^\\[options\\].*|&\nGPGDir = ${gpg_dir}\nSigLevel = ${BUILD_SIGLEVEL}|" \
        "${host_conf}" > "${out}"
}

# True if a package signature policy, as pacman-conf prints it, requires trusted signatures
package_siglevel_ok() {
    case " $1 " in *" PackageRequired "*) ;; *) return 1 ;; esac
    case " $1 " in *" PackageTrustedOnly "*) ;; *) return 1 ;; esac
    case " $1 " in *" PackageNever "*|*" PackageOptional "*|*" PackageTrustAll "*) return 1 ;; esac
    return 0
}

# Read the signature policy back as pacman will use it, and fail the build if any repository would accept an
# unsigned package or one signed by an untrusted key. A repository that sets no package policy of its own uses
# the global one. An included file can still set one, so this reads the result rather than the file.
check_build_siglevel() {
    local conf="$1" out global repos repo own policy
    out="$(pacman-conf -c "${conf}" SigLevel)" || error "Could not read the signature policy from ${conf}"
    global="$(printf '%s\n' "${out}" | grep '^Package' | tr '\n' ' ' || true)"
    package_siglevel_ok "${global}" \
        || error "The build's global signature policy does not require trusted package signatures: ${global:-none}"
    repos="$(pacman-conf -c "${conf}" --repo-list)" || error "Could not list the repositories in ${conf}"
    [ -n "${repos}" ] || error "No repositories in ${conf}"
    for repo in ${repos}; do
        out="$(pacman-conf -c "${conf}" -r "${repo}" SigLevel)" || error "Could not read the signature policy of [${repo}]"
        own="$(printf '%s\n' "${out}" | grep '^Package' | tr '\n' ' ' || true)"
        policy="${own:-${global}}"
        package_siglevel_ok "${policy}" \
            || error "Repository [${repo}] does not require trusted package signatures: ${policy}"
    done
    log "Signature policy read back: trusted package signatures required in $(echo "${repos}" | wc -w) repositories"
}

setup_build_keyring() {
    log "Setting up a private pacman keyring for this build..."

    # pacstrap checks package signatures against the build host's keyring, not the target's. The host's own
    # keyring is not safe to use here: archlinux-keyring-wkd-sync rewrites it, and on a VM made from an old
    # snapshot that overdue job starts at boot, so keys go missing while packages are being checked.
    # This keyring belongs to this build alone.
    local gpg_dir="${BUILD_DIR}/gnupg"
    local key_file="${BUILD_DIR}/archlinuxarm.gpg"
    curl -fsSL --retry 3 --max-time 60 -o "${key_file}" "${ALARM_KEY_URL}" \
        || error "Could not download the Arch Linux ARM signing key"

    pacman-key --gpgdir "${gpg_dir}" --init || error "Could not initialize the build keyring"
    pacman-key --gpgdir "${gpg_dir}" --add "${key_file}" || error "Could not add the Arch Linux ARM signing key"

    # Adding a key does not trust it. Trust only this fingerprint; the keyring is new, so this fails if the
    # downloaded file did not hold it.
    pacman-key --gpgdir "${gpg_dir}" --lsign-key "${ALARM_KEY_FPR}" \
        || error "Could not trust signing key ${ALARM_KEY_FPR}"

    # The host's pacman configuration, with this keyring in place of the host's and the signature policy set
    PACMAN_CONF="${BUILD_DIR}/pacman.conf"
    write_build_pacman_conf /etc/pacman.conf "${gpg_dir}" "${PACMAN_CONF}"
    [ "$(pacman-conf -c "${PACMAN_CONF}" GPGDir)" = "${gpg_dir}" ] \
        || error "Could not point pacman at the build keyring"
    check_build_siglevel "${PACMAN_CONF}"
}

create_image() {
    log "Creating output directory..."
    mkdir -p "${OUTPUT_DIR}"
    # Image creation moved to setup_loop()
}

setup_loop() {
    log "Setting up loop device..."

    # Create raw image first (loop devices work with raw, not qcow2)
    RAW_IMAGE="${BUILD_DIR}/${IMAGE_NAME}.raw"
    truncate -s "${IMAGE_SIZE}" "${RAW_IMAGE}"

    # Attach to loop device with partition scanning
    LOOP_DEV=$(losetup --find --show --partscan "${RAW_IMAGE}")
    log "Attached to ${LOOP_DEV}"

    # Export for other functions
    export LOOP_DEV
    export RAW_IMAGE
}

create_partitions() {
    log "Creating GPT partitions with sfdisk..."
    # Use sfdisk with --no-reread to prevent automatic partition table reload
    # We'll manually trigger reload after to ensure proper udev processing
    # Note: sfdisk may exit with code 1 even on success with loop devices
    sfdisk --no-reread "${LOOP_DEV}" << EOF || true
label: gpt
unit: sectors
first-lba: 2048

start=2048, size=1048576, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI"
start=1050624, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="ROOT"
EOF

    # Force kernel to re-read partition table
    blockdev --rereadpt "${LOOP_DEV}" 2>/dev/null || true
    partprobe "${LOOP_DEV}" 2>/dev/null || true
    udevadm settle
    sleep 2

    # Verify partitions are visible - wait up to 10 seconds
    for i in {1..10}; do
        if [ -b "${LOOP_DEV}p1" ] && [ -b "${LOOP_DEV}p2" ]; then
            log "Partition devices are ready"
            return 0
        fi
        log "Waiting for partition devices... (attempt $i/10)"
        sleep 1
    done

    # If still not visible, try detach/reattach
    log "Partitions not visible after initial wait, detaching and reattaching loop device..."
    losetup -d "${LOOP_DEV}"
    udevadm settle
    sleep 2
    LOOP_DEV=$(losetup --find --show --partscan "${RAW_IMAGE}")
    export LOOP_DEV
    udevadm settle
    sleep 2

    # Final wait loop
    for i in {1..10}; do
        if [ -b "${LOOP_DEV}p1" ] && [ -b "${LOOP_DEV}p2" ]; then
            log "Partition devices are ready after reattach"
            return 0
        fi
        log "Waiting for partition devices after reattach... (attempt $i/10)"
        sleep 1
    done

    # Final check - fail if still not visible
    if [ ! -b "${LOOP_DEV}p1" ] || [ ! -b "${LOOP_DEV}p2" ]; then
        log "DEBUG: Contents of /dev:"
        ls -la /dev/loop* 2>&1 | head -20
        error "Failed to create partition devices for ${LOOP_DEV}"
    fi
}

format_filesystems() {
    log "Formatting filesystems..."
    mkfs.vfat -F32 -n EFI "${LOOP_DEV}p1"
    mkfs.ext4 -L ROOT "${LOOP_DEV}p2"
}

mount_filesystems() {
    log "Mounting filesystems..."
    mkdir -p "${MOUNT_DIR}"
    mount "${LOOP_DEV}p2" "${MOUNT_DIR}"
    mkdir -p "${MOUNT_DIR}/boot"
    mount "${LOOP_DEV}p1" "${MOUNT_DIR}/boot"
}

install_base_system() {
    log "Installing base system with pacstrap (this may take 5-10 minutes)..."
    # Signatures are checked against the build keyring that PACMAN_CONF names. -G: the image gets no keyring.
    # With neither -G nor -K, pacstrap copies the host's /etc/pacman.d/gnupg, its secret key included, into the
    # image; -K would make a keyring in the image at build time, with a secret key the same in every copy.
    # Each VM makes its own keyring at first boot instead (write_keyring_init_unit).
    pacstrap -C "${PACMAN_CONF}" -G "${MOUNT_DIR}" \
        ${BASE_PACKAGES} \
        ${CLOUD_PACKAGES} \
        ${BOOT_PACKAGES} \
        ${NETWORK_PACKAGES} \
        ${UTILITY_PACKAGES}
}

# Write the unit that makes the VM's own pacman keyring at its first boot, its helper and the drop-ins that make
# the keyring's users wait for it, under root, and enable the unit
write_keyring_init_unit() {
    local root="$1" u
    mkdir -p "${root}/etc/systemd/system/multi-user.target.wants" "${root}$(dirname "${KEYRING_INIT_HELPER}")"
    cat > "${root}/etc/systemd/system/${KEYRING_INIT_UNIT}" << 'UNIT_EOF'
[Unit]
Description=Initialize the pacman keyring on first boot
Documentation=man:pacman-key(8)
# The image ships no keyring, so each VM makes its own, with its own master key. Whether to run is decided by
# whether /etc/pacman.d/gnupg is a complete keyring, not by whether it exists (ExecCondition= below; what
# "complete" means is in /usr/local/sbin/pacman-keyring-firstboot). An empty or partial directory, made by
# anything else or left by an interrupted run, is moved aside and replaced; a complete keyring, made here or by
# hand with pacman-key --init and --populate, is never replaced.
# The keyring is written under /etc and populated from /usr/share/pacman/keyrings: both must be mounted.
After=local-fs.target
# The units below use the keyring. Each also carries a drop-in with Requires= and After= on this unit, so that it
# starts only once this unit has succeeded or been skipped because the keyring is complete, and not at all in a
# boot where this unit failed.
# archlinux-keyring-wkd-sync refreshes the keys of an existing keyring. Its timer is Persistent=true, so on a VM
# made from an older image it is overdue and starts at boot.
Before=archlinux-keyring-wkd-sync.service
# cloud-init's config and final stages can run pacman (packages, package_update_upgrade_install, runcmd). They
# run when these units start, also where cloud-init-main.service hosts the stages.
Before=cloud-config.service cloud-final.service
# A first login finds pacman ready. Ordering only, no requirement: sshd starts whether or not this unit succeeds,
# so that a VM whose keyring failed can still be reached and repaired.
Before=sshd.service

[Service]
Type=oneshot
RemainAfterExit=yes
# Exits 1 when the keyring is complete: the rest is skipped, the unit is not failed, and the units that require it
# still start (systemd.service(5), ExecCondition=). Exits 0 to run; 255 (the keyring could not be read) fails it.
ExecCondition=/usr/local/sbin/pacman-keyring-firstboot needed /etc/pacman.d/gnupg
# An incomplete keyring in the way is moved aside, to a dated name beside it, and logged; never merged into
ExecStartPre=/usr/local/sbin/pacman-keyring-firstboot set-aside /etc/pacman.d/gnupg
# What an interrupted first boot left under the temporary name
ExecStartPre=/usr/bin/rm -rf /etc/pacman.d/gnupg.firstboot
# The keyring is made under a temporary name and renamed into place only when complete. If --init or --populate
# fails, the unit fails (the journal says why), nothing is put in place, and the next boot runs it again.
ExecStart=/usr/bin/pacman-key --gpgdir /etc/pacman.d/gnupg.firstboot --init
# Naming no keyring, --populate loads every keyring under /usr/share/pacman/keyrings, and fails if there is none
ExecStart=/usr/bin/pacman-key --gpgdir /etc/pacman.d/gnupg.firstboot --populate
# Stop the gpg-agent the two steps started before the directory is renamed
ExecStart=/usr/bin/gpgconf --homedir /etc/pacman.d/gnupg.firstboot --kill all
ExecStart=/usr/bin/sync --file-system /etc/pacman.d/gnupg.firstboot
ExecStart=/usr/bin/mv --no-target-directory /etc/pacman.d/gnupg.firstboot /etc/pacman.d/gnupg
ExecStart=/usr/bin/sync --file-system /etc/pacman.d

[Install]
WantedBy=multi-user.target
UNIT_EOF
    cat > "${root}${KEYRING_INIT_HELPER}" << 'HELPER_EOF'
#!/bin/bash
# Used by pacman-keyring-init.service; written by the image build.
#   pacman-keyring-firstboot needed DIR
#       exits 0 if DIR is not a complete pacman keyring (the unit runs), 1 if it is (the unit is skipped), 255 if
#       that cannot be told (the unit fails, and the next boot tries again)
#   pacman-keyring-firstboot set-aside DIR
#       moves an incomplete keyring at DIR aside, to DIR.incomplete-<UTC time>, and says so
#
# A complete keyring is what "pacman-key --init" and then "pacman-key --populate" leave, here or by hand. It has:
#   - pubring.gpg and trustdb.gpg, not empty: --init writes both, and pacman-key's check_keyring refuses a
#     keyring that cannot read either;
#   - a secret key under private-keys-v1.d: --init makes the keyring's own master key, and --populate refuses
#     to run without one;
#   - in trustdb.gpg, an owner-trust value other than ultimate: --init gives only its own master key owner trust,
#     and that is ultimate; --populate imports the shipped keyrings' owner trust (/usr/share/pacman/keyrings/
#     *-trusted) and disables their revoked keys, neither of which is ultimate.
# An empty or stray directory, or one left by --init alone, is not complete.
set -u
dir="${2:-}"
[ -n "${dir}" ] || { echo "usage: pacman-keyring-firstboot needed|set-aside DIR" >&2; exit 255; }

# 0: complete; 1: not complete; 2: cannot tell
complete() {
    local tmp out rc
    [ -d "${dir}" ] || return 1
    [ -s "${dir}/pubring.gpg" ] && [ -s "${dir}/trustdb.gpg" ] || return 1
    compgen -G "${dir}/private-keys-v1.d/*.key" > /dev/null || return 1
    # Read the owner trust from a copy, so that nothing is written into the keyring and no agent starts for it
    tmp="$(mktemp -d)" || return 2
    if ! cp -- "${dir}/trustdb.gpg" "${tmp}/trustdb.gpg"; then
        rm -rf "${tmp}"
        return 2
    fi
    out="$(gpg --homedir "${tmp}" --batch --no-autostart --no-permission-warning --export-ownertrust)"
    rc=$?
    gpgconf --homedir "${tmp}" --kill all > /dev/null 2>&1
    rm -rf "${tmp}"
    [ "${rc}" -eq 0 ] || return 2
    printf '%s\n' "${out}" | grep -E '^[0-9A-Fa-f]+:[0-9]+:$' | grep -qv ':6:$' || return 1
    return 0
}

case "${1:-}" in
    needed)
        complete
        case $? in
            0) echo "${dir} is a complete pacman keyring: nothing to do"; exit 1 ;;
            1) echo "${dir} is not a complete pacman keyring: making one"; exit 0 ;;
            *) echo "Could not read the owner trust of ${dir}" >&2; exit 255 ;;
        esac
        ;;
    set-aside)
        [ -e "${dir}" ] || [ -L "${dir}" ] || exit 0
        complete
        case $? in
            0) echo "${dir} is a complete pacman keyring: not moving it" >&2; exit 1 ;;
            1) ;;
            *) echo "Could not read the owner trust of ${dir}: not moving it" >&2; exit 1 ;;
        esac
        base="${dir}.incomplete-$(date -u +%Y%m%dT%H%M%SZ)"
        aside="${base}"
        i=1
        while [ -e "${aside}" ] || [ -L "${aside}" ]; do
            aside="${base}.${i}"
            i=$((i + 1))
        done
        # A gpg-agent something else started for it
        if [ -d "${dir}" ] && [ ! -L "${dir}" ]; then
            gpgconf --homedir "${dir}" --kill all > /dev/null 2>&1 || echo "Could not stop a gpg-agent for ${dir}" >&2
        fi
        mv --no-target-directory -- "${dir}" "${aside}" || { echo "Could not move ${dir} aside" >&2; exit 1; }
        echo "Moved an incomplete pacman keyring aside: ${aside}"
        ;;
    *)
        echo "usage: pacman-keyring-firstboot needed|set-aside DIR" >&2
        exit 255
        ;;
esac
HELPER_EOF
    chmod 755 "${root}${KEYRING_INIT_HELPER}"
    # The drop-ins. systemd.unit(5): with Requires= and After= on a unit, this unit is not started if that unit
    # fails to start; a unit skipped because a condition was not met is not failed, so the units that require it
    # still start (systemd.service(5): an ExecCondition= command exiting 1 to 254 skips the unit, not failed).
    # Requires=, not Requisite=: Requisite= fails at once unless the unit is already active, and a skipped unit is
    # not active. With Requires=, a consumer started later in the boot (the wkd-sync timer) runs the unit again.
    for u in ${KEYRING_CONSUMERS}; do
        mkdir -p "${root}/etc/systemd/system/${u}.d"
        cat > "${root}/etc/systemd/system/${u}.d/pacman-keyring.conf" << DROPIN_EOF
# Written by the image build: this unit uses the VM's pacman keyring, which ${KEYRING_INIT_UNIT} makes at first
# boot. It starts only once that unit has succeeded, or been skipped because the keyring is complete; in a boot
# where that unit failed, it does not start (systemd.unit(5), Requires= with After=).
[Unit]
Requires=${KEYRING_INIT_UNIT}
After=${KEYRING_INIT_UNIT}
DROPIN_EOF
    done
    ln -sf "/etc/systemd/system/${KEYRING_INIT_UNIT}" \
        "${root}/etc/systemd/system/multi-user.target.wants/${KEYRING_INIT_UNIT}"
}

setup_first_boot_keyring() {
    log "Setting up the first-boot pacman keyring..."
    # Without a keyring to populate from, every first boot would fail
    compgen -G "${MOUNT_DIR}/usr/share/pacman/keyrings/*.gpg" > /dev/null \
        || error "The image has no pacman keyrings under /usr/share/pacman/keyrings"
    write_keyring_init_unit "${MOUNT_DIR}"
}

# Remove any pacman keyring from the image. With pacstrap -G none should be there; this makes sure. Returns
# non-zero if any part of the removal failed or the keyring is still there.
remove_target_keyring() {
    local dir="${MOUNT_DIR}/etc/pacman.d/gnupg" rc=0
    if [ -e "${dir}" ] || [ -L "${dir}" ]; then
        log "Removing a pacman keyring from the image (each VM makes its own at first boot)..."
        if [ -d "${dir}" ] && [ ! -L "${dir}" ]; then
            gpgconf --homedir "${dir}" --kill all || { log "Could not stop a gpg-agent for ${dir}"; rc=1; }
            # Overwrite the files before removing them
            find "${dir}" -type f -exec shred --remove -- {} + || { log "Could not overwrite every file in ${dir}"; rc=1; }
        fi
        rm -rf -- "${dir}" || rc=1
        if [ -e "${dir}" ] || [ -L "${dir}" ]; then
            log "Could not remove ${dir}"
            rc=1
        fi
    fi
    return "${rc}"
}

# Reads a byte stream as "od -An -v -tu1" prints it. Prints "secret <offset>" for the first OpenPGP secret-key
# (tag 5) or secret-subkey (tag 7) packet header, at any offset: a header is taken as one when the packet's version
# byte (3 to 6) and its public-key algorithm byte (an assigned number) follow it where RFC 4880 and RFC 9580 put
# them. Text never matches: the header byte is not ASCII and the version byte is a control byte. Otherwise prints
# "binary <offset>" for the first control byte other than tab, newline, vertical tab, form feed and carriage
# return: /etc/pacman.d holds text (mirror lists, hooks), and a compressed or otherwise encoded file could hide a
# key from the reads here.
# An awk program, so single-quoted on purpose
# shellcheck disable=SC2016
PGP_SECRET_PACKET_AWK='
{ for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
END {
    split("1 2 3 16 17 18 19 20 21 22 25 26 27 28", a, " ")
    for (k in a) alg[a[k]] = 1
    for (i = 0; i < n; i++) {
        c = b[i]; p = -1
        if (c == 197 || c == 199) {
            # New format: 0xC0 | tag; one-, two- or five-octet length
            l = b[i + 1]
            if (l < 192) p = i + 2; else if (l < 224) p = i + 3; else if (l == 255) p = i + 6
        } else if ((c >= 148 && c <= 151) || (c >= 156 && c <= 159)) {
            # Old format: 0x80 | tag << 2 | length type; one-, two-, four-octet or indeterminate length
            t = c % 4
            if (t == 0) p = i + 2; else if (t == 1) p = i + 3; else if (t == 2) p = i + 5; else p = i + 1
        }
        if (p < 0 || p >= n) continue
        v = b[p]
        if ((v == 4 || v == 5 || v == 6) && ((b[p + 5] "") in alg)) { print "secret " i; exit }
        if (v == 3 && ((b[p + 7] "") in alg)) { print "secret " i; exit }
    }
    for (i = 0; i < n; i++) {
        if (b[i] < 9 || (b[i] > 13 && b[i] < 32) || b[i] == 127) { print "binary " i; exit }
    }
}'

# Look for secret-key material in one regular file, by its content: returns 1, saying why on stderr, if the file
# holds any or cannot be read or parsed; 0 if it holds none. work is a private directory for this check.
file_has_no_secret_key() {
    local f="$1" work="$2" copy="$2/copy" home="$2/home" out rc
    # Read once: a read error is seen here, and every look below reads the same bytes
    if ! cat -- "${f}" > "${copy}"; then
        echo "  cannot read: ${f}" >&2
        return 1
    fi
    # A GnuPG private-key file (the private-keys-v1.d formats): an S-expression naming a private key, canonical
    # "(11:private-key", "(21:protected-private-key" or advanced and extended "Key: (private-key"
    grep -qaE '[(:]((protected|shadowed)-)?private-key' -- "${copy}"
    rc=$?
    case "${rc}" in
        0) echo "  a GnuPG private-key file: ${f}" >&2; return 1 ;;
        1) ;;
        *) echo "  cannot search: ${f}" >&2; return 1 ;;
    esac
    # OpenPGP secret-key or secret-subkey packets in binary, at any offset (also after other content), and any
    # file that is not text
    if ! out="$(od -An -v -tu1 -- "${copy}" | awk "${PGP_SECRET_PACKET_AWK}")"; then
        echo "  cannot scan: ${f}" >&2
        return 1
    fi
    case "${out}" in
        secret*) echo "  an OpenPGP secret-key packet at byte ${out#secret }: ${f}" >&2; return 1 ;;
        binary*) echo "  not a text file (a control byte at byte ${out#binary }): ${f}" >&2; return 1 ;;
    esac
    # The packets as gpg reads them: armored blocks anywhere in the file, binary from its start, compressed
    # packets opened. gpg names secret-key packets ":secret key packet:" and secret-subkey packets
    # ":secret sub key packet:". A file that is not OpenPGP data at all is fine; any other failure is not.
    [ -d "${home}" ] || mkdir -m 700 "${home}"
    out="$(LC_ALL=C gpg --homedir "${home}" --batch --no-autostart --no-permission-warning --list-packets -- "${copy}" 2> "${work}/gpg.err")"
    rc=$?
    if printf '%s\n' "${out}" | grep -qE '^:secret (sub )?key packet:'; then
        echo "  OpenPGP secret-key material: ${f}" >&2
        return 1
    fi
    if [ "${rc}" -ne 0 ] && ! grep -q 'no valid OpenPGP data found' "${work}/gpg.err"; then
        echo "  cannot parse as OpenPGP data ($(head -n 1 "${work}/gpg.err")): ${f}" >&2
        return 1
    fi
    return 0
}

# Look at every entry under the image's /etc/pacman.d: says on stderr, and returns 1, if a pacman keyring is
# there, if any file holds secret-key material (by content, whatever its name), if any entry is not a regular file
# or a directory, or if anything cannot be read or the look itself fails. Never calls error, so that cleanup can
# use it.
scan_target_keyring() {
    local dir="${MOUNT_DIR}/etc/pacman.d" work rec type path bad=0
    if [ -e "${dir}/gnupg" ] || [ -L "${dir}/gnupg" ]; then
        echo "  a pacman keyring: ${dir}/gnupg" >&2
        bad=1
    fi
    if [ ! -d "${dir}" ] || [ -L "${dir}" ]; then
        echo "  not a directory: ${dir}" >&2
        return 1
    fi
    work="$(mktemp -d "${BUILD_DIR}/scan.XXXXXX")" || { echo "  could not make a work directory" >&2; return 1; }
    if ! find "${dir}" -printf '%y %p\0' > "${work}/entries"; then
        echo "  could not list every entry under ${dir}" >&2
        bad=1
    fi
    while IFS= read -r -d '' rec; do
        type="${rec%% *}"
        path="${rec#* }"
        case "${type}" in
            d)
                if [ ! -r "${path}" ] || [ ! -x "${path}" ]; then
                    echo "  cannot read directory: ${path}" >&2
                    bad=1
                fi
                ;;
            f) file_has_no_secret_key "${path}" "${work}" || bad=1 ;;
            *) echo "  not a regular file or directory (type ${type}): ${path}" >&2; bad=1 ;;
        esac
    done < "${work}/entries"
    gpgconf --homedir "${work}/home" --kill all > /dev/null 2>&1
    rm -rf "${work}" || { echo "  could not remove ${work}" >&2; bad=1; }
    return "${bad}"
}

# Fail the build if the image holds a pacman keyring or any secret key under /etc/pacman.d. Passing is recorded
# for cleanup, which keeps a raw image after a later failure only if this passed.
check_target_keyring_absent() {
    scan_target_keyring \
        || error "The image holds a pacman keyring or secret key material under /etc/pacman.d, or it could not be checked (listed above)"
    TARGET_KEYRING_VERIFIED=1
    log "No pacman keyring or secret key in the image"
}

configure_system() {
    log "Configuring system..."

    # Generate fstab
    genfstab -U "${MOUNT_DIR}" >> "${MOUNT_DIR}/etc/fstab"

    # Configure via chroot
    arch-chroot "${MOUNT_DIR}" /bin/bash << 'CHROOT_EOF'
# Set timezone
ln -sf /usr/share/zoneinfo/UTC /etc/localtime
hwclock --systohc

# Set locale
echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

# Set hostname
echo "archlinux" > /etc/hostname

# Configure hosts
cat > /etc/hosts << 'HOSTS_EOF'
127.0.0.1   localhost
::1         localhost
127.0.1.1   archlinux.localdomain archlinux
HOSTS_EOF

# Enable services (create symlinks manually - systemctl doesn't work in chroot)
mkdir -p /etc/systemd/system/multi-user.target.wants
mkdir -p /etc/systemd/system/cloud-init.target.wants
ln -sf /usr/lib/systemd/system/sshd.service /etc/systemd/system/multi-user.target.wants/sshd.service
# cloud-init-main.service runs every stage; without it the other units find no socket and do nothing
for unit in cloud-init-main cloud-init-local cloud-init-network cloud-config cloud-final; do
    # A link to a unit the package no longer ships would be ignored at boot without a word
    [ -f "/usr/lib/systemd/system/${unit}.service" ] || { echo "cloud-init unit missing: ${unit}.service" >&2; exit 1; }
    ln -sf "/usr/lib/systemd/system/${unit}.service" "/etc/systemd/system/cloud-init.target.wants/${unit}.service"
done
ln -sf /usr/lib/systemd/system/cloud-init.target /etc/systemd/system/multi-user.target.wants/cloud-init.target
ln -sf /usr/lib/systemd/system/dhcpcd.service /etc/systemd/system/multi-user.target.wants/dhcpcd.service

# Configure sudo for wheel group
echo "%wheel ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/wheel
chmod 440 /etc/sudoers.d/wheel

# Security: Lock root account (cloud-init will manage user access)
passwd -l root

CHROOT_EOF
}

install_bootloader() {
    log "Installing GRUB bootloader for ARM64 UEFI..."

    arch-chroot "${MOUNT_DIR}" /bin/bash << 'CHROOT_EOF'
# Install GRUB for ARM64 UEFI
grub-install --target=arm64-efi \
    --efi-directory=/boot \
    --bootloader-id=GRUB \
    --removable

# Create explicit GRUB config for ARM64 (auto-detection doesn't work in OpenStack)
cat > /boot/grub/grub.cfg << 'GRUB_EOF'
set timeout=3
set default=0

menuentry 'Arch Linux' {
    set root=(hd0,gpt1)
    linux /Image root=LABEL=ROOT rw console=tty0 console=ttyAMA0,115200n8
    initrd /initramfs-linux.img
}
GRUB_EOF

echo "Created explicit GRUB configuration for ARM64"
CHROOT_EOF
}

configure_cloud_init() {
    log "Configuring cloud-init..."

    # Create cloud-init config supporting multiple cloud platforms
    cat > "${MOUNT_DIR}/etc/cloud/cloud.cfg.d/99-cloud-platforms.cfg" << 'CLOUD_EOF'
# Datasource configuration for multiple cloud platforms
datasource_list: [OpenStack, Ec2, Azure, GCE, NoCloud, ConfigDrive, None]

# OpenStack configuration
datasource:
  OpenStack:
    metadata_urls: ['http://169.254.169.254']
    max_wait: 120
    timeout: 50
    apply_network_config: true
  # EC2 (AWS) configuration
  Ec2:
    metadata_urls: ['http://169.254.169.254']
    max_wait: 120
    timeout: 50
  # Azure configuration
  Azure:
    apply_network_config: true
  # GCE (Google Cloud) configuration
  GCE:
    apply_network_config: true

# Disable root login, require SSH keys
disable_root: true
ssh_pwauth: false

# Let cloud platform handle network configuration
network:
  config: disabled

# Default user configuration
system_info:
  default_user:
    name: alarm
    lock_passwd: true
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
    groups: [wheel, adm, systemd-journal]
    shell: /bin/bash
  distro: arch
  paths:
    cloud_dir: /var/lib/cloud
    templates_dir: /etc/cloud/templates
  ssh_svcname: sshd
CLOUD_EOF

    # Critical: Cloud-init generator needs this symlink (Arch Linux packaging quirk)
    # The actual location is /usr/lib/cloud-init/ds-identify but cloud-init expects /usr/bin
    log "Creating ds-identify symlink..."
    arch-chroot "${MOUNT_DIR}" ln -sf /usr/lib/cloud-init/ds-identify /usr/bin/ds-identify
}

optimize_image() {
    log "Optimizing image..."

    # Clean up to reduce image size
    arch-chroot "${MOUNT_DIR}" /bin/bash << 'CHROOT_EOF'
# Clean package cache
pacman -Scc --noconfirm

# Remove temporary files
rm -rf /tmp/* /var/tmp/*
rm -rf /var/cache/pacman/pkg/*
rm -f /var/log/*.log
rm -f /root/.bash_history

# Truncate machine-id (will be regenerated on first boot)
# This ensures each VM gets a unique machine-id
truncate -s 0 /etc/machine-id

# Note: SSH host keys are regenerated by cloud-init, so no need to remove them here

# Zero out free space for better compression (optional, commented out to save time)
# dd if=/dev/zero of=/EMPTY bs=1M || true
# rm -f /EMPTY
CHROOT_EOF
}

finalize_image() {
    log "Converting to QCOW2 format..."

    # Ensure all writes are flushed to disk
    sync

    # Unmount filesystems with robust retry logic
    log "Unmounting filesystems..."

    # Kill any processes using the mount point
    log "Checking for processes using ${MOUNT_DIR}..."
    fuser -km "${MOUNT_DIR}" 2>/dev/null || true
    sleep 1

    # First attempt: normal recursive unmount
    if ! umount -R "${MOUNT_DIR}" 2>/dev/null; then
        log "First unmount attempt failed, syncing and retrying..."
        sync
        sleep 2

        # Second attempt: retry after sync
        if ! umount -R "${MOUNT_DIR}" 2>/dev/null; then
            log "Second unmount attempt failed, using lazy unmount..."
            # Final fallback: lazy unmount
            umount -l "${MOUNT_DIR}" || error "Failed to unmount ${MOUNT_DIR}"
        fi
    fi

    log "Filesystems unmounted successfully"

    # Detach loop device
    log "Detaching loop device ${LOOP_DEV}..."
    losetup -d "${LOOP_DEV}" || error "Failed to detach loop device"

    # Convert raw to qcow2 with compression
    log "Converting raw image to QCOW2 format (this may take a few minutes)..."
    qemu-img convert -f raw -O qcow2 -c \
        "${RAW_IMAGE}" \
        "${OUTPUT_DIR}/${IMAGE_NAME}.qcow2" || error "Failed to convert image"

    # Clean up raw image
    log "Cleaning up raw image..."
    rm -f "${RAW_IMAGE}"

    # Clean up build directory, the build keyring first
    remove_build_keyring
    rm -rf "${BUILD_DIR}"

    log "Conversion complete"
}

main() {
    # Check for root
    if [ "$EUID" -ne 0 ]; then
        error "This script must be run as root"
    fi

    # Check for required tools
    for cmd in qemu-img losetup partprobe blockdev sfdisk mkfs.vfat mkfs.ext4 pacstrap arch-chroot genfstab truncate curl pacman-key pacman-conf gpg gpgconf shred od awk; do
        if ! command -v "$cmd" &> /dev/null; then
            error "Required command not found: $cmd"
        fi
    done

    # Setup cleanup trap
    trap cleanup EXIT INT TERM

    # Execute build steps
    log "Starting Arch Linux ARM64 cloud image build..."
    setup_build_keyring
    create_image
    setup_loop
    create_partitions
    format_filesystems
    mount_filesystems
    install_base_system
    configure_system
    setup_first_boot_keyring
    install_bootloader
    configure_cloud_init
    optimize_image
    # After the last step that runs pacman in the image
    remove_target_keyring || error "Could not remove the pacman keyring from the image"
    check_target_keyring_absent
    finalize_image

    log "Build complete: ${OUTPUT_DIR}/${IMAGE_NAME}.qcow2"

    # Display image info
    qemu-img info "${OUTPUT_DIR}/${IMAGE_NAME}.qcow2"

    log "Image ready for upload to cloud platforms"
    log "To create raw format: qemu-img convert -f qcow2 -O raw ${OUTPUT_DIR}/${IMAGE_NAME}.qcow2 ${OUTPUT_DIR}/${IMAGE_NAME}.raw"
}

# Run only when executed, not when sourced (the tests source this file)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
