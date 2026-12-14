#!/bin/bash
# Tests for build.sh: the image ships no pacman keyring and makes its own at first boot (T1, T2), the build's
# signature policy (T3), the build keyring removed when a build fails (T4), and the script as a whole (T5).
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
# another bash on purpose (SC2016); BUILD_DIR, MOUNT_DIR and RAW_IMAGE are read by build.sh's functions (SC2034).
# shellcheck disable=SC2015,SC2016,SC2034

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

# Run the unit's ExecStartPre= and ExecStart= commands, in that order, against a root directory: each
# /etc/pacman.d path in them is moved under the root. Fails at the first command that fails, as systemd does.
run_unit_commands() {
    local root="$1" unit="$2" line cmd
    for key in ExecStartPre ExecStart; do
        while IFS= read -r line; do
            cmd="${line#"${key}"=}"
            cmd="${cmd//\/etc\/pacman.d/${root}/etc/pacman.d}"
            echo "  run: ${cmd}"
            bash -c "${cmd}" 2>&1 | sed 's/^/    /'
            [ "${PIPESTATUS[0]}" -eq 0 ] || { echo "  failed: ${cmd}"; return 1; }
        done < <(grep "^${key}=" "${unit}")
    done
}
export -f run_unit_commands

# The unit's own condition, read from it: true when the unit would run on that root
unit_would_run() {
    local root="$1" unit="$2" path
    path="$(sed -n 's/^ConditionPathExists=!//p' "${unit}")"
    [ -n "${path}" ] || return 2
    [ ! -e "${root}${path}" ] && [ ! -L "${root}${path}" ]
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
    [ "$(sed -n 's/^ConditionPathExists=!//p' "${unit}")" = "/etc/pacman.d/gnupg" ] \
        && pass "T1 runs only when /etc/pacman.d/gnupg does not exist" || fail "T1 no ConditionPathExists=!/etc/pacman.d/gnupg"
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
            cp "${unit}" "${vd}/${UNIT_NAME}"
            if systemd-analyze verify --man=no "${vd}/${UNIT_NAME}" >"${vd}/unit.out" 2>&1 && [ ! -s "${vd}/unit.out" ]; then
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
    [ -f "$b/test-image.raw" ] && pass "T4 raw image kept" || fail "T4 raw image removed"
    gpgconf --homedir "$b/gnupg" --kill all >/dev/null 2>&1
    rm -rf "$b"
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
t2
t3
t4
t5
echo "== ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
[ "${FAIL}" -eq 0 ]
