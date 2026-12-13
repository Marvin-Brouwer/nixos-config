# shellcheck shell=bash
# Part of sysupdate.sh, inlined into it at build time.
# The checkout an update builds from: current with its upstream before, and
# the running system's match when there is nothing to update.

# An update builds this checkout against a newer lock, then commits and pushes
# the lock. From a checkout behind its upstream that activates a system without
# the commits it lacks, the push is rejected, and pulling afterwards leaves the
# running system behind the config with every input current. So it offers to
# pull first, and stops when you say no.
#
# A fast-forward only: a checkout that has diverged is a merge or rebase to
# do by hand. A failed fetch (offline) is a warning: what is checked out still
# builds.
require_current_checkout() {
  local upstream behind answer
  upstream=$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null) \
    || return 0

  info "Fetching $upstream..."
  if ! git fetch -q; then
    warn "could not fetch $upstream, going on with what is checked out"
    return 0
  fi

  behind=$(git rev-list --count "HEAD..$upstream")
  [ "$behind" -eq 0 ] && return 0

  git merge-base --is-ancestor HEAD "$upstream" \
    || die "this checkout and $upstream have diverged. Rebase or merge by hand, then run \`$PREFIX sys update\` again."

  echo
  git --no-pager log --oneline --no-decorate "HEAD..$upstream"
  echo
  read -r -p "  This checkout is $behind commit(s) behind $upstream. Pull them first? [y/N] " answer
  echo
  case "$answer" in
    y|Y) ;;
    *)   info "Nothing changed. An update from here would build without them."; exit 0 ;;
  esac

  git merge -q --ff-only "$upstream" || die "the fast-forward failed, see the output above"
  info "Pulled. The update below includes them."
}

# Every input is current, so there is nothing to bump. What is left to tell is
# whether the running system is the one this checkout builds; when it is not,
# `config build` is the command for it, not this one. Either way the cached
# notice is checked again, because it may still be saying otherwise.
explain_nothing_to_update() {
  local drv
  info "Every input is already at its newest revision."
  info "Comparing the running system with $REPO..."
  drv=$(system_drv "$REPO" "$REPO/flake.lock") \
    || die "could not evaluate the system in $REPO"

  if [ "$(system_out "$drv")" = "$(readlink -f /run/current-system)" ]; then
    info "The running system is built from it, nothing to do."
  else
    warn "The running system is not built from $REPO as it is now. \`$PREFIX config build\` builds and switches to it."
  fi

  [ -f "$STATE_DIR/status.txt" ] && refresh_notice
  exit 0
}
