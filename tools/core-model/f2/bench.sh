#!/bin/sh
# Inside a disposable F2 Debian boot, in /root/real-programs as root.
# MODE=prepare installs the pinned local packages and records input hashes.
# MODE=run verifies and reuses those inputs. Default: prepare if needed, then run.
set -eu
cd /root/real-programs
export LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive PYTHONHASHSEED=0
export SLOP_CLOCK_HZ="${SLOP_CLOCK_HZ:-250000000}"
mode=${MODE:-all}
case $mode in all|prepare|run) ;; *) exit 2 ;; esac
work=$(mktemp -d /run/slop-bench.XXXXXXXX)
server=
# shellcheck disable=SC2329 # EXIT trap
cleanup() {
    if [ "${failed:-0}" = 1 ] && [ -s "$work/sshd.log" ]; then
        tail -12 "$work/sshd.log" | sed -E 's/SHA256:[^ ]+/<fingerprint>/g'
    fi
    if [ -n "$server" ]; then
        kill "$server" 2>/dev/null || :
        wait "$server" 2>/dev/null || :
    fi
    if [ -L /usr/sbin/policy-rc.d ] && [ "$(readlink /usr/sbin/policy-rc.d)" = "$work/policy" ]; then
        rm /usr/sbin/policy-rc.d
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

if [ "$mode" = prepare ] || { [ "$mode" = all ] && [ ! -f inputs.sha256 ]; }; then
    # Prevent both systemd activation paths and package-script service starts.
    systemctl mask ssh.service ssh.socket
    printf '#!/bin/sh\nexit 101\n' > "$work/policy"
    chmod 755 "$work/policy"
    if [ ! -e /usr/sbin/policy-rc.d ]; then
        ln -s "$work/policy" /usr/sbin/policy-rc.d
    fi
    dpkg -i ./*.deb > "$work/install.log" 2>&1 || {
        echo 'SLOP_BENCH install failed'
        tail -20 "$work/install.log" | sed -E 's/SHA256:[^ ]+/<fingerprint>/g'
        exit 1
    }
    gcc -std=gnu11 -O2 -Wall -Wextra -o slop-count slop-count.c
    # Reuse only the input and timed bodies from guest.sh, without its
    # service startup, recorder markers or shutdown.
    sed -n '/^  cat .* > text$/p' guest.sh > "$work/input"
    test -s "$work/input"
    /bin/sh -e "$work/input"
    test -s text
    for n in 1 2 3; do
        sed -n "/^\\.\\/mark$n\$/,/^\\.\\/mark5\$/ { /^\\.\\/mark/d; p; }" guest.sh > "work$n.sh"
        test -s "work$n.sh"
        /bin/sh -n "work$n.sh"
    done
    sha256sum guest.sh qemu_slop_check.c text work[123].sh slop-count.c slop-count ./*.deb > inputs.tmp
    mv inputs.tmp inputs.sha256
fi
sha256sum -c --quiet inputs.sha256
sha256sum text qemu_slop_check.c guest.sh slop-count.c
printf 'SLOP_BENCH input_bytes=%s clock_hz=%s\n' "$(wc -c < text)" "$SLOP_CLOCK_HZ"
if [ "$mode" = prepare ]; then exit 0; fi

# A private client key per invocation. No changes to either user's SSH files.
start_ssh() {
    chmod 711 "$work"
    install -d -m 755 /run/sshd
    ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/key"
    chmod 644 "$work/key.pub"
    sed 's/^/localhost /' /etc/ssh/ssh_host_ed25519_key.pub > "$work/hosts"
    cat > "$work/sshd" <<END
ListenAddress 127.0.0.1:2222
HostKey /etc/ssh/ssh_host_ed25519_key
PidFile $work/pid
AuthorizedKeysFile $work/key.pub
AllowUsers slop
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
DisableForwarding yes
UseDNS no
UsePAM yes
END
    /usr/sbin/sshd -D -e -f "$work/sshd" 2>"$work/sshd.log" &
    server=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if [ -s "$work/pid" ]; then return; fi
        kill -0 "$server" 2>/dev/null || break
        sleep 1
    done
    echo 'SLOP_BENCH ssh startup failed'
    failed=1
}

# Test useful results even when the kernel cannot supply all PMU events.
check_result() {
    case "$label" in
        gcc) grep -qx "REAL PROGRAMS: gcc $(wc -c < check)" "$output" &&
            ./check --help > "$work/help" && grep -q '^usage: qemu_slop_check ' "$work/help" ;;
        python) grep -Eq '^REAL PROGRAMS: python [1-9][0-9]* [^ ]+ [1-9][0-9]* \[\(' "$output" ;;
        gzip) grep -qx "REAL PROGRAMS: gzip $(wc -c < text.gz)" "$output" && gzip -t text.gz ;;
        ssh) grep -qx slop "$output" ;;
    esac
}

measure() {
    label=$1
    artifact=$2
    shift 2
    output=$work/out
    rc=0
    ./slop-count "$label" "$run" "$@" > "$output" 2> "$work/count" || rc=$?
    grep '^SLOP_COUNT ' "$work/count" || :
    if [ "$rc" != 0 ] || ! grep -q "^SLOP_COUNT label=$label run=$run status=ok " "$work/count"; then
        failed=1
    fi
    if [ -s "$artifact" ] && check_result; then
        digest=$(sha256sum "$artifact" | cut -d' ' -f1)
        if [ "$run" = 1 ]; then echo "$digest" > "$work/$label.sha"; fi
        if grep -qx "$digest" "$work/$label.sha"; then
            echo "SLOP_BENCH label=$label run=$run result=ok sha256=$digest"
            return
        fi
    fi
    echo "SLOP_BENCH label=$label run=$run result=failed"
    if [ "$label" = ssh ]; then
        grep -v '^SLOP_COUNT ' "$work/count" | tail -5 | sed -E 's/SHA256:[^ ]+/<fingerprint>/g'
    fi
    failed=1
}

failed=0
start_ssh
for run in 1 2 3; do
    rm -f check text.gz
    measure gcc check /bin/sh -e work1.sh
    measure python "$work/out" /bin/sh -e work2.sh
    measure gzip text.gz /bin/sh -e work3.sh
    measure ssh "$work/out" ssh -F /dev/null -i "$work/key" -p 2222 -o BatchMode=yes \
        -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o HostKeyAlias=localhost \
        -o UserKnownHostsFile="$work/hosts" -o GlobalKnownHostsFile=/dev/null \
        -o ConnectTimeout=15 slop@127.0.0.1 id -un
done
echo "SLOP_BENCH finished failed=$failed"
exit "$failed"
