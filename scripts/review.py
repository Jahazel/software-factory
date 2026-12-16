#!/usr/bin/env python3
import argparse
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


def stop(process):
    process.poll()
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait()


SCOPE = """\
## Scope rules

- Check whether the change meets the issue and introduces defects. Trace affected
  callers when needed to prove a regression caused by the change.
- Report actionable findings with file and line, evidence, impact, and the issue
  requirement or changed behavior it violates.
- Exclude pre-existing defects, unrelated cleanup, optional improvements, and style
  preferences. Mention an unrelated discovery only under Open items; it cannot
  block this issue or trigger a fix or another review round.
- Stay read-only. Use tools to inspect and reproduce claims. Return a report under
  400 words. Run no nested reviewers or review skill.
"""

AXES = {
    "standards": ("Standards", "Check applicable documented standards in the changed code "
                  "where a violation affects this issue's correctness or required conventions. "
                  "Read the repository's instruction files (AGENTS.md, CLAUDE.md, README.md, "
                  "and the files they point to) that apply to the changed paths."),
    "spec": ("Spec", "Check the change against the issue below for missing requirements, "
             "incorrect behavior, and scope creep."),
}


def git(*args):
    result = subprocess.run(["git", *args], capture_output=True, text=True)
    return result.stdout.strip() if result.returncode == 0 else None


def report_text(path):
    raw = path.read_text() if path.exists() else ""
    try:
        return json.loads(raw).get("result") or raw
    except (ValueError, AttributeError):
        return raw


def merge_section(base, head, conflicted):
    merge = git("rev-list", "--merges", "-1", "--abbrev-commit", f"{base}..{head}") or head[:7]
    files = "\n".join(f"- `{name}`" for name in conflicted)
    return ("## Merge resolution\n\nThis branch merged main in "
            f"`{merge}` and resolved conflicts in these files:\n\n{files}\n\n"
            f"See the resolution with `git diff {merge}^1 {merge} -- {' '.join(conflicted)}`. "
            "Check that each conflicted file keeps what both this branch and main meant, and "
            "that the merged result breaks neither change.\n")


def build_prompts(kind, base, head, issue, context, previous, conflicted):
    commits = git("log", "--format=- %h %s", f"{base}..{head}")
    if kind == "resolve":
        focus = ("A merge of main into this branch was resolved. The branch's own change was "
                 "reviewed before, so report only defects that the resolution brings in.")
    elif kind == "fix" and conflicted:
        focus = ("This is a fix round after a merge of main. Review the whole change, and check "
                 "whether the previous findings are resolved.")
    elif kind == "fix":
        focus = ("This is a fix round. Review the fixes since the last reviewed commit and their "
                 "direct effects, and check whether the previous findings are resolved.")
    else:
        focus = "Review the whole change."
    shared = [f"## Change\n\n{focus}\n\nDiff: `git diff {base}..{head}`\n\nCommits:\n{commits}\n",
              SCOPE]
    if conflicted:
        shared.append(merge_section(base, head, conflicted))
    if previous:
        shared.append("## Previous round findings\n\n" + "\n\n".join(
            f"### {AXES[axis][0]}\n\n{report_text(previous / f'{axis}.json')}" for axis in AXES))
    if context:
        shared.append(f"## Notes from the worker\n\n{context}")
    shared.append(f"## Issue\n\nThe issue file follows to the end of this prompt.\n\n{issue}")
    return {axis: f"# {title} review\n\nYou are the {title} reviewer. {task}\n\n" + "\n".join(shared)
            for axis, (title, task) in AXES.items()}


def main():
    parser = argparse.ArgumentParser(description="Run one bounded review round.")
    parser.add_argument("kind", choices=("initial", "resolve", "fix"))
    parser.add_argument("--base", help="review base; default: the previous round's head for a "
                        "fix round without --conflicted, else merge-base with origin/main")
    parser.add_argument("--issue", type=Path, help="issue file; default: issue.md beside "
                        "$FACTORY_REVIEW_DIR")
    parser.add_argument("--context", type=Path, help="extra notes for both reviewers")
    parser.add_argument("--conflicted", nargs="+", metavar="FILE",
                        help="files that conflicted in a committed merge of main; reviews "
                        "the whole branch from its merge-base with origin/main")
    args = parser.parse_args()
    root = Path(os.environ["FACTORY_REVIEW_DIR"])
    root.mkdir(parents=True, exist_ok=True)
    with (root / "lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit("Review incomplete: another round is running.")
        rounds = sorted(root.glob("round-*"))
        if len(rounds) >= 3 or (args.kind != "fix") != (len(rounds) == 0):
            sys.exit("Review incomplete: one initial or resolve round plus two fix rounds only.")
        if args.kind == "resolve" and not args.conflicted:
            sys.exit("Review not started: a resolve round needs --conflicted.")
        previous = rounds[-1] if rounds else None
        base = args.base
        if previous:
            last = json.loads((previous / "status.json").read_text())
            if last["status"] != "completed":
                sys.exit("Review incomplete: a failed or interrupted round cannot retry.")
            base = base or (None if args.conflicted else last["head"])
        base = base or git("merge-base", "HEAD", "origin/main") or "origin/main"
        base = git("rev-parse", "--verify", "--quiet", f"{base}^{{commit}}")
        if not base:
            sys.exit("Review not started: the review base does not resolve.")
        if args.conflicted and git("rev-parse", "--verify", "--quiet", "MERGE_HEAD"):
            sys.exit("Review not started: commit the merge before the review.")
        head = git("rev-parse", "HEAD")
        if not git("diff", "--name-only", base, head):
            sys.exit(f"Review not started: no committed change since {base}.")
        issue_path = args.issue or root.parent / "issue.md"
        try:
            issue = issue_path.read_text()
            context = args.context.read_text() if args.context else ""
        except OSError as error:
            sys.exit(f"Review not started: {error}")
        prompts = build_prompts(args.kind, base, head, issue, context, previous,
                                args.conflicted)
        directory = root / f"round-{len(rounds) + 1}"
        directory.mkdir()
        status = {"status": "incomplete", "kind": args.kind, "base": base, "head": head}
        status_path = directory / "status.json"
        status_path.write_text(json.dumps(status) + "\n")
        processes = []
        outputs = []
        started = time.monotonic()
        warning = float(os.environ.get("FACTORY_REVIEW_WARN_SECONDS", "300"))
        limit = float(os.environ.get("FACTORY_REVIEW_LIMIT_SECONDS", "600"))
        warned = False
        try:
            for axis, prompt in prompts.items():
                output = (directory / f"{axis}.json").open("w")
                outputs.append(output)
                error = (directory / f"{axis}.stderr").open("w")
                outputs.append(error)
                with (directory / f"{axis}.prompt.md").open("w+") as source:
                    source.write(prompt)
                    source.seek(0)
                    processes.append(subprocess.Popen(
                        ["claude", "-p", "--model", "claude-opus-5-5", "--effort", "high",
                         "--permission-mode", "plan", "--no-session-persistence",
                         "--output-format", "json"],
                        stdin=source, stdout=output, stderr=error, start_new_session=True,
                    ))
            while True:
                elapsed = time.monotonic() - started
                if elapsed >= limit:
                    status["reason"] = "Review time limit reached; open a draft PR and retain findings."
                    break
                if all(process.poll() is not None for process in processes):
                    break
                if elapsed >= warning and not warned:
                    print("::warning::Review has reached its warning time.", flush=True)
                    warned = True
                time.sleep(0.1)
            if "reason" not in status:
                for output in outputs:
                    output.flush()
                results = [json.loads((directory / f"{axis}.json").read_text())
                           for axis in ("standards", "spec")]
                if all(process.returncode == 0 for process in processes) and all(
                    result.get("type") == "result" and result.get("subtype") == "success"
                    and not result.get("is_error") and result.get("result", "").strip()
                    for result in results
                ):
                    status["status"] = "completed"
                else:
                    status["reason"] = "A reviewer failed or returned an incomplete report."
        except (OSError, ValueError, KeyboardInterrupt) as error:
            status["reason"] = str(error)
        finally:
            for process in processes:
                stop(process)
            for output in outputs:
                output.close()
            status["elapsed_seconds"] = round(time.monotonic() - started, 3)
            status_path.write_text(json.dumps(status) + "\n")
        for axis, (title, _) in AXES.items():
            print(f"## {title} report\n\n{report_text(directory / f'{axis}.json').strip()}\n")
        number = len(rounds) + 1
        if status["status"] == "completed":
            left = 3 - number
            print(f"{args.kind.capitalize()} round {number} completed. The reports above are the "
                  f"findings; completed is not passed. {left} fix round{'' if left == 1 else 's'} left.")
        else:
            print(f"{args.kind.capitalize()} round {number} incomplete: {status.get('reason', '')} "
                  "Open a draft PR and keep the findings above.")
        print(json.dumps({**status, "reports": str(directory)}), flush=True)
        return 0 if status["status"] == "completed" else 1


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    sys.exit(main())
