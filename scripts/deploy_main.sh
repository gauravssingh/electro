#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VENV_PYTHON="${PROJECT_DIR}/.venv/bin/python"
SERVICE_LABEL="com.gauravs.electro"
AUTOMATIC_DEPLOYMENT_SUPPORTED=1
SUPPORT_DIR="${HOME}/Library/Application Support/Electro"
SERVICE_PLIST_PATH="${HOME}/Library/LaunchAgents/${SERVICE_LABEL}.plist"
SERVICE_PLIST_BACKUP="${SUPPORT_DIR}/pre-auto-deploy-service.plist"
SERVICE_MIGRATION_STATE="${SUPPORT_DIR}/service-migration-complete"
DEPLOY_STATE_PATH="${SUPPORT_DIR}/last-deployed-main"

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

DEPLOY_PYTHON_VERSION="$("${VENV_PYTHON}" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
if [ "${DEPLOY_PYTHON_VERSION}" != "3.11" ]; then
    echo "Python 3.11 is required to match CI; deployment checkout has ${DEPLOY_PYTHON_VERSION}." >&2
    exit 1
fi

PREVIOUS_COMMIT="$(git -C "${PROJECT_DIR}" rev-parse HEAD)"
if [ -s "${DEPLOY_STATE_PATH}" ]; then
    RECORDED_COMMIT="$(cat "${DEPLOY_STATE_PATH}")"
    if git -C "${PROJECT_DIR}" rev-parse --verify "${RECORDED_COMMIT}^{commit}" >/dev/null 2>&1; then
        PREVIOUS_COMMIT="${RECORDED_COMMIT}"
    fi
fi
git -C "${PROJECT_DIR}" fetch origin
git -C "${PROJECT_DIR}" merge --ff-only origin/main
DEPLOYED_COMMIT="$(git -C "${PROJECT_DIR}" rev-parse HEAD)"
DEPLOY_STARTED=1
DEPLOY_SUCCEEDED=0
SERVICE_UPDATE_STARTED=0

rollback_failed_deploy() {
    result=$?
    if [ "${DEPLOY_STARTED}" -eq 1 ] && [ "${DEPLOY_SUCCEEDED}" -ne 1 ]; then
        trap - EXIT
        echo "Deployment failed; restoring ${PREVIOUS_COMMIT}." >&2
        git -C "${PROJECT_DIR}" reset --hard "${PREVIOUS_COMMIT}" || true
        "${VENV_PYTHON}" -m pip install -r "${PROJECT_DIR}/requirements.txt" || true
        if [ "${SERVICE_UPDATE_STARTED}" -eq 1 ]; then
            if [ -f "${SERVICE_MIGRATION_STATE}" ] || [ ! -f "${SERVICE_PLIST_BACKUP}" ]; then
                "${PROJECT_DIR}/scripts/launchd/install_service.sh" || true
            else
                USER_DOMAIN="gui/$(id -u)"
                launchctl bootout "${USER_DOMAIN}" "${SERVICE_PLIST_PATH}" 2>/dev/null || true
                cp "${SERVICE_PLIST_BACKUP}" "${SERVICE_PLIST_PATH}" || true
                launchctl bootstrap "${USER_DOMAIN}" "${SERVICE_PLIST_PATH}" || true
            fi
            launchctl kickstart -k "gui/$(id -u)/${SERVICE_LABEL}" || true
        fi
    fi
    exit "${result}"
}
trap rollback_failed_deploy EXIT

echo "Deploying ${DEPLOYED_COMMIT} (was ${PREVIOUS_COMMIT})."
"${VENV_PYTHON}" -m pip install -r "${PROJECT_DIR}/requirements.txt"

PORT="$(cd "${PROJECT_DIR}" && "${VENV_PYTHON}" -c 'from config import Config; print(Config.ELECTRO_PORT)')"
# Refresh the LaunchAgent definition so it points at this clean deployment
# checkout, then restart the service using the updated code and configuration.
SERVICE_UPDATE_STARTED=1
"${PROJECT_DIR}/scripts/launchd/install_service.sh"
launchctl kickstart -k "gui/$(id -u)/${SERVICE_LABEL}"

HEALTH_URL="http://127.0.0.1:${PORT}/healthz"
for attempt in $(seq 1 30); do
    if response="$(curl --fail --silent --show-error --max-time 2 "${HEALTH_URL}" 2>/dev/null)"; then
        if printf '%s' "${response}" | "${VENV_PYTHON}" -c 'import json, sys; sys.exit(0 if json.load(sys.stdin).get("status") == "ok" else 1)'; then
            touch "${SERVICE_MIGRATION_STATE}"
            DEPLOY_SUCCEEDED=1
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
