#!/bin/bash
# Checks a built image, then runs its first boot setup on a simulated 20 GB card.
# Must run as root on arm64. The image file is changed, so pass a copy.
set -euo pipefail

IMAGE=$1
MNT=$(mktemp -d)
LOOP=

cleanup() {
	set +e
	mountpoint -q "$MNT" && umount -R "$MNT"
	[ -n "$LOOP" ] && losetup -d "$LOOP"
	rmdir "$MNT"
}
trap cleanup EXIT

ok() { echo "ok: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
expect() {  # <description> <command...>
	local what=$1
	shift
	if "$@" > /dev/null; then ok "$what"; else fail "$what"; fi
}
in_image() { chroot "$MNT" "$@"; }

truncate -s 20G "$IMAGE"
LOOP=$(losetup -fP --show "$IMAGE")
udevadm settle
ROOT=${LOOP}p1
mount "$ROOT" "$MNT"
for dir in proc sys dev; do
	mount --rbind "/$dir" "$MNT/$dir"
	mount --make-rslave "$MNT/$dir"
done
mount -t tmpfs tmpfs "$MNT/run"

echo "== Boot files"
KERNEL_CONFIG=$(find "$MNT/boot" -name 'config-*' | head -n1)
for option in USB_DWC3 USB_CONFIGFS_F_HID USB_CONFIGFS_MASS_STORAGE USB_CONFIGFS_NCM \
	USB_CONFIGFS_RNDIS USB_VIDEO_CLASS BLK_DEV_NBD TUN; do
	expect "kernel has $option" grep -E "^CONFIG_$option=[ym]" "$KERNEL_CONFIG"
done
expect "USB overlay is enabled" grep -x 'user_overlays=zero3-usb-peripheral' "$MNT/boot/armbianEnv.txt"
expect "kernel messages are on" grep -x 'verbosity=7' "$MNT/boot/armbianEnv.txt"
expect "boot messages go to the serial port" grep -x 'console=serial' "$MNT/boot/armbianEnv.txt"
fdtoverlay -i "$MNT/boot/dtb/rockchip/rk3566-radxa-zero-3e.dtb" -o /tmp/merged.dtb \
	"$MNT/boot/overlay-user/zero3-usb-peripheral.dtbo"
[ "$(fdtget /tmp/merged.dtb /usb@fcc00000 dr_mode)" = peripheral ] || fail "USB-C port mode"
[ "$(fdtget /tmp/merged.dtb /usb@fcc00000 status)" = okay ] || fail "USB-C port status"
ok "USB-C port is in peripheral mode"
[ "$(fdtget /tmp/merged.dtb /usb@fd000000 dr_mode)" = host ] || fail "dongle port mode"
ok "dongle port is in host mode"

echo "== Nothing secret or shared between devices"
[ ! -s "$MNT/etc/kvmd/htpasswd" ] || fail "web password is in the image"
[ -z "$(ls -A "$MNT/etc/kvmd/nginx/ssl")" ] || fail "TLS key is in the image"
[ -z "$(ls -A "$MNT/var/lib/tailscale" 2> /dev/null)" ] || fail "Tailscale identity is in the image"
ok "no web password, TLS key or Tailscale identity"

echo "== Services"
for unit in kvm-firstboot kvmd-otg kvmd-nbd kvmd kvmd-nginx kvm-ready-led tailscaled; do
	expect "$unit is enabled" in_image systemctl is-enabled "$unit"
done

echo "== First boot on a 20 GB card"
in_image /usr/local/sbin/kvm-firstboot
expect "first boot finished" test -e "$MNT/var/lib/kvm-firstboot.done"
sfdisk --verify "$LOOP"
sfdisk --dump "$LOOP"
expect "TLS certificate exists" test -s "$MNT/etc/kvmd/nginx/ssl/server.crt"
expect "admin login exists" grep '^admin:' "$MNT/etc/kvmd/htpasswd"
[ "$(stat -c %a "$MNT/root/kvm-password.txt")" = 600 ] || fail "password file mode"

root_gib=$(($(blockdev --getsize64 "$ROOT") / 1024 / 1024 / 1024))
((root_gib >= 7 && root_gib <= 8)) || fail "root partition is $root_gib GiB"
ok "root partition is resized"
MSD="$MNT/var/lib/kvmd/msd"
msd_gib=$(($(findmnt -nbo SIZE "$MSD") / 1024 / 1024 / 1024))
((msd_gib >= 10)) || fail "ISO partition is $msd_gib GiB"
ok "ISO partition is $msd_gib GiB"
[[ ",$(findmnt -no OPTIONS "$MSD")," == *,ro,* ]] || fail "ISO partition is writable"
ok "ISO partition is read-only"

echo "== kvmd can store an ISO"
in_image setpriv --reuid kvmd --regid kvmd --init-groups \
	/bin/bash -ec 'remount() { sudo --non-interactive /usr/bin/kvmd-helper-otgmsd-remount "$1"; }
		remount rw; echo test > /var/lib/kvmd/msd/test.iso; rm /var/lib/kvmd/msd/test.iso; remount ro'
ok "remount and write as kvmd"

echo "== A second run changes nothing"
sfdisk --dump "$LOOP" > /tmp/before
in_image /usr/local/sbin/kvm-firstboot
sfdisk --dump "$LOOP" | diff /tmp/before - || fail "partition table changed"
[ "$(grep -c otgmsd "$MNT/etc/fstab")" = 1 ] || fail "fstab entry is duplicated"
ok "idempotent"

echo "All checks passed"
