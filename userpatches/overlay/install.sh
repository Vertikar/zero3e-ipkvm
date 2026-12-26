#!/bin/bash
# Installs the KVM software into an Ubuntu 26.04 root filesystem.
# Runs as root in the image's chroot, so nothing here may start a service.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=userpatches/overlay/versions.env
source "$HERE/versions.env"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8

log() { echo "==> $*"; }

fetch_commit() {  # <repo> <commit> <dir>
	git init -q "$3"
	git -C "$3" fetch -q --depth=1 "$1" "$2"
	git -C "$3" -c advice.detachedHead=false checkout -q FETCH_HEAD
}

RUNTIME_PACKAGES=(
	ca-certificates curl device-tree-compiler dnsmasq-base e2fsprogs fdisk
	iproute2 iptables kmod libxkbcommon0 nginx-light openssl procps
	sudo tesseract-ocr tesseract-ocr-eng udev util-linux v4l-utils
	libbsd0 libevent-2.1-7t64 libevent-pthreads-2.1-7t64 libjpeg-turbo8
	python3 python3-venv
	python3-aiofiles python3-aiohttp python3-async-lru python3-bcrypt
	python3-dbus python3-dbus-next python3-evdev python3-hid python3-ldap
	python3-libgpiod python3-mako python3-netifaces python3-pampy
	python3-paramiko python3-passlib python3-pil python3-psutil
	python3-pyghmi python3-pygments python3-pyotp python3-pyrad
	python3-pyudev python3-qrcode python3-ruamel.yaml python3-serial
	python3-serial-asyncio python3-setproctitle python3-smbc python3-spidev
	python3-systemd python3-usb python3-xlib python3-zstandard
)
BUILD_PACKAGES=(
	cmake gcc git libbsd-dev libevent-dev libjpeg-dev make pkg-config
	python3-dev python3-setuptools python3-wheel
)

install_packages() {
	log "Installing packages"
	apt-get update
	apt-get install -y --no-install-recommends "${RUNTIME_PACKAGES[@]}"
	# Remember which build tools were not there before, to remove only those.
	mapfile -t added < <(
		apt-get install -s --no-install-recommends "${BUILD_PACKAGES[@]}" \
			| awk '/^Inst / && $3 !~ /^\[/ {print $2}'
	)
	apt-get install -y --no-install-recommends "${BUILD_PACKAGES[@]}"
}

create_venv() {
	# All Python dependencies come from Ubuntu. Only kvmd and the ustreamer
	# module are in the venv.
	python3 -m venv --system-site-packages /opt/kvmd
}

remove_build_packages() {
	log "Removing build tools"
	if ((${#added[@]})); then
		apt-get purge -y "${added[@]}"
	fi
	apt-get clean
}

install_ustreamer() {
	log "Building ustreamer $USTREAMER_VERSION"
	fetch_commit "$USTREAMER_REPO" "$USTREAMER_COMMIT" "$WORK/ustreamer"
	make -C "$WORK/ustreamer" -j"$(nproc)" install PREFIX=/usr
	# kvmd reads frames from ustreamer through this Python module.
	/opt/kvmd/bin/pip install --no-deps --no-index --no-build-isolation "$WORK/ustreamer/python"
	/usr/bin/ustreamer --version
}

install_libnfs() {
	# kvmd's remote ISO feature needs a newer libnfs than Ubuntu 26.04 has.
	log "Building libnfs $LIBNFS_VERSION"
	fetch_commit "$LIBNFS_REPO" "$LIBNFS_COMMIT" "$WORK/libnfs"
	cmake -S "$WORK/libnfs" -B "$WORK/libnfs/out" \
		-DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local \
		-DCMAKE_INSTALL_LIBDIR=lib
	make -C "$WORK/libnfs/out" -j"$(nproc)" install
	ldconfig
}

install_kvmd() {
	log "Installing kvmd $KVMD_VERSION"
	local src="$WORK/kvmd" cfg=/usr/share/kvmd/configs.default unit
	fetch_commit "$KVMD_REPO" "$KVMD_COMMIT" "$src"
	git -C "$src" apply "$HERE"/patches/kvmd-{mainline-gadget,drive-mode}.patch

	/opt/kvmd/bin/pip install --no-deps --no-index --no-build-isolation "$src"
	ln -sf /opt/kvmd/bin/kvmd* /usr/bin/

	# The rest follows package_kvmd() in the upstream PKGBUILD.
	install -Dm755 -t /usr/bin "$src"/scripts/kvmd-gencert
	for unit in kvmd kvmd-otg kvmd-otgnet kvmd-nginx kvmd-nbd kvmd-vnc kvmd-ipmi; do
		install -Dm644 -t /usr/lib/systemd/system "$src/configs/os/services/$unit.service"
	done
	install -Dm644 "$src/configs/os/sysusers.conf" /usr/lib/sysusers.d/kvmd.conf
	install -Dm644 "$src/configs/os/tmpfiles.conf" /usr/lib/tmpfiles.d/kvmd.conf
	install -Dm644 "$src/configs/os/sysctl.conf" /usr/lib/sysctl.d/99-kvmd.conf
	install -Dm644 "$src/configs/os/udev/common.rules" /usr/lib/udev/rules.d/99-kvmd-common.rules

	mkdir -p "$cfg"
	cp -R "$src"/{web,extras} "$src/contrib/keymaps" /usr/share/kvmd/
	find /usr/share/kvmd/web -name '*.pug' -delete
	cp -R "$src"/configs/* "$cfg/"

	# kvmd looks for the OCR data where Arch has it, and exits when a browser
	# opens the KVM page without it.
	ln -sfn /usr/share/tesseract-ocr/5/tessdata /usr/share/tessdata
	test -s /usr/share/tessdata/eng.traineddata

	mkdir -p /etc/kvmd/{nginx,vnc}/ssl /etc/kvmd/override.d
	install -m644 -t /etc/kvmd/nginx "$cfg"/nginx/*.conf*
	install -m644 -t /etc/kvmd "$cfg"/kvmd/{meta.yaml,override.yaml,web.css}
	install -m600 "$cfg/kvmd/totp.secret" /etc/kvmd/totp.secret
	# Upstream ships admin/admin. A public image must not, so these files are
	# empty and kvm-firstboot generates a password for the web login.
	install -m600 /dev/null /etc/kvmd/htpasswd
	install -m600 /dev/null /etc/kvmd/vncpasswd
	install -m600 /dev/null /etc/kvmd/ipmipasswd
	rm -f "$cfg"/kvmd/*passwd

	log "Creating kvmd users"
	local group
	# These groups are part of the Arch base system but not of Ubuntu's.
	for group in gpio pwm uucp spi; do
		getent group "$group" >/dev/null || groupadd --system "$group"
	done
	systemd-sysusers /usr/lib/sysusers.d/kvmd.conf
	chown kvmd:kvmd /etc/kvmd/{htpasswd,totp.secret}
	chown kvmd-vnc:kvmd-vnc /etc/kvmd/vncpasswd
	chown kvmd-ipmi:kvmd-ipmi /etc/kvmd/ipmipasswd
	install -d -o kvmd /var/lib/kvmd/msd

	echo 'kvmd ALL=(ALL) NOPASSWD: /usr/bin/kvmd-helper-otgmsd-remount' > /etc/sudoers.d/99_kvmd
	chmod 440 /etc/sudoers.d/99_kvmd
}

install_board_files() {
	log "Installing board files"
	cp -R --no-preserve=ownership "$HERE"/files/. /
	chmod 755 /usr/local/sbin/kvm-*
	mkdir -p /etc/issue.d

	# kvm-firstboot sizes the partitions, not Armbian.
	touch /root/.no_rootfs_resize

	if [ -f /boot/armbianEnv.txt ]; then
		mkdir -p /boot/overlay-user
		dtc -@ -I dts -O dtb -o /boot/overlay-user/zero3-usb-peripheral.dtbo \
			"$HERE/zero3-usb-peripheral.dtso"
		echo 'user_overlays=zero3-usb-peripheral' >> /boot/armbianEnv.txt
		# Show the whole boot and shutdown on the serial port. By default the
		# kernel is silent and the service messages go to the board's HDMI port.
		sed -i '/^verbosity=/d; /^console=/d' /boot/armbianEnv.txt
		printf '%s\n' verbosity=7 console=serial >> /boot/armbianEnv.txt
	elif [ "${ALLOW_NO_BOOT:-no}" != yes ]; then
		echo "/boot/armbianEnv.txt is missing" >&2
		exit 1
	fi
}

install_tailscale() {
	log "Installing Tailscale"
	local base=https://pkgs.tailscale.com/stable/ubuntu codename
	# shellcheck source=/dev/null
	codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
	curl -fsSL --retry 5 "$base/$codename.noarmor.gpg" \
		-o /usr/share/keyrings/tailscale-archive-keyring.gpg
	curl -fsSL --retry 5 "$base/$codename.tailscale-keyring.list" \
		-o /etc/apt/sources.list.d/tailscale.list
	apt-get update
	apt-get install -y --no-install-recommends tailscale
	# The node identity is created on the first start, never in the image.
	rm -rf /var/lib/tailscale/*
	systemctl enable tailscaled
}

enable_services() {
	log "Enabling services"
	# kvmd-nginx runs its own instance with its own configuration.
	systemctl disable nginx
	systemctl mask nginx
	systemctl enable kvm-firstboot kvmd-otg kvmd-nbd kvmd kvmd-nginx kvm-ready-led
	# This restores the LED state of the last shutdown, and would show the
	# "ready" signal during the whole boot.
	systemctl mask armbian-led-state
}

check() {
	log "Checking the kvmd configuration"
	kvmd --dump-config > "$WORK/config.txt"
	grep -q 'type: otg' "$WORK/config.txt"
	# Loads the remote ISO modules and their libraries.
	kvmd-nbd --dump-config > /dev/null
}

install_packages
create_venv
install_ustreamer
install_libnfs
install_kvmd
remove_build_packages
install_board_files
if [ "${SKIP_TAILSCALE:-no}" != yes ]; then
	install_tailscale
fi
enable_services
check
apt-get clean
log "Done"
