#!/bin/bash
# Post-job cleanup script for Linux GHES self-hosted runners.
# Removes everything a job can leave behind (workspace, temp files, caches, credentials,
# Docker state) so it is not visible to the next job, while preserving the _tool cache.
#
# Usage: set ACTIONS_RUNNER_HOOK_JOB_COMPLETED in the runner's .env file.
# See: https://docs.github.com/en/enterprise-server@3.22/actions/how-tos/manage-runners/self-hosted-runners/run-scripts
#
# The runner invokes this as `bash -e <file>` (errexit). Every fallible command is
# guarded, and failures are counted and logged as warnings. Always exit successfully
# so cleanup failures do not change the workflow result.

PREFIX="[cleanup-post-job]"
PRESERVE_DIR="_tool"
DOCKER_TIMEOUT=300
errors=0

shopt -s dotglob nullglob

log()  { echo "$PREFIX $*"; }
warn() { echo "::warning::$PREFIX $*"; }
fail() { warn "$*"; errors=$((errors + 1)); }

# Also neutralize unexpected failures under the runner's errexit setting.
trap 'if [ "$?" -ne 0 ]; then warn "Unexpected cleanup failure. Data from this job may remain on the runner."; fi; exit 0' EXIT

# rm never follows symlinks. Root-owned files (e.g. written by container jobs) are
# retried with passwordless sudo when the runner account already has it.
remove() {
    rm -rf -- "$1" 2>/dev/null || sudo -n rm -rf -- "$1" 2>/dev/null || true
    if [ -e "$1" ] || [ -L "$1" ]; then
        fail "Could not remove: $1"
    fi
}

log "Starting post-job cleanup as $(id -un)..."

# RUNNER_TEMP is <work dir>/_temp, so this follows the runner's configured work directory.
WORK_DIR="${RUNNER_TEMP:+$(dirname "$RUNNER_TEMP")}"
HOME_DIR="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"

if [ -z "$WORK_DIR" ] || [ "$WORK_DIR" = "/" ] || [ "$WORK_DIR" = "$HOME_DIR" ] || [ ! -d "$WORK_DIR" ]; then
    fail "Refusing to clean work directory '$WORK_DIR' (RUNNER_TEMP='${RUNNER_TEMP:-}'); is this running as a runner hook?"
else
    log "Cleaning contents of: $WORK_DIR (preserving $PRESERVE_DIR)"
    for item in "$WORK_DIR"/*; do
        if [ "${item##*/}" = "$PRESERVE_DIR" ]; then
            log "Preserving: $item"
            continue
        fi
        log "Removing: $item"
        remove "$item"
    done
fi

# Shared temp dirs: only remove what this account owns, never other users' or system files.
for dir in /tmp /var/tmp /dev/shm; do
    [ -d "$dir" ] || continue
    log "Cleaning $dir..."
    for item in "$dir"/*; do
        [ -O "$item" ] || continue
        log "Removing: $item"
        remove "$item"
    done
done

# Package caches, credential/config files that commonly hold tokens, and shell history.
# .local and npm globals are included because binaries planted there land on later jobs' PATH.
HOME_ITEMS=(
    .npm .nuget .cache .m2 .gradle .cargo .rustup .dotnet .yarn .conda .local
    .docker .gitconfig .git-credentials .config/git .config/gh .config/gcloud .config/helm
    .npmrc .yarnrc .yarnrc.yml .pypirc .netrc .aws .azure .kube .gnupg
    .terraform.d .terraformrc .vault-token
    .bash_history .python_history .node_repl_history .lesshst .wget-hsts
)
if [ -z "$HOME_DIR" ] || [ "$HOME_DIR" = "/" ] || [ ! -d "$HOME_DIR" ]; then
    fail "Home directory '$HOME_DIR' not usable; caches and credentials were not cleaned."
else
    log "Cleaning caches and credentials in $HOME_DIR..."
    for name in "${HOME_ITEMS[@]}"; do
        target="$HOME_DIR/$name"
        if [ -e "$target" ] || [ -L "$target" ]; then
            log "Removing: $target"
            remove "$target"
        fi
    done
    # SSH keys, known_hosts and config left by jobs; keep authorized_keys so admins keep access.
    for item in "$HOME_DIR"/.ssh/*; do
        [ "${item##*/}" = authorized_keys ] && continue
        log "Removing: $item"
        remove "$item"
    done
fi

# Docker: remove every container (running ones are never pruned) and every volume
# (`system prune --volumes` skips named volumes on Docker 23+), then prune the rest.
docker_t() { timeout "$DOCKER_TIMEOUT" docker "$@"; }
if ! command -v docker >/dev/null 2>&1; then
    log "Docker not found, skipping."
elif ! docker_t info >/dev/null 2>&1; then
    warn "Docker daemon not reachable by $(id -un), skipping Docker cleanup."
else
    log "Cleaning Docker (timeout: ${DOCKER_TIMEOUT}s per command)..."
    containers="$(docker_t ps -aq)" || fail "docker ps failed"
    if [ -n "$containers" ]; then
        # shellcheck disable=SC2086
        docker_t rm -f $containers || fail "docker rm failed"
    fi
    docker_t system prune -a --volumes --force || fail "docker system prune failed or timed out"
    volumes="$(docker_t volume ls -q)" || fail "docker volume ls failed"
    if [ -n "$volumes" ]; then
        # shellcheck disable=SC2086
        docker_t volume rm -f $volumes || fail "docker volume rm failed"
    fi
fi

if [ "$errors" -gt 0 ]; then
    warn "Cleanup incomplete: $errors problem(s). Data from this job may remain on the runner."
else
    log "Cleanup complete."
fi
exit 0
