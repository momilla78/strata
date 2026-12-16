import AppKit
import BackupCore
import SwiftUI

/// The editable form of a job. Fields the editor does not show (guard counters, archive
/// priority, exceptions…) are carried over from the original job untouched.
struct JobDraft {
    var name = ""
    var title = ""
    var profile = ProfileKind.attivo
    var sources: [String] = []
    var destination = ""
    var scheduleKind = Schedule.Kind.daily
    var time = JobDraft.date(hour: 3, minute: 0)
    var weekday = 2
    var everyHours = 6
    var daily = Retention.attivoDefault.daily
    var weekly = Retention.attivoDefault.weekly
    var monthly = Retention.attivoDefault.monthly
    var skipRegenerable = true
    var extraExcludes = ""
    /// Folders left out by path ("~/Drive/DEVOPS/ISO Images"), chosen with the ticks under
    /// each source. Patterns ("*.tmp") stay in `extraExcludes`.
    var excludedPaths: [String] = []
    var limitFileSize = false
    var maxFileMiB = 50
    var limitBandwidth = false
    var bandwidthKiBps = 4096
    var pauseOnBattery = true
    var exportContacts = false
    var exportBirthdays = false
    private var base: Job?

    /// - Parameters: sources, excludedPaths: a new backup only, prefilled from the explorer.
    init(job: Job?, destinations: [Destination], sources newSources: [String] = [],
         excludedPaths newExclusions: [String] = []) {
        guard let job else {
            destination = (destinations.first { $0.intendedProfile == .attivo } ?? destinations.first)?.name ?? ""
            sources = newSources
            excludedPaths = newExclusions
            return
        }
        base = job
        name = job.name
        title = job.title ?? ""
        profile = job.profile
        sources = job.sources
        destination = job.destination
        scheduleKind = job.schedule.kind
        time = Self.date(hour: job.schedule.hour ?? 3, minute: job.schedule.minute ?? 0)
        weekday = job.schedule.weekday ?? 2
        everyHours = job.schedule.everyHours ?? 6
        let retention = job.effectiveRetention
        (daily, weekly, monthly) = (retention.daily, retention.weekly, retention.monthly)
        skipRegenerable = Job.regenerableFolders.allSatisfy(job.excludes.contains)
        excludedPaths = job.excludes.filter(ConfigEditing.isPathExclusion)
        extraExcludes = job.excludes.filter { !(skipRegenerable && Job.regenerableFolders.contains($0)) }
            .filter { !ConfigEditing.isPathExclusion($0) }
            .joined(separator: "\n")
        limitFileSize = job.maxFileMiB != nil
        maxFileMiB = job.maxFileMiB ?? 50
        limitBandwidth = job.bandwidthKiBps != nil
        bandwidthKiBps = job.bandwidthKiBps ?? 4096
        pauseOnBattery = job.pauseOnBattery
        exportContacts = job.exportContacts
        exportBirthdays = job.exportBirthdays
    }

    var job: Job {
        var job = base ?? Job(name: name, profile: profile, sources: [], destination: destination,
                              schedule: .daily(hour: 3))
        let clock = Calendar.current.dateComponents([.hour, .minute], from: time)
        job.name = name.trimmingCharacters(in: .whitespaces)
        let shown = title.trimmingCharacters(in: .whitespaces)
        job.title = shown.isEmpty || shown == job.name ? nil : shown
        job.profile = profile
        job.sources = sources
        job.destination = destination
        switch scheduleKind {
        case .daily: job.schedule = .daily(hour: clock.hour ?? 3, minute: clock.minute ?? 0)
        case .weekly: job.schedule = Schedule(kind: .weekly, hour: clock.hour, minute: clock.minute, weekday: weekday)
        case .interval: job.schedule = Schedule(kind: .interval, everyHours: everyHours)
        case .manual: job.schedule = Schedule(kind: .manual)
        }
        let extra = extraExcludes.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        job.excludes = (skipRegenerable ? Job.regenerableFolders : [])
            + extra.filter { !Job.regenerableFolders.contains($0) || !skipRegenerable }
            + excludedPaths
        job.bandwidthKiBps = limitBandwidth ? bandwidthKiBps : nil
        job.pauseOnBattery = pauseOnBattery
        if profile == .archivio {
            job.retention = nil
            job.maxFileMiB = nil
            job.exportContacts = false
            job.exportBirthdays = false
        } else {
            job.retention = Retention(daily: daily, weekly: weekly, monthly: monthly)
            job.maxFileMiB = limitFileSize ? maxFileMiB : nil
            job.exportContacts = exportContacts
            job.exportBirthdays = exportBirthdays
        }
        return job
    }

    /// A new backup takes the defaults of its type: retention, schedule, the destination made
    /// for it, and no automatic exclusions for an archive (a video in a folder named "build"
    /// must not be skipped).
    mutating func useDefaults(for profile: ProfileKind, destinations: [Destination]) {
        let retention = profile == .critico ? Retention.criticoDefault : Retention.attivoDefault
        (daily, weekly, monthly) = (retention.daily, retention.weekly, retention.monthly)
        scheduleKind = profile == .archivio ? .manual : .daily
        skipRegenerable = profile != .archivio
        if let preferred = destinations.first(where: { $0.intendedProfile == profile }) {
            destination = preferred.name
        }
    }

    static func date(hour: Int, minute: Int) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
    }
}

struct JobEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let original: Job?
    @ViewState private var draft: JobDraft
    @ViewState private var errors: [String] = []
    @ViewState private var confirmingRemoval = false

    init(job: Job?, destinations: [Destination], sources: [String] = [], excludedPaths: [String] = []) {
        original = job
        _draft = ViewState(initialValue: JobDraft(job: job, destinations: destinations, sources: sources,
                                                  excludedPaths: excludedPaths))
    }

    private var isNew: Bool { original == nil }
    private var destinations: [Destination] { model.config?.destinations ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                whatSection
                sourcesSection
                whereSection
                whenSection
                if draft.profile != .archivio { keepSection }
                leaveOutSection
                networkSection
                if !errors.isEmpty {
                    Section {
                        ForEach(errors, id: \.self) { error in
                            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if !isNew {
                    Button("Remove this backup…", role: .destructive) { confirmingRemoval = true }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add backup" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.approving || draft.name.isEmpty || (draft.sources.isEmpty && !draft.exportContacts && !draft.exportBirthdays))
            }
            .padding(16)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 640, idealHeight: 760)
        .confirmationDialog("Remove the backup \"\(original?.displayName ?? "")\"?", isPresented: $confirmingRemoval) {
            Button("Remove from the configuration", role: .destructive) {
                if let original { apply { await model.removeJob(original) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Nothing stored is deleted: the existing backups stay on the destination and can still be "
                 + "restored by hand (see RECOVERY.md). They are simply no longer updated.")
        }
    }

    private var whatSection: some View {
        Section {
            TextField("Title", text: $draft.title, prompt: Text(draft.name.isEmpty ? "e.g. Projects" : draft.name))
                .help("What the app and the messages show. It can change at any time.")
            if isNew {
                TextField("Name", text: $draft.name, prompt: Text("e.g. progetti"))
            } else {
                LabeledContent("Stored as") { Text(draft.name).textSelection(.enabled).foregroundStyle(.secondary) }
            }
            Picker("Type", selection: $draft.profile) {
                ForEach(ProfileKind.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(!isNew)
            .onChange(of: draft.profile) { _, profile in draft.useDefaults(for: profile, destinations: destinations) }
            Text(draft.profile.explanation + " " + draft.profile.advice)
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } header: {
            Text(isNew ? "New backup" : "Edit \(draft.title.isEmpty ? draft.name : draft.title)")
        } footer: {
            if isNew {
                Text("Name: lowercase letters, digits and '-'. Name, type and destination cannot change later: "
                     + "the stored backups are kept under them. The title can.")
            } else {
                Text("The title can change at any time. Name, type and destination are fixed: "
                     + "the stored backups are kept under them.")
            }
        }
    }

    private var sourcesSection: some View {
        // The other backups: their dots show what is already saved elsewhere.
        let coverage = Coverage(jobs: model.jobs.filter { $0.name != original?.name })
        return Section {
            ForEach(draft.sources, id: \.self) { source in
                let row = HStack {
                    SourceSummary(source: source, excludes: draft.excludedPaths)
                    Spacer()
                    CoverageDots(marks: coverage.marks(for: expandTilde(source)))
                    Button {
                        draft.sources.removeAll { $0 == source }
                    } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(source)")
                }
                // A folder opens on its subfolders, to tick what goes in.
                if SourceDisplay.symbol(source) == "folder",
                   FileManager.default.fileExists(atPath: expandTilde(source)) {
                    DisclosureGroup {
                        SubfolderList(folder: URL(fileURLWithPath: expandTilde(source)), excludes: $draft.excludedPaths,
                                      coverage: coverage)
                    } label: {
                        row
                    }
                } else {
                    row
                }
            }
            let stray = ConfigEditing.strayExclusions(draft.excludedPaths, sources: draft.sources)
            ForEach(stray, id: \.self) { exclude in
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Left out, but no longer found")
                            Text(exclude).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    Spacer()
                    Button {
                        draft.excludedPaths.removeAll { $0 == exclude }
                    } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove the exclusion \(exclude)")
                }
            }
            Button {
                chooseSources()
            } label: {
                Label("Add folders or files…", systemImage: "plus")
            }
            if draft.profile != .archivio {
                Toggle("Contacts (exported as vCard)", isOn: $draft.exportContacts)
                Toggle("Birthdays calendar (exported as iCalendar)", isOn: $draft.exportBirthdays)
            }
        } header: {
            Text("What is backed up")
        } footer: {
            Text("Open a folder with its arrow to see what is inside, down to single files. Untick a folder or "
                 + "a file to leave it out, tick it again to bring it back. Nothing already saved is deleted. "
                 + "A dot marks what another backup already saves: full for all of it, half for part of it.")
        }
    }

    private var whereSection: some View {
        Section("Where") {
            Picker("Destination", selection: $draft.destination) {
                ForEach(destinations, id: \.name) { destination in
                    Text(destination.title).tag(destination.name)
                }
            }
            .disabled(!isNew)
            if let selected = destinations.first(where: { $0.name == draft.destination }) {
                Text(selected.detail).font(.callout).foregroundStyle(.secondary)
                if let meant = selected.intendedProfile, meant != draft.profile {
                    Label("This destination is made for \(meant.title) backups, not \(draft.profile.title).",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var whenSection: some View {
        Section("When") {
            Picker("Runs", selection: $draft.scheduleKind) {
                Text("Every day").tag(Schedule.Kind.daily)
                Text("Every week").tag(Schedule.Kind.weekly)
                Text("Every few hours").tag(Schedule.Kind.interval)
                Text("Only when I start it").tag(Schedule.Kind.manual)
            }
            switch draft.scheduleKind {
            case .daily:
                DatePicker("At", selection: $draft.time, displayedComponents: .hourAndMinute)
            case .weekly:
                Picker("On", selection: $draft.weekday) {
                    ForEach(1...7, id: \.self) { day in Text(Calendar.current.weekdaySymbols[day - 1]).tag(day) }
                }
                DatePicker("At", selection: $draft.time, displayedComponents: .hourAndMinute)
            case .interval:
                Stepper("Every \(draft.everyHours) hours", value: $draft.everyHours, in: 1...24)
            case .manual:
                Text(draft.profile == .archivio
                     ? "Right for an archive: run it when the disk is connected."
                     : "Nothing runs on its own: use Run now.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var keepSection: some View {
        Section {
            Stepper("\(draft.daily) daily", value: $draft.daily, in: 0...60)
            Stepper("\(draft.weekly) weekly", value: $draft.weekly, in: 0...52)
            Stepper("\(draft.monthly) monthly", value: $draft.monthly, in: 0...36)
        } header: {
            Text("How many backups to keep")
        } footer: {
            Text("Older backups are deleted only when the guards allow it.")
        }
    }

    private var leaveOutSection: some View {
        Section {
            Toggle(isOn: $draft.skipRegenerable) {
                Text("Skip folders that tools rebuild")
                Text(Job.regenerableFolders.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Other names or patterns to skip, one per line")
                TextEditor(text: $draft.extraExcludes)
                    .font(.body.monospaced())
                    .frame(minHeight: 54)
                    .accessibilityLabel("Other names or patterns to skip")
            }
            if draft.profile != .archivio {
                Toggle("Do not back up files bigger than a limit", isOn: $draft.limitFileSize)
                if draft.limitFileSize {
                    Stepper("Limit: \(draft.maxFileMiB) MB", value: $draft.maxFileMiB, in: 1...10_000, step: 10)
                }
            }
        } header: {
            Text("Leave out")
        } footer: {
            Text(draft.profile == .archivio
                 ? "An archive keeps every file it finds, whatever its size."
                 : "Skipped big files are listed in the app, where a single one can be allowed. "
                   + "An empty file named .nobackup inside a folder leaves that folder out.")
        }
    }

    private var networkSection: some View {
        Section("Network and battery") {
            Toggle("Limit the upload speed", isOn: $draft.limitBandwidth)
            if draft.limitBandwidth {
                Stepper("\(draft.bandwidthKiBps / 128) Mbit/s", value: $draft.bandwidthKiBps, in: 128...131_072, step: 128)
            }
            Toggle("Pause on battery", isOn: $draft.pauseOnBattery)
        }
    }

    private func chooseSources() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true   // ~/.claude and the other hidden folders matter
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let path = ConfigEditing.displayPath(url)
            if !draft.sources.contains(path) { draft.sources.append(path) }
        }
    }

    private func save() {
        let job = draft.job
        apply { await model.saveJob(job, replacing: original?.name) }
    }

    /// Waits for the approval, then closes the window or shows what went wrong.
    private func apply(_ change: @escaping () async -> [String]) {
        Task {
            errors = await change()
            if errors.isEmpty { dismiss() }
        }
    }
}

extension ProfileKind {
    /// When to choose this type, in one line.
    var advice: String {
        switch self {
        case .attivo: return "For things that change often: documents, mail, projects. Keeps versions for months."
        case .critico: return "For the few things that must never be lost: small, copied whole every time."
        case .archivio: return "For what never changes: videos, old mail. Cheapest, restored in 12–48 hours."
        }
    }
}
