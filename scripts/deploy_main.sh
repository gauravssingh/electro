#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VENV_PYTHON="${PROJECT_DIR}/.venv/bin/python"
SERVICE_LABEL="com.gauravs.electro"

CURRENT_BRANCH="$(git -C "${PROJECT_DIR}" branch --show-current)"
if [ "${CURRENT_BRANCH}" != "main" ]; then
    echo "Deploy from main; current branch is '${CURRENT_BRANCH:-detached}'." >&2
    exit 1
fi

if [ -n "$(git -C "${PROJECT_DIR}" status --porcelain)" ]; then
    echo "Refusing to deploy with a dirty working tree." >&2
    echo "Move development work to a feature branch and clean main first." >&2
    exit 1
fi

if [ ! -x "${VENV_PYTHON}" ]; then
    echo "Virtual environment not found: ${VENV_PYTHON}" >&2
    exit 1
fi

PREVIOUS_COMMIT="$(git -C "${PROJECT_DIR}" rev-parse HEAD)"
git -C "${PROJECT_DIR}" fetch origin main
git -C "${PROJECT_DIR}" merge --ff-only origin/main
DEPLOYED_COMMIT="$(git -C "${PROJECT_DIR}" rev-parse HEAD)"

echo "Deploying ${DEPLOYED_COMMIT} (was ${PREVIOUS_COMMIT})."
"${VENV_PYTHON}" -m pip install -r "${PROJECT_DIR}/requirements.txt"

PORT="$(cd "${PROJECT_DIR}" && "${VENV_PYTHON}" -c 'from config import Config; print(Config.ELECTRO_PORT)')"
launchctl kickstart -k "gui/$(id -u)/${SERVICE_LABEL}"

HEALTH_URL="http://127.0.0.1:${PORT}/healthz"
for attempt in $(seq 1 30); do
    if response="$(curl --fail --silent --show-error --max-time 2 "${HEALTH_URL}" 2>/dev/null)"; then
        if printf '%s' "${response}" | "${VENV_PYTHON}" -c 'import json, sys; sys.exit(0 if json.load(sys.stdin).get("status") == "ok" else 1)'; then
            echo "Electro is healthy at ${HEALTH_URL}."
            echo "Deployed commit: ${DEPLOYED_COMMIT}"
            exit 0
        fi
    fi
    sleep 1
done

echo "Electro did not become healthy at ${HEALTH_URL}." >&2
echo "Check ~/Library/Logs/electro/electro.stderr.log." >&2
exit 1
