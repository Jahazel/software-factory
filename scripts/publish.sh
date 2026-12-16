#!/usr/bin/env bash
# Usage: publish.sh <outbox>   Needs GH_TOKEN, GITHUB_REPOSITORY, GITHUB_REPOSITORY_OWNER,
# GITHUB_RUN_ID, ISSUE, MODE (new, continue, or resolve), BRANCH, PROMPT, RUN_URL.
# Outbox files: head.bundle or no-commits (from pack-outbox.sh), pr.md (title line, blank line, body), evidence/
# (images and videos the PR attaches), draft (opens the PR as a draft), follow-ups.md (one
# ready-for-human issue for the PR's serious Open items), backlog.md (one comment on the
# Follow-up backlog issue for the rest), comments/*.md, blocked.md; the gardener also
# writes issues/*.md (a "title: ..." line, a "labels: ..." line that publish ignores, a blank
# line, the body), report.md,
# backlog-summary.md (a comment on the open Follow-up backlog issue), and close. START_LABEL,
# when set, is the label that starts a worker; publish adds it to the gardener issues that start
# without the owner.
# Exit 0 after a refusal: it blocks the issue or PR. Exit 1 when GitHub fails: settle then blocks.
# When gh opens the PR with evidence attached but then reports an error, publish notes it on the PR
# and goes on.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
repo="$GITHUB_REPOSITORY"
max_bytes=60000
partial_upload=2

text_refusal() {
  local f
  for f in "$1"/pr.md "$1"/follow-ups.md "$1"/backlog.md "$1"/backlog-summary.md "$1"/blocked.md "$1"/report.md "$1"/comments/*.md "$1"/issues/*.md; do
    [ -e "$f" ] || continue
    [ -f "$f" ] && [ ! -L "$f" ] || { echo "${f#"$1"/} is not a plain file"; return; }
    [ "$(wc -c <"$f")" -le "$max_bytes" ] || { echo "${f#"$1"/} is larger than $max_bytes bytes"; return; }
    [ -n "$(head -1 "$f" | tr -d '[:space:]')" ] || { echo "${f#"$1"/} has an empty first line"; return; }
  done
}

# Reads closing references (from closing_refs) on stdin; $1 names where they came from.
closing_refusal() {
  local n labels
  for n in $(grep -vx "$ISSUE" | sort -u); do
    [[ "$n" =~ ^[0-9]+$ ]] || { echo "$1 closes $n, which is not in this repo"; return; }
    [ "$PROMPT" = gardener.md ] || { echo "$1 closes #$n, which is not issue #$ISSUE"; return; }
    labels=$(gh issue view "$n" --repo "$repo" --json state,labels --jq 'select(.state == "OPEN") | [.labels[].name] | join(",")') || return 1
    [[ ",$labels," == *",gardening:lesson,"* ]] || { echo "$1 closes #$n, which is not an open gardening:lesson issue"; return; }
  done
}

post_once() {
  local first comments
  first=$(head -1 "$2")
  comments=$(gh api --paginate "repos/$repo/issues/$1/comments" --jq '.[].body | split("\n")[0]') || return 1
  grep -qxF "$first" <<<"$comments" && return 0
  gh api "repos/$repo/issues/$1/comments" -f body="$(cat "$2")

$publish_marker" >/dev/null
}

block_target() {
  post_once "$1" "$2" || return 1
  gh api "repos/$repo/issues/$1/labels" -f 'labels[]=agent:blocked' >/dev/null
}

refuse_and_exit() {
  local note
  note=$(mktemp)
  echo "Factory publish refused: $2. Run: $RUN_URL" >"$note"
  echo "Refused: $2"
  block_target "$1" "$note" || exit 1
  exit 0
}

pgit() {
  github_git -C "$work" -c core.hooksPath=/dev/null "$@"
}

# Checks the head that BRANCH holds after publish: the bundle's head when bundle $1 exists, else the
# pushed head (a continue run that added no commit). Prints why it is refused, or nothing.
fetch_and_check_branch() {
  local bundle="$1" remote_tip base violations reason
  pgit fetch --quiet origin "+refs/heads/main:refs/remotes/origin/main" || return 1
  remote_tip=$(pgit ls-remote origin "refs/heads/$BRANCH" | awk '{ print $1 }') || return 1
  [ -z "$remote_tip" ] || pgit fetch --quiet origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH" || return 1
  [ "$MODE" = new ] || [ -n "$remote_tip" ] || { echo "branch $BRANCH is gone from GitHub"; return; }
  if [ -f "$bundle" ]; then
    pgit bundle verify --quiet "$bundle" >/dev/null 2>&1 || { echo "the commits could not be read"; return; }
    pgit fetch --quiet "$bundle" "+refs/heads/$BRANCH:refs/factory/head" 2>/dev/null || { echo "the bundle holds no branch $BRANCH"; return; }
  else
    pgit update-ref refs/factory/head "refs/remotes/origin/$BRANCH" || return 1
  fi
  base=$(pgit merge-base refs/remotes/origin/main refs/factory/head) || { echo "the branch shares no history with main"; return; }
  [ "$MODE" = resolve ] || [ "$base" != "$(pgit rev-parse refs/factory/head)" ] || { echo "the branch holds no commits past main"; return; }
  violations=$(cd "$work" && tree_violations "$base" refs/factory/head) || { echo "the changed files could not be checked"; return; }
  [ -z "$violations" ] || { echo "the change touches files only the owner may change: $(paste -sd, - <<<"$violations" | sed 's/,/, /g')"; return; }
  # A push runs the pushed commit's workflows, so a branch from an older main could run removed ones.
  pgit diff --quiet refs/remotes/origin/main refs/factory/head -- .github .gitmodules || { echo "the branch's .github/ differs from main's"; return; }
  reason=$(pgit log --format=%B "$base..refs/factory/head" | closing_refs | closing_refusal "a commit message") || return 1
  [ -z "$reason" ] || { echo "$reason"; return; }
  if [ "$MODE" != new ]; then
    pgit merge-base --is-ancestor "refs/remotes/origin/$BRANCH" refs/factory/head || echo "the new head does not build on the pushed head of $BRANCH; the factory never force-pushes"
  elif [ -n "$remote_tip" ] && [ "$remote_tip" != "$(pgit rev-parse refs/factory/head)" ]; then
    echo "branch $BRANCH already holds other commits"
  fi
}

# Prints the number of the open PR on BRANCH, after it opens one when none is open, with the
# outbox's evidence files attached.
open_pr() {
  local outbox="$1" draft="$2" stage body existing url f attach=() status=0
  existing=$(gh pr list --repo "$repo" --head "$BRANCH" --state open --json number --jq '.[0].number // ""') || return 1
  [ -z "$existing" ] || { echo "$existing"; return 0; }
  stage=$(mktemp -d)
  body="$stage/body.md"
  tail -n +3 "$outbox/pr.md" >"$body"
  # Not grep -q: its early exit fails the pipe under pipefail and adds a second Closes line.
  closing_refs <"$body" | grep -x "$ISSUE" >/dev/null || printf '\nCloses #%s\n' "$ISSUE" >>"$body"
  for f in "$outbox"/evidence/*; do
    [ -f "$f" ] || continue
    cp "$f" "$stage/"
    attach+=(--attach "$stage/${f##*/}")
  done
  # gh 2.102 matches a ./name reference to an --attach file only in its current folder.
  url=$(cd "$stage" && gh pr create --repo "$repo" --base main --head "$BRANCH" ${draft:+--draft} \
    --title "$(head -1 "$outbox/pr.md" | sed -E 's/^#+ *//')" ${attach[@]+"${attach[@]}"} --body-file "$body") || status=$?
  [[ "$url" =~ /pull/([0-9]+)$ ]] || { echo "gh pr create printed no PR URL: $url" >&2; return 1; }
  echo "${BASH_REMATCH[1]}"
  [ "$status" = 0 ] && return 0
  [ "${#attach[@]}" -gt 0 ] && return "$partial_upload"
  return 1
}

file_follow_ups() {
  local pr="$1" title="Follow-ups from PR #$1" body found
  found=$(gh issue list --repo "$repo" --state all --label ready-for-human --limit 500 --json title) || return 1
  [ -z "$(jq -r --arg t "$title" '.[] | select(.title == $t) | .title' <<<"$found")" ] || return 0
  gh label create ready-for-human --repo "$repo" --color D93F0B --description "Needs the owner; the factory never starts it" >/dev/null 2>&1 || true
  body=$(mktemp)
  { echo "Found while working #$ISSUE in PR #$pr, outside that issue's scope. The factory never starts this issue; the owner decides what to do with each item."; echo; cat "$2"; } >"$body"
  gh issue create --repo "$repo" --title "$title" --label ready-for-human --body-file "$body" >/dev/null || return 1
  echo "Filed $title."
}

backlog_issue() {
  gh issue list --repo "$repo" --state open --label follow-up-backlog --limit 50 --json number --jq 'map(.number) | min // ""'
}

add_to_backlog() {
  local pr="$1" n note
  n=$(backlog_issue) || return 1
  if [ -z "$n" ]; then
    gh label create follow-up-backlog --repo "$repo" --color FBCA04 --description "Small follow-ups the weekly gardener sorts for the owner" >/dev/null 2>&1 || true
    gh label create ready-for-human --repo "$repo" --color D93F0B --description "Needs the owner; the factory never starts it" >/dev/null 2>&1 || true
    n=$(gh issue create --repo "$repo" --title "Follow-up backlog" --label follow-up-backlog --label ready-for-human \
      --body "**Type:** Follow-up backlog. Each factory PR adds one comment with the small items it found outside its issue. The weekly gardener sorts the new ones in its report. The factory never starts this issue.") || return 1
    n="${n##*/}"
    gh issue pin "$n" --repo "$repo" >/dev/null 2>&1 || echo "Could not pin #$n; it still works unpinned."
  fi
  note=$(mktemp)
  { echo "From PR #$pr (issue #$ISSUE):"; echo; cat "$2"; } >"$note"
  post_once "$n" "$note" || return 1
  echo "Added PR #$pr's small follow-ups to #$n."
}

# Prints GitHub's own list of the issues the open PR on BRANCH closes, in closing_refs form.
linked_issues() {
  gh pr view "$BRANCH" --repo "$repo" --json closingIssuesReferences \
    | jq -r --arg repo "$repo" '.closingIssuesReferences[]
      | if ("\(.repository.owner.login)/\(.repository.name)" | ascii_downcase) == ($repo | ascii_downcase)
        then .number else "\(.repository.owner.login)/\(.repository.name)#\(.number)" end'
}

# File $2 holds one "<n><tab><title>" line per filed issue. Each line of the report is read left to
# right; at each spot the longest title that starts there wins and the scan moves past it, so a
# title inside another title is never numbered. A title that already follows #<digits> keeps it.
number_titles() {
  local numbered
  [ -s "$2" ] || return 0
  numbered=$(mktemp)
  if awk -F'\t' '
    NR == FNR { k++; n[k] = $1; t[k] = substr($0, length($1) + 2); next }
    {
      line = $0; out = ""
      while (1) {
        at = 0
        for (i = 1; i <= k; i++) { p = index(line, t[i]); if (p && (!at || p < at)) { at = p; best = i } }
        if (!at) break
        pre = substr(line, 1, at - 1)
        if (pre !~ /#[0-9]+ $/) { pre = pre "#" n[best] " "; changed = 1 }
        out = out pre t[best]
        line = substr(line, at + length(t[best]))
      }
      print out line
    }
    END { exit !changed }
  ' <(awk -F'\t' '{ print length($0) - length($1) "\t" $0 }' "$2" | sort -rn | cut -f2-) "$1" >"$numbered"; then
    cp "$numbered" "$1"
  fi
}

# Files the gardener issue in file $1. The file name, not the agent's labels line, sets its kind:
# cleanup.md, 1.md to 3.md for refactor ideas, retro-1.md to retro-3.md; any other name is skipped.
# $2 is the gardening PR's number, or empty when the pass opened none. A retro issue also gets
# ready-for-human. With START_LABEL set, a cleanup issue waits for the report issue, which the
# gardening PR closes, and then starts; a refactor idea rated Strong or Worth exploring starts now.
# An open issue of the same kind with the same title is reused, so a retry finishes the link and the label.
# $3, when set, is the file that collects "<n><tab><title>" for number_titles.
create_issue() {
  local title kind labels=() body n start="" reused="" had
  case "${1##*/}" in
    cleanup.md) kind=gardening:cleanup ;;
    [1-3].md) kind=gardening:refactor-idea ;;
    retro-[1-3].md) kind=gardening:retro ;;
    *) echo "Skipped ${1##*/}: not a gardener issue file name."; return 0 ;;
  esac
  title=$(sed -n '1s/^title: *//p' "$1")
  [ -n "$title" ] || { echo "Skipped ${1##*/}: no title line."; return 0; }
  [ "$kind" != gardening:refactor-idea ] || [[ "$title" == refactor\(* ]] || { echo "Skipped ${1##*/}: a refactor idea's title starts with refactor(."; return 0; }
  labels=(--label "$kind")
  if [ "$kind" = gardening:retro ]; then
    gh label create ready-for-human --repo "$repo" --color D93F0B --description "Needs the owner; the factory never starts it" >/dev/null 2>&1 || true
    labels+=(--label ready-for-human)
  fi
  body=$(mktemp)
  tail -n +4 "$1" >"$body"
  n=$(gh issue list --repo "$repo" --state open --label "$kind" --search "\"$title\" in:title" --json number,title \
    | jq -r --arg t "$title" '[.[] | select(.title == $t)] | .[0].number // ""') || return 1
  if [ -z "$n" ]; then
    n=$(gh issue create --repo "$repo" --title "$title" --body-file "$body" "${labels[@]}") || return 1
    n="${n##*/}"
  else
    reused=yes
    # The strength that starts a reused idea comes from the filed issue, not from this outbox.
    gh issue view "$n" --repo "$repo" --json body --jq .body >"$body" || return 1
  fi
  [ -z "${3:-}" ] || printf '%s\t%s\n' "$n" "$title" >>"$3"
  [ -n "${START_LABEL:-}" ] || return 0
  if [ "$kind" = gardening:cleanup ] && [ -n "$2" ]; then
    if ! gh api "repos/$repo/issues/$n/dependencies/blocked_by" --jq '.[].number' | grep -qx "$ISSUE"; then
      gh api --method POST "repos/$repo/issues/$n/dependencies/blocked_by" \
        -F issue_id="$(gh api "repos/$repo/issues/$ISSUE" --jq .id)" >/dev/null || return 1
    fi
    start=yes
  elif [ "$kind" = gardening:refactor-idea ] && grep -m1 '^\*\*Rank:\*\*' "$body" | grep -qE '\*\*Strength:\*\* (Strong|Worth exploring)'; then
    start=yes
  fi
  [ -n "$start" ] || return 0
  # A reused issue that ever had the start label got it before; the owner may have removed it since.
  if [ -n "$reused" ]; then
    had=$(gh api --paginate "repos/$repo/issues/$n/events" \
      | jq -r --arg l "$START_LABEL" '.[] | select(.event == "labeled" and .label.name == $l) | .id') || return 1
    [ -z "$had" ] || { echo "#$n had $START_LABEL before; not adding it again."; return 0; }
  fi
  gh issue edit "$n" --repo "$repo" --add-label "$START_LABEL" >/dev/null || return 1
  echo "Filed #$n with $START_LABEL."
}

[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
outbox="$1"
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/publish-XXXXXX")/clone

case "$MODE" in
  new|continue|resolve) ;;
  *) echo "Unknown MODE $MODE."; exit 1 ;;
esac
if [ "$MODE" = resolve ]; then
  target=$(gh pr list --repo "$repo" --head "$BRANCH" --state open --json number,isCrossRepository \
    --jq '[.[] | select(.isCrossRepository | not)] | .[0].number // ""')
  [ -n "$target" ] || { echo "No open PR on $BRANCH; nothing to publish."; exit 0; }
  valid_factory_branch "$BRANCH" "$ISSUE" || refuse_and_exit "$target" "branch $BRANCH is not a factory branch of issue #$ISSUE"
else
  target="$ISSUE"
  author=$(gh issue view "$ISSUE" --repo "$repo" --json author --jq .author.login)
  [ "$author" = "$GITHUB_REPOSITORY_OWNER" ] || { echo "Issue #$ISSUE was opened by $author, not the owner."; exit 1; }
  if [ "$MODE" = new ]; then
    valid_factory_branch "$BRANCH" "$ISSUE" "$GITHUB_RUN_ID" || refuse_and_exit "$target" "branch $BRANCH is not this run's factory branch"
  else
    valid_factory_branch "$BRANCH" "$ISSUE" || refuse_and_exit "$target" "branch $BRANCH is not a factory branch of issue #$ISSUE"
  fi
fi
if [ -n "${START_LABEL:-}" ] && ! valid_trigger "$START_LABEL"; then
  echo "START_LABEL $START_LABEL is a label the factory or the owner uses for something else; no gardener issue starts."
  START_LABEL=""
fi
if [ "$PROMPT" = gardener.md ]; then
  gh issue view "$ISSUE" --repo "$repo" --json labels --jq '[.labels[].name] | index("gardening:report") != null' | grep -qx true \
    || refuse_and_exit "$target" "a gardener run works only on a gardening:report issue"
fi
if [ ! -d "$outbox" ]; then echo "No outbox: the agent job ended early. Settle releases the claim."; exit 0; fi
outbox=$(cd "$outbox" && pwd)

reason=$(text_refusal "$outbox")
[ -z "$reason" ] || refuse_and_exit "$target" "$reason"
if [ -f "$outbox/pr.md" ]; then
  [ "$MODE" != resolve ] || refuse_and_exit "$target" "a resolve job opens no PR"
  [ -f "$outbox/head.bundle" ] || { [ "$MODE" = continue ] && [ -f "$outbox/no-commits" ]; } \
    || refuse_and_exit "$target" "the PR has no commits"
  reason=$(closing_refs <"$outbox/pr.md" | closing_refusal "the PR body") || exit 1
  [ -z "$reason" ] || refuse_and_exit "$target" "$reason"
  reason=$(pr_body_refusal "$outbox")
  [ -z "$reason" ] || refuse_and_exit "$target" "$reason"
  reason=$(evidence_refusal "$outbox")
  [ -z "$reason" ] || refuse_and_exit "$target" "$reason"
fi
if [ -f "$outbox/head.bundle" ] || { [ "$MODE" = continue ] && [ -f "$outbox/pr.md" ]; }; then
  github_git clone --quiet --filter=blob:none --no-checkout "${PUBLISH_REMOTE:-https://github.com/$repo}" "$work"
  reason=$(fetch_and_check_branch "$outbox/head.bundle") || exit 1
  [ -z "$reason" ] || refuse_and_exit "$target" "$reason"
fi

for f in "$outbox"/comments/*.md; do [ ! -f "$f" ] || [ "$MODE" = resolve ] || post_once "$target" "$f"; done
if [ -f "$outbox/head.bundle" ]; then
  pgit push --quiet origin "refs/factory/head:refs/heads/$BRANCH"
  echo "Pushed $BRANCH."
fi
if [ -f "$outbox/pr.md" ]; then
  open_status=0
  pr=$(open_pr "$outbox" "$([ ! -e "$outbox/draft" ] || echo draft)") || open_status=$?
  [ "$open_status" = 0 ] || [ "$open_status" = "$partial_upload" ] || exit 1
  echo "PR #$pr is open."
  reason=$(linked_issues | closing_refusal "GitHub says the PR") || exit 1
  if [ -n "$reason" ]; then
    gh pr close "$BRANCH" --repo "$repo" >/dev/null
    refuse_and_exit "$target" "$reason; the PR is closed"
  fi
  [ ! -f "$outbox/follow-ups.md" ] || file_follow_ups "$pr" "$outbox/follow-ups.md" || exit 1
  [ ! -f "$outbox/backlog.md" ] || add_to_backlog "$pr" "$outbox/backlog.md" || exit 1
  if [ "$open_status" = "$partial_upload" ]; then
    note=$(mktemp)
    echo "Factory publish: gh reported an error after it opened this PR, so some evidence images may be missing. Attach them with \`gh pr edit --attach\` from the run's outbox artifact. Run: $RUN_URL" >"$note"
    post_once "$pr" "$note" || exit 1
  fi
fi
if [ "$PROMPT" = gardener.md ]; then
  numbers=$(mktemp)
  for f in "$outbox"/issues/*.md; do [ ! -f "$f" ] || create_issue "$f" "${pr:-}" "$numbers"; done
  if [ -f "$outbox/report.md" ]; then
    report=$(mktemp)
    cp "$outbox/report.md" "$report"
    number_titles "$report" "$numbers"
    gh issue edit "$ISSUE" --repo "$repo" --body-file "$report" >/dev/null
  fi
  if [ -f "$outbox/backlog-summary.md" ]; then
    n=$(backlog_issue) || exit 1
    if [ -n "$n" ]; then
      note=$(mktemp)
      { echo "Gardener summary from #$ISSUE:"; echo; cat "$outbox/backlog-summary.md"; } >"$note"
      post_once "$n" "$note" || exit 1
      echo "Posted the backlog summary on #$n."
    fi
  fi
fi
if [ -f "$outbox/blocked.md" ]; then
  block_target "$target" "$outbox/blocked.md"
  echo "Blocked #$target."
elif [ "$PROMPT" = gardener.md ] && [ -e "$outbox/close" ] && [ -z "${pr:-}" ]; then
  gh issue close "$ISSUE" --repo "$repo" --reason completed >/dev/null
fi
echo "Published the outbox of #$ISSUE."
