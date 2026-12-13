#!/bin/bash
set -euo pipefail

DEPLOY_ROOT="${ELECTRO_DEPLOY_ROOT:-${HOME}/Library/Application Support/Electro/deployment}"
STATE_PATH="${ELECTRO_DEPLOY_STATE:-${HOME}/Library/Application Support/Electro/last-deployed-main}"
FAILED_PATH="${HOME}/Library/Application Support/Electro/failed-main-deployment"
LOCK_DIR="${HOME}/Library/Caches/electro-auto-deploy.lock"

if [ ! -d "${DEPLOY_ROOT}/.git" ]; then
    echo "Deployment checkout not found: ${DEPLOY_ROOT}" >&2
    exit 1
fi

mkdir -p "$(dirname "${LOCK_DIR}")"
if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
    echo "A deployment check is already running."
    exit 0
fi
trap 'rmdir "${LOCK_DIR}" 2>/dev/null || true' EXIT

CURRENT_BRANCH="$(git -C "${DEPLOY_ROOT}" branch --show-current)"
if [ "${CURRENT_BRANCH}" != "main" ]; then
    echo "Deployment checkout must be on main; found '${CURRENT_BRANCH:-detached}'." >&2
    exit 1
fi

if [ -n "$(git -C "${DEPLOY_ROOT}" status --porcelain)" ]; then
    echo "Deployment checkout is dirty; refusing automatic deployment." >&2
    exit 1
fi

git -C "${DEPLOY_ROOT}" fetch --quiet origin
CURRENT_COMMIT="$(git -C "${DEPLOY_ROOT}" rev-parse HEAD)"
REMOTE_COMMIT="$(git -C "${DEPLOY_ROOT}" rev-parse origin/main)"
DEPLOYED_COMMIT=""
if [ -f "${STATE_PATH}" ]; then
    DEPLOYED_COMMIT="$(cat "${STATE_PATH}")"
fi

if [ "${DEPLOYED_COMMIT}" = "${REMOTE_COMMIT}" ]; then
    echo "main is already deployed at ${REMOTE_COMMIT}."
    exit 0
fi

if ! git -C "${DEPLOY_ROOT}" show "origin/main:scripts/deploy_main.sh" | grep -q '^AUTOMATIC_DEPLOYMENT_SUPPORTED=1$'; then
    echo "origin/main does not yet contain the automatic deployment bootstrap; waiting for that change to merge."
    exit 0
fi

if [ -f "${FAILED_PATH}" ] && [ "$(cat "${FAILED_PATH}")" = "${REMOTE_COMMIT}" ]; then
    echo "Automatic deployment of ${REMOTE_COMMIT} previously failed; waiting for a new main commit or manual retry." >&2
    exit 0
fi

if ! git -C "${DEPLOY_ROOT}" merge-base --is-ancestor "${CURRENT_COMMIT}" "${REMOTE_COMMIT}"; then
    echo "Deployment checkout diverged from origin/main; refusing automatic deployment." >&2
    exit 1
fi

if ! git -C "${DEPLOY_ROOT}" merge --ff-only "${REMOTE_COMMIT}"; then
    echo "Could not fast-forward the deployment checkout to ${REMOTE_COMMIT}." >&2
    exit 1
fi

echo "New main commit detected: ${REMOTE_COMMIT}. Starting deployment."
if ! "${DEPLOY_ROOT}/scripts/deploy_main.sh"; then
    printf '%s\n' "${REMOTE_COMMIT}" > "${FAILED_PATH}"
    echo "Deployment failed for ${REMOTE_COMMIT}; automatic retries are paused for this commit." >&2
    exit 1
fi
printf '%s\n' "${REMOTE_COMMIT}" > "${STATE_PATH}"
rm -f "${FAILED_PATH}"
echo "Recorded deployed main commit ${REMOTE_COMMIT}."
