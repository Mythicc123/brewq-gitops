#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

# main only takes pull requests with a green lint, so a drill ships like any other change.
ship() {
  local title
  title=$(git log -1 --format=%s)
  git push --quiet origin "HEAD:refs/heads/$branch" || stop "Push failed."
  gh pr create --base main --head "$branch" --title "$title" \
    --body "Opened by scripts/drill.sh for the local kind cluster." || stop "Could not open the pull request."
  # A new pull request has no checks for the first few seconds.
  for _ in {1..30}; do
    [[ -z "$(gh pr checks "$branch" --required --json name --jq '.[].name' 2>/dev/null)" ]] || break
    sleep 2
  done
  gh pr checks "$branch" --required --watch --fail-fast --interval 5 || stop "The checks did not pass."
  gh pr merge "$branch" --rebase --match-head-commit "$(git rev-parse HEAD)" ||
    fail "Could not confirm the merge. Check the pull request for $branch before continuing."
  printf 'Merged to main at %s.\n' "$(date +%T)"
  git switch --quiet main
  git pull --quiet --ff-only origin main
  git branch --quiet -D "$branch"
  git push --quiet origin --delete "$branch" || printf 'Delete the branch %s on GitHub by hand.\n' "$branch" >&2
}

stop() {
  fail "$1 main is unchanged. The commit is on $branch: finish it by hand, or run git switch main and close any open pull request."
}

[[ $# -eq 1 ]] || fail "Usage: $0 {01-bad-release|02-slow-release|03-crashloop|04-memory-leak|rollback}"
name=$1
case "$name" in
  01-bad-release) expression='.chaos.errorRate = "0.3"'; alert=BrewqAvailabilityBurnFast ;;
  02-slow-release) expression='.chaos.latencyMs = "400"'; alert=BrewqLatencyBurnFast ;;
  03-crashloop) expression='.chaos.crashOnStart = "true"'; alert=BrewqPodCrashLooping ;;
  04-memory-leak) expression='.chaos.leakMbPerMin = "40"'; alert=BrewqPodOOMKilled ;;
  rollback) ;;
  *) fail "Unknown drill: $name" ;;
esac

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
values=envs/local/brewq-values.yaml
[[ "$(git branch --show-current)" == main ]] || fail "Switch to main before running a drill."
[[ -z "$(git status --porcelain)" ]] || fail "Start with a clean working tree."
git fetch origin main
[[ "$(git rev-parse HEAD)" == "$(git rev-parse FETCH_HEAD)" ]] ||
  fail "Local main must match origin/main. Reconcile it before continuing."
gh auth status >/dev/null 2>&1 || fail "Sign in with gh auth login first."
branch="drill/$name-$(date +%Y%m%d-%H%M%S)"

if [[ "$name" == rollback ]]; then
  commit=$(git log -1 --format=%H --grep='^drill: ' -- "$values")
  [[ -n "$commit" ]] || fail "No drill commit found."
  reverted=$(git log -1 --format=%H --fixed-strings --grep="This reverts commit $commit.")
  [[ -z "$reverted" ]] || fail "The latest drill commit was already reverted."
  git switch --quiet -c "$branch"
  git revert --no-edit "$commit"
else
  yq -e '(.chaos.errorRate == "0") and (.chaos.latencyMs == "0") and
    (.chaos.leakMbPerMin == "0") and (.chaos.crashOnStart == "false")' "$values" >/dev/null ||
    fail "Restore the baseline chaos values before starting another drill."

  candidate=$(mktemp "${values}.XXXXXX")
  trap 'rm -f -- "$candidate"' EXIT
  yq "$expression" "$values" > "$candidate"
  if git --no-pager diff --no-index -- "$values" "$candidate"; then
    fail "The drill would make no change."
  else
    [[ $? -eq 1 ]] || fail "Could not show the drill diff."
  fi

  printf 'Merge drill %s into main through a pull request? [y/N] ' "$name"
  if ! read -r answer || [[ "$answer" != y && "$answer" != Y ]]; then
    printf '%s\n' 'Cancelled.'
    exit 0
  fi

  git switch --quiet -c "$branch"
  cat "$candidate" > "$values"
  rm -f -- "$candidate"
  git add -- "$values"
  git commit --only -m "drill: $name" -- "$values"
fi

ship

if [[ "$name" == rollback ]]; then
  printf '%s\n' 'Watch the brewq rollout recover and the firing alert clear in Grafana.'
else
  printf 'Watch for %s. See drills/%s.md for expected timing and rollback.\n' "$alert" "$name"
fi
printf '%s\n' 'Watch next with make status, make alerts and http://argocd.localtest.me.'
