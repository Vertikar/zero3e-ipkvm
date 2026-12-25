#!/bin/bash
# Called by the Armbian build framework inside the image's chroot.
# Arguments: RELEASE LINUXFAMILY BOARD BUILD_DESKTOP ARCH
set -euo pipefail

exec /bin/bash /tmp/overlay/install.sh
