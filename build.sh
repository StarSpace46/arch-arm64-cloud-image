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
# - gzip (gzip package), sha256sum, base64, realpath, stat (coreutils package), find, xargs (findutils), grep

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

# Set by check_target_keyring_absent alone, when it passes, or by cleanup's own remove-and-check: the image was
# checked in this run (no keyring, nothing unaccounted for under /etc/pacman.d, no known key anywhere). Only then is
# the raw image renamed from ${IMAGE_NAME}.unverified.raw to ${IMAGE_NAME}.raw (mark_raw_image_verified).
TARGET_KEYRING_VERIFIED=0
# Set by check_target_known_keys when the search for the known keys over the whole image passes in this run
TARGET_KNOWN_KEYS_ABSENT=0
# Set by cleanup when an unverified raw image could be neither removed nor emptied, or when secret key material is
# still there at its end: the script exits non-zero
CLEANUP_FAILED=0

# pacstrap copies the host's mirror list into the image (no -M); the host's own keyring holds secret key files
# that the known-key search looks for in the image (they are only hashed, never copied)
HOST_MIRRORLIST="/etc/pacman.d/mirrorlist"
HOST_GNUPG="/etc/pacman.d/gnupg"

# Functions
log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*"
}

error() {
    echo "[ERROR] $*" >&2
    cleanup
    exit 1
}

# Runs at most once (error calls it, then the EXIT trap calls it again) and never calls error. Every command here
# is guarded: whatever fails is logged and cleanup goes on, so that it always unmounts, detaches, removes the build
# keyring and decides on the raw image. It fails closed on the raw image: one not checked in this run is removed,
# or emptied if it cannot be removed; if neither works, it says so on stderr and the script exits non-zero.
# Last, it looks whether any of the build's secret key material is still there (the build keyring; the known-key
# search's exports and copy of the host's keyring), whatever the deletes answered: if so, it names it on stderr and
# the script exits non-zero, also when a checked raw image is kept and after an otherwise successful run.
# A signal cannot end it half way: INT, TERM and HUP are ignored from its start, for the commands it runs too.
# No write of its own can end it: every log and echo here is guarded (|| true), and the exit status does not
# depend on any line being written. A write to a pipe whose reader has gone raises SIGPIPE, which would kill a
# non-interactive bash outright (bash(1): its default disposition terminates the shell; no command and no trap
# runs after it), so SIGPIPE is ignored from here on, as main also does for the whole run: such a write then
# fails with EPIPE, as a write to a full device fails with ENOSPC, and is guarded like any other failure. The
# functions it calls run in a condition or with || (errexit does not apply in them) and never call error.
cleanup() {
    [ -z "${CLEANUP_DONE:-}" ] || return 0
    # Before CLEANUP_DONE: a signal's own call of cleanup after it would return at once, and the script exit
    trap '' PIPE INT TERM HUP
    CLEANUP_DONE=1
    log "Cleaning up..." || true

    # A raw image is kept after a failure only if it was checked in this run: by check_target_keyring_absent, or
    # here, by removing the keyring and running the same checks while the image is mounted. Only then does it carry
    # the verified name. In every other case it is removed below.
    local keep_raw=0 why=""
    if [ "${TARGET_KEYRING_VERIFIED}" = 1 ]; then
        keep_raw=1
    elif mountpoint -q "${MOUNT_DIR}" 2>/dev/null; then
        # Kill any processes using the mount point
        fuser -km "${MOUNT_DIR}" 2>/dev/null || log "fuser found nothing to stop, or failed" || true
        sleep 1 || true
        if remove_target_keyring && scan_target_known_keys && scan_target_keyring && mark_raw_image_verified; then
            keep_raw=1
            log "Checked the image: no pacman keyring, nothing unaccounted for under /etc/pacman.d, no known key" || true
        else
            why="its pacman keyring could not be removed, or the image did not pass the checks"
        fi
    else
        why="the image is not mounted, so it was never checked in this run"
    fi

    # Sync before unmounting
    sync || log "sync failed" || true

    # Try recursive unmount, fall back to lazy unmount if needed
    if ! umount -R "${MOUNT_DIR}" 2>/dev/null; then
        log "Normal unmount failed, trying lazy unmount..." || true
        umount -l "${MOUNT_DIR}" 2>/dev/null || log "Lazy unmount of ${MOUNT_DIR} failed (or it was not mounted)" || true
    fi

    # Detach loop device if set
    if [ -n "${LOOP_DEV:-}" ]; then
        losetup -d "${LOOP_DEV}" 2>/dev/null || log "Could not detach ${LOOP_DEV}" || true
    fi

    # The build keyring, its configuration and the known-key material go whether or not the raw image is kept
    remove_build_keyring || log "Could not remove all of the build keyring under ${BUILD_DIR}" || true

    if [ "${keep_raw}" = 0 ] && { [ -e "${RAW_IMAGE:-/nonexistent}" ] || [ -L "${RAW_IMAGE:-/nonexistent}" ]; }; then
        log "Removing the raw image: ${why}" || true
        rm -f -- "${RAW_IMAGE}" || log "Could not remove the raw image ${RAW_IMAGE}" || true
        if [ -e "${RAW_IMAGE}" ] || [ -L "${RAW_IMAGE}" ]; then
            # A different permission from unlinking: emptying it removes the image's content
            truncate -s 0 -- "${RAW_IMAGE}" || log "Could not truncate the raw image ${RAW_IMAGE}" || true
            if [ -f "${RAW_IMAGE}" ] && [ ! -L "${RAW_IMAGE}" ] && [ ! -s "${RAW_IMAGE}" ]; then
                log "Emptied the raw image instead (zero bytes): ${RAW_IMAGE}" || true
            else
                echo "[ERROR] unverified image left: ${RAW_IMAGE}: it was not checked and must not be used" >&2 || true
                CLEANUP_FAILED=1
            fi
        fi
    fi

    # Keep BUILD_DIR only while it holds a raw image (kept above, or left)
    if [ ! -e "${RAW_IMAGE:-/nonexistent}" ] && [ ! -L "${RAW_IMAGE:-/nonexistent}" ]; then
        rm -rf "${BUILD_DIR}" || log "Could not remove ${BUILD_DIR}" || true
    fi

    # Read back after the last delete: what is there now decides, not what the deletes answered. The flag is set
    # first, so that the exit status does not depend on the line being written.
    local left
    for left in "${BUILD_DIR}/gnupg" "${BUILD_DIR}/known-keys"; do
        if [ -e "${left}" ] || [ -L "${left}" ]; then
            CLEANUP_FAILED=1
            echo "[ERROR] secret key material left: ${left}: it could not be deleted; delete it by hand" >&2 || true
        fi
    done

    # An unverified image that could be neither removed nor emptied, or secret key material left: the script exits
    # non-zero, also from the EXIT trap after an otherwise successful run
    if [ "${CLEANUP_FAILED}" = 1 ]; then
        exit 1
    fi
    return 0
}

# The raw image has been checked in this run: rename it to the verified name and record that. A rename of a
# loop-attached file is safe (the loop device holds the file, not its name). Returns non-zero, and records
# nothing, if the rename fails.
mark_raw_image_verified() {
    local verified="${BUILD_DIR}/${IMAGE_NAME}.raw"
    if [ "${RAW_IMAGE:-}" != "${verified}" ]; then
        if [ -z "${RAW_IMAGE:-}" ] || [ ! -f "${RAW_IMAGE}" ] || [ -L "${RAW_IMAGE}" ]; then
            echo "  no raw image to mark verified: ${RAW_IMAGE:-none}" >&2
            return 1
        fi
        mv --no-target-directory -- "${RAW_IMAGE}" "${verified}" || return 1
        RAW_IMAGE="${verified}"
        export RAW_IMAGE
    fi
    TARGET_KEYRING_VERIFIED=1
}

# The private build keyring holds a secret key made for this build alone: removed whenever the build exits.
# Returns non-zero if it or the known-key search's material is still there afterwards. Callers use it in a condition
# or with ||, so that a delete that complains does not end it: what is left decides.
remove_build_keyring() {
    local gpg_dir="${BUILD_DIR:?}/gnupg"
    if [ -d "${gpg_dir}" ]; then
        gpgconf --homedir "${gpg_dir}" --kill all 2>/dev/null || true
        rm -rf "${gpg_dir}"
    fi
    # The known-key search's material (prepare_known_key_search) goes with the keyring it was made from
    rm -rf "${BUILD_DIR:?}/known-keys"
    rm -f "${BUILD_DIR:?}/pacman.conf" "${BUILD_DIR:?}/archlinuxarm.gpg"
    [ ! -e "${BUILD_DIR:?}/gnupg" ] && [ ! -e "${BUILD_DIR:?}/known-keys" ]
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

    # Create raw image first (loop devices work with raw, not qcow2). Its name says it is unverified until the
    # image has been checked in this run (mark_raw_image_verified); anything a failure leaves says so by its name.
    RAW_IMAGE="${BUILD_DIR}/${IMAGE_NAME}.unverified.raw"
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
# whether /etc/pacman.d/gnupg is a complete keyring: one that works, tested in a copy (ExecCondition= below; what
# "complete" means is in /usr/local/sbin/pacman-keyring-firstboot). A keyring whose master key works but which
# misses shipped keys is populated in place, never replaced; one without a working master key (none, empty,
# stray, an interrupted --init) is replaced by a new one, made and tested under a temporary name first.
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
# still start (systemd.service(5), ExecCondition=). Exits 0 to run; 255 (the keyring could not be tested) fails it.
ExecCondition=/usr/local/sbin/pacman-keyring-firstboot needed /etc/pacman.d/gnupg
# Repairs the keyring in place when its master key works; otherwise makes a new one under
# /etc/pacman.d/gnupg.firstboot, tests it, moves the old one aside and renames the new one into place. Any failure
# fails the unit (the journal says why), nothing incomplete is renamed into place, and the next boot runs it again.
ExecStart=/usr/local/sbin/pacman-keyring-firstboot setup /etc/pacman.d/gnupg

[Install]
WantedBy=multi-user.target
UNIT_EOF
    cat > "${root}${KEYRING_INIT_HELPER}" << 'HELPER_EOF'
#!/bin/bash
# Used by pacman-keyring-init.service; written by the image build.
#   pacman-keyring-firstboot needed DIR
#       exits 0 if DIR is not a complete pacman keyring (the unit runs), 1 if it is (the unit is skipped), 255 if
#       that cannot be told (the unit fails, and the next boot tries again)
#   pacman-keyring-firstboot setup DIR
#       makes DIR a complete pacman keyring, as below; exits non-zero, saying why, if it cannot
#
# Complete means the keyring does its job, tested in a throwaway copy (nothing is written into DIR, and the
# gpg-agent the test starts is stopped and the copy removed). All of:
#   (a) a working master key: a secret key ("sec" record of gpg --with-colons --with-keygrip --list-secret-keys;
#       its "fpr" field 10 and "grp" field 10 follow it) whose owner trust is ultimate ("<fpr>:6:" in
#       gpg --export-ownertrust), whose key file private-keys-v1.d/<keygrip>.key is there, and which signs a scratch
#       message that then verifies ("[GNUPG:] VALIDSIG" naming that fingerprint as signer and primary key, from
#       gpg --status-fd 1 --verify). This proves the secret and the public key match, not just that files exist.
#   (b) the shipped keys trusted through it: pacman-key --populate (populate_keyring) reads every keyring
#       /usr/share/pacman/keyrings/<name>.gpg, locally signs each key in <name>-trusted with the master key and
#       imports that file's owner trust. So each fingerprint in each <name>-trusted ("<fpr>:<level>:") must have
#       that owner trust in gpg --export-ownertrust, and a validity (field 2 of its "pub" record in
#       gpg --with-colons --list-keys, after gpg --check-trustdb) of f or u, which only those local signatures give;
#       except a key that the shipped keyring file itself carries as expired (e) or revoked (r), read with
#       gpg --show-keys --with-colons from <name>.gpg, whose validity must read the same.
#   (c) the shipped revoked keys disabled: populate_keyring disables each key in <name>-revoked
#       (gpg --edit-key, "disable"). So each fingerprint in each <name>-revoked that <name>.gpg holds must be in the
#       keyring with the D flag (field 12 of its "pub" record). A fingerprint <name>.gpg does not hold is never
#       imported by --populate, so it is not looked for.
#   (d) every shipped key present: each primary key that <name>.gpg holds (the "fpr" record after each "pub" of
#       gpg --show-keys --with-colons <name>.gpg, read from the shipped file at each run) is in the keyring
#       (gpg --with-colons --list-keys). --populate imports every key of <name>.gpg, packagers' keys included,
#       which are trusted only through the master keys' signatures, not listed in <name>-trusted.
#   (e) no shipped key disabled unless revoked: none of those keys carries the D flag (field 12 of its "pub"
#       record) unless its fingerprint is in <name>-revoked. --populate disables only those.
#   (d) and (e) do not require any validity (field 2) of a key outside <name>-trusted: whether a packager's key
#   is valid depends on its signatures by the master keys, and is pacman's to judge when it checks a package.
# With no keyring under /usr/share/pacman/keyrings, nothing is complete (--populate refuses to run there).
#
# What setup does, by what the test finds:
#   complete: nothing.
#   (a) holds, (b), (c), (d) or (e) does not (for example --init without --populate, a shipped key deleted, or
#   keys the keyring package added or revoked since): pacman-key --populate in place, as the keyring package's own
#   upgrade does, then the same test; setup fails if it still does not pass. A keyring whose master key works is
#   never moved aside. --populate imports and disables keys, it never enables one: a shipped key disabled by hand
#   that <name>-revoked does not list stays disabled, so setup fails and the unit fails at each boot (a VM whose
#   trust is managed by hand disables the unit).
#   (a) does not hold (no directory, empty, stray, an interrupted --init, a master key that does not sign): a new
#   keyring is made under DIR.firstboot with pacman-key --init and --populate and must pass the same test before
#   anything else is done; only then is DIR moved aside, to DIR.incomplete-<UTC time>, and the new keyring renamed
#   into place. Making the new keyring first also shows the test itself works in this boot; DIR is then tested
#   again and kept (populated in place if need be) if its master key works on that second test, so a keyring is
#   never moved aside because gpg could not run. If anything fails, setup fails and nothing is renamed into place.
set -u
dir="${2:-}"
[ -n "${dir}" ] || { echo "usage: pacman-keyring-firstboot needed|setup DIR" >&2; exit 255; }
keyrings=/usr/share/pacman/keyrings

g_() { gpg --homedir "$1" --batch --no-permission-warning "${@:2}"; }

# Test a copy of a keyring (see above). 0: complete; 1: (a) holds, (b) to (e) do not all; 3: (a) does not hold.
test_copy() {
    local g="$1" tmp="$2" secs ot keys fpr grip master="" k name v s flags level
    secs="$(g_ "$g" --with-colons --with-keygrip --list-secret-keys 2>/dev/null)" || return 3
    ot="$(g_ "$g" --export-ownertrust 2>/dev/null)" || return 3
    printf 'pacman-keyring-firstboot test message\n' > "${tmp}/msg" || return 3
    while read -r fpr grip; do
        [ -n "${fpr}" ] && [ -n "${grip}" ] || continue
        printf '%s\n' "${ot}" | grep -qx "${fpr}:6:" || continue
        [ -f "${g}/private-keys-v1.d/${grip}.key" ] || continue
        rm -f "${tmp}/msg.sig"
        g_ "$g" --yes --pinentry-mode loopback --passphrase '' --local-user "${fpr}!" \
            --output "${tmp}/msg.sig" --detach-sign "${tmp}/msg" > /dev/null 2>&1 || continue
        if g_ "$g" --status-fd 1 --verify "${tmp}/msg.sig" "${tmp}/msg" 2> /dev/null \
            | grep -qE "^\[GNUPG:\] VALIDSIG ${fpr} .* ${fpr}\$"; then
            master="${fpr}"
            break
        fi
    done < <(printf '%s\n' "${secs}" | awk -F: '
        /^sec:/ { want = 1; fpr = ""; next }
        /^ssb:/ { want = 0; next }
        want && /^fpr:/ && fpr == "" { fpr = $10; next }
        want && /^grp:/ { print fpr, $10; want = 0 }')
    [ -n "${master}" ] || return 3

    # (b) to (e), against what the shipped keyrings say
    compgen -G "${keyrings}/*.gpg" > /dev/null || return 1
    g_ "$g" --check-trustdb > /dev/null 2>&1 || return 1
    keys="$(g_ "$g" --with-colons --list-keys 2>/dev/null | awk -F: '
        /^pub:/ { v = $2; f = $12; want = 1; next }
        want && /^fpr:/ { print $10, v, f; want = 0 }')" || return 1
    mkdir -m 700 "${tmp}/show" || return 1
    for k in "${keyrings}"/*.gpg; do
        name="${k%.gpg}"
        # Fingerprint and validity of each key as the shipped file carries it (- unless expired or revoked)
        s="$(g_ "${tmp}/show" --with-colons --show-keys "${k}" 2>/dev/null | awk -F: '
            /^pub:/ { v = $2; want = 1; next }
            want && /^fpr:/ { print $10, v; want = 0 }')" || return 1
        if [ -s "${name}-trusted" ]; then
            while IFS=: read -r fpr level _; do
                [ -n "${fpr}" ] && [ "${fpr:0:1}" != "#" ] || continue
                printf '%s\n' "${ot}" | grep -qx "${fpr}:${level}:" || return 1
                v="$(printf '%s\n' "${keys}" | awk -v f="${fpr}" '$1 == f { print $2; exit }')"
                case "$(printf '%s\n' "${s}" | awk -v f="${fpr}" '$1 == f { print $2; exit }')" in
                    "") return 1 ;;
                    e) [ "${v}" = e ] || return 1 ;;
                    r) [ "${v}" = r ] || return 1 ;;
                    *) case "${v}" in f|u) ;; *) return 1 ;; esac ;;
                esac
            done < "${name}-trusted"
        fi
        if [ -s "${name}-revoked" ]; then
            while read -r fpr _; do
                [ -n "${fpr}" ] && [ "${fpr:0:1}" != "#" ] || continue
                printf '%s\n' "${s}" | awk -v f="${fpr}" '$1 == f { found = 1 } END { exit !found }' || continue
                flags="$(printf '%s\n' "${keys}" | awk -v f="${fpr}" '$1 == f { print "x" $3; exit }')"
                case "${flags}" in x*D*) ;; *) return 1 ;; esac
            done < "${name}-revoked"
        fi
        # (d) every primary key the shipped file holds is in the keyring; (e) none is disabled unless
        # <name>-revoked lists it
        while read -r fpr _; do
            [ -n "${fpr}" ] || continue
            flags="$(printf '%s\n' "${keys}" | awk -v f="${fpr}" '$1 == f { print "x" $3; exit }')"
            [ -n "${flags}" ] || return 1
            case "${flags}" in
                x*D*)
                    [ -f "${name}-revoked" ] || return 1
                    awk -v f="${fpr}" '$1 == f { found = 1 } END { exit !found }' "${name}-revoked" || return 1
                    ;;
            esac
        done <<< "${s}"
    done
    return 0
}

# Test DIR (see above) in a throwaway copy. 0: complete; 1: the master key works, the rest not; 3: no working
# master key (also when DIR is not a directory); 2: cannot tell (no copy could be made).
check() {
    local d="$1" tmp rc
    [ -d "${d}" ] && [ ! -L "${d}" ] || return 3
    tmp="$(mktemp -d)" || return 2
    if ! cp -R -- "${d}" "${tmp}/gnupg"; then
        rm -rf "${tmp}"
        return 2
    fi
    # A gpg-agent socket copied from DIR would point at an agent that is not this copy's
    find "${tmp}/gnupg" -type s -delete || { rm -rf "${tmp}"; return 2; }
    test_copy "${tmp}/gnupg" "${tmp}"
    rc=$?
    gpgconf --homedir "${tmp}/gnupg" --kill all > /dev/null 2>&1
    rm -rf "${tmp}"
    return "${rc}"
}

# The master key works and the rest does not: pacman-key --populate in place, then the same test
populate_in_place() {
    local prc
    echo "${dir} has a working master key but is not complete: populating it in place"
    pacman-key --gpgdir "${dir}" --populate
    prc=$?
    gpgconf --homedir "${dir}" --kill all > /dev/null 2>&1
    [ "${prc}" -eq 0 ] || { echo "pacman-key --populate failed for ${dir}" >&2; return 1; }
    check "${dir}" || { echo "${dir} is still not complete after --populate" >&2; return 1; }
    sync --file-system "${dir}" || return 1
    echo "Populated ${dir} in place: complete"
}

case "${1:-}" in
    needed)
        check "${dir}"
        case $? in
            0) echo "${dir} is a complete pacman keyring: nothing to do"; exit 1 ;;
            1|3) echo "${dir} is not a complete pacman keyring"; exit 0 ;;
            *) echo "Could not test ${dir}" >&2; exit 255 ;;
        esac
        ;;
    setup)
        check "${dir}"
        rc=$?
        case "${rc}" in
            0)
                echo "${dir} is a complete pacman keyring: nothing to do"
                exit 0
                ;;
            1)
                populate_in_place || exit 1
                exit 0
                ;;
            3) ;;
            *)
                echo "Could not test ${dir}: nothing changed" >&2
                exit 1
                ;;
        esac
        # No working master key: make a new keyring under a temporary name and test it before anything moves
        new="${dir}.firstboot"
        echo "${dir} has no working master key: making a new keyring"
        rm -rf -- "${new}" || { echo "Could not remove ${new}" >&2; exit 1; }
        pacman-key --gpgdir "${new}" --init
        prc=$?
        # Naming no keyring, --populate loads every keyring under /usr/share/pacman/keyrings, and fails if none
        [ "${prc}" -eq 0 ] && pacman-key --gpgdir "${new}" --populate
        prc=$?
        gpgconf --homedir "${new}" --kill all > /dev/null 2>&1
        [ "${prc}" -eq 0 ] || { echo "pacman-key --init or --populate failed: nothing renamed into place" >&2; exit 1; }
        check "${new}" || { echo "The new keyring ${new} is not complete: nothing renamed into place" >&2; exit 1; }
        sync --file-system "${new}" || exit 1
        # The test has now worked in this boot (on the new keyring). Test the old one again before moving it: if its
        # master key works after all, it is kept (and populated in place if need be) and the new one is dropped.
        check "${dir}"
        rc=$?
        case "${rc}" in
            0|1)
                rm -rf -- "${new}" || echo "Could not remove ${new}" >&2
                echo "${dir} has a working master key on a second test: keeping it"
                [ "${rc}" = 0 ] && exit 0
                populate_in_place || exit 1
                exit 0
                ;;
            3) ;;
            *) echo "Could not test ${dir}: nothing renamed into place" >&2; exit 1 ;;
        esac
        if [ -e "${dir}" ] || [ -L "${dir}" ]; then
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
            echo "Moved a pacman keyring without a working master key aside: ${aside}"
        fi
        mv --no-target-directory -- "${new}" "${dir}" || { echo "Could not rename ${new} to ${dir}" >&2; exit 1; }
        sync --file-system "$(dirname -- "${dir}")" || exit 1
        echo "Made a new pacman keyring: ${dir}"
        ;;
    *)
        echo "usage: pacman-keyring-firstboot needed|setup DIR" >&2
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

# A backstop, not the check that establishes absence: it recognises some forms of secret-key material in one
# regular file (GnuPG private-key files, OpenPGP secret-key packets in binary or armored, and any file that is not
# text), not every form (base64 of a binary export, or an encrypted message, is text and passes it). Absence is
# established by provenance (scan_target_keyring), construction and the known-key search. Returns 1, saying why
# on stderr, if the file holds what it recognises or cannot be read or parsed; 0 otherwise. work is a private
# directory for this check.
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

# Account for every entry under the image's /etc/pacman.d (provenance): says on stderr, naming the path, and
# returns 1, if a pacman keyring is there; if any regular file is neither (i) owned by an installed package whose
# mtree in the image's own local database (var/lib/pacman/local/<pkg>/mtree, gzip) gives a sha256digest equal to
# the file's, nor (ii) /etc/pacman.d/mirrorlist byte-identical to the host's (pacstrap copies the host's mirror
# list into the image after installing, as the build does not pass -M; the build itself writes nothing there);
# if any entry is not a regular file or a directory; or if anything cannot be read, or the look itself fails.
# A file that is not accounted for fails whatever its content or encoding. Every regular file also goes through
# file_has_no_secret_key, a backstop that recognises some forms of secret-key material; absence of the keys
# that matter is established by this provenance rule, by construction (check_build_keys_outside_target) and by
# the search for the known keys over the whole image (scan_target_known_keys), not by recognising formats.
# Never calls error, so that cleanup can use it.
scan_target_keyring() {
    local dir="${MOUNT_DIR}/etc/pacman.d" localdb="${MOUNT_DIR}/var/lib/pacman/local" work rec type path rel
    local sum owners pkg digest ok bad=0 rc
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
                continue
                ;;
            f) ;;
            *) echo "  not a regular file or directory (type ${type}): ${path}" >&2; bad=1; continue ;;
        esac
        file_has_no_secret_key "${path}" "${work}" || bad=1
        rel="${path#"${MOUNT_DIR}"/}"
        if ! sum="$(sha256sum < "${path}")"; then
            echo "  cannot read: ${path}" >&2
            bad=1
            continue
        fi
        sum="${sum%% *}"
        # (i) The packages that list the file in their file list, and the digest each one's mtree gives it
        ok=0
        owners=""
        for pkg in "${localdb}"/*/; do
            [ -f "${pkg}desc" ] || continue
            grep -qFx -- "${rel}" "${pkg}files" 2>/dev/null
            rc=$?
            case "${rc}" in
                0) owners="${owners} ${pkg}" ;;
                1) ;;
                *) echo "  cannot read the file list of package ${pkg}: ${path}" >&2; bad=1 ;;
            esac
        done
        for pkg in ${owners}; do
            if ! gzip -dc -- "${pkg}mtree" > "${work}/mtree"; then
                echo "  cannot read the mtree of package ${pkg} that owns it: ${path}" >&2
                bad=1
                continue
            fi
            if ! digest="$(awk -v n="./${rel}" '$1 == n { for (i = 2; i <= NF; i++) if ($i ~ /^sha256digest=/) { print substr($i, 14); exit } }' "${work}/mtree")"; then
                echo "  cannot read the mtree of package ${pkg} that owns it: ${path}" >&2
                bad=1
                continue
            fi
            [ -n "${digest}" ] && [ "${digest}" = "${sum}" ] && ok=1
        done
        # (ii) The mirror list pacstrap copies from the host
        if [ "${ok}" = 0 ] && [ "${rel}" = "etc/pacman.d/mirrorlist" ]; then
            if ! digest="$(sha256sum < "${HOST_MIRRORLIST}")"; then
                echo "  cannot read the host's mirror list ${HOST_MIRRORLIST}: ${path}" >&2
                bad=1
            elif [ "${digest%% *}" = "${sum}" ]; then
                ok=1
            fi
        fi
        if [ "${ok}" = 0 ]; then
            if [ -n "${owners}" ]; then
                echo "  not as its package installed it (sha256 differs from the package's mtree), and not the host's mirror list: ${path}" >&2
            else
                echo "  owned by no installed package, and not the host's mirror list: ${path}" >&2
            fi
            bad=1
        fi
    done < "${work}/entries"
    gpgconf --homedir "${work}/home" --kill all > /dev/null 2>&1
    rm -rf "${work}" || { echo "  could not remove ${work}" >&2; bad=1; }
    return "${bad}"
}

# Construction: the only secret keys the build holds are its own build keyring's (under BUILD_DIR) and, on the
# host, the host's keyring, which pacstrap -G does not copy. Fail the build, before pacstrap, unless BUILD_DIR and
# the keyring pacstrap's configuration names lie outside the image's mount point.
check_build_keys_outside_target() {
    local build mount gpgdir
    build="$(realpath -m -- "${BUILD_DIR}")" || error "Could not resolve ${BUILD_DIR}"
    mount="$(realpath -m -- "${MOUNT_DIR}")" || error "Could not resolve ${MOUNT_DIR}"
    case "${build}/" in
        "${mount}/"*) error "The build directory ${build} is inside the image's mount point ${mount}" ;;
    esac
    gpgdir="$(pacman-conf -c "${PACMAN_CONF}" GPGDir)" || error "Could not read GPGDir from ${PACMAN_CONF}"
    gpgdir="$(realpath -m -- "${gpgdir}")" || error "Could not resolve ${gpgdir}"
    case "${gpgdir}/" in
        "${mount}/"*) error "The build keyring ${gpgdir} is inside the image's mount point ${mount}" ;;
        "${build}/"*) ;;
        *) error "The build keyring ${gpgdir} is not the build's own (under ${build})" ;;
    esac
    log "The build directory and its keyring are outside the image's mount point"
}

# Prepare the search for the known keys (scan_target_known_keys), under BUILD_DIR/known-keys (mode 700, files
# 600), removed with the build keyring and never printed:
#   names    the keygrip of each secret key file of the build keyring and of the host's keyring
#            (private-keys-v1.d/<keygrip>.key; the host has none when it has no keyring, and that is logged);
#   sums     the sha256 and size of each of those files;
#   windows  fixed strings from the binary secret exports of the build keyring and of the host's keyring that
#            occur in neither public export: 12-byte raw windows (none holding a newline or NUL byte), and
#            16-character base64 windows of each export at each of the three byte alignments. A base64 text of an
#            export, wrapped at any width from 60 to 76 columns (an ASCII-armored export among them), holds every
#            one of its 16-character windows that does not cross a line end; the windows are taken back to back,
#            so a line end falls inside at most one of them in each 64-character stretch of a line, and most of
#            them stay whole.
# The host's secret keys are exported from a copy of its keyring made under known-keys, never from the keyring
# itself: gpg writes into the home it is given (its trust database, a random seed, an agent's sockets) and starts
# an agent there, and nothing is to be written into, or started on, the host's keyring. The copy's agent is
# stopped and the copy removed as soon as the exports are written; the exports stay under known-keys until
# remove_build_keyring removes it.
prepare_known_key_search() {
    local kd="${BUILD_DIR}/known-keys" d f f_name hex pubhex b64 pub64 a i w n=0 nf host_keys=0 src
    if ! { rm -rf "${kd}" && (umask 077 && mkdir "${kd}"); }; then
        error "Could not make ${kd}"
    fi
    (
        umask 077
        : > "${kd}/names" && : > "${kd}/sums" && : > "${kd}/windows" || exit 1
        for d in "${BUILD_DIR}/gnupg" "${HOST_GNUPG}"; do
            if [ ! -d "${d}/private-keys-v1.d" ]; then
                [ "${d}" = "${HOST_GNUPG}" ] && echo "[known keys] the host has no keyring at ${d}: nothing of it to look for"
                continue
            fi
            for f in "${d}"/private-keys-v1.d/*.key; do
                [ -f "${f}" ] || continue
                f_name="$(basename -- "${f}" .key)" || exit 1
                printf '%s\n' "${f_name}" >> "${kd}/names" || exit 1
                printf '%s %s\n' "$(sha256sum < "${f}" | cut -d' ' -f1)" "$(stat -c %s -- "${f}")" >> "${kd}/sums" || exit 1
            done
        done
        gpg --homedir "${BUILD_DIR}/gnupg" --batch --no-permission-warning --pinentry-mode loopback --passphrase '' \
            --export-secret-keys > "${kd}/export" || exit 1
        gpg --homedir "${BUILD_DIR}/gnupg" --batch --no-permission-warning --export > "${kd}/public" || exit 1
        [ -s "${kd}/export" ] && [ -s "${kd}/public" ] || exit 1
    ) || error "Could not prepare the search for the build's and the host's keys"
    grep -q . "${kd}/names" || error "The build keyring has no secret key file to look for"
    # The host's secret keys, exported from a copy of its keyring (see above)
    if compgen -G "${HOST_GNUPG}/private-keys-v1.d/*.key" > /dev/null; then
        host_keys=1
        (
            umask 077
            cp -R -- "${HOST_GNUPG}" "${kd}/host-gnupg" || { echo "  could not copy the host keyring ${HOST_GNUPG}" >&2; exit 1; }
            chmod 700 "${kd}/host-gnupg" || exit 1
            # Sockets copied from the host's keyring would point at the host keyring's agent, not the copy's
            find "${kd}/host-gnupg" -type s -delete || { echo "  could not remove the sockets from the copy" >&2; exit 1; }
            rc=0
            gpg --homedir "${kd}/host-gnupg" --batch --no-permission-warning --pinentry-mode loopback --passphrase '' \
                --export-secret-keys > "${kd}/host-export" || rc=1
            gpg --homedir "${kd}/host-gnupg" --batch --no-permission-warning --export > "${kd}/host-public" || rc=1
            gpgconf --homedir "${kd}/host-gnupg" --kill all > /dev/null 2>&1
            rm -rf -- "${kd}/host-gnupg" || { echo "  could not remove the copy of the host keyring" >&2; rc=1; }
            [ "${rc}" = 0 ] || { echo "  gpg could not export the host keyring's keys from the copy" >&2; exit 1; }
            [ -s "${kd}/host-export" ] \
                || { echo "  the host keyring has secret key files, but no secret key could be exported from it" >&2; exit 1; }
        ) || error "Could not export the host keyring's secret keys (${HOST_GNUPG}) for the search (said above)"
    elif [ -d "${HOST_GNUPG}" ]; then
        log "[known keys] the host keyring at ${HOST_GNUPG} has no secret key files: no export of it to look for"
    fi
    # Both public exports, for excluding windows that are not secret
    pubhex=""
    pub64=""
    for f in "${kd}/public" "${kd}/host-public"; do
        [ -f "${f}" ] || continue
        pubhex+="$(od -An -v -tx1 -- "${f}" | tr -d ' \n')"$'\n' || error "Could not read the public export ${f}"
        pub64+="$(for i in 0 1 2; do tail -c "+$((i + 1))" -- "${f}" | base64 -w 0; echo; done)"$'\n' \
            || error "Could not encode the public export ${f}"
    done
    for src in export host-export; do
        [ -f "${kd}/${src}" ] || continue
        nf=0
        # Raw windows, as hex, then written as bytes
        hex="$(od -An -v -tx1 -- "${kd}/${src}" | tr -d ' \n')" || error "Could not read the ${src} of the known keys"
        for ((i = 0; i + 24 <= ${#hex}; i += 24)); do
            w="${hex:i:24}"
            [[ "${pubhex}" == *"${w}"* ]] && continue
            [[ "${w}" =~ ^(..)*(00|0a) ]] && continue
            # shellcheck disable=SC2059 # the format is the window, written as \x escapes
            printf "$(printf '%s' "${w}" | sed 's/../\\x&/g')\n" >> "${kd}/windows" || error "Could not write ${kd}/windows"
            nf=$((nf + 1))
        done
        # base64 windows at each alignment, skipping the first group (it depends on what precedes the export) and
        # the last (padding)
        for a in 0 1 2; do
            b64="$(tail -c "+$((a + 1))" -- "${kd}/${src}" | base64 -w 0)" || error "Could not encode the ${src} of the known keys"
            for ((i = 4; i + 16 <= ${#b64} - 4; i += 16)); do
                w="${b64:i:16}"
                [[ "${pub64}" == *"${w}"* ]] && continue
                printf '%s\n' "${w}" >> "${kd}/windows" || error "Could not write ${kd}/windows"
                nf=$((nf + 1))
            done
        done
        [ "${nf}" -gt 0 ] || error "No search windows could be taken from the ${src} of the known keys"
        n=$((n + nf))
    done
    log "Prepared the search for $(wc -l < "${kd}/names") known secret key files and ${n} windows of the build key's$([ "${host_keys}" = 1 ] && echo " and the host keyring's") secret export"
}

# Search the whole mounted image for the known keys (prepare_known_key_search): fails, naming each path, for any
# directory named private-keys-v1.d, any entry whose name holds one of the keygrips, any regular file whose
# sha256 equals one of the key files', and any file holding one of the windows of the build key's or the host
# keyring's secret export (one grep -rFl pass, raw bytes and base64). Errors fail the search. Never calls error,
# so that cleanup can use it.
scan_target_known_keys() {
    local kd="${BUILD_DIR}/known-keys" bad=0 rc out grip sum size args=() p
    if [ ! -s "${kd}/names" ] || [ ! -s "${kd}/windows" ] || [ ! -f "${kd}/sums" ]; then
        echo "  the search for the known keys was not prepared in this run" >&2
        return 1
    fi
    if [ ! -d "${MOUNT_DIR}" ]; then
        echo "  not a directory: ${MOUNT_DIR}" >&2
        return 1
    fi
    # Names: private-keys-v1.d, or a keygrip in any letter case
    args=(-name private-keys-v1.d)
    while IFS= read -r grip; do
        [ -n "${grip}" ] && args+=(-o -iname "*${grip}*")
    done < "${kd}/names"
    if ! out="$(find "${MOUNT_DIR}" \( "${args[@]}" \) -print)"; then
        echo "  could not search every name under ${MOUNT_DIR}" >&2
        bad=1
    fi
    while IFS= read -r p; do
        [ -n "${p}" ] && { echo "  a known secret key's name, or a private-keys-v1.d directory: ${p}" >&2; bad=1; }
    done <<< "${out}"
    # Contents: files of a key file's size, hashed
    while read -r sum size; do
        [ -n "${sum}" ] || continue
        if ! out="$(find "${MOUNT_DIR}" -type f -size "${size}c" -print0 | xargs -0 -r sha256sum --)"; then
            echo "  could not hash every file of ${size} bytes under ${MOUNT_DIR}" >&2
            bad=1
        fi
        while IFS= read -r p; do
            [ "${p%% *}" = "${sum}" ] && { echo "  a copy of a known secret key file: ${p#* }" >&2; bad=1; }
        done <<< "${out}"
    done < "${kd}/sums"
    # The windows of both exports, raw and base64, in one pass
    out="$(LC_ALL=C grep -rFl -f "${kd}/windows" -- "${MOUNT_DIR}")"
    rc=$?
    while IFS= read -r p; do
        [ -n "${p}" ] && { echo "  holds a known secret key's export (the build's or the host's; raw or base64): ${p}" >&2; bad=1; }
    done <<< "${out}"
    if [ "${rc}" -ne 0 ] && [ "${rc}" -ne 1 ]; then
        echo "  the search for the known secret keys' exports failed (grep exit ${rc})" >&2
        bad=1
    fi
    return "${bad}"
}

# Fail the build if the build keyring's or the host keyring's secret key is anywhere in the image. Passing is
# recorded for check_target_keyring_absent, which marks the image verified only if this passed in this run.
check_target_known_keys() {
    scan_target_known_keys \
        || error "The image holds a known secret key, or the search for it failed (listed above)"
    TARGET_KNOWN_KEYS_ABSENT=1
    log "No known secret key anywhere in the image"
}

# Fail the build if the image holds a pacman keyring or anything unaccounted for under /etc/pacman.d, or if the
# known-key search did not pass in this run. Passing renames the raw image to its verified name and records it
# for cleanup, which keeps a raw image after a later failure only if it carries that name.
check_target_keyring_absent() {
    [ "${TARGET_KNOWN_KEYS_ABSENT}" = 1 ] \
        || error "The search for the known keys has not passed in this run (check_target_known_keys)"
    scan_target_keyring \
        || error "The image holds a pacman keyring or a file under /etc/pacman.d that no package accounts for, or it could not be checked (listed above)"
    mark_raw_image_verified || error "Could not rename the raw image to its verified name"
    log "No pacman keyring, and nothing unaccounted for, under /etc/pacman.d in the image"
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
    # Only an image checked in this run, under its verified name, is converted
    if [ "${TARGET_KEYRING_VERIFIED}" != 1 ] || [ "${RAW_IMAGE:-}" != "${BUILD_DIR}/${IMAGE_NAME}.raw" ]; then
        error "Refusing to convert ${RAW_IMAGE:-no raw image}: the image was not checked in this run"
    fi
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
    remove_build_keyring || error "Could not remove all of the build keyring under ${BUILD_DIR}"
    rm -rf "${BUILD_DIR}"

    log "Conversion complete"
}

main() {
    # Check for root
    if [ "$EUID" -ne 0 ]; then
        error "This script must be run as root"
    fi

    # Check for required tools
    for cmd in qemu-img losetup partprobe blockdev sfdisk mkfs.vfat mkfs.ext4 pacstrap arch-chroot genfstab truncate curl pacman-key pacman-conf gpg gpgconf shred od awk gzip sha256sum base64 realpath find grep xargs stat; do
        if ! command -v "$cmd" &> /dev/null; then
            error "Required command not found: $cmd"
        fi
    done

    # A write to a closed pipe fails with EPIPE instead of killing the script with SIGPIPE, which would run no
    # cleanup at all (bash(1)): under set -e the failed write ends the build through the EXIT trap below.
    trap '' PIPE
    # Setup cleanup trap. On INT or TERM, cleanup runs and the script exits non-zero: with the raw image removed or
    # emptied, a build that carried on after a signal would have nothing coherent to finish.
    trap cleanup EXIT
    trap 'cleanup; exit 130' INT
    trap 'cleanup; exit 143' TERM

    # Execute build steps
    log "Starting Arch Linux ARM64 cloud image build..."
    setup_build_keyring
    check_build_keys_outside_target
    prepare_known_key_search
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
    check_target_known_keys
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
