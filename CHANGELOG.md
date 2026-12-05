# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Added

- After the upgrade, the new release is booted from scratch and compared with the upgraded node: started applications, supervised processes, telemetry and logger handlers, named ETS tables, registered processes and `persistent_term` entries. What the fresh boot has and the upgraded node lacks is what the upgrade did not do, such as starting a child added to a supervisor or rebuilding a cache. The new `fresh-boot-check` input is `warn` by default, and takes `fail` and `off`. The new `boot-differences` output holds the count, and `had-warnings` is `"true"` when there are any.

## 1.2.0

### Fixed

- The upgrade is no longer applied to a release that is still booting. The old release counted as booted as soon as its node answered an rpc, which is before its applications have started. It now waits for `init:get_status/0` to return `{started, started}`, within the same `boot-timeout-seconds`.
- A release that does not boot now fails with the last lines of the node's boot log, not only with a timeout.
- `upgrade-timeout-seconds` works on a macOS runner, which has no `timeout` command: `gtimeout` is used where it exists, and Perl otherwise.
- A node that was still booting when the action gave up is no longer left running on the runner.

### Added

- `RELUP_GUARD_VERSION_SUFFIX` is exported to `build-command`, for a project whose version is read from the environment or from a file when `mix.exs` is compiled, which the version patch cannot change. The error for two refs that build the same version now points at it.

## 1.1.1

### Changed

- `ci.yml` now sets an explicit least-privilege `permissions` block, rather than relying on the repository/org default `GITHUB_TOKEN` permissions.
- README documents GitHub Actions workflow dependency lockfiles as a third pinning option alongside tag-pinning and SHA-pinning, noting this repository hasn't adopted one yet.

## 1.1.0

### Added

- `patch-version.sh` now appends a short, build-only suffix derived from each ref's own commit SHA to every `version:` found across the project's `mix.exs` files, before each build.
  A relup needs two distinct application versions to generate anything against - OTP's relup/appup mechanism is keyed on each app's own version, not on whether the underlying code actually changed - so a PR that changes code without also bumping a version by hand now still gets a real relup generated and tested, instead of the hard failure this previously required.
  A `version:` that isn't a plain string literal (a module attribute, or a call like a shared `Mix.Shared.version()` helper) is resolved to wherever its own literal actually lives and patched there once, deduplicated across every caller.
  `old-ref` and `new-ref` resolving to the exact same commit is still treated as an error, since that genuinely has no second version to relup against.

## 1.0.0

### Added

- Composite action that builds a release at `old-ref` and `new-ref`, boots `old-ref` as a daemon, and runs a real hot code upgrade against it: unpack, synthesize the relup, `check_install_release`, `install_release`, `make_permanent`.
- Detection of relups that load a new module but never start it as a supervised process, via a diff against what the node had loaded before the upgrade.
- `fail-on-relup-warnings` input to treat `systools:make_relup/4` warnings, and the unstarted-module check above, as failures instead of only annotations.
- `boot-timeout-seconds` and `upgrade-timeout-seconds` inputs, so a hang fails fast with a clear reason instead of relying on the calling job's own timeout.
- Verification that the OS process never restarted during the upgrade, catching a disguised full restart that `which_releases/0` alone can't distinguish from a genuine hot swap.
- Job summary output (`$GITHUB_STEP_SUMMARY`) showing old/new refs, versions, and result, including a distinct "succeeded, with warnings" state.
- `working-directory`, `mix-env`, and `build-command` inputs for umbrella apps and non-default release setups.
- Self-test suite (`.github/workflows/ci.yml`) running the action against itself on every push, covering the happy path, both ref-resolution failure modes, both timeout failure modes, and both directions of `fail-on-relup-warnings`.
