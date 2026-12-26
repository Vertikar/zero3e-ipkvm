#!/usr/bin/env python3
"""Tests the LED signal without a real LED.

Runs as root on the booted image, after usb-test.py. Makes a virtual LED with
the kernel's uleds driver, and records when it goes on and off.
"""

import os
import select
import struct
import subprocess
import time

NAME = "green:heartbeat"
PATH = f"/sys/class/leds/{NAME}"


def main():
    led = os.open("/dev/uleds", os.O_RDWR | os.O_NONBLOCK)
    os.write(led, struct.pack("64si", NAME.encode(), 1))
    with open(f"{PATH}/trigger", "w") as file:
        file.write("heartbeat")

    subprocess.run(["systemctl", "restart", "kvm-ready-led"], check=True)
    states = []
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        if select.select([led], [], [], 1)[0]:
            states.append(struct.unpack("i", os.read(led, 4))[0])
        with open(f"{PATH}/trigger") as file:
            if "[default-on]" in file.read() and not select.select([led], [], [], 1)[0]:
                break
    else:
        raise SystemExit(f"FAIL: the LED never stayed on: {states}")
    if states[-6:] != [0, 1, 0, 1, 0, 1]:
        raise SystemExit(f"FAIL: the LED did not flash twice and stay on: {states}")
    print("ok: the LED flashes twice when the KVM is ready, then stays on")


main()
