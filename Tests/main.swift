import Foundation

// Headless test entry point. Compiled together with Sources/ (except AppMain.swift).
// Usage: .build/parsecresync-tests   (exit 0 = all pass)

setvbuf(stdout, nil, _IONBF, 0)   // line-by-line output even when piped

var testChecks = 0
var testFailures = 0
private var currentTest = ""

func check(_ condition: Bool, _ message: String, file: StaticString = #file, line: Int = #line) {
    testChecks += 1
    if !condition {
        testFailures += 1
        let name = String(describing: file).split(separator: "/").last.map(String.init) ?? "?"
        print("  FAIL [\(currentTest)] \(message) (\(name):\(line))")
    }
}

func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: StaticString = #file, line: Int = #line) {
    check(actual == expected, "\(message): expected \(expected), got \(actual)", file: file, line: line)
}

func checkTuple2(_ actual: (Int, Int), _ expected: (Int, Int), _ message: String, file: StaticString = #file, line: Int = #line) {
    check(actual.0 == expected.0 && actual.1 == expected.1, "\(message): expected \(expected), got \(actual)", file: file, line: line)
}

func checkTuple3(_ actual: (Int, Int, Int), _ expected: (Int, Int, Int), _ message: String, file: StaticString = #file, line: Int = #line) {
    check(actual.0 == expected.0 && actual.1 == expected.1 && actual.2 == expected.2, "\(message): expected \(expected), got \(actual)", file: file, line: line)
}

func runTest(_ name: String, _ body: () -> Void) {
    currentTest = name
    let before = testFailures
    body()
    if testFailures == before { print("  ok   \(name)") }
}

func fixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("fixtures").appendingPathComponent(name)
}

let fixtureListText = (try? String(contentsOf: fixtureURL("displayplacer-list.txt"), encoding: .utf8)) ?? ""

print("ParsecResync headless tests")
print("--- parser ---")
logParserTests()
memoryJSONTests()
configTests()
configReloaderTests()
resignerTests()
listParserTests()
scannerTests()
parsecdPIDTests()
stateStoreTests()
print("--- policy ---")
policyTests(fixtureList: fixtureListText)
print("--- state machine ---")
stateMachineTests(fixtureList: fixtureListText)

print("")
print("\(testChecks - testFailures)/\(testChecks) checks passed, \(testFailures) failure(s).")
exit(testFailures == 0 ? 0 : 1)