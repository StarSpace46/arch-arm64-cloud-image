#!/bin/bash
# Tests for build.sh: the image ships no pacman keyring and makes its own at first boot (T1, T2), the build's
# signature policy (T3), the build keyring removed when a build fails (T4), and the script as a whole (T5).
# Further: the keyring's consumers wait for it (T1b), a first boot that did not finish is tried again and a
# complete keyring is never replaced (T1c), the secret-key check reads file contents (T2b), the build's own order
# of steps (T3b), and what a failed build keeps (T4b). Then: complete means a keyring that works, and one whose
# master key works is repaired, not replaced (T1d); every file under the image's /etc/pacman.d accounted for by
# its package or the host's mirror list (T2c); the build's and the host's secret keys searched for over the whole
# image (T2d); the build keyring kept outside the image (T5c); and a failed build fails closed on its raw image
# (T4c). Then: every key the shipped keyring files hold is in the keyring, and none is disabled unless its keyring
# revokes it (T1e); the host key's secret export searched for as the build key's is (T2e); and cleanup finishes
# even when its own output cannot be written (T4d), and says so and fails when it leaves secret key material behind
# (T4e). T6, the unit and its consumers under a booting systemd, is tests/first-boot-keyring-boot.sh, run from the
# host that runs the containers.
#
# Run as root in a disposable Arch Linux userland, for example a container started with --privileged:
#   bash tests/first-boot-keyring.sh
# Needs pacman-key, pacman-conf and gpg. T3 and one T1 case also need unshare and mount, for a private mount
# namespace, so that nothing here changes the userland's own /etc/pacman.conf or keyrings. The tools
# systemd-analyze and shellcheck are used when present. T3 needs the Arch Linux ARM key file that build.sh
# downloads: set ALARM_KEY_FILE to a local copy, or the test downloads it once.
#
# The userland's architecture does not matter: these tests check the script's logic and the tools' behaviour,
# not an ARM64 build. Every key the tests make is made under a temporary directory and removed at exit.
#
# pass and fail always succeed, so "a && pass || fail" is safe (SC2015); the single-quoted programs are run by
# another bash on purpose (SC2016); BUILD_DIR, MOUNT_DIR and RAW_IMAGE are read by build.sh's functions (SC2034);
# the stubs and recorders that stand in for build.sh's functions and commands are called by build.sh (SC2317).
# shellcheck disable=SC2015,SC2016,SC2034,SC2317

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_SH="${REPO_DIR}/build.sh"
WORK="$(mktemp -d)"
PASS=0
FAIL=0
SKIP=0

pass() { echo "PASS: $*"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }
skip() { echo "SKIP: $*"; SKIP=$((SKIP + 1)); }
have() { command -v "$1" >/dev/null 2>&1; }

finish() {
    local d
    while IFS= read -r d; do
        gpgconf --homedir "$d" --kill all >/dev/null 2>&1 || true
    done < <(find "${WORK}" -type d \( -name gnupg -o -name 'gnupg.*' \) 2>/dev/null)
    rm -rf "${WORK}"
}
trap finish EXIT

UNIT_NAME="pacman-keyring-init.service"
PKG_BAD_POLICIES="PackageNever PackageOptional PackageTrustAll"
# The first-boot unit's helper, as build.sh installs it, and the units that need the keyring
HELPER="/usr/local/sbin/pacman-keyring-firstboot"
CONSUMERS="archlinux-keyring-wkd-sync.service cloud-config.service cloud-final.service"
export HELPER

# --- Loading build.sh ---------------------------------------------------------------------------------------
# build.sh must be loadable without running its build. If its last call to main is not guarded, the tests load
# a copy without that one line, so that they still show what the unguarded script's functions do.
LOAD="${BUILD_SH}"
if grep -qx 'main "\$@"' "${BUILD_SH}"; then
    fail "S0 build.sh calls main unguarded, so it cannot be loaded without building; loading a copy without that line"
    LOAD="${WORK}/build-unguarded.sh"
    grep -vx 'main "\$@"' "${BUILD_SH}" > "${LOAD}"
elif grep -q 'BASH_SOURCE\[0\]' "${BUILD_SH}"; then
    if out=$(bash -c 'source "$1" && echo loaded-without-building' _ "${BUILD_SH}" 2>&1) \
        && [ "$(printf '%s\n' "${out}" | tail -n 1)" = "loaded-without-building" ] \
        && ! printf '%s\n' "${out}" | grep -q 'Starting Arch Linux'; then
        pass "S0 build.sh loads without running its build (main is guarded)"
    else
        fail "S0 loading build.sh did not return cleanly: ${out}"
    fi
else
    fail "S0 build.sh: no call to main found"
fi
export LOAD

# Load build.sh in the current (sub)shell, with the build and mount directories given
load_build() {
    # shellcheck source=/dev/null
    source "${LOAD}" || return 1
    set +e +u +o pipefail
    rmdir "${BUILD_DIR}" 2>/dev/null
    BUILD_DIR="$1"
    MOUNT_DIR="$2"
    IMAGE_NAME="test-image"
    mkdir -p "${BUILD_DIR}"
}
export -f load_build

# After load_build: stand for a run in which the known-key search passed and a raw image exists, so that
# check_target_keyring_absent can be called on its own (it requires both, and renames the image when it passes)
as_checked_run() {
    TARGET_KNOWN_KEYS_ABSENT=1
    RAW_IMAGE="${BUILD_DIR}/${IMAGE_NAME}.unverified.raw"
    echo raw > "${RAW_IMAGE}"
}
export -f as_checked_run

has_function() { ( load_build "${WORK}/probe-build" "${WORK}/probe-mnt" && declare -F "$1" >/dev/null ); }

# --- Helpers for keyrings and the unit ----------------------------------------------------------------------
secret_count() { gpg --homedir "$1" --batch --no-permission-warning --with-colons --list-secret-keys 2>/dev/null | grep -c '^sec:'; }
master_fpr() {
    gpg --homedir "$1" --batch --no-permission-warning --with-colons --list-secret-keys 2>/dev/null \
        | awk -F: '/^sec:/ { want = 1; next } want && /^fpr:/ { print $10; exit }'
}

# A command from the unit, with each /etc/pacman.d path and the helper's path moved under a root directory
map_cmd() {
    local root="$1" cmd="$2"
    cmd="${cmd//\/etc\/pacman.d/${root}/etc/pacman.d}"
    cmd="${cmd//"${HELPER}"/${root}${HELPER}}"
    printf '%s' "${cmd}"
}
export -f map_cmd

# Run the unit's ExecCondition=, ExecStartPre= and ExecStart= commands, in that order, against a root directory,
# as systemd does: an ExecCondition= command exiting 1 to 254 skips the rest (returns 3); any other failure stops
# at that command (returns 1).
run_unit_commands() {
    local root="$1" unit="$2" key line cmd rc
    for key in ExecCondition ExecStartPre ExecStart; do
        while IFS= read -r line; do
            cmd="$(map_cmd "${root}" "${line#"${key}"=}")"
            echo "  run: ${cmd}"
            bash -c "${cmd}" 2>&1 | sed 's/^/    /'
            rc="${PIPESTATUS[0]}"
            if [ "${key}" = ExecCondition ] && [ "${rc}" -ge 1 ] && [ "${rc}" -le 254 ]; then
                echo "  skipped by its condition: ${cmd}"
                return 3
            fi
            [ "${rc}" -eq 0 ] || { echo "  failed (exit ${rc}): ${cmd}"; return 1; }
        done < <(grep "^${key}=" "${unit}")
    done
}
export -f run_unit_commands

# The unit's own conditions, read from it: returns 0 when the unit would run on that root, 1 when it would be
# skipped, 2 when its condition command fails (the unit fails). Reads ConditionPathExists=! and ExecCondition=.
unit_would_run() {
    local root="$1" unit="$2" path line cmd rc
    while IFS= read -r path; do
        if [ -e "${root}${path}" ] || [ -L "${root}${path}" ]; then return 1; fi
    done < <(sed -n 's/^ConditionPathExists=!//p' "${unit}")
    while IFS= read -r line; do
        cmd="$(map_cmd "${root}" "${line#ExecCondition=}")"
        bash -c "${cmd}" >/dev/null 2>&1
        rc=$?
        [ "${rc}" -eq 0 ] && continue
        [ "${rc}" -le 254 ] && return 1
        return 2
    done < <(grep '^ExecCondition=' "${unit}")
    return 0
}

# Every key a shipped keyring marks trusted is present with full or ultimate validity; every revoked key is
# disabled. Prints counts.
check_populated() {
    local g="$1" f fpr validity ntrusted=0 nrevoked=0 bad=0
    for f in /usr/share/pacman/keyrings/*-trusted; do
        [ -e "$f" ] || continue
        while IFS=: read -r fpr _; do
            [ -n "${fpr}" ] || continue
            validity="$(gpg --homedir "$g" --batch --no-permission-warning --with-colons --list-keys "${fpr}" 2>/dev/null \
                | awk -F: '/^pub:/ { print $2; exit }')"
            case "${validity}" in
                f|u) ntrusted=$((ntrusted + 1)) ;;
                *) echo "  trusted key ${fpr} validity '${validity}'"; bad=1 ;;
            esac
        done < <(grep -v '^#' "$f")
    done
    for f in /usr/share/pacman/keyrings/*-revoked; do
        [ -e "$f" ] || continue
        while IFS= read -r fpr; do
            [ -n "${fpr}" ] || continue
            if gpg --homedir "$g" --batch --no-permission-warning --with-colons --list-keys "${fpr}" >/dev/null 2>&1; then
                if gpg --homedir "$g" --batch --no-permission-warning --with-colons --list-keys "${fpr}" | awk -F: '/^pub:/ { print $12; exit }' | grep -q D; then
                    nrevoked=$((nrevoked + 1))
                else
                    echo "  revoked key ${fpr} not disabled"; bad=1
                fi
            fi
        done < <(grep -v '^#' "$f")
    done
    echo "  keys in the keyring: $(gpg --homedir "$g" --batch --no-permission-warning --with-colons --list-keys 2>/dev/null | grep -c '^pub:'); trusted keys with full validity: ${ntrusted}; revoked keys disabled: ${nrevoked}"
    [ "${bad}" -eq 0 ] && [ "${ntrusted}" -gt 0 ]
}

# --- T1: the first-boot keyring -----------------------------------------------------------------------------
t1() {
    echo "== T1 first-boot keyring"
    if ! have pacman-key || ! have gpg; then skip "T1 needs pacman-key and gpg"; return; fi
    if ! has_function write_keyring_init_unit; then
        fail "T1 build.sh has no write_keyring_init_unit (no first-boot keyring unit)"
        return
    fi
    local r1="${WORK}/t1/root1" r2="${WORK}/t1/root2" r3="${WORK}/t1/root3" r4="${WORK}/t1/root4" r
    for r in "$r1" "$r2" "$r3" "$r4"; do
        mkdir -p "$r/etc/pacman.d"
        if ! ( load_build "${WORK}/t1/build" "${WORK}/t1/mnt" && write_keyring_init_unit "$r" ); then
            fail "T1 write_keyring_init_unit failed for $r"
            return
        fi
    done
    local unit="${r1}/etc/systemd/system/${UNIT_NAME}"
    local link="${r1}/etc/systemd/system/multi-user.target.wants/${UNIT_NAME}"
    echo "  unit as written by build.sh:"
    sed 's/^/    | /' "${unit}"

    [ -f "${unit}" ] && pass "T1 unit written to /etc/systemd/system/${UNIT_NAME}" || fail "T1 unit not written"
    [ "$(readlink "${link}")" = "/etc/systemd/system/${UNIT_NAME}" ] \
        && pass "T1 unit enabled by a link in multi-user.target.wants" || fail "T1 enable link missing or wrong: $(readlink "${link}")"
    grep -qx 'Type=oneshot' "${unit}" && pass "T1 Type=oneshot" || fail "T1 not a oneshot unit"
    # Whether to run is decided by the keyring's completeness (T1c), not by the directory's existence
    grep -qx "ExecCondition=${HELPER} needed /etc/pacman.d/gnupg" "${unit}" \
        && pass "T1 runs only when /etc/pacman.d/gnupg is not a complete keyring (ExecCondition=)" \
        || fail "T1 no ExecCondition=${HELPER} needed /etc/pacman.d/gnupg"
    local before after u
    before=" $(sed -n 's/^Before=//p' "${unit}" | tr '\n' ' ') "
    after=" $(sed -n 's/^After=//p' "${unit}" | tr '\n' ' ') "
    for u in archlinux-keyring-wkd-sync.service cloud-config.service cloud-final.service sshd.service; do
        case "${before}" in *" $u "*) pass "T1 ordered Before=$u" ;; *) fail "T1 not ordered Before=$u" ;; esac
    done
    case "${after}" in *" local-fs.target "*) pass "T1 ordered After=local-fs.target" ;; *) fail "T1 not ordered After=local-fs.target" ;; esac
    # The keyring is made by the unit's helper (ExecStart= runs it), or by the unit itself (round 1)
    local makers="${unit}"
    [ -f "${r1}${HELPER}" ] && grep -q "^ExecStart=${HELPER} " "${unit}" && makers="${r1}${HELPER}"
    local code
    code="$(grep -vE '^[[:space:]]*#' "${makers}")"
    printf '%s\n' "${code}" | grep -qE 'pacman-key --gpgdir [^ ]+ --init' && pass "T1 runs pacman-key --init" || fail "T1 no pacman-key --init"
    if printf '%s\n' "${code}" | grep -qE 'pacman-key --gpgdir [^ ]+ --populate' \
        && ! printf '%s\n' "${code}" | grep -E 'pacman-key --gpgdir [^ ]+ --populate' | grep -qvE -- '--populate[[:space:]]*($|[;|&])'; then
        pass "T1 runs pacman-key --populate with no list (every keyring under /usr/share/pacman/keyrings)"
    else
        fail "T1 pacman-key --populate missing, or given a fixed list"
    fi

    # systemd-analyze verify, with a control unit first to show the tool works here
    if have systemd-analyze; then
        local vd="${WORK}/t1/verify"
        mkdir -p "${vd}"
        printf '[Unit]\nDescription=control\n[Service]\nType=oneshot\nExecStart=/usr/bin/true\n' > "${vd}/control-unit.service"
        if systemd-analyze verify --man=no "${vd}/control-unit.service" >"${vd}/control.out" 2>&1; then
            # Inside a root holding the unit, its helper and the commands it names (they are looked up there)
            local vr="${vd}/root" exe
            mkdir -p "${vr}/etc/systemd/system"
            cp "${unit}" "${vr}/etc/systemd/system/${UNIT_NAME}"
            [ -e "${r1}${HELPER}" ] && mkdir -p "${vr}$(dirname "${HELPER}")" && cp "${r1}${HELPER}" "${vr}${HELPER}"
            while IFS= read -r exe; do
                [ -e "${vr}${exe}" ] || { mkdir -p "${vr}$(dirname "${exe}")" && cp "${exe}" "${vr}${exe}"; }
            done < <(sed -n 's/^Exec[A-Za-z]*=[-@:+!]*\([^ ]*\).*/\1/p' "${unit}" | sort -u)
            if systemd-analyze verify --man=no --root="${vr}" "${UNIT_NAME}" >"${vd}/unit.out" 2>&1 && [ ! -s "${vd}/unit.out" ]; then
                pass "T1 systemd-analyze verify: no findings"
            else
                sed 's/^/    /' "${vd}/unit.out"
                fail "T1 systemd-analyze verify reported the above"
            fi
        else
            sed 's/^/    /' "${vd}/control.out"
            skip "T1 systemd-analyze verify cannot run here (it fails on a minimal control unit)"
        fi
    else
        skip "T1 systemd-analyze not present"
    fi

    # First boot of the first VM
    unit_would_run "$r1" "${unit}" && pass "T1 root1: condition holds before first boot" || fail "T1 root1: condition false before first boot"
    if run_unit_commands "$r1" "${unit}"; then pass "T1 root1: every command succeeded"; else fail "T1 root1: a command failed"; fi
    local g1="${r1}/etc/pacman.d/gnupg"
    [ -d "$g1" ] && pass "T1 root1: keyring exists" || fail "T1 root1: no keyring"
    if compgen -G "${r1}/etc/pacman.d/gnupg.*" >/dev/null; then fail "T1 root1: temporary keyring left: $(echo "${r1}"/etc/pacman.d/gnupg.*)"; else pass "T1 root1: no temporary keyring left"; fi
    local n
    n="$(secret_count "$g1")"
    [ "$n" = 1 ] && pass "T1 root1: exactly one secret key (the local master key)" || fail "T1 root1: ${n} secret keys"
    if check_populated "$g1"; then pass "T1 root1: shipped keyrings populated and trusted"; else fail "T1 root1: shipped keyrings not all populated and trusted"; fi
    local fpr1 fpr2
    fpr1="$(master_fpr "$g1")"
    echo "  root1 master key: ${fpr1}"

    # First boot of a second VM: its own key
    run_unit_commands "$r2" "${unit}" >/dev/null 2>&1 || fail "T1 root2: a command failed"
    fpr2="$(master_fpr "${r2}/etc/pacman.d/gnupg")"
    echo "  root2 master key: ${fpr2}"
    [ -n "${fpr1}" ] && [ -n "${fpr2}" ] && [ "${fpr1}" != "${fpr2}" ] \
        && pass "T1 two VMs have different master keys" || fail "T1 master keys not distinct ('${fpr1}' '${fpr2}')"

    # A later boot of the first VM: the condition skips the unit; the key stays
    if unit_would_run "$r1" "${unit}"; then fail "T1 root1 second boot: condition would run the unit again"; else pass "T1 root1 second boot: condition false, unit skipped"; fi
    [ "$(master_fpr "$g1")" = "${fpr1}" ] && pass "T1 root1 second boot: master key unchanged" || fail "T1 root1 second boot: master key changed"

    # A first boot interrupted before the keyring was complete: the next boot starts again and finishes
    local tmpdir
    tmpdir="$(sed -n 's/^ExecStart=.*--gpgdir \([^ ]*\) --init.*/\1/p' "${unit}")"
    if [ -z "${tmpdir}" ] && grep -qF 'new="${dir}.firstboot"' "${makers}"; then
        tmpdir="/etc/pacman.d/gnupg.firstboot"
    fi
    if [ -n "${tmpdir}" ] && [ "${tmpdir}" != "/etc/pacman.d/gnupg" ]; then
        mkdir -p "${r3}${tmpdir}"
        echo partial > "${r3}${tmpdir}/pubring.kbx"
        unit_would_run "$r3" "${unit}" && pass "T1 interrupted boot: condition still holds with only a partial keyring" || fail "T1 interrupted boot: partial keyring stops the unit"
        if run_unit_commands "$r3" "${unit}" >/dev/null 2>&1 && [ "$(secret_count "${r3}/etc/pacman.d/gnupg")" = 1 ] && [ ! -e "${r3}${tmpdir}" ]; then
            pass "T1 interrupted boot: the next boot makes a complete keyring and removes the partial one"
        else
            fail "T1 interrupted boot: not recovered"
        fi
    else
        fail "T1 the keyring is made in place (${tmpdir:-unknown}), so an interrupted first boot leaves a partial keyring the condition accepts"
    fi

    # Populate fails (no keyrings shipped): the unit fails and leaves no keyring the condition would accept
    if have unshare && have mount; then
        local empty="${WORK}/t1/empty-keyrings" out rc
        mkdir -p "${empty}"
        out="$(unshare -m bash -c 'mount --bind "$1" /usr/share/pacman/keyrings || exit 99; run_unit_commands "$2" "$3"' _ "${empty}" "$r4" "${unit}" 2>&1)"
        rc=$?
        printf '%s\n' "${out}" | tail -n 4 | sed 's/^/  /'
        if [ "$rc" = 99 ]; then
            skip "T1 populate failure: cannot bind-mount here"
        elif [ "$rc" -ne 0 ] && [ ! -e "${r4}/etc/pacman.d/gnupg" ]; then
            pass "T1 populate failure: the unit fails and no keyring is put in place"
        else
            fail "T1 populate failure: rc=${rc}, keyring present: $([ -e "${r4}/etc/pacman.d/gnupg" ] && echo yes || echo no)"
        fi
    else
        skip "T1 populate failure needs unshare and mount"
    fi
}

# --- T1b: the keyring's consumers wait for it -----------------------------------------------------------------
# Every drop-in for a unit under a root, as "key=value" lines of its [Unit] section
dropin_keys() {
    local root="$1" u="$2" f
    for f in "${root}/etc/systemd/system/${u}.d/"*.conf; do
        [ -f "$f" ] || continue
        grep -E '^(Requires|Requisite|After|Wants|BindsTo)=' "$f"
    done
}

# 0 if a consumer's drop-ins require the keyring unit (Requires= or Requisite=) and order it after (After=)
consumer_waits() {
    local root="$1" u="$2" keys req aft
    keys="$(dropin_keys "${root}" "${u}")"
    req=" $(printf '%s\n' "${keys}" | sed -n 's/^\(Requires\|Requisite\)=//p' | tr '\n' ' ') "
    aft=" $(printf '%s\n' "${keys}" | sed -n 's/^After=//p' | tr '\n' ' ') "
    case "${req}" in *" ${UNIT_NAME} "*) ;; *) echo "  ${u}: no Requires= or Requisite= on ${UNIT_NAME}"; return 1 ;; esac
    case "${aft}" in *" ${UNIT_NAME} "*) ;; *) echo "  ${u}: no After= on ${UNIT_NAME}"; return 1 ;; esac
}

t1b() {
    echo "== T1b the keyring's consumers wait for it (static)"
    if ! has_function write_keyring_init_unit; then fail "T1b build.sh has no write_keyring_init_unit"; return; fi
    local r="${WORK}/t1b/root" u keys
    mkdir -p "${r}/etc/pacman.d"
    if ! ( load_build "${WORK}/t1b/build" "${WORK}/t1b/mnt" && write_keyring_init_unit "$r" ); then
        fail "T1b write_keyring_init_unit failed"
        return
    fi
    for u in ${CONSUMERS}; do
        echo "  drop-ins for ${u}:"
        dropin_keys "$r" "$u" | sed 's/^/    | /'
        if consumer_waits "$r" "$u"; then
            pass "T1b ${u} requires ${UNIT_NAME} and starts after it"
        else
            fail "T1b ${u} does not wait for ${UNIT_NAME}"
        fi
    done
    # sshd keeps ordering only: a VM whose keyring failed must still be reachable
    keys="$(dropin_keys "$r" sshd.service)"
    if printf '%s\n' "${keys}" | grep -qE "^(Requires|Requisite|BindsTo)=.*${UNIT_NAME}"; then
        fail "T1b sshd.service requires ${UNIT_NAME} (a failed keyring would make the VM unreachable)"
    else
        pass "T1b sshd.service does not require ${UNIT_NAME}"
    fi
    grep -q '^Before=.*sshd.service' "${r}/etc/systemd/system/${UNIT_NAME}" \
        && pass "T1b sshd.service still ordered after the keyring unit (Before= in the unit)" \
        || fail "T1b the keyring unit is no longer ordered Before=sshd.service"
    [ -x "${r}${HELPER}" ] && pass "T1b helper installed at ${HELPER}" || fail "T1b helper ${HELPER} missing or not executable"

    # systemd-analyze verify on the unit and on stub consumers of the same names carrying the drop-ins
    if have systemd-analyze; then
        local vd="${WORK}/t1b/verify" out
        mkdir -p "${vd}/etc/systemd/system"
        cp -a "${r}/." "${vd}/"
        for u in ${CONSUMERS} sshd.service; do
            printf '[Unit]\nDescription=stub %s\n[Service]\nType=oneshot\nExecStart=/usr/bin/true\n' "$u" \
                > "${vd}/etc/systemd/system/${u}"
        done
        # Commands are looked up inside the root: copy in each one the units name
        local exe
        while IFS= read -r exe; do
            [ -e "${vd}${exe}" ] || { mkdir -p "${vd}$(dirname "${exe}")" && cp "${exe}" "${vd}${exe}"; }
        done < <(sed -n 's/^Exec[A-Za-z]*=[-@:+!]*\([^ ]*\).*/\1/p' "${vd}/etc/systemd/system/"*.service | sort -u)
        # shellcheck disable=SC2086 # CONSUMERS is a list of unit names
        out="$(systemd-analyze verify --man=no --root="${vd}" "${UNIT_NAME}" ${CONSUMERS} sshd.service 2>&1)"
        printf '%s\n' "${out}" | sed 's/^/    /'
        if [ -z "${out}" ]; then
            pass "T1b systemd-analyze verify: no finding on the unit, the stub consumers or their drop-ins"
        else
            fail "T1b systemd-analyze verify reported the above"
        fi
        # Control: verify reads the drop-ins (an unknown key in one is reported)
        u="${CONSUMERS%% *}"
        printf '[Unit]\nNoSuchKey=1\n' > "${vd}/etc/systemd/system/${u}.d/zz-control.conf"
        out="$(systemd-analyze verify --man=no --root="${vd}" "${u}" 2>&1)"
        rm -f "${vd}/etc/systemd/system/${u}.d/zz-control.conf"
        if printf '%s\n' "${out}" | grep -q 'NoSuchKey'; then
            pass "T1b control: systemd-analyze verify reads the drop-ins (an unknown key in one is reported)"
        else
            printf '%s\n' "${out}" | sed 's/^/    /'
            fail "T1b control: an unknown key in a drop-in was not reported, so the drop-ins were not read"
        fi
    else
        skip "T1b systemd-analyze not present"
    fi

    # Positive control: a drop-in without the requirement fails the test
    local pc="${WORK}/t1b/pc" f
    cp -a "$r" "$pc"
    u="${CONSUMERS%% *}"
    for f in "${pc}/etc/systemd/system/${u}.d/"*.conf; do
        [ -f "$f" ] && sed -i -E '/^(Requires|Requisite)=/d' "$f"
    done
    if consumer_waits "$pc" "$u" >/dev/null; then
        fail "T1b positive control: a drop-in with ordering only was accepted"
    else
        pass "T1b positive control: a drop-in with ordering only (no Requires=) is rejected"
    fi
}

# --- T1c: the retry condition and interruptions -------------------------------------------------------------
t1c() {
    echo "== T1c retry condition and interruptions"
    if ! have pacman-key || ! have gpg; then skip "T1c needs pacman-key and gpg"; return; fi
    if ! has_function write_keyring_init_unit; then fail "T1c build.sh has no write_keyring_init_unit"; return; fi
    local base="${WORK}/t1c" r rc unit name fpr fpr2
    mkdir -p "${base}"
    newroot() {
        r="${base}/$1"
        mkdir -p "${r}/etc/pacman.d"
        ( load_build "${base}/build" "${base}/mnt" && write_keyring_init_unit "$r" ) || return 1
        unit="${r}/etc/systemd/system/${UNIT_NAME}"
    }
    is_complete_by_unit() { ! unit_would_run "$1" "$2"; }

    # No keyring: runs, ends with a complete keyring, and the condition is then false
    newroot none || { fail "T1c could not write the unit"; return; }
    unit_would_run "$r" "$unit" && pass "T1c no keyring: the unit would run" || fail "T1c no keyring: the unit would not run"
    run_unit_commands "$r" "$unit" >"${base}/none.out" 2>&1; rc=$?
    [ "$rc" = 0 ] && [ "$(secret_count "${r}/etc/pacman.d/gnupg")" = 1 ] \
        && pass "T1c no keyring: the run makes a keyring with one secret key" || { tail -n 5 "${base}/none.out"; fail "T1c no keyring: rc=${rc}"; }
    is_complete_by_unit "$r" "$unit" && pass "T1c no keyring: afterwards the condition is false (complete)" \
        || fail "T1c no keyring: afterwards the unit would run again"

    # An empty /etc/pacman.d/gnupg (made by a consumer): the condition still holds; the run moves it aside
    newroot empty || { fail "T1c could not write the unit"; return; }
    mkdir -p "${r}/etc/pacman.d/gnupg"
    unit_would_run "$r" "$unit" && pass "T1c empty gnupg: the unit would run" || fail "T1c empty gnupg: the unit would be skipped"
    run_unit_commands "$r" "$unit" >"${base}/empty.out" 2>&1; rc=$?
    grep -i 'aside' "${base}/empty.out" | sed 's/^/  /'
    if [ "$rc" = 0 ] && [ "$(secret_count "${r}/etc/pacman.d/gnupg")" = 1 ] && compgen -G "${r}/etc/pacman.d/gnupg.incomplete-*" >/dev/null; then
        pass "T1c empty gnupg: moved aside ($(basename "$(echo "${r}"/etc/pacman.d/gnupg.incomplete-*)")), a complete keyring made"
    else
        tail -n 8 "${base}/empty.out" | sed 's/^/  /'
        fail "T1c empty gnupg: rc=${rc}, not moved aside and replaced"
    fi
    is_complete_by_unit "$r" "$unit" && pass "T1c empty gnupg: afterwards complete" || fail "T1c empty gnupg: afterwards still incomplete"

    # A keyring left by --init alone: T1d (its master key works, so it is populated in place, not replaced)

    # Interrupted before the rename: a complete gnupg.firstboot and no gnupg. The next run starts over.
    newroot prerename || { fail "T1c could not write the unit"; return; }
    pacman-key --gpgdir "${r}/etc/pacman.d/gnupg.firstboot" --init >/dev/null 2>&1
    pacman-key --gpgdir "${r}/etc/pacman.d/gnupg.firstboot" --populate >/dev/null 2>&1
    gpgconf --homedir "${r}/etc/pacman.d/gnupg.firstboot" --kill all >/dev/null 2>&1
    unit_would_run "$r" "$unit" && pass "T1c interrupted before the rename: the unit would run" || fail "T1c interrupted before the rename: skipped"
    run_unit_commands "$r" "$unit" >"${base}/prerename.out" 2>&1; rc=$?
    if [ "$rc" = 0 ] && [ ! -e "${r}/etc/pacman.d/gnupg.firstboot" ] && [ "$(secret_count "${r}/etc/pacman.d/gnupg")" = 1 ] \
        && is_complete_by_unit "$r" "$unit"; then
        pass "T1c interrupted before the rename: the next run ends complete, nothing left under the temporary name"
    else
        tail -n 8 "${base}/prerename.out" | sed 's/^/  /'
        fail "T1c interrupted before the rename: rc=${rc}"
    fi

    # A complete keyring made by the README's own steps: the condition is false, the unit skipped, nothing changes
    newroot readme || { fail "T1c could not write the unit"; return; }
    rm -rf "${r}/etc/pacman.d/gnupg"
    pacman-key --gpgdir "${r}/etc/pacman.d/gnupg" --init >/dev/null 2>&1
    pacman-key --gpgdir "${r}/etc/pacman.d/gnupg" --populate >/dev/null 2>&1
    gpgconf --homedir "${r}/etc/pacman.d/gnupg" --kill all >/dev/null 2>&1
    fpr="$(master_fpr "${r}/etc/pacman.d/gnupg")"
    if unit_would_run "$r" "$unit"; then fail "T1c README keyring: the unit would run (and replace it)"; else pass "T1c README keyring: condition false, the unit is skipped"; fi
    run_unit_commands "$r" "$unit" >"${base}/readme.out" 2>&1; rc=$?
    [ "$rc" = 3 ] && [ "$(master_fpr "${r}/etc/pacman.d/gnupg")" = "${fpr}" ] && ! compgen -G "${r}/etc/pacman.d/gnupg.incomplete-*" >/dev/null \
        && pass "T1c README keyring: skipped, master key unchanged, nothing moved" || fail "T1c README keyring: rc=${rc}, the keyring changed"

    # --populate fails (no keyrings under /usr/share/pacman/keyrings): the run fails, the condition still holds
    if have unshare && have mount; then
        newroot popfail || { fail "T1c could not write the unit"; return; }
        local empty="${base}/empty-keyrings"
        mkdir -p "${empty}"
        unshare -m bash -c 'mount --bind "$1" /usr/share/pacman/keyrings || exit 99; run_unit_commands "$2" "$3"' \
            _ "${empty}" "$r" "$unit" >"${base}/popfail.out" 2>&1
        rc=$?
        tail -n 3 "${base}/popfail.out" | sed 's/^/  /'
        if [ "$rc" = 99 ]; then
            skip "T1c populate failure: cannot bind-mount here"
        elif [ "$rc" = 1 ] && unit_would_run "$r" "$unit"; then
            pass "T1c populate failure: the run fails and the condition still holds for the next boot"
        else
            fail "T1c populate failure: rc=${rc}, condition now $(unit_would_run "$r" "$unit" && echo true || echo false)"
        fi
    else
        skip "T1c populate failure needs unshare and mount"
    fi

    # Positive control: the round-1 condition, given the empty-directory root, reads false (would skip)
    newroot pc || { fail "T1c could not write the unit"; return; }
    mkdir -p "${r}/etc/pacman.d/gnupg"
    printf '[Unit]\nConditionPathExists=!/etc/pacman.d/gnupg\n[Service]\nType=oneshot\nExecStart=/usr/bin/true\n' > "${base}/round1.service"
    if unit_would_run "$r" "${base}/round1.service"; then
        fail "T1c positive control: the round-1 condition was not read as skipping an empty gnupg"
    else
        pass "T1c positive control: the round-1 condition skips an empty gnupg, which the empty-gnupg case rejects"
    fi
}

# --- T2: nothing secret left in the image -------------------------------------------------------------------
t2() {
    echo "== T2 nothing secret left in the target"
    if ! have pacman-key; then skip "T2 needs pacman-key"; return; fi
    if ! has_function remove_target_keyring || ! has_function check_target_keyring_absent; then
        fail "T2 build.sh has no remove_target_keyring / check_target_keyring_absent (the target keyring is never removed)"
        return
    fi
    local m="${WORK}/t2/mnt" out rc
    plant() {
        mkdir -p "${m}/etc/pacman.d"
        pacman-key --gpgdir "${m}/etc/pacman.d/gnupg" --init >/dev/null 2>&1
    }
    plant
    [ "$(secret_count "${m}/etc/pacman.d/gnupg")" = 1 ] && echo "  planted keyring with a secret key" || fail "T2 could not plant a keyring"
    out="$( ( load_build "${WORK}/t2/build" "$m" && as_checked_run && remove_target_keyring && check_target_keyring_absent ) 2>&1 )"
    rc=$?
    printf '%s\n' "${out}" | sed 's/^/  /'
    [ "$rc" = 0 ] && [ ! -e "${m}/etc/pacman.d/gnupg" ] \
        && pass "T2 removal and check: no keyring left, check passes" || fail "T2 removal and check: rc=${rc}"

    # Positive control: the check alone, with the keyring still there, fails the build naming it
    gpgconf --homedir "${m}/etc/pacman.d/gnupg" --kill all >/dev/null 2>&1
    plant
    out="$( ( load_build "${WORK}/t2/build" "$m" && as_checked_run && check_target_keyring_absent ) 2>&1 )"
    rc=$?
    printf '%s\n' "${out}" | sed 's/^/  /'
    if [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -q "${m}/etc/pacman.d/gnupg"; then
        pass "T2 positive control: check fails, naming the keyring"
    else
        fail "T2 positive control: check did not fail naming the keyring (rc=${rc})"
    fi

    # Positive control: a secret key file elsewhere under /etc/pacman.d fails the check too
    gpgconf --homedir "${m}/etc/pacman.d/gnupg" --kill all >/dev/null 2>&1
    local keyfile
    keyfile="$(find "${m}/etc/pacman.d/gnupg/private-keys-v1.d" -type f -name '*.key' | head -n 1)"
    mkdir -p "${m}/etc/pacman.d/stray"
    cp "${keyfile}" "${m}/etc/pacman.d/stray/copy"
    rm -rf "${m}/etc/pacman.d/gnupg"
    out="$( ( load_build "${WORK}/t2/build" "$m" && as_checked_run && check_target_keyring_absent ) 2>&1 )"
    rc=$?
    printf '%s\n' "${out}" | sed 's/^/  /'
    if [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -q "stray/copy"; then
        pass "T2 positive control: a secret key file elsewhere under /etc/pacman.d fails the check, named"
    else
        fail "T2 positive control: stray secret key file not caught (rc=${rc})"
    fi
    rm -rf "${m}"
}

# --- T2b: the secret-key check reads contents, whatever the name --------------------------------------------
t2b() {
    echo "== T2b the secret-key check reads file contents"
    if ! have gpg; then skip "T2b needs gpg"; return; fi
    local base="${WORK}/t2b" h out rc n=0 form path keyfile
    h="${base}/home"
    mkdir -p "${base}" && mkdir -m 700 "$h"
    # One throwaway key, made here and removed at exit
    gpg --homedir "$h" --batch --passphrase '' --quick-gen-key 'test key <test@example.invalid>' default default never >/dev/null 2>&1
    local fpr
    fpr="$(gpg --homedir "$h" --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '/^fpr:/ { print $10; exit }')"
    [ -n "${fpr}" ] || { fail "T2b could not make a test key"; return; }
    keyfile="$(find "$h/private-keys-v1.d" -type f -name '*.key' | head -n 1)"
    xs() { gpg --homedir "$h" --batch --pinentry-mode loopback --passphrase '' "$@" 2>/dev/null; }

    # A target root holding a copy of the userland's /etc/pacman.d without its keyring, plus at most one planted form
    newtarget() {
        n=$((n + 1))
        m="${base}/mnt${n}"
        mkdir -p "${m}/etc/pacman.d"
        find /etc/pacman.d -mindepth 1 -maxdepth 1 ! -name gnupg -exec cp -a {} "${m}/etc/pacman.d/" \;
    }
    run_check() { ( load_build "${base}/build${n}" "$m" && as_checked_run && check_target_keyring_absent ) 2>&1; }
    expect_fail() {
        local what="$1" path="$2"
        out="$(run_check)"; rc=$?
        printf '%s\n' "${out}" | grep -E 'ERROR|secret|not a regular|read' | head -n 3 | sed 's/^/    /'
        if [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -qF "${path}"; then
            pass "T2b ${what}: the check fails, naming ${path#"${m}"}"
        else
            fail "T2b ${what}: the check did not fail naming ${path#"${m}"} (rc=${rc})"
        fi
    }

    # Negative control: the userland's own /etc/pacman.d, no keyring
    local m
    newtarget
    out="$(run_check)"; rc=$?
    printf '%s\n' "${out}" | tail -n 1 | sed 's/^/    /'
    [ "$rc" = 0 ] && pass "T2b negative control: the userland's /etc/pacman.d without gnupg passes ($(find "${m}/etc/pacman.d" -mindepth 1 -printf '%P ')))" \
        || fail "T2b negative control: a clean /etc/pacman.d fails the check (rc=${rc})"

    newtarget; path="${m}/etc/pacman.d/mirrorlist.orig"; xs --export-secret-keys "${fpr}" > "${path}"
    expect_fail "binary secret-key export named mirrorlist.orig" "${path}"
    newtarget; path="${m}/etc/pacman.d/mirrorlist.bak"; xs --export-secret-subkeys "${fpr}" > "${path}"
    expect_fail "binary secret-subkey export named mirrorlist.bak" "${path}"
    newtarget; path="${m}/etc/pacman.d/notes"; { echo "# notes"; xs --armor --export-secret-keys "${fpr}"; } > "${path}"
    expect_fail "armored secret-key export after text, named notes" "${path}"
    newtarget; path="${m}/etc/pacman.d/servers"; { xs --armor --export "${fpr}"; echo "text between"; xs --armor --export-secret-subkeys "${fpr}"; } > "${path}"
    expect_fail "armored secret-subkey block after a public-key block" "${path}"
    newtarget; path="${m}/etc/pacman.d/mirrorlist.d"; { echo "Server = https://example.invalid/\$repo"; xs --export-secret-subkeys "${fpr}"; } > "${path}"
    expect_fail "binary secret-subkey export appended to a text file" "${path}"
    newtarget; path="${m}/etc/pacman.d/mirrorlist.gz"; xs --export-secret-keys "${fpr}" | gzip -c > "${path}"
    expect_fail "a compressed binary secret-key export (gzip)" "${path}"
    newtarget; mkdir -p "${m}/etc/pacman.d/hooks"; path="${m}/etc/pacman.d/hooks/local.hook"; cp "${keyfile}" "${path}"
    expect_fail "a private-keys-v1.d key file, moved and renamed" "${path}"
    newtarget; path="${m}/etc/pacman.d/mirrorlist.link"; ln -s /etc/hostname "${path}"
    expect_fail "a symlink" "${path}"
    newtarget; path="${m}/etc/pacman.d/fifo"; mkfifo "${path}"
    expect_fail "a named pipe" "${path}"

    # An unreadable file: a file whose read fails even for root (a write-only proc file bound over it)
    if have unshare && have mount && [ -e /proc/sys/vm/compact_memory ]; then
        newtarget; path="${m}/etc/pacman.d/unreadable"; : > "${path}"
        out="$(unshare -m bash -c 'mount --bind /proc/sys/vm/compact_memory "$1" || exit 99; cat "$1" >/dev/null 2>&1 && exit 98
            load_build "$2" "$3" && as_checked_run && check_target_keyring_absent' _ "${path}" "${base}/build${n}" "$m" 2>&1)"; rc=$?
        printf '%s\n' "${out}" | grep -E 'ERROR|read' | head -n 3 | sed 's/^/    /'
        if [ "$rc" = 99 ] || [ "$rc" = 98 ]; then
            skip "T2b unreadable file: cannot make a file whose read fails here (rc=${rc})"
        elif [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -qF "${path}"; then
            pass "T2b an unreadable file: the check fails, naming /etc/pacman.d/unreadable"
        else
            fail "T2b an unreadable file: the check did not fail naming it (rc=${rc})"
        fi
    else
        skip "T2b unreadable file needs unshare, mount and /proc/sys/vm/compact_memory"
    fi
    gpgconf --homedir "$h" --kill all >/dev/null 2>&1
}

# --- T3: the build's signature policy -----------------------------------------------------------------------
# The written configuration's package policy, read back with pacman-conf: each repository's own value, or the
# global one when it sets none. Prints each; fails if any is not required and trusted-only.
policy_ok() {
    local conf="$1" global own eff repo ok=0 t
    global="$(pacman-conf -c "${conf}" SigLevel | grep '^Package' | tr '\n' ' ')"
    echo "    global SigLevel: $(pacman-conf -c "${conf}" SigLevel | tr '\n' ' ')"
    for repo in $(pacman-conf -c "${conf}" --repo-list); do
        own="$(pacman-conf -c "${conf}" -r "${repo}" SigLevel | grep '^Package' | tr '\n' ' ')"
        eff="${own:-${global}}"
        echo "    [${repo}] own: '$(pacman-conf -c "${conf}" -r "${repo}" SigLevel | tr '\n' ' ')' package policy in effect: ${eff}"
        case " ${eff} " in *" PackageRequired "*) ;; *) ok=1 ;; esac
        case " ${eff} " in *" PackageTrustedOnly "*) ;; *) ok=1 ;; esac
        for t in ${PKG_BAD_POLICIES}; do
            case " ${eff} " in *" $t "*) ok=1 ;; esac
        done
    done
    return "${ok}"
}

# Run setup_build_keyring in a private mount namespace with a planted host configuration bound over
# /etc/pacman.conf and the key download replaced by a copy of the local key file
t3_setup() {
    local host_conf="$1" build_dir="$2"
    unshare -m bash -c '
        mount --bind "$1" /etc/pacman.conf || exit 99
        load_build "$2" "$3" || exit 98
        curl() {
            local out=""
            while [ $# -gt 0 ]; do [ "$1" = -o ] && { out="$2"; shift; }; shift; done
            cp "${ALARM_KEY_FILE}" "${out}"
        }
        setup_build_keyring
        echo "WRITTEN=${PACMAN_CONF}"
    ' _ "${host_conf}" "${build_dir}" "${WORK}/t3/mnt"
}

t3() {
    echo "== T3 signature policy"
    if ! have pacman-conf || ! have pacman-key; then skip "T3 needs pacman-conf and pacman-key"; return; fi
    if ! have unshare || ! have mount; then skip "T3 needs unshare and mount"; return; fi
    mkdir -p "${WORK}/t3"
    if [ -z "${ALARM_KEY_FILE:-}" ]; then
        ALARM_KEY_FILE="${WORK}/t3/archlinuxarm.gpg"
        curl -fsSL --retry 3 --max-time 60 -o "${ALARM_KEY_FILE}" \
            "$(sed -n 's/^ALARM_KEY_URL="\(.*\)"$/\1/p' "${BUILD_SH}")" || { skip "T3 could not download the key file"; return; }
    fi
    export ALARM_KEY_FILE WORK
    echo "  key file: $(sha256sum "${ALARM_KEY_FILE}" | cut -d' ' -f1)"

    local inc="${WORK}/t3/include-never"
    printf 'SigLevel = Never\nServer = https://example.invalid/$repo/os/$arch\n' > "${inc}"
    local d="${WORK}/t3/conf"
    mkdir -p "$d"
    cp /etc/pacman.conf "$d/userland-own.conf"
    printf '[options]\nArchitecture = auto\nSigLevel = Never\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n\n[extra]\nInclude = /etc/pacman.d/mirrorlist\n' > "$d/global-never.conf"
    printf '[options]\nArchitecture = auto\nSigLevel = PackageOptional\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n\n[extra]\nInclude = /etc/pacman.d/mirrorlist\n' > "$d/package-optional.conf"
    printf '[options]\nArchitecture = auto\nSigLevel = Required TrustAll\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n\n[extra]\nInclude = /etc/pacman.d/mirrorlist\n' > "$d/trust-all.conf"
    printf '[options]\nArchitecture = auto\nSigLevel = Required DatabaseOptional\n\n[core]\nSigLevel = Never\nInclude = /etc/pacman.d/mirrorlist\n' > "$d/repo-never.conf"
    printf '[options]\nArchitecture = auto\nSigLevel = Required DatabaseOptional\n\n[core]\nInclude = %s\n\n[extra]\nInclude = /etc/pacman.d/mirrorlist\n' "${inc}" > "$d/include-never.conf"

    local name out rc written
    for name in userland-own global-never package-optional trust-all repo-never; do
        echo "  -- host configuration: ${name}"
        sed 's/^/    | /' "$d/${name}.conf" | grep -vE '^    \| *(#|$)'
        out="$(t3_setup "$d/${name}.conf" "${WORK}/t3/build-${name}" 2>&1)"
        rc=$?
        written="$(printf '%s\n' "${out}" | sed -n 's/^WRITTEN=//p')"
        if [ "$rc" = 99 ]; then skip "T3 ${name}: cannot bind-mount here"; continue; fi
        if [ "$rc" -ne 0 ] || [ -z "${written}" ]; then
            printf '%s\n' "${out}" | tail -n 5 | sed 's/^/    /'
            fail "T3 ${name}: setup_build_keyring failed (rc=${rc})"
            continue
        fi
        echo "    written configuration, read back:"
        if policy_ok "${written}"; then
            pass "T3 ${name}: every repository required and trusted-only for packages"
        else
            fail "T3 ${name}: a repository is not required and trusted-only for packages"
        fi
    done

    # A repository override the build cannot remove (it comes from an included file): the build must fail
    echo "  -- host configuration: include-never (an included file sets SigLevel = Never for [core])"
    out="$(t3_setup "$d/include-never.conf" "${WORK}/t3/build-include-never" 2>&1)"
    rc=$?
    printf '%s\n' "${out}" | grep -E 'ERROR|WRITTEN' | sed 's/^/    /'
    if [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -q 'ERROR.*core'; then
        pass "T3 include-never: the build fails, naming [core]"
    else
        fail "T3 include-never: the build did not fail naming [core] (rc=${rc})"
    fi

    # Positive control: the read-back check alone, given an unfixed configuration, fails naming the repository
    if has_function check_build_siglevel; then
        out="$( ( load_build "${WORK}/t3/build-pc" "${WORK}/t3/mnt" && check_build_siglevel "$d/repo-never.conf" ) 2>&1 )"
        rc=$?
        printf '%s\n' "${out}" | grep ERROR | sed 's/^/    /'
        if [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -q 'ERROR.*core'; then
            pass "T3 positive control: check_build_siglevel fails on an unfixed configuration, naming [core]"
        else
            fail "T3 positive control: check_build_siglevel did not fail naming [core] (rc=${rc})"
        fi
    else
        fail "T3 positive control: build.sh has no check_build_siglevel (the policy is never read back)"
    fi
}

# --- T4: the build keyring removed when a build fails -------------------------------------------------------
t4() {
    echo "== T4 cleanup on failure"
    local b="${WORK}/t4/build" m="${WORK}/t4/mnt" out
    mkdir -p "$b" "$m"
    if have pacman-key; then
        pacman-key --gpgdir "$b/gnupg" --init >/dev/null 2>&1
    else
        mkdir -p "$b/gnupg/private-keys-v1.d" && echo planted > "$b/gnupg/private-keys-v1.d/planted.key"
    fi
    echo "[options]" > "$b/pacman.conf"
    echo raw > "$b/test-image.raw"
    out="$( ( load_build "$b" "$m" && RAW_IMAGE="$b/test-image.raw" && cleanup ) 2>&1 )"
    printf '%s\n' "${out}" | sed 's/^/  /'
    [ ! -e "$b/gnupg" ] && pass "T4 build keyring removed" || fail "T4 build keyring still in BUILD_DIR"
    [ ! -e "$b/pacman.conf" ] && pass "T4 build pacman.conf removed" || fail "T4 build pacman.conf still in BUILD_DIR"
    # The image was never mounted, so its keyring was never checked in this run: the raw image goes (T4b)
    [ ! -e "$b/test-image.raw" ] && pass "T4 raw image removed (its keyring never checked in this run)" || fail "T4 raw image kept, never checked"
    gpgconf --homedir "$b/gnupg" --kill all >/dev/null 2>&1
    rm -rf "$b"
}

# --- T4b: what a failed build keeps -------------------------------------------------------------------------
# One case: a build directory with a build keyring, its pacman.conf and a raw image; a target root standing in
# for the mount. MOUNTED=1 makes mountpoint say the target is mounted; RM_FAIL=1 makes removing the target's
# keyring fail; VERIFIED=1 sets the flag the check sets when it passes. Prints cleanup's output.
t4b_case() {
    local name="$1" b="${WORK}/t4b/$1/build" m="${WORK}/t4b/$1/mnt"
    mkdir -p "$b" "${m}/etc/pacman.d"
    pacman-key --gpgdir "$b/gnupg" --init >/dev/null 2>&1 || { mkdir -p "$b/gnupg/private-keys-v1.d"; echo planted > "$b/gnupg/private-keys-v1.d/planted.key"; }
    gpgconf --homedir "$b/gnupg" --kill all >/dev/null 2>&1
    echo "[options]" > "$b/pacman.conf"
    if [ "${VERIFIED:-0}" = 1 ]; then echo raw > "$b/test-image.raw"; else echo raw > "$b/test-image.unverified.raw"; fi
    if [ "${PLANT:-1}" = 1 ]; then
        pacman-key --gpgdir "${m}/etc/pacman.d/gnupg" --init >/dev/null 2>&1
        gpgconf --homedir "${m}/etc/pacman.d/gnupg" --kill all >/dev/null 2>&1
    fi
    (
        load_build "$b" "$m" || exit 97
        RAW_IMAGE="$b/test-image.unverified.raw"
        [ "${VERIFIED:-0}" = 1 ] && RAW_IMAGE="$b/test-image.raw"
        # The known-key search, prepared from this build keyring as the build prepares it (no host keyring here)
        if declare -F prepare_known_key_search >/dev/null; then
            HOST_GNUPG="$b/no-host-keyring"
            prepare_known_key_search >/dev/null 2>&1 || echo "(test) could not prepare the known-key search"
        fi
        mountpoint() { [ "${MOUNTED:-0}" = 1 ] && [ "${!#}" = "${MOUNT_DIR}" ]; }
        fuser() { :; }
        umount() { :; }
        losetup() { :; }
        sleep() { :; }
        if [ "${RM_FAIL:-0}" = 1 ]; then
            rm() { case " $* " in *"/etc/pacman.d/gnupg"*) echo "rm: (test) cannot remove" >&2; return 1 ;; esac; command rm "$@"; }
        fi
        [ "${VERIFIED:-0}" = 1 ] && TARGET_KEYRING_VERIFIED=1
        if [ "${VIA_ERROR:-0}" = 1 ]; then
            trap cleanup EXIT
            error "a step failed (test)"
        fi
        cleanup
        echo "cleanup returned $?"
    ) 2>&1
    echo "subshell exit $?"
}

t4b() {
    echo "== T4b what a failed build keeps"
    if ! has_function cleanup; then fail "T4b build.sh has no cleanup"; return; fi
    local out b m
    common() {   # the build keyring and its configuration are gone in every case
        [ ! -e "$b/gnupg" ] && [ ! -e "$b/pacman.conf" ] && pass "T4b $1: build keyring and its pacman.conf gone" \
            || fail "T4b $1: build keyring or its pacman.conf left in BUILD_DIR"
    }
    says_why() { printf '%s\n' "${out}" | grep -qiE 'raw image.*(keyring|check|mounted)|(keyring|check|mounted).*raw image'; }

    # (a) mounted, a planted keyring, removal works: the keyring goes, the check passes, the raw image is kept
    b="${WORK}/t4b/a/build"; m="${WORK}/t4b/a/mnt"
    out="$(MOUNTED=1 t4b_case a)"; printf '%s\n' "${out}" | sed 's/^/  (a) /'
    [ ! -e "${m}/etc/pacman.d/gnupg" ] && [ -f "$b/test-image.raw" ] \
        && pass "T4b (a) mounted, removal works: keyring gone, raw image kept" || fail "T4b (a) keyring left or raw image removed"
    common "(a)"

    # (b) mounted, removal made to fail: the raw image is removed, and the log says why
    b="${WORK}/t4b/b/build"; m="${WORK}/t4b/b/mnt"
    out="$(MOUNTED=1 RM_FAIL=1 t4b_case b)"; printf '%s\n' "${out}" | sed 's/^/  (b) /'
    if [ ! -e "$b/test-image.raw" ] && [ ! -e "$b/test-image.unverified.raw" ] && says_why; then
        pass "T4b (b) mounted, removal fails: raw image removed, the log says why"
    else
        fail "T4b (b) mounted, removal fails: raw image $({ [ -e "$b/test-image.raw" ] || [ -e "$b/test-image.unverified.raw" ]; } && echo kept || echo 'removed without a reason logged')"
    fi
    common "(b)"

    # (c) not mounted, never verified: the raw image is removed
    b="${WORK}/t4b/c/build"; m="${WORK}/t4b/c/mnt"
    out="$(MOUNTED=0 t4b_case c)"; printf '%s\n' "${out}" | sed 's/^/  (c) /'
    if [ ! -e "$b/test-image.raw" ] && [ ! -e "$b/test-image.unverified.raw" ] && says_why; then
        pass "T4b (c) not mounted, never checked: raw image removed, the log says why"
    else
        fail "T4b (c) not mounted, never checked: raw image $({ [ -e "$b/test-image.raw" ] || [ -e "$b/test-image.unverified.raw" ]; } && echo kept || echo 'removed without a reason logged')"
    fi
    common "(c)"

    # (d) verified earlier in the run, then a later failure (the target already unmounted): the raw image is kept
    b="${WORK}/t4b/d/build"; m="${WORK}/t4b/d/mnt"
    out="$(MOUNTED=0 VERIFIED=1 PLANT=0 t4b_case d)"; printf '%s\n' "${out}" | sed 's/^/  (d) /'
    [ -f "$b/test-image.raw" ] && pass "T4b (d) checked earlier in the run, later failure: raw image kept" \
        || fail "T4b (d) checked earlier in the run: raw image removed"
    common "(d)"

    # (e) error calls cleanup, then the EXIT trap calls it again: the second call changes nothing, fails on nothing
    b="${WORK}/t4b/e/build"; m="${WORK}/t4b/e/mnt"
    out="$(MOUNTED=0 VIA_ERROR=1 t4b_case e)"; printf '%s\n' "${out}" | sed 's/^/  (e) /'
    local runs errs
    runs="$(printf '%s\n' "${out}" | grep -c 'Cleaning up\.\.\.')"
    errs="$(printf '%s\n' "${out}" | grep -E 'ERROR|rm: |cannot|No such' | grep -vc 'a step failed (test)')"
    if printf '%s\n' "${out}" | grep -q '^subshell exit 1$' && [ "${runs}" = 1 ] && [ "${errs}" = 0 ] && [ ! -e "$b" ]; then
        pass "T4b (e) error then the EXIT trap: cleanup works once, the second call does nothing, exit status 1"
    else
        fail "T4b (e) error then the EXIT trap: cleanup ran ${runs} times, ${errs} further errors, build dir $([ -e "$b" ] && echo left || echo gone)"
    fi
    [ ! -e "$b/gnupg" ] && pass "T4b (e): build keyring gone" || fail "T4b (e): build keyring left"
}

# --- T3b: the build's own order -----------------------------------------------------------------------------
T3B_STEPS="setup_build_keyring check_build_keys_outside_target prepare_known_key_search create_image setup_loop create_partitions format_filesystems mount_filesystems install_base_system configure_system setup_first_boot_keyring install_bootloader configure_cloud_init optimize_image remove_target_keyring check_target_known_keys check_target_keyring_absent finalize_image"

# Run main from a copy of build.sh with every step function, the required commands, trap, cleanup and error
# replaced by recorders. Prints the record, one call per line.
t3b_record() {
    local file="$1" rec="$2"
    : > "${rec}"
    (
        # shellcheck source=/dev/null
        source "${file}" || exit 97
        set +e +u +o pipefail
        rmdir "${BUILD_DIR}" 2>/dev/null
        export T3B_REC="${rec}"
        local fn cmds
        for fn in ${T3B_STEPS} cleanup error; do
            eval "${fn}() { echo ${fn} >> \"\${T3B_REC}\"; }"
        done
        # Every command main checks for, as main lists them, and the commands the steps would run
        cmds="$(sed -n 's/^[[:space:]]*for cmd in \(.*\); do$/\1/p' "${file}" | head -n 1)"
        for fn in ${cmds} pacstrap arch-chroot pacman mount umount losetup mountpoint fuser sync qemu-img; do
            eval "${fn}() { echo \"cmd:${fn} \$*\" >> \"\${T3B_REC}\"; }"
        done
        trap() { echo "trap $*" >> "${T3B_REC}"; }
        log() { :; }
        main
        echo "main returned $?" >> "${T3B_REC}"
    ) >/dev/null 2>&1
}

# Check a record: prints each problem, returns 1 if any
t3b_check() {
    local rec="$1" bad=0 s i
    declare -A at=()
    i=0
    while IFS= read -r s; do
        i=$((i + 1))
        case "$s" in
            "trap "*)
                [ -n "${at[trap]:-}" ] || at[trap]=$i
                case " $s " in *" cleanup "*EXIT*) at[trap_ok]=1 ;; esac
                # INT and TERM: cleanup, then a non-zero exit
                case " $s " in *" cleanup; exit "[1-9]*" INT "*) at[trap_int]=1 ;; esac
                case " $s " in *" cleanup; exit "[1-9]*" TERM "*) at[trap_term]=1 ;; esac
                ;;
            cmd:*) at["${s%% *}"]=$i ;;
            *) [ -n "${at[$s]:-}" ] && at["dup_$s"]=1; at[$s]=$i ;;
        esac
    done < "${rec}"
    for s in ${T3B_STEPS}; do
        [ -n "${at[$s]:-}" ] || { echo "main never calls ${s}"; bad=1; }
    done
    [ -n "${at[trap_ok]:-}" ] || { echo "main sets no EXIT trap calling cleanup"; bad=1; }
    [ -n "${at[trap_int]:-}" ] && [ -n "${at[trap_term]:-}" ] \
        || { echo "main sets no INT and TERM traps that run cleanup and exit non-zero"; bad=1; }
    [ -n "${at[trap]:-}" ] && [ -n "${at[setup_build_keyring]:-}" ] && [ "${at[trap]}" -lt "${at[setup_build_keyring]}" ] \
        || { echo "the trap is not set before the first step"; bad=1; }
    order() {
        [ -n "${at[$1]:-}" ] && [ -n "${at[$2]:-}" ] || return 0
        [ "${at[$1]}" -lt "${at[$2]}" ] || { echo "${1} does not come before ${2}"; bad=1; }
    }
    order install_base_system setup_first_boot_keyring
    order optimize_image remove_target_keyring
    order setup_build_keyring check_build_keys_outside_target
    order check_build_keys_outside_target install_base_system
    order setup_build_keyring prepare_known_key_search
    order remove_target_keyring check_target_known_keys
    order check_target_known_keys finalize_image
    order remove_target_keyring check_target_keyring_absent
    order check_target_keyring_absent finalize_image
    # Nothing that runs pacman in the target after optimize_image
    for s in install_base_system configure_system setup_first_boot_keyring install_bootloader configure_cloud_init cmd:pacstrap cmd:arch-chroot cmd:pacman; do
        [ -n "${at[$s]:-}" ] && [ -n "${at[optimize_image]:-}" ] && [ "${at[$s]}" -gt "${at[optimize_image]}" ] \
            && { echo "${s} runs after optimize_image"; bad=1; }
    done
    [ -z "${at[error]:-}" ] || { echo "main called error"; bad=1; }
    grep -q '^main returned 0$' "${rec}" || { echo "main did not return 0"; bad=1; }
    return "${bad}"
}

t3b() {
    echo "== T3b the build's own order (main, with every step recorded)"
    local d="${WORK}/t3b" out call mutant
    mkdir -p "$d"
    t3b_record "${BUILD_SH}" "$d/main.rec"
    echo "  recorded: $(grep -v '^cmd:' "$d/main.rec" | tr '\n' ' ')"
    if out="$(t3b_check "$d/main.rec")"; then
        pass "T3b main: every step, in order; the traps first (INT and TERM exit non-zero); nothing runs pacman in the target after optimize_image"
    else
        printf '%s\n' "${out}" | sed 's/^/    /'
        fail "T3b main: the recorded order is wrong"
    fi
    # Positive controls: each call removed from main makes the test fail, naming the call
    for call in setup_first_boot_keyring remove_target_keyring check_target_keyring_absent check_target_known_keys check_build_keys_outside_target prepare_known_key_search; do
        mutant="$d/build-without-${call}.sh"
        awk -v c="${call}" '
            /^main\(\) \{/ { inmain = 1 }
            inmain && $0 ~ "^[[:space:]]+" c "([[:space:]]|$)" { next }
            inmain && /^\}/ { inmain = 0 }
            { print }' "${BUILD_SH}" > "${mutant}"
        if [ "$(cksum < "${mutant}")" = "$(cksum < "${BUILD_SH}")" ]; then
            fail "T3b positive control: no call to ${call} found in main to remove"
            continue
        fi
        t3b_record "${mutant}" "$d/without-${call}.rec"
        if out="$(t3b_check "$d/without-${call}.rec")"; then
            fail "T3b positive control: main without ${call} passes"
        elif printf '%s\n' "${out}" | grep -q "main never calls ${call}"; then
            pass "T3b positive control: main without ${call} fails: $(printf '%s\n' "${out}" | grep "${call}" | head -n 1)"
        else
            fail "T3b positive control: main without ${call} fails, but not naming it: ${out}"
        fi
    done
}

# --- T5: the script as a whole ------------------------------------------------------------------------------
t5() {
    echo "== T5 the script as a whole"
    bash -n "${BUILD_SH}" && pass "T5 bash -n build.sh" || fail "T5 bash -n build.sh"
    if have shellcheck; then
        echo "  $(shellcheck --version | sed -n 's/^version: /shellcheck /p')"
        # Warnings and errors fail; style and info notes (some predate these tests) are only printed
        shellcheck "${BUILD_SH}" "${REPO_DIR}"/tests/*.sh | sed 's/^/    /'
        if shellcheck --severity=warning "${BUILD_SH}" "${REPO_DIR}"/tests/*.sh >/dev/null; then
            pass "T5 shellcheck build.sh tests/*.sh: no warnings or errors"
        else
            fail "T5 shellcheck reported warnings or errors"
        fi
    else
        skip "T5 shellcheck not present here"
    fi
    local call
    call="$(sed -n '/^[[:space:]]*pacstrap /p' "${BUILD_SH}")"
    echo "  pacstrap call: ${call}"
    case " ${call} " in
        *" -K "*|*" -G "*) pass "T5 the pacstrap call carries -K or -G" ;;
        *) fail "T5 the pacstrap call carries neither -K nor -G (the host keyring would be copied in)" ;;
    esac
    case " ${call} " in
        *" -P "*) fail "T5 the pacstrap call carries -P (the build configuration would replace the image's)" ;;
        *) pass "T5 the pacstrap call has no -P (the image keeps its package's pacman.conf)" ;;
    esac
}

# --- T1d: complete means a keyring that works; one whose master key works is repaired, not replaced -----------
# Round 1's completeness test (build.sh at the first review's fixes), kept here as the positive control: file
# facts only (two files non-empty, a .key file, any owner trust other than ultimate).
round1_complete() {
    local dir="$1" tmp out rc
    [ -d "${dir}" ] || return 1
    [ -s "${dir}/pubring.gpg" ] && [ -s "${dir}/trustdb.gpg" ] || return 1
    compgen -G "${dir}/private-keys-v1.d/*.key" > /dev/null || return 1
    tmp="$(mktemp -d)" || return 2
    cp -- "${dir}/trustdb.gpg" "${tmp}/trustdb.gpg" || { rm -rf "${tmp}"; return 2; }
    out="$(gpg --homedir "${tmp}" --batch --no-autostart --no-permission-warning --export-ownertrust)"
    rc=$?
    gpgconf --homedir "${tmp}" --kill all > /dev/null 2>&1
    rm -rf "${tmp}"
    [ "${rc}" -eq 0 ] || return 2
    printf '%s\n' "${out}" | grep -E '^[0-9A-Fa-f]+:[0-9]+:$' | grep -qv ':6:$' || return 1
    return 0
}

master_grip() {
    gpg --homedir "$1" --batch --no-permission-warning --with-colons --with-keygrip --list-secret-keys 2>/dev/null \
        | awk -F: '/^sec:/ { want = 1; next } want && /^grp:/ { print $10; exit }'
}

t1d() {
    echo "== T1d complete means a working keyring; a working master key is repaired in place"
    if ! have pacman-key || ! have gpg; then skip "T1d needs pacman-key and gpg"; return; fi
    if ! has_function write_keyring_init_unit; then fail "T1d build.sh has no write_keyring_init_unit"; return; fi
    local base="${WORK}/t1d" r unit g rc fpr fpr2 out
    mkdir -p "${base}"
    newroot() {
        r="${base}/$1"
        g="${r}/etc/pacman.d/gnupg"
        mkdir -p "${r}/etc/pacman.d"
        ( load_build "${base}/build" "${base}/mnt" && write_keyring_init_unit "$r" ) || return 1
        unit="${r}/etc/systemd/system/${UNIT_NAME}"
    }
    kill_agent() { gpgconf --homedir "$1" --kill all >/dev/null 2>&1; }
    mk_complete() { pacman-key --gpgdir "$1" --init >/dev/null 2>&1 && pacman-key --gpgdir "$1" --populate >/dev/null 2>&1; kill_agent "$1"; }
    aside() { compgen -G "${r}/etc/pacman.d/gnupg.incomplete-*" >/dev/null; }
    # A reference complete keyring, for the owner trust Codex's case imports
    local ref="${base}/ref-gnupg"
    mk_complete "${ref}"

    # (1) --init and --populate: complete, skipped, master key unchanged
    newroot complete || { fail "T1d could not write the unit"; return; }
    mk_complete "$g"; fpr="$(master_fpr "$g")"
    run_unit_commands "$r" "$unit" >"${base}/complete.out" 2>&1; rc=$?
    [ "$rc" = 3 ] && [ "$(master_fpr "$g")" = "${fpr}" ] && ! aside \
        && pass "T1d --init and --populate: complete, the unit is skipped, master key unchanged" \
        || { tail -n 5 "${base}/complete.out" | sed 's/^/  /'; fail "T1d --init and --populate: rc=${rc}, not skipped unchanged"; }

    # (2) --init alone: repaired in place, the same master key, then complete
    newroot initonly || { fail "T1d could not write the unit"; return; }
    pacman-key --gpgdir "$g" --init >/dev/null 2>&1; kill_agent "$g"; fpr="$(master_fpr "$g")"
    unit_would_run "$r" "$unit" && pass "T1d --init only: not complete, the unit would run" || fail "T1d --init only: the unit would be skipped"
    run_unit_commands "$r" "$unit" >"${base}/initonly.out" 2>&1; rc=$?
    grep -iE 'in place|aside|new keyring' "${base}/initonly.out" | sed 's/^/  /'
    if [ "$rc" = 0 ] && [ -n "${fpr}" ] && [ "$(master_fpr "$g")" = "${fpr}" ] && ! aside && check_populated "$g" >/dev/null \
        && ! unit_would_run "$r" "$unit"; then
        pass "T1d --init only: populated in place, same master key, nothing moved aside, then complete"
    else
        tail -n 8 "${base}/initonly.out" | sed 's/^/  /'
        fail "T1d --init only: rc=${rc}, master $(master_fpr "$g") (was ${fpr}), aside: $(aside && echo yes || echo no)"
    fi

    # (3) Codex's case: --init plus the owner trust imported from a complete keyring
    newroot ownertrust || { fail "T1d could not write the unit"; return; }
    pacman-key --gpgdir "$g" --init >/dev/null 2>&1
    gpg --homedir "${ref}" --batch --no-permission-warning --export-ownertrust 2>/dev/null | grep -v ':6:$' \
        | gpg --homedir "$g" --batch --no-permission-warning --import-ownertrust >/dev/null 2>&1
    kill_agent "$g"; fpr="$(master_fpr "$g")"
    if round1_complete "$g"; then
        pass "T1d positive control: round 1's test calls --init plus imported owner trust complete"
    else
        fail "T1d positive control: round 1's test does not call the imported-owner-trust keyring complete"
    fi
    if unit_would_run "$r" "$unit"; then
        pass "T1d --init plus imported owner trust: not complete, the unit would run"
    else
        fail "T1d --init plus imported owner trust: called complete, the unit would be skipped (its public keys were never checked)"
    fi
    run_unit_commands "$r" "$unit" >"${base}/ownertrust.out" 2>&1; rc=$?
    [ "$rc" = 0 ] && [ "$(master_fpr "$g")" = "${fpr}" ] && ! aside && check_populated "$g" >/dev/null \
        && pass "T1d --init plus imported owner trust: repaired in place (same master key), then populated" \
        || { tail -n 6 "${base}/ownertrust.out" | sed 's/^/  /'; fail "T1d --init plus imported owner trust: rc=${rc}, not repaired in place"; }

    # (4) A complete keyring with one shipped trusted key deleted
    newroot deleted || { fail "T1d could not write the unit"; return; }
    mk_complete "$g"; fpr="$(master_fpr "$g")"
    local tk
    tk="$(grep -hv '^#' /usr/share/pacman/keyrings/*-trusted | head -n 1 | cut -d: -f1)"
    gpg --homedir "$g" --batch --yes --no-permission-warning --delete-keys "${tk}" >/dev/null 2>&1; kill_agent "$g"
    if gpg --homedir "$g" --batch --no-permission-warning --list-keys "${tk}" >/dev/null 2>&1; then
        fail "T1d one trusted key deleted: could not delete ${tk}"
    else
        unit_would_run "$r" "$unit" && pass "T1d one trusted key deleted: not complete" || fail "T1d one trusted key deleted: called complete"
        run_unit_commands "$r" "$unit" >"${base}/deleted.out" 2>&1; rc=$?
        [ "$rc" = 0 ] && [ "$(master_fpr "$g")" = "${fpr}" ] && ! aside && check_populated "$g" >/dev/null \
            && pass "T1d one trusted key deleted: repaired in place, the key trusted again" \
            || { tail -n 6 "${base}/deleted.out" | sed 's/^/  /'; fail "T1d one trusted key deleted: rc=${rc}, not repaired"; }
    fi

    # (5) The master key's secret file replaced by another key's file: no working master key, set aside, remade
    newroot replaced || { fail "T1d could not write the unit"; return; }
    mk_complete "$g"; fpr="$(master_fpr "$g")"
    local other="${base}/other" grip
    mkdir -m 700 "${other}"
    gpg --homedir "${other}" --batch --passphrase '' --quick-gen-key 'other <other@example.invalid>' rsa2048 sign never >/dev/null 2>&1
    kill_agent "${other}"
    grip="$(master_grip "$g")"
    cp "$(find "${other}/private-keys-v1.d" -type f -name '*.key' | head -n 1)" "$g/private-keys-v1.d/${grip}.key"
    if round1_complete "$g"; then echo "  (round 1's test calls this keyring complete)"; fi
    unit_would_run "$r" "$unit" && pass "T1d master key file replaced: not complete" || fail "T1d master key file replaced: called complete"
    run_unit_commands "$r" "$unit" >"${base}/replaced.out" 2>&1; rc=$?
    fpr2="$(master_fpr "$g")"
    [ "$rc" = 0 ] && [ -n "${fpr2}" ] && [ "${fpr2}" != "${fpr}" ] && aside && check_populated "$g" >/dev/null \
        && pass "T1d master key file replaced: set aside, a new complete keyring made" \
        || { tail -n 6 "${base}/replaced.out" | sed 's/^/  /'; fail "T1d master key file replaced: rc=${rc}, not set aside and remade"; }

    # (6) The master key's secret file removed
    newroot removed || { fail "T1d could not write the unit"; return; }
    mk_complete "$g"; fpr="$(master_fpr "$g")"
    rm -f "$g/private-keys-v1.d/$(master_grip "$g").key"
    run_unit_commands "$r" "$unit" >"${base}/removed.out" 2>&1; rc=$?
    fpr2="$(master_fpr "$g")"
    [ "$rc" = 0 ] && [ -n "${fpr2}" ] && [ "${fpr2}" != "${fpr}" ] && aside && check_populated "$g" >/dev/null \
        && pass "T1d master key file removed: set aside, a new complete keyring made" \
        || { tail -n 6 "${base}/removed.out" | sed 's/^/  /'; fail "T1d master key file removed: rc=${rc}, not set aside and remade"; }

    # (7) An empty directory
    newroot empty || { fail "T1d could not write the unit"; return; }
    mkdir -p "$g"
    run_unit_commands "$r" "$unit" >"${base}/empty.out" 2>&1; rc=$?
    [ "$rc" = 0 ] && aside && check_populated "$g" >/dev/null && ! unit_would_run "$r" "$unit" \
        && pass "T1d empty directory: set aside, a new complete keyring made" || fail "T1d empty directory: rc=${rc}"

    # (8) A gnupg.firstboot left by an interrupted run, and no gnupg
    newroot leftover || { fail "T1d could not write the unit"; return; }
    mkdir -p "${g}.firstboot"; echo partial > "${g}.firstboot/pubring.kbx"
    run_unit_commands "$r" "$unit" >"${base}/leftover.out" 2>&1; rc=$?
    [ "$rc" = 0 ] && [ ! -e "${g}.firstboot" ] && check_populated "$g" >/dev/null \
        && pass "T1d gnupg.firstboot left by an interrupted run: a complete keyring made, nothing left under the temporary name" \
        || fail "T1d gnupg.firstboot left by an interrupted run: rc=${rc}"

    # (9) --populate made to fail: on the remake (an empty gnupg) and in place (an --init-only keyring)
    if have unshare && have mount; then
        local empty="${base}/empty-keyrings"
        mkdir -p "${empty}"
        newroot remakefail || { fail "T1d could not write the unit"; return; }
        mkdir -p "$g"; touch "$g/marker"
        unshare -m bash -c 'mount --bind "$1" /usr/share/pacman/keyrings || exit 99; run_unit_commands "$2" "$3"' \
            _ "${empty}" "$r" "$unit" >"${base}/remakefail.out" 2>&1
        rc=$?
        tail -n 2 "${base}/remakefail.out" | sed 's/^/  /'
        if [ "$rc" = 99 ]; then
            skip "T1d remake failure: cannot bind-mount here"
        elif [ "$rc" = 1 ] && [ -e "$g/marker" ] && ! aside && unit_would_run "$r" "$unit"; then
            pass "T1d --populate fails on the remake: the unit fails, nothing renamed or moved aside, the condition holds again"
        else
            fail "T1d --populate fails on the remake: rc=${rc}, old keyring in place: $([ -e "$g/marker" ] && echo yes || echo no), aside: $(aside && echo yes || echo no)"
        fi
        newroot inplacefail || { fail "T1d could not write the unit"; return; }
        pacman-key --gpgdir "$g" --init >/dev/null 2>&1; kill_agent "$g"; fpr="$(master_fpr "$g")"
        unshare -m bash -c 'mount --bind "$1" /usr/share/pacman/keyrings || exit 99; run_unit_commands "$2" "$3"' \
            _ "${empty}" "$r" "$unit" >"${base}/inplacefail.out" 2>&1
        rc=$?
        if [ "$rc" = 99 ]; then
            skip "T1d in-place failure: cannot bind-mount here"
        elif [ "$rc" = 1 ] && [ "$(master_fpr "$g")" = "${fpr}" ] && ! aside && unit_would_run "$r" "$unit"; then
            pass "T1d --populate fails in place: the unit fails, the keyring and its master key stay, the condition holds again"
        else
            fail "T1d --populate fails in place: rc=${rc}, master $(master_fpr "$g") (was ${fpr}), aside: $(aside && echo yes || echo no)"
        fi
    else
        skip "T1d populate failures need unshare and mount"
    fi
    kill_agent "${ref}"
}

# --- T1e: every key the shipped keyrings hold is in the keyring, and none is disabled unless revoked -----------
# The primary keys of every shipped keyring file, as "<fpr> <validity in the shipped file> <name>" (name: the
# keyring's path without .gpg), read with gpg --show-keys in a scratch home
shipped_keys() {
    local home="$1" k
    for k in /usr/share/pacman/keyrings/*.gpg; do
        gpg --homedir "${home}" --batch --no-permission-warning --with-colons --show-keys "$k" 2>/dev/null \
            | awk -F: -v n="${k%.gpg}" '/^pub:/ { v = $2; want = 1; next } want && /^fpr:/ { print $10, v, n; want = 0 }'
    done
}

# A packager's key: a shipped primary key that no -trusted or -revoked file names and that its shipped file does
# not carry as expired or revoked. Prints its fingerprint.
packager_key() {
    local fpr v name
    while read -r fpr v name; do
        case "$v" in e|r) continue ;; esac
        grep -qis "^${fpr}" "${name}-trusted" "${name}-revoked" && continue
        echo "${fpr}"
        return 0
    done < <(shipped_keys "$1")
    return 1
}

# "x" followed by field 12 of a key's pub record in a keyring (empty when the key is not there)
key_flags() {
    gpg --homedir "$1" --batch --no-permission-warning --with-colons --list-keys "$2" 2>/dev/null \
        | awk -F: '/^pub:/ { print "x" $12; exit }'
}

t1e() {
    echo "== T1e every shipped key is in the keyring, and none is disabled unless its keyring revokes it"
    if ! have pacman-key || ! have gpg; then skip "T1e needs pacman-key and gpg"; return; fi
    if ! has_function write_keyring_init_unit; then fail "T1e build.sh has no write_keyring_init_unit"; return; fi
    local base="${WORK}/t1e" r unit g rc fpr pk nrev line
    mkdir -p "${base}/show"
    chmod 700 "${base}/show"
    newroot() {
        r="${base}/$1"
        g="${r}/etc/pacman.d/gnupg"
        mkdir -p "${r}/etc/pacman.d"
        ( load_build "${base}/build" "${base}/mnt" && write_keyring_init_unit "$r" ) || return 1
        unit="${r}/etc/systemd/system/${UNIT_NAME}"
    }
    kill_agent() { gpgconf --homedir "$1" --kill all >/dev/null 2>&1; }
    mk_complete() { pacman-key --gpgdir "$1" --init >/dev/null 2>&1 && pacman-key --gpgdir "$1" --populate >/dev/null 2>&1; kill_agent "$1"; }
    aside() { compgen -G "${r}/etc/pacman.d/gnupg.incomplete-*" >/dev/null; }
    pk="$(packager_key "${base}/show")"
    kill_agent "${base}/show"
    if [ -z "${pk}" ]; then fail "T1e no shipped key outside the -trusted and -revoked files to test with"; return; fi
    echo "  packager's key used (in no -trusted or -revoked file): ${pk}"

    # (1) Negative control: --init and --populate, complete; every revoked key it holds is disabled
    newroot complete || { fail "T1e could not write the unit"; return; }
    mk_complete "$g"; fpr="$(master_fpr "$g")"
    nrev=0
    while read -r line; do
        case "$(key_flags "$g" "${line}")" in x*D*) nrev=$((nrev + 1)) ;; esac
    done < <(grep -hv '^#' /usr/share/pacman/keyrings/*-revoked 2>/dev/null | cut -d: -f1)
    # Validity (field 2 of pub, after --check-trustdb) of each shipped key its shipped file does not carry as
    # expired or revoked, counted by value; nothing here requires any value of it
    gpg --homedir "$g" --batch --no-permission-warning --check-trustdb >/dev/null 2>&1
    echo "  validity after --populate of the shipped keys not expired or revoked in their file: $(
        while read -r line _ _; do
            gpg --homedir "$g" --batch --no-permission-warning --with-colons --list-keys "${line}" 2>/dev/null | awk -F: '/^pub:/ { print $2; exit }'
        done < <(shipped_keys "${base}/show" | awk '$2 != "e" && $2 != "r"') | sort | uniq -c | awk '{ printf "%s=%s ", $2, $1 }')"
    kill_agent "${base}/show"; kill_agent "$g"
    run_unit_commands "$r" "$unit" >"${base}/complete.out" 2>&1; rc=$?
    [ "$rc" = 3 ] && [ "$(master_fpr "$g")" = "${fpr}" ] && ! aside \
        && pass "T1e negative control: --init and --populate, complete: the unit is skipped, master key unchanged" \
        || { tail -n 5 "${base}/complete.out" | sed 's/^/  /'; fail "T1e negative control: rc=${rc}, not skipped unchanged"; }
    [ "${nrev}" -gt 0 ] && [ "$rc" = 3 ] \
        && pass "T1e revoked keys present and disabled (${nrev}, as --populate leaves them): complete" \
        || fail "T1e revoked keys present and disabled: ${nrev} disabled, rc=${rc}"

    # (2) One packager's key deleted: not complete; populated in place, the same master key, then complete
    newroot deleted || { fail "T1e could not write the unit"; return; }
    mk_complete "$g"; fpr="$(master_fpr "$g")"
    gpg --homedir "$g" --batch --yes --no-permission-warning --delete-keys "${pk}" >/dev/null 2>&1; kill_agent "$g"
    if [ -n "$(key_flags "$g" "${pk}")" ]; then
        fail "T1e one packager's key deleted: could not delete ${pk}"
    else
        # Positive control: the trusted and revoked keys (round 2's test) still all check out on this keyring
        check_populated "$g" >/dev/null && pass "T1e positive control: with ${pk} deleted, every trusted key is valid and every revoked key disabled (round 2's criteria hold)" \
            || fail "T1e positive control: deleting ${pk} broke a trusted or revoked key's state"
        unit_would_run "$r" "$unit" && pass "T1e one packager's key deleted: not complete, the unit would run" \
            || fail "T1e one packager's key deleted: called complete, the unit would be skipped"
        run_unit_commands "$r" "$unit" >"${base}/deleted.out" 2>&1; rc=$?
        grep -iE 'in place|aside|new keyring' "${base}/deleted.out" | sed 's/^/  /'
        if [ "$rc" = 0 ] && [ "$(master_fpr "$g")" = "${fpr}" ] && ! aside && [ -n "$(key_flags "$g" "${pk}")" ] \
            && ! unit_would_run "$r" "$unit"; then
            pass "T1e one packager's key deleted: populated in place (same master key, nothing moved aside), the key back, then complete"
        else
            tail -n 6 "${base}/deleted.out" | sed 's/^/  /'
            fail "T1e one packager's key deleted: rc=${rc}, master $(master_fpr "$g") (was ${fpr}), key $(key_flags "$g" "${pk}"), aside: $(aside && echo yes || echo no)"
        fi
    fi

    # (3) One packager's key disabled by hand (not in any -revoked file): --populate does not enable it, so setup
    # fails and the keyring stays where it is
    newroot disabled || { fail "T1e could not write the unit"; return; }
    mk_complete "$g"; fpr="$(master_fpr "$g")"
    printf 'disable\nquit\n' | LANG=C gpg --homedir "$g" --batch --no-permission-warning --command-fd 0 --edit-key "${pk}" >/dev/null 2>&1
    kill_agent "$g"
    case "$(key_flags "$g" "${pk}")" in
        x*D*)
            unit_would_run "$r" "$unit" && pass "T1e one packager's key disabled: not complete, the unit would run" \
                || fail "T1e one packager's key disabled: called complete, the unit would be skipped"
            run_unit_commands "$r" "$unit" >"${base}/disabled.out" 2>&1; rc=$?
            grep -iE 'in place|aside|new keyring|not complete' "${base}/disabled.out" | sed 's/^/  /'
            if [ "$rc" = 1 ] && [ "$(master_fpr "$g")" = "${fpr}" ] && ! aside && [ -d "$g" ] && unit_would_run "$r" "$unit"; then
                pass "T1e one packager's key disabled: setup fails, the keyring and its master key stay (not moved aside), still not complete"
            else
                fail "T1e one packager's key disabled: rc=${rc}, master $(master_fpr "$g") (was ${fpr}), aside: $(aside && echo yes || echo no)"
            fi
            ;;
        *) fail "T1e one packager's key disabled: could not disable ${pk}" ;;
    esac
}

# --- T2c: every file under /etc/pacman.d accounted for -------------------------------------------------------
t2c() {
    echo "== T2c provenance: every file under the image's /etc/pacman.d accounted for"
    if ! have gpg || ! have gzip; then skip "T2c needs gpg and gzip"; return; fi
    local base="${WORK}/t2c" h fpr n=0 m path out rc host="${WORK}/t2c/host-mirrorlist"
    mkdir -p "${base}" && mkdir -m 700 "${base}/home"
    h="${base}/home"
    gpg --homedir "$h" --batch --passphrase '' --quick-gen-key 'test key <test@example.invalid>' default default never >/dev/null 2>&1
    fpr="$(gpg --homedir "$h" --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '/^fpr:/ { print $10; exit }')"
    [ -n "${fpr}" ] || { fail "T2c could not make a test key"; return; }
    cp /etc/pacman.d/mirrorlist "${host}"
    # A target root: a copy of the userland's local package database and of its /etc/pacman.d without gnupg, and a
    # stand-in package owning a hook under /etc/pacman.d, with its digest in its mtree
    newtarget() {
        n=$((n + 1))
        m="${base}/mnt${n}"
        mkdir -p "${m}/etc/pacman.d/hooks" "${m}/var/lib/pacman"
        cp -a /var/lib/pacman/local "${m}/var/lib/pacman/"
        find /etc/pacman.d -mindepth 1 -maxdepth 1 ! -name gnupg -exec cp -a {} "${m}/etc/pacman.d/" \;
        printf '[Trigger]\nType = Package\nOperation = Install\nTarget = t2c\n[Action]\nWhen = PostTransaction\nExec = /usr/bin/true\n' \
            > "${m}/etc/pacman.d/hooks/t2c.hook"
        local p="${m}/var/lib/pacman/local/t2c-stand-in-1-1"
        mkdir -p "$p"
        printf '%%NAME%%\nt2c-stand-in\n\n%%VERSION%%\n1-1\n\n' > "$p/desc"
        printf '%%FILES%%\netc/\netc/pacman.d/\netc/pacman.d/hooks/\netc/pacman.d/hooks/t2c.hook\n\n' > "$p/files"
        printf '#mtree\n/set type=file uid=0 gid=0 mode=644\n./etc/pacman.d/hooks/t2c.hook time=1.0 size=%s sha256digest=%s\n' \
            "$(stat -c %s "${m}/etc/pacman.d/hooks/t2c.hook")" "$(sha256sum < "${m}/etc/pacman.d/hooks/t2c.hook" | cut -d' ' -f1)" \
            | gzip -c > "$p/mtree"
    }
    run_check() { ( load_build "${base}/build${n}" "$m" && HOST_MIRRORLIST="${host}" && as_checked_run && check_target_keyring_absent ) 2>&1; }
    expect_fail() {
        local what="$1" path="$2"
        out="$(run_check)"; rc=$?
        printf '%s\n' "${out}" | grep -E 'ERROR|owned|package|mirror|read' | head -n 3 | sed 's/^/    /'
        # Failed by the provenance rule, naming the path (not only by the content scan's backstop)
        if [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -E 'owned by no installed package|not as its package installed it|cannot read the mtree' | grep -qF "${path}"; then
            pass "T2c ${what}: the check fails, naming ${path#"${m}"}"
        else
            fail "T2c ${what}: the check did not fail naming ${path#"${m}"} (rc=${rc})"
        fi
    }

    # Negative control: the userland's /etc/pacman.d (its mirror list the host's), the stand-in's hook
    newtarget
    out="$(run_check)"; rc=$?
    printf '%s\n' "${out}" | tail -n 2 | sed 's/^/    /'
    [ "$rc" = 0 ] && pass "T2c negative control: the userland's /etc/pacman.d and a package-owned hook with its digest pass" \
        || fail "T2c negative control: a clean /etc/pacman.d fails the check (rc=${rc})"

    local b64="${base}/b64" enc="${base}/enc"
    gpg --homedir "$h" --batch --pinentry-mode loopback --passphrase '' --export-secret-keys "${fpr}" 2>/dev/null | base64 > "${b64}"
    printf 'nothing to see\n' | gpg --homedir "$h" --batch --pinentry-mode loopback --passphrase 't2c' --symmetric --armor 2>/dev/null > "${enc}"
    [ -s "${b64}" ] && [ -s "${enc}" ] || { fail "T2c could not make the planted files"; return; }

    # Positive control: round 1's content scan (file_has_no_secret_key, kept as a backstop) passes the base64
    # export. The encrypted message it rejects only because gpg cannot list its packets without the passphrase.
    local pcm="${base}/pc"
    mkdir -p "${pcm}"
    if has_function file_has_no_secret_key; then
        if ( load_build "${base}/build-pc" "${base}/mnt-pc" && file_has_no_secret_key "${b64}" "${pcm}" ) >/dev/null 2>&1; then
            pass "T2c positive control: the content scan alone passes the base64 text of a binary secret-key export"
        else
            fail "T2c positive control: the content scan now rejects the base64 export (the control no longer shows the gap)"
        fi
        out="$( ( load_build "${base}/build-pc" "${base}/mnt-pc" && file_has_no_secret_key "${enc}" "${pcm}" ) 2>&1 )" \
            && echo "    the content scan alone passes the encrypted message" \
            || echo "    the content scan alone rejects the encrypted message: $(printf '%s\n' "${out}" | head -n 1 | sed 's/(.*)/(...)/')"
    else
        skip "T2c positive control: build.sh has no file_has_no_secret_key"
    fi

    newtarget; path="${m}/etc/pacman.d/mirrorlist.notes"; cp "${b64}" "${path}"
    expect_fail "a base64 text of a binary secret-key export, under an innocent name" "${path}"
    newtarget; path="${m}/etc/pacman.d/servers"; cp "${enc}" "${path}"
    expect_fail "an armored encrypted message" "${path}"
    newtarget; path="${m}/etc/pacman.d/hooks/t2c.hook"; sed -i 's/true/tru3/' "${path}"
    expect_fail "a package-owned file with one byte changed" "${path}"
    newtarget; path="${m}/etc/pacman.d/mirrorlist"; echo '#' >> "${path}"
    expect_fail "a mirror list differing from the host's" "${path}"
    newtarget; path="${m}/etc/pacman.d/empty"; : > "${path}"
    expect_fail "an unowned empty file" "${path}"
    newtarget; path="${m}/etc/pacman.d/hooks/t2c.hook"; echo 'not gzip' > "${m}/var/lib/pacman/local/t2c-stand-in-1-1/mtree"
    expect_fail "a file whose package's mtree cannot be read" "${path}"
    gpgconf --homedir "$h" --kill all >/dev/null 2>&1
}

# --- T2d: the build's and the host's secret keys, searched for over the whole image ---------------------------
t2d() {
    echo "== T2d the known keys, over the whole image"
    if ! have pacman-key || ! have gpg; then skip "T2d needs pacman-key and gpg"; return; fi
    if ! has_function prepare_known_key_search || ! has_function scan_target_known_keys; then
        fail "T2d build.sh has no prepare_known_key_search / scan_target_known_keys (no search for the build's keys)"
        return
    fi
    local base="${WORK}/t2d" b="${WORK}/t2d/build" hostg="${WORK}/t2d/host-gnupg" n=0 m path out rc w a exp
    mkdir -p "${base}"
    # A build keyring as setup_build_keyring makes it, offline (--init only), and a stand-in host keyring
    pacman-key --gpgdir "$b/gnupg" --init >/dev/null 2>&1
    pacman-key --gpgdir "${hostg}" --init >/dev/null 2>&1
    gpgconf --homedir "${hostg}" --kill all >/dev/null 2>&1
    out="$( ( load_build "$b" "${base}/unused" && HOST_GNUPG="${hostg}" && prepare_known_key_search ) 2>&1 )"; rc=$?
    printf '%s\n' "${out}" | sed 's/^/    /'
    [ "$rc" = 0 ] && [ -s "$b/known-keys/windows" ] && [ "$(stat -c %a "$b/known-keys")" = 700 ] \
        && pass "T2d the search is prepared under the build directory (mode 700), $(wc -l < "$b/known-keys/names") key files, $(wc -l < "$b/known-keys/windows") windows" \
        || { fail "T2d could not prepare the search (rc=${rc})"; return; }
    exp="${base}/export"
    ( umask 077; gpg --homedir "$b/gnupg" --batch --no-permission-warning --pinentry-mode loopback --passphrase '' --export-secret-keys > "${exp}" 2>/dev/null )
    gpgconf --homedir "$b/gnupg" --kill all >/dev/null 2>&1

    newtarget() {
        n=$((n + 1))
        m="${base}/mnt${n}"
        mkdir -p "${m}/usr/share/doc/t2d" "${m}/root" "${m}/etc"
        cp -a /usr/share/pacman/keyrings "${m}/usr/share/doc/t2d/"
        find /etc/pacman.d -mindepth 1 -maxdepth 1 ! -name gnupg -exec cp -a {} "${m}/etc/" \;
        # The build key's public export is not secret: the clean root carries it
        gpg --homedir "$b/gnupg" --batch --no-permission-warning --export > "${m}/usr/share/doc/t2d/build-public.gpg" 2>/dev/null
        gpg --homedir "$b/gnupg" --batch --no-permission-warning --armor --export > "${m}/usr/share/doc/t2d/build-public.asc" 2>/dev/null
    }
    run_scan() { ( load_build "$b" "$m" && HOST_GNUPG="${hostg}" && scan_target_known_keys ) 2>&1; }
    expect_fail() {
        local what="$1" path="$2"
        out="$(run_scan)"; rc=$?
        printf '%s\n' "${out}" | head -n 3 | sed "s|${m}||; s/^/    /"
        if [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -qF "${path}"; then
            pass "T2d ${what}: the search fails, naming ${path#"${m}"}"
        else
            fail "T2d ${what}: the search did not fail naming ${path#"${m}"} (rc=${rc})"
        fi
    }
    newtarget
    out="$(run_scan)"; rc=$?
    [ "$rc" = 0 ] && pass "T2d negative control: a clean root (the build key's public export included) passes" \
        || { printf '%s\n' "${out}" | head -n 3 | sed 's/^/    /'; fail "T2d negative control: a clean root fails (rc=${rc})"; }
    for w in 64 76; do
        for a in 1 2 3; do
            newtarget; path="${m}/usr/share/doc/t2d/notes-w${w}-p${a}.txt"
            { head -c "$a" /dev/zero | tr '\0' 'x'; cat "${exp}"; } | base64 -w "$w" > "${path}"
            expect_fail "the build key's export in base64, wrapped at ${w}, after a ${a}-byte prefix" "${path}"
        done
    done
    newtarget; path="${m}/usr/share/doc/t2d/blob"; cp "${exp}" "${path}"
    expect_fail "the build key's raw export" "${path}"
    newtarget; path="${m}/usr/share/doc/t2d/README.old"; cp "$(find "$b/gnupg/private-keys-v1.d" -type f -name '*.key' | head -n 1)" "${path}"
    expect_fail "the build key's key file, renamed" "${path}"
    newtarget; path="${m}/var/lib/hostkey"; mkdir -p "${m}/var/lib"; cp "$(find "${hostg}/private-keys-v1.d" -type f -name '*.key' | head -n 1)" "${path}"
    expect_fail "the host key's key file, renamed" "${path}"
    newtarget; path="${m}/root/.gnupg/private-keys-v1.d"; mkdir -p "${path}"
    expect_fail "a private-keys-v1.d directory under /root/.gnupg" "${path}"
    rm -f "${exp}"
}

# --- T2e: the host key's export, searched for as the build key's is ------------------------------------------
# A sorted listing of every entry under a directory: type, mode and path, then the sha256 of every regular file
dir_listing() {
    ( cd "$1" && find . -printf '%y %m %p\n' | LC_ALL=C sort && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum -- )
}

t2e() {
    echo "== T2e the host key's secret export, raw, base64 and armored, over the whole image"
    if ! have pacman-key || ! have gpg; then skip "T2e needs pacman-key and gpg"; return; fi
    if ! has_function prepare_known_key_search || ! has_function scan_target_known_keys; then
        fail "T2e build.sh has no prepare_known_key_search / scan_target_known_keys"
        return
    fi
    local base="${WORK}/t2e" b="${WORK}/t2e/build" hostg="${WORK}/t2e/host-gnupg" n=0 m path out rc w a
    local hx="${WORK}/t2e/host-x" before after
    mkdir -p "${base}" "${hx}"
    chmod 700 "${hx}"
    # A build keyring as setup_build_keyring makes it, offline, and a host keyring made with pacman-key --init
    pacman-key --gpgdir "$b/gnupg" --init >/dev/null 2>&1
    pacman-key --gpgdir "${hostg}" --init >/dev/null 2>&1
    gpgconf --homedir "$b/gnupg" --kill all >/dev/null 2>&1
    gpgconf --homedir "${hostg}" --kill all >/dev/null 2>&1
    before="$(dir_listing "${hostg}")"
    out="$( ( load_build "$b" "${base}/unused" && HOST_GNUPG="${hostg}" && prepare_known_key_search ) 2>&1 )"; rc=$?
    printf '%s\n' "${out}" | sed 's/^/    /'
    after="$(dir_listing "${hostg}")"
    [ "$rc" = 0 ] && [ -s "$b/known-keys/windows" ] \
        && pass "T2e the search is prepared with a host keyring: $(wc -l < "$b/known-keys/windows") windows" \
        || { fail "T2e could not prepare the search with a host keyring (rc=${rc})"; return; }
    if [ "${before}" = "${after}" ] && [ -z "$(find "${hostg}" -type s)" ]; then
        pass "T2e the host keyring is unchanged by the preparation ($(printf '%s\n' "${before}" | grep -c .) lines of type, mode and sha256 compared), no agent socket in it"
    else
        diff <(printf '%s\n' "${before}") <(printf '%s\n' "${after}") 2>/dev/null | head -n 5 | sed 's/^/    /'
        fail "T2e the preparation changed the host keyring, or left a socket in it"
    fi
    if [ -n "$(find "$b" -path '*known-keys*' -name '*gnupg*' 2>/dev/null)" ]; then
        fail "T2e the copy of the host keyring is still under the build directory after the preparation"
    else
        pass "T2e the copy of the host keyring is gone once its export is written"
    fi

    # The host key's exports to plant, made from a copy of the host keyring (the test writes nothing into it)
    cp -R "${hostg}/." "${hx}/"
    find "${hx}" -type s -delete
    ( umask 077
      gpg --homedir "${hx}" --batch --no-permission-warning --pinentry-mode loopback --passphrase '' --export-secret-keys > "${base}/hexp" 2>/dev/null
      gpg --homedir "${hx}" --batch --no-permission-warning --pinentry-mode loopback --passphrase '' --armor --export-secret-keys > "${base}/hexp.asc" 2>/dev/null )
    gpgconf --homedir "${hx}" --kill all >/dev/null 2>&1
    [ -s "${base}/hexp" ] && [ -s "${base}/hexp.asc" ] || { fail "T2e could not export the host key for the test"; return; }

    newtarget() {
        n=$((n + 1))
        m="${base}/mnt${n}"
        mkdir -p "${m}/usr/share/doc/t2e" "${m}/etc"
        cp -a /usr/share/pacman/keyrings "${m}/usr/share/doc/t2e/"
        find /etc/pacman.d -mindepth 1 -maxdepth 1 ! -name gnupg -exec cp -a {} "${m}/etc/" \;
        # The public exports are not secret: the clean root carries the build key's and the host key's
        gpg --homedir "$b/gnupg" --batch --no-permission-warning --export > "${m}/usr/share/doc/t2e/build-public.gpg" 2>/dev/null
        gpg --homedir "${hx}" --batch --no-permission-warning --export > "${m}/usr/share/doc/t2e/host-public.gpg" 2>/dev/null
        gpg --homedir "${hx}" --batch --no-permission-warning --armor --export > "${m}/usr/share/doc/t2e/host-public.asc" 2>/dev/null
        gpgconf --homedir "${hx}" --kill all >/dev/null 2>&1
    }
    run_scan() { ( load_build "$b" "$m" && HOST_GNUPG="${hostg}" && scan_target_known_keys ) 2>&1; }
    expect_fail() {
        local what="$1" path="$2"
        out="$(run_scan)"; rc=$?
        printf '%s\n' "${out}" | head -n 2 | sed "s|${m}||; s/^/    /"
        if [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -qF "${path}"; then
            pass "T2e ${what}: the search fails, naming ${path#"${m}"}"
        else
            fail "T2e ${what}: the search did not fail naming ${path#"${m}"} (rc=${rc})"
        fi
    }
    newtarget
    out="$(run_scan)"; rc=$?
    [ "$rc" = 0 ] && pass "T2e negative control: a clean root with the host key's public export (binary and armored) passes" \
        || { printf '%s\n' "${out}" | head -n 3 | sed 's/^/    /'; fail "T2e negative control: a clean root fails (rc=${rc})"; }
    newtarget; path="${m}/usr/share/doc/t2e/blob"; cp "${base}/hexp" "${path}"
    expect_fail "the host key's raw export, under an unrelated name" "${path}"
    for w in 64 76; do
        for a in 1 2 3; do
            newtarget; path="${m}/usr/share/doc/t2e/notes-w${w}-p${a}.txt"
            { head -c "$a" /dev/zero | tr '\0' 'x'; cat "${base}/hexp"; } | base64 -w "$w" > "${path}"
            expect_fail "the host key's export in base64, wrapped at ${w}, after a ${a}-byte prefix" "${path}"
        done
    done
    newtarget; path="${m}/usr/share/doc/t2e/notes.asc"; cp "${base}/hexp.asc" "${path}"
    expect_fail "the host key's export, ASCII-armored" "${path}"

    # The build directory after remove_build_keyring: nothing of the export or the copy
    ( load_build "$b" "${base}/unused" && remove_build_keyring ) >/dev/null 2>&1
    if [ ! -e "$b/known-keys" ] && [ -z "$(find "$b" -mindepth 1 2>/dev/null)" ]; then
        pass "T2e after remove_build_keyring nothing of the exports or the copy is under the build directory"
    else
        fail "T2e after remove_build_keyring the build directory holds: $(find "$b" -mindepth 1 -printf '%P ' 2>/dev/null)"
    fi

    # No host keyring: the preparation says so and passes. Positive control: the host key's raw export then passes
    # the search (only the host export's own windows find it)
    local b2="${base}/build-nohost"
    pacman-key --gpgdir "${b2}/gnupg" --init >/dev/null 2>&1
    gpgconf --homedir "${b2}/gnupg" --kill all >/dev/null 2>&1
    out="$( ( load_build "${b2}" "${base}/unused" && HOST_GNUPG="${base}/no-host-keyring" && prepare_known_key_search ) 2>&1 )"; rc=$?
    printf '%s\n' "${out}" | sed 's/^/    /'
    [ "$rc" = 0 ] && printf '%s\n' "${out}" | grep -qi 'host has no keyring' \
        && pass "T2e no host keyring: the preparation says so and passes" || fail "T2e no host keyring: rc=${rc}, or nothing said"
    newtarget; path="${m}/usr/share/doc/t2e/blob"; cp "${base}/hexp" "${path}"
    out="$( ( load_build "${b2}" "$m" && HOST_GNUPG="${base}/no-host-keyring" && scan_target_known_keys ) 2>&1 )"; rc=$?
    [ "$rc" = 0 ] && pass "T2e positive control: without the host keyring's export in the search, its raw export passes" \
        || fail "T2e positive control: the host key's raw export was found without the host keyring (rc=${rc})"

    # A host keyring with a secret key file but nothing to export: the preparation fails, naming why
    local b3="${base}/build-badhost" h3="${base}/host-bad"
    pacman-key --gpgdir "${b3}/gnupg" --init >/dev/null 2>&1
    gpgconf --homedir "${b3}/gnupg" --kill all >/dev/null 2>&1
    mkdir -p "${h3}/private-keys-v1.d"; chmod 700 "${h3}"
    echo "not a key" > "${h3}/private-keys-v1.d/0000000000000000000000000000000000000000.key"
    out="$( ( load_build "${b3}" "${base}/unused" && HOST_GNUPG="${h3}" && cleanup() { :; } && prepare_known_key_search ) 2>&1 )"; rc=$?
    printf '%s\n' "${out}" | grep -i 'host' | head -n 2 | sed 's/^/    /'
    [ "$rc" -ne 0 ] && printf '%s\n' "${out}" | grep -qi "host" \
        && pass "T2e a host keyring with a key file but no exportable secret key: the preparation fails, naming why" \
        || fail "T2e a host keyring with a key file but no exportable secret key: rc=${rc}"
    rm -f "${base}/hexp" "${base}/hexp.asc"
}

# --- T5c: the build keyring is kept outside the image (construction) ------------------------------------------
# Static: no gpg, gpgconf or pacman-key call in build.sh (outside the first-boot unit's text) names a home under
# MOUNT_DIR, directly or through a variable set from it, except in remove_target_keyring. Prints each offender.
t5c_static() {
    awk '
        /<< *'\''[A-Z_]+'\''/ { match($0, /<< *'\''[A-Z_]+'\''/); tag = substr($0, RSTART, RLENGTH); gsub(/[<'\'' ]/, "", tag); inhd = 1; next }
        inhd { if ($0 == tag) inhd = 0; next }
        /^[a-z_]+\(\) *\{/ { fn = $1; sub(/\(\).*/, "", fn); delete mv; next }
        {
            line = $0
            if (match(line, /[A-Za-z_]+="?\$\{MOUNT_DIR\}/)) { v = substr(line, RSTART, RLENGTH); sub(/=.*/, "", v); mv[v] = 1 }
            if (line ~ /^[[:space:]]*#/) next
            if (line !~ /(^|[^A-Za-z_-])(gpg|gpgconf|pacman-key)[[:space:]]/) next
            if (line !~ /--(homedir|gpgdir)/) next
            bad = (line ~ /MOUNT_DIR/)
            for (v in mv) if (index(line, "${" v "}") || index(line, "$" v " ")) bad = 1
            if (bad && fn != "remove_target_keyring") print FILENAME ":" NR ": " fn ": " line
        }' "$1"
}

t5c() {
    echo "== T5c construction: the build keyring outside the image"
    local out rc mutant="${WORK}/t5c/build-gpg-in-target.sh"
    mkdir -p "${WORK}/t5c"
    out="$(t5c_static "${BUILD_SH}")"
    [ -z "${out}" ] && pass "T5c static: no gpg, gpgconf or pacman-key call names a home under MOUNT_DIR (but the keyring removal)" \
        || { printf '%s\n' "${out}" | sed 's/^/    /'; fail "T5c static: a gpg call names a home under MOUNT_DIR"; }
    awk '{ print } /^configure_cloud_init\(\) \{/ { print "    gpg --homedir \"${MOUNT_DIR}/root/.gnupg\" --list-keys" }' "${BUILD_SH}" > "${mutant}"
    out="$(t5c_static "${mutant}")"
    [ -n "${out}" ] && pass "T5c static positive control: a copy with a gpg --homedir \"\${MOUNT_DIR}/...\" call fails: ${out##*: }" \
        || fail "T5c static positive control: the added call was not found"
    if ! has_function check_build_keys_outside_target; then
        fail "T5c build.sh has no check_build_keys_outside_target (BUILD_DIR inside MOUNT_DIR is not refused)"
        return
    fi
    local m="${WORK}/t5c/mnt" b
    mkdir -p "$m"
    t5c_run() {
        local b="$1"
        mkdir -p "$b"
        mkdir -p "$b/gnupg"
        printf '[options]\nGPGDir = %s/gnupg\n' "$b" > "$b/pacman.conf"
        ( load_build "$b" "$m" && PACMAN_CONF="$b/pacman.conf" && check_build_keys_outside_target && echo "went on" ) 2>&1
    }
    out="$(t5c_run "${WORK}/t5c/build")"; rc=$?
    [ "$rc" = 0 ] && printf '%s\n' "${out}" | grep -q 'went on' \
        && pass "T5c BUILD_DIR outside MOUNT_DIR: the build goes on" || { printf '%s\n' "${out}" | sed 's/^/    /'; fail "T5c BUILD_DIR outside MOUNT_DIR refused (rc=${rc})"; }
    out="$(t5c_run "${m}/tmp/build")"; rc=$?
    printf '%s\n' "${out}" | grep ERROR | sed 's/^/    /'
    [ "$rc" -ne 0 ] && ! printf '%s\n' "${out}" | grep -q 'went on' && printf '%s\n' "${out}" | grep -q 'ERROR.*mount point' \
        && pass "T5c BUILD_DIR inside MOUNT_DIR: the build fails (before pacstrap, by T3b's order)" \
        || fail "T5c BUILD_DIR inside MOUNT_DIR: not refused (rc=${rc})"
}

# --- T4c: a failed build fails closed on its raw image ---------------------------------------------------------
# One case in a subshell, set -e as build.sh runs: a build directory with a build keyring and an unverified raw
# image (or a verified one with VERIFIED=1), the target not mounted. Stubs: RM_RAW_FAIL and TRUNC_FAIL make
# removing and truncating the raw image fail; FAIL_CMD names one of sync, umount, losetup to fail. VIA makes the
# case end through error (error), through the EXIT trap after success (exit0), or by calling cleanup (direct).
t4c_case() {
    local name="$1" b="${WORK}/t4c/$1/build" m="${WORK}/t4c/$1/mnt"
    mkdir -p "$b" "${m}/etc/pacman.d"
    pacman-key --gpgdir "$b/gnupg" --init >/dev/null 2>&1 || { mkdir -p "$b/gnupg/private-keys-v1.d"; echo planted > "$b/gnupg/private-keys-v1.d/planted.key"; }
    gpgconf --homedir "$b/gnupg" --kill all >/dev/null 2>&1
    echo "[options]" > "$b/pacman.conf"
    # shellcheck disable=SC2030 # this case's own subshell
    (
        load_build "$b" "$m" || exit 97
        RAW_IMAGE="$b/test-image.unverified.raw"
        [ "${VERIFIED:-0}" = 1 ] && { RAW_IMAGE="$b/test-image.raw"; TARGET_KEYRING_VERIFIED=1; }
        head -c 4096 /dev/urandom > "${RAW_IMAGE}"
        LOOP_DEV=/dev/loop-test
        mountpoint() { return 1; }
        fuser() { :; }
        sleep() { :; }
        sync() { [ "${FAIL_CMD:-}" = sync ] && { echo "sync: (test) failed" >&2; return 1; }; return 0; }
        umount() { [ "${FAIL_CMD:-}" = umount ] && { echo "umount: (test) failed" >&2; return 1; }; return 0; }
        losetup() { [ "${FAIL_CMD:-}" = losetup ] && { echo "losetup: (test) failed" >&2; return 1; }; return 0; }
        rm() { [ "${RM_RAW_FAIL:-0}" = 1 ] && case " $* " in *".raw "*) echo "rm: (test) cannot remove" >&2; return 1 ;; esac; command rm "$@"; }
        truncate() { [ "${TRUNC_FAIL:-0}" = 1 ] && { echo "truncate: (test) cannot truncate" >&2; return 1; }; command truncate "$@"; }
        set -e
        trap cleanup EXIT
        case "${VIA:-direct}" in
            error) error "a step failed (test)" ;;
            exit0) echo "the build went on"; exit 0 ;;
            *) cleanup; echo "cleanup returned $?" ;;
        esac
    ) 2>&1
    echo "subshell exit $?"
}

t4c() {
    echo "== T4c a failed build fails closed on its raw image"
    if ! has_function cleanup; then fail "T4c build.sh has no cleanup"; return; fi
    local out b c
    gone() { [ ! -e "$b/gnupg" ] && [ ! -e "$b/pacman.conf" ]; }

    # (a) unverified, rm fails: emptied
    b="${WORK}/t4c/a/build"
    out="$(RM_RAW_FAIL=1 t4c_case a)"; printf '%s\n' "${out}" | sed 's/^/  (a) /'
    [ -f "$b/test-image.unverified.raw" ] && [ ! -s "$b/test-image.unverified.raw" ] && gone \
        && pass "T4c (a) unverified, rm fails: the raw image is truncated to zero bytes" \
        || fail "T4c (a) unverified, rm fails: raw image $(stat -c %s "$b/test-image.unverified.raw" 2>/dev/null || echo absent) bytes"

    # (b) unverified, rm and truncation fail: a loud line naming it, a non-zero exit (directly and from EXIT)
    for c in error exit0; do
        b="${WORK}/t4c/b-${c}/build"
        out="$(RM_RAW_FAIL=1 TRUNC_FAIL=1 VIA="$c" t4c_case "b-${c}")"; printf '%s\n' "${out}" | sed "s/^/  (b ${c}) /"
        if printf '%s\n' "${out}" | grep -qF "unverified image left: $b/test-image.unverified.raw" \
            && ! printf '%s\n' "${out}" | grep -q '^subshell exit 0$' && gone; then
            pass "T4c (b) unverified, rm and truncation fail, via ${c}: the loud line names it and the exit status is non-zero"
        else
            fail "T4c (b) unverified, rm and truncation fail, via ${c}: no loud line, or exit status 0"
        fi
    done

    # (c) sync, umount or losetup fails: cleanup still removes the build keyring and the unverified raw image
    for c in sync umount losetup; do
        b="${WORK}/t4c/c-${c}/build"
        out="$(FAIL_CMD="$c" t4c_case "c-${c}")"; printf '%s\n' "${out}" | sed "s/^/  (c ${c}) /"
        if gone && [ ! -e "$b/test-image.unverified.raw" ] && printf '%s\n' "${out}" | grep -q '^cleanup returned 0$'; then
            pass "T4c (c) ${c} fails: cleanup goes on, removes the build keyring, decides on the raw image (removed)"
        else
            fail "T4c (c) ${c} fails: cleanup stopped early, or left the build keyring or the raw image"
        fi
    done

    # (d) checked in this run (verified name and flag), then a later failure: kept under the verified name
    b="${WORK}/t4c/d/build"
    out="$(VERIFIED=1 VIA=error t4c_case d)"; printf '%s\n' "${out}" | sed 's/^/  (d) /'
    [ -s "$b/test-image.raw" ] && gone && printf '%s\n' "${out}" | grep -q '^subshell exit 1$' \
        && pass "T4c (d) checked, then a later failure: the image is kept under the verified name, exit status 1" \
        || fail "T4c (d) checked, then a later failure: the verified image was not kept"

    # (e) a failure before the check: the raw image carries the unverified name from its creation
    b="${WORK}/t4c/e/build"; mkdir -p "$b"
    # shellcheck disable=SC2031 # RAW_IMAGE here is the one setup_loop sets in this same subshell
    out="$( ( load_build "$b" "${WORK}/t4c/e/mnt" && IMAGE_SIZE=1M && losetup() { echo /dev/loop-test; } && setup_loop >/dev/null && echo "RAW=${RAW_IMAGE}" ) 2>&1 )"
    if printf '%s\n' "${out}" | grep -qx "RAW=$b/test-image.unverified.raw" && [ -f "$b/test-image.unverified.raw" ] && [ ! -e "$b/test-image.raw" ]; then
        pass "T4c (e) setup_loop creates the raw image as test-image.unverified.raw"
    else
        fail "T4c (e) setup_loop's raw image: ${out}"
    fi
    out="$(RM_RAW_FAIL=1 TRUNC_FAIL=1 VIA=error t4c_case e2)"
    b="${WORK}/t4c/e2/build"
    [ -e "$b/test-image.unverified.raw" ] && [ ! -e "$b/test-image.raw" ] \
        && pass "T4c (e) a failure before the check, nothing removable: what is left is named .unverified.raw" \
        || fail "T4c (e) a failure before the check left: $(find "$b" -mindepth 1 -maxdepth 1 -printf '%f ' 2>/dev/null)"

    # (f) finalize_image with the flag unset refuses, and converts nothing
    b="${WORK}/t4c/f/build"; mkdir -p "$b"
    out="$( ( load_build "$b" "${WORK}/t4c/f/mnt" && RAW_IMAGE="$b/test-image.raw" && echo raw > "$b/test-image.raw" \
        && cleanup() { :; } && qemu-img() { echo "CONVERTED"; } && fuser() { :; } && umount() { :; } && losetup() { :; } && sleep() { :; } && sync() { :; } \
        && LOOP_DEV=/dev/loop-test && finalize_image ) 2>&1 )"; c=$?
    printf '%s\n' "${out}" | grep -E 'ERROR|CONVERTED' | sed 's/^/  (f) /'
    [ "$c" -ne 0 ] && ! printf '%s\n' "${out}" | grep -q CONVERTED && printf '%s\n' "${out}" | grep -q 'ERROR.*Refusing' \
        && pass "T4c (f) finalize_image with the flag unset refuses and converts nothing" \
        || fail "T4c (f) finalize_image with the flag unset did not refuse (rc=${c})"

    # (g) INT during a step: cleanup runs, the exit status is non-zero, no later step runs
    local rec="${WORK}/t4c/g.rec"
    : > "${rec}"
    (
        # shellcheck source=/dev/null
        source "${LOAD}" || exit 97
        set +u
        export T4C_REC="${rec}"
        for fn in ${T3B_STEPS} cleanup; do eval "${fn}() { echo ${fn} >> \"\${T4C_REC}\"; }"; done
        create_partitions() { echo create_partitions >> "${T4C_REC}"; kill -INT "${BASHPID}"; }
        cmds="$(sed -n 's/^[[:space:]]*for cmd in \(.*\); do$/\1/p' "${LOAD}" | head -n 1)"
        for fn in ${cmds}; do eval "${fn}() { :; }"; done
        log() { :; }
        main
        echo "main returned $?" >> "${T4C_REC}"
    ) >/dev/null 2>&1
    c=$?
    echo "  (g) recorded: $(tr '\n' ' ' < "${rec}") exit ${c}"
    if [ "$c" -ne 0 ] && grep -qx cleanup "${rec}" && ! grep -qx format_filesystems "${rec}" && ! grep -q '^main returned' "${rec}"; then
        pass "T4c (g) INT during a step: cleanup runs, exit status ${c}, no later step runs"
    else
        fail "T4c (g) INT during a step: exit ${c}, later steps $(grep -qx format_filesystems "${rec}" && echo ran || echo 'did not run')"
    fi
}

# --- T4d: cleanup's own writes cannot end it -------------------------------------------------------------------
# One case, as t4c_case, set -e as build.sh runs, with build.sh's own handling of SIGPIPE for the run (main's
# trap lines on PIPE, if any, are applied here as main applies them before the first step). OUT: full (stdout on
# /dev/full), pipe (stdout a pipe whose reader has gone before the first write). ERR: file (stderr to a file),
# full, or pipe (stderr to the same gone pipe). RM_RAW_FAIL, TRUNC_FAIL as T4c. MOUNTED=1: the target is mounted,
# holds a keyring, and removing it is made to fail (cleanup's own remove-and-check runs, and fails). VIA: direct
# (cleanup called), or error. Leaves the subshell's exit status in <case>/status.
t4d_case() {
    local name="$1" d="${WORK}/t4d/$1" b="${WORK}/t4d/$1/build" m="${WORK}/t4d/$1/mnt" rc
    mkdir -p "$b" "${m}/etc/pacman.d"
    pacman-key --gpgdir "$b/gnupg" --init >/dev/null 2>&1 || { mkdir -p "$b/gnupg/private-keys-v1.d"; echo planted > "$b/gnupg/private-keys-v1.d/planted.key"; }
    gpgconf --homedir "$b/gnupg" --kill all >/dev/null 2>&1
    echo "[options]" > "$b/pacman.conf"
    if [ "${MOUNTED:-0}" = 1 ]; then
        pacman-key --gpgdir "${m}/etc/pacman.d/gnupg" --init >/dev/null 2>&1
        gpgconf --homedir "${m}/etc/pacman.d/gnupg" --kill all >/dev/null 2>&1
    fi
    head -c 4096 /dev/urandom > "$b/test-image.unverified.raw"
    t4d_inner() {
        (
            load_build "$b" "$m" || exit 97
            RAW_IMAGE="$b/test-image.unverified.raw"
            if [ "${MOUNTED:-0}" = 1 ] && declare -F prepare_known_key_search >/dev/null; then
                HOST_GNUPG="$b/no-host-keyring"
                prepare_known_key_search >/dev/null 2>&1
            fi
            LOOP_DEV=/dev/loop-test
            mountpoint() { [ "${MOUNTED:-0}" = 1 ]; }
            fuser() { :; }
            sleep() { :; }
            sync() { return 0; }
            umount() { return 0; }
            losetup() { return 0; }
            rm() {
                [ "${RM_RAW_FAIL:-0}" = 1 ] && case " $* " in *".raw "*) return 1 ;; esac
                [ "${MOUNTED:-0}" = 1 ] && case " $* " in *"/etc/pacman.d/gnupg"*) return 1 ;; esac
                command rm "$@"
            }
            truncate() { [ "${TRUNC_FAIL:-0}" = 1 ] && return 1; command truncate "$@"; }
            # main's handling of SIGPIPE, as main sets it before the first step
            eval "$(sed -n "/^main() {/,/^}/{/^[[:space:]]*trap [^ ]* PIPE\$/p}" "${LOAD}")"
            set -e
            trap cleanup EXIT
            # From here every write fails
            case "${OUT}" in
                full) exec >/dev/full ;;
                pipe) command sleep 1 ;;
            esac
            [ "${ERR}" = full ] && exec 2>/dev/full
            case "${VIA:-direct}" in
                error) error "a step failed (test)" ;;
                *) cleanup ;;
            esac
        )
    }
    case "${OUT}/${ERR}" in
        pipe/pipe) t4d_inner 2>&1 | true; rc="${PIPESTATUS[0]}" ;;
        pipe/*) t4d_inner 2>"${d}/stderr" | true; rc="${PIPESTATUS[0]}" ;;
        *) t4d_inner 2>"${d}/stderr"; rc=$? ;;
    esac
    echo "${rc}" > "${d}/status"
}

t4d() {
    echo "== T4d cleanup's own writes (stdout full, a closed pipe, stderr too) cannot end it"
    if ! has_function cleanup; then fail "T4d build.sh has no cleanup"; return; fi
    local b c o e r st raw keyring what
    for o in full/file pipe/file full/full pipe/pipe; do
        for r in works rmfails; do
            c="${o//\//-}-${r}"
            b="${WORK}/t4d/${c}/build"
            if [ "$r" = rmfails ]; then RM_RAW_FAIL=1 OUT="${o%/*}" ERR="${o#*/}" t4d_case "$c"; else RM_RAW_FAIL=0 OUT="${o%/*}" ERR="${o#*/}" t4d_case "$c"; fi
            st="$(cat "${WORK}/t4d/${c}/status")"
            raw="$(stat -c %s "$b/test-image.unverified.raw" 2>/dev/null || echo absent)"
            keyring="$([ -e "$b/gnupg" ] || [ -e "$b/pacman.conf" ] && echo left || echo gone)"
            what="stdout ${o%/*}, stderr ${o#*/}, rm ${r}"
            echo "  (${c}) exit ${st}, raw image ${raw}, build keyring ${keyring}"
            if [ "${keyring}" = gone ] && { [ "${raw}" = absent ] || [ "${raw}" = 0 ]; }; then
                pass "T4d ${what}: cleanup removes the build keyring and the raw image is $([ "${raw}" = absent ] && echo removed || echo emptied)"
            else
                fail "T4d ${what}: cleanup ended early: raw image ${raw} bytes, build keyring ${keyring}, exit ${st}"
            fi
        done
    done
    # Both writes fail, rm and truncation fail: the exit status is non-zero although the loud line is not written
    for o in full/full pipe/pipe; do
        for e in direct error; do
            c="${o//\//-}-nothing-${e}"
            b="${WORK}/t4d/${c}/build"
            RM_RAW_FAIL=1 TRUNC_FAIL=1 VIA="$e" OUT="${o%/*}" ERR="${o#*/}" t4d_case "$c"
            st="$(cat "${WORK}/t4d/${c}/status")"
            raw="$(stat -c %s "$b/test-image.unverified.raw" 2>/dev/null || echo absent)"
            keyring="$([ -e "$b/gnupg" ] || [ -e "$b/pacman.conf" ] && echo left || echo gone)"
            echo "  (${c}) exit ${st}, raw image ${raw}, build keyring ${keyring}"
            if [ "${st}" != 0 ] && [ "${keyring}" = gone ]; then
                pass "T4d stdout and stderr ${o%/*}, rm and truncation fail, via ${e}: build keyring removed, exit status ${st} (non-zero)"
            else
                fail "T4d stdout and stderr ${o%/*}, rm and truncation fail, via ${e}: exit ${st}, build keyring ${keyring}"
            fi
        done
    done
    # A write in a function cleanup calls: the target mounted, its keyring's removal made to fail, stdout failing
    for o in full/file pipe/file; do
        c="mounted-${o%/*}"
        b="${WORK}/t4d/${c}/build"
        MOUNTED=1 OUT="${o%/*}" ERR="${o#*/}" t4d_case "$c"
        st="$(cat "${WORK}/t4d/${c}/status")"
        raw="$(stat -c %s "$b/test-image.unverified.raw" 2>/dev/null || echo absent)"
        keyring="$([ -e "$b/gnupg" ] || [ -e "$b/pacman.conf" ] && echo left || echo gone)"
        echo "  (${c}) exit ${st}, raw image ${raw}, build keyring ${keyring}"
        if [ "${keyring}" = gone ] && [ "${raw}" = absent ] && [ ! -e "$b/test-image.raw" ]; then
            pass "T4d mounted, the target keyring's removal fails, stdout ${o%/*}: the image is not marked checked, and is removed"
        else
            fail "T4d mounted, the target keyring's removal fails, stdout ${o%/*}: raw image ${raw}, verified name $([ -e "$b/test-image.raw" ] && echo present || echo absent), build keyring ${keyring}"
        fi
    done
}

# --- T4e: secret key material a run could not delete is said, and the run fails --------------------------------
# One case, set -e as build.sh runs, with main's own traps, the target not mounted. The build directory holds a
# planted "gnupg" and "known-keys" (no real key; t4e_real uses real ones) and a raw image.
# IMAGE: checked (kept under its checked name), unchecked (removed, then the build directory), or finished (the build
#   goes through finalize_image, which removes the raw image, the keyring and the build directory by itself).
# VIA: error, errexit (a step fails under set -e), exit0 (the EXIT trap after success), direct (cleanup called), or
#   INT, TERM, HUP (the signal).
# FAULT, on the names in STUCK (known-keys, gnupg):
#   fail      deleting them fails and leaves them, also when the build directory is deleted around them;
#   lie       the same, but the delete reports success;
#   once      deleting them by name fails, deleting the whole build directory works;
#   complain  deleting them by name reports failure but deletes them;
#   signal    as Ctrl-C does, SIG reaches both the script and its running rm while known-keys is being deleted
#             (with STUCK_TOO=1 that delete also fails).
# ERR=closed: standard error is closed. Leaves stdout, stderr, status and calls (what cleanup released) in the case.
t4e_case() {
    local name="$1" d="${WORK}/t4e/$1" b="${WORK}/t4e/$1/build" m="${WORK}/t4e/$1/mnt"
    mkdir -p "$b/gnupg/private-keys-v1.d" "$b/known-keys/host-gnupg" "$m" "$d/output"
    echo planted > "$b/gnupg/private-keys-v1.d/planted.key"
    echo planted > "$b/known-keys/export"
    echo planted > "$b/known-keys/host-export"
    echo planted > "$b/known-keys/host-gnupg/planted"
    echo "[options]" > "$b/pacman.conf"
    : > "$d/calls"
    # shellcheck disable=SC2030 # this case's own subshell
    (
        exec > "$d/stdout" 2> "$d/stderr"
        load_build "$b" "$m" || exit 97
        OUTPUT_DIR="$d/output"
        RAW_IMAGE="$b/test-image.raw"
        [ "${IMAGE}" = unchecked ] && RAW_IMAGE="$b/test-image.unverified.raw"
        [ "${IMAGE}" = unchecked ] || TARGET_KEYRING_VERIFIED=1
        head -c 4096 /dev/urandom > "${RAW_IMAGE}"
        LOOP_DEV=/dev/loop-test
        mountpoint() { return 1; }
        fuser() { :; }
        sleep() { :; }
        sync() { :; }
        # A plain failure under set -e unwinds the functions before the EXIT trap runs: their locals, and the
        # redirections of their calls, are gone there. So the stubs use this global, and exec redirects.
        T4E_D="$d"
        umount() { echo "umount" >> "${T4E_D}/calls"; }
        losetup() { echo "losetup $1" >> "${T4E_D}/calls"; }
        qemu-img() { echo converted > "${!#}"; }
        rm() {
            local t="${!#}" n s hit="" keep=()
            for n in ${STUCK:-}; do
                [ "$t" = "${T4E_D}/build/$n" ] && hit=1
                [ "$t" = "${T4E_D}/build" ] && [ -e "${T4E_D}/build" ] && hit=1
                keep+=(! -name "$n")
            done
            if [ "${FAULT:-}" = signal ] && [ "$t" = "${T4E_D}/build/known-keys" ]; then
                s=0
                if [ "${STUCK_TOO:-0}" = 1 ]; then s=1; else bash -c 'kill "-$1" $$; shift; exec rm "$@"' _ "${SIG}" "$@" || s=$?; fi
                kill "-${SIG}" "${BASHPID}"
                return "$s"
            fi
            if [ "${FAULT:-}" = signal ] && [ "${STUCK_TOO:-0}" != 1 ]; then hit=""; fi
            if [ -z "${hit}" ] || [ -z "${FAULT:-}" ]; then command rm "$@"; return; fi
            case "${FAULT}" in
                complain) command rm "$@"; [ "$t" = "${T4E_D}/build" ] && return 0; echo "rm: (test) complains" >&2; return 1 ;;
                once) if [ "$t" = "${T4E_D}/build" ]; then command rm "$@"; return; fi ;;
                *) [ "$t" = "${T4E_D}/build" ] && find "${T4E_D}/build" -mindepth 1 -maxdepth 1 "${keep[@]}" -exec env rm -rf {} + ;;
            esac
            [ "${FAULT}" = lie ] && return 0
            echo "rm: (test) cannot remove" >&2
            return 1
        }
        set -euo pipefail
        eval "$(sed -n "/^main() {/,/^}/{/^[[:space:]]*trap /p}" "${LOAD}")"
        [ "${ERR:-}" = closed ] && exec 2>&-
        [ "${IMAGE}" = finished ] && finalize_image
        case "${VIA}" in
            error) error "a step failed (test)" ;;
            errexit) t4e_step() { false; }; t4e_step; echo "the build went on"; exit 0 ;;
            exit0) exit 0 ;;
            direct) cleanup ;;
            *) kill "-${VIA}" "${BASHPID}"; echo "the build went on"; exit 0 ;;
        esac
    )
    echo $? > "$d/status"
}

# Judge one case. WANT=left: every name in STUCK is still there, each named in an [ERROR] line on standard error
# (not asked with ERR=closed), and the exit status is not 0. WANT=clean: nothing is left, no such line, and the
# exit status is STATUS. Either way: the loop device detached, a checked image kept whole under its checked name,
# an unchecked one gone, a finished build's image there.
t4e_judge() {
    local name="$1" what="$2" d="${WORK}/t4e/$1" b="${WORK}/t4e/$1/build" st n why=()
    st="$(cat "$d/status")"
    if [ "${WANT}" = left ]; then
        [ "${st}" != 0 ] || why+=("exit status 0")
        for n in ${STUCK}; do
            [ -e "$b/$n" ] || why+=("(test) $n is gone, the case shows nothing")
            [ "${ERR:-}" = closed ] || grep '^\[ERROR\]' "$d/stderr" | grep -qF "$b/$n" || why+=("no error line names $n")
        done
    else
        [ "${st}" = "${STATUS}" ] || why+=("exit status ${st}, not ${STATUS}")
        for n in known-keys gnupg; do [ ! -e "$b/$n" ] || why+=("$n left"); done
        if grep -q '^\[ERROR\].*left' "$d/stderr"; then why+=("an error line says something is left"); fi
    fi
    grep -qx 'losetup -d' "$d/calls" || why+=("the loop device not detached")
    grep -qx umount "$d/calls" || why+=("the target not unmounted")
    case "${IMAGE}" in
        checked) [ "$(stat -c %s "$b/test-image.raw" 2>/dev/null)" = 4096 ] || why+=("the checked image not kept") ;;
        unchecked) [ -z "$(find "$b" -name '*.raw' 2>/dev/null)" ] || why+=("the unchecked image left") ;;
        *) [ -s "$d/output/test-image.qcow2" ] || why+=("no converted image") ;;
    esac
    if [ "${#why[@]}" -eq 0 ]; then
        pass "T4e ${what}: exit ${st}"
    else
        fail "T4e ${what}: $(printf '%s; ' "${why[@]}")exit ${st}"
    fi
}

t4e_run() {
    # A signal ignored when this shell started (under nohup, say) stays ignored: bash cannot undo it
    case "$(trap -p "${SIG:-${VIA}}" 2>/dev/null)" in "trap -- ''"*) skip "T4e $2: ${SIG:-${VIA}} is ignored here"; return ;; esac
    t4e_case "$1"
    t4e_judge "$@"
}

# Real keys and a delete that really fails: the search's material made by prepare_known_key_search from a build
# keyring and a host keyring, then held by a read-only mount; a checked image kept; the build ends well.
t4e_real() {
    local d="${WORK}/t4e/real" b="${WORK}/t4e/real/build" m="${WORK}/t4e/real/mnt" g st
    mkdir -p "$b" "$m"
    for g in "$b/gnupg" "$d/host/gnupg"; do
        mkdir -p "$(dirname "$g")"
        pacman-key --gpgdir "$g" --init >/dev/null 2>&1
        gpgconf --homedir "$g" --kill all >/dev/null 2>&1
    done
    ( load_build "$b" "$m" && HOST_GNUPG="$d/host/gnupg" && prepare_known_key_search ) >/dev/null 2>&1
    if [ ! -s "$b/known-keys/host-export" ]; then fail "T4e real keys: the host export could not be made"; return; fi
    if ! { mount --bind "$b/known-keys" "$b/known-keys" && mount -o remount,bind,ro "$b/known-keys"; } 2>/dev/null; then
        umount "$b/known-keys" 2>/dev/null
        skip "T4e real keys: no mount here"
        return
    fi
    echo raw > "$b/test-image.raw"
    # shellcheck disable=SC2030 # this case's own subshell
    (
        load_build "$b" "$m" || exit 97
        RAW_IMAGE="$b/test-image.raw"
        TARGET_KEYRING_VERIFIED=1
        umount() { :; }
        set -euo pipefail
        trap cleanup EXIT
        exit 0
    ) > "$d/stdout" 2> "$d/stderr"
    st=$?
    if [ "${st}" != 0 ] && [ -s "$b/known-keys/host-export" ] && [ -s "$b/test-image.raw" ] && [ ! -e "$b/gnupg" ] \
        && grep '^\[ERROR\]' "$d/stderr" | grep -qF "$b/known-keys"; then
        pass "T4e real keys, a read-only mount holds the host key's export, checked image kept, the build ends well: said, exit ${st}"
    else
        fail "T4e real keys, a read-only mount holds the host key's export: export $([ -s "$b/known-keys/host-export" ] && echo left || echo gone), $(grep -c '^\[ERROR\]' "$d/stderr") error lines, exit ${st}"
    fi
    umount "$b/known-keys"
    rm -rf "$b" "$d/host"
}

t4e() {
    echo "== T4e secret key material that could not be deleted is said, and the run fails"
    if ! has_function cleanup; then fail "T4e build.sh has no cleanup"; return; fi
    local i v f s c
    # bash reports a case killed by HUP on its own standard error: dropped, a case's output is in its files
    exec 8>&2 2>/dev/null
    # What is left, on every way out
    for i in checked unchecked; do
        for v in error errexit exit0 direct INT TERM HUP; do
            for f in "known-keys fail" "gnupg fail" "known-keys lie"; do
                s="${f% *}"
                WANT=left IMAGE=$i VIA=$v STUCK="$s" FAULT="${f#* }" t4e_run "${i}-${v}-${s}-${f#* }" "${s}: the delete ${f#* }s, ${i} image, via ${v}"
            done
        done
    done
    for f in "known-keys fail" "gnupg fail" "known-keys lie" "gnupg lie"; do
        s="${f% *}"
        WANT=left IMAGE=finished VIA=exit0 STUCK="$s" FAULT="${f#* }" t4e_run "finished-${s}-${f#* }" "${s}: the delete ${f#* }s, at the end of a build that worked"
    done
    WANT=left IMAGE=checked VIA=exit0 STUCK="known-keys gnupg" FAULT=fail t4e_run both "both deletes fail, checked image: both named"
    t4e_real
    # Standard error closed: nothing can be said, the exit status still tells
    for i in checked unchecked finished; do
        WANT=left IMAGE=$i VIA=exit0 STUCK=known-keys FAULT=fail ERR=closed t4e_run "closed-$i" "stderr closed, known-keys: the delete fails, ${i} image"
    done
    WANT=left IMAGE=checked VIA=INT STUCK=gnupg FAULT=fail ERR=closed t4e_run closed-INT "stderr closed, gnupg: the delete fails, checked image, via INT"
    # The delete's own answer does not decide: one that works later, or complains and leaves nothing
    WANT=clean STATUS=0 IMAGE=unchecked VIA=exit0 STUCK="known-keys gnupg" FAULT=once t4e_run once "deleted only with the whole build directory: nothing left, nothing said"
    for i in checked finished; do
        WANT=clean STATUS=0 IMAGE=$i VIA=exit0 STUCK="known-keys gnupg" FAULT=complain t4e_run "complain-$i" "the deletes complain but leave nothing, ${i} image: nothing said"
    done
    # A signal while cleanup deletes: cleanup finishes, or says what is left
    for s in INT TERM HUP; do
        WANT=clean STATUS=0 IMAGE=unchecked VIA=exit0 FAULT=signal SIG=$s t4e_run "during-$s" "${s} while known-keys is being deleted, unchecked image: cleanup finishes"
    done
    WANT=clean STATUS=1 IMAGE=checked VIA=error FAULT=signal SIG=INT t4e_run during-error "INT while known-keys is being deleted, checked image, via error: cleanup finishes"
    WANT=left IMAGE=checked VIA=INT STUCK=known-keys FAULT=signal SIG=INT STUCK_TOO=1 t4e_run during-stuck "a second INT while known-keys is being deleted, and the delete fails"
    # Negative control: an ordinary cleanup says nothing new and exits as before
    for i in checked unchecked; do
        for c in error:1 errexit:1 exit0:0 direct:0 INT:130 TERM:143 HUP:129; do
            WANT=clean STATUS=${c#*:} IMAGE=$i VIA=${c%:*} t4e_run "control-${i}-${c%:*}" "control: the deletes work, ${i} image, via ${c%:*}"
        done
    done
    WANT=clean STATUS=0 IMAGE=finished VIA=exit0 t4e_run control-finished "control: the deletes work, at the end of a build that worked"
    exec 2>&8 8>&-
}

t1
t1b
t1c
t1d
t1e
t2
t2b
t2c
t2d
t2e
t3
t3b
t4
t4b
t4c
t4d
t4e
t5
t5c
echo "== ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
[ "${FAIL}" -eq 0 ]
