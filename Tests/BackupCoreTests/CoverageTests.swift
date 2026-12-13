import Foundation
import Testing
@testable import BackupCore

@Suite struct CoverageTests {
    func job(_ name: String, _ profile: ProfileKind = .attivo, sources: [String], excludes: [String] = []) -> Job {
        Job(name: name, profile: profile, sources: sources, excludes: excludes, destination: "d", schedule: .daily(hour: 3))
    }

    /// The marks agree with what the scanner really saves, file by file: path exclusions,
    /// patterns, and names with glob characters.
    @Test func agreesWithTheScanner() throws {
        let dir = TempDir()
        let root = dir.url.standardizedFileURL.path
        for file in ["Docs/a.txt", "Docs/Old/b.txt", "Docs/[Anime] X/c.txt", "Docs/app/node_modules/d.js",
                     "Docs/app/e.js", "Docs/f.tmp", "Other/g.txt"] {
            dir.write(file, "x")
        }
        func documents(_ base: String) -> Job {
            job("documenti", sources: [root + "/Docs"],
                excludes: ["node_modules", "*.tmp", base + "/Docs/Old", base + "/Docs/\\[Anime\\] X"])
        }
        // The temporary folder is under /var, a link to /private/var: the scanner matches
        // exclusions against the enumerator's spelling (/private/var), the explorer against
        // the standard one (/var). Outside /var (the home folder, /Volumes) they are the same.
        let scanned = documents(root.hasPrefix("/var/") ? "/private" + root : root)
        let saved = Set(FileScanner.scan(sources: scanned.sources, excludes: scanned.excludes).files.map(\.path))
        let coverage = Coverage(jobs: [documents(root)])
        let all = try FileTree.scan(dir.url)
        let map = try CoverageMap(tree: all, coverage: coverage)
        #expect(saved.count == 2)
        for (index, node) in all.nodes.enumerated() where !node.isDirectory {
            let file = node.path
            #expect(!coverage.marks(for: file).isEmpty == saved.contains(file), "\(file)")
            #expect(map.every[index].contains(.attivo) == saved.contains(file), "\(file)")
            // Out of the backup: on purpose inside Docs, in no backup outside it.
            if !saved.contains(file) {
                let inDocs = file.hasPrefix(root + "/Docs/")
                #expect(map.every[index] == (inDocs ? .leftOut : .nowhere), "\(file)")
                #expect(coverage.leftOut(for: file).isEmpty == !inDocs, "\(file)")
            }
        }
    }

    @Test func wholePartAndNothing() {
        let coverage = Coverage(jobs: [
            job("documenti", sources: ["/D/Docs"], excludes: ["/D/Docs/Old"]),
            job("foto", .archivio, sources: ["/D/Foto/2020"]),
            job("contatti", .critico, sources: []),
        ])
        #expect(coverage.marks(for: "/D/Docs/New").map(\.extent) == [.whole])
        #expect(coverage.marks(for: "/D/Docs").map(\.extent) == [.part])      // Old is left out
        #expect(coverage.marks(for: "/D/Docs/Old/x").isEmpty)
        #expect(coverage.leftOut(for: "/D/Docs/Old/x").map(\.job) == ["documenti"])  // on purpose
        #expect(coverage.leftOut(for: "/D/Docs/New").isEmpty)
        #expect(coverage.leftOut(for: "/D/Film").isEmpty)                    // in no backup
        #expect(coverage.marks(for: "/D/Foto").map(\.extent) == [.part])      // only 2020 is a source
        #expect(coverage.marks(for: "/D").map(\.job) == ["documenti", "foto"])
        #expect(coverage.marks(for: "/D", except: "foto").map(\.job) == ["documenti"])
        #expect(coverage.marks(for: "/D/Foto2020").isEmpty)                   // a prefix is not a folder
        #expect(coverage.marks(for: "/D/Foto/2020/a.jpg").first?.profile == .archivio)
    }

    /// The filter's rule: a folder whose every file is of the kind is shown whole; one
    /// with only some is the way to them.
    @Test func mapFindsWhatEachFolderHolds() throws {
        let coverage = Coverage(jobs: [
            job("documenti", sources: ["/D/Docs"], excludes: ["/D/Docs/Old", "*.tmp"]),
            job("foto", .archivio, sources: ["/D/Foto/2020"]),
        ])
        let t = FileTree(items: ["/D/Docs/a", "/D/Docs/Old/b", "/D/Docs/x.tmp", "/D/Foto/2020/c", "/D/Foto/2021/d",
                                 "/D/Film/e"].map { BackupItem(path: $0, size: 1) })
        let map = try CoverageMap(tree: t, coverage: coverage)
        #expect(map.fits(t) && !map.fits(tree()))   // a new scan never reads an old map
        func at(_ path: String) throws -> Int { try #require(t.index(of: path)) }
        #expect(map.every[try at("/D/Foto/2020")].contains(.archivio))
        #expect(map.some[try at("/D/Foto")].isSuperset(of: [.archivio, .nowhere]))
        #expect(!map.some[try at("/D/Foto")].contains(.attivo))
        #expect(map.every[try at("/D/Foto")].isEmpty)
        #expect(map.every[try at("/D/Film")] == .nowhere)
        #expect(map.every[try at("/D/Docs/Old")] == .leftOut)
        #expect(map.every[try at("/D/Docs/x.tmp")] == .leftOut)
        #expect(map.some[try at("/D/Docs")].isSuperset(of: [.attivo, .leftOut]))
        #expect(map.some[try at("/D")].isSuperset(of: [.attivo, .archivio, .leftOut, .nowhere]))

        // Dots: a folder with saved and left-out files has a half dot for each.
        let docs = map.dots(at: try at("/D/Docs"))
        #expect(docs.marks.map(\.job) == ["documenti"] && docs.marks.first?.extent == .part)
        #expect(docs.leftOut == .part && docs.nowhere == nil)
        #expect(docs.profiles.map(\.profile) == [.attivo] && docs.profiles.first?.extent == .part)
        #expect(map.dots(at: try at("/D/Docs/a")) == .init(marks: [Coverage.Mark(job: "documenti", title: "documenti",
                                                                                  profile: .attivo, extent: .whole)]))
        #expect(map.dots(at: try at("/D/Film")) == .init(nowhere: .whole))
        #expect(map.dots(at: try at("/D/Foto")).nowhere == .part)
        let totals = map.totals(under: try at("/D"), in: t)
        #expect(totals.backedUp.files == 2 && totals.leftOut.files == 2 && totals.nowhere.files == 2)
        #expect(totals.byProfile[.archivio]?.bytes == 1 && totals.byProfile[.critico] == nil)

        // Ticking /D with the "not backed up" filter ticks only those files.
        var selection = TreeSelection()
        let nowhere = { (file: Int) in map.every[file].contains(.nowhere) }
        selection.toggle(try at("/D"), in: t, only: nowhere)
        #expect(selection.coveringPaths(in: t) == ["/D/Film", "/D/Foto/2021"])
        selection.toggle(try at("/D"), in: t, only: nowhere)
        #expect(selection.isEmpty)
    }

    /// A job's sources in one tree, a file source included, and the bytes each folder has
    /// saved by that job.
    @Test func scansSourcesAndCountsWhatAJobSaves() throws {
        let dir = TempDir()
        dir.write("A/keep.txt", "12345")
        dir.write("A/skip.tmp", "123")
        dir.write("B/one.txt", "1")
        dir.write("note.md", "12")
        let base = dir.url.standardizedFileURL.path
        let t = try FileTree.scan(["A", "note.md"].map { dir.url.appendingPathComponent($0) })
        #expect(t.index(of: base + "/A/keep.txt") != nil && t.index(of: base + "/note.md") != nil)
        #expect(t.index(of: base + "/B") == nil)
        let map = try CoverageMap(tree: t, coverage: Coverage(jobs: [
            job("documenti", sources: [base + "/A", base + "/note.md"], excludes: ["*.tmp"]),
        ]))
        let saved = map.bytes(of: try #require(map.kind(ofJob: "documenti")), in: t)
        #expect(saved[try #require(t.index(of: base + "/A"))] == 5)
        #expect(saved[try #require(t.index(of: base))] == 7)
        #expect(map.kind(ofJob: "other") == nil)
    }

    func tree() -> FileTree {
        FileTree(items: ["/S/A/1", "/S/A/2", "/S/A/3", "/S/A/4", "/S/B/5", "/S/B/6", "/S/C/7"]
            .map { BackupItem(path: $0, size: 1) })
    }

    @Test func picksUseTheFewestEntries() throws {
        let t = tree()
        let top = try #require(t.index(of: "/S"))
        var selection = TreeSelection()
        // A ticked whole, but for one file: the folder with one exclusion.
        selection.set(try #require(t.index(of: "/S/A")), true, in: t)
        selection.set(try #require(t.index(of: "/S/A/2")), false, in: t)
        // B: one file of two, so the file alone.
        selection.set(try #require(t.index(of: "/S/B/5")), true, in: t)
        #expect(selection.picks(in: t, under: top) == [Pick(path: "/S/A", excludes: ["/S/A/2"]), Pick(path: "/S/B/5")])
        // The scanned folder itself is never a source with exclusions: what is above or
        // beside the listing was not seen.
        selection.set(top, true, in: t)
        selection.set(try #require(t.index(of: "/S/C/7")), false, in: t)
        #expect(selection.picks(in: t, under: top) == [Pick(path: "/S/A"), Pick(path: "/S/B")])
        selection.set(top, true, in: t)
        #expect(selection.picks(in: t, under: top) == [Pick(path: "/S")])
    }

    @Test func addingToAJob() {
        let documents = job("documenti", sources: ["/D/Docs"], excludes: ["*.tmp", "/D/Docs/Old", "/D/Docs/Arch"])
        let addition = ConfigEditing.adding([
            Pick(path: "/D/Docs/New"),                                 // already in
            Pick(path: "/D/Docs/Old"),                                 // its exclusion goes
            Pick(path: "/D/Docs/Arch/2020"),                           // left out by Arch: not touched here
            Pick(path: "/D/Docs/x.tmp"),                               // left out by a pattern
            Pick(path: "/D/[Mail] 2019", excludes: ["/D/[Mail] 2019/Spam"]),
        ], to: documents)
        #expect(addition.alreadyIn == ["/D/Docs/New"])
        #expect(addition.added == ["/D/Docs/Old", "/D/[Mail] 2019"])
        #expect(addition.blocked == ["/D/Docs/Arch/2020", "/D/Docs/x.tmp"])
        #expect(addition.job.sources == ["/D/Docs", "/D/[Mail] 2019"])
        #expect(addition.job.excludes == ["*.tmp", "/D/Docs/Arch", "/D/\\[Mail\\] 2019/Spam"])
        let coverage = Coverage(jobs: [addition.job])
        #expect(coverage.marks(for: "/D/[Mail] 2019/Inbox/1.emlx").first?.extent == .whole)
        #expect(coverage.marks(for: "/D/[Mail] 2019/Spam/2.emlx").isEmpty)
    }

    @Test func scansAFolderWithoutClutterOrLinks() throws {
        let dir = TempDir()
        dir.write("A/one.txt", "hello")
        dir.write("A/.DS_Store", "x")
        dir.write(".hidden/two", "x")
        try FileManager.default.createSymbolicLink(at: dir.url.appendingPathComponent("link"), withDestinationURL: dir.url)
        let t = try FileTree.scan(dir.url)
        let root = try #require(t.index(of: dir.url.standardizedFileURL.path))
        #expect(t.nodes[root].fileCount == 2)
        #expect(t.nodes[root].size == 6)
        #expect(t.index(of: dir.url.standardizedFileURL.path + "/A/.DS_Store") == nil)
        #expect(t.index(of: dir.url.standardizedFileURL.path + "/link") == nil)
    }

    /// A large video folder once sat in a Drive folder in no backup, unnoticed.
    @Test func reportsWatchedFoldersInNoBackup() {
        let dir = TempDir()
        let drive = dir.url.standardizedFileURL.path
        for file in ["Saved/a.txt", "Partly/In/b.txt", "Partly/Out/c.txt", "Excluded/d.txt", "Ignored/e.txt",
                     "New/f.txt", ".hidden/g.txt", "loose.txt"] {
            dir.write(file, "x")
        }
        let only = Coverage(jobs: [job("docs", sources: [drive + "/Saved", drive + "/Partly/In"])])
        let later = Date().addingTimeInterval(2 * Coverage.uncoveredGrace)
        // Partly saved counts as saved; hidden folders and files are not folders to report.
        #expect(only.uncovered(in: [drive], ignoring: [drive + "/Ignored"], now: later)
                == [drive + "/Excluded", drive + "/New"])
        // An exclusion leaves a folder out on purpose: not reported.
        let withExclusion = Coverage(jobs: [job("docs", sources: [drive + "/Saved", drive + "/Partly/In"]),
                                            job("drive", .archivio, sources: [drive], excludes: [drive + "/Excluded", drive + "/New", drive + "/Ignored"])])
        #expect(withExclusion.uncovered(in: [drive], ignoring: [], now: later).isEmpty)
        // A folder made today is still being set up; a missing watched folder gives nothing.
        #expect(only.uncovered(in: [drive], ignoring: [], now: Date()).isEmpty)
        #expect(only.uncovered(in: [drive + "/Gone"], ignoring: [], now: later).isEmpty)
    }

}
