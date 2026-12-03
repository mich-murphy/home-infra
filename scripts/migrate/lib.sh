#!/usr/bin/env bash
# Shared helpers for scripts/migrate/<service>.sh. Source this file; do not run it.

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

need() {
  local t
  for t in "$@"; do command -v "$t" >/dev/null || die "missing tool: $t"; done
}

# Run a command on the source host over SSH. The host comes from the
# environment so that no address is committed.
src_ssh() {
  : "${MIGRATE_SOURCE_HOST:?set MIGRATE_SOURCE_HOST to the SSH destination of docker-host}"
  ssh -n -o BatchMode=yes -o ConnectTimeout=8 "$MIGRATE_SOURCE_HOST" "$@"
}

# src_run <word>...: run the words as one remote command, quoted safely.
src_run() {
  local cmd
  printf -v cmd '%q ' "$@"
  src_ssh "$cmd"
}

# Flux suspend/resume through the documented spec.suspend field, so the
# helper needs no flux CLI. https://fluxcd.io/flux/components/kustomize/kustomizations/#suspend
flux_suspend() { kubectl -n flux-system patch kustomization "$1" --type merge -p '{"spec":{"suspend":true}}' >/dev/null; }
flux_resume() { kubectl -n flux-system patch kustomization "$1" --type merge -p '{"spec":{"suspend":false}}' >/dev/null; }

FAILS=0
# check <name> <expected> <actual>: print one line and count mismatches.
check() {
  if [ "$2" = "$3" ]; then
    printf 'PASS %-34s expected=%s actual=%s\n' "$1" "$2" "$3"
  else
    printf 'FAIL %-34s expected=%s actual=%s\n' "$1" "$2" "$3"
    FAILS=$((FAILS + 1))
  fi
}
