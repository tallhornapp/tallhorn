import Foundation

/// `/usr/bin/nc`, standing in for any other process on this Mac: it connects to `127.0.0.1:port`, sends `input`, and
/// prints whatever comes back until the connection closes (or nothing has come for 5 s, if it never does).
struct Netcat {
    /// What it printed, and its exit status: 0 once it connected, 1 if it couldn't.
    struct Result: Equatable {
        var printed: String
        var status: Int32
    }

    private let process: Process
    private let output: FileHandle
    private let exited: AsyncStream<Int32>

    init(port: Int, sending input: String) throws {
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        process.arguments = ["-w", "5", "127.0.0.1", String(port)]
        // The input waits in the pipe before nc starts: written later, to an nc already disconnected and gone, it
        // would raise SIGPIPE and end the whole test run.
        let stdin = Pipe()
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        output = stdout.fileHandleForReading
        let (exited, exit) = AsyncStream<Int32>.makeStream()
        self.exited = exited
        process.terminationHandler = { process in
            exit.yield(process.terminationStatus)
            exit.finish()
        }
        try process.run()
    }

    /// Waits until it has exited.
    func result() async -> Result {
        var status: Int32 = -1
        for await code in exited { status = code }
        return Result(printed: String(decoding: output.readDataToEndOfFile(), as: UTF8.self), status: status)
    }
}
