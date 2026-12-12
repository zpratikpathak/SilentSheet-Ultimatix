from pathlib import Path
from unittest.mock import MagicMock, patch
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

import notification


class NotificationTests(unittest.TestCase):
    def test_bundled_png_icon_takes_precedence_over_auth_image(self):
        project_dir = Path(__file__).resolve().parents[1]
        icon = project_dir / "assets" / "favicon.png"
        image = project_dir / "favicon.ico"
        toast = MagicMock()
        toaster = MagicMock()
        with (
            patch.object(notification, "_default_icon", icon),
            patch.object(notification, "_get_toaster", return_value=toaster),
            patch.object(notification, "Toast", return_value=toast),
            patch.object(notification.ToastDisplayImage, "fromPath") as from_path,
        ):
            result = notification.notify("EasyAuth: 00", "Approve", image_path=image)

        from_path.assert_called_once_with(
            str(icon.resolve()), position=notification.ToastImagePosition.AppLogo
        )
        toast.AddImage.assert_called_once_with(from_path.return_value)
        toaster.show_toast.assert_called_once_with(toast)
        self.assertIs(result, toast)

    def test_notification_uses_supplied_image_when_default_icon_is_missing(self):
        project_dir = Path(__file__).resolve().parents[1]
        image = project_dir / "assets" / "favicon.png"
        with (
            patch.object(notification, "_default_icon", project_dir / "missing.png"),
            patch.object(notification, "_get_toaster"),
            patch.object(notification, "Toast"),
            patch.object(notification.ToastDisplayImage, "fromPath") as from_path,
        ):
            notification.notify("EasyAuth: 99", "Approve", image_path=image)

        from_path.assert_called_once_with(
            str(image.resolve()), position=notification.ToastImagePosition.AppLogo
        )


if __name__ == "__main__":
    unittest.main()
