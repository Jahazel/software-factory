#!/usr/bin/env bash
# Report which setup steps a project has. Read-only.
# Usage: audit.sh <project-id>
# Prints one tab-separated row per check: step, check, done|missing, detail.
# Exit codes: 0 audit finished (rows may be missing), 2 audit could not finish.
set -euo pipefail

die() { echo "audit: $*" >&2; exit 2; }
[[ $# -eq 1 && $1 =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "usage: $0 <project-id> (lowercase letters, digits, hyphens)"
id=$1
workspace="${WORKSPACE:-$HOME/Workspace}"
[[ -f $workspace/projects/index.md ]] || die "no projects/index.md in $workspace. Set WORKSPACE to the home repo."
owner=$(gh api user -q .login) || die "GitHub sign-in failed. Run: gh auth status"
repo="$owner/$id"

row() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}"; }
# check <step> <name> <detail when missing> <command...>
check() {
  local step=$1 name=$2 detail=$3; shift 3
  if "$@"; then row "$step" "$name" done; else row "$step" "$name" missing "$detail"; fi
}
# missing_from <newline list> <wanted...>: prints the wanted names that are not in the list
missing_from() {
  local have=$1 out='' want; shift
  for want in "$@"; do grep -qxF -- "$want" <<<"$have" || out+="${out:+, }$want"; done
  printf '%s' "$out"
}
# report <step> <name> <newline list> <wanted...>
report() {
  local step=$1 name=$2 gaps; shift 2
  gaps=$(missing_from "$@")
  row "$step" "$name" "$([[ -z $gaps ]] && echo done || echo missing)" "$gaps"
}

files='' labels='' secrets='' guide='' on_github=0
if view=$(gh api "repos/$repo" -q '[.full_name, .visibility, .default_branch] | @tsv' 2>&1); then
  on_github=1
  IFS=$'\t' read -r full visibility branch <<<"$view"
  # GitHub follows renames, so a different name here is a different project.
  [[ $full == "$repo" ]] || die "$repo now points to $full. Use that id."
  if tree=$(gh api "repos/$repo/git/trees/$branch?recursive=1" -q '.tree[].path' 2>&1); then
    files=$tree
  elif [[ $tree != *"HTTP 409"* ]]; then # 409: the repo has no commits yet
    die "cannot read the files of $repo: $tree"
  fi
  labels=$(gh label list -R "$repo" --limit 500 --json name -q '.[].name') || die "cannot read the labels of $repo"
  secrets=$(gh secret list -R "$repo" --json name -q '.[].name') || die "cannot read the secret names of $repo"
  for f in AGENTS.md CLAUDE.md; do
    if grep -qxF "$f" <<<"$files"; then
      text=$(gh api "repos/$repo/contents/$f?ref=$branch" -H 'Accept: application/vnd.github.raw') || die "cannot read $f in $repo"
      guide+=$text$'\n'
    fi
  done
elif [[ $view != *"HTTP 404"* ]]; then
  die "cannot read $repo: $view"
fi

if (( on_github )); then row 2-repo github done "$repo, $visibility"; else row 2-repo github missing "$repo"; fi
check 2-repo clone "code/$id" test -e "$workspace/code/$id/.git"

report 3-agent-setup instructions "$files" AGENTS.md CLAUDE.md
check 3-agent-setup wiki-bridge "AGENTS.md does not point to ../../wiki/index.md" grep -qF '../../wiki/index.md' <<<"$guide"
report 3-agent-setup docs "$files" docs/agents/issue-tracker.md docs/agents/triage-labels.md docs/agents/domain.md
check 3-agent-setup docs-pointer "AGENTS.md does not point to docs/agents/" grep -qF 'docs/agents/' <<<"$guide"
report 3-agent-setup triage-labels "$labels" needs-triage needs-info ready-for-agent ready-for-human wontfix

check 4-registration profile "projects/$id.md" test -f "$workspace/projects/$id.md"
check 4-registration registry "no link in projects/index.md" grep -qF "]($id.md)" "$workspace/projects/index.md"
check 4-registration wiki-page "wiki/pages/$id.md" test -f "$workspace/wiki/pages/$id.md"
check 4-registration wiki-parts "no link in wiki/pages/projects.md" grep -qF "]($id.md)" "$workspace/wiki/pages/projects.md"
check 4-registration wiki-index "no link in wiki/index.md" grep -qF "](pages/$id.md)" "$workspace/wiki/index.md"

check 5-verify verify-skill "no verify skill" grep -qE '^\.(claude|agents)/skills/verify/SKILL\.md$' <<<"$files"

report 6-factory files "$files" .github/workflows/factory-orchestrator.yml .github/workflows/factory-worker.yml \
  .factory/setup.sh .factory/smoke.sh .factory/worker-rules.md
report 6-factory secrets "$secrets" CLAUDE_CODE_OAUTH_TOKEN FACTORY_GITHUB_TOKEN
report 6-factory factory-labels "$labels" ready-for-agent agent:in-progress agent:blocked
