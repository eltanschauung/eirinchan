"""Exercise the maintenance boundary without a daemon or production state."""
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "maintenance", Path(__file__).resolve().parents[1] / "docker" / "maintenance.py")
maintenance = importlib.util.module_from_spec(spec)
spec.loader.exec_module(maintenance)


class MaintenanceTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.state = self.root / ".eirinchan"
        (self.state / "secrets").mkdir(parents=True)
        (self.state / "install.env").write_text(
            "COMPOSE_PROJECT_NAME=test\nPOSTGRES_USER=test\nPOSTGRES_DB=test\n"
            "EIRINCHAN_HOST=board.example.invalid\nEIRINCHAN_GEOIP_ENABLED=1\n")
        for name in maintenance.REQUIRED[1:] + maintenance.GEOIP:
            (self.state / name).write_text("fixture")
        paths = patch.multiple(maintenance, ROOT=self.root, STATE=self.state,
                               BACKUPS=self.root / ".eirinchan-backups")
        paths.start()
        self.addCleanup(paths.stop)
        self.addCleanup(os.umask, os.umask(0o077))

    def snapshot(self, member="tmp/build/fixture.png"):
        def write_tar(*args, output):
            with tarfile.open(mode="w", fileobj=output) as archive:
                entry = tarfile.TarInfo(member)
                entry.size = 1
                archive.addfile(entry, io.BytesIO(b"x"))

        with patch.object(maintenance, "db", lambda *a, output: output.write(b"dump")), \
                patch.object(maintenance, "app", write_tar):
            return maintenance.snapshot(None)

    def test_private_snapshot_includes_optional_secrets(self):
        directory = self.snapshot()
        for name in maintenance.REQUIRED + maintenance.GEOIP + maintenance.DATA:
            self.assertEqual((directory / name).stat().st_mode & 0o777, 0o600)
        (directory / "secrets/maxmind_license_key").unlink()
        with self.assertRaises(ValueError):
            maintenance.verify(directory)

    def test_reject_unsafe_volume_paths(self):
        for name in ("../relative", "/absolute", "var/geoip/file"):
            with self.assertRaises(ValueError):
                self.snapshot(name)

    def test_restore_original_selection_even_when_cleanup_fails(self):
        directory = self.snapshot()
        original = (self.state / "install.env").read_bytes()
        previous = directory / "previous"
        with patch.object(maintenance, "compose",
                          side_effect=[None, None, subprocess.CalledProcessError(1, "down")]), \
                patch.object(maintenance, "start", side_effect=ValueError("unhealthy")), \
                self.assertRaises(subprocess.CalledProcessError):
            maintenance.restore(directory, "eirinchan:candidate", previous)
        self.assertEqual((self.state / "install.env").read_bytes(), original)
        self.assertFalse(previous.exists())

    def test_registry_selection_is_pinned_and_restricted(self):
        pin = maintenance.IMAGE + "@sha256:" + "a" * 64
        for request, tag in [("latest", "latest"), ("v3.2.1", "3.2.1"), ("3.2.1", "3.2.1")]:
            with patch.object(maintenance, "docker", return_value=pin) as docker:
                self.assertEqual(maintenance.choose_image(request), pin)
                docker.assert_any_call("pull", maintenance.IMAGE + ":" + tag)
        with patch.object(maintenance, "docker") as docker:
            with self.assertRaises(ValueError):
                maintenance.choose_image("other/image:latest")
            docker.assert_not_called()


if __name__ == "__main__":
    unittest.main()
