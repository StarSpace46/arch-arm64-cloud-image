#!/bin/bash
# Tests for build.sh: the image ships no pacman keyring and makes its own at first boot (T1, T2), the build's
# signature policy (T3), the build keyring removed when a build fails (T4), and the script as a whole (T5).
# Further: the keyring's consumers wait for it (T1b), a first boot that did not finish is tried again and a
# complete keyring is never replaced (T1c), the secret-key check reads file contents (T2b), the build's own order
# of steps (T3b), and what a failed build keeps (T4b). T6, the unit and its consumers under a booting systemd, is
# tests/first-boot-keyring-boot.sh, run from the host that runs the containers.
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
    mkdir -p "${BUILD_DIR}"
}
export -f load_build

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
    grep -q '^ExecStart=.*pacman-key .*--init' "${unit}" && pass "T1 runs pacman-key --init" || fail "T1 no pacman-key --init"
    if grep -q '^ExecStart=.*pacman-key .*--populate *$' "${unit}"; then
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

    # A keyring left by --init alone (--populate never ran): as an empty one
    newroot initonly || { fail "T1c could not write the unit"; return; }
    pacman-key --gpgdir "${r}/etc/pacman.d/gnupg" --init >/dev/null 2>&1
    gpgconf --homedir "${r}/etc/pacman.d/gnupg" --kill all >/dev/null 2>&1
    fpr="$(master_fpr "${r}/etc/pacman.d/gnupg")"
    unit_would_run "$r" "$unit" && pass "T1c --init only: the unit would run" || fail "T1c --init only: the unit would be skipped"
    run_unit_commands "$r" "$unit" >"${base}/initonly.out" 2>&1; rc=$?
    fpr2="$(master_fpr "${r}/etc/pacman.d/gnupg")"
    if [ "$rc" = 0 ] && [ -n "${fpr2}" ] && [ "${fpr2}" != "${fpr}" ] && compgen -G "${r}/etc/pacman.d/gnupg.incomplete-*" >/dev/null \
        && check_populated "${r}/etc/pacman.d/gnupg" >/dev/null; then
        pass "T1c --init only: moved aside, a new populated keyring made"
    else
        tail -n 8 "${base}/initonly.out" | sed 's/^/  /'
        fail "T1c --init only: rc=${rc}, not replaced by a populated keyring"
    fi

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
    out="$( ( load_build "${WORK}/t2/build" "$m" && remove_target_keyring && check_target_keyring_absent ) 2>&1 )"
    rc=$?
    printf '%s\n' "${out}" | sed 's/^/  /'
    [ "$rc" = 0 ] && [ ! -e "${m}/etc/pacman.d/gnupg" ] \
        && pass "T2 removal and check: no keyring left, check passes" || fail "T2 removal and check: rc=${rc}"

    # Positive control: the check alone, with the keyring still there, fails the build naming it
    gpgconf --homedir "${m}/etc/pacman.d/gnupg" --kill all >/dev/null 2>&1
    plant
    out="$( ( load_build "${WORK}/t2/build" "$m" && check_target_keyring_absent ) 2>&1 )"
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
    out="$( ( load_build "${WORK}/t2/build" "$m" && check_target_keyring_absent ) 2>&1 )"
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
    run_check() { ( load_build "${base}/build${n}" "$m" && check_target_keyring_absent ) 2>&1; }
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
            load_build "$2" "$3" && check_target_keyring_absent' _ "${path}" "${base}/build${n}" "$m" 2>&1)"; rc=$?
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
    echo raw > "$b/test-image.raw"
    if [ "${PLANT:-1}" = 1 ]; then
        pacman-key --gpgdir "${m}/etc/pacman.d/gnupg" --init >/dev/null 2>&1
        gpgconf --homedir "${m}/etc/pacman.d/gnupg" --kill all >/dev/null 2>&1
    fi
    (
        load_build "$b" "$m" || exit 97
        RAW_IMAGE="$b/test-image.raw"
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
    if [ ! -e "$b/test-image.raw" ] && says_why; then
        pass "T4b (b) mounted, removal fails: raw image removed, the log says why"
    else
        fail "T4b (b) mounted, removal fails: raw image $([ -e "$b/test-image.raw" ] && echo kept || echo 'removed without a reason logged')"
    fi
    common "(b)"

    # (c) not mounted, never verified: the raw image is removed
    b="${WORK}/t4b/c/build"; m="${WORK}/t4b/c/mnt"
    out="$(MOUNTED=0 t4b_case c)"; printf '%s\n' "${out}" | sed 's/^/  (c) /'
    if [ ! -e "$b/test-image.raw" ] && says_why; then
        pass "T4b (c) not mounted, never checked: raw image removed, the log says why"
    else
        fail "T4b (c) not mounted, never checked: raw image $([ -e "$b/test-image.raw" ] && echo kept || echo 'removed without a reason logged')"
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
T3B_STEPS="setup_build_keyring create_image setup_loop create_partitions format_filesystems mount_filesystems install_base_system configure_system setup_first_boot_keyring install_bootloader configure_cloud_init optimize_image remove_target_keyring check_target_keyring_absent finalize_image"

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
            "trap "*) [ -n "${at[trap]:-}" ] || at[trap]=$i; case " $s " in *" cleanup "*EXIT*) at[trap_ok]=1 ;; esac ;;
            cmd:*) at["${s%% *}"]=$i ;;
            *) [ -n "${at[$s]:-}" ] && at["dup_$s"]=1; at[$s]=$i ;;
        esac
    done < "${rec}"
    for s in ${T3B_STEPS}; do
        [ -n "${at[$s]:-}" ] || { echo "main never calls ${s}"; bad=1; }
    done
    [ -n "${at[trap_ok]:-}" ] || { echo "main sets no EXIT trap calling cleanup"; bad=1; }
    [ -n "${at[trap]:-}" ] && [ -n "${at[setup_build_keyring]:-}" ] && [ "${at[trap]}" -lt "${at[setup_build_keyring]}" ] \
        || { echo "the trap is not set before the first step"; bad=1; }
    order() {
        [ -n "${at[$1]:-}" ] && [ -n "${at[$2]:-}" ] || return 0
        [ "${at[$1]}" -lt "${at[$2]}" ] || { echo "${1} does not come before ${2}"; bad=1; }
    }
    order install_base_system setup_first_boot_keyring
    order optimize_image remove_target_keyring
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
        pass "T3b main: every step, in order; the trap first; nothing runs pacman in the target after optimize_image"
    else
        printf '%s\n' "${out}" | sed 's/^/    /'
        fail "T3b main: the recorded order is wrong"
    fi
    # Positive controls: each call removed from main makes the test fail, naming the call
    for call in setup_first_boot_keyring remove_target_keyring check_target_keyring_absent; do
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

t1
t1b
t1c
t2
t2b
t3
t3b
t4
t4b
t5
echo "== ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
[ "${FAIL}" -eq 0 ]
