import BSONCore
import Foundation

/// One aggregation stage as typed in the pipeline builder (AGG-01): its operator, its value as shell text, and
/// whether it takes part in runs and previews.
public struct PipelineStage: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    /// The stage operator, e.g. `$match`.
    public var `operator`: String
    /// The stage's value exactly as typed (shell syntax), e.g. `{ status: "paid" }` or `20`.
    public var body: String
    public var isEnabled: Bool

    public init(id: UUID = UUID(), operator: String, body: String = "", isEnabled: Bool = true) {
        self.id = id
        self.operator = `operator`
        self.body = body
        self.isEnabled = isEnabled
    }

    /// A new stage whose body is the operator's template (an empty document for unknown operators).
    public static func template(_ operator: String) -> PipelineStage {
        PipelineStage(operator: `operator`, body: StageOperator.named(`operator`)?.template ?? "{}")
    }

    /// `$out` or `$merge`.
    public var isWriteStage: Bool { StageOperator.writeStageNames.contains(`operator`) }
}

/// Why one stage doesn't compile, with the UTF-16 range of its body to underline.
public struct PipelineStageError: Error, Hashable, Sendable {
    public var stageID: UUID
    public var message: String
    /// UTF-16 range in the stage's body; empty when the operator itself is at fault.
    public var range: Range<Int>

    public init(stageID: UUID, message: String, range: Range<Int>) {
        self.stageID = stageID
        self.message = message
        self.range = range
    }
}

/// Every stage error from one compile.
public struct PipelineCompileFailure: Error, Hashable, Sendable {
    public var errors: [PipelineStageError]

    public init(errors: [PipelineStageError]) {
        self.errors = errors
    }
}

/// Why raw pipeline text doesn't parse (AGG-07), with the UTF-16 range in the raw text.
public struct PipelineParseError: Error, Hashable, Sendable {
    public var message: String
    public var range: Range<Int>

    public init(message: String, range: Range<Int>) {
        self.message = message
        self.range = range
    }
}

/// The aggregation pipeline builder's text (AGG-01, AGG-07): an ordered list of stages, exactly as typed.
///
/// **Raw mode.** `rawText` renders the whole pipeline as one shell array, one stage per element, and
/// `init(rawText:)` parses it back. Disabled stages are kept as `// `-commented elements, so raw ⇄ stages
/// round-trips every stage, its enabled flag, and its body text byte for byte (comments included):
///
/// ```
/// [
///   { $match: { status: "paid" } },
///   // { $limit: 5 },
///   { $group: {
///     _id: "$customer"
///   } }
/// ]
/// ```
///
/// Parsing rules: the text must be a shell array whose elements are documents with exactly one `$`-key.
/// A run of comments between elements that itself parses as such stage documents (after removing the `//`)
/// becomes disabled stages, so commenting a stage out in raw mode disables it. A disabled stage whose body
/// doesn't parse survives the round trip when its draft's stages are passed to `init(rawText:parser:restoring:)`.
/// Any other comment between elements is prose and isn't kept; comments inside a stage's value are part of its
/// body and are kept.
/// Stage bodies keep their text; continuation lines lose the element's own indentation (the 2 spaces
/// `rawText` adds), so a body's formatting survives any number of round trips.
public struct PipelineDraft: Hashable, Sendable, Codable {
    public var stages: [PipelineStage]

    public init(stages: [PipelineStage] = []) {
        self.stages = stages
    }

    /// Parses raw pipeline text (a shell/JSON array of `{ $stage: … }` documents, disabled stages commented out).
    ///
    /// - Parameter restoring: the disabled stages of the draft whose `rawText` the text started from. Their
    ///   comments, as long as they're unchanged, come back as those stages even when the body doesn't parse yet
    ///   (half-typed when it was disabled), instead of being dropped as prose.
    public init(rawText: String, parser: ShellParser = ShellParser(), restoring: [PipelineStage] = [])
        throws(PipelineParseError)
    {
        self.stages = try RawPipelineParser.parse(rawText, parser: parser, restoring: restoring)
    }

    /// The comments in `rawText` that are no stage (a note, half a stage): stages can't keep them, so switching
    /// from the text drops them. UTF-16 ranges in text order; empty when the text doesn't parse.
    public static func droppedComments(
        in rawText: String, parser: ShellParser = ShellParser(), restoring: [PipelineStage] = []
    ) -> [Range<Int>] {
        var dropped: [Range<Int>] = []
        _ = try? RawPipelineParser.parse(rawText, parser: parser, restoring: restoring, dropped: &dropped)
        return dropped.sorted { $0.lowerBound < $1.lowerBound }
    }

    public var enabledStages: [PipelineStage] { stages.filter(\.isEnabled) }

    public func index(of id: UUID) -> Int? { stages.firstIndex { $0.id == id } }

    public subscript(id: UUID) -> PipelineStage? {
        index(of: id).map { stages[$0] }
    }

    // MARK: Editing (AGG-01)

    /// Inserts `stage` after `after` (at the end when nil or unknown), keeping `$out` and `$merge` last, where they work (QA
    /// F-M8-4: a new `$out` landed before `$sort`): a write stage always goes at the end, and a stage added after the
    /// final write stage goes before it.
    public mutating func insert(_ stage: PipelineStage, after: UUID? = nil) {
        var position = after.flatMap { index(of: $0) }.map { $0 + 1 } ?? stages.count
        if StageOperator.writeStageNames.contains(stage.operator) {
            position = stages.count
        } else if let write = stages.lastIndex(where: { $0.isEnabled && $0.isWriteStage }), position > write {
            position = write
        }
        stages.insert(stage, at: position)
    }

    public mutating func remove(_ id: UUID) {
        stages.removeAll { $0.id == id }
    }

    /// Moves the stages at `offsets` so they land before the element that was at `destination` (the
    /// `List.onMove` convention: `destination` counts positions in the array before the move).
    public mutating func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let valid = offsets.filter { stages.indices.contains($0) }
        guard !valid.isEmpty else { return }
        let moving = valid.map { stages[$0] }
        let before = valid.filter { $0 < destination }.count
        for index in valid.reversed() { stages.remove(at: index) }
        let target = min(max(destination - before, 0), stages.count)
        stages.insert(contentsOf: moving, at: target)
    }

    public mutating func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = index(of: id) else { return }
        stages[index].isEnabled = enabled
    }

    public mutating func setBody(_ body: String, for id: UUID) {
        guard let index = index(of: id) else { return }
        stages[index].body = body
    }

    /// Changes a stage's operator. A body that is empty or still the old operator's template becomes the new
    /// operator's template; anything the user typed is kept.
    public mutating func setOperator(_ newOperator: String, for id: UUID) {
        guard let index = index(of: id) else { return }
        let old = stages[index]
        let oldTemplate = StageOperator.named(old.operator)?.template
        let trimmed = old.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || old.body == oldTemplate {
            stages[index].body = StageOperator.named(newOperator)?.template ?? old.body
        }
        stages[index].operator = newOperator
    }

    // MARK: Compiling

    /// One stage as a `{ $operator: value }` document.
    public static func compile(_ stage: PipelineStage, parser: ShellParser = ShellParser())
        -> Result<BSONDocument, PipelineStageError>
    {
        guard StageOperator.isValidName(stage.operator) else {
            return .failure(
                PipelineStageError(
                    stageID: stage.id,
                    message: String(
                        localized: "pipelineDraft.chooseAStageOperator",
                        defaultValue: "Choose a stage operator such as $match."), range: 0..<0))
        }
        let body = stage.body
        let length = body.utf16.count
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(
                PipelineStageError(
                    stageID: stage.id,
                    message: String(
                        localized: "pipelineDraft.enterAValueFor", defaultValue: "Enter a value for \(stage.operator)."),
                    range: 0..<length))
        }
        let value: BSONValue
        do throws(ShellParseError) {
            value = try parser.parseValue(body)
        } catch {
            return .failure(PipelineStageError(stageID: stage.id, message: error.message, range: error.range))
        }
        // Keys that pass `isValidName` are always valid BSON keys.
        let document = (try? BSONDocument([(stage.operator, value)])) ?? BSONDocument()
        return .success(document)
    }

    /// The enabled stages as a pipeline, or every enabled stage's error at once.
    public func compile(parser: ShellParser = ShellParser()) -> Result<[BSONDocument], PipelineCompileFailure> {
        var pipeline: [BSONDocument] = []
        var errors: [PipelineStageError] = []
        for stage in stages where stage.isEnabled {
            switch Self.compile(stage, parser: parser) {
            case .success(let document): pipeline.append(document)
            case .failure(let error): errors.append(error)
            }
        }
        errors += writeStageOrderErrors()
        return errors.isEmpty ? .success(pipeline) : .failure(PipelineCompileFailure(errors: errors))
    }

    /// Errors of every stage, enabled or not (so a disabled stage can be fixed before it's turned back on).
    public func errors(parser: ShellParser = ShellParser()) -> [PipelineStageError] {
        stages.compactMap { stage in
            if case .failure(let error) = Self.compile(stage, parser: parser) { return error }
            return nil
        } + writeStageOrderErrors()
    }

    /// `$out` and `$merge` work only as the last stage: one anywhere else is an error before anything asks to run it.
    func writeStageOrderErrors() -> [PipelineStageError] {
        let enabled = enabledStages
        return enabled.dropLast().filter(\.isWriteStage).map { stage in
            let name = stage.operator
            return PipelineStageError(
                stageID: stage.id,
                message: String(
                    localized: "pipelineDraft.writeStageNotLast",
                    defaultValue: "\(name) works only as the last stage: move it to the end."),
                range: 0..<0)
        }
    }

    // MARK: Raw text (AGG-07)

    /// The whole pipeline as one shell array; disabled stages are `// `-commented. See the type's documentation.
    public var rawText: String {
        guard !stages.isEmpty else { return "[]" }
        var lines = ["["]
        for (offset, stage) in stages.enumerated() {
            let isLast = offset == stages.count - 1
            let element = Self.render(stage) + (isLast ? "" : ",")
            let elementLines = element.components(separatedBy: "\n")
            if stage.isEnabled {
                lines += elementLines
            } else {
                // Keep the 2-space indentation in front of `//` so parsing can restore it from the column.
                lines += elementLines.map { $0.hasPrefix(Self.indent) ? "  // " + $0.dropFirst(2) : "  //" }
            }
        }
        lines.append("]")
        return lines.joined(separator: "\n")
    }

    static let indent = "  "

    /// `  { $op: body }` with the body's continuation lines indented by two spaces.
    static func render(_ stage: PipelineStage) -> String {
        let key = StageOperator.isValidName(stage.operator) ? stage.operator : ShellSyntax.quoted(stage.operator)
        let bodyLines = stage.body.components(separatedBy: "\n")
        let body = bodyLines.enumerated().map { offset, line in
            offset == 0 || line.isEmpty ? line : indent + line
        }.joined(separator: "\n")
        // A trailing `// comment` would swallow the closing brace, so it goes on its own line.
        let endsWithLineComment = ShellLexer.tokens(in: stage.body).last.map { token in
            token.kind == .comment && stage.body.utf16Slice(token.range).hasPrefix("//")
        }
        let close = endsWithLineComment == true ? "\n" + indent + "}" : " }"
        return indent + "{ " + key + ": " + body + close
    }
}

/// The known stage operators, with a one-line description and a template body for the operator picker
/// (AGG-01, AGG-05).
public struct StageOperator: Hashable, Sendable, Identifiable {
    public var name: String
    public var summary: String
    /// The initial body, in shell syntax.
    public var template: String
    /// Only on MongoDB Atlas (Atlas Search).
    public var isAtlasOnly: Bool
    public var id: String { name }

    public init(name: String, summary: String, template: String, isAtlasOnly: Bool = false) {
        self.name = name
        self.summary = summary
        self.template = template
        self.isAtlasOnly = isAtlasOnly
    }

    /// Writes its results to a collection (`$out`, `$merge`); never runs in previews (AGG-03).
    public var isWriteStage: Bool { Self.writeStageNames.contains(name) }
    /// Must be the first stage of a pipeline.
    public var mustBeFirst: Bool { PipelinePreview.sourceStages.contains(name) }

    public static let writeStageNames: Set<String> = ["$out", "$merge"]

    public static func named(_ name: String) -> StageOperator? {
        all.first { $0.name == name }
    }

    /// `$` followed by letters, digits or `_` (what every server stage name looks like).
    public static func isValidName(_ name: String) -> Bool {
        guard name.count > 1, name.hasPrefix("$") else { return false }
        return name.dropFirst().allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    public static let all: [StageOperator] = [
        StageOperator(
            name: "$match",
            summary: String(
                localized: "pipelineDraft.keepsTheDocumentsThat",
                defaultValue: "Keeps the documents that match a filter."),
            template: "{ }"),
        StageOperator(
            name: "$project",
            summary: String(
                localized: "pipelineDraft.includesExcludesOrComputes",
                defaultValue: "Includes, excludes or computes fields."),
            template: "{ _id: 1 }"),
        StageOperator(
            name: "$addFields",
            summary: String(
                localized: "pipelineDraft.addsComputedFieldsTo", defaultValue: "Adds computed fields to each document."),
            template: "{ newField: \"$field\" }"),
        StageOperator(
            name: "$set",
            summary: String(
                localized: "pipelineDraft.addsOrReplacesFields",
                defaultValue: "Adds or replaces fields (alias of $addFields)."),
            template: "{ newField: \"$field\" }"),
        StageOperator(
            name: "$unset",
            summary: String(
                localized: "pipelineDraft.removesFieldsFromEach", defaultValue: "Removes fields from each document."),
            template: "[\"field\"]"),
        StageOperator(
            name: "$group",
            summary: String(
                localized: "pipelineDraft.groupsDocumentsByA",
                defaultValue: "Groups documents by a key and computes accumulators."),
            template: "{\n  _id: \"$field\",\n  count: { $sum: 1 }\n}"),
        StageOperator(
            name: "$sort",
            summary: String(
                localized: "pipelineDraft.sortsDocumentsByOne", defaultValue: "Sorts documents by one or more fields."),
            template: "{ _id: 1 }"),
        StageOperator(
            name: "$limit",
            summary: String(
                localized: "pipelineDraft.passesOnlyTheFirst", defaultValue: "Passes only the first N documents."),
            template: "10"),
        StageOperator(
            name: "$skip",
            summary: String(localized: "pipelineDraft.skipsTheFirstN", defaultValue: "Skips the first N documents."),
            template: "10"),
        StageOperator(
            name: "$lookup",
            summary: String(
                localized: "pipelineDraft.joinsDocumentsFromAnother",
                defaultValue: "Joins documents from another collection."),
            template:
                "{\n  from: \"collection\",\n  localField: \"field\",\n  foreignField: \"_id\",\n  as: \"joined\"\n}"),
        StageOperator(
            name: "$unwind",
            summary: String(
                localized: "pipelineDraft.outputsOneDocumentPer",
                defaultValue: "Outputs one document per array element."),
            template: "{ path: \"$field\", preserveNullAndEmptyArrays: false }"),
        StageOperator(
            name: "$count",
            summary: String(
                localized: "pipelineDraft.outputsTheNumberOf", defaultValue: "Outputs the number of documents."),
            template: "\"count\""),
        StageOperator(
            name: "$facet",
            summary: String(
                localized: "pipelineDraft.runsSeveralSubPipelines",
                defaultValue: "Runs several sub-pipelines on the same input."),
            template: "{\n  output: [{ $limit: 10 }]\n}"),
        StageOperator(
            name: "$bucket",
            summary: String(
                localized: "pipelineDraft.groupsDocumentsIntoRanges",
                defaultValue: "Groups documents into ranges you define."),
            template: "{\n  groupBy: \"$field\",\n  boundaries: [0, 100, 200],\n  default: \"other\"\n}"),
        StageOperator(
            name: "$bucketAuto",
            summary: String(
                localized: "pipelineDraft.groupsDocumentsIntoEvenly",
                defaultValue: "Groups documents into evenly sized ranges."),
            template: "{ groupBy: \"$field\", buckets: 5 }"),
        StageOperator(
            name: "$sortByCount",
            summary: String(
                localized: "pipelineDraft.groupsByAValue", defaultValue: "Groups by a value and sorts by count."),
            template: "\"$field\""),
        StageOperator(
            name: "$replaceRoot",
            summary: String(
                localized: "pipelineDraft.replacesEachDocumentWith",
                defaultValue: "Replaces each document with an embedded document."),
            template: "{ newRoot: \"$field\" }"),
        StageOperator(
            name: "$replaceWith",
            summary: String(
                localized: "pipelineDraft.replacesEachDocumentAlias",
                defaultValue: "Replaces each document (alias of $replaceRoot)."),
            template: "\"$field\""),
        StageOperator(
            name: "$sample",
            summary: String(
                localized: "pipelineDraft.picksNRandomDocuments", defaultValue: "Picks N random documents."),
            template: "{ size: 10 }"),
        StageOperator(
            name: "$graphLookup",
            summary: String(
                localized: "pipelineDraft.recursivelyJoinsDocumentsGraph",
                defaultValue: "Recursively joins documents (graph traversal)."),
            template:
                "{\n  from: \"collection\",\n  startWith: \"$field\",\n  connectFromField: \"field\",\n"
                + "  connectToField: \"_id\",\n  as: \"path\"\n}"),
        StageOperator(
            name: "$unionWith",
            summary: String(
                localized: "pipelineDraft.appendsTheDocumentsOf",
                defaultValue: "Appends the documents of another collection."),
            template: "{ coll: \"collection\", pipeline: [] }"),
        StageOperator(
            name: "$densify",
            summary: String(
                localized: "pipelineDraft.fillsGapsInA", defaultValue: "Fills gaps in a sequence of values."),
            template: "{\n  field: \"field\",\n  range: { step: 1, bounds: \"full\" }\n}"),
        StageOperator(
            name: "$fill",
            summary: String(
                localized: "pipelineDraft.fillsMissingOrNull", defaultValue: "Fills missing or null field values."),
            template: "{\n  sortBy: { _id: 1 },\n  output: { field: { method: \"locf\" } }\n}"),
        StageOperator(
            name: "$setWindowFields",
            summary: String(
                localized: "pipelineDraft.computesValuesOverA",
                defaultValue: "Computes values over a window of documents."),
            template:
                "{\n  sortBy: { _id: 1 },\n  output: {\n    total: { $sum: \"$field\", window: { documents: "
                + "[\"unbounded\", \"current\"] } }\n  }\n}"),
        StageOperator(
            name: "$geoNear",
            summary: String(
                localized: "pipelineDraft.sortsByDistanceFrom",
                defaultValue: "Sorts by distance from a point. Must be first."),
            template:
                "{\n  near: { type: \"Point\", coordinates: [0, 0] },\n  distanceField: \"distance\",\n"
                + "  spherical: true\n}"),
        StageOperator(
            name: "$out",
            summary: String(
                localized: "pipelineDraft.writesTheResultsTo",
                defaultValue: "Writes the results to a collection, replacing it. Must be last."),
            template: "\"collection\""),
        StageOperator(
            name: "$merge",
            summary: String(
                localized: "pipelineDraft.mergesTheResultsInto",
                defaultValue: "Merges the results into a collection. Must be last."),
            template: "{\n  into: \"collection\",\n  whenMatched: \"merge\",\n  whenNotMatched: \"insert\"\n}"),
        StageOperator(
            name: "$documents",
            summary: String(
                localized: "pipelineDraft.startsThePipelineFrom",
                defaultValue: "Starts the pipeline from literal documents. Must be first."),
            template: "[{ x: 1 }]"),
        StageOperator(
            name: "$redact",
            summary: String(
                localized: "pipelineDraft.restrictsContentBasedOn",
                defaultValue: "Restricts content based on the document's own fields."),
            template: "{\n  $cond: { if: true, then: \"$$DESCEND\", else: \"$$PRUNE\" }\n}"),
        StageOperator(
            name: "$search",
            summary: String(
                localized: "pipelineDraft.atlasSearchFullText",
                defaultValue: "Atlas Search full-text query. Must be first."),
            template: "{\n  index: \"default\",\n  text: { query: \"\", path: { wildcard: \"*\" } }\n}",
            isAtlasOnly: true),
    ]
}

extension String {
    /// The text in a UTF-16 range (clamped).
    func utf16Slice(_ range: Range<Int>) -> String {
        let units = Array(utf16)
        let lower = min(max(range.lowerBound, 0), units.count)
        let upper = min(max(range.upperBound, lower), units.count)
        return String(decoding: units[lower..<upper], as: UTF16.self)
    }
}
