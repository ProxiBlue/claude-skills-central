#!/usr/bin/env bash
# Idempotent installer: Vector log shipping for pdf2vec prod on the bugsink droplet.
# Lucas 2026-12-08: "yes add log shipping". Tenant 3:3 (pdftovec prod) in VictoriaLogs.
#
# Run as root on the droplet from a copy of this directory:
#   VL_INGEST_TOKEN=<LOGS_W_PDFTOVEC_PROD> bash install.sh     # first install
#   bash install.sh                                           # later: config/binary updates
#
# Installs the pinned Vector (vector.pin, SHA256-checked) to /opt/pb-logship/bin, the config,
# a 0600 env file (token kept from the last run unless VL_INGEST_TOKEN is given) and the
# systemd unit pb-logship. Validates the config with the real binary before switching; restarts
# only when something changed. Kill switch: `bash install.sh --remove`.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LS_ROOT="${LS_ROOT:-/opt/pb-logship}"
LS_DATA="${LS_DATA:-/var/lib/pb-logship}"
UNIT_DIR="${UNIT_DIR:-/etc/systemd/system}"
SYSTEMCTL="${SYSTEMCTL:-systemctl}"
REQUIRE_ROOT="${REQUIRE_ROOT:-1}"
VL_INGEST_URL="${VL_INGEST_URL:-https://logs.proxiblue.com.au/insert/jsonline}"
VECTOR_TARBALL="${VECTOR_TARBALL:-}"   # tests: a local tarball instead of the download

UNIT=pb-logship.service
BIN="${LS_ROOT}/bin/vector"
CONF="${LS_ROOT}/config"
ENVF="${CONF}/vector.env"

die() { echo "logship install: $*" >&2; exit 1; }
[ "${REQUIRE_ROOT}" = 1 ] && [ "$(id -u)" -ne 0 ] && die "must run as root"

if [ "${1:-}" = "--remove" ]; then
    "${SYSTEMCTL}" disable --now "${UNIT}" >/dev/null 2>&1 || true
    rm -f "${UNIT_DIR}/${UNIT}"
    "${SYSTEMCTL}" daemon-reload >/dev/null 2>&1 || true
    echo "logship install: pb-logship stopped and removed (data in ${LS_DATA} kept)"
    exit 0
fi

# shellcheck disable=SC1090
source <(grep -E '^(VERSION|TARGET|SHA256)=' "${HERE}/vector.pin")
[ -n "${VERSION:-}" ] && [ -n "${TARGET:-}" ] && [ -n "${SHA256:-}" ] || die "vector.pin incomplete"

umask 022
mkdir -p "${LS_ROOT}/bin" "${CONF}" "${LS_DATA}"
changed=0

if ! { [ -x "${BIN}" ] && "${BIN}" --version 2>/dev/null | grep -q "vector ${VERSION} "; }; then
    tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT
    if [ -n "${VECTOR_TARBALL}" ]; then
        cp "${VECTOR_TARBALL}" "${tmp}/v.tgz"
    else
        curl -sSfL -m 300 -o "${tmp}/v.tgz" \
            "https://packages.timber.io/vector/${VERSION}/vector-${VERSION}-${TARGET}.tar.gz"
    fi
    [ "$(sha256sum "${tmp}/v.tgz" | awk '{print $1}')" = "${SHA256}" ] || die "vector tarball SHA256 mismatch"
    tar -xzf "${tmp}/v.tgz" -C "${tmp}" "./vector-${TARGET}/bin/vector"
    install -m 0755 "${tmp}/vector-${TARGET}/bin/vector" "${BIN}.new"
    mv -f "${BIN}.new" "${BIN}"
    changed=1
fi

# Env file: the token is a secret, so 0600 and never echoed. Kept across runs.
old_token=""
[ -f "${ENVF}" ] && old_token="$(grep -E '^VL_INGEST_TOKEN=' "${ENVF}" | cut -d= -f2- || true)"
token="${VL_INGEST_TOKEN:-${old_token}}"
[ -n "${token}" ] || die "no VL_INGEST_TOKEN given and none installed yet"
new_env="$(mktemp)"
chmod 600 "${new_env}"
{
    echo "VL_INGEST_URL=${VL_INGEST_URL}"
    echo "VL_INGEST_TOKEN=${token}"
    echo "VECTOR_DATA_DIR=${LS_DATA}"
    # The sink URI and token come from this file; Vector 0.58 needs this to interpolate them.
    echo "VECTOR_DANGEROUSLY_ALLOW_ENV_VAR_INTERPOLATION=true"
} > "${new_env}"

# Validate the candidate config with the real binary and the real env before switching.
( set -a; . "${new_env}"; set +a; "${BIN}" validate --no-environment "${HERE}/vector.yaml" >/dev/null ) \
    || { rm -f "${new_env}"; die "vector validate failed; nothing switched"; }

if ! cmp -s "${new_env}" "${ENVF}" 2>/dev/null; then mv -f "${new_env}" "${ENVF}"; changed=1; else rm -f "${new_env}"; fi
chmod 600 "${ENVF}"
if ! cmp -s "${HERE}/vector.yaml" "${CONF}/vector.yaml"; then install -m 0644 "${HERE}/vector.yaml" "${CONF}/vector.yaml"; changed=1; fi

rendered="$(sed -e "s#__LS_ROOT__#${LS_ROOT}#g" -e "s#__LS_DATA__#${LS_DATA}#g" "${HERE}/pb-logship.service")"
if [ "${rendered}" != "$(cat "${UNIT_DIR}/${UNIT}" 2>/dev/null)" ]; then
    printf '%s\n' "${rendered}" > "${UNIT_DIR}/${UNIT}"
    "${SYSTEMCTL}" daemon-reload
    changed=1
fi

"${SYSTEMCTL}" enable "${UNIT}" >/dev/null 2>&1
if [ "${changed}" = 1 ]; then
    "${SYSTEMCTL}" restart "${UNIT}"
    echo "logship install: pb-logship (re)started (vector ${VERSION})"
else
    "${SYSTEMCTL}" start "${UNIT}"
    echo "logship install: no change (vector ${VERSION})"
fi
