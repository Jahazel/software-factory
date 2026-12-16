#!/usr/bin/env python3
"""Exercise the review CLI with an isolated external reviewer executable."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

RUNNER = Path(__file__).resolve().parents[1] / "scripts/review.py"
FAKE = '''#!/usr/bin/env python3
import json, os, subprocess, sys, time
prompt = sys.stdin.read()
mode = os.environ.get("REVIEW_TEST_MODE", "success")
if mode == "hang":
    subprocess.Popen([sys.executable, "-c", "import time; from pathlib import Path; time.sleep(1.5); Path(" + repr(os.environ["REVIEW_TEST_SURVIVOR"]) + ").touch()"])
    print("partial finding", flush=True)
    time.sleep(30)
if mode == "failure":
    sys.exit(1)
if mode == "invalid":
    print("not a result")
    sys.exit(0)
ready = os.path.join(os.environ["FACTORY_REVIEW_DIR"], str(os.getpid()) + ".ready")
open(ready, "w").close()
import glob
deadline = time.monotonic() + 1
while len(glob.glob(os.path.join(os.environ["FACTORY_REVIEW_DIR"], "*.ready"))) < 2:
    if time.monotonic() >= deadline:
        sys.exit(1)
    time.sleep(0.02)
time.sleep(0.2)
print(json.dumps({"type": "result", "subtype": "success", "is_error": mode == "error", "result": prompt, "usage": {"input_tokens": 10}}))
'''


class ReviewCLI(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        binary = self.root / "claude"
        binary.write_text(FAKE)
        binary.chmod(0o700)
        (self.root / "issue.md").write_text("# Issue #7: Ship the widget\n\nThe widget must spin.\n")
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "work")
        self.commit("base commit")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.base = self.git("rev-parse", "HEAD")
        self.commit("add the widget")
        self.env = {**os.environ, "PATH": f"{self.root}:{os.environ['PATH']}",
                    "FACTORY_REVIEW_DIR": str(self.root / "reports"),
                    "FACTORY_REVIEW_WARN_SECONDS": "0.1",
                    "FACTORY_REVIEW_LIMIT_SECONDS": "2",
                    "REVIEW_TEST_SURVIVOR": str(self.root / "survivor")}

    def git(self, *args, check=True):
        result = subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                                cwd=self.repo, capture_output=True, text=True, check=check)
        return result.stdout.strip()

    def commit(self, subject):
        with (self.repo / "widget.txt").open("a") as widget:
            widget.write(subject + "\n")
        self.git("add", "widget.txt")
        self.git("commit", "-q", "-m", subject)
        return self.git("rev-parse", "HEAD")

    def command(self, kind="initial", *options):
        return ["python3", str(RUNNER), kind, *options]

    def run_round(self, kind="initial", *options):
        return subprocess.run(self.command(kind, *options), env=self.env, text=True,
                              capture_output=True, timeout=6, cwd=self.repo)

    def status(self, number=1):
        return json.loads((self.root / f"reports/round-{number}/status.json").read_text())

    def prompt(self, axis, number=1):
        return (self.root / f"reports/round-{number}/{axis}.prompt.md").read_text()

    def test_parallel_reports_warning_and_round_cap(self):
        first = self.run_round()
        self.assertEqual(first.returncode, 0, first.stderr + first.stdout)
        self.assertIn("::warning::", first.stdout)
        self.assertEqual(self.status()["status"], "completed")
        self.assertEqual(self.status()["head"], self.git("rev-parse", "HEAD"))
        for axis in ("standards", "spec"):
            report = json.loads((self.root / f"reports/round-1/{axis}.json").read_text())
            self.assertEqual(report["usage"]["input_tokens"], 10)
            self.assertEqual(report["result"], self.prompt(axis))
        self.assertNotEqual(self.run_round().returncode, 0)
        self.commit("first fix")
        self.assertEqual(self.run_round("fix").returncode, 0)
        self.commit("second fix")
        self.assertEqual(self.run_round("fix").returncode, 0)
        self.commit("third fix")
        self.assertNotEqual(self.run_round("fix").returncode, 0)
        self.assertEqual(len(list((self.root / "reports").glob("round-*"))), 3)

    def test_initial_prompts_carry_the_shared_facts(self):
        context = self.root / "context.md"
        context.write_text("Conflicted files: widget.txt\n")
        result = self.run_round("initial", "--context", str(context))
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        head = self.git("rev-parse", "HEAD")
        for axis in ("standards", "spec"):
            prompt = self.prompt(axis)
            self.assertIn(f"git diff {self.base}..{head}", prompt)
            self.assertIn("add the widget", prompt)
            self.assertNotIn("base commit", prompt)
            self.assertIn("The widget must spin.", prompt)
            self.assertIn("Exclude pre-existing defects", prompt)
            self.assertIn("Conflicted files: widget.txt", prompt)
        self.assertIn("documented standards", self.prompt("standards"))
        self.assertIn("scope creep", self.prompt("spec"))
        self.assertNotIn("scope creep", self.prompt("standards"))

    def test_reports_print_as_text(self):
        result = self.run_round()
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn("## Standards report", result.stdout)
        self.assertIn("## Spec report", result.stdout)
        self.assertIn("# Issue #7: Ship the widget\n\nThe widget must spin.", result.stdout)
        self.assertEqual(json.loads(result.stdout.strip().splitlines()[-1])["status"], "completed")

    def test_fix_round_reviews_since_the_last_round_with_its_findings(self):
        self.assertEqual(self.run_round().returncode, 0)
        reviewed = self.git("rev-parse", "HEAD")
        fixed = self.commit("fix the spin")
        result = self.run_round("fix")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        prompt = self.prompt("spec", 2)
        self.assertIn(f"git diff {reviewed}..{fixed}", prompt)
        self.assertIn("fix the spin", prompt)
        self.assertNotIn("- add the widget", prompt.split("Previous round")[0])
        self.assertIn("Previous round", prompt)
        self.assertIn("documented standards", prompt)

    def test_base_option_reviews_the_whole_branch(self):
        self.assertEqual(self.run_round().returncode, 0)
        self.commit("merge main")
        result = self.run_round("fix", "--base", self.base)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn(f"git diff {self.base}..", self.prompt("spec", 2))
        self.assertIn("add the widget", self.prompt("spec", 2))

    def test_conflicted_files_review_the_whole_branch_after_the_merge(self):
        self.assertEqual(self.run_round().returncode, 0)
        self.git("checkout", "-q", "-b", "main", self.base)
        main = self.commit("main changes the widget")
        self.git("update-ref", "refs/remotes/origin/main", main)
        self.git("checkout", "-q", "work")
        self.git("merge", "-q", "origin/main", check=False)
        (self.repo / "widget.txt").write_text("base commit\nadd the widget\nmain changes the widget\n")
        self.git("add", "widget.txt")
        self.git("commit", "-q", "--no-edit")
        merge = self.git("rev-parse", "HEAD")
        result = self.run_round("fix", "--conflicted", "widget.txt", "other.txt")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        for axis in ("standards", "spec"):
            prompt = self.prompt(axis, 2)
            self.assertIn(f"git diff {main}..{merge}", prompt)
            self.assertIn("add the widget", prompt)
            self.assertIn("- `widget.txt`\n- `other.txt`", prompt)
            self.assertIn(f"git diff {merge[:7]}^1 {merge[:7]} -- widget.txt other.txt", prompt)
            self.assertIn("keeps what both this branch and main meant", prompt)
            self.assertIn("after a merge of main. Review the whole change", prompt)
        self.assertIn("Fix round 2 completed", result.stdout.strip().splitlines()[-2])

    def test_incomplete_summary_leaves_the_next_step_to_the_prompt(self):
        self.env.update(REVIEW_TEST_MODE="failure")
        result = self.run_round("resolve", "--conflicted", "widget.txt")
        self.assertNotEqual(result.returncode, 0)
        summary = result.stdout.strip().splitlines()[-2]
        self.assertIn("Resolve round 1 incomplete:", summary)
        self.assertNotIn("draft", summary)

    def test_resolve_round_reviews_only_the_resolution(self):
        self.assertNotEqual(self.run_round("resolve").returncode, 0)
        self.assertFalse(list((self.root / "reports").glob("round-*")))
        result = self.run_round("resolve", "--conflicted", "widget.txt")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        prompt = self.prompt("spec")
        self.assertIn(f"git diff {self.base}..", prompt)
        self.assertIn("report only defects that the resolution brings in", prompt)
        self.assertIn("- `widget.txt`", prompt)
        self.assertNotEqual(self.run_round("initial").returncode, 0)
        self.commit("fix the resolution")
        self.assertEqual(self.run_round("fix").returncode, 0)

    def test_an_uncommitted_merge_is_refused(self):
        self.git("checkout", "-q", "-b", "main", self.base)
        main = self.commit("main changes the widget")
        self.git("update-ref", "refs/remotes/origin/main", main)
        self.git("checkout", "-q", "work")
        self.git("merge", "-q", "origin/main", check=False)
        result = self.run_round("initial", "--conflicted", "widget.txt")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("commit the merge", result.stderr)
        self.assertFalse(list((self.root / "reports").glob("round-*")))

    def test_refusals_do_not_use_a_round(self):
        cases = [("--base", "no-such-ref"), ("--base", "HEAD"),
                 ("--issue", str(self.root / "missing.md")),
                 ("--context", str(self.root / "missing.md"))]
        for options in cases:
            with self.subTest(options=options):
                result = self.run_round("initial", *options)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Review not started", result.stderr)
                self.assertFalse(list((self.root / "reports").glob("round-*")))
        self.assertEqual(self.run_round().returncode, 0)
        result = self.run_round("fix")
        self.assertIn("Review not started", result.stderr)
        self.assertEqual(len(list((self.root / "reports").glob("round-*"))), 1)

    def test_fix_cannot_be_first(self):
        self.assertNotEqual(self.run_round("fix").returncode, 0)
        self.assertFalse(list((self.root / "reports").glob("round-*")))

    def test_timeout_retains_findings_and_kills_descendants(self):
        self.env.update(REVIEW_TEST_MODE="hang", FACTORY_REVIEW_LIMIT_SECONDS="0.3")
        result = self.run_round()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.status()["status"], "incomplete")
        self.assertIn("time limit", self.status()["reason"])
        self.assertNotIn("draft", result.stdout)
        self.assertIn("partial finding", (self.root / "reports/round-1/spec.json").read_text())
        self.assertNotEqual(self.run_round("fix").returncode, 0)
        time.sleep(1.6)
        self.assertFalse((self.root / "survivor").exists())

    def test_reviewer_failure_and_invalid_results_cannot_pass(self):
        for mode in ("failure", "invalid", "error"):
            with self.subTest(mode=mode):
                self.env.update(REVIEW_TEST_MODE=mode, FACTORY_REVIEW_DIR=str(self.root / mode))
                self.assertNotEqual(self.run_round().returncode, 0)
                status = json.loads((self.root / mode / "round-1/status.json").read_text())
                self.assertEqual(status["status"], "incomplete")

    def test_signal_and_concurrent_round_fail_closed(self):
        self.env.update(REVIEW_TEST_MODE="hang", FACTORY_REVIEW_LIMIT_SECONDS="5")
        process = subprocess.Popen(self.command(), env=self.env, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True, cwd=self.repo)
        try:
            deadline = time.monotonic() + 2
            report = self.root / "reports/round-1/spec.json"
            while not report.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(report.exists())
            self.assertNotEqual(self.run_round("fix").returncode, 0)
            process.terminate()
            process.communicate(timeout=3)
            self.assertNotEqual(process.returncode, 0)
            self.assertEqual(self.status()["status"], "incomplete")
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()


if __name__ == "__main__":
    unittest.main(verbosity=2)
