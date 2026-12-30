#!/usr/bin/env bash
set -euo pipefail

ZIG_VERSION="0.17.1"
ZIG_ARCH="x86_64-linux"
ZIG_NAME="zig-${ZIG_ARCH}-${ZIG_VERSION}"
ZIG_TAR="${ZIG_NAME}.tar.xz"
ZIG_URL="https://ziglang.org/download/${ZIG_VERSION}/${ZIG_TAR}"
ZIG_SHA256="3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS="${ROOT}/.tools"
ZIG_DIR="${TOOLS}/${ZIG_NAME}"

if [[ -x "${ZIG_DIR}/zig" ]]; then
    echo "Zig ${ZIG_VERSION} already installed at ${ZIG_DIR}/zig"
    exit 0
fi

mkdir -p "${TOOLS}"
TAR_PATH="${TOOLS}/${ZIG_TAR}"

echo "Downloading ${ZIG_URL}..."
curl -fL --retry 3 -o "${TAR_PATH}" "${ZIG_URL}"

echo "Verifying SHA-256..."
echo "${ZIG_SHA256}  ${TAR_PATH}" | sha256sum -c -

echo "Extracting to ${TOOLS}..."
tar -xJf "${TAR_PATH}" -C "${TOOLS}"
rm -f "${TAR_PATH}"
ln -sfn "${ZIG_DIR}/zig" "${TOOLS}/zig"

echo "Installed: $("${TOOLS}/zig" version)"
