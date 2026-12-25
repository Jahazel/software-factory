---
name: new-project
description: Set up a project from nothing, or finish the setup of an existing one - GitHub repo, issue tracker and labels, wiki registration, verify skill, software factory. Use when the user wants to start a new project or repo, or asks what setup a project is missing.
---

# New project

The one entry point for project setup. Each step owns one row of the **audit** and is done when its row reads `done`, so the skill is safe to rerun and picks up where the last run stopped.

`/setup-pstack` stays out of this: it configures the computer, not a project.

Run from `~/Workspace`, the home repo. Clones live in `code/<id>`. The project id is the GitHub repo name, in lowercase with hyphens.

## 1. Audit

For a new project, first ask for whatever the user has not said, one question at a time: what it is in one sentence, its id, and public or private. Recommend private when it will hold personal or client data; otherwise public, because GitHub runs the factory free there.

Run the read-only audit:

```sh
~/.claude/skills/new-project/audit.sh <id>
```

It reads the default branch on GitHub, so unpushed work reads as `missing`. Check the clone's `git status` and open PRs before you redo a row. On exit code 2 the audit could not finish: fix the cause it prints, then rerun.

Show the user the rows as a short table, then the plan: which steps will run, which wait, and what goes to GitHub (repo, commits, labels). Ask for one go-ahead. That approval covers steps 2 to 4. Done when the user approves the plan.

## 2. Repo

- **Nothing exists:** from `code/`, run `gh repo create <id> --public|--private --add-readme --clone --description "<the one sentence>"`.
- **Only a local folder exists:** list what a push would publish, tracked files and history, and clear any secret or private data with the user first. Then run `gh repo create <id> --public|--private --source=<folder> --push`.
- **Only the GitHub repo exists:** clone it into `code/`.

Leave the stack and app code to the first feature.

## 3. Agent setup

1. Give the repo an `AGENTS.md`, and a `CLAUDE.md` whose only line is `@AGENTS.md`. When one already holds instructions, keep them, and move a lone `CLAUDE.md`'s content into `AGENTS.md`. Add the `## Shared workspace memory` section from `code/freelance-site/AGENTS.md`.
2. Read `~/.claude/skills/setup-matt-pocock-skills/SKILL.md` and follow it. Only the user can invoke that skill by name, so work from the file. These answers are settled, so skip their questions: GitHub issues, default triage labels, single-context docs, and the `## Agent skills` block goes in `AGENTS.md`. Still show the draft before you write it.
3. Run `tools/labels/sync.sh <owner>/<id>` to give the labels their shared colors.
4. Land the files. In a repo this run created, commit to `main` and push. In any other repo, use the `worktree` skill and open a PR. The row reads `done` after the user merges it.

## 4. Registration

Follow "Add a project" in `wiki/pages/projects.md`, with `projects/project-template.md` for the profile. `node tools/check/check.ts` checks the wiki rules. Name the profile and the wiki page `<id>.md`. Write only what the user or the repo confirms; mark the rest unknown. Append the `wiki/log.md` entry.

Leave the Workspace edits uncommitted and tell the user.

## 5. Verify skill

Waits until the app runs. When it does, run `create-verification-skill`. When the repo's own rules say to have no verify skill, report the row as `declined`. While the app does not run, report the row as `later`: the Feature playbook runs that skill once there is an app to drive.

## 6. Software factory

Waits for step 5, because the factory's smoke test starts the app. Then ask whether the user wants the factory for this project. It sends the user's Claude and GitHub sign-ins to the repo as secrets, so it needs its own yes. On yes, follow "Add a project" in `wiki/pages/factory-setup.md`, copying from the connected project closest in stack, and add the worker to the jobs table in `projects/index.md`. On no, report the row as `declined`.

## 7. Report

Rerun the audit and show its final rows, with `later` and `declined` where they apply. For each unfinished row, name what it waits for. End with the next move: for a new project, `/grill-with-docs` in `code/<id>` to settle what to build first.
