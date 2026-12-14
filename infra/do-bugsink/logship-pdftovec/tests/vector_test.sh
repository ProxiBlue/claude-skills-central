#!/usr/bin/env bash
# Real-binary checks of ../vector.yaml: `vector validate --no-environment` + the embedded `vector test`s.
# Run: bash tests/vector_test.sh   (exit 3 = could not fetch the pinned binary)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
"${HERE}/get-vector.sh" >/dev/null 2>&1 || { echo "vector_test: cannot fetch pinned vector binary"; exit 3; }
V="${HERE}/.bin/vector"; Y="${HERE}/../vector.yaml"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export VECTOR_DATA_DIR="${T}" VL_INGEST_URL="http://127.0.0.1:9/insert/jsonline" VL_INGEST_TOKEN=x \
       VECTOR_DANGEROUSLY_ALLOW_ENV_VAR_INTERPOLATION=true
PASS=0; FAIL=0
ok() { if eval "$2"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1"; fi; }
OUT="$("${V}" validate --no-environment "${Y}" 2>&1)"
ok "validate: config + VRL compile" 'grep -q Validated <<<"${OUT}"'
OUT="$("${V}" test "${Y}" 2>&1)"
ok "embedded tests: none failed"    '! grep -qiE "failed" <<<"${OUT}"'
ok "embedded tests: all 9 ran"      '[ "$(grep -c "\.\.\. passed" <<<"${OUT}")" -ge 9 ]'
[ "${FAIL}" = 0 ] || echo "${OUT}" | tail -30
echo "logship vector: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" = 0 ]
