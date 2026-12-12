import runpy
import unittest
from pathlib import Path

import numpy as np

report = runpy.run_path(str(Path(__file__).resolve().parents[1] / "touch-video-report"))


class TouchVideoTests(unittest.TestCase):
    def test_irregular_frames_and_press_before_lift(self):
        frames = [[t, t] for t in (42, 42.0251, 42.0753, 42.1, 42.151)]
        times, _ = report["align"](frames, [0, .025, .075, .1, .151], .001)
        events = [
            {"kind": "down", "timestamp": 42.01, "at": 42.03, "x": 4, "y": 2},
            {"kind": "up", "timestamp": 42.09, "at": 42.1},
            {"kind": "down", "timestamp": 42.11, "at": 42.12, "x": 4, "y": 2},
            {"kind": "up", "timestamp": 42.14, "at": 42.15},
        ]
        frames = [np.full(30, x, dtype=np.uint8) for x in (245, 241, 26, 26, 26)]
        first, second = report["measure"](report["touch_intervals"](events), times, frames, 13, .001)
        self.assertEqual(first["firstChange"]["frame"], 2)
        self.assertEqual(first["firstChange"]["fromDownMs"], 65.3)
        self.assertEqual(first["firstChange"]["fromLiftMs"], -14.7)
        self.assertEqual(first["firstChange"]["priorFrameFromDownMs"], 15.1)
        self.assertIsNone(second["firstChange"])

    def test_callback_latency_survives_the_next_touch_without_claiming_visible_feedback(self):
        events = [
            {"kind": "down", "timestamp": 1.0}, {"kind": "up", "timestamp": 1.05},
            {"kind": "select", "at": 1.06}, {"kind": "down", "timestamp": 1.08},
            {"kind": "content", "at": 1.12}, {"kind": "up", "timestamp": 1.13},
            {"kind": "select", "at": 1.14},
        ]
        first, second = report["switches"](events)
        self.assertEqual(first["downToContentMs"], 120)
        self.assertEqual(first["selectToContentMs"], 60)
        self.assertEqual(second["liftToSelectMs"], 10)
        self.assertIsNone(second["downToContentMs"])

    def test_shared_baseline_leaves_both_unknown_and_keeps_a_later_press_before_capture_ends(self):
        samples = [{"down": 1.01, "up": 1.02}, {"down": 1.04, "up": 1.05}, {"down": 1.25, "up": 1.40}]
        images = [np.full(30, x, dtype=np.uint8) for x in (0, 100, 100, 200)]
        first, second, last = report["measure"](samples, [1.0, 1.1, 1.2, 1.3], images, 13, .001)
        for ambiguous in (first, second):
            self.assertTrue(ambiguous["sharedBaseline"])
            self.assertIsNone(ambiguous["firstChange"])
        self.assertFalse(last["recordedThroughLift"])
        self.assertEqual(last["firstChange"]["fromDownMs"], 50)

    def test_cancelled_hold_keeps_previous_tap_without_inventing_a_release(self):
        events = [{"kind": "down", "timestamp": 1.0, "at": 1.01, "x": 1, "y": 2},
                  {"kind": "up", "timestamp": 1.05, "at": 1.06},
                  {"kind": "down", "timestamp": 1.2, "at": 1.21, "x": 1, "y": 2},
                  {"kind": "cancel", "at": 1.72}]
        images = [np.full(30, x, dtype=np.uint8) for x in (0, 100, 200)]
        tap, hold = report["measure"](report["touch_intervals"](events), [.9, 1.1, 1.3], images, 13, .001)
        self.assertEqual(tap["firstChange"]["fromLiftMs"], 50)
        self.assertEqual(hold["cancelDeliveredAt"], 1.72)
        self.assertIsNone(hold["up"])
        self.assertIsNone(hold["firstChange"]["fromLiftMs"])

    def test_selection_before_lift_keeps_its_signed_latency(self):
        events = [{"kind": "down", "timestamp": 1.0}, {"kind": "select", "at": 1.01},
                  {"kind": "content", "at": 1.02}, {"kind": "up", "timestamp": 1.05}]
        switch, = report["switches"](events)
        self.assertEqual(switch["liftToSelectMs"], -40)
        self.assertEqual(switch["downToContentMs"], 20)
        with self.assertRaisesRegex(ValueError, "selection without"):
            list(report["switches"]([events[1]]))

    def test_dropped_or_retimed_frames_cannot_produce_a_latency(self):
        frames = [[t, t] for t in (42, 42.05, 42.1)]
        for movie in ([0, .1], [0, .033, .1]):
            with self.subTest(movie=movie), self.assertRaises(ValueError):
                report["align"](frames, movie, .001)
