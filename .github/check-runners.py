"""Fail if a workflow uses a machine that GitHub does not host, or hides which one it uses.

This catches mistakes. A pull request can change this file, so it does not stop an attacker.
"""

import pathlib
import sys

import yaml

ALLOWED = {"ubuntu-latest", "xcode-27"}

paths = sorted(pathlib.Path(sys.argv[1]).glob("*.y*ml"))
if not paths:
    sys.exit(f"No workflow found in {sys.argv[1]}")

problems = []
for path in paths:
    for name, job in yaml.safe_load(path.read_text())["jobs"].items():
        runner = job.get("runs-on")
        # A job without a runner calls a workflow that chooses one somewhere else.
        if not isinstance(runner, str) or runner not in ALLOWED:
            problems.append(f"{path.name}: job {name} uses {runner!r}")

if problems:
    sys.exit("\n".join(problems))
print("Every job runs on a machine that GitHub hosts.")
