import SuiteCore
import Testing

private let problem = Problem(title: "Can't connect", message: "Host unreachable")

@Test("accessors expose only the matching state")
func accessors() {
    #expect(Loadable<Int>.loaded(3).value == 3)
    #expect(Loadable<Int>.idle.value == nil)
    #expect(Loadable<Int>.failed(problem).problem == problem)
    #expect(Loadable<Int>.loaded(1).problem == nil)
    #expect(Loadable<Int>.loading(progress: nil).isLoading)
    #expect(Loadable<Int>.loading(progress: 0.5).isLoading)
    #expect(!Loadable<Int>.loaded(1).isLoading)
}

@Test(
    "map transforms the loaded value and preserves every other state",
    arguments: [
        (Loadable<Int>.idle, Loadable<String>.idle),
        (.loading(progress: 0.25), .loading(progress: 0.25)),
        (.loaded(7), .loaded("7")),
        (.failed(problem), .failed(problem)),
    ])
func mapPreservesState(input: Loadable<Int>, expected: Loadable<String>) {
    #expect(input.map(String.init) == expected)
}

@Test("unexpected() keeps an existing Problem and wraps other errors with their details")
func unexpectedWrapping() {
    struct Boom: Error, CustomStringConvertible { var description: String { "boom 42" } }
    #expect(Problem.unexpected(problem) == problem)
    let wrapped = Problem.unexpected(Boom())
    #expect(wrapped.details == "boom 42")
    #expect(!wrapped.title.isEmpty)
    #expect(wrapped.recoverySuggestion == nil)
}
