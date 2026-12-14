#!/usr/bin/env bash
# Downloads the pinned Vector binary (infra/do-bugsink/logship-pdftovec/vector.pin) into
# infra/do-bugsink/logship-pdftovec/tests/.bin/vector, verifying its SHA256 against the pin.
# No-op if a binary matching the pinned version is already present.
#
# vector.pin is the single source of truth for VERSION/TARGET/SHA256 — read
# by this script AND by the live installer (infra/do-bugsink/logship-pdftovec/install.sh).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIN_FILE="${SCRIPT_DIR}/../vector.pin"
BIN_DIR="${SCRIPT_DIR}/.bin"
BIN_PATH="${BIN_DIR}/vector"

if [[ ! -f "${PIN_FILE}" ]]; then
    echo "get-vector.sh: pin file not found: ${PIN_FILE}" >&2
    exit 1
fi

# shellcheck disable=SC1090
source <(grep -E '^(VERSION|TARGET|SHA256)=' "${PIN_FILE}")

if [[ -z "${VERSION:-}" || -z "${TARGET:-}" || -z "${SHA256:-}" ]]; then
    echo "get-vector.sh: vector.pin missing VERSION/TARGET/SHA256" >&2
    exit 1
fi

if [[ -x "${BIN_PATH}" ]]; then
    if "${BIN_PATH}" --version 2>/dev/null | grep -q "vector ${VERSION} "; then
        exit 0
    fi
fi

mkdir -p "${BIN_DIR}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

TARBALL="${TMP_DIR}/vector.tar.gz"
URL="https://packages.timber.io/vector/${VERSION}/vector-${VERSION}-${TARGET}.tar.gz"

echo "get-vector.sh: downloading ${URL}" >&2
curl -sSL -o "${TARBALL}" "${URL}"

ACTUAL_SHA256="$(sha256sum "${TARBALL}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA256}" != "${SHA256}" ]]; then
    echo "get-vector.sh: SHA256 mismatch for ${URL}" >&2
    echo "get-vector.sh: expected ${SHA256}, got ${ACTUAL_SHA256}" >&2
    exit 1
fi

tar -xzf "${TARBALL}" -C "${TMP_DIR}" "./vector-${TARGET}/bin/vector"
cp "${TMP_DIR}/vector-${TARGET}/bin/vector" "${BIN_PATH}"
chmod +x "${BIN_PATH}"

"${BIN_PATH}" --version
