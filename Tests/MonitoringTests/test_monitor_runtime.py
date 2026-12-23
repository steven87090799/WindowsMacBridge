import importlib.util
from pathlib import Path
import unittest
import argparse
from unittest.mock import patch
import subprocess
import re

spec = importlib.util.spec_from_file_location("monitor", Path(__file__).parents[2] / "scripts/monitor-runtime.py")
monitor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(monitor)


class ResourceMeasurements(unittest.TestCase):
    def test_app_with_relaunch_arguments_is_included_but_other_executables_are_not(self):
        result = subprocess.CompletedProcess([], 0, stdout="123\n", stderr="")
        for executable in (monitor.APP_PATH, monitor.FINDER_PATH):
            with self.subTest(executable=executable), patch.object(monitor, "command", return_value=result) as command:
                self.assertEqual(monitor.app_pids(executable), [123])
                args = command.call_args.args
                self.assertEqual(args[:2], ("pgrep", "-f"))
                pattern = args[2]
                self.assertIsNotNone(re.search(pattern, executable))
                self.assertIsNotNone(re.search(pattern, executable + " --permission-relaunch"))
                self.assertIsNone(re.search(pattern, executable + "Helper"))
                self.assertIsNone(re.search(pattern, "/other" + executable))
                self.assertIsNone(re.search(pattern, "/Library/Application Support/WindowsMacBridge/WindowsMacBridge.app/Contents/MacOS/WindowsMacBridge --hid-service"))

    def test_process_inventory_includes_all_positive_pids(self):
        result = subprocess.CompletedProcess([], 0, stdout="45\n32\n45\n", stderr="")
        with patch.object(monitor, "command", return_value=result):
            self.assertEqual(monitor.app_pids(monitor.FINDER_PATH), [32, 45])
        result.stdout = "\n".join(str(pid) for pid in range(100))
        with patch.object(monitor, "command", return_value=result):
            self.assertEqual(monitor.app_pids(monitor.FINDER_PATH), list(range(1, 100)))
            self.assertEqual(monitor.app_pids(), list(range(1, 100)))

    def test_shared_service_is_counted_separately_and_missing_identity_stays_unknown(self):
        paths = monitor.role_paths(argparse.Namespace(include_helpers=True, include_finder=True, include_window_server=False))
        self.assertEqual(paths["main"], monitor.APP_PATH)
        self.assertEqual(paths["shared-virtual-hid"], monitor.SHARED_DAEMON)
        self.assertNotEqual(paths["hid-helper"], paths["shared-virtual-hid"])
        result = subprocess.CompletedProcess([], 0, stdout="0:03.25 2048 S Tue May 12 03:04:05 2026", stderr="")
        with patch.object(monitor, "command", return_value=result) as ps, \
                patch.object(monitor, "process_identity", return_value=("", "")):
            row = monitor.sample(1, True, monitor.APP_PATH, 99)
            self.assertEqual(row[2], "identity_unknown")
            self.assertEqual(row[4:8], [3.25, 2048, "S", ""])
            self.assertEqual(ps.call_count, 1)
            self.assertIn("lstart=", ps.call_args.args[-1])

    def test_pid_reuse_during_sampling_is_not_reported_as_one_process(self):
        result = subprocess.CompletedProcess([], 0, stdout="0:03.25 2048 S Tue May 12 03:04:05 2026", stderr="")
        with patch.object(monitor, "command", return_value=result), \
                patch.object(monitor, "process_identity", side_effect=[("100", "aa"), ("101", "aa")]):
            self.assertEqual(monitor.sample(1, False, monitor.APP_PATH, 99)[2], "identity_changed")
        with patch.object(monitor, "command", return_value=subprocess.CompletedProcess([], 2)):
            with self.assertRaises(OSError):
                monitor.app_pids()

    def test_cpu_time_supports_seconds_hours_and_days(self):
        self.assertEqual(monitor.cpu_seconds("0:03.25"), 3.25)
        self.assertEqual(monitor.cpu_seconds("2:03:04.50"), 7384.5)
        self.assertEqual(monitor.cpu_seconds("1-02:03:04.50"), 93784.5)

    def test_interval_cpu_uses_elapsed_cpu_not_ps_lifetime_average(self):
        self.assertEqual(monitor.interval_cpu((12, 0, 1), 12, 60, 1.06), 0.1)
        self.assertEqual(monitor.interval_cpu((12, 0, 1), 12, 60, 121), 200)

    def test_restart_never_combines_different_pids(self):
        self.assertEqual(monitor.interval_cpu((12, 0, 20), 13, 60, 0.1), "")
        self.assertEqual(monitor.interval_cpu(None, 13, 60, 0.1), "")

    def test_clock_and_counter_discontinuities_do_not_produce_false_spikes(self):
        self.assertEqual(monitor.interval_cpu((12, 60, 2), 12, 60, 3), "")
        self.assertEqual(monitor.interval_cpu((12, 60, 2), 12, 61, 1), "")


if __name__ == "__main__":
    unittest.main()
