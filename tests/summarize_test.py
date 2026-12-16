import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def load(name, relative):
    spec = importlib.util.spec_from_file_location(name, ROOT / relative)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


bench = load("bench_summarize", "bench/summarize.py")
role = load("role_summarize", "ansible/roles/bench/files/summarize.py")

APPLIED = "duckdb_cdc_applied"
BACKLOG = "duckdb_cdc_backlog_records"
BUFFERED = "duckdb_cdc_buffered_records"
COMMIT = "duckdb_cdc_applied_commit_timestamp"


def rows(spec):
    return [{"epoch": str(epoch), APPLIED: str(applied), BACKLOG: str(backlog), BUFFERED: str(buffered)}
            for epoch, applied, backlog, buffered in spec]


class CatchupTest(unittest.TestCase):
    def call(self, spec, load_end, gate_end):
        return bench.catchup_from_samples(rows(spec), load_end, gate_end, APPLIED, BACKLOG, BUFFERED)

    def test_settles_in_first_sample_after_load_end(self):
        spec = [(98.66, 100, 2049, 600), (99.66, 150, 2047, 0), (100.66, 200, 0, 0),
                (101.66, 200, 0, 0), (102.66, 200, 0, 0), (103.66, 200, 0, 0)]
        result = self.call(spec, 100.0, 103.5)
        self.assertAlmostEqual(result["catchup_upper_s"], 0.66)
        self.assertAlmostEqual(result["catchup_lower_s"], 0.0)
        self.assertAlmostEqual(result["catchup_s"], 0.33)
        self.assertAlmostEqual(result["catchup_resolution_s"], 1.0)

    def test_gate_period_does_not_leak_into_result(self):
        spec = [(99.5, 100, 0, 0), (100.5, 100, 0, 0), (101.5, 100, 0, 0), (102.5, 100, 0, 0),
                (103.5, 100, 0, 0)]
        result = self.call(spec, 100.0, 103.4)
        self.assertEqual(result["catchup_s"], 0.0)
        self.assertEqual(result["catchup_upper_s"], 0.0)

    def test_still_growing_applied_is_not_settled(self):
        spec = [(99.0, 100, 5, 0), (100.0, 110, 0, 0), (101.0, 120, 0, 0), (102.0, 120, 0, 0),
                (103.0, 120, 0, 0)]
        result = self.call(spec, 99.5, 103.0)
        self.assertAlmostEqual(result["catchup_upper_s"], 1.5)
        self.assertAlmostEqual(result["catchup_lower_s"], 0.5)

    def test_never_settled(self):
        spec = [(99.0, 100, 5, 0), (100.0, 110, 4, 0), (101.0, 120, 3, 0)]
        self.assertEqual(self.call(spec, 99.5, 101.0), {})


class CommitAgeTest(unittest.TestCase):
    def test_half_second_correction(self):
        samples = [{"epoch": str(1000 + i + 0.25), COMMIT: "1000"} for i in range(1)]
        samples += [{"epoch": "1000.75", COMMIT: "1000"}]
        stats = bench.commit_age_metrics(samples, 999.0, 1002.0)
        self.assertAlmostEqual(stats["mean"], 0.0)
        self.assertEqual(stats["resolution_s"], 1.0)

    def test_uniform_fraction_gives_zero_mean_bias(self):
        samples = [{"epoch": str(1000 + k / 100), COMMIT: "1000"} for k in range(100)]
        stats = bench.commit_age_metrics(samples, 999.0, 1002.0)
        self.assertAlmostEqual(stats["mean"], 0.0, places=1)


class RoleSummarizeTest(unittest.TestCase):
    def test_p95_nearest_rank(self):
        with tempfile.TemporaryDirectory() as tmp:
            lines = ["Q ok %d x" % value for value in range(1, 101)]
            Path(tmp, "q.1").write_text("\n".join(lines) + "\n")
            self.assertEqual(role.parse_queries(Path(tmp))["p95_ms"], 95)
            Path(tmp, "q.1").write_text("Q ok 7 x\n")
            self.assertEqual(role.parse_queries(Path(tmp))["p95_ms"], 7)

    def test_rate_uses_active_window(self):
        with tempfile.TemporaryDirectory() as tmp:
            raw = []
            for second in range(1000, 1100):
                applied = 0 if second < 1050 else min((second - 1050) * 100, 1000)
                raw.append("%d|Duckdb_cdc_applied|%d" % (second, applied))
            Path(tmp, "cdc.raw").write_text("\n".join(raw) + "\n")
            entry = role.parse_cdc(Path(tmp))["counters"]["Duckdb_cdc_applied"]
            self.assertEqual(entry["per_sec"], 100.0)
            self.assertEqual(entry["active_s"], 10)
            self.assertEqual(entry["window_s"], 99)


if __name__ == "__main__":
    unittest.main()
