#!/usr/bin/env bash
# Apply the event's PR-only commits to an isolated fixed LLVM checkout.
set -euo pipefail

: "${LLVM_BASELINE_SHA:?Missing configured LLVM baseline SHA}"
: "${GITHUB_STEP_SUMMARY:?}" "${GITHUB_OUTPUT:?}"
repo=${1:?need LLVM checkout}
provenance=${2:?need replay provenance file}
base=${PR_BASE_SHA:-}
head=${PR_HEAD_SHA:-}

fail() {
  printf '::error::%s\n' "$1"
  printf '\n**%s**\n' "$1" >> "$GITHUB_STEP_SUMMARY"
  exit 1
}

[[ "$LLVM_BASELINE_SHA" =~ ^[0-9a-f]{40}$ ]] || fail 'Invalid fixed LLVM baseline SHA.'
refs=("$LLVM_BASELINE_SHA")
if [[ ${GITHUB_EVENT_NAME:-} == pull_request || -n "$base" || -n "$head" ]]; then
  [[ "$base" =~ ^[0-9a-f]{40}$ && "$head" =~ ^[0-9a-f]{40}$ ]] || fail 'Invalid PR event base/head SHAs.'
  refs+=("$base" "$head")
fi

mkdir -p -- "$(dirname -- "$provenance")"
git init --quiet "$repo"
git -C "$repo" remote add origin "${GITHUB_SERVER_URL:?}/${GITHUB_REPOSITORY:?}.git"
auth=$(printf 'x-access-token:%s' "${CHECKOUT_TOKEN:?}" | base64 -w0)
printf '::add-mask::%s\n' "$auth"
export CHECKOUT_AUTH="AUTHORIZATION: basic $auth"
unset CHECKOUT_TOKEN
# Full history of the event SHAs is required; a shallow range can silently omit commits.
for attempt in {1..10}; do
  if GIT_TERMINAL_PROMPT=0 timeout --kill-after=5s 15m git -C "$repo" \
      -c protocol.version=2 --config-env="http.$GITHUB_SERVER_URL/.extraheader=CHECKOUT_AUTH" \
      fetch --no-tags --no-recurse-submodules origin "${refs[@]}"; then
    break
  fi
  (( attempt < 10 )) || fail 'Failed to fetch the fixed LLVM baseline and PR history after 10 attempts.'
  sleep 10
done
unset CHECKOUT_AUTH auth
export GIT_LFS_SKIP_SMUDGE=1
git -C "$repo" checkout --quiet --detach "$LLVM_BASELINE_SHA"
[[ $(git -C "$repo" rev-parse HEAD) == "$LLVM_BASELINE_SHA" ]] || fail 'Fixed LLVM checkout does not match the configured SHA.'
[[ $(git -C "$repo" rev-parse --is-shallow-repository) == false ]] || fail 'Full commit history is required to determine the PR commit range.'
printf 'baseline_sha=%s\npr_base_sha=%s\npr_head_sha=%s\n' "$LLVM_BASELINE_SHA" "$base" "$head" > "$provenance"
printf '### Fixed LLVM baseline\n\n- Baseline: `%s`\n- PR base: `%s`\n- PR head: `%s`\n' \
  "$LLVM_BASELINE_SHA" "${base:-baseline-only}" "${head:-baseline-only}" >> "$GITHUB_STEP_SUMMARY"

if [[ -n "$base" || -n "$head" ]]; then
  git -C "$repo" merge-base "$base" "$head" >/dev/null || fail 'PR base and head have no common ancestor.'
  merges=$(git -C "$repo" rev-list --merges "$base..$head")
  if [[ -n "$merges" ]]; then
    printf '\nPR-only merge commits:\n\n' >> "$GITHUB_STEP_SUMMARY"
    sed 's/^/    /' <<< "$merges" >> "$GITHUB_STEP_SUMMARY"
    fail 'Fixed-baseline replay requires linear PR commits. Rebase the PR onto its target branch and retry.'
  fi
  commits=$(git -C "$repo" rev-list --reverse --topo-order "$base..$head")
  for commit in $commits; do
    printf 'pr_commit=%s\n' "$commit" >> "$provenance"
  done
  for commit in $commits; do
    printf 'Replaying %s\n' "$commit"
    # Keep already-applied/empty commits, and use a reproducible committer date.
    date=$(git -C "$repo" show -s --format=%cI "$commit")
    if GIT_COMMITTER_DATE="$date" git -C "$repo" \
        -c user.name='LLVM PR Gate' -c user.email='llvm-pr-gate@users.noreply.github.com' \
        -c commit.gpgSign=false -c core.hooksPath=/dev/null -c rerere.enabled=false \
        cherry-pick --keep-redundant-commits "$commit"; then
      continue
    fi
    conflicts=$(git -C "$repo" -c core.quotePath=true diff --name-only --diff-filter=U)
    if [[ -n "$conflicts" ]]; then
      printf '\nConflicting files for `%s`:\n\n' "$commit" >> "$GITHUB_STEP_SUMMARY"
      sed 's/^/    /' <<< "$conflicts" >> "$GITHUB_STEP_SUMMARY"
      git -C "$repo" cherry-pick --abort || true
      fail "PR commit $commit conflicts with fixed LLVM baseline $LLVM_BASELINE_SHA. Resolve the compatibility issue and retry."
    fi
    git -C "$repo" cherry-pick --abort 2>/dev/null || true
    fail "Failed to cherry-pick PR commit $commit onto $LLVM_BASELINE_SHA; see the replay log."
  done
fi

sha=$(git -C "$repo" rev-parse HEAD)
printf 'llvm_sha=%s\n' "$sha" >> "$provenance"
printf 'sha=%s\n' "$sha" >> "$GITHUB_OUTPUT"
printf -- '- LLVM source SHA built by this check: `%s`\n' "$sha" >> "$GITHUB_STEP_SUMMARY"
