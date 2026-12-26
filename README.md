# zero3e-ipkvm

An open-source IP-KVM image for the Radxa Zero 3E with a USB HDMI capture
dongle. It combines [Armbian](https://github.com/armbian/build),
[kvmd](https://github.com/pikvm/kvmd) and
[ustreamer](https://github.com/pikvm/ustreamer) from the PiKVM project, and
[Tailscale](https://tailscale.com).

**Status: early development. On the board, booting, the network, video, the USB
keyboard and mouse, and ISO files in CD-ROM mode work.**
This is not an official PiKVM, Radxa, Armbian or Tailscale project.

## Wiring

- The USB-C OTG port goes to the target PC (keyboard, mouse, virtual drive).
- The HDMI capture dongle goes into the other USB-C port.
- Ethernet goes to your network.

## First boot

1. Flash the `.img.xz` from the workflow run or the release to a microSD card.
   Use 16 GB or more, to have room for ISO files.
2. Boot the board and log in with SSH as `root`, password `1234`. Armbian asks
   for a new password right away. Do this on a trusted network.
3. Read the generated web password with `cat /root/kvm-password.txt`, and open
   `https://<address>/` as user `admin`. Change it with `kvm-passwd`.
4. Run `tailscale up` to join your tailnet.

The LED shows a double flash over and over while the board starts. When the KVM
is ready, it flashes twice more slowly and stays on.

Boot and shutdown messages are on the serial console (1500000 baud).

Settings go in `/etc/kvmd/override.yaml`. The
[PiKVM documentation](https://docs.pikvm.org) applies to most of them.

## Known limits

- An ISO file of 2.2 GiB or more is always connected in Flash mode, because the
  mainline kernel can't show it as a DVD. Most Linux ISO files boot that way,
  Windows ISO files don't.
- Switching the drive between CD-ROM and Flash mode disconnects the USB keyboard
  and mouse for a few seconds.
- A key press can't wake up a sleeping PC.

## Building

GitHub Actions builds the image for every pull request and push to `main`, and
attaches it to a release for every `v*` tag. To build locally, on a machine
that can run the Armbian framework:

```sh
git init armbian
git -C armbian fetch --depth=1 https://github.com/armbian/build "$(cat armbian-build.ref)"
git -C armbian checkout FETCH_HEAD
cp -r userpatches armbian/userpatches
cd armbian && ./compile.sh zero3e-ipkvm
```

| Path | Contents |
| --- | --- |
| `armbian-build.ref` | Pinned commit of the Armbian build framework |
| `userpatches/config-zero3e-ipkvm.conf` | Board, kernel and OS release |
| `userpatches/overlay/versions.env` | Pinned kvmd, ustreamer and libnfs commits |
| `userpatches/overlay/install.sh` | Installs everything into the image |
| `userpatches/overlay/files/` | Files copied into the image as they are |
| `userpatches/overlay/patches/` | Changes to kvmd, applied during the build |
| `tests/check-image.sh` | Checks the files of a built image and its first boot setup |
| `tests/boot-test.sh` | Boots a built image in QEMU, without the board's own hardware |
| `tests/web-test.js` | Logs in to the web interface with a browser, used by the boot test |
| `tests/led-test.py` | Tests the LED signal with a virtual LED, used by the boot test |
| `tests/usb-test.py` | Tests the USB keyboard, mouse and drive on a virtual USB port, used by the boot test |
