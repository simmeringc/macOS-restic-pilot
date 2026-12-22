import Foundation
import Testing
@testable import BackupMonitor

/// The app reads the same settings file the scripts source, without a shell.
@Suite struct ConfigFile {
    let home = "/Users/alex"

    @Test func readsPlainAssignments() {
        let values = BackupConfig.parse("""
            # comment
            RESTIC_REPOSITORY="s3:s3.us-west-004.backblazeb2.com/alex-backup"
            RESTIC_HOST=alex-mac   # trailing comment
            MIRROR_DIR="$HOME/data/configs/Alex's Mac/live"
            RESTORE_TEST_DIR=~/data
            PASSWORD_MANAGER='1Password $HOME'
              B2_KEY_NAME="alex-backup-key"
            """, home: home)
        #expect(values["RESTIC_REPOSITORY"] == "s3:s3.us-west-004.backblazeb2.com/alex-backup")
        #expect(values["RESTIC_HOST"] == "alex-mac")
        #expect(values["MIRROR_DIR"] == "/Users/alex/data/configs/Alex's Mac/live")
        #expect(values["RESTORE_TEST_DIR"] == "/Users/alex/data")
        #expect(values["PASSWORD_MANAGER"] == "1Password $HOME")   // single quotes expand nothing
        #expect(values["B2_KEY_NAME"] == "alex-backup-key")
    }

    @Test func skipsWhatItCannotRead() {
        let values = BackupConfig.parse("""
            export RESTIC_HOST="a"
            lowercase="b"
            RESTIC_BIN="unterminated
            KEEP_DAILY=$(date)x y
            if true; then KEEP_HOURLY=1d; fi
            WATCHDOG_HOURS="5" extra
            """, home: home)
        #expect(values.isEmpty)
    }

    @Test func defaultsMatchTheScripts() {
        let config = BackupConfig(home: home, hostName: "alex-mac.local")
        #expect(config.host == "alex-mac")
        #expect(config.resticBinary == "/opt/homebrew/bin/restic")
        #expect(config.keychainRepoPassword == "restic-data-repo")
        #expect(config.keychainKeyID == "restic-data-b2-id")
        #expect(config.keychainKey == "restic-data-b2-key")
        #expect(config.keepHourly == "7d" && config.keepDaily == "90d" && config.checkSubset == "5%")
        #expect(config.restoreTestDirectory == "/Users/alex/.config" && config.restoreTestFiles == 3)
        #expect(config.watchdogHours == 3 && config.mirrorDirectory == nil && config.mirrorKeep.isEmpty)
    }

    @Test func pruneIntervalDefaultsToWeeklyAndRequiresWholeDays() {
        #expect(BackupConfig(home: home).pruneIntervalDays == 7)
        for (value, expected) in [("1", 1), ("7", 7), ("14", 14), ("90", 90), ("", 7),
                                  ("0", 7), ("91", 7), ("abc", 7), ("1.5", 7), ("+2", 7)] {
            let config = BackupConfig(values: ["PRUNE_INTERVAL_DAYS": value], home: home)
            #expect(config.pruneIntervalDays == expected, "\(value)")
        }
    }

    @Test func monthlyCheckAcceptsOnlyBoundedPercentagesFractionsAndPositiveSizes() {
        for value in ["0.1%", "0.5%", "5%", "99.99%", "100%", "100.0%", "1/10", "5/5", "1", "2K", "500M", "3G", "1T"] {
            #expect(BackupConfig.checkSubsetProblem(value) == nil, "\(value)")
        }
        for value in ["", "0%", "0.05%", "100.1%", "150%", "-1%", "1.%", "1%\n",
                      "0/5", "6/5", "10/9", "1/0", "1/2/3", "0", "0M", "01M", "1.5G", "1GB", "1m"] {
            #expect(BackupConfig.checkSubsetProblem(value) != nil, "\(value)")
        }
    }

    @Test func emptyValuesFallBackToDefaults() {
        let config = BackupConfig(values: ["RESTIC_BIN": "", "MIRROR_DIR": "", "WATCHDOG_HOURS": "x", "MIRROR_KEEP": "a  b"],
                                  home: home, hostName: "h")
        #expect(config.resticBinary == "/opt/homebrew/bin/restic" && config.mirrorDirectory == nil)
        #expect(config.watchdogHours == 3 && config.mirrorKeep == ["a", "b"])
    }

    @Test func recognizesOnlyNativeB2AndBackblazeS3Hosts() {
        for repository in [
            "b2:my-bucket", "B2:my-bucket:path", "s3:s3.us-west-004.backblazeb2.com/my-bucket",
            "s3:https://s3.eu-central-003.backblazeb2.com:443/my-bucket",
            "S3:HTTP://operator@S3.BACKBLAZEB2.COM:80/my-bucket", "s3:backblazeb2.com?region=west#path"
        ] {
            #expect(BackupConfig(values: ["RESTIC_REPOSITORY": repository], home: home).isBackblaze, "\(repository)")
        }
        for repository in [
            "/tmp/backblazeb2.com", "s3:s3.amazonaws.com/backblazeb2.com", "s3:evilbackblazeb2.com/bucket",
            "s3:backblazeb2.com.evil.com/bucket", "rest:https://backblazeb2.com/repo", "sftp:host:/backblazeb2.com",
            "s3:backblazeb2.com@example.org/bucket", "s3:example.org?redirect=backblazeb2.com",
            "s3:example.org#backblazeb2.com", "s3:ftp://backblazeb2.com/bucket",
            "s3:.backblazeb2.com/bucket", "s3:https://s3..backblazeb2.com/bucket"
        ] {
            #expect(!BackupConfig(values: ["RESTIC_REPOSITORY": repository], home: home).isBackblaze, "\(repository)")
        }
    }

    @Test func settingsDefaultsAreOnlyForMissingFiles() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        for name in ["backup-paths", "excludes"] {
            let file = folder.appending(path: name)
            #expect(try BackupConfig.settingsText(at: file) == nil)
            try Data().write(to: file)
            #expect(try BackupConfig.settingsText(at: file) == "")
            try Data([0xff]).write(to: file)
            #expect(throws: (any Error).self) { try BackupConfig.settingsText(at: file) }
            try fm.removeItem(at: file)
            try fm.createSymbolicLink(at: file, withDestinationURL: folder.appending(path: "missing"))
            #expect(throws: (any Error).self) { try BackupConfig.settingsText(at: file) }
        }
    }

    @Test func excludesMustBeReadableButMayBeEmpty() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appending(path: "excludes")
        #expect(BackupConfig.excludesState(at: folder) == .unreadable)
        #expect(BackupConfig.excludesState(at: file) == .missing)
        try Data().write(to: file)
        #expect(BackupConfig.excludesState(at: file) == .readable)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(BackupConfig.excludesState(at: file) == .unreadable)
        #expect(throws: (any Error).self) { try BackupConfig.settingsText(at: file) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(BackupConfig.excludesState(at: file) == .readable)
    }

    @Test func destinationAndPlaceFollowTheRepository() {
        func config(_ repository: String) -> BackupConfig {
            BackupConfig(values: ["RESTIC_REPOSITORY": repository], home: home, hostName: "h")
        }
        #expect(config("s3:s3.us-west-004.backblazeb2.com/alex-backup").destination == "Backblaze B2 · alex-backup")
        #expect(config("s3:s3.us-west-004.backblazeb2.com/alex-backup").place == "Backblaze B2")
        #expect(config("s3:s3.example.com/alex-backup").destination == "S3 · alex-backup")
        #expect(config("s3:s3.example.com/alex-backup").place == "S3")
        #expect(config("/Volumes/Backup Drive/restic").destination == "Folder · restic")
        #expect(config("/Volumes/Backup Drive/restic").place == "the repository folder")
        #expect(config("sftp:alex@nas:/backups").destination == "sftp:alex@nas:/backups")
        #expect(config("sftp:alex@nas:/backups").place == "your repository")
        #expect(config("").destination == "Not set up")
    }

    @Test func bucketFromTheRepository() {
        func bucket(_ repository: String) -> String? {
            BackupConfig(values: ["RESTIC_REPOSITORY": repository], home: home, hostName: "h").bucket
        }
        #expect(bucket("s3:s3.us-west-004.backblazeb2.com/alex-backup") == "alex-backup")
        #expect(bucket("s3:https://s3.us-west-004.backblazeb2.com/alex-backup/restic") == "alex-backup")
        #expect(bucket("b2:alex-backup:restic") == "alex-backup")
        #expect(bucket("b2:alex-backup") == "alex-backup")
        #expect(bucket("/Volumes/Backup/restic") == nil)
        #expect(bucket("s3:s3.amazonaws.com") == nil)
    }

    @Test func loadsTheFileAndNotesWhetherItExists() throws {
        let folder = URL(filePath: "/tmp/bmc-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "config")
        #expect(!BackupConfig.load(from: file, home: URL(filePath: home)).found)
        try Data("RESTIC_HOST=\"from-file\"\nMIRROR_DIR=\"$HOME/m\"\nDATABASE_DIR=\"$HOME/d\"\n".utf8).write(to: file)
        let config = BackupConfig.load(from: file, home: URL(filePath: home + "/", directoryHint: .isDirectory))
        #expect(config.found && config.host == "from-file" && config.mirrorDirectory == "/Users/alex/m")
        #expect(config.databaseDirectory == "/Users/alex/d" && BackupConfig(home: home).databaseDirectory == nil)
    }

    @Test func describesDurations() {
        #expect(BackupConfig.describe("7d") == "7 days")
        #expect(BackupConfig.describe("1y6m") == "1 year 6 months")
        #expect(BackupConfig.describe("1h") == "1 hour")
        #expect(BackupConfig.describe("forever") == "forever")
        #expect(BackupConfig.describe("12") == "12")
    }
}
