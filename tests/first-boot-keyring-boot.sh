#!/bin/bash
# T6: the first-boot keyring unit and the units that need it, under a booting systemd.
#
# Run on a host with docker, by a user that can start privileged containers:
#   bash tests/first-boot-keyring-boot.sh [ARCH_LINUX_USERLAND_IMAGE]
# The image is an Arch Linux userland with systemd (default: archlinux:base). systemd runs as PID 1 in a
# privileged container, on a cgroup2 hierarchy mounted for it. The unit, its helper and the drop-ins are written by
# build.sh's own write_keyring_init_unit; the units that need the keyring, and sshd, are stubs with the real names
# that record that they ran. One container is booted three times:
#   boot 1: --populate made to fail (no keyrings under /usr/share/pacman/keyrings): the unit fails, the units that
#           need the keyring do not start, sshd does, and no keyring is put in place;
#   boot 2: the keyrings back: the unit runs, then the units that need it;
#   boot 3: the keyring complete: the unit is skipped, and the units that need it still start;
#   boot 4: a keyring left by --init alone (its master key works, the shipped keys missing): the unit populates it
#           in place, keeping its master key, and the units that need it start after.
#   boot 5: a complete keyring with one packager's key deleted (a shipped key that no -trusted or -revoked file
#           names): the unit populates it in place, the key is back, and the units that need it start after.
# Boot 1 is also the failed remake: no keyring, the new one cannot be populated, nothing is renamed into place.
# Positive control: a second container without the drop-ins, booted as boot 1: the units start although the unit
# failed. The userland's architecture does not matter: this checks the units' dependencies, not an ARM64 boot.
#
# pass and fail always succeed, so "a && pass || fail" is safe (SC2015).
# shellcheck disable=SC2015

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="${1:-archlinux:base}"
UNIT="pacman-keyring-init.service"
HELPER="/usr/local/sbin/pacman-keyring-firstboot"
CONSUMERS="archlinux-keyring-wkd-sync cloud-config cloud-final"
CTL="$(mktemp -d)"
RUN_ID="t6-$$"
PASS=0
FAIL=0

pass() { echo "PASS: $*"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

finish() {
    docker rm -f "${RUN_ID}-main" "${RUN_ID}-control" >/dev/null 2>&1
    rm -rf "${CTL}"
}
trap finish EXIT

command -v docker >/dev/null 2>&1 || { echo "SKIP: T6 needs docker"; exit 0; }

# Run in the container at each start: set it up once, put the keyrings away or back, then boot systemd
cat > "${CTL}/entry.sh" << 'ENTRY_EOF'
set -u
mode="$(cat /t6/mode)"
mkdir -p /var/lib/t6 /root/keyrings.away
if [ ! -e /var/lib/t6/setup-done ]; then
    # The userland ships a keyring; the image does not
    rm -rf /etc/pacman.d/gnupg
    # shellcheck source=/dev/null
    source /repo/build.sh || exit 90
    set +e +u +o pipefail
    write_keyring_init_unit / || exit 91
    if [ "$(cat /t6/dropins)" = no ]; then
        rm -f /etc/systemd/system/*.service.d/pacman-keyring.conf
    fi
    for u in archlinux-keyring-wkd-sync cloud-config cloud-final sshd; do
        printf '[Unit]\nDescription=T6 stub %s\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/usr/bin/touch /var/lib/t6/ran-%s\n[Install]\nWantedBy=multi-user.target\n' \
            "$u" "$u" > "/etc/systemd/system/$u.service"
        ln -sf "/etc/systemd/system/$u.service" "/etc/systemd/system/multi-user.target.wants/$u.service"
    done
    # No interactive first-boot setup in a container; boot to multi-user.target
    ln -sf /dev/null /etc/systemd/system/systemd-firstboot.service
    ln -sf /usr/lib/systemd/system/multi-user.target /etc/systemd/system/default.target
    touch /var/lib/t6/setup-done
fi
rm -f /var/lib/t6/ran-*
shopt -s nullglob
if [ "${mode}" = populate-fails ]; then
    for f in /usr/share/pacman/keyrings/*; do mv "$f" /root/keyrings.away/; done
else
    for f in /root/keyrings.away/*; do mv "$f" /usr/share/pacman/keyrings/; done
fi
# systemd needs a cgroup2 hierarchy
umount -R /sys/fs/cgroup 2>/dev/null
mount -t cgroup2 cgroup2 /sys/fs/cgroup || exit 92
exec /usr/lib/systemd/systemd
ENTRY_EOF

# Boot (or boot again) a container and wait until systemd has finished starting up
boot() {
    local name="$1" mode="$2"
    echo "${mode}" > "${CTL}/mode"
    if docker inspect "${name}" >/dev/null 2>&1; then
        docker start "${name}" >/dev/null || return 1
    else
        docker run -d --name "${name}" --privileged --stop-signal SIGRTMIN+3 \
            -v "${REPO_DIR}:/repo:ro" -v "${CTL}:/t6:ro" "${IMAGE}" bash /t6/entry.sh >/dev/null || return 1
    fi
    for _ in $(seq 1 60); do
        docker exec "${name}" test -S /run/systemd/private 2>/dev/null && break
        [ "$(docker inspect -f '{{.State.Running}}' "${name}")" = true ] || { docker logs "${name}" 2>&1 | tail -n 5; return 1; }
        sleep 1
    done
    echo "  ${name} boot (${mode}): $(timeout 180 docker exec "${name}" systemctl is-system-running --wait 2>&1)"
}

stop() { docker stop -t 60 "$1" >/dev/null; }
ran() { docker exec "$1" test -e "/var/lib/t6/ran-$2"; }
prop() { docker exec "$1" systemctl show -P "$3" "$2"; }

report() {
    local name="$1" u
    for u in "${UNIT}" archlinux-keyring-wkd-sync.service cloud-config.service cloud-final.service sshd.service; do
        echo "    ${u}: $(docker exec "${name}" systemctl show -p ActiveState -p Result -p InactiveExitTimestampMonotonic -p ActiveEnterTimestampMonotonic "${u}" | tr '\n' ' ')"
    done
    docker exec "${name}" journalctl -b -o short-monotonic --no-pager -u "${UNIT}" \
        -u archlinux-keyring-wkd-sync.service -u cloud-config.service -u cloud-final.service -u sshd.service 2>/dev/null \
        | grep -vE 'pids.max|Deactivated successfully' | sed 's/^/    | /' | tail -n 25
}

consumers_ran() {
    local name="$1" u n=0
    for u in ${CONSUMERS}; do ran "${name}" "$u" && n=$((n + 1)); done
    echo "$n"
}

echo "== T6 the keyring unit and the units that need it, under systemd"
echo "  userland: ${IMAGE} ($(docker image inspect -f '{{index .RepoDigests 0}}' "${IMAGE}" 2>/dev/null))"
echo "  build.sh sha256: $(sha256sum "${REPO_DIR}/build.sh" | cut -d' ' -f1)"
M="${RUN_ID}-main"
echo yes > "${CTL}/dropins"

# Boot 1: --populate fails
boot "$M" populate-fails || { fail "T6 boot 1: systemd did not come up"; exit 1; }
report "$M"
[ "$(prop "$M" "${UNIT}" ActiveState)" = failed ] && pass "T6 boot 1: the keyring unit failed (populate made to fail)" \
    || fail "T6 boot 1: the keyring unit is $(prop "$M" "${UNIT}" ActiveState), not failed"
[ "$(consumers_ran "$M")" = 0 ] && pass "T6 boot 1: none of ${CONSUMERS} started" \
    || fail "T6 boot 1: $(consumers_ran "$M") of the units that need the keyring started"
ran "$M" sshd && pass "T6 boot 1: sshd (ordering only) started" || fail "T6 boot 1: sshd did not start"
if docker exec "$M" test -e /etc/pacman.d/gnupg; then
    fail "T6 boot 1: something is at /etc/pacman.d/gnupg after the failed boot"
else
    pass "T6 boot 1: no keyring put in place"
fi
docker exec "$M" "${HELPER}" needed /etc/pacman.d/gnupg >/dev/null 2>&1 \
    && pass "T6 boot 1: the next boot will run the unit again (its condition still holds)" || fail "T6 boot 1: the condition no longer holds"
stop "$M"

# Boot 2: the keyrings back
boot "$M" normal || { fail "T6 boot 2: systemd did not come up"; exit 1; }
report "$M"
[ "$(prop "$M" "${UNIT}" ActiveState)" = active ] && [ "$(prop "$M" "${UNIT}" Result)" = success ] \
    && pass "T6 boot 2: the keyring unit ran and succeeded" || fail "T6 boot 2: the keyring unit is $(prop "$M" "${UNIT}" ActiveState)/$(prop "$M" "${UNIT}" Result)"
ready="$(prop "$M" "${UNIT}" ActiveEnterTimestampMonotonic)"
for u in ${CONSUMERS}; do
    start="$(prop "$M" "$u.service" InactiveExitTimestampMonotonic)"
    if ran "$M" "$u" && [ "${start:-0}" -ge "${ready:-0}" ] && [ "${ready:-0}" -gt 0 ]; then
        pass "T6 boot 2: $u started after the keyring unit finished (${start} >= ${ready} us)"
    else
        fail "T6 boot 2: $u ran=$(ran "$M" "$u" && echo yes || echo no), started at ${start:-?}, keyring ready at ${ready:-?}"
    fi
done
keys2="$(docker exec "$M" ls /etc/pacman.d/gnupg/private-keys-v1.d 2>/dev/null | tr '\n' ' ')"
[ -n "${keys2}" ] && pass "T6 boot 2: a keyring with its own secret key (${keys2% })" || fail "T6 boot 2: no secret key in the keyring"
stop "$M"

# Boot 3: the keyring is complete
boot "$M" normal || { fail "T6 boot 3: systemd did not come up"; exit 1; }
report "$M"
[ "$(prop "$M" "${UNIT}" Result)" = exec-condition ] && [ "$(prop "$M" "${UNIT}" ActiveState)" = inactive ] \
    && pass "T6 boot 3: the keyring unit was skipped by its condition (not failed)" \
    || fail "T6 boot 3: the keyring unit is $(prop "$M" "${UNIT}" ActiveState)/$(prop "$M" "${UNIT}" Result)"
[ "$(consumers_ran "$M")" = 3 ] && pass "T6 boot 3: ${CONSUMERS} all started" \
    || fail "T6 boot 3: only $(consumers_ran "$M") of the units that need the keyring started"
[ "$(docker exec "$M" ls /etc/pacman.d/gnupg/private-keys-v1.d 2>/dev/null | tr '\n' ' ')" = "${keys2}" ] \
    && pass "T6 boot 3: the keyring is unchanged" || fail "T6 boot 3: the keyring changed"
# For boot 4: a keyring made by --init alone
docker exec "$M" bash -c 'rm -rf /etc/pacman.d/gnupg && pacman-key --init >/dev/null 2>&1; gpgconf --homedir /etc/pacman.d/gnupg --kill all' \
    || fail "T6 could not plant an --init-only keyring"
master() {
    docker exec "$1" gpg --homedir /etc/pacman.d/gnupg --batch --no-permission-warning --with-colons --list-secret-keys 2>/dev/null \
        | awk -F: '/^sec:/ { want = 1; next } want && /^fpr:/ { print $10; exit }'
}
fpr4="$(master "$M")"
echo "  planted an --init-only keyring, master key ${fpr4}"
stop "$M"

# Boot 4: the --init-only keyring is populated in place
boot "$M" normal || { fail "T6 boot 4: systemd did not come up"; exit 1; }
report "$M"
[ "$(prop "$M" "${UNIT}" ActiveState)" = active ] && [ "$(prop "$M" "${UNIT}" Result)" = success ] \
    && pass "T6 boot 4: the keyring unit ran (the --init-only keyring is not complete) and succeeded" \
    || fail "T6 boot 4: the keyring unit is $(prop "$M" "${UNIT}" ActiveState)/$(prop "$M" "${UNIT}" Result)"
docker exec "$M" journalctl -b --no-pager -u "${UNIT}" 2>/dev/null | grep -iE 'in place|aside|new keyring' | sed 's/^/    | /'
ready="$(prop "$M" "${UNIT}" ActiveEnterTimestampMonotonic)"
for u in ${CONSUMERS}; do
    start="$(prop "$M" "$u.service" InactiveExitTimestampMonotonic)"
    if ran "$M" "$u" && [ "${start:-0}" -ge "${ready:-0}" ] && [ "${ready:-0}" -gt 0 ]; then
        pass "T6 boot 4: $u started after the keyring unit finished (${start} >= ${ready} us)"
    else
        fail "T6 boot 4: $u ran=$(ran "$M" "$u" && echo yes || echo no), started at ${start:-?}, keyring ready at ${ready:-?}"
    fi
done
if [ -n "${fpr4}" ] && [ "$(master "$M")" = "${fpr4}" ] && ! docker exec "$M" bash -c 'compgen -G "/etc/pacman.d/gnupg.incomplete-*"' >/dev/null; then
    pass "T6 boot 4: the master key is the planted one, nothing moved aside (repaired in place)"
else
    fail "T6 boot 4: master key $(master "$M") (planted ${fpr4}), or the keyring was moved aside"
fi
docker exec "$M" "${HELPER}" needed /etc/pacman.d/gnupg >/dev/null 2>&1
[ $? = 1 ] && pass "T6 boot 4: the keyring is now complete (the next boot skips the unit)" || fail "T6 boot 4: the keyring is still not complete"
# For boot 5: one packager's key deleted from the complete keyring (the first shipped primary key that no -trusted
# or -revoked file names and that its shipped file does not carry as expired or revoked)
pk5="$(docker exec "$M" bash -c '
    s=$(mktemp -d); for k in /usr/share/pacman/keyrings/*.gpg; do n=${k%.gpg}
        gpg --homedir "$s" --batch --no-permission-warning --with-colons --show-keys "$k" 2>/dev/null \
            | awk -F: '"'"'/^pub:/ { v = $2; w = 1; next } w && /^fpr:/ { print $10, v; w = 0 }'"'"' \
            | while read -r f v; do case "$v" in e|r) continue ;; esac
                grep -qis "^$f" "$n-trusted" "$n-revoked" && continue; echo "$f"; break; done
    done | head -n 1; gpgconf --homedir "$s" --kill all; rm -rf "$s"')"
docker exec "$M" bash -c "gpg --homedir /etc/pacman.d/gnupg --batch --yes --no-permission-warning --delete-keys '${pk5}' >/dev/null 2>&1; gpgconf --homedir /etc/pacman.d/gnupg --kill all"
has_key5() { docker exec "$1" gpg --homedir /etc/pacman.d/gnupg --batch --no-permission-warning --list-keys "${pk5}" >/dev/null 2>&1; }
fpr5="$(master "$M")"
if [ -n "${pk5}" ] && ! has_key5 "$M"; then
    echo "  deleted the packager's key ${pk5} from the complete keyring, master key ${fpr5}"
else
    fail "T6 could not delete a packager's key (${pk5:-none found})"
fi
stop "$M"

# Boot 5: the keyring missing one packager's key is populated in place
boot "$M" normal || { fail "T6 boot 5: systemd did not come up"; exit 1; }
report "$M"
[ "$(prop "$M" "${UNIT}" ActiveState)" = active ] && [ "$(prop "$M" "${UNIT}" Result)" = success ] \
    && pass "T6 boot 5: the keyring unit ran (a packager's key missing: not complete) and succeeded" \
    || fail "T6 boot 5: the keyring unit is $(prop "$M" "${UNIT}" ActiveState)/$(prop "$M" "${UNIT}" Result)"
ready="$(prop "$M" "${UNIT}" ActiveEnterTimestampMonotonic)"
for u in ${CONSUMERS}; do
    start="$(prop "$M" "$u.service" InactiveExitTimestampMonotonic)"
    if ran "$M" "$u" && [ "${start:-0}" -ge "${ready:-0}" ] && [ "${ready:-0}" -gt 0 ]; then
        pass "T6 boot 5: $u started after the keyring unit finished (${start} >= ${ready} us)"
    else
        fail "T6 boot 5: $u ran=$(ran "$M" "$u" && echo yes || echo no), started at ${start:-?}, keyring ready at ${ready:-?}"
    fi
done
if [ -n "${fpr5}" ] && [ "$(master "$M")" = "${fpr5}" ] && has_key5 "$M" \
    && ! docker exec "$M" bash -c 'compgen -G "/etc/pacman.d/gnupg.incomplete-*"' >/dev/null; then
    pass "T6 boot 5: the packager's key is back, the master key unchanged, nothing moved aside (repopulated in place)"
else
    fail "T6 boot 5: master key $(master "$M") (was ${fpr5}), key back: $(has_key5 "$M" && echo yes || echo no)"
fi
stop "$M"

# Positive control: without the drop-ins, a failed keyring unit does not hold the units back
C="${RUN_ID}-control"
echo no > "${CTL}/dropins"
boot "$C" populate-fails || { fail "T6 control: systemd did not come up"; exit 1; }
report "$C"
if [ "$(prop "$C" "${UNIT}" ActiveState)" = failed ] && [ "$(consumers_ran "$C")" = 3 ]; then
    pass "T6 positive control: without the drop-ins, the units start although the keyring unit failed"
else
    fail "T6 positive control: keyring unit $(prop "$C" "${UNIT}" ActiveState), $(consumers_ran "$C") units started"
fi
stop "$C"

echo "== ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
