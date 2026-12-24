"""Tests for compare-scenarios.py.

Run: python3 -m unittest src/utils/test-scripts/test_compare_scenarios.py   (needs no cluster)
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "compare-scenarios.py")


class CompareScenariosTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name

    def file(self, name, text):
        path = os.path.join(self.folder, name)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        return path

    def results(self, name, *scenarios):
        elements = [{"type": "background", "name": "", "steps": [{"result": {"status": "passed"}}]}]
        for scenario, statuses, *hooks in scenarios:
            steps = [{"result": {"status": s}} for s in statuses]
            elements.append({"type": "scenario", "name": scenario, "steps": steps, **(hooks[0] if hooks else {})})
        return self.file(name, json.dumps([{"uri": "file:src/test/x.feature", "elements": elements}]))

    def run_script(self, *args):
        done = subprocess.run([sys.executable, SCRIPT, *args], capture_output=True, encoding="utf-8")
        return done.returncode, done.stdout.splitlines()

    def test_a_scenario_passes_only_if_every_step_passed(self):
        run = self.results("run.json", ("A", ["passed", "passed"]), ("B", ["passed", "skipped"]))
        self.assertEqual(self.run_script("--write", run), (0, ["x.feature: A #1"]))

    def test_a_failed_hook_fails_the_scenario(self):
        passed, failed = [{"result": {"status": "passed"}}], [{"result": {"status": "failed"}}]
        run = self.results("run.json", ("A", ["passed"], {"before": passed, "after": passed}),
                           ("B", ["passed"], {"after": failed}),
                           ("C", [], {"steps": [{"result": {"status": "passed"}, "after": failed}]}))
        self.assertEqual(self.run_script("--write", run), (0, ["x.feature: A #1"]))

    def test_the_name_is_feature_file_plus_scenario_plus_position(self):
        run = self.results("run.json", ("Name", ["failed"]), ("Name", ["passed"]))
        self.assertEqual(self.run_script("--write", run), (0, ["x.feature: Name #2"]))

    def test_write_keeps_only_what_passed_in_every_file(self):
        first = self.results("1.json", ("A", ["passed"]), ("B", ["passed"]))
        second = self.results("2.json", ("A", ["passed"]), ("B", ["failed"]))
        self.assertEqual(self.run_script("--write", first, second), (0, ["x.feature: A #1"]))

    def test_a_lost_scenario_fails_the_run(self):
        baseline = self.file("baseline.txt", "x.feature: A #1\nx.feature: B #1\nx.feature: C #1\n")
        run = self.results("run.json", ("A", ["passed"]), ("B", ["passed", "failed"]))
        self.assertEqual(self.run_script(baseline, run), (1, ["LOST x.feature: B #1", "LOST x.feature: C #1"]))

    def test_a_new_pass_is_fine(self):
        baseline = self.file("baseline.txt", "x.feature: A #1\n")
        run = self.results("run.json", ("A", ["passed"]), ("New", ["passed"]))
        self.assertEqual(self.run_script(baseline, run), (0, []))

    def test_nothing_to_compare_is_not_a_pass(self):
        empty, baseline = self.file("empty.txt", ""), self.file("baseline.txt", "x.feature: A #1\n")
        run = self.results("run.json", ("A", ["passed"]))
        self.assertEqual(self.run_script(empty, run), (2, []))
        self.assertEqual(self.run_script(baseline, os.path.join(self.folder, "missing.json")), (2, []))


if __name__ == "__main__":
    unittest.main()
