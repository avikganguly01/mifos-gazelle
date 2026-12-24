#!/usr/bin/env python3
"""Compare Cucumber results with a baseline, by scenario name.

compare-scenarios.py --write <cucumber.json>...      print the names that pass in every file given, sorted
compare-scenarios.py <baseline.txt> <cucumber.json>  print "LOST <name>" for each baseline name that no longer
                                                     passes; exit 1 if there are any

The counts go to stderr. Exit 2 = nothing to compare: no results file, or an empty baseline.
"""

import json
import os
import sys
from collections import Counter


def stop(message):
    print(message, file=sys.stderr)
    sys.exit(2)


def passed(path):
    """The scenarios that passed, as "<feature file>: <scenario> #<n>" (the n-th of that name)."""
    if not os.path.exists(path):
        stop(f"No results: {path} doesn't exist. The suite didn't run to its end.")
    with open(path, encoding="utf-8") as f:
        features = json.load(f)
    seen, names = Counter(), set()
    for feature in features:
        for element in feature.get("elements", []):
            if element.get("type") != "scenario":
                continue
            name = f'{feature.get("uri", "").split("/")[-1]}: {element.get("name")}'
            seen[name] += 1
            steps = element.get("steps", [])
            hooks = [hook for owner in [element, *steps] for key in ("before", "after") for hook in owner.get(key, [])]
            if steps and all(ran.get("result", {}).get("status") == "passed" for ran in steps + hooks):
                names.add(f"{name} #{seen[name]}")
    return names


if len(sys.argv) < 3:
    stop(__doc__)
sys.stdout.reconfigure(encoding="utf-8", newline="\n")  # the same baseline.txt when written on Windows
if sys.argv[1] == "--write":
    for name in sorted(set.intersection(*map(passed, sys.argv[2:]))):
        print(name)
else:
    with open(sys.argv[1], encoding="utf-8") as f:
        baseline = f.read().splitlines()
    now = passed(sys.argv[2])
    lost = [name for name in baseline if name not in now]
    for name in lost:
        print("LOST", name)
    print(f"{len(baseline)} in the baseline, {len(now)} passing now, {len(lost)} lost", file=sys.stderr)
    if not baseline:
        stop(f"{sys.argv[1]} is empty, so nothing was compared. Fill it with --write.")
    sys.exit(1 if lost else 0)
