import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import SuiteCore

/// Turns batches of documents into export-file text. EJSON always comes from libbson (`EJSONText`), so Int64,
/// Decimal128, dates and every other type are written exactly.
nonisolated struct ExportEncoder: Sendable {
    let format: ExportFormat
    let canonical: Bool
    let csv: CSVFlattener
    private(set) var documentCount = 0

    init(options: ExportOptions) {
        format = options.format
        canonical = options.ejsonMode == .canonical
        csv = CSVFlattener(
            columns: options.csvColumns, includesHeader: options.csvIncludesHeader,
            defusesFormulas: options.csvDefusesFormulas,
            renderJSON: { EJSONText.string($0) })
    }

    /// Text before the first document.
    var prologue: String {
        switch format {
        case .jsonArray: "["
        case .ndjson: ""
        case .csv: csv.header
        }
    }

    /// Text after the last document. An empty JSON array is `[]`.
    var epilogue: String {
        format == .jsonArray ? (documentCount == 0 ? "]" : "\n]") : ""
    }

    mutating func encode(_ documents: [BSONDocument]) -> String {
        var output = ""
        switch format {
        case .jsonArray:
            for document in documents {
                output += documentCount == 0 ? "\n" : ",\n"
                output += EJSONText.string(document, canonical: canonical)
                documentCount += 1
            }
        case .ndjson:
            for document in documents {
                output += EJSONText.string(document, canonical: canonical)
                output += "\n"
            }
            documentCount += documents.count
        case .csv:
            output = csv.rows(documents)
            documentCount += documents.count
        }
        return output
    }
}

/// Writes one export file on a thread of its own, so neither the main actor nor the cooperative pool ever
/// blocks on disk. Output goes to a temporary file that replaces the destination only on `commit()`, so the
/// destination never holds a partial export (and an existing file survives a failed or cancelled one).
///
/// The temporary file lives in the system's item-replacement directory for the destination's volume (what
/// `NSDocument` uses: a sandboxed app may write there, and it's on the same volume, so the final move is an
/// atomic rename). When that isn't available it falls back to a hidden file next to the destination.
actor ExportFileWriter {
    private let executor = ThreadExecutor(name: "app.tallhorn.export-writer")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    let destination: URL
    private let explicitTemporaryDirectory: URL?
    private var encoder: ExportEncoder
    private var handle: FileHandle?
    private var buffer = Data()
    /// The directory created for this export by the system, removed when done.
    private var replacementDirectory: URL?
    private(set) var temporaryURL: URL?
    private(set) var bytesWritten: Int64 = 0

    /// Bytes collected before each write to disk.
    static let bufferSize = 1 << 20

    init(destination: URL, options: ExportOptions, temporaryDirectory: URL? = nil) {
        self.destination = destination
        self.explicitTemporaryDirectory = temporaryDirectory
        self.encoder = ExportEncoder(options: options)
    }

    /// Creates the temporary file and writes the format's prologue (e.g. the CSV header).
    func open() throws(Problem) {
        let fileManager = FileManager.default
        let name = ".\(destination.lastPathComponent).\(UUID().uuidString).tallhorn-export"
        let directory: URL
        if let explicitTemporaryDirectory {
            directory = explicitTemporaryDirectory
        } else if let replacement = try? fileManager.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        {
            replacementDirectory = replacement
            directory = replacement
        } else {
            directory = destination.deletingLastPathComponent()
        }
        let url = directory.appendingPathComponent(name)
        guard fileManager.createFile(atPath: url.path, contents: nil) else {
            removeReplacementDirectory()
            throw problem(details: "Couldn't create \(url.path)")
        }
        temporaryURL = url
        do {
            handle = try FileHandle(forWritingTo: url)
        } catch {
            abort()
            throw problem(details: String(describing: error))
        }
        try append(encoder.prologue)
    }

    /// Encodes and buffers a batch; returns the total bytes produced so far.
    @discardableResult
    func write(_ documents: [BSONDocument]) throws(Problem) -> Int64 {
        try append(encoder.encode(documents))
        return bytesWritten
    }

    /// Finishes the file and moves it over the destination. Returns the file size.
    func commit() throws(Problem) -> Int64 {
        do {
            try append(encoder.epilogue)
            try flush()
            try handle?.synchronize()
            try handle?.close()
            handle = nil
            guard let temporaryURL else { throw problem(details: "The export wasn't opened") }
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: temporaryURL)
            } else {
                try fileManager.moveItem(at: temporaryURL, to: destination)
            }
            self.temporaryURL = nil
            removeReplacementDirectory()
            return bytesWritten
        } catch {
            abort()
            throw error as? Problem ?? problem(details: String(describing: error))
        }
    }

    /// Closes and deletes the temporary file. Safe to call more than once.
    func abort() {
        try? handle?.close()
        handle = nil
        buffer.removeAll()
        if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
        temporaryURL = nil
        removeReplacementDirectory()
    }

    private func append(_ text: String) throws(Problem) {
        buffer.append(contentsOf: text.utf8)
        bytesWritten += Int64(text.utf8.count)
        if buffer.count >= Self.bufferSize { try flush() }
    }

    private func flush() throws(Problem) {
        guard !buffer.isEmpty, let handle else { return }
        do {
            try handle.write(contentsOf: buffer)
        } catch {
            throw problem(details: String(describing: error))
        }
        buffer.removeAll(keepingCapacity: true)
    }

    private func removeReplacementDirectory() {
        if let replacementDirectory { try? FileManager.default.removeItem(at: replacementDirectory) }
        replacementDirectory = nil
    }

    private func problem(details: String) -> Problem {
        Problem(
            title: String(
                localized: "exportFileWriter.cantSave", defaultValue: "Can't save “\(destination.lastPathComponent)”"),
            message: String(
                localized: "exportFileWriter.bisonCouldntWriteThe",
                defaultValue: "Tallhorn couldn't write the export file."),
            recoverySuggestion: String(
                localized:
                    "exportFileWriter.checkThatTheFolder",
                defaultValue:
                    "Check that the folder still exists, that you can write to it, and that the disk has free space."),
            details: details)
    }
}
