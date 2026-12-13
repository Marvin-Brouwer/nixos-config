# shellcheck shell=bash
# `sysupdate-check`, the background job behind the notice, run by a systemd
# timer. main, at the bottom, is the whole run in order.
#
# Built by default.nix with writeShellApplication: the tools it calls come from
# runtimeInputs on PATH, and the variables checked below are set by Nix ahead
# of this script.
#
# Evaluating the configuration is the only way to know what changed: Nix has
# no package index to diff against the way apt does. That is why this is a
# timer job with a cached result rather than something a shell could do.

set -uo pipefail

: "${STATE_DIR:?}" "${HOST_NAME:?}" "${PREFIX:?}" "${WATCH:?}"
: "${MIN_INTERVAL:?}" "${RETRY_INTERVAL:?}" "${REBOOT_HINT:?}" "${DIFF_PY:?}"

# Defines highlight.
# shellcheck source=../../../lib/highlight.sh
. "$HIGHLIGHT"

# Defines repo_root.
# shellcheck source=../../../lib/config-repo.sh
. "$CONFIG_REPO"

# Defines info, warn, die, candidate_lock, input_revs, system_drv and
# system_out.
# shellcheck source=helpers.sh
. "$HELPERS"

# A staged update outranks a pending one: the answer is already "restart",
# so there is nothing worth a full eval until that system is the running
# one. Once it is, this falls through and the marker clears itself.
skip_if_staged() {
  if [ -f "$STATE_DIR/staged" ] \
    && [ "$(readlink -f "$(cat "$STATE_DIR/staged")")" \
      != "$(readlink -f /run/current-system)" ]; then
    echo "[sysupdate] an update is staged, nothing to check"
    exit 0
  fi
}

# Rate limit here rather than in the timer: timer state does not survive a
# WSL shutdown, and on a machine that is off overnight it does not survive
# that either. A file does.
skip_if_checked_recently() {
  local now last interval
  [ -z "$FORCE" ] && [ -f "$STAMP" ] || return 0
  now=$(date +%s)
  last=$(stat -c %Y "$STAMP")
  interval=$MIN_INTERVAL
  [ -f "$STATE_DIR/last-failed" ] && interval=$RETRY_INTERVAL
  if [ "$((now - last))" -lt "$interval" ]; then
    echo "[sysupdate] checked $(( (now - last) / 60 ))m ago, nothing to do"
    exit 0
  fi
}

enter_repo() {
  REPO=$(repo_root) || {
    echo "[sysupdate] /etc/nixos is not a git repository, skipping" >&2
    exit 0
  }

  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
}

# A failure leaves the previous status files exactly as they were. That is
# the cache-then-revalidate half: the first shell after boot shows the last
# known answer rather than nothing, and a flaky network never blanks it.
# Exit 0 regardless, so a missing network does not show up as a failed unit.
fail() {
  echo "[sysupdate] $*" >&2
  touch "$STATE_DIR/last-failed"
  exit 0
}

resolve_candidate() {
  candidate_lock "$REPO" "$TMP/candidate.lock" >/dev/null \
    || fail "could not resolve the newest inputs"
  input_revs "$REPO/flake.lock" "$TMP/candidate.lock" > "$TMP/inputs.json" \
    || fail "could not read the lock files"
}

# Evaluating drvPath instantiates the whole system without realising it: the
# derivations are enough to know every package's version, and nothing is
# downloaded or built.
#
# Sets SAME_SYSTEM when that system is the one already running. Its store path
# comes straight from the derivation, so this is exact where the closure diff
# below is a heuristic: nothing to apply means nothing to report, whatever the
# names in the closures make of it.
evaluate_candidate() {
  local drv
  drv=$(system_drv "$REPO" "$TMP/candidate.lock") \
    || fail "could not evaluate the new system"
  echo "$drv" > "$TMP/candidate.drv"

  SAME_SYSTEM=""
  [ "$(system_out "$drv")" = "$(readlink -f /run/current-system)" ] \
    && SAME_SYSTEM=1
}

# Whether any input would move. When none does, the candidate is simply what
# the checkout builds today, and a difference from the running system is a
# rebuild that never happened (a pull, a failed run), which `config build`
# applies and `sys update` has nothing to offer for.
set_mode() {
  BEHIND=""
  [ -z "$SAME_SYSTEM" ] || return 0
  jq -e 'all(.[]; .old == .new)' "$TMP/inputs.json" >/dev/null && BEHIND=1
}

# The candidate side is a derivation closure and the running side an output
# closure, so this compares build-time against runtime. Names present on
# one side only fall out in the diff; only version changes are reported.
#
# The same system has nothing to diff, so both lists stay empty and only
# moved inputs, if any, can still make a notice.
list_closures() {
  : > "$TMP/new"
  : > "$TMP/old"
  [ -z "$SAME_SYSTEM" ] || return 0

  nix-store -q --requisites "$(cat "$TMP/candidate.drv")" \
    | grep '\.drv$' > "$TMP/new" || fail "empty candidate closure"
  nix-store -q --requisites /run/current-system > "$TMP/old" \
    || fail "could not read the running closure"
}

# A system behind its own checkout says so, and names the command that fixes
# it, rather than sending you to `sys update` to be told it is up to date.
render_notice() {
  local mode=(--command "$PREFIX sys update")
  [ -z "$BEHIND" ] || mode=(--behind --command "$PREFIX config build")

  python3 "$DIFF_PY" \
    --old "$TMP/old" \
    --new "$TMP/new" \
    --watch "$WATCH" \
    --inputs "$TMP/inputs.json" \
    --state-dir "$STATE_DIR" \
    --reboot-hint "$REBOOT_HINT" \
    "${mode[@]}" \
    || fail "could not render the notice"
}

main() {
  FORCE=""
  [ "${1:-}" = "--force" ] && FORCE=1

  mkdir -p "$STATE_DIR"
  STAMP="$STATE_DIR/last-attempt"

  skip_if_staged
  skip_if_checked_recently
  enter_repo

  # Count the attempt before making it, so a run that dies mid-eval still
  # rate limits the next one.
  touch "$STAMP"

  resolve_candidate
  evaluate_candidate
  set_mode
  list_closures
  render_notice

  rm -f "$STATE_DIR/last-failed"
  echo "[sysupdate] check complete"
}

main "$@"
