#!/bin/bash
# Boots a built image in QEMU and tests it over the network, twice: a first
# boot and a reboot. Must run as root. The image file is changed, so pass a copy.
#
# QEMU has no model of the RK3566. This uses the image's own kernel and root
# filesystem on a generic arm64 machine, so U-Boot, the device tree, the USB
# controller and video capture are NOT tested here. The USB keyboard, mouse and
# drive are tested on a virtual controller instead.
set -euo pipefail

IMAGE=$1
OUT=$2
TESTS=$(cd "$(dirname "$0")" && pwd)
WEB_PORT=8443
SSH_PORT=2222
WORK=$(mktemp -d)
QEMU_PID=

cleanup() {
	local rc=$?
	set +e
	if ((rc)) && [ -e "$OUT/console.log" ]; then
		echo "-- End of the console log"
		tail -n 60 "$OUT/console.log"
	fi
	[ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2> /dev/null
	mountpoint -q "$WORK/mnt" && umount "$WORK/mnt"
	rm -rf "$WORK"
}
trap cleanup EXIT

ok() { echo "ok: $*"; }
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

# The keepalives end a connection that the board dropped without a word, which
# can happen in a reboot. Without them, SSH waits forever.
ssh_once() {
	sshpass -p 1234 ssh -p "$SSH_PORT" -o ConnectTimeout=20 -o LogLevel=ERROR \
		-o ServerAliveInterval=15 -o ServerAliveCountMax=8 \
		-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
		root@127.0.0.1 "$@"
}

# Runs a command on the board. Tries again when SSH itself fails (code 255).
board() {
	local rc try
	for try in {1..12}; do
		rc=0
		ssh_once "$@" || rc=$?
		[ "$rc" = 255 ] || return "$rc"
		echo "SSH attempt $try failed" >&2
		sleep 5
	done
	return "$rc"
}

wait_for_boot() {  # <boot ID that must be gone>
	local deadline=$((SECONDS + 900)) id
	while ((SECONDS < deadline)); do
		kill -0 "$QEMU_PID" 2> /dev/null || fail "QEMU stopped"
		id=$(ssh_once cat /proc/sys/kernel/random/boot_id 2> /dev/null || true)
		if [ -n "$id" ] && [ "$id" != "$1" ]; then
			# "degraded" is a result too, check_services looks at the details.
			board timeout 600 systemctl is-system-running --wait || true
			BOOT_ID=$id
			echo "-- SSH server log"
			board journalctl --no-pager -b -o short-monotonic -u ssh -u ssh.socket | tail -n 40
			return
		fi
		sleep 5
	done
	fail "no SSH login within 15 minutes"
}

check_services() {
	local unit failed
	for unit in kvm-firstboot kvmd kvmd-nginx kvmd-nbd tailscaled; do
		if [ "$unit" = kvm-firstboot ] && [ "$1" = reboot ]; then continue; fi
		board systemctl is-active --quiet "$unit" || {
			board journalctl --no-pager -u "$unit" | tail -n 40
			fail "$unit is not running"
		}
		ok "$unit is running"
	done
	# kvmd-otg needs a USB controller, usb-test.py adds a virtual one.
	failed=$(board systemctl list-units --failed --plain --no-legend \
		| awk '$1 != "kvmd-otg.service" {print $1}')
	if [ -n "$failed" ]; then
		# shellcheck disable=SC2046,SC2086
		board journalctl --no-pager -b $(printf -- '-u %s ' $failed) | tail -n 60
		fail "failed units:" "$failed"
	fi
	ok "nothing else failed"
}

mkdir -p "$OUT" "$WORK/mnt"
truncate -s 20G "$IMAGE"
mount -o "ro,loop,offset=$((32768 * 512))" "$IMAGE" "$WORK/mnt"
cp "$(readlink -f "$WORK"/mnt/boot/vmlinuz-*)" "$WORK/kernel"
cp "$(readlink -f "$WORK"/mnt/boot/initrd.img-*)" "$WORK/initrd"
root=$(sed -n 's/^rootdev=//p' "$WORK/mnt/boot/armbianEnv.txt")
umount "$WORK/mnt"

echo "== First boot (root=$root)"
qemu-system-aarch64 -M virt -cpu cortex-a55 -smp 4 -m 2048 \
	-kernel "$WORK/kernel" -initrd "$WORK/initrd" \
	-append "root=$root rootwait rw console=ttyAMA0" \
	-drive "file=$IMAGE,format=raw,if=virtio" \
	-nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22,hostfwd=tcp:127.0.0.1:$WEB_PORT-:443" \
	-display none -monitor none -serial "file:$OUT/console.log" &
QEMU_PID=$!

wait_for_boot none
ok "booted in $SECONDS seconds"
check_services first
board test -b /dev/kvmd-nbd || fail "no NBD device for remote ISO files"
ok "NBD device for remote ISO files exists"
[[ ",$(board findmnt -no OPTIONS /var/lib/kvmd/msd)," == *,ro,* ]] || fail "ISO partition is not mounted read-only"
ok "ISO partition is mounted read-only"
[[ "$(board tailscale status 2>&1 || true)" == *"Logged out"* ]] || fail "Tailscale is not waiting for a login"
ok "Tailscale is waiting for a login"

password=$(board cat /root/kvm-password.txt)
KVM_PASSWORD=$password node "$TESTS/web-test.js" "https://127.0.0.1:$WEB_PORT" "$OUT"
[ "$(board systemctl show -P NRestarts kvmd)" = 0 ] || fail "kvmd crashed and was restarted"
ok "kvmd did not restart"

ssh_once python3 -u - < "$TESTS/usb-test.py" || {
	board journalctl --no-pager -b -u kvmd-otg -u kvmd | tail -n 80
	fail "the USB keyboard, mouse or drive does not work"
}
ssh_once python3 -u - < "$TESTS/led-test.py" || {
	board journalctl --no-pager -b -u kvm-ready-led | tail -n 20
	fail "the LED does not show that the KVM is ready"
}

echo "== Reboot"
SECONDS=0
ssh_once systemctl reboot || true
wait_for_boot "$BOOT_ID"
ok "rebooted in $SECONDS seconds"
check_services reboot
[ "$(board cat /root/kvm-password.txt)" = "$password" ] || fail "the password changed"
mountpoint=$(board findmnt -no SOURCE /var/lib/kvmd/msd)
ok "same password, ISO partition is $mountpoint"

echo "All boot tests passed"
