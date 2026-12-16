"""Tests for coverage-check.py: the gate must fail closed (QA findings INFRA-02 and INFRA-03, 2026-09-30).

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import contextlib
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "coverage-check.py"
ROOT = SCRIPT.parent.parent
REAL_FILE = ROOT / "Packages/SuiteKit/Sources/SuiteCore/Loadable.swift"

spec = importlib.util.spec_from_file_location("coverage_check", SCRIPT)
coverage_check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(coverage_check)


def run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True, cwd=ROOT)


def lcov(directory: str, body: str) -> str:
    path = Path(directory) / "input.lcov"
    path.write_text(body)
    return str(path)


class GateFailsClosed(unittest.TestCase):
    def test_empty_report_fails_instead_of_passing_as_100_percent(self):
        with tempfile.TemporaryDirectory() as directory:
            result = run("--universe", "none", "--lcov", lcov(directory, "TN:\nend_of_record\n"))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("no measured lines", result.stdout)

    def test_a_requested_input_that_is_missing_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            present = lcov(directory, f"SF:{REAL_FILE}\nDA:1,1\nend_of_record\n")
            result = run("--lcov", str(Path(directory) / "missing.lcov"), "--lcov", present)
        self.assertEqual(result.returncode, 2)
        self.assertIn("coverage input not found", result.stderr)

    def test_one_covered_line_cannot_stand_for_the_whole_source_tree(self):
        with tempfile.TemporaryDirectory() as directory:
            result = run("--universe", "packages", "--lcov", lcov(directory, f"SF:{REAL_FILE}\nDA:1,1\nend_of_record\n"))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("no coverage data (not built into any measured test)", result.stdout)

    def test_a_fully_covered_report_passes_when_not_reconciled(self):
        with tempfile.TemporaryDirectory() as directory:
            result = run("--universe", "none", "--lcov", lcov(directory, f"SF:{REAL_FILE}\nDA:1,1\nDA:2,1\nend_of_record\n"))
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_an_unknown_universe_is_a_usage_error(self):
        self.assertEqual(run("--universe", "some", "--lcov", "x.lcov").returncode, 2)


class MainReadsItsArguments(unittest.TestCase):
    """main(argv) decides from argv alone, whatever the process was started with (latest-commit review)."""

    def gate(self, *argv: str) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as directory:
            report = Path(directory) / "report.json"
            files = [{"path": str(REAL_FILE), "coveredLines": 10, "executableLines": 10}]
            report.write_text(json.dumps({"targets": [{"name": "SuiteCoreTests", "files": files}]}))
            saved, sys.argv = sys.argv, ["runner"]
            output = io.StringIO()
            try:
                with contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
                    code = coverage_check.main([a.replace("REPORT", str(report)) for a in argv])
            finally:
                sys.argv = saved
        return code, output.getvalue()

    def test_an_explicit_universe_reconciles_a_json_report(self):
        code, output = self.gate("--universe", "all", "--json", "REPORT")
        self.assertEqual(code, 1, output)
        self.assertIn("no coverage data (not built into any measured test)", output)

    def test_a_json_report_alone_is_not_reconciled(self):
        code, output = self.gate("--json", "REPORT")
        self.assertEqual(code, 0, output)

    def test_json_without_a_report_is_a_usage_error(self):
        self.assertEqual(self.gate("--json")[0], 2)


class ExecutableCode(unittest.TestCase):
    """has_executable_code matches what `swiftc -profile-coverage-mapping` measures (checked case by case)."""

    def check(self, source: str) -> bool:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "Sample.swift"
            path.write_text(source)
            return coverage_check.has_executable_code(path)

    def assertCode(self, *sources: str) -> None:
        for source in sources:
            self.assertTrue(self.check(source), source)

    def assertNoCode(self, *sources: str) -> None:
        for source in sources:
            self.assertFalse(self.check(source), source)

    def test_declarations_alone_have_nothing_to_measure(self):
        self.assertNoCode(
            "public enum Namespace {}\n",
            'enum Constants {\n    static let name = "bison"\n}\n',
            'enum Prelude {\n    static let source = #"""\nfunction get(a) { return set(a) }\n"""#\n}\n',
            "// func commented() {}\npublic protocol P {\n    var x: Int { get }\n    var y: Int { get set }\n}\n",
        )

    def test_functions_initializers_and_computed_properties_are_code(self):
        self.assertCode(
            "func run() {}\n",
            "struct S { init(x: Int) {} }\n",
            "struct S { var total: Int { 1 + 1 } }\n",
            "class C { deinit {} }\n",
            "struct S {\n    var a: Int = 0 { didSet { print(a) } }\n}\n",
            "extension Array {\n    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }\n}\n",
        )

    def test_closures_in_property_initializers_are_code(self):
        self.assertCode(
            "enum ExampleTools {\n    static let list: Tool.Body = { (invocation) throws(ToolFailure) in\n"
            "        let found = try await invocation.app.dashboards()\n"
            '        guard !found.isEmpty else { return .object(["dashboards": .array([])]) }\n'
            '        return .object(["count": .int(Int64(found.count))])\n    }\n}\n',
            'enum Formats {\n    static let f: DateFormatter = {\n        let formatter = DateFormatter()\n'
            '        formatter.dateFormat = "yyyy-MM-dd"\n        return formatter\n    }()\n}\n',
            "let normalize: @Sendable (String) -> String = { value in\n"
            "    value.trimmingCharacters(in: .whitespaces).lowercased()\n}\n",
            'enum Names {\n    static let upper = ["a", "b"].map { $0.uppercased() }\n}\n',
        )

    def test_lazy_and_instance_property_initializers_are_code(self):
        self.assertCode(
            "final class Holder {\n    lazy var x = compute()\n}\n",
            "final class Item {\n    private(set) lazy var more = Item(path: path, isShowMore: true)\n}\n",
            "public struct Box {\n    public var items: [String] = []\n}\n",
            'struct Name {\n    let value = "x"\n}\n',
            "final class Model {\n    private(set) var count = 0\n}\n",
            "actor Store {\n    var cache: [String: Int]? = nil\n}\n",
            "struct Outer {\n    enum Inner { case a }\n    var x = 1\n}\n",
        )

    def test_plain_static_and_global_initializers_are_not_code(self):
        self.assertNoCode(
            "enum Style {\n    static let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)\n}\n",
            'let greeting = String(repeating: "a", count: 3)\n',
            "struct Point { let x: Int }\nenum Origin {\n    static let zero = Point(x: 0)\n}\n",
            "enum Outer {\n    static let x = 1\n    enum Inner {}\n}\n",
            "struct Point: Codable, Hashable {\n    var x: Int\n    var y: Int\n}\n",
            "enum Tier: Int, CaseIterable {\n    case free = 1, pro\n}\n",
            "enum Limits {\n    static let pick = 1 > 0 ? 1 : 2\n    static let sorter = Sorter<Int>()\n}\n",
        )

    def test_closures_the_compiler_makes_in_static_initializers_are_code(self):
        self.assertCode(
            'enum Defaults {\n    static let port = Int("27017") ?? 27017\n}\n',
            "enum Flags {\n    static let both = true && false\n}\n",
            'enum Lengths {\n    static let all = ["a"].map(\\.count)\n}\n',
            'enum Numbers {\n    static let parsed = ["1"].compactMap(Int.init)\n}\n',
            "enum Labels {\n    static let all = [1].map(String.init(describing:))\n}\n",
            "let ordered = [3, 1].sorted(by: <)\n",
            "let total = [1, 2].reduce(0, +)\n",
        )

    def test_requirements_and_lookalikes_are_not_code(self):
        self.assertNoCode(
            "public protocol SleepClient: Sendable { func sleep(for d: Duration) async throws }\n",
            "public protocol Makeable {\n    init(seed: Int)\n}\n",
            "public protocol Indexed {\n    subscript(index: Int) -> Int { get }\n}\n",
            "public protocol Remote {\n    var x: Int { get async throws }\n    var y: Int { mutating get nonmutating set }\n}\n",
            "enum Verb { case get, set }\n",
            'enum Names {\n    static let name = #"name "func" here"#\n}\n',
            "enum Patterns {\n    nonisolated(unsafe) static let function = /func\\s+(\\w+) { }/\n"
            "    nonisolated(unsafe) static let other = #/init { }/#\n}\n",
            "public struct Box: Sendable {\n    public private(set) var count: Int\n}\n",
            "public protocol Store: Sendable {\n    func load() async throws -> [String]\n"
            "    func save(_ items: [String]) async throws\n}\n",
            "/* func a() { /* nested */ }\n   func b() {} */\nenum E {}\n",
            'enum Help {\n    static let text = "use { braces } and \\(1) func"\n    static let more = """\n    { init() {} }\n    """\n}\n',
            '@available(macOS 15, *)\nenum Gated {\n    @available(*, deprecated, message: "x")\n    static let old = 1\n}\n',
        )

    def test_the_known_cases_from_real_sources(self):
        # Shapes of real files the old keyword match got wrong in both directions.
        self.assertCode(
            "import Foundation\nenum Extract2 {\n    private static let encoder: JSONEncoder = {\n"
            "        let encoder = JSONEncoder()\n        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]\n"
            "        return encoder\n    }()\n\n"
            "    private static let dateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)\n}\n",
        )
        self.assertNoCode(
            "import Foundation\n\n/// Docs mention func, init { } and get set.\npublic protocol Clock2: Sendable {\n"
            "    associatedtype Instant\n    var now: Instant { get }\n    func sleep(until deadline: Instant) async throws\n}\n",
        )


if __name__ == "__main__":
    unittest.main()
