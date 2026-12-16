#!/usr/bin/env python3
"""Validate one language without touching the shared catalog (safe while other languages are being written).

    scripts/l10n-validate.py <lang>

Checks both files (app/Localizations/<lang>.json and app/Packages/SuiteKit/Localizations/<lang>.json): valid JSON,
the same keys as English (missing / stale), string values only, and placeholders that match English by type and
argument order (positional %1$@ allowed). Exit 1 on any problem.
"""
import json
import pathlib
import re
import sys

APP = pathlib.Path(__file__).resolve().parent.parent
DIRS = [APP / "Localizations", APP / "Packages/SuiteKit/Localizations"]
SPEC = re.compile(r"%(?:(\d+)\$)?(lld|llu|ld|lu|d|u|@|lf|f|g|e|%)")


def flat(obj, prefix=""):
    out = {}
    for key, value in obj.items():
        full = f"{prefix}.{key}" if prefix else key
        if isinstance(value, dict):
            out.update(flat(value, full))
        else:
            out[full] = value
    return out


def types(value):
    sequential, positional = [], {}
    for index, kind in SPEC.findall(value):
        if kind == "%":
            continue
        if index:
            positional[int(index)] = kind
        else:
            sequential.append(kind)
    return [positional[i] for i in sorted(positional)] if positional else sequential


def main(lang):
    problems, total = [], 0
    for directory in DIRS:
        english = flat(json.load(open(directory / "en.json")))
        path = directory / f"{lang}.json"
        try:
            target = flat(json.load(open(path)))
        except FileNotFoundError:
            problems.append(f"{path} is missing")
            continue
        except json.JSONDecodeError as error:
            problems.append(f"{path} is not valid JSON: {error}")
            continue
        total += len(target)
        for key in sorted(set(english) - set(target)):
            problems.append(f"missing {key}")
        for key in sorted(set(target) - set(english)):
            problems.append(f"stale {key}")
        for key, value in target.items():
            if key not in english:
                continue
            if not isinstance(value, str):
                problems.append(f"{key} is not a string")
            elif types(value) != types(english[key]):
                problems.append(f"{key}: placeholders {types(value)} but English has {types(english[key])}")
    for problem in problems:
        print(problem)
    print(f"{lang}: {total} strings, {len(problems)} problems")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]) if len(sys.argv) == 2 else "usage: l10n-validate.py <lang>")
