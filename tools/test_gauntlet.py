import runpy
import unittest
from pathlib import Path

runner = runpy.run_path(str(Path(__file__).with_name("rtos-gauntlet.py")))


class GauntletTests(unittest.TestCase):
    def test_log_checkpoint(self):
        parse = runner["current_run"]
        log = "[GAUNTLET-DONE] status=old\n[GAUNTLET-START] t=43\n[GAUNTLET-TM] current\n"
        self.assertEqual(list(parse(log, "43")), ["[GAUNTLET-TM]"])
        with self.assertRaises(ValueError):
            parse(log, "4")
        with self.assertRaises(ValueError):
            parse(log + "[GAUNTLET-START] t=44\n", "43")

    def test_qualification_requires_samples_and_deadlines(self):
        check = runner["timing_passes"]
        cyc = dict(valid="1", n=1000, hz=500, core="2", prio="0", min_us=0, p50_us=5,
                   avg_us=9, p99_us=17, p999_us=44, max_us=100)
        wcet = dict(frames=300, misses=0, iso_wcet_us=150, load_wcet_us=500, thrash_mb=8)
        hw = {"timer_hz": 1000000}
        for i in (1, 2):
            for k, v in zip(("samples", "min_ns", "avg_ns", "max_ns"), (50, 0, 100, 800)):
                hw[f"irq_c{i}_{k}"] = v
        self.assertTrue(check(cyc, wcet, hw, 100))
        self.assertFalse(check(cyc, wcet, hw, 99))
        self.assertFalse(check(cyc, wcet, {}, 100))
        self.assertFalse(check(cyc, wcet, dict(hw, irq_c2_samples=0), 100))
        self.assertFalse(check(cyc, dict(wcet, iso_wcet_us=2001), hw, 100))
        self.assertFalse(check(dict(cyc, valid="0"), wcet, hw, 100))
