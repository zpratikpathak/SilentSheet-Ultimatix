from pathlib import Path
from datetime import datetime, timezone
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import MagicMock, patch
import sys
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

import browser_session


class FakeOptions:
    def __init__(self):
        self.arguments = []
        self.experimental = {}

    def add_argument(self, value):
        self.arguments.append(value)

    def add_experimental_option(self, key, value):
        self.experimental[key] = value


class BrowserSessionTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        preference = patch.object(
            browser_session,
            "PREFER_EDGE_FILE",
            Path(directory.name) / "runtime" / ".prefer_edge",
        )
        preference.start()
        self.addCleanup(preference.stop)

    def test_options_use_headless_or_visible_mode(self):
        headless = browser_session.configure_browser_options(FakeOptions(), True)
        visible = browser_session.configure_browser_options(FakeOptions(), False)
        self.assertIn("--headless=new", headless.arguments)
        self.assertIn("--start-maximized", visible.arguments)
        self.assertNotIn("--headless=new", visible.arguments)

    @patch.object(browser_session, "EdgeService", return_value=object())
    @patch.object(browser_session, "ChromeService", return_value=object())
    @patch.object(browser_session, "EdgeOptions", FakeOptions)
    @patch.object(browser_session, "ChromeOptions", FakeOptions)
    @patch.object(browser_session.webdriver, "Edge", return_value="edge-driver")
    @patch.object(
        browser_session.webdriver, "Chrome", side_effect=RuntimeError("missing")
    )
    def test_launch_falls_back_to_edge(
        self, chrome, edge, chrome_service, edge_service
    ):
        self.assertEqual(browser_session.launch_browser(True), ("edge-driver", "Edge"))
        self.assertTrue(browser_session.PREFER_EDGE_FILE.is_file())
        self.assertEqual(browser_session.launch_browser(False), ("edge-driver", "Edge"))
        chrome.assert_called_once()
        self.assertEqual(edge.call_count, 2)

    @patch.object(browser_session, "ChromeService", return_value=object())
    @patch.object(browser_session, "ChromeOptions", FakeOptions)
    @patch.object(browser_session.webdriver, "Chrome", return_value="chrome-driver")
    def test_successful_chrome_does_not_save_edge_preference(self, chrome, service):
        self.assertEqual(
            browser_session.launch_browser(True), ("chrome-driver", "Chrome")
        )
        self.assertFalse(browser_session.PREFER_EDGE_FILE.exists())

    @patch.object(browser_session, "EdgeService", return_value=object())
    @patch.object(browser_session, "ChromeService", return_value=object())
    @patch.object(browser_session, "EdgeOptions", FakeOptions)
    @patch.object(browser_session, "ChromeOptions", FakeOptions)
    @patch.object(
        browser_session.webdriver, "Edge", side_effect=RuntimeError("edge failed")
    )
    @patch.object(
        browser_session.webdriver, "Chrome", side_effect=RuntimeError("chrome failed")
    )
    def test_preference_survives_failed_edge_launch(
        self, chrome, edge, chrome_service, edge_service
    ):
        with self.assertRaisesRegex(RuntimeError, "edge failed"):
            browser_session.launch_browser(True)
        with self.assertRaisesRegex(RuntimeError, "edge failed"):
            browser_session.launch_browser(True)
        chrome.assert_called_once()
        self.assertEqual(edge.call_count, 2)

    @patch.object(browser_session, "EdgeService", return_value=object())
    @patch.object(browser_session, "ChromeService", return_value=object())
    @patch.object(browser_session, "EdgeOptions", FakeOptions)
    @patch.object(browser_session, "ChromeOptions", FakeOptions)
    @patch.object(browser_session.webdriver, "Edge", return_value="edge-driver")
    @patch.object(
        browser_session.webdriver, "Chrome", side_effect=RuntimeError("chrome failed")
    )
    @patch.object(browser_session, "notify")
    def test_preference_write_failure_is_reported_but_edge_still_launches(
        self, notify, chrome, edge, chrome_service, edge_service
    ):
        logger = MagicMock()
        with patch.object(Path, "touch", side_effect=PermissionError("denied")):
            self.assertEqual(
                browser_session.launch_browser(True, logger), ("edge-driver", "Edge")
            )
        self.assertTrue(
            any("preference" in str(call).lower() for call in logger.error.call_args_list)
        )
        notify.assert_called_once()

    def test_transient_page_detection(self):
        self.assertTrue(
            browser_session.is_transient_page(
                SimpleNamespace(title="503", page_source="")
            )
        )
        self.assertFalse(
            browser_session.is_transient_page(
                SimpleNamespace(title="Timesheet", page_source="task grid")
            )
        )

    def test_maintenance_page_detection(self):
        maintenance_html = (
            "<title>Timesheet Maintenance</title>"
            "Sorry, Timesheet is temporarily under maintenance"
        )
        self.assertTrue(
            browser_session.is_maintenance_page(
                SimpleNamespace(
                    title="Timesheet Maintenance", page_source=maintenance_html
                )
            )
        )
        self.assertFalse(
            browser_session.is_maintenance_page(
                SimpleNamespace(title="Timesheet", page_source="task grid")
            )
        )

    def test_authentication_raises_for_maintenance_page(self):
        driver = MagicMock()
        driver.current_url = "https://portal.test"
        driver.title = "Timesheet Maintenance"
        driver.page_source = (
            "Sorry, Timesheet is temporarily under maintenance"
        )
        driver.find_elements.return_value = []
        driver.find_element.return_value.get_attribute.return_value = (
            "Wed, 23 Dec 2026, 07:30 GMT"
        )
        wait = MagicMock()
        wait.until.side_effect = [
            MagicMock(),
            MagicMock(),
            SimpleNamespace(text="12"),
        ]

        def sleep(seconds):
            if seconds == 1:
                driver.current_url = "https://approved.test"

        with (
            patch.object(
                browser_session, "launch_browser", return_value=(driver, "Chrome")
            ),
            patch.object(browser_session, "WebDriverWait", return_value=wait),
            patch.object(browser_session, "_mask_automation"),
            patch.object(browser_session, "_navigate_with_retries"),
            patch.object(
                browser_session, "_find_login_input", return_value=MagicMock()
            ),
            patch.object(browser_session, "create_auth_number_image", return_value=None),
            patch.object(browser_session, "notify"),
            patch.object(browser_session, "dismiss"),
            patch.object(browser_session.error_logger, "write_report") as write_report,
            self.assertRaises(browser_session.TimesheetMaintenanceError) as raised,
        ):
            browser_session.authenticate_and_open_timesheet(
                "12345678",
                headless=True,
                approval_timeout=10,
                sleep=sleep,
            )

        self.assertEqual(
            raised.exception.retry_at, datetime(2026, 12, 23, 7, 30, tzinfo=timezone.utc)
        )
        write_report.assert_called_once_with("Timesheet maintenance", driver=driver)
        driver.quit.assert_called_once()

    def test_missing_maintenance_time_is_reported_as_unavailable(self):
        driver = MagicMock()
        driver.find_element.side_effect = browser_session.NoSuchElementException()
        self.assertIsNone(browser_session.maintenance_retry_time(driver))

    def test_navigation_retries_only_transient_errors(self):
        driver = MagicMock()
        driver.get.side_effect = [RuntimeError("net::ERR_NETWORK_CHANGED"), None]
        sleep = MagicMock()
        browser_session._navigate_with_retries(driver, "https://example.test", sleep)
        self.assertEqual(driver.get.call_count, 2)
        sleep.assert_called_once_with(5)

    def test_bundled_auth_images_cover_both_themes_and_all_numbers(self):
        archive_path = (
            Path(__file__).resolve().parents[1] / "assets" / "easyauth-images.zip"
        )
        with zipfile.ZipFile(archive_path) as archive:
            for theme in ("light", "dark"):
                images = [
                    archive.read(f"{theme}/{number:02d}.png") for number in range(100)
                ]
                self.assertEqual(len(set(images)), 100)
                self.assertTrue(
                    all(image.startswith(b"\x89PNG\r\n\x1a\n") for image in images)
                )
            self.assertNotEqual(archive.read("light/00.png"), archive.read("dark/00.png"))

    def test_auth_image_selection_preserves_leading_zero_and_theme(self):
        with TemporaryDirectory() as directory:
            with patch.object(
                browser_session.tempfile, "gettempdir", return_value=directory
            ):
                for number, dark in (("00", False), ("00", True), ("99", True)):
                    with patch.object(
                        browser_session, "is_dark_mode_enabled", return_value=dark
                    ):
                        image = browser_session.create_auth_number_image(number)
                    theme = "dark" if dark else "light"
                    self.assertEqual(image.name, f"silentsheet_easyauth_{theme}_{number}.png")
                    archive_path = (
                        Path(__file__).resolve().parents[1]
                        / "assets"
                        / "easyauth-images.zip"
                    )
                    with zipfile.ZipFile(archive_path) as archive:
                        self.assertEqual(
                            image.read_bytes(), archive.read(f"{theme}/{number}.png")
                        )

    def test_auth_image_rejects_invalid_numbers(self):
        for value in ("0", "100", "../00", "１２", "a0"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                browser_session.create_auth_number_image(value)


if __name__ == "__main__":
    unittest.main()
