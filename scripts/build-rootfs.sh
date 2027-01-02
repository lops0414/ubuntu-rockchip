#!/bin/bash
set -eEo pipefail

DOCKERFILE_DIR=""
CONTAINER_SCRIPT=""

trap '
    exit_code=$?
    [ -n "${DOCKERFILE_DIR}" ] && rm -rf "${DOCKERFILE_DIR}" || true
    [ -n "${CONTAINER_SCRIPT}" ] && rm -f "${CONTAINER_SCRIPT}" || true
    if [ $exit_code -ne 0 ]; then
        echo "❌ Host script exited abnormally (exit code: ${exit_code})"
    fi
    exit $exit_code
' EXIT

# Basic configuration
HOST_ROOTFS_ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
TARGET_SERIES="${SERIES:-${SUITE:-plucky}}"
SOURCE_OWNER="${SOURCE_OWNER:-sfqr0414}"
DOCKER_OWNER="${SOURCE_OWNER,,}"
DOCKER_UBUNTU_VERSION="${DOCKER_UBUNTU_VERSION:-${RELEASE_VERSION:-25.04}}"
UBUNTU_IMAGE_COMMIT="${UBUNTU_IMAGE_COMMIT:-HEAD}"
DOCKER_IMAGE="ubuntu-image-builder:${TARGET_SERIES}"
BUILD_DIR="${HOST_ROOTFS_ROOT}/build"

# Definitions directories
DEFINITIONS_DIR_HOST="${HOST_ROOTFS_ROOT}/definitions"
DEFINITIONS_DIR_CONTAINER="/rootfs-build/definitions"

# Require RELEASE_VERSION and FLAVOR (optional: SERIES / SUITE / UBUNTU_IMAGE_COMMIT)
REQUIRED_ENVS=("RELEASE_VERSION" "FLAVOR")
for env in "${REQUIRED_ENVS[@]}"; do
    if [ -z "${!env:-}" ]; then
        echo "ERROR: ${env} environment variable not defined! Please export it from the parent script" >&2
        echo "Example: export RELEASE_VERSION=25.04; export FLAVOR=server" >&2
        exit 1
    fi
done

# Auto-construct key paths
FINAL_TAR_PATH="${BUILD_DIR}/ubuntu-${RELEASE_VERSION}-preinstalled-${FLAVOR}-arm64.rootfs.tar.xz"
TWEAKS_FILE="${DEFINITIONS_DIR_HOST}/tweaks.sh"
YAML_CONFIG_FILENAME="ubuntu-rootfs.yaml"
YAML_CONFIG_FILE_HOST="${DEFINITIONS_DIR_HOST}/${YAML_CONFIG_FILENAME}"

# Check whether target rootfs already exists
if [[ -f "${FINAL_TAR_PATH}" ]]; then
    echo "found rootfs.tar.xz in build directory: ${FINAL_TAR_PATH}"
    exit 0
fi

# Pre-checks before Docker build
if [ ! -f "${TWEAKS_FILE}" ]; then
    echo "ERROR: tweaks.sh not found -> ${TWEAKS_FILE}" >&2
    exit 1
fi

if [ ! -f "${YAML_CONFIG_FILE_HOST}" ]; then
    echo "ERROR: Unified YAML configuration file not found -> ${YAML_CONFIG_FILE_HOST}" >&2
    echo "Please place ${YAML_CONFIG_FILENAME} in ${DEFINITIONS_DIR_HOST}" >&2
    exit 1
fi

if [[ "${FLAVOR}" == x-* ]] || ! grep -Eq "^${FLAVOR}:" "${YAML_CONFIG_FILE_HOST}"; then
    echo "ERROR: FLAVOR=${FLAVOR} is not defined as a top-level entry in ${YAML_CONFIG_FILE_HOST}" >&2
    exit 1
fi

# Clean old artifacts for current build
rm -f "${FINAL_TAR_PATH}"
rm -rf "${BUILD_DIR}/chroot" "${BUILD_DIR}/img"
mkdir -p "${BUILD_DIR}" "${BUILD_DIR}/img"

# Step 1: Docker Build
echo -e "\nStep 1: Docker Build - building image (${DOCKER_IMAGE}, ubuntu-image=${UBUNTU_IMAGE_COMMIT})"
DOCKERFILE_DIR=$(mktemp -d)

docker_build_prepare() {
    (
    run_script() {
        set -e
        apt-get update -y -qq
        if apt-cache policy qemu-user-static 2>/dev/null | grep -q "Candidate:.*[0-9]"; then
            QEMU_PKG="qemu-user-static"
        else
            QEMU_PKG="qemu-user-binfmt"
        fi
        apt-get install -y --no-install-recommends \
            debootstrap schroot "${QEMU_PKG}" binfmt-support util-linux mount \
            procps apt-transport-https ca-certificates git build-essential devscripts \
            debhelper rsync xz-utils curl inotify-tools \
            ubuntu-keyring gnupg

        tmp_dir=$(mktemp -d)
        cd "${tmp_dir}" || exit 1
        if [ "${UBUNTU_IMAGE_COMMIT:-HEAD}" = "HEAD" ]; then
            git clone --depth 1 https://github.com/canonical/ubuntu-image.git
            cd ubuntu-image || exit 1
        else
            mkdir -p ubuntu-image
            cd ubuntu-image || exit 1
            git init
            git remote add origin https://github.com/canonical/ubuntu-image.git
            if git fetch --depth 1 origin "${UBUNTU_IMAGE_COMMIT}"; then
                git checkout --detach FETCH_HEAD
            else
                git fetch origin
                git checkout --detach "${UBUNTU_IMAGE_COMMIT}"
            fi
        fi
        echo "Building ubuntu-image at commit: $(git rev-parse HEAD)"
        touch ubuntu-image.rst
        apt-get build-dep . -y
        dpkg-buildpackage -us -uc -j"$(nproc)"
        apt-get install ../*.deb --assume-yes --allow-downgrades
        apt-mark hold ubuntu-image

        cd /
        rm -rf "${tmp_dir}"
        command -v ubuntu-image || exit 1
    }

    docker_build_file() {
        ARG DOCKER_OWNER=sfqr0414
        ARG UBUNTU_VERSION=25.04
        FROM ghcr.io/${DOCKER_OWNER}/ubuntu:${UBUNTU_VERSION}
        ARG UBUNTU_IMAGE_COMMIT=HEAD
        ENV DEBIAN_FRONTEND=noninteractive
        RUN << EOF 
        ${SUBSTITUTED_SCRIPT} 
EOF
        WORKDIR /rootfs-build
    }

    TEMPLATE_SCRIPT=$(type docker_build_file | extract_body)
    SUBSTITUTED_SCRIPT=$(type run_script | extract_body)
    shopt -u patsub_replacement 2>/dev/null || true
    FINAL_SCRIPT="${TEMPLATE_SCRIPT//\$\{SUBSTITUTED_SCRIPT\}/$SUBSTITUTED_SCRIPT}"
    printf '%s' "$FINAL_SCRIPT" > "${DOCKERFILE_DIR}/Dockerfile"
    )

    docker build \
        --no-cache \
        --pull \
        --progress=plain \
        --build-arg DOCKER_OWNER="${DOCKER_OWNER}" \
        --build-arg UBUNTU_VERSION="${DOCKER_UBUNTU_VERSION}" \
        --build-arg UBUNTU_IMAGE_COMMIT="${UBUNTU_IMAGE_COMMIT}" \
        -t "${DOCKER_IMAGE}" \
        "${DOCKERFILE_DIR}"
    rm -rf "${DOCKERFILE_DIR}"
    DOCKERFILE_DIR=""
}

docker_build_prepare

# Step 2: Docker Run
echo -e "\nStep 2: Docker Run - building Rootfs (Flavor: ${FLAVOR}, Release: ${RELEASE_VERSION})"

CONTAINER_SCRIPT=$(mktemp -p /tmp -t build-rootfs.XXXXXX.sh)
docker_run_prepare() {
    (
    run_script() {
        #!/bin/bash
        set -eEo pipefail

        # Container paths
        BUILD_DIR="/rootfs-build/build"
        DEFINITIONS_DIR_CONTAINER="/rootfs-build/definitions"
        WORK_DEFS_DIR="/tmp/ubuntu-image-defs"

        # Check envs passed to container
        REQUIRED_ENVS=("RELEASE_VERSION" "FLAVOR")
        for env in "${REQUIRED_ENVS[@]}"; do
            if [ -z "${!env:-}" ]; then
                echo "ERROR: ${env} environment variable not passed into container!" >&2
                exit 1
            fi
        done

        # Auto-construct paths
        FINAL_TAR_PATH="${BUILD_DIR}/ubuntu-${RELEASE_VERSION}-preinstalled-${FLAVOR}-arm64.rootfs.tar.xz"
        YAML_CONFIG_FILENAME="ubuntu-rootfs.yaml"
        SOURCE_YAML="${WORK_DEFS_DIR}/${YAML_CONFIG_FILENAME}"
        RENDERED_YAML="${WORK_DEFS_DIR}/ubuntu-rootfs-${FLAVOR}.rendered.yaml"
        TWEAKS_FILE="${WORK_DEFS_DIR}/tweaks.sh"

        # Cleanup
        cleanup() {
            echo -e "\n🔍 Triggering cleanup..."
            pkill inotifywait || true
            rm -rf "${WORK_DEFS_DIR}" || true
            echo "✅ Cleanup done (artifacts preserved in ${BUILD_DIR})"
        }
        trap 'cleanup' EXIT INT TERM QUIT

        # Copy definitions to container-local temp dir to avoid mutating host files
        rm -rf "${WORK_DEFS_DIR}"
        mkdir -p "${WORK_DEFS_DIR}"
        cp -a "${DEFINITIONS_DIR_CONTAINER}/." "${WORK_DEFS_DIR}/"

        # Fix tweaks.sh permissions in working copy
        if [ -f "${TWEAKS_FILE}" ]; then
            chmod +x "${TWEAKS_FILE}"
            chown root:root "${TWEAKS_FILE}"
            echo "✅ Fixed tweaks.sh permissions -> ${TWEAKS_FILE}"
        else
            echo "ERROR: tweaks.sh not found inside container -> ${TWEAKS_FILE}" >&2
            exit 1
        fi

        # Check unified YAML file
        if [ ! -f "${SOURCE_YAML}" ]; then
            echo "ERROR: Unified YAML not found inside container -> ${SOURCE_YAML}" >&2
            exit 1
        fi

        # Render flavor-specific YAML using pure awk (expand anchors & optional series override)
        awk -v flavor="${FLAVOR}" -v series_override="${SERIES:-${SUITE:-}}" '
            function emit_line(line, prefix,    full, ind, name, key_part, i) {
                full = prefix line
                match(full, /^ */)
                ind = substr(full, 1, RLENGTH)

                if (full ~ /^[ ]*<<:[ ]+\*[A-Za-z0-9_-]+[ ]*$/) {
                    name = full
                    sub(/^[ ]*<<:[ ]+\*/, "", name)
                    sub(/[ ]*$/, "", name)
                    if (atype[name] != "block") {
                        printf "ERROR: unknown block anchor *%s\n", name > "/dev/stderr"
                        exit 1
                    }
                    for (i = 1; i <= ablock_n[name]; i++) {
                        emit_line(ablock[name, i], ind)
                    }
                    return
                }

                if (full ~ /^[ ]*[^:#]+:[ ]+\*[A-Za-z0-9_-]+[ ]*$/) {
                    match(full, /:[ ]+\*[A-Za-z0-9_-]+[ ]*$/)
                    key_part = substr(full, 1, RSTART)
                    name = substr(full, RSTART + 1)
                    sub(/^[ ]+\*/, "", name)
                    sub(/[ ]*$/, "", name)
                    if (atype[name] == "scalar") {
                        print key_part " " ascalar[name]
                    } else if (atype[name] == "block") {
                        print key_part
                        for (i = 1; i <= ablock_n[name]; i++) {
                            emit_line(ablock[name, i], ind "  ")
                        }
                    } else {
                        printf "ERROR: unknown anchor *%s\n", name > "/dev/stderr"
                        exit 1
                    }
                    return
                }

                print full
            }

            BEGIN {
                flavor_base = -1
                found_flavor = 0
                out_n = 0
            }

            {
                sub(/\r$/, "")
                if ($0 ~ /^[A-Za-z0-9_-]+:[ ]*$/) {
                    section = $0
                    sub(/:[ ]*$/, "", section)
                    cur_anchor = ""
                    if (section == flavor) {
                        found_flavor = 1
                    }
                    next
                }

                if (section == "x-defaults") {
                    if ($0 ~ /^[ ]*$/ || $0 ~ /^[ ]*#/) {
                        next
                    }
                    match($0, /^ */)
                    indent = RLENGTH
                    if (cur_anchor != "" && indent <= anchor_key_indent) {
                        cur_anchor = ""
                    }
                    if (cur_anchor == "" && match($0, /:[ ]+&[A-Za-z0-9_-]+/)) {
                        sub_amp = substr($0, RSTART)
                        after_amp = substr(sub_amp, index(sub_amp, "&") + 1)
                        if (after_amp ~ /^[A-Za-z0-9_-]+[ ]+[^ ]/) {
                            sp = index(after_amp, " ")
                            aname = substr(after_amp, 1, sp - 1)
                            aval = substr(after_amp, sp + 1)
                            sub(/^[ ]+/, "", aval)
                            sub(/[ ]+$/, "", aval)
                            atype[aname] = "scalar"
                            ascalar[aname] = aval
                        } else {
                            aname = after_amp
                            sub(/[ ]+$/, "", aname)
                            atype[aname] = "block"
                            ablock_n[aname] = 0
                            ablock_base[aname] = -1
                            cur_anchor = aname
                            anchor_key_indent = indent
                        }
                        next
                    }
                    if (cur_anchor != "" && indent > anchor_key_indent) {
                        if (ablock_base[cur_anchor] == -1) {
                            ablock_base[cur_anchor] = indent
                        }
                        ablock_n[cur_anchor]++
                        ablock[cur_anchor, ablock_n[cur_anchor]] = substr($0, ablock_base[cur_anchor] + 1)
                    }
                    next
                }

                if (section == flavor) {
                    if ($0 ~ /^[ ]*$/) {
                        out_lines[++out_n] = ""
                        next
                    }
                    if (flavor_base == -1) {
                        match($0, /^ */)
                        flavor_base = RLENGTH
                    }
                    out_lines[++out_n] = substr($0, flavor_base + 1)
                }
            }

            END {
                if (!found_flavor || flavor ~ /^x-/) {
                    printf "ERROR: FLAVOR=%s not found in YAML\n", flavor > "/dev/stderr"
                    exit 1
                }
                if (series_override != "") {
                    atype["series"] = "scalar"
                    ascalar["series"] = series_override
                }
                while (out_n > 0 && out_lines[out_n] == "") {
                    out_n--
                }
                for (k = 1; k <= out_n; k++) {
                    emit_line(out_lines[k], "")
                }
            }
        ' "${SOURCE_YAML}" > "${RENDERED_YAML}"

        echo "✅ Rendered ubuntu-image YAML (flavor=${FLAVOR}, series=${SERIES:-${SUITE:-<yaml-default>}}):"
        cat "${RENDERED_YAML}"

        # Configure binfmt (ELF64 LE AArch64 header spec: "field:magic:mask")
        u16le() { printf '\\x%02x\\x%02x' "$(($1 & 0xff))" "$((($1 >> 8) & 0xff))"; }
        rep()   { local i; for ((i = 0; i < $2; i++)); do printf '%s' "$1"; done; }

        ELF_AARCH64=(
            "EI_MAG:\x7fELF:$(rep '\xff' 4)"
            'EI_CLASS:\x02:\xff'
            'EI_DATA:\x01:\xff'
            'EI_VERSION:\x01:\xff'
            'EI_OSABI:\x00:\x00'
            "EI_PAD:$(rep '\x00' 8):$(rep '\xff' 8)"
            "e_type:$(u16le 2):\xfe\xff"
            "e_machine:$(u16le 183):\xff\xff"
        )

        AARCH64_MAGIC=""
        AARCH64_MASK=""
        for entry in "${ELF_AARCH64[@]}"; do
            IFS=: read -r _ magic mask <<< "${entry}"
            AARCH64_MAGIC+="${magic}"
            AARCH64_MASK+="${mask}"
        done

        mkdir -p /proc/sys/fs/binfmt_misc
        mount -t binfmt_misc none /proc/sys/fs/binfmt_misc || true
        update-binfmts --package qemu-user-static --install qemu-aarch64 /usr/bin/qemu-aarch64-static \
            --magic "${AARCH64_MAGIC}" \
            --mask "${AARCH64_MASK}" \
            --credentials yes --fix-binary yes
        update-binfmts --enable qemu-aarch64 || true
        QEMU_BIN="/usr/bin/qemu-aarch64-static"
        if [ ! -x "$QEMU_BIN" ]; then QEMU_BIN="$(command -v qemu-aarch64 || true)"; fi
        if [ -z "$QEMU_BIN" ] && [ -x /usr/libexec/qemu-binfmt/aarch64-binfmt-P ]; then QEMU_BIN="/usr/libexec/qemu-binfmt/aarch64-binfmt-P"; fi
        [ -n "$QEMU_BIN" ] && "$QEMU_BIN" --version || echo "ℹ️ using kernel binfmt_misc handler for aarch64"

        # Ensure ubuntu archive keyring is available for debootstrap
        apt-get update -y -qq || true
        apt-get install -y --reinstall ubuntu-keyring debian-archive-keyring gnupg || true
        mkdir -p /usr/share/keyrings

        export DEBOOTSTRAP_OPTS="--keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg"

        mkdir -p /usr/local/bin
        cat > /usr/local/bin/debootstrap <<-'EOF'
			#!/bin/bash
			REAL="/usr/sbin/debootstrap"
			if [ ! -x "$REAL" ]; then
			    REAL="$(command -v debootstrap || true)"
			fi
			EXTRA="${DEBOOTSTRAP_OPTS:-}"
			if [ -n "$EXTRA" ]; then
			    exec $REAL $EXTRA "$@"
			else
			    exec $REAL "$@"
			fi
		EOF
        chmod +x /usr/local/bin/debootstrap
        export PATH="/usr/local/bin:${PATH}"
        echo "✅ Installed debootstrap wrapper at /usr/local/bin/debootstrap"

        # Monitor chroot creation via inotify
        (
            inotifywait -m -r -e CREATE,ISDIR --format '%w%f' "${BUILD_DIR}" | while read -r dir; do
                if [[ "$dir" == "${BUILD_DIR}/chroot" ]]; then
                    echo "✅ Detected chroot creation, waiting for subdirectories to initialize..."
                    until [ -d "${BUILD_DIR}/chroot/usr/bin" ]; do sleep 0.1; done
                    if [ -x /usr/bin/qemu-aarch64-static ]; then
                        cp /usr/bin/qemu-aarch64-static "${BUILD_DIR}/chroot/usr/bin/"
                        chmod +x "${BUILD_DIR}/chroot/usr/bin/qemu-aarch64-static"
                    fi
                    echo "✅ qemu copied to chroot"
                    pkill inotifywait || true
                    exit 0
                fi
            done
        ) &
        MONITOR_PID=$!

        # Run ubuntu-image with rendered YAML
        echo "🚀 Running ubuntu-image build (YAML: ${RENDERED_YAML})..."
        if ! ubuntu-image --debug \
            --workdir "${BUILD_DIR}" \
            --output-dir "${BUILD_DIR}/img" \
            classic "${RENDERED_YAML}"; then
            echo -e "\n❌ ubuntu-image execution failed"
            [ -f "${BUILD_DIR}/chroot/debootstrap/debootstrap.log" ] && cat "${BUILD_DIR}/chroot/debootstrap/debootstrap.log" || echo "debootstrap log not found"
            [ -f "${BUILD_DIR}/img/build.log" ] && cat "${BUILD_DIR}/img/build.log" || echo "ubuntu-image log not found"
            exit 1
        fi

        # Stop monitor if still alive
        pkill inotifywait || true
        if ps -p "${MONITOR_PID}" > /dev/null 2>&1; then
            wait "${MONITOR_PID}" || true
        fi

        echo "📦 Packaging rootfs (Release: ${RELEASE_VERSION}, Flavor: ${FLAVOR})..."
        tar -cf - \
            -p \
            --sort=name \
            --xattrs \
            --exclude={var/lib/apt/lists/*,var/cache/apt/*,var/cache/debconf/*,tmp/*,var/tmp/*,usr/share/locale/*,var/log/*,swapfile,lost+found} \
            -C "${BUILD_DIR}/chroot" . \
            | xz -9 -e -T0 --memlimit=80% --block-size=128MiB > "${FINAL_TAR_PATH}"

        # Verify artifact
        echo -e "\n🔍 Verify artifact:"
        ls -lh "${FINAL_TAR_PATH}"
        echo "🎉 Build successful! Artifact path: ${FINAL_TAR_PATH}"
    }

    SUBSTITUTED_SCRIPT=$(type run_script | extract_body)
    printf '%s' "${SUBSTITUTED_SCRIPT}" > "${CONTAINER_SCRIPT}"
    )

    # Run container: pass RELEASE_VERSION, FLAVOR and optional SUITE/SERIES
    docker run --rm -i \
        --privileged \
        --cap-add=ALL \
        -e RELEASE_VERSION="${RELEASE_VERSION}" \
        -e FLAVOR="${FLAVOR}" \
        -e SUITE="${SUITE:-}" \
        -e SERIES="${SERIES:-}" \
        -v "${HOST_ROOTFS_ROOT}:/rootfs-build" \
        -v "${BUILD_DIR}:/rootfs-build/build" \
        -v "${CONTAINER_SCRIPT}:/tmp/run-script.sh:ro" \
        "${DOCKER_IMAGE}" \
        /bin/bash /tmp/run-script.sh

    rm -f "${CONTAINER_SCRIPT}"
    CONTAINER_SCRIPT=""
}

docker_run_prepare

# Host verification
set +x
if [ -f "${FINAL_TAR_PATH}" ]; then
    echo -e "\n----------------------------------------"
    echo "🎉 Overall build succeeded!"
    echo "📁 Artifact path: ${FINAL_TAR_PATH}"
    echo "📏 Artifact size: $(du -sh "${FINAL_TAR_PATH}" | awk '{print $1}')"
    echo "✅ Release: ${RELEASE_VERSION} | Flavor: ${FLAVOR} | Series: ${TARGET_SERIES} | ubuntu-image: ${UBUNTU_IMAGE_COMMIT}"
    echo "----------------------------------------"
else
    echo -e "\n❌ Build failed: artifact not produced" >&2
    ls -la "${BUILD_DIR}/"
    exit 1
fi

trap - EXIT INT TERM QUIT

