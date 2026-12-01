# Copilot instructions

## Build, test, and lint

There is no build system or test suite. Never execute the cleanup scripts on a development machine: they delete files in `$HOME`/`%USERPROFILE%`, temp directories, and all Docker containers and volumes.

- Lint Linux script: `bash -n cleanup-post-job.sh` and `docker run --rm -v "$PWD:/m:ro" koalaman/shellcheck:stable /m/cleanup-post-job.sh`
- Parse Windows script: `pwsh -NoProfile -Command '$t=$null;$e=$null;[void][System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path ./cleanup-post-job.ps1),[ref]$t,[ref]$e); if ($e) { $e; exit 1 }'`
- Behavior tests: run the bash script as a non-root user inside a throwaway `ubuntu` container with `RUNNER_TEMP` pointing at a seeded `_work/_temp`, invoked like the runner does (`bash -e <file>`). Stub `docker` on `PATH`; never mount the host Docker socket.

## Architecture

`cleanup-post-job.sh` (Linux) and `cleanup-post-job.ps1` (Windows) are independent implementations of the GHES `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` hook. Their purpose is to stop data leaking between jobs on a reused self-hosted runner. Each one runs these phases in order: `_work` contents (preserving `_tool`), temp dirs, home-directory caches/credentials, then Docker. The work dir is derived from `RUNNER_TEMP`'s parent, never hardcoded. The README is the deployment reference and lists known limitations.

## Conventions

- Keep the two scripts behaviorally aligned (same phases, item lists, exit semantics) and update the README's "How It Works" and "Limitations" sections when behavior changes.
- Failure model: cleanup must not fail the user's workflow. Expected failures go through `fail` / `Write-Fail` (counted, `::warning::` annotation) and cleanup continues; unexpected runtime failures warn and exit successfully. Both scripts always exit `0`. Keep failure details visible in logs without emitting `::error::` annotations.
- Bash is run with `bash -e`: guard every fallible command, use `x=$((x + 1))` not `((x++))`, and use `if` rather than a trailing `cond && cmd` as a function's last statement.
- `cleanup-post-job.ps1` must stay ASCII-only: Windows PowerShell 5.1 (the runner's fallback when `pwsh` is missing) reads BOM-less files as Windows-1252, and characters such as an em dash break parsing. Use `Write-Host` for logging so function return values stay clean.
- Deletion must never follow links: bash relies on `rm -rf`; PowerShell uses `Remove-PathSafe` (`cmd /c rd`), because 5.1's `Remove-Item -Recurse` traverses junctions.
