import BackupCore
import SwiftUI

extension ProfileKind {
    /// One accent per profile, used by the progress ring and bar.
    var tint: Color {
        switch self {
        case .attivo: return .blue
        case .critico: return .orange
        case .archivio: return .purple
        }
    }
}

/// The whole run as a ring, with the percentage in the middle. Without a known value it
/// spins, so a run is never shown as stuck at 0%.
struct ProgressRing: View {
    let value: Double?
    let tint: Color
    var size: CGFloat = 88
    var lineWidth: CGFloat = 9
    var showsLabel = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var spin = false

    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.15), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: value.map { max(0.01, $0) } ?? 0.25)
                .stroke(AngularGradient(colors: [tint.opacity(0.55), tint], center: .center),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(value == nil && spin ? 270 : -90))
                .animation(value == nil && !reduceMotion
                           ? .linear(duration: 1.2).repeatForever(autoreverses: false) : .easeInOut(duration: 0.6),
                           value: spin)
                .animation(.easeInOut(duration: 0.6), value: value)
            if showsLabel, let value {
                Text(value, format: .percent.precision(.fractionLength(0)))
                    .font(.system(size: size * 0.22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
        }
        .frame(width: size, height: size)
        .onAppear { spin = true }
        .accessibilityElement()
        .accessibilityLabel("Overall progress")
        .accessibilityValue(value.map { "\(Int($0 * 100)) percent" } ?? "in progress")
    }
}

/// A thin rounded bar for the current step, with a soft light running along it while it
/// moves (not with Reduce Motion).
struct SlimBar: View {
    let value: Double
    let tint: Color
    var height: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var sweep = false

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width * min(1, max(0, value))
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.15))
                Capsule()
                    .fill(LinearGradient(colors: [tint.opacity(0.7), tint], startPoint: .leading, endPoint: .trailing))
                    .frame(width: width)
                    .overlay {
                        if !reduceMotion {
                            LinearGradient(colors: [.clear, .white.opacity(0.35), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: 40)
                                .offset(x: sweep ? width / 2 + 20 : -width / 2 - 20)
                                .animation(.linear(duration: 1.6).repeatForever(autoreverses: false), value: sweep)
                        }
                    }
                    .clipShape(Capsule())
                    .animation(.easeInOut(duration: 0.6), value: value)
            }
        }
        .frame(height: height)
        .onAppear { sweep = true }
        .accessibilityElement()
        .accessibilityLabel("Current step")
        .accessibilityValue("\(Int(value * 100)) percent")
    }
}

/// "In progress" in a job's detail: the whole run, the current bundle, the time left.
struct RunProgressPanel: View {
    let progress: RunProgress
    let tint: Color
    let background: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            ProgressRing(value: progress.overall, tint: tint)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(progress.message).font(.headline)
                    if background { BackgroundChip() }
                }
                if let line = RunProgressText.overall(progress) {
                    Text(line).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                if let line = RunProgressText.archived(progress) {
                    Text(line).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                // The current bundle has its own bar only when it is a step of a longer run.
                // Encrypting and uploading each fill it once, in two colours.
                if progress.overallDone != nil, let fraction = progress.fraction {
                    let encrypting = progress.phase == "encrypting"
                    VStack(alignment: .leading, spacing: 4) {
                        SlimBar(value: fraction, tint: encrypting ? .teal : tint)
                        Text("Current bundle · \(encrypting ? "encrypting" : progress.phase ?? "") \(fraction, format: .percent.precision(.fractionLength(0)))")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .frame(maxWidth: 360)
                }
                if let started = progress.startedAt {
                    Text("Started \(started.relative)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 6)
    }
}

/// "In progress" in a card or the menu: small ring and one line.
struct CompactRunProgress: View {
    let progress: RunProgress
    let tint: Color
    let background: Bool

    var body: some View {
        HStack(spacing: 10) {
            ProgressRing(value: progress.overall, tint: tint, size: 30, lineWidth: 4, showsLabel: false)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(progress.message).font(.subheadline).lineLimit(1)
                    if background { BackgroundChip() }
                }
                if let line = RunProgressText.overall(progress) {
                    Text(line).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
            }
        }
    }
}

struct BackgroundChip: View {
    var body: some View {
        Text("in background")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(.secondary.opacity(0.15), in: Capsule())
            .help("Run by the scheduled agent, not by this window: quitting the app does not stop it")
    }
}

enum RunProgressText {
    /// "73% · 54 GB of 74 GB · about 2 h left", with the parts that are known.
    static func overall(_ progress: RunProgress, now: Date = Date()) -> String? {
        var parts: [String] = []
        if let value = progress.overall { parts.append(value.formatted(.percent.precision(.fractionLength(0)))) }
        if let done = progress.overallDone, let total = progress.overallTotal {
            parts.append("\(bytes(done)) of \(bytes(total))")
        }
        if let left = progress.secondsLeft(now: now) { parts.append("about \(duration(left)) left") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "47 bundles already archived (118 GB) · 56 to go": only when this run adds to an
    /// archive, so that a new plan of 80 bundles does not look like the whole job.
    static func archived(_ progress: RunProgress) -> String? {
        guard let count = progress.archivedBundles, count > 0, let left = progress.bundlesLeft else { return nil }
        let size = progress.archivedBytes.map { " (\(bytes($0)))" } ?? ""
        return "\(count) \(count == 1 ? "bundle" : "bundles") already archived\(size) · \(left) to go"
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = seconds >= 3600 ? [.day, .hour, .minute] : [.minute]
        formatter.maximumUnitCount = 2
        return formatter.string(from: max(60, seconds)) ?? ""
    }
}
