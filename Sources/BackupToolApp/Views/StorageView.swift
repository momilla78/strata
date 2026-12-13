import BackupCore
import SwiftUI

/// What is on AWS, by backup, with the monthly cost estimate. A picture of one moment, taken
/// when you ask for it: the date is the first thing on the page, so an old picture is
/// never mistaken for the current state.
struct StorageView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var message: String?

    /// The budget alert of the AWS account (`budget_limit_usd` in infra/variables.tf).
    static let monthlyBudget = 10.0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("AWS storage").font(.title2.bold())
                    Text("What your backups take up on AWS and what it costs each month. "
                         + "AWS is read only when you press Refresh.")
                        .foregroundStyle(.secondary)
                }
                if let summary = model.storageSummary {
                    checked(summary)
                    totals(summary)
                    ForEach(groups(summary), id: \.title) { group in
                        table(group)
                    }
                    footnote
                } else {
                    ContentUnavailableView {
                        Label("Not checked yet", systemImage: "externaldrive.connected.to.line.below")
                    } description: {
                        Text("Refresh lists the three S3 buckets: a few requests, a fraction of a cent.")
                    } actions: {
                        refreshButton
                    }
                    .frame(maxWidth: .infinity)
                }
                if let message { Text(message).foregroundStyle(.orange).textSelection(.enabled) }
            }
            .padding(20)
        }
        .onAppear { model.loadStorageSummary() }
    }

    private var refreshButton: some View {
        Button {
            Task { message = await model.refreshStorage() }
        } label: {
            if model.checkingStorage {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Reading AWS…") }
            } else {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }
        .disabled(model.checkingStorage || model.config == nil)
        .help("List the S3 buckets again")
    }

    /// When the picture was taken, in plain sight; orange after a month.
    private func checked(_ summary: StorageSummary) -> some View {
        let old = Date().timeIntervalSince(summary.checkedAt) > 30 * 86_400
        return HStack(spacing: 10) {
            Image(systemName: old ? "clock.badge.exclamationmark" : "clock")
                .font(.title2)
                .foregroundStyle(old ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Checked \(summary.checkedAt.formatted(date: .long, time: .shortened))").font(.headline)
                Text(summary.checkedAt.formatted(.relative(presentation: .named))
                     + (old ? " — press Refresh for today's picture" : ""))
                    .foregroundStyle(old ? .orange : .secondary)
            }
            Spacer()
            refreshButton
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
    }

    private func totals(_ summary: StorageSummary) -> some View {
        let old = summary.lines.reduce(Int64(0)) { $0 + $1.oldBytes }
        let cost = summary.monthlyCost
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 28) {
                figure("Stored", bytes(summary.bytes))
                figure("Estimated cost", String(format: "$%.2f a month", cost))
                figure("Old versions", bytes(old), note: "kept up to 30 days, billed")
            }
            costShare(groups(summary))
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: min(cost, Self.monthlyBudget), total: Self.monthlyBudget)
                    .tint(cost > Self.monthlyBudget * 0.8 ? .orange : .green)
                Text(String(format: "%.0f%% of the $%.0f monthly budget alert", cost / Self.monthlyBudget * 100,
                            Self.monthlyBudget))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(summary.problems, id: \.self) { problem in
                Label("Not read: \(problem)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).textSelection(.enabled)
            }
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
    }

    private func figure(_ title: String, _ value: String, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.bold()).monospacedDigit()
            if let note { Text(note).font(.caption2).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    private struct StorageGroup {
        let title: String
        let note: String
        let symbol: String
        let tint: Color
        let lines: [StorageSummary.Line]
        var cost: Double { lines.reduce(0) { $0 + $1.monthlyCost } }
        var bytes: Int64 { lines.reduce(0) { $0 + $1.bytes + $1.oldBytes } }
    }

    /// One table per kind of storage, in the order of the profiles, then the rest, each in
    /// the colour the app uses for that kind.
    private func groups(_ summary: StorageSummary) -> [StorageGroup] {
        let order: [(area: String, title: String, note: String, symbol: String, tint: Color)] = [
            ("restic", ProfileKind.attivo.title, "Versioned backups, S3 Standard", ProfileKind.attivo.symbol,
             ProfileKind.attivo.tint),
            ("critico", ProfileKind.critico.title, "Full copies, S3 Standard", ProfileKind.critico.symbol,
             ProfileKind.critico.tint),
            ("archive", ProfileKind.archivio.title, "Deep Archive, kept forever", ProfileKind.archivio.symbol,
             ProfileKind.archivio.tint),
            ("history/monthly", "Monthly history", "Deep Archive, each copy kept a year", "calendar", .teal),
            ("history/yearly", "Yearly history", "Deep Archive, kept forever", "calendar.badge.clock", .mint),
            ("recovery-kit", "Recovery kit", "Instructions and tools for a new Mac", "cross.case", .gray),
            ("unfinished uploads", "Unfinished uploads", "Removed after 7 days; a running backup shows here too",
             "exclamationmark.arrow.circlepath", .red),
        ]
        var result = order.compactMap { item -> StorageGroup? in
            let lines = summary.lines.filter { $0.area == item.area }
            return lines.isEmpty ? nil : StorageGroup(title: item.title, note: item.note, symbol: item.symbol,
                                                      tint: item.tint, lines: lines)
        }
        let others = summary.lines.filter { line in !order.contains { $0.area == line.area } }
        if !others.isEmpty {
            result.append(StorageGroup(title: "Other", note: "Keys outside the usual folders", symbol: "questionmark.folder",
                                       tint: .secondary, lines: others))
        }
        return result
    }

    /// Where the monthly cost goes, one coloured part per group, each named below.
    private func costShare(_ groups: [StorageGroup]) -> some View {
        let total = max(groups.reduce(0) { $0 + $1.cost }, 0.000_001)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Where the cost goes").font(.caption).foregroundStyle(.secondary)
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(groups, id: \.title) { group in
                        group.tint.frame(width: max(3, (geometry.size.width - CGFloat(groups.count) * 2)
                                                        * group.cost / total))
                    }
                }
            }
            .frame(height: 12)
            .clipShape(Capsule())
            .accessibilityHidden(true)
            FlowingLegend(items: groups.map { ($0.title, $0.tint, String(format: "$%.2f", $0.cost)) })
        }
    }

    private static let columns: [(title: String, width: CGFloat?)] = [
        ("Backup", nil), ("Objects", 70), ("Size", 170), ("Old versions", 120), ("Class", 170), ("Per month", 80),
    ]

    private func table(_ group: StorageGroup) -> some View {
        let biggest = max(group.lines.map { $0.bytes + $0.oldBytes }.max() ?? 1, 1)
        let lines = group.lines.sorted { $0.bytes + $0.oldBytes > $1.bytes + $1.oldBytes }
        return VStack(alignment: .leading, spacing: 0) {
            // Header in the group's colour: what it is, how much, what it costs.
            HStack(spacing: 10) {
                Image(systemName: group.symbol).font(.title3).foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(group.tint, in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(group.title).font(.headline)
                    Text(group.note).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 1) {
                    Text(String(format: "$%.2f a month", group.cost)).font(.headline).monospacedDigit()
                    Text(bytes(group.bytes) + " · " + (group.lines.count == 1 ? "1 backup" : "\(group.lines.count) backups"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .background(group.tint.opacity(0.18))
            .overlay(alignment: .bottom) { group.tint.frame(height: 2) }
            .accessibilityElement(children: .combine)

            HStack(spacing: 12) {
                ForEach(Self.columns, id: \.title) { column in
                    cell(column, Text(column.title).font(.caption).foregroundStyle(.secondary))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)

            ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                row(line, tint: group.tint, share: Double(line.bytes + line.oldBytes) / Double(biggest))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(index.isMultiple(of: 2) ? Color.primary.opacity(0.05) : Color.clear)
            }
        }
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(group.tint.opacity(0.35)))
    }

    private func row(_ line: StorageSummary.Line, tint: Color, share: Double) -> some View {
        let columns = Self.columns
        return HStack(spacing: 12) {
            cell(columns[0], HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(name(line)).lineLimit(1).truncationMode(.middle)
            })
            cell(columns[1], Text(line.objects.formatted()).monospacedDigit().foregroundStyle(.secondary))
            cell(columns[2], HStack(spacing: 8) {
                // How this backup compares with the biggest of its group.
                GeometryReader { geometry in
                    Capsule().fill(tint.opacity(0.85)).frame(width: max(2, geometry.size.width * share))
                }
                .frame(width: 70, height: 6)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .accessibilityHidden(true)
                Text(bytes(line.bytes)).monospacedDigit()
            })
            cell(columns[3], Text(line.oldObjects == 0 ? "—" : bytes(line.oldBytes))
                .monospacedDigit().foregroundStyle(.secondary))
            cell(columns[4], Text(line.storageClass).foregroundStyle(.secondary))
            cell(columns[5], Text(String(format: "$%.3f", line.monthlyCost)).monospacedDigit().bold())
        }
        .accessibilityElement(children: .combine)
    }

    /// A column: the first takes what is left, the others a fixed width, numbers at the right.
    @ViewBuilder
    private func cell(_ column: (title: String, width: CGFloat?), _ content: some View) -> some View {
        if let width = column.width {
            content.frame(width: width, alignment: column.title == "Class" ? .leading : .trailing)
        } else {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var footnote: some View {
        Text("Estimate of storage only, with the eu-central-1 prices of the README (Standard $0.0245, Deep Archive "
             + "$0.0018 per GB a month, plus the 40 KB AWS adds to each Deep Archive object). Requests, restores "
             + "and downloads are not included: the AWS bill is the exact figure. Old versions are what restic prune, "
             + "Critical retention and the history rotation left behind; AWS removes them by itself.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func name(_ line: StorageSummary.Line) -> String {
        guard let job = line.job else { return line.area == "unfinished uploads" ? "In progress or abandoned" : "—" }
        return model.jobs.first { $0.name == job }?.displayName ?? "\(job) (no longer in the configuration)"
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

private extension StorageSummary.Line {
    var id: String { bucket + "/" + area + "/" + (job ?? "") }
}

/// Coloured names with a value, wrapping onto more lines when the window is narrow.
private struct FlowingLegend: View {
    let items: [(title: String, tint: Color, value: String)]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { labels }
            VStack(alignment: .leading, spacing: 4) { labels }
        }
        .font(.caption)
    }

    @ViewBuilder private var labels: some View {
        ForEach(items, id: \.title) { item in
            HStack(spacing: 5) {
                Circle().fill(item.tint).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(item.title)
                Text(item.value).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }
}
