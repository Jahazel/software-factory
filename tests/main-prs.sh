#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/pulls" "$work/prs"
cat > "$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "issue view") echo '{"title":"Add docs","body":"Update docs.","author":{"login":"owner"},"labels":[],"comments":[]}' ;;
  "pr view") cat "$FIXTURE/prs/$3.json" ;;
  "api "*)
    [ ! -e "$FIXTURE/gh-down" ] || { echo "HTTP 502" >&2; exit 1; }
    sha=${2#repos/owner/project/commits/}; sha=${sha%/pulls}
    { cat "$FIXTURE/pulls/$sha.json" 2>/dev/null || echo '[]'; } | jq -r "$4" ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH" FIXTURE="$work" GITHUB_REPOSITORY=owner/project GITHUB_REPOSITORY_OWNER=owner GITHUB_RUN_ID=5 GH_TOKEN=test-token

repo="$work/checkout"
git init --quiet -b main "$repo"
git -C "$repo" config user.name fixture
git -C "$repo" config user.email fixture@example.invalid
commit() { git -C "$repo" add -A && git -C "$repo" commit --quiet -m "$1" && git -C "$repo" rev-parse HEAD; }
merged_in() { echo "[{\"number\":$2,\"merged_at\":\"t\",\"base\":{\"ref\":\"main\"}},{\"number\":99,\"merged_at\":null,\"base\":{\"ref\":\"main\"}}]" > "$work/pulls/$1.json"; }
printf 'weeklyUploadWeek\n' > "$repo/app.ts"
printf 'one\n' > "$repo/notes.md"
printf 'clean\n' > "$repo/other.md"
commit initial >/dev/null
git init --bare --quiet "$work/origin.git"
git -C "$repo" remote add origin "$work/origin.git"
git -C "$repo" push --quiet -u origin main

git -C "$repo" checkout --quiet -b factory/issue-7-x-1
printf 'weeklyUploadWeek(branch)\n' > "$repo/app.ts"
printf 'branch\n' > "$repo/notes.md"
commit "branch work" >/dev/null
git -C "$repo" push --quiet origin factory/issue-7-x-1
git -C "$repo" checkout --quiet main
git -C "$repo" branch --quiet -D factory/issue-7-x-1

printf 'mayStartWeeklyUpload\n' > "$repo/app.ts"
merged_in "$(commit 'Rename the weekly upload check')" 1128
printf 'main notes\n' > "$repo/notes.md"
merged_in "$(commit 'Owner notes PR')" 1140
printf 'mayStartWeeklyUpload()\n' > "$repo/app.ts"
commit 'Direct push to main' >/dev/null
printf 'clean on main\n' > "$repo/other.md"
merged_in "$(commit 'Clean change')" 1150
git -C "$repo" push --quiet origin main
cat > "$work/prs/1128.json" <<'EOF'
{"title":"Rename weeklyUploadWeek","body":"## Problem\r\n\r\nThe name hid what it checks.\r\n\r\n## Summary\r\n\r\nRenamed `weeklyUploadWeek` to `mayStartWeeklyUpload`.\r\n\r\n## Evidence\r\n\r\nSecret screenshot text.\r\n"}
EOF
echo '{"title":"Owner notes","body":"Just notes, no sections."}' > "$work/prs/1140.json"

file="$work/resolve.md"
(cd "$repo" && MODE=resolve bash "$root/scripts/prepare-issue.sh" 7 "$file" "$work/task" factory/issue-7-x-1 >/dev/null)
section=$(sed -n '/^# Main PRs that changed each conflicted file$/,$p' "$file")
app=$(sed -n '/^## `app.ts`$/,/^#/{/^- /p}' <<<"$section")
notes=$(sed -n '/^## `notes.md`$/,/^#/{/^- /p}' <<<"$section")
grep -qF -- '- PR #1128: Rename weeklyUploadWeek' <<<"$app" || { echo "FAIL: app.ts does not list PR #1128"; echo "$section"; exit 1; }
grep -qF -- 'in no PR: Direct push to main' <<<"$app" || { echo "FAIL: app.ts does not list the direct push"; exit 1; }
grep -qF -- '- PR #1140: Owner notes' <<<"$notes" || { echo "FAIL: notes.md does not list PR #1140"; exit 1; }
if grep -qF '#1140' <<<"$app" || grep -qF '#1128' <<<"$notes"; then echo "FAIL: a PR is listed under a file it did not change"; exit 1; fi
for unwanted in other.md '#1150' '#99'; do
  if grep -qF -- "$unwanted" <<<"$section"; then echo "FAIL: \"$unwanted\" is in the list, but it did not conflict or merge"; exit 1; fi
done
echo 'ok: each conflicted file lists the main PRs and PR-less commits that changed it, and only those'
intent=$(sed -n '/^### PR #1128: Rename weeklyUploadWeek$/,/^### /p' <<<"$section")
grep -qx '#### Problem' <<<"$intent" && grep -qx 'The name hid what it checks.' <<<"$intent" \
  && grep -qx '#### Summary' <<<"$intent" && grep -qF 'to `mayStartWeeklyUpload`.' <<<"$intent" \
  || { echo "FAIL: PR #1128's Problem and Summary are missing"; echo "$section"; exit 1; }
if grep -qF 'Secret screenshot' <<<"$section" || grep -q $'\r' <<<"$section"; then echo "FAIL: the list holds body text beyond Problem and Summary"; exit 1; fi
grep -qF 'Its body has no Problem or Summary section. Read it with `gh pr view 1140`.' <<<"$section" \
  || { echo "FAIL: PR #1140 without sections gets no pointer"; exit 1; }
test "$(grep -c '^### PR #1128' <<<"$section")" = 1
echo 'ok: each PR gives its Problem and Summary once, and a PR without them says so'
test "$(git -C "$work/task" status --porcelain)" = ""
test "$(git -C "$work/task" rev-parse HEAD)" = "$(git -C "$repo" rev-parse origin/factory/issue-7-x-1)"
echo 'ok: listing the conflicts leaves the branch and worktree unchanged'

drop_task() { git -C "$repo" worktree remove --force "$1" && git -C "$repo" branch --quiet -D factory/issue-7-x-1; }
drop_task "$work/task"
touch "$work/gh-down"
(cd "$repo" && MODE=resolve bash "$root/scripts/prepare-issue.sh" 7 "$work/down.md" "$work/task-down" factory/issue-7-x-1 >/dev/null)
grep -qx 'The factory could not list them. Find them as "Merge the newest main" says.' "$work/down.md" \
  || { echo "FAIL: a GitHub failure does not say the list is missing"; exit 1; }
test "$(grep -c '^# Main PRs' "$work/down.md")" = 1
rm "$work/gh-down"
echo 'ok: when GitHub cannot answer, the issue file says the list is missing and the run goes on'
drop_task "$work/task-down"

(cd "$repo" && MODE=continue bash "$root/scripts/prepare-issue.sh" 7 "$work/continue.md" "$work/task-continue" factory/issue-7-x-1 >/dev/null)
if grep -q '^# Main PRs' "$work/continue.md"; then echo "FAIL: a continue run got the resolve list"; exit 1; fi
echo 'ok: only resolve runs get the list'

git -C "$repo" checkout --quiet -b factory/issue-8-y-1 origin/main
printf 'clean branch\n' > "$repo/new.md"
commit "clean branch work" >/dev/null
git -C "$repo" push --quiet origin factory/issue-8-y-1
git -C "$repo" checkout --quiet main
git -C "$repo" branch --quiet -D factory/issue-8-y-1
(cd "$repo" && MODE=resolve bash "$root/scripts/prepare-issue.sh" 8 "$work/clean.md" "$work/task-clean" factory/issue-8-y-1 >/dev/null)
grep -qx 'Merging main into this branch conflicts in no file.' "$work/clean.md" \
  || { echo "FAIL: a clean merge does not say it conflicts in no file"; exit 1; }
echo 'ok: a clean merge, sent for a repeated migration number, says no file conflicts'
