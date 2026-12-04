#!/usr/bin/env bash
# Approval gates shared by auto-submit.sh and ack-approve.sh. Source it, then:
#   approval_blocker owner/repo <pr json>   prints why the PR can't be approved yet, as one sentence, or nothing.
# It blocks a draft, a title or label with "WIP", "DNM" or "do not merge", and CI that isn't green on the PR's head.
# Only the latest run of each check counts, so a re-run replaces an earlier failure. Skipped checks pass.
# While checks are pending, or none have started in a repo that runs CI on PRs, it waits up to CI_WAIT seconds
# (default 1200), checking every CI_POLL seconds (default 30). A repo whose recent PRs ran no checks at all
# (forecastdocs) counts as having no CI, which passes.
# PR_REVIEWER_WAIVED_CHECKS (comma-separated names) never block, for a check that can only pass after approval.

ci_state() {
  local repo=$1 sha=$2
  {
    gh api "repos/$repo/commits/$sha/check-runs?per_page=100" --paginate \
      --jq '.check_runs[] | {name, id, state: (if .status == "completed" then .conclusion else "pending" end)}'
    gh api "repos/$repo/commits/$sha/status" --jq '.statuses[] | {name: .context, id, state}'
  } | jq -rs --arg waived "${PR_REVIEWER_WAIVED_CHECKS:-}" '
    ["failure", "error", "timed_out", "cancelled", "action_required", "startup_failure", "stale"] as $bad
    | ($waived | split(",") | map(sub("^ +"; "") | sub(" +$"; "")) | map(select(. != ""))) as $skip
    | length as $runs
    | [group_by(.name)[] | max_by(.id) | select(.name as $n | $skip | index($n) | not)]
    | if $runs == 0 then "none"
      elif any(.state as $s | $bad | index($s)) then
        "failing " + ([.[] | select(.state as $s | $bad | index($s)) | "`\(.name)`"] | join(", "))
      elif any(.state == "pending") then "pending"
      else "green" end'
}

# Whether any of the repo's 5 latest other PRs ran a check, so a PR with none yet is still waiting for CI.
runs_pr_ci() {
  local repo=$1 pr=$2 sha
  for sha in $(gh api "repos/$repo/pulls?state=all&per_page=6" --jq ".[] | select(.number != $pr) | .head.sha" | head -5); do
    [ "$(gh api "repos/$repo/commits/$sha/check-runs?per_page=1" --jq .total_count)" = 0 ] || return 0
  done
  return 1
}

approval_blocker() {
  local repo=$1 pr_json=$2 pr sha state waited=0
  pr=$(jq -r .number <<<"$pr_json")
  sha=$(jq -r .head.sha <<<"$pr_json")
  if [ "$(jq -r .draft <<<"$pr_json")" = true ]; then
    echo "the PR is still a draft. Re-request my review when it's ready."
    return
  fi
  if jq -e '[.title, .labels[].name] | any(test("\\b(do[\\s_-]*not[\\s_-]*merge|dnm|wip)\\b"; "i"))' <<<"$pr_json" >/dev/null; then
    echo "the PR is marked do not merge. Re-request my review when it's ready."
    return
  fi
  while :; do
    state=$(ci_state "$repo" "$sha")
    if [ "$state" = none ] && ! runs_pr_ci "$repo" "$pr"; then
      return
    fi
    case $state in
      green) return ;;
      failing*)
        echo "CI is failing (${state#failing }). Re-request my review once it passes."
        return
        ;;
    esac
    if [ "$waited" -ge "${CI_WAIT:-1200}" ]; then
      if [ "$state" = none ]; then
        echo "no CI checks have run on this commit. Re-request my review once they have."
      else
        echo "CI is still running. Re-request my review once it's green."
      fi
      return
    fi
    sleep "${CI_POLL:-30}"
    waited=$((waited + ${CI_POLL:-30}))
  done
}
