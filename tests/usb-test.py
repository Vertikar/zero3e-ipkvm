#!/usr/bin/env python3
"""Tests the USB keyboard, mouse and drive without USB hardware.

Runs as root on the booted image, which plays both roles here: usbip-vudc is a
virtual USB device controller for kvmd, and vhci-hcd is a virtual USB port that
the "target PC" sees the keyboard, mouse and drive on.
"""

import glob
import hashlib
import json
import os
import select
import socket
import ssl
import struct
import subprocess
import time
import urllib.error
import urllib.request

VUDC = "/sys/devices/platform/usbip-vudc.0"
VHCI = "/sys/devices/platform/vhci_hcd.0"
USB_SPEED_HIGH = 3
EV_KEY, EV_ABS = 1, 3
KEY_A = 30
IMAGE = "usb-test.iso"


def run(*cmd):
    subprocess.run(cmd, check=True)


def wait_for(what, func, timeout=300):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = func()
        if result:
            return result
        time.sleep(1)
    raise SystemExit(f"FAIL: no {what} after {timeout} seconds")


def api(path, data=None, method="POST"):
    with open("/root/kvm-password.txt") as file:
        password = file.read().strip()
    request = urllib.request.Request(
        f"https://127.0.0.1/api/{path}",
        data=data,
        method=method,
        headers={
            "X-KVMD-User": "admin",
            "X-KVMD-Passwd": password,
            "Content-Type": "application/octet-stream",
        },
    )
    # Every board has its own self-signed certificate.
    context = ssl._create_unverified_context()
    try:
        with urllib.request.urlopen(request, context=context, timeout=120) as response:
            return json.load(response)["result"]
    except urllib.error.HTTPError as error:
        raise SystemExit(f"FAIL: {path}: {error} {error.read().decode()}")


def kvmd_is_up():
    try:
        return api("hid", method="GET")
    except (OSError, SystemExit):
        return None


def plug_in():
    """Connects the virtual device to the virtual port, over a local socket."""
    with socket.create_server(("127.0.0.1", 0)) as server:
        host = socket.create_connection(server.getsockname())
        device, _ = server.accept()
    with open(f"{VUDC}/usbip_sockfd", "w") as file:
        file.write(str(device.fileno()))
    with open(f"{VHCI}/attach", "w") as file:
        file.write(f"0 {host.fileno()} 1 {USB_SPEED_HIGH}")


def capability(path, name):
    with open(f"{path}/device/capabilities/{name}") as file:
        return file.read().strip() != "0"


def usb_inputs():
    """The USB input devices of the target PC, as {type: event device}."""
    found = {}
    for path in glob.glob("/sys/class/input/event*"):
        if "/vhci_hcd" not in os.path.realpath(path):
            continue
        if capability(path, "abs"):
            kind = "mouse"
        elif capability(path, "rel"):
            kind = "relative mouse"
        else:
            kind = "keyboard"
        found[kind] = f"/dev/input/{os.path.basename(path)}"
    return found if len(found) == 3 else None


def expect_event(device, action, wanted):
    """Runs the action and waits until the device reports a wanted event."""
    size = struct.calcsize("llHHi")
    fd = os.open(device, os.O_RDONLY | os.O_NONBLOCK)
    try:
        action()
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if select.select([fd], [], [], 1)[0]:
                data = os.read(fd, size * 64)
                for (_, _, kind, code, value) in struct.iter_unpack("llHHi", data):
                    if wanted(kind, code, value):
                        return
    finally:
        os.close(fd)
    raise SystemExit(f"FAIL: the expected event did not arrive on {device}")


def find_drive(pattern, size):
    """Returns the target PC's drive of this kind, once it has the image."""
    for path in glob.glob(f"/sys/block/{pattern}"):
        if "/vhci_hcd" not in os.path.realpath(path):
            continue
        name = f"/dev/{os.path.basename(path)}"
        try:
            # Opening it makes the kernel look for a new medium.
            with open(name, "rb") as file:
                if file.seek(0, os.SEEK_END) == size:
                    return name
        except OSError:
            pass
    return None


def check_contents(drive, data):
    with open(drive, "rb") as file:
        read = file.read()
    if hashlib.sha256(read).digest() != hashlib.sha256(data).digest():
        raise SystemExit(f"FAIL: {drive} does not have the contents of the image")


def main():
    run("modprobe", "usbip-vudc")
    run("modprobe", "vhci-hcd")
    run("systemctl", "restart", "kvmd-otg")
    run("systemctl", "restart", "kvmd")
    print("ok: kvmd-otg sets up the USB gadget")

    plug_in()
    inputs = wait_for("USB keyboard and mouse", usb_inputs)
    print("ok: the target PC finds a USB keyboard and mouse")

    wait_for("answer from kvmd", kvmd_is_up)
    expect_event(
        inputs["keyboard"],
        lambda: api("hid/events/send_key?key=KeyA"),
        lambda kind, code, value: (kind, code, value) == (EV_KEY, KEY_A, 1),
    )
    print("ok: a key press arrives on the target PC")
    expect_event(
        inputs["mouse"],
        lambda: api("hid/events/send_mouse_move?to_x=1000&to_y=2000"),
        lambda kind, code, value: kind == EV_ABS,
    )
    print("ok: a mouse move arrives on the target PC")

    data = os.urandom(8 * 1024 * 1024)
    api(f"msd/write?image={IMAGE}", data)
    api(f"msd/set_params?image={IMAGE}&cdrom=1&rw=0")
    api("msd/set_connected?connected=1")
    check_contents(wait_for("CD-ROM drive", lambda: find_drive("sr*", len(data))), data)
    print("ok: an uploaded ISO file can be read as a CD on the target PC")
    api("msd/set_connected?connected=0")

    # A host doesn't notice a change of the drive type until the USB device is
    # plugged in again. kvmd does that, and it breaks our virtual cable.
    api("msd/set_params?cdrom=0")
    api("msd/set_connected?connected=1")
    wait_for("USB disconnect", lambda: not usb_inputs())
    plug_in()
    check_contents(wait_for("flash drive", lambda: find_drive("sd*", len(data))), data)
    print("ok: in Flash mode, the same file is a flash drive on the target PC")
    wait_for("USB keyboard and mouse", usb_inputs)
    api("msd/set_connected?connected=0")
    api(f"msd/remove?image={IMAGE}")


main()
