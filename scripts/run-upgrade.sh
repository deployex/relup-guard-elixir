#!/usr/bin/env bash
set -euo pipefail

RELEASE_NAME="$1"
OLD_TARBALL="$2"
NEW_TARBALL="$3"
OLD_VERSION="$4"
NEW_VERSION="$5"
BOOT_TIMEOUT="${6:-30}"
UPGRADE_TIMEOUT="${7:-60}"
FAIL_ON_WARNINGS="${8:-false}"
FRESH_BOOT_CHECK="${9:-warn}"

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$FRESH_BOOT_CHECK" in
  warn | fail | off) ;;
  *)
    echo "::error title=Invalid fresh-boot-check::'${FRESH_BOOT_CHECK}' is not one of warn, fail, off."
    exit 1
    ;;
esac

# Validated up front rather than left to whatever happens to consume them
# later. A non-numeric boot-timeout-seconds (e.g. a typo) hits bash
# arithmetic context's own "bare word is a nested variable reference"
# rule in the `for ((...))` loop below - an unset variable evaluates to
# 0, so the loop silently never runs even once, exactly like the
# deliberate boot-timeout-seconds: "0" case, but for an input that was
# never meant to mean that. A non-numeric upgrade-timeout-seconds
# instead reaches timeout(1) itself, which fails with "duration is not
# a number" and exit 125 - a value this script doesn't recognize as the
# timeout case (only 124 is), so it would otherwise fall through to the
# generic "Hot upgrade failed" error with the real cause buried in the
# echoed rpc output rather than named directly.
for pair in "boot-timeout-seconds:${BOOT_TIMEOUT}" "upgrade-timeout-seconds:${UPGRADE_TIMEOUT}"; do
  name="${pair%%:*}"
  value="${pair#*:}"
  if ! [[ "$value" =~ ^[0-9]+$ ]]; then
    echo "::error title=Invalid ${name}::'${value}' is not a non-negative integer."
    exit 1
  fi
done

EXTRACT_DIR=$(mktemp -d "${RUNNER_TEMP:-/tmp}/relup-guard-old.XXXXXX")
tar -xzf "$OLD_TARBALL" -C "$EXTRACT_DIR"

# Unique per invocation, not just the cookie: a fixed node name is fine on
# GitHub-hosted runners (a fresh VM per job), but BEAM toolchains are heavy
# enough that plenty of consumers run this on a reused self-hosted runner,
# where a fixed "relup_guard_old@127.0.0.1" would collide with a second
# job's node of the same name under the same epmd.
UNIQUE_SUFFIX="$(date +%s)_$$"
OLD_NODE="relup_guard_old_${UNIQUE_SUFFIX}@127.0.0.1"
FRESH_NODE="relup_guard_new_${UNIQUE_SUFFIX}@127.0.0.1"
FRESH_DIR=""
export RELEASE_COOKIE="relup-guard-${UNIQUE_SUFFIX}"
export RELEASE_NODE="$OLD_NODE"
export RELEASE_DISTRIBUTION="name"

cd "$EXTRACT_DIR" || exit 1

# Erlang distribution binds to ALL interfaces once a node name is set,
# regardless of what hostname the node name itself uses - the "@127.0.0.1"
# in RELEASE_NODE only affects addressing, not which interfaces the
# listener actually accepts connections on (see Erlang/OTP's own security
# hardening guide: security.erlef.org/secure_coding_and_deployment_hardening/distribution).
# Harmless on a GitHub-hosted runner (a fresh, isolated VM per job); on a
# self-hosted runner sharing a network with other machines, it's a real,
# if short-lived, window where this node's distribution port is reachable
# network-wide, guarded only by a cookie that - unlike a real production
# cookie - is just a timestamp and pid, not meant to resist a guess.
# Appending rather than replacing, so any customization already in a
# consumer's own vm.args/remote.vm.args survives; both files exist by
# default even when empty of active directives. remote.vm.args covers the
# ephemeral client node the "rpc" subcommand spins up for each call below.
restrict_distribution_to_loopback() {
  local version="$1" vm_args_file
  for vm_args_file in "releases/${version}/vm.args" "releases/${version}/remote.vm.args"; do
    if [ -f "$vm_args_file" ]; then
      echo '-kernel inet_dist_use_interface {127,0,0,1}' >> "$vm_args_file"
    fi
  done
}

restrict_distribution_to_loopback "$OLD_VERSION"

# stop is an rpc, so it only works on a node that answers. One that is still
# booting when this script gives up, or that hangs, would be left running on
# the runner, so what stop could not reach is ended by its node name, which
# is unique to this run and is on the command line of its processes.
cleanup() {
  (cd "$EXTRACT_DIR" && RELEASE_NODE="$OLD_NODE" ./bin/"${RELEASE_NAME}" stop) >/dev/null 2>&1 || true
  if [ -n "$FRESH_DIR" ]; then
    (cd "$FRESH_DIR" && RELEASE_NODE="$FRESH_NODE" ./bin/"${RELEASE_NAME}" stop) >/dev/null 2>&1 || true
  fi
  pkill -f "relup_guard_old_${UNIQUE_SUFFIX}" >/dev/null 2>&1 || true
  pkill -f "relup_guard_new_${UNIQUE_SUFFIX}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# GNU timeout is not part of macOS, and gtimeout only exists there once
# coreutils is installed. Perl is on every macOS and Linux runner, so it is
# the last resort: it runs the command as a child, and on the alarm kills it
# and exits 124, the code GNU timeout uses, so the caller checks one value.
run_with_timeout() {
  local seconds="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$seconds" "$@"
  else
    # shellcheck disable=SC2016
    perl -e '
      my $seconds = shift;
      my $pid = fork();
      if ($pid == 0) { exec @ARGV or exit 127 }
      $SIG{ALRM} = sub { kill "TERM", $pid; waitpid($pid, 0); exit 124 };
      alarm $seconds;
      waitpid($pid, 0);
      exit($? >> 8);
    ' "$seconds" "$@"
  fi
}

# What the node wrote while it booted, for a release that did not come up.
# A daemon has no terminal: run_erl keeps its output in tmp/log.
print_boot_log() {
  local log found=false
  for log in tmp/log/erlang.log.*; do
    [ -f "$log" ] || continue
    found=true
    echo "----- ${log} (last 100 lines) -----"
    tail -n 100 "$log"
  done
  if [ "$found" != true ]; then
    echo "The node wrote no boot log under tmp/log."
  fi
}

echo "Booting old release (${OLD_VERSION}) as a daemon..."
./bin/"${RELEASE_NAME}" daemon

# The node answers an rpc as soon as its distribution is up, which is before
# its applications have started. An upgrade applied then runs in the middle
# of the boot. init:get_status/0 is {started, started} only once the boot
# script has run to its end, which is every application of the release
# started, so that is what is waited for, not just a node that answers.
wait_for_boot() {
  local boot_status boot_deadline=$((SECONDS + BOOT_TIMEOUT))
  while [ "$SECONDS" -lt "$boot_deadline" ]; do
    boot_status=$(./bin/"${RELEASE_NAME}" rpc 'IO.puts(inspect(:init.get_status()))' 2>/dev/null || true)
    if [ "$boot_status" = "{:started, :started}" ]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

echo "Waiting for ${RELEASE_NAME} to finish booting (timeout ${BOOT_TIMEOUT}s)..."
booted=false
if wait_for_boot; then
  booted=true
fi

if [ "$booted" != true ]; then
  print_boot_log
  echo "::error title=Release did not boot::${RELEASE_NAME} did not finish booting within ${BOOT_TIMEOUT}s. The boot log of the node is printed above. A common cause is an environment variable or a service, a database for instance, that the release needs when it starts and that this job does not provide."
  exit 1
fi
echo "Node is up and every application of the release has started."

# The whole point of a hot upgrade is that the running OS process never
# restarts - only its code does. Capturing the OS pid now and comparing it
# after the upgrade is the same idea as a blue/green or canary health check
# verifying the thing that actually happened rather than trusting the
# deploy tool's own reported status: a relup that quietly restarts the
# emulator (a stray restart_new_emulator/restart_emulator instruction, or
# an init system/supervisor restarting a crashed node) can still leave
# which_releases/0 reporting the new version as permanent, so that alone
# does not prove this was a hot swap rather than a disguised restart.
OLD_OS_PID=$(./bin/"${RELEASE_NAME}" pid)
echo "OS pid before upgrade: ${OLD_OS_PID}"

mkdir -p releases
cp "$NEW_TARBALL" releases/
NEW_TARBALL_BASENAME=$(basename "$NEW_TARBALL")
UNPACK_NAME=${NEW_TARBALL_BASENAME%.tar.gz}

# Unpacking places the new release's .rel and lib/<app>-<new_vsn>/ebin
# alongside the old ones on the already-running node, which is the
# precondition systools:make_relup needs to find the .appup files and
# synthesize the relup - Jellyfish (and most Mix appup tooling) never
# ships a pre-built relup in the tarball, only the appups.
#
# unpack_release(Name) looks inside the tarball for releases/<Name>.rel,
# so Name has to be the tarball's own basename without .tar.gz
# (<release-name>-<version>, e.g. "my_app-0.2.0") - that flat .rel file is
# exactly what Jellyfish.generate/1 copies into the release for this.
#
# Reports a sentinel string instead of trusting the rpc subcommand's exit
# code, since a raised exception on the *remote* node must never be
# allowed to System.halt it.
RPC_EXPR=$(cat <<EOF
unpack_name = ~c"${UNPACK_NAME}"
new_vsn = ~c"${NEW_VERSION}"
old_vsn = ~c"${OLD_VERSION}"
rel_name = ~c"${RELEASE_NAME}"

try do
  modules_loaded_before_upgrade = for {m, _} <- :code.all_loaded(), into: MapSet.new(), do: m

  case :release_handler.unpack_release(unpack_name) do
    {:ok, _} ->
      :ok

    {:error, {:enoent, path}} ->
      raise "unpack_release failed: #{path} does not exist. release_handler:unpack_release/1 needs a FLAT releases/<name>-<vsn>.rel file inside the tarball - a plain mix release only produces the nested releases/<vsn>/<name>.rel, not this one. Add a release step that copies it there (e.g. &Jellyfish.generate/1, which does this as well as generating .appup files)."

    {:error, reason} ->
      raise "unpack_release failed: #{inspect(reason)}"
  end

  root = :code.root_dir()
  new_rel = root ++ ~c"/releases/" ++ new_vsn ++ ~c"/" ++ rel_name
  old_rel = root ++ ~c"/releases/" ++ old_vsn ++ ~c"/" ++ rel_name
  lib_glob = root ++ ~c"/lib/*/ebin"
  out_dir = root ++ ~c"/releases/" ++ new_vsn

  case :systools.make_relup(new_rel, [old_rel], [old_rel], [:silent, {:path, [lib_glob]}, {:outdir, out_dir}]) do
    {:ok, relup, mod, warnings} ->
      if warnings != [] do
        # :silent only suppresses systools' own stdout chatter, not the
        # Warnings it still returns. A relup that "succeeds" with warnings
        # often means systools fell back to a cruder instruction than
        # intended (e.g. a dependency's version bumped with no .appup, so
        # it just reloads everything) rather than the precise one-module
        # code_change a reviewer would expect to see.
        formatted =
          warnings
          |> Enum.map_join("; ", fn w -> IO.iodata_to_binary(mod.format_warning(w)) end)
          |> String.replace("\n", " ")
          |> String.trim()

        IO.puts("RELUP_GUARD_WARNINGS: #{formatted}")
      end

      # systools returning :ok with zero warnings does NOT mean a brand
      # new module got wired into a running supervisor. The per-app .appup
      # fragment Jellyfish generates for a genuinely new module tags it
      # {add_module, Mod}, but systools:make_relup/4 does not preserve
      # that tag in the compiled relup script - it folds the new module
      # into the same {load, {Mod, brutal_purge, brutal_purge}} +
      # load_object_code instructions used for every other changed
      # module, with nothing in the relup itself marking it as "new". So
      # "new" has to be determined by comparing against what this running
      # node actually had loaded before the upgrade, not by scanning
      # instruction tags.
      #
      # The OTP appup cookbook is explicit that starting a new supervised
      # child needs its own :apply instruction (e.g. supervisor:start_child)
      # in the same upgrade script - load/load_object_code only loads code,
      # it never starts anything. A newly-loaded module with no :apply
      # anywhere in the script is indistinguishable, from relup-guard-elixir's
      # position, between "a new non-process module that needs nothing
      # more" (safe) and "a new supervised child whose appup generator
      # never emitted the apply to actually start it" (not safe).
      {_vsn, up_from_scripts, _down_to_scripts} = relup

      instructions =
        case List.keyfind(up_from_scripts, old_vsn, 0) do
          {_from_vsn, _descr, instrs} -> instrs
          nil -> []
        end

      loaded_by_relup =
        for {:load_object_code, {_app, _vsn, mods}} <- instructions,
            mod <- mods,
            into: MapSet.new(),
            do: mod

      new_modules = MapSet.difference(loaded_by_relup, modules_loaded_before_upgrade)
      has_apply = Enum.any?(instructions, &match?({:apply, _}, &1))

      if MapSet.size(new_modules) > 0 and not has_apply do
        mods_str = new_modules |> Enum.sort() |> Enum.map_join(", ", &inspect/1)
        IO.puts("RELUP_GUARD_UNSTARTED_MODULES: #{mods_str}")
      end

    {:error, mod, error} ->
      raise "systools:make_relup failed: #{IO.iodata_to_binary(mod.format_error(error))}"
  end

  {:ok, _, _} = :release_handler.check_install_release(new_vsn)

  case :release_handler.install_release(new_vsn, []) do
    {:ok, _, _} -> :ok
    {:continue_after_restart, _, _} -> :ok
  end

  :ok = :release_handler.make_permanent(new_vsn)

  releases = :release_handler.which_releases()
  match = Enum.find(releases, fn {_name, v, _apps, status} -> v == new_vsn and status == :permanent end)

  if match do
    IO.puts("RELUP_GUARD_OK")
  else
    IO.puts("RELUP_GUARD_FAIL: new version not permanent after install, which_releases=#{inspect(releases)}")
  end
rescue
  e -> IO.puts("RELUP_GUARD_FAIL: #{Exception.format(:error, e, __STACKTRACE__)}")
catch
  kind, reason -> IO.puts("RELUP_GUARD_FAIL: #{inspect(kind)} #{inspect(reason)}")
end
EOF
)

echo "Synthesizing and applying the upgrade ${OLD_VERSION} -> ${NEW_VERSION} (timeout ${UPGRADE_TIMEOUT}s)..."

# Bounded with timeout(1) rather than left to the caller's own job-level
# timeout (GitHub Actions defaults to 360 minutes): a hang here is almost
# always release_handler waiting on a process that never acknowledges a
# suspend/code_change, or a deadlocked supervisor - the same class of bug
# a Kubernetes readinessProbe or a blue/green health check is built to
# catch fast rather than let run out the clock.
set +e
RPC_OUTPUT=$(run_with_timeout "${UPGRADE_TIMEOUT}" ./bin/"${RELEASE_NAME}" rpc "$RPC_EXPR" 2>&1)
RPC_EXIT=$?
set -e
echo "$RPC_OUTPUT"

if [ "$RPC_EXIT" -eq 124 ]; then
  echo "::error title=Hot upgrade timed out::Hot upgrade to ${NEW_VERSION} did not complete within ${UPGRADE_TIMEOUT}s and was killed. This usually means systools:make_relup or release_handler:install_release hung (e.g. a process not acknowledging code_change) rather than failing cleanly - raise the upgrade-timeout-seconds input if your release is just slow, otherwise treat this as a bug in the upgrade path itself."
  exit 1
fi

if ! echo "$RPC_OUTPUT" | grep -q "RELUP_GUARD_OK"; then
  echo "::error title=Hot upgrade failed::Hot upgrade to ${NEW_VERSION} failed. See the rpc output above for the root cause."
  exit 1
fi

RELUP_WARNINGS=$(echo "$RPC_OUTPUT" | grep "RELUP_GUARD_WARNINGS:" | sed 's/^RELUP_GUARD_WARNINGS: //' || true)
if [ -n "$RELUP_WARNINGS" ]; then
  if [ "$FAIL_ON_WARNINGS" = "true" ]; then
    echo "::error title=systools reported relup warnings (fail-on-warnings is true)::${RELUP_WARNINGS}"
    exit 1
  fi
  echo "::warning title=systools reported relup warnings::${RELUP_WARNINGS}"
fi

UNSTARTED_MODULES=$(echo "$RPC_OUTPUT" | grep "RELUP_GUARD_UNSTARTED_MODULES:" | sed 's/^RELUP_GUARD_UNSTARTED_MODULES: //' || true)
if [ -n "$UNSTARTED_MODULES" ]; then
  MESSAGE="The relup loads ${UNSTARTED_MODULES} but has no :apply instruction anywhere in this upgrade script. If any of these are meant to run as a new supervised process (not just be loaded as code - e.g. a new GenServer added as a supervisor child), it will NOT actually be started: 'add_module' only loads the code, starting a new child needs its own explicit apply instruction (e.g. supervisor:start_child), same as the OTP appup cookbook's documented pattern for this exact case. If these are ordinary new modules that nothing needs to start, this is expected and safe to ignore."
  if [ "$FAIL_ON_WARNINGS" = "true" ]; then
    echo "::error title=Relup may not start new supervised children (fail-on-warnings is true)::${MESSAGE}"
    exit 1
  fi
  echo "::warning title=Relup may not start new supervised children::${MESSAGE}"
fi

NEW_OS_PID=$(./bin/"${RELEASE_NAME}" pid 2>/dev/null || true)
if [ -z "$NEW_OS_PID" ] || [ "$NEW_OS_PID" != "$OLD_OS_PID" ]; then
  echo "::error title=Node restarted during upgrade::The OS process id changed from ${OLD_OS_PID} to ${NEW_OS_PID:-<gone>} while applying the upgrade. release_handler reported the upgrade as successful, but the node was actually restarted rather than hot-upgraded in place - any running state this appup wasn't told to carry forward (GenServer state outside code_change, ETS tables, timers, in-flight requests) was lost exactly as it would be on a full deploy."
  exit 1
fi
echo "OS pid unchanged (${OLD_OS_PID}): confirmed this was a hot code swap, not a restart."

# The upgrade went through, and that says nothing about what it left out. A
# hot upgrade loads code. It does not start a child added to a supervisor,
# attach a handler that the new version attaches when it boots, or rebuild a
# cache the previous version filled. None of that fails, logs, or shows in a
# health check. What does show it is a node that booted the new release from
# scratch: whatever that node has and this one lacks, the upgrade did not do.
BOOT_DIFFERENCES=0
FRESH_BOOT_PROBLEM=""

# Prints the snapshot of the node whose release is the current directory, one
# sorted line per thing, or fails when the node did not answer in full.
take_snapshot() {
  local output
  output=$(run_with_timeout 60 ./bin/"${RELEASE_NAME}" rpc "$(cat "${SCRIPTS_DIR}/snapshot.exs")" 2>&1) || return 1
  grep -q "^RELUP_GUARD_SNAPSHOT_DONE" <<< "$output" || return 1
  echo "$output" | sed -n 's/^RELUP_GUARD_SNAPSHOT: //p' | LC_ALL=C sort -u
}

if [ "$FRESH_BOOT_CHECK" != "off" ]; then
  SNAPSHOT_DIR=$(mktemp -d "${RUNNER_TEMP:-/tmp}/relup-guard-snapshot.XXXXXX")

  if ! take_snapshot > "${SNAPSHOT_DIR}/upgraded"; then
    FRESH_BOOT_PROBLEM="the upgraded node did not answer the snapshot"
  fi

  # Two nodes of the same release cannot run at once, the second would find
  # the port of its endpoint taken, so the upgraded node is stopped first.
  ./bin/"${RELEASE_NAME}" stop >/dev/null 2>&1 || true
  stop_deadline=$((SECONDS + 30))
  while pgrep -f "relup_guard_old_${UNIQUE_SUFFIX}" >/dev/null 2>&1 && [ "$SECONDS" -lt "$stop_deadline" ]; do
    sleep 1
  done

  if [ -z "$FRESH_BOOT_PROBLEM" ]; then
    FRESH_DIR=$(mktemp -d "${RUNNER_TEMP:-/tmp}/relup-guard-new.XXXXXX")
    tar -xzf "$NEW_TARBALL" -C "$FRESH_DIR"
    cd "$FRESH_DIR" || exit 1
    export RELEASE_NODE="$FRESH_NODE"
    restrict_distribution_to_loopback "$NEW_VERSION"

    echo "Booting the new release (${NEW_VERSION}) from scratch, to compare it with the upgraded node..."
    ./bin/"${RELEASE_NAME}" daemon

    if ! wait_for_boot; then
      print_boot_log
      FRESH_BOOT_PROBLEM="the new release did not finish booting from scratch within ${BOOT_TIMEOUT}s, its boot log is printed above"
    elif ! take_snapshot > "${SNAPSHOT_DIR}/fresh"; then
      FRESH_BOOT_PROBLEM="the freshly booted node did not answer the snapshot"
    fi

    ./bin/"${RELEASE_NAME}" stop >/dev/null 2>&1 || true
  fi

  if [ -n "$FRESH_BOOT_PROBLEM" ]; then
    if [ "$FRESH_BOOT_CHECK" = "fail" ]; then
      echo "::error title=Could not compare with a fresh boot (fresh-boot-check is fail)::The upgrade to ${NEW_VERSION} succeeded, but ${FRESH_BOOT_PROBLEM}."
      exit 1
    fi
    echo "::warning title=Could not compare with a fresh boot::The upgrade to ${NEW_VERSION} succeeded, but ${FRESH_BOOT_PROBLEM}."
  else
    # What only the fresh boot has is what the upgrade did not create, for
    # every kind. What only the upgraded node has is reported for the kinds
    # that are fixed once a node has booted. A table, a registered process
    # or a term can also appear later, on first use, and the upgraded node
    # has simply run for longer.
    ONLY_FRESH=$(LC_ALL=C comm -23 "${SNAPSHOT_DIR}/fresh" "${SNAPSHOT_DIR}/upgraded")
    ONLY_UPGRADED=$(LC_ALL=C comm -13 "${SNAPSHOT_DIR}/fresh" "${SNAPSHOT_DIR}/upgraded" |
      grep -E "^(application|supervised|telemetry handler|logger handler|logger filter)$(printf '\t')" || true)

    count_lines() { if [ -n "$1" ]; then echo "$1" | wc -l | tr -d ' '; else echo 0; fi; }

    # A process that is not running comes first, a table or a term last.
    by_importance() {
      awk -F '\t' '{
        rank = 9
        if ($1 == "supervised") rank = 1
        else if ($1 == "application") rank = 2
        else if ($1 == "registered process") rank = 3
        else if ($1 == "telemetry handler") rank = 4
        else if ($1 == "logger handler" || $1 == "logger filter") rank = 5
        else if ($1 == "persistent_term") rank = 6
        print rank "\t" $0
      }' | LC_ALL=C sort -s -n -k1,1 | cut -f2-
    }

    if [ -n "$ONLY_FRESH" ]; then ONLY_FRESH=$(echo "$ONLY_FRESH" | by_importance); fi
    if [ -n "$ONLY_UPGRADED" ]; then ONLY_UPGRADED=$(echo "$ONLY_UPGRADED" | by_importance); fi
    BOOT_DIFFERENCES=$(($(count_lines "$ONLY_FRESH") + $(count_lines "$ONLY_UPGRADED")))

    if [ "$BOOT_DIFFERENCES" -eq 0 ]; then
      echo "The upgraded node matches a fresh boot of ${NEW_VERSION}: same applications, supervised processes, handlers, tables and cached terms."
    else
      echo "The upgraded node differs from a fresh boot of ${NEW_VERSION} in ${BOOT_DIFFERENCES} place(s):"
      if [ -n "$ONLY_FRESH" ]; then
        echo "  Only after a fresh boot, so the upgrade did not create it:"
        echo "$ONLY_FRESH" | sed "s/$(printf '\t')/: /; s/^/    /"
      fi
      if [ -n "$ONLY_UPGRADED" ]; then
        echo "  Only after the upgrade, so the upgrade left it behind:"
        echo "$ONLY_UPGRADED" | sed "s/$(printf '\t')/: /; s/^/    /"
      fi

      FIRST=$(printf '%s\n%s\n' "$ONLY_FRESH" "$ONLY_UPGRADED" | grep -v '^$' | head -n 3 | sed "s/$(printf '\t')/: /" | paste -sd ';' - | sed 's/;/; /g')
      MESSAGE="After the upgrade to ${NEW_VERSION} the node differs from one that booted that release from scratch in ${BOOT_DIFFERENCES} place(s), the full list is in the step log. First: ${FIRST}. A hot upgrade loads code, it does not start a child added to a supervisor, attach a handler the new version attaches at boot, or rebuild a cache the previous version filled. Each of these needs an instruction in the appup, a code_change/3, or a full deployment of this release."
      if [ "$FRESH_BOOT_CHECK" = "fail" ]; then
        echo "::error title=The upgraded node differs from a fresh boot (fresh-boot-check is fail)::${MESSAGE}"
        exit 1
      fi
      echo "::warning title=The upgraded node differs from a fresh boot::${MESSAGE}"
    fi
  fi
fi

# Only reachable with fail-on-relup-warnings left false (true exits above
# instead), so a warning here means the job's own overall status will
# read "success" - which, without this, would look identical in the job
# summary to a run with no warnings at all. The whole point of that
# summary is being visible at a glance without opening step logs; a
# warning that only shows up by opening them anyway defeats that.
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  if [ -n "$RELUP_WARNINGS" ] || [ -n "$UNSTARTED_MODULES" ] || [ "$BOOT_DIFFERENCES" -gt 0 ] || [ -n "$FRESH_BOOT_PROBLEM" ]; then
    echo "had-warnings=true" >> "$GITHUB_OUTPUT"
  else
    echo "had-warnings=false" >> "$GITHUB_OUTPUT"
  fi
  echo "boot-differences=${BOOT_DIFFERENCES}" >> "$GITHUB_OUTPUT"
fi

echo "Hot upgrade to ${NEW_VERSION} succeeded."
