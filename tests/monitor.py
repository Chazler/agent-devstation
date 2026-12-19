"""Exercise the installed monitor with a simulated Remote Control outage."""
import runpy
import sys
import unittest
from unittest.mock import Mock, patch

runtime = runpy.run_path(sys.argv.pop())
monitor = runtime["monitor"]
globals_ = monitor.__globals__


class EndSimulation(Exception):
    pass


class Recovery(unittest.TestCase):
    def simulate(self, status, requested, result):
        clock = Mock()
        clock.monotonic.return_value = 0
        clock.time.return_value = 1

        def step(seconds):
            clock.monotonic.return_value += seconds
            if clock.monotonic.return_value >= 300:
                raise EndSimulation

        clock.sleep.side_effect = step
        recover = Mock(return_value=result)
        intent = Mock()
        intent.exists.return_value = requested
        with patch.dict("os.environ", DEVSTATION_METRICS="false"), patch.dict(
            globals_, time=clock, heartbeat=Mock(), intent=intent, metrics={},
            remote_status=lambda: status, recover=recover, volumes=lambda: [], sandbox=lambda: True
        ), self.assertRaises(EndSimulation):
            monitor()
        return recover.call_count

    def test_backoff(self):
        self.assertEqual(self.simulate("offline", True, "runtime"), 3)
        self.assertEqual(self.simulate("errored", True, "quota"), 1)
        self.assertEqual(self.simulate("errored", True, "authentication"), 1)

    def test_respect_stop_and_unknown_protocol(self):
        self.assertEqual(self.simulate("offline", False, "runtime"), 0)
        self.assertEqual(self.simulate("unknown", True, "runtime"), 0)
        self.assertEqual(self.simulate("connected", True, "runtime"), 0)


unittest.main()
