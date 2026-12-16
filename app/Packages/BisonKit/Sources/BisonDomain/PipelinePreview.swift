import BSONCore
import Foundation

/// How stage previews sample their input (AGG-02).
public struct PipelinePreviewOptions: Hashable, Sendable {
    public enum Mode: String, CaseIterable, Sendable, Hashable {
        /// `{ $limit: N }`: the first N documents in natural (or index) order. Cheap and repeatable.
        case limit
        /// `{ $sample: { size: N } }`: N random documents. Representative, but costs a collection scan on some
        /// servers and changes on every run.
        case sample
    }

    public var mode: Mode
    /// How many input documents the preview reads (N).
    public var sampleSize: Int
    /// The most output documents a stage preview shows (a stage like `$unwind` can emit more than it reads).
    public var resultLimit: Int

    public static let defaultSampleSize = 20

    public init(mode: Mode = .limit, sampleSize: Int = defaultSampleSize, resultLimit: Int = defaultSampleSize) {
        self.mode = mode
        self.sampleSize = sampleSize
        self.resultLimit = resultLimit
    }
}

/// The pipeline a stage preview runs.
public struct PipelinePreviewPlan: Hashable, Sendable {
    /// What to send to the server: the stages with the sampler injected and write stages removed.
    public var pipeline: [BSONDocument]
    /// Operators of the top-level stages left out because they write (`$out`, `$merge`, or a stage that
    /// contains one), in order. The UI says the preview skipped them (AGG-03).
    public var skippedWriteStages: [String]
    /// Where the `$limit` / `$sample` stage sits in `pipeline`.
    public var samplerIndex: Int

    public init(pipeline: [BSONDocument], skippedWriteStages: [String] = [], samplerIndex: Int) {
        self.pipeline = pipeline
        self.skippedWriteStages = skippedWriteStages
        self.samplerIndex = samplerIndex
    }
}

/// Builds stage-preview pipelines (AGG-02, AGG-03). Pure.
///
/// Rules:
/// - The preview of a stage runs the enabled stages up to and including it (disabled stages are skipped;
///   a disabled stage's own preview is its input).
/// - A sampler — `{ $limit: N }`, or `{ $sample: { size: N } }` in sample mode — limits the input. It goes at
///   the start, or right after a leading stage that must stay first (`$geoNear`, `$search`, `$searchMeta`,
///   `$vectorSearch`, `$documents`, `$collStats`, `$indexStats`, `$changeStream`, `$currentOp`, …) or a leading
///   `$match` (so the filter still uses indexes and the sample is of matching documents). `$geoNear` must be
///   the first stage for the server to accept it, so it is never moved.
/// - `$out` and `$merge` are removed wherever they are, and so is any stage that contains one in a
///   sub-pipeline (`$facet`, `$lookup`, `$unionWith`): previews never write.
///
/// Edge cases: previews of `$group`, `$count`, `$bucket`… describe the sample, not the collection;
/// `$lookup`/`$unionWith` sub-pipelines and `$documents` inputs aren't limited beyond the sampler; a `$sample`
/// stage the user wrote still runs (on the sampled input); a stage that isn't first but must be (a misplaced
/// `$geoNear`) is left where it is so the server reports the real error.
public enum PipelinePreview {
    /// Stages the server requires to be first in the pipeline.
    public static let sourceStages: Set<String> = [
        "$geoNear", "$search", "$searchMeta", "$vectorSearch", "$documents", "$collStats", "$indexStats",
        "$changeStream", "$currentOp", "$listSessions", "$listLocalSessions", "$listSearchIndexes",
        "$planCacheStats", "$shardedDataDistribution",
    ]

    /// The preview pipeline for `stages` (the compiled enabled stages up to the previewed one).
    public static func plan(for stages: [BSONDocument], options: PipelinePreviewOptions = PipelinePreviewOptions())
        -> PipelinePreviewPlan
    {
        var kept: [BSONDocument] = []
        var skipped: [String] = []
        for stage in stages {
            let name = stage.keys.first ?? ""
            if !SafetyValidator.writeStages(in: [stage], database: "").isEmpty {
                skipped.append(name)
            } else {
                kept.append(stage)
            }
        }
        let first = kept.first?.keys.first
        let samplerIndex = first.map { sourceStages.contains($0) || $0 == "$match" } == true ? 1 : 0
        kept.insert(sampler(options), at: samplerIndex)
        return PipelinePreviewPlan(pipeline: kept, skippedWriteStages: skipped, samplerIndex: samplerIndex)
    }

    static func sampler(_ options: PipelinePreviewOptions) -> BSONDocument {
        let size = BSONValue.int32(Int32(clamping: max(options.sampleSize, 1)))
        switch options.mode {
        case .limit: return ["$limit": size]
        case .sample: return ["$sample": .document(["size": size])]
        }
    }
}

extension PipelineDraft {
    /// The preview pipeline for the stage `id` (AGG-02): its enabled predecessors and itself, when enabled.
    /// Fails with the first stage error among them (a later stage's error doesn't block earlier previews).
    public func previewPlan(
        through id: UUID, options: PipelinePreviewOptions = PipelinePreviewOptions(),
        parser: ShellParser = ShellParser()
    ) -> Result<PipelinePreviewPlan, PipelineStageError>? {
        guard let index = index(of: id) else { return nil }
        var compiled: [BSONDocument] = []
        for stage in stages[...index] where stage.isEnabled {
            switch Self.compile(stage, parser: parser) {
            case .success(let document): compiled.append(document)
            case .failure(let error): return .failure(error)
            }
        }
        return .success(PipelinePreview.plan(for: compiled, options: options))
    }
}
