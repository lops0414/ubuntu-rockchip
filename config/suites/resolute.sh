# shellcheck shell=bash

export RELEASE_NAME="Ubuntu 26.04 LTS (Resolute Raccoon)"
export RELEASE_VERSION="26.04"

export KERNEL_REPO="https://github.com/lops0414/linux-rockchip.git"
export KERNEL_BRANCH="armbian-import"
export KERNEL_FLAVOR="rockchip"

# Set to "true" to explicitly skip this suite in CI (default: false)
export SKIP_BUILD="false"
