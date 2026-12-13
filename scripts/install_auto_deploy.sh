#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SUPPORT_DIR="${HOME}/Library/Application Support/Electro"
DEPLOY_DIR="${SUPPORT_DIR}/deployment"
AGENT_SCRIPT="${SUPPORT_DIR}/auto_deploy_main.sh"
STATE_PATH="${SUPPORT_DIR}/last-deployed-main"
DATABASE_PATH_FILE="${SUPPORT_DIR}/database-path"
PLIST_DIR="${HOME}/Library/LaunchAgents"
PLIST_PATH="${PLIST_DIR}/com.gauravs.electro.auto-deploy.plist"
SERVICE_PLIST_PATH="${PLIST_DIR}/com.gauravs.electro.plist"
SERVICE_PLIST_BACKUP="${SUPPORT_DIR}/pre-auto-deploy-service.plist"
LOG_DIR="${HOME}/Library/Logs/electro"
REPOSITORY_URL="$(git -C "${PROJECT_DIR}" remote get-url origin)"

if [ ! -f "${PROJECT_DIR}/.env" ]; then
    echo "Missing ${PROJECT_DIR}/.env; configure the production meter credentials first." >&2
    exit 1
fi

mkdir -p "${SUPPORT_DIR}" "${PLIST_DIR}" "${LOG_DIR}"

if [ -f "${SERVICE_PLIST_PATH}" ] && [ ! -f "${SERVICE_PLIST_BACKUP}" ]; then
    cp "${SERVICE_PLIST_PATH}" "${SERVICE_PLIST_BACKUP}"
    chmod 600 "${SERVICE_PLIST_BACKUP}"
fi

DATABASE_PATH="$(cd "${PROJECT_DIR}" && PYTHONPATH="${PROJECT_DIR}" python3 -c 'from config import Config; print(Config.ELECTRO_DB_PATH)')"
if [ ! -f "${DATABASE_PATH}" ]; then
    echo "Configured Electro database was not found: ${DATABASE_PATH}" >&2
    exit 1
fi
if [ -f "${DATABASE_PATH_FILE}" ]; then
    EXISTING_DATABASE_PATH="$(cat "${DATABASE_PATH_FILE}")"
    if [ "${EXISTING_DATABASE_PATH}" != "${DATABASE_PATH}" ]; then
        echo "Automatic CD is already configured for a different database: ${EXISTING_DATABASE_PATH}" >&2
        exit 1
    fi
else
    printf '%s\n' "${DATABASE_PATH}" > "${DATABASE_PATH_FILE}"
    chmod 600 "${DATABASE_PATH_FILE}"
fi

if [ -e "${DEPLOY_DIR}" ]; then
    if [ ! -d "${DEPLOY_DIR}/.git" ]; then
        echo "Deployment path exists but is not a Git checkout: ${DEPLOY_DIR}" >&2
        exit 1
    fi
    EXISTING_URL="$(git -C "${DEPLOY_DIR}" remote get-url origin)"
    if [ "${EXISTING_URL}" != "${REPOSITORY_URL}" ]; then
        echo "Deployment checkout origin does not match ${REPOSITORY_URL}." >&2
        exit 1
    fi
else
    git clone --branch main --single-branch "${REPOSITORY_URL}" "${DEPLOY_DIR}"
fi

if [ "$(git -C "${DEPLOY_DIR}" branch --show-current)" != "main" ]; then
    echo "Deployment checkout must use the main branch: ${DEPLOY_DIR}" >&2
    exit 1
fi

if [ -n "$(git -C "${DEPLOY_DIR}" status --porcelain)" ]; then
    echo "Deployment checkout is dirty; clean it before installing automatic CD." >&2
    exit 1
fi

if [ ! -f "${STATE_PATH}" ]; then
    git -C "${DEPLOY_DIR}" rev-parse HEAD > "${STATE_PATH}"
fi

if [ ! -e "${DEPLOY_DIR}/.env" ]; then
    ln -s "${PROJECT_DIR}/.env" "${DEPLOY_DIR}/.env"
fi

DEPLOY_PYTHON="${DEPLOY_DIR}/.venv/bin/python"
DEPLOY_PYTHON_VERSION=""
if [ -x "${DEPLOY_PYTHON}" ]; then
    DEPLOY_PYTHON_VERSION="$("${DEPLOY_PYTHON}" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
fi

if [ "${DEPLOY_PYTHON_VERSION}" != "3.11" ]; then
    PYTHON_311="${ELECTRO_PYTHON_311:-$(command -v python3.11 || true)}"
    if [ -z "${PYTHON_311}" ] || [ ! -x "${PYTHON_311}" ]; then
        echo "Python 3.11 is required to match CI; install it or set ELECTRO_PYTHON_311." >&2
        exit 1
    fi
    if [ -L "${DEPLOY_DIR}/.venv" ]; then
        echo "Refusing to replace a symlinked deployment virtual environment." >&2
        exit 1
    fi
    rm -rf "${DEPLOY_DIR}/.venv"
    "${PYTHON_311}" -m venv "${DEPLOY_DIR}/.venv"
fi
"${DEPLOY_PYTHON}" -m pip install -r "${DEPLOY_DIR}/requirements.txt"

install -m 755 "${SCRIPT_DIR}/auto_deploy_main.sh" "${AGENT_SCRIPT}"

python3 - "${PLIST_PATH}" "${AGENT_SCRIPT}" "${DEPLOY_DIR}" "${LOG_DIR}" <<'PY'
import plistlib
import sys

plist_path, agent_script, deploy_dir, log_dir = sys.argv[1:]
label = "com.gauravs.electro.auto-deploy"
definition = {
    "Label": label,
    "ProgramArguments": ["/bin/bash", agent_script],
    "WorkingDirectory": deploy_dir,
    "RunAtLoad": True,
    "StartInterval": 120,
    "ProcessType": "Background",
    "StandardOutPath": f"{log_dir}/auto-deploy.log",
    "StandardErrorPath": f"{log_dir}/auto-deploy.err",
}
with open(plist_path, "wb") as stream:
    plistlib.dump(definition, stream)
PY

USER_DOMAIN="gui/$(id -u)"
launchctl bootout "${USER_DOMAIN}" "${PLIST_PATH}" 2>/dev/null || true
launchctl bootstrap "${USER_DOMAIN}" "${PLIST_PATH}"
launchctl kickstart -k "${USER_DOMAIN}/com.gauravs.electro.auto-deploy"

echo "Automatic CD is installed. It checks origin/main every 2 minutes."
echo "Deployment checkout: ${DEPLOY_DIR}"
echo "Logs: ${LOG_DIR}/auto-deploy.log and ${LOG_DIR}/auto-deploy.err"
echo "The running Electro service will switch to this checkout on the next successful deployment."
