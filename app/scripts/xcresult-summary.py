#!/usr/bin/env python3
"""Print a one-line summary (plus failures) of an .xcresult bundle; exit 1 unless it passed."""
import json
import subprocess
import sys

out = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", sys.argv[1]],
                     capture_output=True, text=True)
if out.returncode != 0:
    print(f"no test results in {sys.argv[1]}: {out.stderr.strip()}")
    sys.exit(1)
d = json.loads(out.stdout)
print("{}: {}/{} passed, {} failed, {} skipped".format(
    d.get("result"), d.get("passedTests"), d.get("totalTestCount"), d.get("failedTests"), d.get("skippedTests")))
for failure in d.get("testFailures", []):
    print("  FAIL", failure.get("testName"), "—", failure.get("failureText", "")[:300])
sys.exit(0 if d.get("result") == "Passed" else 1)
