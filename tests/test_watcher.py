"""Smoke-test the actual macOS watcher with an isolated, non-writing child."""

import hashlib
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path


@unittest.skipUnless(sys.platform == "darwin", "macOS watcher")
class WatcherTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory(prefix="watcher-tests-")
        cls.binary = Path(cls.temporary.name) / "watcher"
        source = (
            Path(__file__).parents[1]
            / "src/claude_session_sync/SessionSyncWatcher.swift"
        )
        subprocess.run(
            [
                "/usr/bin/xcrun",
                "swiftc",
                str(source),
                "-o",
                str(cls.binary),
                "-framework",
                "AppKit",
            ],
            check=True,
            capture_output=True,
            timeout=60,
        )

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def result_for(self, script, restart_receipt=None):
        with tempfile.TemporaryDirectory(prefix="watcher-status-test-") as directory:
            status = Path(directory) / "watcher-status.json"
            account_options = []
            if restart_receipt is not None:
                account = Path(directory) / "config.json"
                account.write_text(
                    json.dumps({"lastKnownAccountUuid": str(uuid.uuid4())})
                )
                (Path(directory) / "account-restart.json").write_text(
                    json.dumps(restart_receipt)
                )
                account_options = ["--account-file", str(account), "--profile", "Work"]
            env = dict(os.environ, CLAUDE_SESSION_SYNC_DISABLE_NOTIFICATIONS="1")
            process = subprocess.Popen(
                [
                    str(self.binary),
                    "--claude-executable",
                    "/nonexistent/Claude",
                    "--status",
                    str(status),
                    *account_options,
                    "--",
                    sys.executable,
                    "-c",
                    script,
                ],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    if status.exists():
                        return json.loads(status.read_bytes())
                    if process.poll() is not None:
                        self.fail("watcher exited before producing its receipt")
                    time.sleep(0.05)
                self.fail("watcher did not drain child output or save status")
            finally:
                process.terminate()
                process.wait(timeout=5)

    def test_an_import_starts_a_browser_login_snapshot(self):
        with tempfile.TemporaryDirectory(
            prefix="watcher-browser-logins-test-"
        ) as directory:
            root = Path(directory)
            account = root / "config.json"
            account.write_text(json.dumps({"lastKnownAccountUuid": str(uuid.uuid4())}))
            imports = root / "chrome-import-sites.json"
            imports.write_text("[]")
            calls = root / "calls"
            command = root / "sync-command"
            command.write_text(
                "#!/bin/sh\n"
                f'echo "$*" >> "{calls}"\n'
                'echo \'{"state":"noop","progress":"finished"}\'\n'
            )
            command.chmod(0o755)
            process = subprocess.Popen(
                [
                    str(self.binary),
                    "--claude-executable",
                    "/nonexistent/Claude",
                    "--status",
                    str(root / "watcher-status.json"),
                    "--account-file",
                    str(account),
                    "--profile",
                    "Work",
                    "--",
                    str(command),
                ],
                env=dict(os.environ, CLAUDE_SESSION_SYNC_DISABLE_NOTIFICATIONS="1"),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

            def snapshots():
                try:
                    lines = calls.read_text().splitlines()
                except FileNotFoundError:
                    return 0
                return lines.count("browser-logins snapshot --json")

            def wait_for(count, seconds):
                deadline = time.monotonic() + seconds
                while time.monotonic() < deadline:
                    if snapshots() >= count:
                        return True
                    time.sleep(0.1)
                return False

            try:
                self.assertTrue(
                    wait_for(1, 25), "no snapshot after the watcher started"
                )
                time.sleep(1.1)
                imports.write_text('[{"jar":"persist:launch-preview-cowork-shared"}]')
                self.assertTrue(wait_for(2, 25), "no snapshot after an import")
            finally:
                process.terminate()
                process.wait(timeout=5)

    def test_finished_result_is_persisted(self):
        result = self.result_for('print(\'{"state":"noop","progress":"finished"}\')')
        self.assertEqual("ok", result["state"])
        self.assertEqual("finished", json.loads(result["output"])["progress"])

    def test_large_invalid_output_does_not_deadlock_or_report_success(self):
        result = self.result_for('print("x" * 200000)')
        self.assertEqual("failed", result["state"])
        self.assertLessEqual(len(result["output"]), 2048)

    def test_failed_child_is_attention_not_success(self):
        result = self.result_for(
            'print(\'{"state":"failed","progress":"needs-attention"}\'); raise SystemExit(1)'
        )
        self.assertEqual("failed", result["state"])
        self.assertEqual(1, result["exit_status"])

    def test_a_launch_failure_does_not_block_the_next_sync(self):
        with tempfile.TemporaryDirectory(
            prefix="watcher-launch-failure-test-"
        ) as directory:
            root = Path(directory)
            app, executable = self.fake_claude(root)
            subprocess.run(["/usr/bin/open", str(app)], check=True)
            status = root / "watcher-status.json"
            account = root / "config.json"
            account.write_text(json.dumps({"lastKnownAccountUuid": str(uuid.uuid4())}))
            command = root / "sync-command"
            calls = root / "calls"
            process = subprocess.Popen(
                [
                    str(self.binary),
                    "--claude-executable",
                    str(executable),
                    "--status",
                    str(status),
                    "--account-file",
                    str(account),
                    "--profile",
                    "Work",
                    "--",
                    str(command),
                ],
                env=dict(os.environ, CLAUDE_SESSION_SYNC_DISABLE_NOTIFICATIONS="1"),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

            def receipt():
                try:
                    return json.loads(status.read_bytes())
                except (FileNotFoundError, json.JSONDecodeError):
                    return None

            def wait_for(condition, seconds):
                deadline = time.monotonic() + seconds
                while time.monotonic() < deadline:
                    if condition():
                        return True
                    time.sleep(0.05)
                return False

            try:
                self.assertTrue(
                    wait_for(lambda: (receipt() or {}).get("launch_failed") is True, 5),
                    "the start-up sync could not launch its command",
                )

                command.write_text(
                    f"#!{sys.executable}\n"
                    + "import json, pathlib, subprocess, sys\n"
                    + f"pathlib.Path({str(calls)!r}).open('a').write(sys.argv[1] + '\\n')\n"
                    + "if sys.argv[1] == 'restart-check':\n"
                    + f" found = subprocess.run(['/usr/bin/pgrep', '-f', {str(executable)!r}], text=True, capture_output=True)\n"
                    + " print(json.dumps({'state': 'ready', 'pids': [int(pid) for pid in found.stdout.split()]}))\n"
                    + "else:\n"
                    + " print(json.dumps({'state': 'noop', 'progress': 'finished'}))\n"
                )
                command.chmod(0o755)
                account.write_text(
                    json.dumps({"lastKnownAccountUuid": str(uuid.uuid4())})
                )

                self.assertTrue(
                    wait_for(
                        lambda: (
                            calls.exists() and "switch" in calls.read_text().split()
                        ),
                        30,
                    ),
                    "the next switch must run its sync",
                )
                self.assertTrue(
                    wait_for(
                        lambda: (receipt() or {}).get("restart_phase") == "finished", 10
                    )
                )
                self.assertFalse(receipt()["launch_failed"])
                self.assertIsNone(process.poll())
            finally:
                process.terminate()
                process.wait(timeout=5)
                subprocess.run(["/usr/bin/pkill", "-f", str(executable)], check=False)

    def test_repeated_fast_children_finish_after_their_output_is_drained(self):
        """One watcher must finish every child before starting the next retry."""
        with tempfile.TemporaryDirectory(prefix="watcher-fast-exit-test-") as directory:
            root = Path(directory)
            calls = root / "calls"
            child = root / "child.py"
            child.write_text(
                "import json, pathlib, sys\n"
                f"calls = pathlib.Path({str(calls)!r})\n"
                "sequence = len(calls.read_text().splitlines()) + 1 if calls.exists() else 1\n"
                "with calls.open('a') as out: out.write(str(sequence) + '\\n')\n"
                "result = {'state': 'noop', 'sequence': sequence, 'padding': 'x' * 1024}\n"
                "if sequence <= 15: result.update(reason='busy', progress='waiting-for-sync')\n"
                "else: result['progress'] = 'finished'\n"
                "text = json.dumps(result)\n"
                "before, after = text.split('\\\"progress\\\"', 1)\n"
                "sys.stdout.write(before); sys.stdout.flush()\n"
                "sys.stdout.write('\\\"progress\\\"' + after)\n"
            )
            status = root / "watcher-status.json"
            process = subprocess.Popen(
                [
                    str(self.binary),
                    "--claude-executable",
                    "/nonexistent/Claude",
                    "--status",
                    str(status),
                    "--",
                    sys.executable,
                    str(child),
                ],
                env=dict(os.environ, CLAUDE_SESSION_SYNC_DISABLE_NOTIFICATIONS="1"),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                deadline = time.monotonic() + 25
                output = None
                while time.monotonic() < deadline:
                    try:
                        receipt = json.loads(status.read_bytes())
                        output = json.loads(receipt["output"])
                    except (FileNotFoundError, json.JSONDecodeError, KeyError):
                        time.sleep(0.05)
                        continue
                    if (
                        output.get("sequence") == 16
                        and output.get("progress") == "finished"
                    ):
                        break
                    if process.poll() is not None:
                        self.fail("watcher exited during the fast-child stress run")
                    time.sleep(0.05)
                self.assertIsNotNone(output, "fast-child completion receipt")
                self.assertEqual(16, output.get("sequence"))
                self.assertEqual("finished", output.get("progress"))
                self.assertEqual("x" * 1024, output.get("padding"))
                self.assertEqual(
                    [str(number) for number in range(1, 17)],
                    calls.read_text().splitlines(),
                )
            finally:
                process.terminate()
                process.wait(timeout=5)

    def test_legacy_receipts_remain_supported(self):
        for phase in ("ready", "finished"):
            with self.subTest(phase=phase):
                result = self.result_for(
                    'print(\'{"state":"waiting","reason":"claude-open","progress":"waiting-for-Claude"}\')',
                    {"account_hash": "a" * 64, "phase": phase},
                )
                self.assertEqual("ready", result["restart_phase"])

    def test_invalid_pending_budget_fails_closed(self):
        valid = {
            "account_hash": "a" * 64,
            "phase": "checking",
            "candidate_hash": "b" * 64,
            "preflight_attempts": 1,
            "retry_not_before": time.time(),
        }
        for change in (
            {"candidate_hash": None},
            {"candidate_hash": "a" * 64},
            {"candidate_hash": "raw-account-uuid"},
            {"preflight_attempts": None},
            {"preflight_attempts": 0},
            {"preflight_attempts": 4},
            {"preflight_attempts": True},
            {"preflight_attempts": 1.5},
            {"retry_not_before": None},
            {"retry_not_before": -1},
        ):
            with self.subTest(change=change):
                result = self.result_for(
                    'print(\'{"state":"waiting","reason":"claude-open","progress":"waiting-for-Claude"}\')',
                    dict(valid, **change),
                )
                self.assertEqual("needs-attention", result["restart_phase"])

    def test_an_account_change_quits_syncs_and_reopens_claude_once(self):
        """Exercise the real watcher: a switch restarts Claude and syncs while it is closed."""
        self.live_scenario(change_account=True)

    def test_a_changed_chat_folder_does_not_sync_while_claude_runs(self):
        self.live_scenario(touch_folder=True)

    def test_a_sync_waiting_for_claude_is_not_retried_while_claude_runs(self):
        self.live_scenario(claude_open_waits=True)

    def test_restart_request_quits_syncs_and_reopens_once(self):
        self.live_scenario(request_restart=True)

    def test_a_failed_restart_sync_reopens_claude_reports_it_and_does_not_repeat(self):
        self.live_scenario(request_restart=True, fail_sync=True)

    def test_blocked_restart_check_leaves_claude_open(self):
        self.live_scenario(request_restart=True, block_preflight=True)

    def test_a_restart_requested_during_a_sync_waits_for_it(self):
        self.live_scenario(request_restart=True, request_during_sync=True)

    def test_a_restart_requested_while_a_sync_waits_for_claude_still_runs(self):
        self.live_scenario(
            request_restart=True, request_during_sync=True, claude_open_waits=True
        )

    def test_an_adoption_request_reaches_the_closed_claude_sync(self):
        self.live_scenario(request_restart=True, request_text="adopt-current-sidebar\n")

    def test_a_switch_synced_while_signed_out_keeps_claude_open(self):
        self.live_scenario(sign_out=True)

    def test_a_switch_that_still_needs_claude_closed_restarts_it_once(self):
        self.live_scenario(sign_out=True, signed_out_restart=True)

    def test_a_switch_to_an_account_with_the_same_groups_keeps_claude_open(self):
        self.live_scenario(sign_out=True, signed_out_restart=True, groups_match=True)

    def test_a_quit_during_the_groups_check_still_copies_the_groups(self):
        self.live_scenario(
            sign_out=True, signed_out_restart=True, quit_during_check=True
        )

    def test_a_claude_that_reopens_after_a_quit_during_the_groups_check_is_quit(self):
        self.live_scenario(
            sign_out=True,
            signed_out_restart=True,
            quit_during_check=True,
            relaunch_during_switch=True,
        )

    def test_a_busy_restart_check_is_retried_on_schedule_then_needs_attention(self):
        """Stopped each time: 2 quick retries, then the slow ones, 10 tries in all."""
        self.live_scenario(request_restart=True, busy_restart_check=True)

    def test_a_busy_restart_that_waits_for_a_sync_keeps_its_count_of_tries(self):
        self.live_scenario(
            request_restart=True, busy_restart_check=True, sign_out_while_busy=True
        )

    def test_a_switch_whose_claude_closed_during_the_sign_out_sync_still_syncs(self):
        """Claude quit to update at the sign-in, during the sync (04-11-2026)."""
        self.live_scenario(
            sign_out=True, signed_out_restart=True, quit_while_signed_out=True
        )

    def test_a_claude_that_reopens_during_that_sync_is_quit_and_the_chats_arrive(self):
        """The updater opened Claude again two minutes later, at 00:11:03."""
        self.live_scenario(
            sign_out=True,
            signed_out_restart=True,
            quit_while_signed_out=True,
            relaunch_during_switch=True,
        )

    def test_a_switch_stopped_by_an_open_claude_restarts_again(self):
        self.live_scenario(request_restart=True, switch_claude_open_once=True)

    def test_a_restart_check_slower_than_the_old_watchdog_still_restarts(self):
        """`ps` on a busy Mac may use the CLI's whole process check budget."""
        self.live_scenario(request_restart=True, slow_restart_check=True)

    def test_a_claude_that_moves_to_another_workspace_is_restarted_once_more(self):
        self.live_scenario(change_account=True, workspace_moves="workspace-changed")

    def test_an_account_whose_chats_are_not_synced_yet_is_restarted_once_more(self):
        self.live_scenario(
            change_account=True, workspace_moves="account-folder-outside-sync"
        )

    def test_a_relaunched_helper_still_runs_the_workspace_check_it_owes(self):
        self.live_scenario(request_restart=True, owed_workspace_check=True)

    def test_a_relaunched_helper_never_repeats_a_workspace_check(self):
        self.live_scenario(request_restart=True, owed_workspace_check=False)

    def test_groups_are_checked_only_when_they_are_the_last_restart_reason(self):
        self.live_scenario(
            sign_out=True,
            signed_out_restart=True,
            groups_match=True,
            restart_reasons=("groups", "browser-logins"),
        )

    def fake_claude(self, root):
        """A tiny app standing in for Claude, so the watcher can see it run and quit."""
        app = root / "SyncTest.app"
        executable = app / "Contents/MacOS/SyncTest"
        executable.parent.mkdir(parents=True)
        source = root / "app.swift"
        source.write_text(
            "import AppKit\nlet app = NSApplication.shared\napp.setActivationPolicy(.accessory)\napp.run()\n"
        )
        subprocess.run(
            [
                "/usr/bin/xcrun",
                "swiftc",
                str(source),
                "-o",
                str(executable),
                "-framework",
                "AppKit",
            ],
            check=True,
            capture_output=True,
        )
        (app / "Contents/Info.plist").write_bytes(
            plistlib.dumps(
                {
                    "CFBundleExecutable": "SyncTest",
                    "CFBundleIdentifier": "com.example.sync-test." + uuid.uuid4().hex,
                    "CFBundleName": "SyncTest",
                    "CFBundlePackageType": "APPL",
                    "LSUIElement": True,
                }
            )
        )
        return app, executable

    def live_scenario(
        self,
        change_account=False,
        touch_folder=False,
        claude_open_waits=False,
        request_restart=False,
        fail_sync=False,
        block_preflight=False,
        request_during_sync=False,
        request_text="",
        sign_out=False,
        signed_out_restart=False,
        groups_match=False,
        restart_reasons=("groups",),
        quit_during_check=False,
        quit_while_signed_out=False,
        relaunch_during_switch=False,
        switch_claude_open_once=False,
        slow_restart_check=False,
        busy_restart_check=False,
        sign_out_while_busy=False,
        workspace_moves=False,
        owed_workspace_check=None,
    ):
        from claude_session_sync.processes import PROCESS_PROBE_TIMEOUT_SECONDS

        with tempfile.TemporaryDirectory(prefix="account-restart-test-") as directory:
            root = Path(directory)
            app, executable = self.fake_claude(root)
            account = root / "config.json"
            first_account = str(uuid.uuid4())
            account.write_text(json.dumps({"lastKnownAccountUuid": first_account}))
            receipt_file = root / "account-restart.json"
            if owed_workspace_check is not None:
                # What an earlier helper saved: after a switch, with or without
                # its workspace check still owed.
                receipt = {
                    "account_hash": hashlib.sha256(
                        first_account.upper().encode()
                    ).hexdigest(),
                    "phase": "finished",
                }
                if owed_workspace_check:
                    receipt["workspace_check"] = True
                receipt_file.write_text(json.dumps(receipt))
                os.chmod(receipt_file, 0o600)
            folder = root / "claude-code-sessions" / "account" / "workspace"
            folder.mkdir(parents=True)
            calls = root / "calls.jsonl"
            child = root / "child.py"
            child.write_text(
                "import json, pathlib, subprocess, sys, time\n"
                f"calls = pathlib.Path({str(calls)!r})\n"
                "if sys.argv[1] == 'restart-check':\n"
                f" if {block_preflight!r}: print('invalid'); raise SystemExit(1)\n"
                f" if {slow_restart_check!r}: time.sleep({PROCESS_PROBE_TIMEOUT_SECONDS!r})\n"
                f" if {busy_restart_check!r}:\n"
                f"  with pathlib.Path({str(root / 'restart-checks')!r}).open('a') as out: out.write(str(time.time()) + '\\n')\n"
                "  time.sleep(30)\n"
                f" result = subprocess.run(['/usr/bin/pgrep', '-f', {str(executable)!r}], text=True, capture_output=True)\n"
                " print(json.dumps({'state': 'ready', 'pids': [int(pid) for pid in result.stdout.split()]})); raise SystemExit(0)\n"
                "with calls.open('a') as out: out.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                "if sys.argv[1] == 'switch':\n"
                f" assert subprocess.run(['/usr/bin/pgrep', '-f', {str(executable)!r}], stdout=subprocess.DEVNULL).returncode == 1, 'sync ran before app exited'\n"
                " first = sum(json.loads(line)[0] == 'switch' for line in calls.read_text().splitlines()) == 1\n"
                f" def running(): return subprocess.run(['/usr/bin/pgrep', '-f', {str(executable)!r}], stdout=subprocess.DEVNULL).returncode == 0\n"
                f" if {relaunch_during_switch!r} and first:\n"
                # As the real sync tool: the guard file asks the helper to quit a Claude that opens.
                f"  guard = pathlib.Path({str(root / 'switch-guard')!r}); guard.write_text('switch')\n"
                f"  subprocess.run(['/usr/bin/open', {str(app)!r}], check=True)\n"
                "  deadline = time.time() + 25\n"
                "  while time.time() < deadline and not running(): time.sleep(0.1)\n"
                "  while time.time() < deadline and running(): time.sleep(0.1)\n"
                "  guard.unlink()\n"
                "  if running(): print(json.dumps({'state': 'failed', 'reason': 'claude-open', 'progress': 'needs-attention'})); raise SystemExit(1)\n"
                f"  pathlib.Path({str(root / 'chats-arrived')!r}).write_text('yes')\n"
                f" if '--no-launch' not in sys.argv: subprocess.run(['/usr/bin/open', {str(app)!r}], check=True)\n"
                f" if {switch_claude_open_once!r} and first: print(json.dumps({{'state': 'failed', 'reason': 'claude-open', 'progress': 'needs-attention', 'launch': 'started', 'steps': {{'chats': 'claude-open'}}}})); raise SystemExit(1)\n"
                f" if {fail_sync!r}: print(json.dumps({{'state': 'blocked_invalid', 'progress': 'needs-attention', 'launch': 'started', 'steps': {{'chats': 'blocked_invalid'}}}})); raise SystemExit(1)\n"
                " print(json.dumps({'state': 'noop', 'progress': 'finished', 'launch': 'started'}))\n"
                "elif sys.argv[1] == 'signed-out-sync':\n"
                f" if {quit_while_signed_out!r}: time.sleep(4)\n"
                f" if {sign_out_while_busy!r}: time.sleep(12)\n"
                f" restart = {signed_out_restart!r}\n"
                f" reasons = {list(restart_reasons)!r} if restart else []\n"
                " print(json.dumps({'state': 'committed', 'progress': 'finished', 'restart': restart, 'restart_reasons': reasons}))\n"
                "elif sys.argv[1] == 'signed-in-groups':\n"
                f" same = {groups_match!r}\n"
                f" if {quit_during_check!r}: subprocess.run(['/usr/bin/pkill', '-f', {str(executable)!r}])\n"
                " time.sleep(2 if " + repr(quit_during_check) + " else 1)\n"
                f" reason = 'claude-closed' if {quit_during_check!r} else 'same-groups' if same else 'different-groups'\n"
                " print(json.dumps({'state': 'no-restart' if same else 'restart', 'reason': reason, 'restart': not same}))\n"
                "elif sys.argv[1] == 'workspace-after-switch':\n"
                " checks = sum(json.loads(line)[0] == 'workspace-after-switch' for line in calls.read_text().splitlines())\n"
                # Claude moves to the account's other workspace once, after the first restart.
                f" moved = bool({workspace_moves!r}) and checks == 1\n"
                " time.sleep(1)\n"
                f" print(json.dumps({{'state': 'restart' if moved else 'no-restart', 'reason': {workspace_moves!r} if moved else 'same-workspace', 'restart': moved}}))\n"
                "else:\n"
                f" if {request_during_sync!r} and len(calls.read_text().splitlines()) == 1: time.sleep(3)\n"
                f" if {claude_open_waits!r}: print(json.dumps({{'state': 'waiting', 'reason': 'claude-open', 'progress': 'waiting-for-Claude'}})); raise SystemExit(0)\n"
                " print(json.dumps({'state': 'noop', 'progress': 'finished'}))\n"
            )
            subprocess.run(["/usr/bin/open", str(app)], check=True)
            status = root / "watcher-status.json"
            env = dict(os.environ, CLAUDE_SESSION_SYNC_DISABLE_NOTIFICATIONS="1")
            if busy_restart_check:
                # The schedule shortened: a 3 s limit (time for the stand-in to
                # start and note its try), then 1 s and 6 s retries.
                env.update(
                    CLAUDE_SESSION_SYNC_TEST_RESTART_CHECK_SECONDS="3",
                    CLAUDE_SESSION_SYNC_TEST_QUICK_RETRY_SECONDS="1",
                    CLAUDE_SESSION_SYNC_TEST_BUSY_RETRY_SECONDS="6",
                )
            watcher_command = [
                str(self.binary),
                "--claude-executable",
                str(executable),
                "--status",
                str(status),
                "--account-file",
                str(account),
                "--profile",
                "Work",
                "--",
                sys.executable,
                str(child),
            ]
            process = subprocess.Popen(
                watcher_command,
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )

            def entries():
                return (
                    [json.loads(line) for line in calls.read_text().splitlines()]
                    if calls.exists()
                    else []
                )

            def wait_for(condition, seconds):
                deadline = time.monotonic() + seconds
                while time.monotonic() < deadline:
                    if condition():
                        return True
                    time.sleep(0.1)
                return False

            def app_running():
                return (
                    subprocess.run(
                        ["/usr/bin/pgrep", "-f", str(executable)],
                        stdout=subprocess.DEVNULL,
                    ).returncode
                    == 0
                )

            def switches():
                return [item for item in entries() if item[0] == "switch"]

            def workspace_checks():
                return [i for i in entries() if i[0] == "workspace-after-switch"]

            try:
                self.assertTrue(
                    wait_for(
                        lambda: (
                            len(entries()) >= 1
                            and (request_during_sync or status.exists())
                        ),
                        10,
                    ),
                    "startup sync",
                )
                self.assertIsNone(process.poll())
                self.assertEqual(["auto", "--json"], entries()[0])
                if change_account:
                    account.write_text(
                        '{"lastKnownAccountUuid":null,"secret":"must-not-be-copied"}'
                    )
                    time.sleep(2)
                    self.assertEqual(1, len(entries()), "logout alone must not sync")
                    account.write_text(
                        json.dumps({"lastKnownAccountUuid": str(uuid.uuid4())})
                    )
                    (folder / "local_new.json").write_text("{}")
                    self.assertTrue(
                        wait_for(lambda: switches(), 30),
                        "a switch must restart Claude once",
                    )
                    self.assertEqual(
                        "switch",
                        entries()[1][0],
                        "a chat save must not start its own sync",
                    )
                    self.assertIn("--after-account-switch", switches()[0])
                    self.assertNotIn(
                        "must-not-be-copied",
                        (root / "account-restart.json").read_text(),
                    )
                    self.assertTrue(wait_for(app_running, 10), "Claude must reopen")
                    if workspace_moves:
                        self.assertTrue(
                            wait_for(lambda: len(switches()) == 2, 30),
                            "a move to another workspace must restart once more",
                        )
                        self.assertIn("--after-account-switch", switches()[1])
                        self.assertTrue(wait_for(app_running, 10), "Claude must reopen")
                    time.sleep(6)
                    self.assertEqual(
                        2 if workspace_moves else 1, len(switches()), "no restart loop"
                    )
                    self.assertEqual(
                        [["workspace-after-switch", "Work", "--json"]],
                        workspace_checks(),
                        "one check per switch",
                    )
                    self.assertNotIn("workspace_check", receipt_file.read_text())
                if sign_out:

                    def claude_config(account_id, signed_in):
                        account.write_text(
                            json.dumps(
                                {
                                    "lastKnownAccountUuid": account_id,
                                    "windowSizeWasSignedIn": signed_in,
                                }
                            )
                        )

                    def signed_out_syncs():
                        return [i for i in entries() if i[0] == "signed-out-sync"]

                    claude_config(first_account, True)
                    time.sleep(2)
                    self.assertEqual([], signed_out_syncs(), "signed in: no sync")
                    claude_config(first_account, False)
                    self.assertTrue(
                        wait_for(signed_out_syncs, 10), "a sign-out must sync"
                    )
                    self.assertEqual(
                        ["signed-out-sync", "Work", "--json"], entries()[1]
                    )
                    self.assertTrue(app_running(), "a sign-out must never quit Claude")
                    if quit_while_signed_out:
                        # Signed in, and Claude quits to update, while it syncs.
                        claude_config(str(uuid.uuid4()), True)
                        subprocess.run(["/usr/bin/pkill", "-x", executable.name])
                        self.assertTrue(
                            wait_for(lambda: switches(), 30),
                            "the switch's sync is still owed with Claude closed",
                        )
                        self.assertIn("--after-account-switch", switches()[0])
                        # Quit, sync, reopen: the user is mid-switch.
                        self.assertNotIn("--no-launch", switches()[0])
                        if relaunch_during_switch:
                            self.assertTrue(
                                wait_for((root / "chats-arrived").exists, 40),
                                "a Claude opened mid-sync must be quit so the sync ends",
                            )
                        self.assertTrue(wait_for(app_running, 30), "Claude must reopen")
                        time.sleep(4)
                        self.assertEqual(1, len(switches()), "no restart loop")
                        self.assertEqual(
                            "finished", json.loads(status.read_text())["restart_phase"]
                        )
                        return
                    time.sleep(2)
                    claude_config(str(uuid.uuid4()), True)

                    def groups_checks():
                        return [i for i in entries() if i[0] == "signed-in-groups"]

                    checks_groups = signed_out_restart and restart_reasons == (
                        "groups",
                    )
                    if checks_groups:
                        self.assertTrue(
                            wait_for(groups_checks, 10),
                            "groups as the last reason must be checked",
                        )
                        self.assertEqual(
                            ["signed-in-groups", "Work", "--json"], groups_checks()[0]
                        )
                        self.assertEqual([], switches(), "the check comes first")
                    if quit_during_check:
                        self.assertTrue(
                            wait_for(lambda: switches(), 30),
                            "the switch must still copy the groups",
                        )
                        self.assertIn("--after-account-switch", switches()[0])
                        # The restart's own sync: Claude opens again after it.
                        self.assertNotIn("--no-launch", switches()[0])
                        if relaunch_during_switch:
                            self.assertTrue(
                                wait_for((root / "chats-arrived").exists, 40),
                                "a Claude opened mid-sync must be quit so the sync ends",
                            )
                        self.assertTrue(wait_for(app_running, 30), "Claude must reopen")
                        time.sleep(4)
                        self.assertEqual(1, len(switches()), "no restart loop")
                        self.assertEqual(
                            "finished", json.loads(status.read_text())["restart_phase"]
                        )
                    elif signed_out_restart and not (checks_groups and groups_match):
                        self.assertTrue(
                            wait_for(lambda: switches(), 30),
                            "groups still need one restart",
                        )
                        self.assertIn("--after-account-switch", switches()[0])
                        self.assertTrue(wait_for(app_running, 10), "Claude must reopen")
                        time.sleep(4)
                        self.assertEqual(1, len(switches()), "no restart loop")
                        if not checks_groups:
                            self.assertEqual([], groups_checks(), "no check needed")
                    else:
                        time.sleep(8)
                        self.assertEqual([], switches(), "no restart needed")
                        self.assertTrue(app_running(), "Claude stays open")
                        saved = json.loads(status.read_text())
                        self.assertEqual("finished", saved["restart_phase"])
                        self.assertEqual(
                            "same-groups"
                            if checks_groups
                            else "synced-while-signed-out",
                            json.loads(saved["output"])["restart_skipped"],
                        )
                        self.assertEqual(
                            1 if checks_groups else 0, len(groups_checks())
                        )
                if claude_open_waits and not request_restart:
                    time.sleep(4)
                    self.assertEqual(
                        1,
                        len(entries()),
                        "a sync waiting for Claude must not retry while it runs",
                    )
                    self.assertTrue(app_running(), "waiting must never quit Claude")
                    self.assertEqual(
                        "ready", json.loads(status.read_text())["restart_phase"]
                    )
                if touch_folder:
                    time.sleep(1)
                    (folder / "local_new.json").write_text("{}")
                    time.sleep(7)
                    self.assertEqual(
                        1, len(entries()), "a chat save must not sync while Claude runs"
                    )
                if request_during_sync:
                    self.assertFalse(
                        status.exists(), "the start-up sync must still be running"
                    )
                if busy_restart_check:
                    if sign_out_while_busy:
                        account.write_text(
                            json.dumps(
                                {
                                    "lastKnownAccountUuid": first_account,
                                    "windowSizeWasSignedIn": True,
                                }
                            )
                        )
                        time.sleep(2)
                    (root / "restart-request").write_text("")
                    checks = root / "restart-checks"

                    def stamps():
                        return (
                            [float(line) for line in checks.read_text().split()]
                            if checks.exists()
                            else []
                        )

                    if sign_out_while_busy:
                        # A sign-out sync starts between two tries; the next
                        # try waits for it and must not count from 1 again.
                        self.assertTrue(wait_for(lambda: len(stamps()) >= 4, 30))
                        account.write_text(
                            json.dumps(
                                {
                                    "lastKnownAccountUuid": first_account,
                                    "windowSizeWasSignedIn": False,
                                }
                            )
                        )
                        self.assertTrue(
                            wait_for(
                                lambda: any(
                                    i[0] == "signed-out-sync" for i in entries()
                                ),
                                10,
                            )
                        )
                    self.assertTrue(
                        wait_for(
                            lambda: (
                                status.exists()
                                and json.loads(status.read_text()).get("restart_phase")
                                == "needs-attention"
                            ),
                            180,
                        ),
                        f"a busy Mac must end in needs-attention: {stamps()}",
                    )
                    times = stamps()
                    self.assertEqual(10, len(times), "10 tries in all")
                    gaps = [later - earlier for earlier, later in zip(times, times[1:])]
                    if not sign_out_while_busy:
                        # Each try: the 3 s limit, then 1 s twice, then 6 s.
                        for gap in gaps[:2]:
                            self.assertLess(gap, 7.0, gaps)
                        for gap in gaps[2:]:
                            self.assertGreaterEqual(gap, 8.5, gaps)
                    time.sleep(5)
                    self.assertEqual(10, len(stamps()), "no try after the last")
                    saved = json.loads(json.loads(status.read_text())["output"])
                    self.assertEqual("process-check-busy", saved["reason"])
                    self.assertEqual([], switches(), "Claude was never quit")
                    self.assertTrue(app_running(), "a busy Mac leaves Claude open")
                    return
                if request_restart:
                    (root / "restart-request").write_text(request_text)
                    finished = wait_for(
                        lambda: (
                            any(item[0] == "switch" for item in entries())
                            or (
                                status.exists()
                                and json.loads(status.read_text()).get("restart_phase")
                                == "needs-attention"
                            )
                        ),
                        30,
                    )
                    self.assertTrue(
                        finished,
                        f"the restart request must be handled: {status.read_text() if status.exists() else ''} {entries()}",
                    )
                    expected = (
                        0 if block_preflight else 2 if switch_claude_open_once else 1
                    )
                    if switch_claude_open_once:
                        wait_for(lambda: len(switches()) >= 2, 30)
                    time.sleep(4)
                    self.assertEqual(
                        expected, sum(item[0] == "switch" for item in entries())
                    )
                    if expected and request_text:
                        switch_call = next(
                            item for item in entries() if item[0] == "switch"
                        )
                        self.assertIn("--adopt-current-sidebar", switch_call)
                    if owed_workspace_check is not None:
                        self.assertEqual(
                            1 if owed_workspace_check else 0,
                            len(workspace_checks()),
                            "a relaunched helper runs an owed check once, and none twice",
                        )
                        self.assertNotIn("workspace_check", receipt_file.read_text())
                    self.assertFalse((root / "restart-request").exists())
                    phase = json.loads(status.read_text())["restart_phase"]
                    self.assertEqual(
                        "needs-attention"
                        if fail_sync or block_preflight
                        else "finished",
                        phase,
                    )
                    if block_preflight:
                        self.assertTrue(
                            app_running(), "a blocked check must leave Claude open"
                        )
                    else:
                        self.assertTrue(
                            wait_for(app_running, 10),
                            "Claude must reopen, even after a failed sync",
                        )
                    if fail_sync:
                        saved = json.loads(json.loads(status.read_text())["output"])
                        self.assertEqual("needs-attention", saved["progress"])
                        # Claude reopened: the sync, not the restart, is what
                        # failed, and the status keeps which part did.
                        self.assertEqual("sync-incomplete", saved["reason"])
                        self.assertEqual({"chats": "blocked_invalid"}, saved["steps"])
                self.assertTrue(
                    all(item[0] != "switch" for item in entries())
                    or request_restart
                    or change_account
                    or signed_out_restart
                )
            finally:
                if process.poll() is None:
                    process.terminate()
                process.communicate(timeout=5)
                subprocess.run(["/usr/bin/pkill", "-f", str(executable)], check=False)

    def test_a_later_workspace_move_restarts_once_without_looping(self):
        """Moving between workspaces after the post-switch window still syncs, once per workspace."""
        with tempfile.TemporaryDirectory(
            prefix="watcher-workspace-probe-test-"
        ) as directory:
            root = Path(directory)
            app, executable = self.fake_claude(root)
            account = root / "config.json"
            account.write_text(
                json.dumps(
                    {
                        "lastKnownAccountUuid": str(uuid.uuid4()),
                        "windowSizeWasSignedIn": True,
                    }
                )
            )
            leveldb = root / "Local Storage" / "leveldb"
            leveldb.mkdir(parents=True)
            marker = leveldb / "000001.log"
            marker.write_text("initial")
            mode_file = root / "probe-response.json"
            first_scope_hash = hashlib.sha256(b"acct/ultra").hexdigest()
            second_scope_hash = hashlib.sha256(b"acct/team").hexdigest()
            mode_file.write_text(
                json.dumps(
                    {
                        "state": "restart",
                        "reason": "workspace-changed",
                        "restart": True,
                        "scope_hash": first_scope_hash,
                    }
                )
            )
            calls = root / "calls"
            child = root / "child.py"
            child.write_text(
                "import json, pathlib, subprocess, sys\n"
                f"calls = pathlib.Path({str(calls)!r})\n"
                "if sys.argv[1] == 'restart-check':\n"
                f" result = subprocess.run(['/usr/bin/pgrep', '-f', {str(executable)!r}], text=True, capture_output=True)\n"
                " print(json.dumps({'state': 'ready', 'pids': [int(pid) for pid in result.stdout.split()]})); raise SystemExit(0)\n"
                "with calls.open('a') as out: out.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                "if sys.argv[1] == 'switch':\n"
                f" subprocess.run(['/usr/bin/open', {str(app)!r}], check=True)\n"
                " print(json.dumps({'state': 'noop', 'progress': 'finished', 'launch': 'started'}))\n"
                "elif sys.argv[1] == 'workspace-after-switch':\n"
                f" print(pathlib.Path({str(mode_file)!r}).read_text())\n"
                "else:\n"
                " print(json.dumps({'state': 'waiting', 'reason': 'claude-open', 'progress': 'waiting-for-Claude'}))\n"
            )
            subprocess.run(["/usr/bin/open", str(app)], check=True)
            status = root / "watcher-status.json"
            receipt_file = root / "account-restart.json"
            env = dict(
                os.environ,
                CLAUDE_SESSION_SYNC_DISABLE_NOTIFICATIONS="1",
                CLAUDE_SESSION_SYNC_TEST_WORKSPACE_DEBOUNCE_SECONDS="1",
                CLAUDE_SESSION_SYNC_TEST_WORKSPACE_COOLDOWN_SECONDS="2",
            )
            process = subprocess.Popen(
                [
                    str(self.binary),
                    "--claude-executable",
                    str(executable),
                    "--status",
                    str(status),
                    "--account-file",
                    str(account),
                    "--profile",
                    "Work",
                    "--",
                    sys.executable,
                    str(child),
                ],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )

            def entries():
                return (
                    [json.loads(line) for line in calls.read_text().splitlines()]
                    if calls.exists()
                    else []
                )

            def wait_for(condition, seconds):
                deadline = time.monotonic() + seconds
                while time.monotonic() < deadline:
                    if condition():
                        return True
                    time.sleep(0.1)
                return False

            def switches():
                return [item for item in entries() if item[0] == "switch"]

            def probes():
                return [
                    item
                    for item in entries()
                    if item == ["workspace-after-switch", "Work", "--once", "--json"]
                ]

            try:
                self.assertTrue(wait_for(lambda: len(entries()) >= 1, 10), "startup")
                time.sleep(1.5)
                self.assertEqual([], probes(), "idle database must not probe")

                # Claude writes Local Storage on a workspace switch (no account change).
                marker.write_text("moved-to-ultra")
                self.assertTrue(
                    wait_for(lambda: len(switches()) == 1, 20),
                    f"workspace move must restart Claude once: {entries()}",
                )
                self.assertIn("--after-account-switch", switches()[0])
                saved_receipt = json.loads(receipt_file.read_text())
                self.assertEqual(first_scope_hash, saved_receipt.get("workspace_hash"))

                # Another Local Storage write with the same scope_hash must not loop.
                time.sleep(2.5)
                before_probes = len(probes())
                marker.write_text("still-ultra")
                self.assertTrue(
                    wait_for(lambda: len(probes()) > before_probes, 10),
                    "second probe should run after cooldown",
                )
                time.sleep(2)
                self.assertEqual(1, len(switches()), "same workspace must never loop")

                # Moving to another workspace with a new scope_hash restarts once more.
                mode_file.write_text(
                    json.dumps(
                        {
                            "state": "restart",
                            "reason": "workspace-changed",
                            "restart": True,
                            "scope_hash": second_scope_hash,
                        }
                    )
                )
                time.sleep(2.5)
                marker.write_text("moved-to-team")
                self.assertTrue(
                    wait_for(lambda: len(switches()) == 2, 20),
                    f"moving to another workspace must sync too: {entries()}",
                )
                self.assertEqual(
                    second_scope_hash,
                    json.loads(receipt_file.read_text()).get("workspace_hash"),
                )
            finally:
                if process.poll() is None:
                    process.terminate()
                process.communicate(timeout=5)
                subprocess.run(["/usr/bin/pkill", "-f", str(executable)], check=False)
