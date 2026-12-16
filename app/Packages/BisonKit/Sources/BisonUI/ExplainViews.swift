import BSONCore
import BisonAXID
import BisonDomain
import SuiteDesign
import SwiftUI

/// The plan at a glance (EXP-01), top to bottom in the order people read it:
/// - the verdict and why, in sentences;
/// - the four numbers that matter, exact and in monospaced digits, with what each means;
/// - the index, as its key fields with their directions;
/// - the plan as a flow of stages, each with what it passed on and examined and its own time, a bar showing how
///   much of the work it kept (the drop from 20,000 read to 20 returned is the story);
/// - per-shard results and the plans the server rejected.
///
/// Status is never color alone: each verdict pairs its color with a symbol and a headline.
struct ExplainCard: View {
    let summary: ExplainSummary

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            ExplainVerdictBanner(verdict: summary.verdict)
            ExplainStats(summary: summary)
            ExplainIndexLine(summary: summary)
            if !summary.planStages.isEmpty {
                ExplainFlow(
                    title: String(localized: "analysis.plan", defaultValue: "Plan"),
                    nameHeader: String(localized: "analysis.stage", defaultValue: "Stage"), rows: summary.planStages)
            }
            if !summary.shards.isEmpty {
                ExplainFlow(
                    title: String(localized: "analysis.shards", defaultValue: "Shards"),
                    nameHeader: String(localized: "analysis.shard", defaultValue: "Shard"),
                    rows: summary.shards.map(\.asFlowRow))
            }
            if summary.rejectedPlanCount > 0 {
                Text(otherPlans).font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AXID.Explain.summary)
    }

    private var otherPlans: String {
        summary.rejectedPlanCount == 1
            ? String(localized: "analysis.otherPlan", defaultValue: "1 other plan was considered.")
            : String(
                localized: "analysis.otherPlans",
                defaultValue: "\(summary.rejectedPlanCount.formatted()) other plans were considered.")
    }
}

extension ExplainSummary.Shard {
    /// A shard as a row of the flow: its plan in one line and its totals.
    fileprivate var asFlowRow: ExplainSummary.PlanStage {
        ExplainSummary.PlanStage(
            name: name, detail: summary.planDescription, returned: summary.returned,
            keysExamined: summary.keysExamined, docsExamined: summary.docsExamined,
            ownMillis: summary.executionTimeMillis)
    }
}

// MARK: - Verdict

/// The verdict first: a symbol and headline that agree with the rating, and its reasons as sentences.
struct ExplainVerdictBanner: View {
    let verdict: ExplainSummary.Verdict

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.m) {
            Image(systemName: Self.symbol(verdict.rating))
                .font(.title)
                .foregroundStyle(Self.color(verdict.rating))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(Self.headline(verdict.rating)).font(.title3.weight(.semibold))
                // The worst finding first; more than three stops being a summary.
                ForEach(Array(verdict.reasons.prefix(3).enumerated()), id: \.offset) { _, reason in
                    Text(reason).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.card))
        .accessibilityElement(children: .combine)
    }

    static func headline(_ rating: ExplainSummary.Rating) -> String {
        switch rating {
        case .good: String(localized: "analysis.verdictGood", defaultValue: "Efficient plan")
        case .fair: String(localized: "analysis.verdictFair", defaultValue: "Could be faster")
        case .poor: String(localized: "analysis.verdictPoor", defaultValue: "Inefficient plan")
        }
    }

    static func symbol(_ rating: ExplainSummary.Rating) -> String {
        switch rating {
        case .good: "checkmark.seal.fill"
        case .fair: "exclamationmark.triangle.fill"
        case .poor: "xmark.octagon.fill"
        }
    }

    static func color(_ rating: ExplainSummary.Rating) -> Color {
        switch rating {
        case .good: .green
        case .fair: .orange
        case .poor: .red
        }
    }
}

// MARK: - Numbers

/// Returned, keys and documents examined, and time: exact values, with what the examined counts mean per result.
struct ExplainStats: View {
    let summary: ExplainSummary

    var body: some View {
        HStack(spacing: Spacing.s) {
            ExplainStatTile(
                title: String(localized: "analysis.returned", defaultValue: "Returned"),
                value: ExplainFormat.count(summary.returned), note: matchedNote)
            ExplainStatTile(
                title: String(localized: "analysis.keysExamined", defaultValue: "Keys examined"),
                value: ExplainFormat.count(summary.keysExamined), note: perReturned(summary.keysExamined))
            ExplainStatTile(
                title: String(localized: "analysis.documentsExamined", defaultValue: "Documents examined"),
                value: ExplainFormat.count(summary.docsExamined), note: perReturned(summary.docsExamined))
            ExplainStatTile(
                title: String(localized: "analysis.time", defaultValue: "Time"),
                value: ExplainFormat.millis(summary.executionTimeMillis), note: nil)
        }
    }

    /// For a `$group` or `$count`, how many documents the query matched before they were folded.
    private var matchedNote: String? {
        guard let matched = summary.matched, let returned = summary.returned, matched != returned else { return nil }
        return String(localized: "analysis.fromMatched", defaultValue: "From \(matched.formatted()) matched")
    }

    private func perReturned(_ examined: Int64?) -> String? {
        ExplainFormat.perReturned(
            examined, base: summary.matched ?? summary.returned,
            ofMatched: summary.matched != nil && summary.matched != summary.returned)
    }
}

struct ExplainStatTile: View {
    let title: String
    let value: String
    let note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(value).font(.title2.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
            // A blank line keeps the tiles the same height when only some have a note.
            Text(note ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .accessibilityHidden(note == nil)
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.card))
        .accessibilityElement(children: .combine)
    }
}

/// Numbers as the Explain sheet shows them: exact, grouped, never "0 ms" for a fast stage.
enum ExplainFormat {
    static func count(_ value: Int64?) -> String { value.map { $0.formatted() } ?? "—" }

    /// The server reports whole milliseconds, so 0 means "under one".
    static func millis(_ value: Int64?) -> String {
        guard let value else { return "—" }
        return value == 0
            ? String(localized: "analysis.lessThanOneMillisecond", defaultValue: "<1 ms")
            : String(localized: "analysis.milliseconds", defaultValue: "\(value.formatted()) ms")
    }

    /// "1.0 per document returned": one decimal while it's small, whole numbers once it's 10 or more.
    /// A pipeline that groups returns fewer documents than it matched: its ratio is per matched document, and
    /// says so (QA B7: "1.0 per document returned" beside 20,000 examined and 1,000 returned).
    static func perReturned(_ examined: Int64?, base: Int64?, ofMatched: Bool = false) -> String? {
        // Nothing examined (no keys for a collection scan) needs no ratio.
        guard let examined, examined > 0, let base else { return nil }
        guard base > 0 else { return String(localized: "analysis.nothingReturned", defaultValue: "Nothing returned") }
        let ratio = Double(examined) / Double(base)
        let text =
            ratio < 10
            ? ratio.formatted(.number.precision(.fractionLength(1)))
            : Int64(ratio.rounded()).formatted()
        return ofMatched
            ? String(localized: "analysis.perDocumentMatched", defaultValue: "\(text) per document matched")
            : String(localized: "analysis.perDocumentReturned", defaultValue: "\(text) per document returned")
    }

    static func bytes(_ value: Int64) -> String { value.formatted(.byteCount(style: .memory)) }
}

// MARK: - Index

/// The index as its key fields, each with its direction, then its name; or why there's none.
struct ExplainIndexLine: View {
    let summary: ExplainSummary

    var body: some View {
        switch summary.access {
        case .indexScan(let name, let pattern, let direction, let isMultiKey):
            line(pattern: pattern, name: name, tags: tags(direction: direction, isMultiKey: isMultiKey))
        case .countScan(let name, let pattern):
            line(pattern: pattern, name: name, tags: [])
        case .idHack:
            line(pattern: ["_id": 1], name: "_id_", tags: [])
        case .collectionScan:
            HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
                label
                Label(
                    String(localized: "analysis.noIndexReadsEvery", defaultValue: "No index — reads every document"),
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.orange)
            }
            .accessibilityElement(children: .combine)
        case .eof, .unknown:
            EmptyView()
        }
    }

    private var label: some View {
        Text(String(localized: "analysis.index", defaultValue: "Index")).font(.headline)
    }

    private func line(pattern: BSONDocument, name: String, tags: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            label
            HStack(spacing: Spacing.xs) {
                ForEach(Array(pattern.enumerated()), id: \.offset) { _, field in
                    ExplainKeyChip(field: field.key, value: field.value)
                }
            }
            Text(verbatim: name).font(Typography.data()).foregroundStyle(.secondary).textSelection(.enabled)
            ForEach(tags + otherIndexes(than: name), id: \.self) { tag in
                Text(tag).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, Spacing.s - Spacing.xxs).padding(.vertical, Spacing.xxs)
                    .background(.fill.tertiary, in: .capsule)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func tags(direction: IndexScanDirection, isMultiKey: Bool) -> [String] {
        (isMultiKey ? [String(localized: "analysis.multikey", defaultValue: "Multikey")] : [])
            + (direction == .backward
                ? [String(localized: "analysis.walkedBackward", defaultValue: "Walked backward")] : [])
    }

    /// An `OR` reads more than one index: name the others after the first.
    private func otherIndexes(than name: String) -> [String] {
        summary.indexesUsed.filter { $0 != name }
    }
}

/// One key field of an index: its name and an arrow for its direction (or its kind, for text and geo keys).
struct ExplainKeyChip: View {
    let field: String
    let value: BSONValue

    var body: some View {
        HStack(spacing: Spacing.xxs) {
            Text(verbatim: field).font(Typography.data())
            switch direction {
            case .some(1): Image(systemName: "arrow.up").font(.caption2.weight(.semibold))
            case .some(-1): Image(systemName: "arrow.down").font(.caption2.weight(.semibold))
            default: Text(verbatim: kind).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xxs)
        .background(.fill.tertiary, in: .capsule)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var direction: Int64? {
        switch value {
        case .int32(let n): Int64(n)
        case .int64(let n): n
        case .double(let n): Int64(exactly: n)
        default: nil
        }
    }

    private var kind: String {
        if case .string(let text) = value { return text }
        return ""
    }

    private var accessibilityText: String {
        switch direction {
        case .some(1): String(localized: "analysis.fieldAscending", defaultValue: "\(field) ascending")
        case .some(-1): String(localized: "analysis.fieldDescending", defaultValue: "\(field) descending")
        default: "\(field) \(kind)"
        }
    }
}

// MARK: - Flow

/// Stages (or shards) as rows: what each passed on, the keys and documents it examined, and its own time. The bar
/// under "Returned" is that count against the most any row handled, so a stage that reads 20,000 and keeps 20
/// shows a full bar above a sliver.
struct ExplainFlow: View {
    let title: String
    let nameHeader: String
    let rows: [ExplainSummary.PlanStage]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(title).font(.headline)
            VStack(spacing: 0) {
                header
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Divider()
                    ExplainFlowRow(row: row, scale: scale)
                }
            }
            .padding(.horizontal, Spacing.m)
            .padding(.bottom, Spacing.xxs)
            .background(.fill.quaternary, in: .rect(cornerRadius: Radius.card))
        }
    }

    /// The most keys or documents any row handled: the bars' full length.
    private var scale: Int64 {
        max(1, rows.map { max($0.returned ?? 0, $0.keysExamined ?? 0, $0.docsExamined ?? 0) }.max() ?? 1)
    }

    private var header: some View {
        HStack(spacing: Spacing.s) {
            Text(nameHeader).frame(maxWidth: .infinity, alignment: .leading)
            Text(String(localized: "analysis.returned", defaultValue: "Returned"))
                .frame(width: ExplainFlowRow.returnedWidth, alignment: .trailing)
            Text(String(localized: "analysis.keys", defaultValue: "Keys"))
                .frame(width: ExplainFlowRow.countWidth, alignment: .trailing)
            Text(String(localized: "common.documents", defaultValue: "Documents"))
                .frame(width: ExplainFlowRow.countWidth, alignment: .trailing)
            Text(String(localized: "analysis.time", defaultValue: "Time"))
                .frame(width: ExplainFlowRow.timeWidth, alignment: .trailing)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, Spacing.s)
        .accessibilityHidden(true)
    }
}

struct ExplainFlowRow: View {
    static let returnedWidth: CGFloat = 104
    static let countWidth: CGFloat = 80
    static let timeWidth: CGFloat = 56

    let row: ExplainSummary.PlanStage
    let scale: Int64

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(verbatim: row.name).font(Typography.data().weight(.semibold))
                if !detail.isEmpty {
                    Text(verbatim: detail).font(Typography.data()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(detail)
                }
            }
            .padding(.leading, CGFloat(row.depth) * Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: Spacing.xs) {
                number(row.returned)
                ExplainFlowBar(fraction: Double(row.returned ?? 0) / Double(scale))
            }
            .frame(width: Self.returnedWidth, alignment: .trailing)
            number(row.keysExamined).frame(width: Self.countWidth, alignment: .trailing)
            number(row.docsExamined).frame(width: Self.countWidth, alignment: .trailing)
            Text(ExplainFormat.millis(row.ownMillis)).monospacedDigit()
                .foregroundStyle(row.ownMillis == nil ? .tertiary : .primary)
                .frame(width: Self.timeWidth, alignment: .trailing)
        }
        .padding(.vertical, Spacing.s)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// The stage's own detail, then what it did with memory.
    var detail: String {
        var parts = row.detail.isEmpty ? [] : [row.detail]
        if let bytes = row.sortedBytes {
            parts.append(
                String(localized: "analysis.inMemory", defaultValue: "\(ExplainFormat.bytes(bytes)) in memory"))
        }
        if row.spilledToDisk {
            parts.append(String(localized: "analysis.spilledToDisk", defaultValue: "Spilled to disk"))
        }
        if row.isMultiKey { parts.append(String(localized: "analysis.multikey", defaultValue: "Multikey")) }
        return parts.joined(separator: " · ")
    }

    private func number(_ value: Int64?) -> some View {
        Text(ExplainFormat.count(value)).monospacedDigit()
            .foregroundStyle(value == nil ? .tertiary : .primary)
    }

    private var accessibilityText: String {
        var parts = [row.name]
        if !detail.isEmpty { parts.append(detail) }
        if let returned = row.returned {
            parts.append(
                String(localized: "analysis.returnedCount", defaultValue: "Returned \(returned.formatted())"))
        }
        if let keys = row.keysExamined {
            parts.append(
                String(localized: "analysis.keysExaminedCount", defaultValue: "Keys examined \(keys.formatted())"))
        }
        if let docs = row.docsExamined {
            parts.append(
                String(
                    localized: "analysis.documentsExaminedCount",
                    defaultValue: "Documents examined \(docs.formatted())"))
        }
        if row.ownMillis != nil { parts.append(ExplainFormat.millis(row.ownMillis)) }
        return parts.joined(separator: ", ")
    }
}

/// A thin capsule filled to `fraction`; at least a sliver when anything passed, so "some" never reads as "none".
struct ExplainFlowBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            Capsule().fill(.quaternary)
                .overlay(alignment: .leading) {
                    if fraction > 0 {
                        Capsule().fill(.secondary)
                            .frame(width: max(Spacing.xs, width * min(1, fraction)))
                    }
                }
        }
        .frame(height: Spacing.xs)
        .accessibilityHidden(true)
    }
}
