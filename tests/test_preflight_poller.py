import json
import tempfile
import sys
import unittest
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import preflight_poller


class PreflightPollerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.workspace = self.root / "workspace"
        (self.workspace / "skills" / "github-assistant").mkdir(parents=True)
        (self.workspace / "skills" / "github-assistant" / "gh_tool.py").touch()
        (self.workspace / "skills" / "gmail-reader").mkdir(parents=True)
        (self.workspace / "skills" / "gmail-reader" / "gmail_tool.py").touch()
        self.state_file = self.root / "state.json"

    def tearDown(self):
        self.temp.cleanup()

    def poller(self, runner, **kwargs):
        return preflight_poller.PreflightPoller(
            self.workspace,
            self.state_file,
            runner=runner,
            **kwargs,
        )

    @staticmethod
    def result(stdout="", returncode=0, stderr=""):
        return SimpleNamespace(stdout=stdout, stderr=stderr, returncode=returncode)

    def test_quiet_hours_skip_all_checks(self):
        calls = []
        poller = self.poller(lambda *args, **kwargs: calls.append(args))
        now = datetime(2026, 12, 9, 2, 0, tzinfo=preflight_poller.IST)
        self.assertEqual(poller.poll_once(now), {"quiet": True, "github": 0, "gmail": 0})
        self.assertEqual(calls, [])

    def test_github_and_gmail_no_updates_never_invoke_nanobot(self):
        calls = []

        def runner(args, **kwargs):
            calls.append(args)
            if "gh_tool.py" in args[1]:
                staged = Path(args[args.index("--state-file") + 1])
                staged.write_text(json.dumps({"initialized": True, "items": {}}), encoding="utf-8")
                return self.result("NO_NEW_UPDATES\n")
            return self.result("")

        poller = self.poller(runner)
        now = datetime(2026, 12, 9, 10, 0, tzinfo=preflight_poller.IST)
        self.assertEqual(poller.poll_once(now), {"quiet": False, "github": 0, "gmail": 0})
        self.assertFalse(any(args[0] == "nanobot" for args in calls))
        self.assertTrue(self.state_file.exists())

    def test_gmail_baseline_suppresses_existing_unread(self):
        messages = [{"uid": "1", "subject": "Old"}, {"uid": "2", "subject": "Older"}]

        def runner(args, **kwargs):
            if "gh_tool.py" in args[1]:
                Path(args[args.index("--state-file") + 1]).write_text("{}", encoding="utf-8")
                return self.result("NO_NEW_UPDATES\n")
            if "gmail_tool.py" in args[1]:
                return self.result(json.dumps(messages))
            self.fail("baseline must not invoke nanobot")

        poller = self.poller(runner, gmail_trigger_id="gmail-trigger")
        now = datetime(2026, 12, 9, 10, 0, tzinfo=preflight_poller.IST)
        poller.poll_once(now)
        state = json.loads(self.state_file.read_text(encoding="utf-8"))
        self.assertTrue(state["gmail_initialized"])
        self.assertEqual(state["gmail_seen_uids"], ["1", "2"])

    def test_new_gmail_uid_triggers_once_and_is_deduplicated(self):
        self.state_file.write_text(json.dumps({
            "version": 1,
            "gmail_initialized": True,
            "gmail_seen_uids": ["1"],
        }), encoding="utf-8")
        messages = [{"uid": "1", "subject": "Seen"}, {"uid": "2", "subject": "New"}]
        calls = []

        def runner(args, **kwargs):
            calls.append(args)
            if "gh_tool.py" in args[1]:
                Path(args[args.index("--state-file") + 1]).write_text("{}", encoding="utf-8")
                return self.result("NO_NEW_UPDATES\n")
            if "gmail_tool.py" in args[1]:
                return self.result(json.dumps(messages))
            return self.result()

        poller = self.poller(runner, gmail_trigger_id="gmail-trigger")
        now = datetime(2026, 12, 9, 10, 0, tzinfo=preflight_poller.IST)
        first = poller.poll_once(now)
        self.assertEqual(first["gmail"], 1)
        trigger = next(args for args in calls if args[0] == "nanobot")
        self.assertIn("gmail-trigger", trigger)
        self.assertIn('"uid":"2"', trigger[-1])

        calls.clear()
        second = poller.poll_once(now)
        self.assertEqual(second["gmail"], 0)
        self.assertFalse(any(args[0] == "nanobot" for args in calls))

    def test_failed_github_trigger_does_not_advance_seen_state(self):
        canonical = self.workspace / "gh_seen.json"
        original = json.dumps({"initialized": True, "items": {"pr:old": "t1"}})
        canonical.write_text(original, encoding="utf-8")

        def runner(args, **kwargs):
            if "gh_tool.py" in args[1]:
                staged = Path(args[args.index("--state-file") + 1])
                staged.write_text(json.dumps({"initialized": True, "items": {"pr:new": "t2"}}), encoding="utf-8")
                return self.result('[{"kind":"pr","id":2}]')
            if args[0] == "nanobot":
                return self.result(stderr="trigger unavailable", returncode=1)
            return self.result("[]")

        poller = self.poller(runner, github_trigger_id="github-trigger")
        with self.assertRaisesRegex(RuntimeError, "trigger unavailable"):
            poller._github_updates()
        self.assertEqual(canonical.read_text(encoding="utf-8"), original)

    def test_new_github_updates_trigger_and_commit_dedup_state(self):
        canonical = self.workspace / "gh_seen.json"
        canonical.write_text(json.dumps({"initialized": True, "items": {"pr:old": "t1"}}), encoding="utf-8")
        update = {"kind": "pr", "id": 3, "title": "New PR"}
        calls = []

        def runner(args, **kwargs):
            calls.append(args)
            if "gh_tool.py" in args[1]:
                staged = Path(args[args.index("--state-file") + 1])
                staged.write_text(json.dumps({"initialized": True, "items": {"pr:3": "t2"}}), encoding="utf-8")
                return self.result(json.dumps([update]))
            return self.result()

        poller = self.poller(runner, github_trigger_id="github-trigger")
        self.assertEqual(poller._github_updates(), [update])
        self.assertEqual(json.loads(canonical.read_text(encoding="utf-8"))["items"], {"pr:3": "t2"})
        trigger = next(args for args in calls if args[0] == "nanobot")
        self.assertEqual(trigger[4], "github-trigger")
        self.assertIn("New PR", trigger[-1])

    def test_removes_polling_crons_and_tombstones_pending_actions(self):
        cron_file = self.workspace / "cron" / "jobs.json"
        cron_file.parent.mkdir()
        cron_file.write_text(json.dumps({"jobs": [
            {
                "id": "stored-github",
                "name": "check_github_prs_issues",
                "payload": {"kind": "agent_turn", "message": "gh_tool.py status --new-only"},
            },
            {
                "id": "event-reminder",
                "name": "github_event_reminder",
                "payload": {"kind": "agent_turn", "message": "Remember the GitHub event tomorrow."},
            },
            {
                "id": "stored-gmail",
                "name": "check_gmail",
                "payload": {"kind": "agent_turn", "message": "gmail_tool.py unread"},
            },
            {
                "id": "system-job",
                "name": "other",
                "payload": {"kind": "system_event", "message": "gmail_tool.py unread"},
            },
        ]}), encoding="utf-8")
        action_file = cron_file.parent / "action.jsonl"
        action_file.write_text(
            json.dumps({
                "action": "add",
                "params": {
                    "id": "pending-gmail",
                    "name": "check_gmail",
                    "payload": {"kind": "agent_turn", "message": "gmail_tool.py unread"},
                },
            }) + "\n",
            encoding="utf-8",
        )
        self.assertEqual(preflight_poller.remove_llm_poll_crons(cron_file), 3)
        names = [job["name"] for job in json.loads(cron_file.read_text(encoding="utf-8"))["jobs"]]
        self.assertEqual(names, ["github_event_reminder", "other"])
        actions = [json.loads(line) for line in action_file.read_text(encoding="utf-8").splitlines()]
        tombstones = {
            action["params"]["job_id"]
            for action in actions
            if action["action"] == "del"
        }
        self.assertEqual(
            tombstones,
            {"stored-github", "stored-gmail", "pending-gmail"},
        )
        action_count = len(actions)
        self.assertEqual(preflight_poller.remove_llm_poll_crons(cron_file), 0)
        self.assertEqual(len(action_file.read_text(encoding="utf-8").splitlines()), action_count)


if __name__ == "__main__":
    unittest.main()
