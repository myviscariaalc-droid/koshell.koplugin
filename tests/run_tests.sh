#!/usr/bin/env bash
# Run the portable bridge tests and the Linux/LuaJIT plugin and installer tests.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"
bridge_dir="${root}/koshell-bridge"

for tool in python3 luajit openssl curl timeout; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        printf 'Required test tool missing: %s\n' "${tool}" >&2
        exit 2
    fi
done
export LC_ALL=C PYTHONDONTWRITEBYTECODE=1
export KOSHELL_PLUGIN_DIR="${root}/koshell.koplugin"

printf '\n=== Lua syntax ===\n'
while IFS= read -r -d '' file; do
    KOSHELL_CHECK_FILE="${file}" luajit -e 'assert(loadfile(os.getenv("KOSHELL_CHECK_FILE")))'
done < <(find "${KOSHELL_PLUGIN_DIR}" "${here}/lua" -name '*.lua' -print0)

printf '\n=== Bridge and installer tests ===\n'
(cd "${bridge_dir}" && timeout 300 python3 -m unittest discover -s tests)
timeout 120 python3 "${here}/test_plugin_installer.py"
timeout 60 python3 "${here}/test_tls.py"

scratch="$(mktemp -d /tmp/koshell-test.XXXXXX)"
bridge_pid=""
llm_pid=""
cleanup() {
    result=$?
    trap - EXIT
    if [ -n "${bridge_pid}" ]; then
        kill "${bridge_pid}" 2>/dev/null || true
        wait "${bridge_pid}" 2>/dev/null || true
    fi
    if [ -n "${llm_pid}" ]; then
        kill "${llm_pid}" 2>/dev/null || true
        wait "${llm_pid}" 2>/dev/null || true
    fi
    if [ "${result}" -ne 0 ]; then
        tail -n 40 "${scratch}/bridge.log" "${scratch}/llm.log" >&2 || true
    fi
    rm -rf "${scratch}"
    exit "${result}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export KOSHELL_TEST_WORKSPACE="${scratch}/workspace"
export KOSHELL_TEST_SETTINGS="${scratch}/settings"
export KOSHELL_BRIDGE_TOKEN="koshell-test-token"
mkdir -p "${KOSHELL_TEST_WORKSPACE}" "${KOSHELL_TEST_SETTINGS}"

printf '\n=== Local integration fixtures ===\n'
KOSHELL_STATE_FILE="${scratch}/bridge-state.json" \
python3 -u "${bridge_dir}/shell_bridge.py" \
    --host 127.0.0.1 --port 0 --token "${KOSHELL_BRIDGE_TOKEN}" \
    --cwd "${KOSHELL_TEST_WORKSPACE}" --timeout 30 \
    --audit-log "${scratch}/audit.jsonl" --sessions-dir "${scratch}/sessions" \
    > "${scratch}/bridge.log" 2>&1 &
bridge_pid=$!
python3 -u "${here}/fake_llm.py" --host 127.0.0.1 --port 0 > "${scratch}/llm.log" 2>&1 &
llm_pid=$!

wait_for_url() {
    local pid="$1" log="$2" pattern="$3" url
    for _ in {1..80}; do
        url="$(sed -nE "${pattern}" "${log}")"
        if [ -n "${url}" ]; then
            printf '%s\n' "${url}"
            return 0
        fi
        kill -0 "${pid}" 2>/dev/null || break
        sleep 0.25
    done
    printf 'Test server failed to announce its listening port: %s\n' "${log}" >&2
    return 1
}
KOSHELL_BRIDGE_URL="$(wait_for_url "${bridge_pid}" "${scratch}/bridge.log" \
    's/.*listening on (127\.0\.0\.1:[0-9]+)$/http:\/\/\1/p')"
KOSHELL_LLM_URL="$(wait_for_url "${llm_pid}" "${scratch}/llm.log" \
    's/^fake LLM on (http:\/\/127\.0\.0\.1:[0-9]+)$/\1/p')"
export KOSHELL_BRIDGE_URL KOSHELL_LLM_URL
curl --fail --silent --show-error --max-time 5 -o /dev/null -H "Authorization: Bearer ${KOSHELL_BRIDGE_TOKEN}" "${KOSHELL_BRIDGE_URL}/health"
curl --fail --silent --show-error --max-time 5 -o /dev/null "${KOSHELL_LLM_URL}/health"

printf '\n=== Plugin and integration tests ===\n'
timeout 600 luajit "${here}/lua/run_tests.lua"
