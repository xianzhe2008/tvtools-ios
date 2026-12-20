import importlib.util
import pathlib
import socket
import struct
import unittest

root = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("fake_adb", root / "Tools/fake_adb.py")
fake = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fake)


class FakeADBTests(unittest.TestCase):
    def test_properties(self):
        result = fake.shell_response(b"shell:getprop\0")
        self.assertIn(b"[ro.build.version.sdk]: [28]", result)

    def test_home_query(self):
        result = fake.shell_response(b"shell:cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME\0")
        self.assertIn(b"2 activities found:", result)
        self.assertIn(b"com.gathin.tvhome/.MainActivity", result)

    def test_default_resolution(self):
        result = fake.shell_response(b"shell:cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME\0")
        self.assertIn(b"com.vendor.launcher/.Main", result)

    def test_enabled_system_and_disabled(self):
        self.assertNotIn(b"com.gathin.tvhome", fake.shell_response(b"shell:pm list packages -s\0"))
        self.assertIn(b"com.gathin.tvhome", fake.shell_response(b"shell:pm list packages -e\0"))
        self.assertIn(b"com.example.disabled", fake.shell_response(b"shell:pm list packages -d\0"))

    def test_foreground_and_home(self):
        self.assertIn(b"mResumedActivity", fake.shell_response(b"shell:dumpsys activity activities\0"))
        self.assertEqual(b"", fake.shell_response(b"shell:input keyevent 3\0"))

    def test_adb_packet_serialization(self):
        left, right = socket.socketpair()
        try:
            payload = b"abc"
            fake.send(left, fake.WRTE, 7, 12, payload)
            header = struct.unpack("<6I", fake.recv_exact(right, 24))
            self.assertEqual(header, (fake.WRTE, 7, 12, 3, sum(payload), fake.WRTE ^ 0xFFFFFFFF))
            self.assertEqual(fake.recv_exact(right, 3), payload)
        finally:
            left.close()
            right.close()


if __name__ == "__main__":
    unittest.main()
