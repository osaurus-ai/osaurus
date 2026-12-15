import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent.parent


def write_report(path: Path, cases: list[dict], model_id: str = "OsaurusAI/Raptor-0.7-4B-JANG_6M") -> None:
    path.write_text(json.dumps({"modelId": model_id, "cases": cases}), encoding="utf-8")


class EvalReportScriptsTests(unittest.TestCase):
    def test_compare_overlays_and_detects_up_and_down(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            b1 = root / "b1"
            b2 = root / "b2"
            c1 = root / "c1"
            for d in (b1, b2, c1):
                d.mkdir()

            prefix = "llm-OsaurusAI-Raptor-0.7-4B-JANG_6M-"
            write_report(
                b1 / f"{prefix}AgentLoop.json",
                [
                    {"id": "a.one", "outcome": "failed", "trials": 3, "trialsPassed": 1},
                    {"id": "a.two", "outcome": "passed", "trials": 3, "trialsPassed": 3},
                    {"id": "a.skip", "outcome": "skipped"},
                ],
            )
            # Overlay overrides a.one in baseline
            write_report(
                b2 / f"{prefix}AgentLoop.json",
                [
                    {"id": "a.one", "outcome": "passed", "trials": 3, "trialsPassed": 2},
                ],
            )
            write_report(
                c1 / f"{prefix}AgentLoop.json",
                [
                    {"id": "a.one", "outcome": "passed", "trials": 3, "trialsPassed": 3},
                    {"id": "a.two", "outcome": "passed", "trials": 3, "trialsPassed": 2},
                    {"id": "a.skip", "outcome": "skipped"},
                ],
            )

            proc = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPTS_DIR / "compare.py"),
                    "--model",
                    "OsaurusAI/Raptor-0.7-4B-JANG_6M",
                    "--baseline",
                    str(b1),
                    str(b2),
                    "--current",
                    str(c1),
                    "--not-perfect",
                    "--fail-on-regression",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1)
            self.assertIn("AgentLoop: baseline 5/6  current 5/6", proc.stdout)
            self.assertIn("up   a.one: 2/3 -> 3/3 passed", proc.stdout)
            self.assertIn("DOWN a.two: 3/3 -> 2/3 passed", proc.stdout)
            self.assertIn("AgentLoop | a.two 2/3 passed", proc.stdout)

    def test_summarize_directory_with_model_filter_and_telemetry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            write_report(
                d / "llm-OsaurusAI-Raptor-0.7-4B-JANG_6M-Everyday.json",
                [
                    {
                        "id": "everyday.ok",
                        "outcome": "passed",
                        "trials": 3,
                        "trialsPassed": 3,
                        "telemetry": {"decodeTokensPerSecond": 52.0, "peakPhysFootprintMb": 6144},
                    },
                    {
                        "id": "everyday.bad",
                        "outcome": "failed",
                        "trials": 3,
                        "trialsPassed": 1,
                        "notes": ["FAIL expected 42"],
                        "telemetry": {"decodeTokensPerSecond": 48.0, "peakPhysFootprintMb": 7168},
                    },
                ],
            )
            write_report(d / "matrix.json", [])

            proc = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPTS_DIR / "summarize.py"),
                    str(d),
                    "--model",
                    "OsaurusAI/Raptor-0.7-4B-JANG_6M",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("1/2 passed, trials 4/6", proc.stdout)
            self.assertIn("med 50.0 tok/s", proc.stdout)
            self.assertIn("peak 7.00 GiB", proc.stdout)
            self.assertIn("FAILED everyday.bad (1/3)", proc.stdout)
            self.assertIn("FAIL expected 42", proc.stdout)


if __name__ == "__main__":
    unittest.main()
