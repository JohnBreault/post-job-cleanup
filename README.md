# Post-Job Cleanup Scripts for GHES Self-Hosted Runners

Post-job scripts that automatically clean the `_work` directory on GitHub Enterprise Server (GHES) self-hosted runners after each job completes. This removes leftover files from the Actions run while preserving the tool cache.

| Script | OS |
|---|---|
| `cleanup-post-job.sh` | Ubuntu / Linux |
| `cleanup-post-job.ps1` | Windows Server |

The work directory is derived from `RUNNER_TEMP` (`<work dir>/_temp`), so the scripts follow wherever the runner is installed and any custom `--work` directory.

## How It Works

These scripts hook into the [`ACTIONS_RUNNER_HOOK_JOB_COMPLETED`](https://docs.github.com/en/enterprise-server@3.22/actions/how-tos/manage-runners/self-hosted-runners/run-scripts) mechanism. When configured, the runner automatically executes the script after each job completes. The scripts:

1. Remove all contents of the `_work` directory **except** the `_tool` cache (including `_actions`, `_temp`, hidden files, and every checked-out repository). Symlinks and junctions are removed without following them.
2. Clean temporary files: items owned by the runner account in `/tmp`, `/var/tmp` and `/dev/shm` on Linux; `%TEMP%` on Windows.
3. Remove package-manager caches and global installs (`.npm`, `.nuget`, `.cache`, `.m2`, `.gradle`, `.cargo`, `.local`, npm globals, etc.) from the runner account's home directory.
4. Remove credential and tool config that commonly holds tokens: `.docker`, `.gitconfig`, `.git-credentials`, `.netrc`, `.npmrc`, `.pypirc`, `.aws`, `.azure`, `.kube`, `.gnupg`, GitHub CLI and gcloud config, and everything in `.ssh` except `authorized_keys`.
5. Remove **all** Docker containers (including running ones) and volumes (including named ones), then prune images, networks and build cache.
6. Log each action in the "Complete runner" step logs. If anything could not be removed, emit a `::warning::` annotation and continue cleanup. Both scripts exit `0`, including on unexpected runtime errors, so cleanup failures do not change the user's workflow result.

> [!WARNING]
> These scripts assume the machine and the runner's service account are dedicated to the runner. They remove all Docker containers/volumes and the listed files in the service account's home directory.

## Deployment

### Ubuntu / Linux

1. **Copy the script** to the runner machine (outside the `actions-runner` directory):

   ```bash
   sudo mkdir -p /opt/runner-scripts
   sudo cp cleanup-post-job.sh /opt/runner-scripts/cleanup-post-job.sh
   ```

2. **Make it root-owned and read-only for everyone else:**

   ```bash
   sudo chown root:root /opt/runner-scripts/cleanup-post-job.sh
   sudo chmod 755 /opt/runner-scripts/cleanup-post-job.sh
   ```

   The script must not be writable by the runner's service account, or a job could rewrite it and disable cleanup for every later job.

3. **Configure the runner** by adding to the `.env` file in the runner's application directory (e.g., `/actions-runner/.env`):

   ```
   ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/runner-scripts/cleanup-post-job.sh
   ```

4. **Restart the runner service** to pick up the `.env` change:

   ```bash
   sudo systemctl restart actions.runner.*.service
   ```

### Windows Server

1. **Copy the script** to the runner machine (outside the `actions-runner` directory):

   ```powershell
   New-Item -ItemType Directory -Path "C:\runner-scripts" -Force
   Copy-Item cleanup-post-job.ps1 -Destination "C:\runner-scripts\cleanup-post-job.ps1"
   # Folders under C:\ inherit "Authenticated Users: Modify" by default, which would let a job
   # rewrite the script. Grant full control to Administrators and SYSTEM, read/execute to Authenticated Users.
   icacls C:\runner-scripts /inheritance:r /grant:r "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*S-1-5-11:(OI)(CI)RX"
   ```

2. **Configure the runner** by adding to the `.env` file in the runner's application directory (e.g., `C:\actions-runner\.env`):

   ```
   ACTIONS_RUNNER_HOOK_JOB_COMPLETED=C:\runner-scripts\cleanup-post-job.ps1
   ```

3. **Restart the runner service** via Windows Services or:

   ```powershell
   Restart-Service actions.runner.*
   ```

## Verifying

After deploying, trigger a workflow run and check the job logs. The cleanup output will appear under the **"Complete runner"** step:

```
[cleanup-post-job] Starting post-job cleanup...
[cleanup-post-job] Cleaning contents of: /actions-runner/_work (preserving _tool)
[cleanup-post-job] Removing: /actions-runner/_work/my-repo
[cleanup-post-job] Cleanup complete.
```

## Troubleshooting

| Issue | Solution |
|---|---|
| **Permission denied** | Ensure the script is executable (`chmod +x` on Linux). Verify the runner service account has access to the script and the `_work` directory. |
| **"Cleanup incomplete" warning** | Something from the job could not be removed; the `::warning::` lines name each path. The script still exits `0` and does not fail the workflow. On Linux this is usually root-owned files written by container jobs: the script retries with `sudo -n` if the runner account already has passwordless sudo. On Windows it is usually a file locked by a process the job left running, in `_work` or `%TEMP%`. Treat the runner as dirty until resolved. |
| **"Refusing to clean work directory"** | `RUNNER_TEMP` was not set, so the script is not running as a runner hook. |
| **Script not running** | Verify the `.env` file path is correct and uses an absolute path. Restart the runner service after changes. |
| **Docker prune hangs** | Docker prune is wrapped in a 300-second timeout. Adjust `DOCKER_TIMEOUT` / `$DockerTimeout` if needed. A timeout is reported as a warning without failing the workflow. |
| **Docker step logs "daemon not reachable"** | The runner account cannot use Docker, so jobs could not have used it either; the step is skipped with a warning. |

## Limitations

A job-completed hook cannot make a reused runner fully clean. For untrusted or multi-tenant workloads, prefer [ephemeral runners](https://docs.github.com/en/enterprise-server@3.22/actions/reference/runners/self-hosted-runners#ephemeral-runners-for-autoscaling) (`--ephemeral` on a fresh VM/container per job). Known gaps:

- The hook does not run if the runner process or machine dies mid-job.
- `_tool` is preserved by design, so a job can modify cached toolchains that later jobs use.
- Processes a job detaches from the runner's tracking (e.g. by clearing `RUNNER_TRACKING_ID`) keep running.
- Files written as root outside `_work` (e.g. via `sudo`), Windows Credential Manager entries, and persistent environment variables (`setx`, `~/.bashrc`) are not cleaned.

## References

- [Running scripts before or after a job — GitHub Docs (GHES 3.22)](https://docs.github.com/en/enterprise-server@3.22/actions/how-tos/manage-runners/self-hosted-runners/run-scripts)
- [Variables reference — Default environment variables](https://docs.github.com/en/enterprise-server@3.22/actions/reference/workflows-and-actions/variables#default-environment-variables)
