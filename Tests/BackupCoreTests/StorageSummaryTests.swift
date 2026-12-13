import Foundation
import Testing
@testable import BackupCore

@Suite struct StorageSummaryTests {
    func version(_ key: String, _ size: Int64, _ storageClass: String = "STANDARD", latest: Bool = true) -> StoredVersion {
        StoredVersion(key: key, size: size, storageClass: storageClass, isLatest: latest)
    }

    @Test func keysGoToTheirBackup() {
        #expect(StorageSummary.place("restic/posta/data/ab/abcd", keyPrefix: nil) == ("restic", "posta"))
        #expect(StorageSummary.place("archive/photos/bundles/1.tar.age", keyPrefix: nil) == ("archive", "photos"))
        #expect(StorageSummary.place("history/yearly/claude/2026.tar.gz.age", keyPrefix: nil) == ("history/yearly", "claude"))
        #expect(StorageSummary.place("recovery-kit/restic", keyPrefix: nil) == ("recovery-kit", nil))
        #expect(StorageSummary.place("mac/critico/contatti/x", keyPrefix: "mac") == ("critico", "contatti"))
        #expect(StorageSummary.place("README", keyPrefix: nil) == ("other", nil))
    }

    /// Old versions and unfinished uploads count in the size and in the cost: they are billed.
    @Test func oldVersionsAndUnfinishedUploadsAreCounted() throws {
        let lines = StorageSummary.lines(bucket: "b", keyPrefix: nil, versions: [
            version("restic/posta/data/1", 1000),
            version("restic/posta/data/2", 500, latest: false),
            version("archive/video/bundles/1", 4000, "DEEP_ARCHIVE"),
            version("archive/video/manifests/1", 10),
        ], unfinished: [version("archive/video/bundles/2", 300, latest: false)])
        let posta = try #require(lines.first { $0.job == "posta" })
        #expect(posta.objects == 1 && posta.bytes == 1000 && posta.oldObjects == 1 && posta.oldBytes == 500)
        #expect(posta.standardBytes == 1500)
        let video = try #require(lines.first { $0.job == "video" })
        #expect(video.objects == 2 && video.deepArchiveObjects == 1 && video.deepArchiveBytes == 4000)
        #expect(video.storageClass == "Standard + Deep Archive")
        #expect(lines.first { $0.area == "unfinished uploads" }?.oldBytes == 300)
    }

    @Test func costFollowsTheClassAndTheDeepArchiveOverhead() {
        let gib: Int64 = 1 << 30
        var line = StorageSummary.Line(bucket: "b", area: "restic", job: "posta")
        line.standardBytes = 10 * gib
        #expect(abs(line.monthlyCost - 0.245) < 0.0001)
        line = StorageSummary.Line(bucket: "b", area: "archive", job: "video")
        line.deepArchiveBytes = 1000 * gib
        line.deepArchiveObjects = 0
        #expect(abs(line.monthlyCost - 1.8) < 0.0001)
        // 32 KiB at Deep Archive and 8 KiB at Standard for each object.
        line.deepArchiveObjects = 1 << 15                 // 32,768 objects: 1 GiB of index, 0.25 GiB of names
        #expect(abs(line.monthlyCost - (1.8 + 0.0018 + 0.25 * 0.0245)) < 0.0001)
    }

    @Test func savedAndLoadedWithItsDate() throws {
        let dir = TempDir()
        let url = dir.url.appendingPathComponent("aws-storage.json")
        let summary = StorageSummary(checkedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                     lines: [StorageSummary.Line(bucket: "b", area: "recovery-kit", job: nil)],
                                     problems: ["s3-critico: refused"])
        try summary.save(to: url)
        #expect(StorageSummary.load(from: url) == summary)
    }
}
