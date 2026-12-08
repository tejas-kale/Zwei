#!/usr/bin/env bash
# merge-gate: decides whether a PR may land on main, and lands agent-queue PRs.
# Sets the required commit status "merge-gate" on the PR head. See docs/ci.md.
#   merge-gate.sh <pr>            evaluate, and land the PR if every check holds
#   merge-gate.sh <pr> --approve  Tejas's override: land it regardless
set -euo pipefail

pr="$1"
mode="${2:-}"
repo="$GITHUB_REPOSITORY"
owner="tejas-kale"
[[ $pr =~ ^[0-9]+$ ]] || { echo "not a PR number: $pr"; exit 1; }

json=$(gh pr view "$pr" -R "$repo" \
  --json number,state,headRefName,headRefOid,isCrossRepository,labels,comments,commits,files)
[[ $(jq -r .state <<<"$json") == OPEN ]] || { echo "PR #$pr is not open"; exit 0; }
sha=$(jq -r .headRefOid <<<"$json")
branch=$(jq -r .headRefName <<<"$json")

set_status() {
  gh api "repos/$repo/statuses/$sha" -f state="$1" -f context=merge-gate -f description="$2" >/dev/null
  echo "merge-gate #$pr: $1: $2"
}
has_label() { jq -e --arg l "$1" '.labels | map(.name) | index($l)' <<<"$json" >/dev/null; }
land() {
  set_status success "$1"
  gh pr merge "$pr" -R "$repo" --squash --delete-branch
}
stuck() {
  set_status failure "$1"
  if ! has_label needs-human; then
    gh pr edit "$pr" -R "$repo" --add-label needs-human >/dev/null
    gh pr comment "$pr" -R "$repo" --body "<!-- agent-queue:stuck agent=merge-gate -->
@$owner merge-gate stopped this PR: $1" >/dev/null
  fi
  exit 0
}

if [[ $mode == --approve ]]; then land "Approved by hand"; exit 0; fi

# PRs outside the pipeline (Tejas's own branches, forks) are merged by hand, as before.
if [[ $(jq -r .isCrossRepository <<<"$json") == true ||
      ! $branch =~ ^agent/(claude|codex|antigravity)/issue-[0-9]+$ ]]; then
  set_status success "Not an agent-queue PR: merge by hand"
  exit 0
fi
writer="${BASH_REMATCH[1]}"
case $writer in
  claude) reviewer=codex ;;
  codex) reviewer=claude ;;
  antigravity) reviewer=codex ;;
esac

if has_label needs-human; then set_status failure "Labelled needs-human"; exit 0; fi
if ! has_label review-addressed; then set_status pending "Waiting for review and fix"; exit 0; fi

# 1. Review trail: the paired reviewer's review, then the writer's reply, both by the owner account.
review=$(jq -c --arg o "$owner" --arg m "<!-- agent-queue:review reviewer=$reviewer -->" \
  '[.comments[] | select(.author.login == $o and (.body | startswith($m)))] | first // empty' <<<"$json")
[[ -n $review ]] || stuck "no review comment from $reviewer"
review_at=$(jq -r .createdAt <<<"$review")
fixed=$(jq -r --arg o "$owner" --arg m "<!-- agent-queue:fixed agent=$writer -->" --arg t "$review_at" \
  '[.comments[] | select(.author.login == $o and (.body | startswith($m)) and .createdAt > $t)] | length' <<<"$json")
(( fixed > 0 )) || stuck "no reply from $writer after the review"
if ! jq -e '.body | test("## Blocking\\s+None"; "i")' <<<"$review" >/dev/null; then
  later=$(jq --arg t "$review_at" '[.commits[] | select(.committedDate > $t)] | length' <<<"$json")
  (( later > 0 )) || stuck "the review has blocking findings but no commit came after it"
fi

# 2. Protected paths always need Tejas. Docs-only PRs skip CI (ci.yml paths-ignore).
protected=()
docs_only=1
while IFS= read -r f; do
  case $f in
    .github/* | AGENTS.md | */AGENTS.md | CLAUDE.md | */CLAUDE.md | .codex/* | .agents/* | .claude/* | */.claude/* | \
    scripts/* | project.yml | */project.yml | Config/* | *.entitlements | \
    Package.swift | */Package.swift | Package.resolved | */Package.resolved | package.json | */package.json | \
    package-lock.json | */package-lock.json)
      protected+=("$f") ;;
  esac
  case $f in
    *.md | docs/* | .scratch/*) ;;
    *) docs_only=0 ;;
  esac
done < <(jq -r '.files[].path' <<<"$json")
(( ${#protected[@]} == 0 )) || stuck "touches protected paths: ${protected[*]}"

# 3. CI on the head commit.
if (( docs_only )); then
  land "Review trail OK, docs only (CI skipped)"
  exit 0
fi
run=$(gh run list -R "$repo" --workflow ci.yml --commit "$sha" --limit 1 --json status,conclusion)
run_status=$(jq -r '.[0].status // "none"' <<<"$run")
conclusion=$(jq -r '.[0].conclusion // ""' <<<"$run")
if [[ $run_status != completed ]]; then set_status pending "Waiting for CI"; exit 0; fi
[[ $conclusion == success ]] || stuck "CI finished: $conclusion"

land "Review trail, paths and CI OK"
