#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: ./setup_pi.sh [--no-service|--run|--status|--token] [options]
  --user USER        Non-root service account (default: the invoking user)
  --host ADDRESS     IPv4 listen address (default: 127.0.0.1)
  --port PORT        Listen port (default: 8788)
  --workdir PATH     Workspace inside the service user's home
  --project NAME     Workspace relative to the service user's home
  --search PROVIDER  Select the bridge's web-search provider
  --no-service       Copy files and create configuration without systemd
  --run              Prepare the local installation and run in this terminal
  --status           Check the bridge
  --token            Show the bridge address and its shared token

Service installation needs sudo on a Linux system using systemd.
HELP
}

die() { printf 'KOShell setup: %s\n' "$*" >&2; exit 1; }

SERVICE_USER="${SUDO_USER:-$(id -un)}"
PORT=""
HOST=""
WORKDIR=""
PROJECT=""
SEARCH_PROVIDER=""
ACTION="service"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

while [ $# -gt 0 ]; do
    case "$1" in
        --user|--port|--host|--workdir|--cwd|--dir|--project|--search)
            [ $# -ge 2 ] && [[ "$2" != --* ]] || die "$1 requires a value"
            case "$1" in
                --user) SERVICE_USER="$2" ;;
                --port) PORT="$2" ;;
                --host) HOST="$2" ;;
                --workdir|--cwd|--dir) WORKDIR="$2" ;;
                --project) PROJECT="$2" ;;
                --search) SEARCH_PROVIDER="$2" ;;
            esac
            shift 2 ;;
        --no-service) ACTION="install"; shift ;;
        --run) ACTION="run"; shift ;;
        --status) ACTION="status"; shift ;;
        --token) ACTION="token"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1";;
    esac
done

PYTHON="$(command -v python3)" || die "Python 3.9 or newer is required"
"${PYTHON}" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else "KOShell needs Python 3.9 or newer")'

SERVICE_UID="$(id -u "${SERVICE_USER}" 2>/dev/null)" || die "unknown user: ${SERVICE_USER}"
[ "${SERVICE_UID}" != 0 ] || die "choose a non-root account with --user"
HOME_DIR="$("${PYTHON}" -c 'import pwd, sys; print(pwd.getpwnam(sys.argv[1]).pw_dir)' "${SERVICE_USER}")"
[ -d "${HOME_DIR}" ] || die "home directory does not exist: ${HOME_DIR}"
TARGET_DIR="${HOME_DIR}/koshell-bridge"
TOKEN_FILE="${HOME_DIR}/.koshell-token"
POLICY_FILE="${HOME_DIR}/koshell-policy.json"

if [[ "${ACTION}" == status || "${ACTION}" == token ]]; then
    args=("--user" "${SERVICE_USER}")
    if [ -n "${HOST}" ]; then args+=("--host" "${HOST}"); fi
    if [ -n "${PORT}" ]; then args+=("--port" "${PORT}"); fi
    exec "${PYTHON}" "${SCRIPT_DIR}/koshell" "${ACTION}" "${args[@]}"
fi

"${PYTHON}" - "${HOST}" "${PORT}" <<'PY'
import re
import sys

host, port = sys.argv[1:]
if host and not re.fullmatch(r"[A-Za-z0-9_.-]+", host):
    raise SystemExit("KOShell setup: --host must be an IPv4 address or hostname")
if port and (not re.fullmatch(r"[0-9]{1,5}", port) or not 1 <= int(port) <= 65535):
    raise SystemExit("KOShell setup: --port must be from 1 to 65535")
PY

if [ "${ACTION}" = service ]; then
    [ "$(id -u)" = 0 ] || die "service installation needs sudo; use --no-service or --run for local use"
    command -v systemctl >/dev/null && [ -d /run/systemd/system ] ||
        die "systemd is required for a service; use --no-service or --run on this machine"
    command -v runuser >/dev/null || die "runuser is required for service installation"

    # The target account owns its configuration and program files. Install
    # and validate them as that account, even when creating a root-owned unit.
    args=("--no-service" "--user" "${SERVICE_USER}")
    if [ -n "${HOST}" ]; then args+=("--host" "${HOST}"); fi
    if [ -n "${PORT}" ]; then args+=("--port" "${PORT}"); fi
    if [ -n "${WORKDIR}" ]; then args+=("--workdir" "${WORKDIR}"); fi
    if [ -n "${PROJECT}" ]; then args+=("--project" "${PROJECT}"); fi
    if [ -n "${SEARCH_PROVIDER}" ]; then args+=("--search" "${SEARCH_PROVIDER}"); fi
    runuser -u "${SERVICE_USER}" -- bash "${SCRIPT_DIR}/setup_pi.sh" "${args[@]}"
    "${PYTHON}" - "${SCRIPT_DIR}" "${SERVICE_USER}" "${TARGET_DIR}" "${HOST}" "${PORT}" \
        "${POLICY_FILE}" "${TOKEN_FILE}" <<'PY'
import json
import os
import sys
import tempfile
from pathlib import Path

source, user, directory, host, port, policy, token = sys.argv[1:]
unit_path = Path("/etc/systemd/system/koshell-bridge.service")
defaults = Path("/etc/default/koshell-bridge")
template = (Path(source) / "koshell-bridge.service").read_text(encoding="utf-8")
escaped_dir = directory.replace("%", "%%")
unit = (template.replace("User=pi", "User=" + user)
        .replace("WorkingDirectory=/home/pi/koshell-bridge",
                 "WorkingDirectory=" + escaped_dir)
        .replace("file:/home/pi/koshell-bridge/README.md",
                 "file:" + escaped_dir.replace(" ", "%20") + "/README.md")
        .replace("/home/pi/koshell-bridge/shell_bridge.py",
                 json.dumps(escaped_dir + "/shell_bridge.py", ensure_ascii=False)))
lines = defaults.read_text(encoding="utf-8").splitlines() if defaults.exists() else []
values = {
    "KOSHELL_HOST": (host, "127.0.0.1"),
    "KOSHELL_PORT": (port, "8788"),
    # Config/token paths are derived from the selected user, so they are
    # always rewritten: preserving a previous user's paths would run the
    # new unit against the old account's policy and token.
    "KOSHELL_CONFIG": (policy, policy),
    "KOSHELL_TOKEN_FILE": (token, token),
}
for name, (override, fallback) in values.items():
    matches = [i for i, line in enumerate(lines) if line.strip().startswith(name + "=")]
    if matches and not override:
        continue
    for i in reversed(matches):
        del lines[i]
    lines.append(name + "=" + json.dumps(override or fallback, ensure_ascii=False))

for path, contents in ((unit_path, unit), (defaults, "\n".join(lines) + "\n")):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", encoding="utf-8",
                                     delete=False) as handle:
        handle.write(contents)
        os.fchmod(handle.fileno(), 0o644)
    try:
        os.replace(handle.name, path)
    finally:
        Path(handle.name).unlink(missing_ok=True)
PY
    systemctl daemon-reload
    systemctl enable koshell-bridge.service
    systemctl restart koshell-bridge.service
    systemctl --no-pager status koshell-bridge.service
    exit 0
fi

[ "$(id -u)" = "${SERVICE_UID}" ] || die "run ${ACTION} as ${SERVICE_USER}"
mkdir -p "${TARGET_DIR}"
for file in shell_bridge.py agent_tools.py README.md koshell-bridge.service koshell-bridge.default koshell-policy.json; do
    if ! [ "${SCRIPT_DIR}/${file}" -ef "${TARGET_DIR}/${file}" ]; then
        install -m 0644 "${SCRIPT_DIR}/${file}" "${TARGET_DIR}/${file}"
    fi
done
for file in koshell setup_pi.sh; do
    if ! [ "${SCRIPT_DIR}/${file}" -ef "${TARGET_DIR}/${file}" ]; then
        install -m 0755 "${SCRIPT_DIR}/${file}" "${TARGET_DIR}/${file}"
    fi
done
if [ -d "${SCRIPT_DIR}/tests" ] && ! [ "${SCRIPT_DIR}/tests" -ef "${TARGET_DIR}/tests" ]; then
    mkdir -p "${TARGET_DIR}/tests"
    install -m 0644 "${SCRIPT_DIR}"/tests/*.py "${TARGET_DIR}/tests/"
fi

"${PYTHON}" - "${TARGET_DIR}" "${HOME_DIR}" "${POLICY_FILE}" "${TOKEN_FILE}" \
    "${WORKDIR}" "${PROJECT}" "${SEARCH_PROVIDER}" <<'PY'
import json
import os
import secrets
import sys
import tempfile
from pathlib import Path

directory, home, policy_path, token_path, workspace, project, provider = sys.argv[1:]
sys.path.insert(0, directory)
from agent_tools import SEARCH_PROVIDERS
from shell_bridge import load_config

home_dir = Path(home).resolve()
policy_file = Path(policy_path)
if not workspace and project:
    workspace = str(home_dir / project)
if workspace.startswith("~/"):
    workspace = str(home_dir / workspace[2:])
elif workspace == "~":
    workspace = str(home_dir)
new_workspace = (home_dir / workspace).resolve() if workspace else None
if new_workspace is not None and not new_workspace.is_relative_to(home_dir):
    raise SystemExit("KOShell setup: --workdir must stay within " + str(home_dir))

provider = provider.lower()
if provider and provider not in SEARCH_PROVIDERS:
    raise SystemExit("KOShell setup: unknown search provider " + provider
                     + " (choose from " + ", ".join(SEARCH_PROVIDERS) + ")")

source_policy = policy_file if policy_file.exists() else Path(directory) / "koshell-policy.json"
policy = json.loads(source_policy.read_text(encoding="utf-8"))
if not isinstance(policy, dict):
    raise SystemExit("KOShell setup: policy must contain a JSON object")
if new_workspace is not None:
    new_workspace.mkdir(parents=True, exist_ok=True)
    policy["cwd"] = str(new_workspace)
    roots = policy.get("allowed_dirs") or ["~"]
    if "~" not in roots and str(new_workspace) not in roots:
        policy["allowed_dirs"] = [*roots, str(new_workspace)]
if provider:
    search = policy.setdefault("search", {})
    if not isinstance(search, dict):
        raise SystemExit("KOShell setup: search policy must contain a JSON object")
    search["provider"] = provider

if not policy_file.exists() or new_workspace is not None or provider:
    with tempfile.NamedTemporaryFile(dir=home_dir, mode="w", encoding="utf-8",
                                     delete=False) as handle:
        json.dump(policy, handle, indent=2)
        handle.write("\n")
    try:
        load_config(handle.name)
        os.replace(handle.name, policy_file)
    finally:
        Path(handle.name).unlink(missing_ok=True)
else:
    load_config(policy_file)

token_file = Path(token_path)
try:
    fd = os.open(token_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
except FileExistsError:
    if not token_file.read_text(encoding="utf-8").strip():
        raise SystemExit("KOShell setup: token file is empty: " + str(token_file))
    token_file.chmod(0o600)
else:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(secrets.token_hex(24) + "\n")
PY

HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8788}"
printf 'Bridge files: %s\nPolicy: %s\nToken file: %s\n' "${TARGET_DIR}" "${POLICY_FILE}" "${TOKEN_FILE}"
if [ "${ACTION}" = run ]; then
    exec "${PYTHON}" "${TARGET_DIR}/shell_bridge.py" --host "${HOST}" --port "${PORT}" \
        --config "${POLICY_FILE}" --token-file "${TOKEN_FILE}"
fi
printf 'Start it with: %q run --host %q --port %q\n' "${TARGET_DIR}/koshell" "${HOST}" "${PORT}"
