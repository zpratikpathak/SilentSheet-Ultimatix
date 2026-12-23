from datetime import datetime, timedelta, timezone
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import MagicMock, patch
from xml.etree import ElementTree
import subprocess
import sys
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "src"))

import config_manager
import setup_startup
from browser_session import TimesheetMaintenanceError

with patch.object(
    config_manager,
    "load_config",
    return_value={"employee": {"EMPLOYEE_ID": "12345678"}},
):
    import fill_timesheet


class MaintenanceTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        for name, value in (
            ("RUNTIME_DIR", root),
            ("MAINTENANCE_STATE_FILE", root / "state"),
            ("MAINTENANCE_VBS_DEST", root / "launcher.vbs"),
        ):
            active = patch.object(setup_startup, name, value)
            active.start()
            self.addCleanup(active.stop)

    def test_schedules_utc_retry_and_suppresses_early_runs(self):
        retry_at = datetime(2099, 12, 23, 7, 30, tzinfo=timezone.utc)
        captured = {}

        def create_task(args, **kwargs):
            captured["args"] = args
            captured["xml"] = Path(args[args.index("/xml") + 1]).read_text(
                encoding="utf-16"
            )

        with patch.object(setup_startup.subprocess, "run", side_effect=create_task):
            setup_startup.schedule_maintenance_retry(retry_at)

        self.assertTrue(setup_startup.maintenance_retry_pending())
        self.assertEqual(captured["args"][3], setup_startup.MAINTENANCE_TASK_NAME)
        xml = ElementTree.fromstring(captured["xml"])
        ns = {"t": "http://schemas.microsoft.com/windows/2004/02/mit/task"}
        self.assertEqual(
            xml.findtext(".//t:StartBoundary", namespaces=ns), "2099-12-23T07:30:00Z"
        )
        self.assertEqual(
            xml.findtext(".//t:EndBoundary", namespaces=ns),
            (retry_at + timedelta(days=3650)).strftime("%Y-%m-%dT%H:%M:%SZ"),
        )
        self.assertEqual(
            xml.findtext(".//t:StartWhenAvailable", namespaces=ns), "true"
        )
        setup_startup.MAINTENANCE_STATE_FILE.write_text(
            (datetime.now(timezone.utc) - timedelta(minutes=1)).isoformat()
        )
        self.assertFalse(setup_startup.maintenance_retry_pending())

    def test_failed_registration_does_not_leave_quiet_period(self):
        with patch.object(
            setup_startup.subprocess,
            "run",
            side_effect=subprocess.CalledProcessError(1, "schtasks"),
        ):
            with self.assertRaises(subprocess.CalledProcessError):
                setup_startup.schedule_maintenance_retry(
                    datetime.now(timezone.utc) + timedelta(hours=1)
                )
        self.assertFalse(setup_startup.maintenance_retry_pending())

    def test_past_recovery_time_is_not_scheduled(self):
        with patch.object(setup_startup.subprocess, "run") as run:
            with self.assertRaises(ValueError):
                setup_startup.schedule_maintenance_retry(
                    datetime.now(timezone.utc) - timedelta(minutes=1)
                )
        run.assert_not_called()

    def test_pending_retry_stops_before_network_or_notification(self):
        with (
            patch.object(fill_timesheet, "maintenance_retry_pending", return_value=True),
            patch.object(fill_timesheet, "wait_for_internet") as internet,
            patch.object(fill_timesheet, "notify") as notify,
        ):
            fill_timesheet.main([])
        internet.assert_not_called()
        notify.assert_not_called()

    def test_maintenance_notification_requires_successful_scheduling(self):
        retry_at = datetime(2099, 12, 23, 7, 30, tzinfo=timezone.utc)
        with (
            patch.object(fill_timesheet, "maintenance_retry_pending", return_value=False),
            patch.object(fill_timesheet.pratikpathak, "main"),
            patch.object(fill_timesheet, "wait_for_internet", return_value=True),
            patch.object(fill_timesheet.time, "sleep"),
            patch.object(fill_timesheet, "check_for_update"),
            patch.object(fill_timesheet, "already_done_today", return_value=False),
            patch.object(fill_timesheet, "_register_protocol"),
            patch.object(
                fill_timesheet,
                "authenticate_and_open_timesheet",
                side_effect=TimesheetMaintenanceError(retry_at),
            ),
            patch.object(fill_timesheet, "schedule_maintenance_retry") as schedule,
            patch.object(fill_timesheet, "notify") as notify,
        ):
            fill_timesheet.main([])
        schedule.assert_called_once_with(retry_at)
        local_time = time.strftime(
            "%d %b %Y, %H:%M", time.localtime(retry_at.timestamp())
        )
        notify.assert_called_once_with(
            "Timesheet Under Maintenance",
            f"Timesheet is under maintenance until {local_time} (local time). "
            "I will try again later.",
        )

    def test_missing_time_does_not_promise_automatic_retry(self):
        with (
            patch.object(fill_timesheet, "maintenance_retry_pending", return_value=False),
            patch.object(fill_timesheet.pratikpathak, "main"),
            patch.object(fill_timesheet, "wait_for_internet", return_value=True),
            patch.object(fill_timesheet.time, "sleep"),
            patch.object(fill_timesheet, "check_for_update"),
            patch.object(fill_timesheet, "already_done_today", return_value=False),
            patch.object(fill_timesheet, "_register_protocol"),
            patch.object(
                fill_timesheet,
                "authenticate_and_open_timesheet",
                side_effect=TimesheetMaintenanceError(None),
            ),
            patch.object(fill_timesheet, "schedule_maintenance_retry") as schedule,
            patch.object(fill_timesheet, "notify") as notify,
        ):
            fill_timesheet.main([])
        schedule.assert_not_called()
        self.assertIn("Couldn't schedule", notify.call_args.args[1])

    def test_maintenance_after_page_load_is_scheduled_and_approval_dismissed(self):
        retry_at = datetime(2099, 12, 23, 7, 30, tzinfo=timezone.utc)
        session = MagicMock()
        session.wait.until.side_effect = TimeoutError("task did not load")
        with (
            patch.object(fill_timesheet, "maintenance_retry_pending", return_value=False),
            patch.object(fill_timesheet.pratikpathak, "main"),
            patch.object(fill_timesheet, "wait_for_internet", return_value=True),
            patch.object(fill_timesheet.time, "sleep"),
            patch.object(fill_timesheet, "check_for_update"),
            patch.object(fill_timesheet, "already_done_today", return_value=False),
            patch.object(fill_timesheet, "_register_protocol"),
            patch.object(
                fill_timesheet, "authenticate_and_open_timesheet", return_value=session
            ),
            patch.object(fill_timesheet, "is_maintenance_page", return_value=True),
            patch.object(fill_timesheet, "maintenance_retry_time", return_value=retry_at),
            patch.object(fill_timesheet, "schedule_maintenance_retry") as schedule,
            patch.object(fill_timesheet, "dismiss") as dismiss,
            patch.object(fill_timesheet, "notify") as notify,
        ):
            fill_timesheet.main([])
        schedule.assert_called_once_with(retry_at)
        dismiss.assert_called_once_with(session.approved_toast)
        self.assertIn("I will try again later", notify.call_args.args[1])
        session.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
