#!/usr/bin/env bash
# Tests for ../install.sh with a stubbed systemctl, temp dirs and the real pinned Vector tarball.
# Run: bash tests/install_test.sh   (exit 3 = the pinned tarball could not be fetched)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "${HERE}/.." && pwd)"
PASS=0; FAIL=0
ok() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL ($1): want [$3] got [$2]"; fi; }

# shellcheck disable=SC1090
source <(grep -E '^(VERSION|TARGET|SHA256)=' "${SRC}/vector.pin")
TGZ="${HERE}/.bin/vector-${VERSION}.tgz"
if [ ! -f "${TGZ}" ] || [ "$(sha256sum "${TGZ}" | awk '{print $1}')" != "${SHA256}" ]; then
    mkdir -p "${HERE}/.bin"
    curl -sSfL -m 300 -o "${TGZ}" "https://packages.timber.io/vector/${VERSION}/vector-${VERSION}-${TARGET}.tar.gz" \
        || { echo "install_test: cannot fetch the pinned tarball"; exit 3; }
fi

T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
cp -r "${SRC}/." "${T}/src"; rm -rf "${T}/src/tests"
cat > "${T}/systemctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$(dirname "$0")/calls"
EOF
chmod +x "${T}/systemctl"
export LS_ROOT="${T}/opt" LS_DATA="${T}/data" UNIT_DIR="${T}/units" SYSTEMCTL="${T}/systemctl" \
       REQUIRE_ROOT=0 VECTOR_TARBALL="${TGZ}"
mkdir -p "${UNIT_DIR}"
TOKEN="$(printf 'f%.0s' {1..64})"
run() { bash "${T}/src/install.sh" "$@" >"${T}/out" 2>&1; echo $?; }
calls() { cat "${T}/calls" 2>/dev/null | tr '\n' ';'; rm -f "${T}/calls"; }

ok "no token on first install: refused"   "$(VL_INGEST_TOKEN= run)" "1"
ok "  says why"                            "$(grep -c 'no VL_INGEST_TOKEN' "${T}/out")" "1"
calls >/dev/null

ok "first install exits 0"                 "$(VL_INGEST_TOKEN="${TOKEN}" run)" "0"
ok "  binary is the pinned version"        "$("${LS_ROOT}/bin/vector" --version | grep -c "vector ${VERSION} ")" "1"
ok "  env file is 0600"                    "$(stat -c %a "${LS_ROOT}/config/vector.env")" "600"
ok "  env file holds the token"            "$(grep -c "^VL_INGEST_TOKEN=${TOKEN}$" "${LS_ROOT}/config/vector.env")" "1"
ok "  env allows interpolation"            "$(grep -c '^VECTOR_DANGEROUSLY_ALLOW_ENV_VAR_INTERPOLATION=true$' "${LS_ROOT}/config/vector.env")" "1"
ok "  config copied"                       "$(cmp -s "${SRC}/vector.yaml" "${LS_ROOT}/config/vector.yaml" && echo y)" "y"
ok "  unit rendered with real paths"       "$(grep -c "ExecStart=${LS_ROOT}/bin/vector --config ${LS_ROOT}/config/vector.yaml" "${UNIT_DIR}/pb-logship.service")" "1"
ok "  unit keeps only DAC_READ_SEARCH"     "$(grep -c '^CapabilityBoundingSet=CAP_DAC_READ_SEARCH$' "${UNIT_DIR}/pb-logship.service")" "1"
ok "  daemon-reload, enable, restart"      "$(calls)" "daemon-reload;enable pb-logship.service;restart pb-logship.service;"
ok "  token never printed"                 "$(grep -c "${TOKEN}" "${T}/out")" "0"

ok "re-run without token exits 0"          "$(VL_INGEST_TOKEN= run)" "0"
ok "  token kept"                          "$(grep -c "^VL_INGEST_TOKEN=${TOKEN}$" "${LS_ROOT}/config/vector.env")" "1"
ok "  no change: start, no restart"        "$(calls)" "enable pb-logship.service;start pb-logship.service;"

echo "# a comment change" >> "${T}/src/vector.yaml"
ok "config change exits 0"                 "$(run)" "0"
ok "  config change restarts"              "$(calls)" "enable pb-logship.service;restart pb-logship.service;"

cp "${LS_ROOT}/config/vector.yaml" "${T}/good.yaml"
printf 'transforms:\n  bad:\n    type: remap\n    inputs: [journal]\n    source: "this is not vrl ((("\n' >> "${T}/src/vector.yaml"
ok "invalid config is refused"             "$(run)" "1"
ok "  installed config untouched"          "$(cmp -s "${T}/good.yaml" "${LS_ROOT}/config/vector.yaml" && echo y)" "y"
ok "  no restart on refusal"               "$(calls)" ""
cp "${T}/good.yaml" "${T}/src/vector.yaml"

rm -f "${LS_ROOT}/bin/vector"
printf 'not vector' > "${T}/bad.tgz"
ok "tarball with wrong SHA256 is refused"  "$(VECTOR_TARBALL="${T}/bad.tgz" run)" "1"
ok "  says why"                            "$(grep -c 'SHA256 mismatch' "${T}/out")" "1"
calls >/dev/null

ok "--remove exits 0"                      "$(run --remove)" "0"
ok "  unit file removed"                   "$([ -e "${UNIT_DIR}/pb-logship.service" ] && echo y || echo n)" "n"
ok "  disabled and stopped"                "$(calls)" "disable --now pb-logship.service;daemon-reload;"

echo "logship install: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" = 0 ]
