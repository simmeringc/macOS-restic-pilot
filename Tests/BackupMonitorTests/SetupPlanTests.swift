import Foundation
import Testing
@testable import BackupMonitor

@Suite struct SetupAnswersChecks {
    let home = URL(filePath: "/Users/alex")

    private func filled() -> SetupAnswers {
        var answers = SetupAnswers(host: "alex-air")
        answers.bucket = "alex-mac-backup"
        answers.keyID = "004a1b2c3d4e5f60000000001"
        answers.key = "K004secret"
        answers.password = "long enough password"
        answers.confirmation = answers.password
        return answers
    }

    @Test func buildsTheB2Repository() {
        var answers = filled()
        answers.endpoint = "https://s3.eu-central-003.backblazeb2.com/"
        #expect(answers.repository == "s3:s3.eu-central-003.backblazeb2.com/alex-mac-backup")
        answers.bucketFolder = "/macs/air/"
        #expect(answers.repository == "s3:s3.eu-central-003.backblazeb2.com/alex-mac-backup/macs/air")
        #expect(answers.needsStorageKey)
    }

    @Test func otherRepositoriesNeedNoKey() {
        var answers = filled()
        answers.storage = .other
        answers.otherRepository = " /Volumes/Backup/restic "
        answers.keyID = ""
        answers.key = ""
        #expect(answers.repository == "/Volumes/Backup/restic")
        #expect(!answers.needsStorageKey)
        #expect(answers.problems(for: .storage, home: home).isEmpty)
        answers.otherRepository = "Backup/restic"
        #expect(answers.problems(for: .storage, home: home).first?.contains("full path") == true)
    }

    @Test func aCompleteAnswerHasNoProblems() {
        #expect(filled().allProblems(home: home).isEmpty)
    }

    @Test func emptyStorageSaysWhatIsMissing() {
        var answers = SetupAnswers(host: "alex-air")
        answers.endpoint = ""
        let problems = answers.problems(for: .storage, home: home)
        #expect(problems.contains { $0.contains("endpoint") })
        #expect(problems.contains("Enter the bucket name."))
        #expect(problems.contains("Enter the key ID."))
        #expect(problems.contains("Enter the application key."))
    }

    @Test func aSavedKeyCanBeKept() {
        var answers = filled()
        answers.keyID = ""
        answers.key = ""
        answers.keySaved = true
        #expect(answers.problems(for: .storage, home: home).isEmpty)
    }

    @Test func checksBucketNames() {
        var answers = filled()
        answers.bucket = "my bucket"
        #expect(answers.problems(for: .storage, home: home).contains { $0.contains("6 to 63") })
        answers.bucket = "abc"
        #expect(!answers.problems(for: .storage, home: home).isEmpty)
    }

    @Test func checksPasswords() {
        var answers = filled()
        answers.password = "short"
        answers.confirmation = "short"
        #expect(answers.problems(for: .password, home: home).first?.contains("at least 10") == true)
        answers.password = "long enough password"
        answers.confirmation = "long enough passw0rd"
        #expect(answers.problems(for: .password, home: home) == ["The two passwords do not match."])
        answers.choice = .connect
        answers.password = ""
        #expect(answers.problems(for: .password, home: home) == ["Enter the repository's password."])
        answers.passwordSaved = true
        #expect(answers.problems(for: .password, home: home).isEmpty)
    }

    @Test func checksTheHostName() {
        var answers = filled()
        for bad in ["", "my mac", "-air", "air/2"] {
            answers.host = bad
            #expect(!answers.problems(for: .mac, home: home).isEmpty, "\(bad) should be refused")
        }
        for good in ["air", "Alexs-MacBook-Air", "studio.local", "mac_2"] {
            answers.host = good
            #expect(answers.problems(for: .mac, home: home).isEmpty, "\(good) should be allowed")
        }
    }

    @Test func checksChosenFolders() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "bm-folders-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appending(path: "Documents"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        var answers = filled()
        answers.wholeHome = false
        #expect(answers.problems(for: .folders, home: home).first?.contains("at least one") == true)
        answers.folders = ["Documents"]
        #expect(answers.problems(for: .folders, home: home).isEmpty)
        answers.folders = ["Documents", "Missing", "../elsewhere", "/etc"]
        let problems = answers.problems(for: .folders, home: home)
        #expect(problems.count == 3)
        #expect(problems.contains("~/Missing does not exist."))
        for name in ["#Invoices", " Project", "Project ", "Trailing\t", "Two\nLines"] {
            try FileManager.default.createDirectory(at: home.appending(path: name), withIntermediateDirectories: true)
            answers.folders = ["Documents", name]
            let errors = answers.problems(for: .folders, home: home)
            #expect(errors.count == 1)
            #expect(!errors.contains { $0.contains("does not exist") })
        }
        let loaded = SetupAnswers.from(config: BackupConfig(home: home.path), paths: " Project\nProject \n", excludes: nil)
        #expect(loaded.folders == [" Project", "Project "])
        #expect(loaded.problems(for: .folders, home: home).count == 2)
        let empty = SetupAnswers.from(config: BackupConfig(home: home.path), paths: "# comment\n", excludes: nil)
        #expect(!empty.wholeHome)
        #expect(!empty.problems(for: .folders, home: home).isEmpty)
    }

    @Test func checksTheSchedule() {
        var answers = filled()
        answers.intervalMinutes = 240
        answers.watchdogHours = 3
        #expect(answers.problems(for: .schedule, home: home).first?.contains("longer than the time between backups") == true)
        answers.watchdogHours = 9
        #expect(answers.problems(for: .schedule, home: home).isEmpty)
        answers.keepDailyDays = 3
        #expect(answers.problems(for: .schedule, home: home).first?.contains("at least as long") == true)
    }

    @Test func checksPatternsEvenForWholeHome() {
        var answers = filled()
        answers.excludes = "# notes\n*.tmp\n!**/[a-z].txt\n"
        #expect(answers.problems(for: .folders, home: home).isEmpty)
        answers.excludes += "[unclosed\ntrailing\\\n"
        for wholeHome in [true, false] {
            answers.wholeHome = wholeHome
            let errors = answers.problems(for: .folders, home: home)
            #expect(errors.contains { $0.contains("[unclosed") })
            #expect(errors.contains { $0.contains("trailing\\") })
        }
    }

    @Test func validatesMonthlyCheckFormatsAndBounds() {
        for value in ["5%", "0.1%", "100%", "100.0%", "1/10", "1/1", "10/10", "500M", "1", "2K", "1G", "2T"] {
            #expect(SetupAnswers.checkSubsetProblem(value) == nil, "\(value)")
        }
        for value in ["0%", "0.05%", "100.1%", "100.0000000000000001%", "0.0999999999999999999%",
                      ".1%", "0/5", "6/5", "1/0", "0", "0M", "abc", "1m", "5%\n", "-2", ""] {
            #expect(SetupAnswers.checkSubsetProblem(value) != nil, "\(value)")
        }
        let config = BackupConfig(values: ["CHECK_SUBSET": "0%"], home: home.path)
        var answers = SetupAnswers.from(config: config, paths: ".", excludes: "")
        #expect(!answers.setupProblems(for: .schedule, home: home).isEmpty)
        answers.checkSubset = "0500M"
        #expect(answers.setupProblems(for: .schedule, home: home).isEmpty)
        let values = answers.configValues(home: home.path, resticBinary: config.resticBinary, passwordFile: nil)
        #expect(values.contains { $0 == ("CHECK_SUBSET", "500M") })
    }

    @Test func recoverySkipsBackupChoicesButRequiresConnectionAndHost() {
        var answers = filled()
        answers.wholeHome = false
        answers.watchdogHours = 0
        #expect(!answers.allProblems(home: home).isEmpty)
        answers.choice = .recover
        #expect(answers.allProblems(home: home).isEmpty)
        answers.password = ""
        #expect(!answers.allProblems(home: home).isEmpty)
        answers.usesPasswordFile = true
        #expect(answers.allProblems(home: home).isEmpty)
        answers.host = " "
        #expect(answers.allProblems(home: home).first?.contains("previous") == true)
        answers.choice = .create
        #expect(!answers.problems(for: .password, home: home).isEmpty)
    }

    @Test func writesTheSettingsFiles() {
        var answers = filled()
        #expect(answers.backupPathsText.hasSuffix("\n.\n"))
        answers.wholeHome = false
        answers.folders = ["Documents", "Pictures"]
        #expect(answers.backupPathsText.hasSuffix("\nDocuments\nPictures\n"))
        let values = Dictionary(uniqueKeysWithValues: answers.configValues(home: "/Users/alex", resticBinary: "/opt/homebrew/bin/restic", passwordFile: nil))
        #expect(values["RESTIC_HOST"] == "alex-air")
        #expect(values["KEEP_HOURLY"] == "7d")
        #expect(values["BACKUP_INTERVAL_MINUTES"] == "60")
        #expect(values["RESTIC_PASSWORD_FILE"] == nil)
    }

    @Test func readsSettingsBackForEditing() {
        let text = """
        RESTIC_REPOSITORY="s3:s3.us-west-001.backblazeb2.com/alex-mac-backup/air"
        RESTIC_HOST="alex-air"
        KEEP_HOURLY="2w"
        KEEP_DAILY="1y6m"
        BACKUP_INTERVAL_MINUTES="30"
        """
        let config = BackupConfig(values: BackupConfig.parse(text, home: "/Users/alex"), home: "/Users/alex")
        let answers = SetupAnswers.from(config: config, paths: "# folders\nDocuments\nPictures\n", excludes: "*.tmp\n")
        #expect(answers.storage == .b2)
        #expect(answers.endpoint == "s3.us-west-001.backblazeb2.com")
        #expect(answers.bucket == "alex-mac-backup" && answers.bucketFolder == "air")
        #expect(answers.repository == config.repository)
        #expect(!answers.wholeHome && answers.folders == ["Documents", "Pictures"])
        #expect(answers.keepAllDays == 14 && answers.keepDailyDays == 545)
        #expect(answers.intervalMinutes == 30)
        #expect(SetupAnswers.from(config: config, paths: ".\n", excludes: nil).wholeHome)
    }

    @Test func durationsInDays() {
        #expect(SetupAnswers.days("7d") == 7)
        #expect(SetupAnswers.days("12w") == 84)
        #expect(SetupAnswers.days("1y") == 365)
        #expect(SetupAnswers.days("48h") == 2)
        #expect(SetupAnswers.days("1d1h") == 2)
        #expect(SetupAnswers.days("12h") == 1)
        #expect(SetupAnswers.days("") == nil)
        #expect(SetupAnswers.days("\(Int.max)y") == nil)
    }

    @Test func rerunningSetupPreservesCustomRetentionUntilEdited() {
        let config = BackupConfig(values: ["KEEP_HOURLY": "24h", "KEEP_DAILY": "1y6m"], home: home.path)
        var answers = SetupAnswers.from(config: config, paths: ".\n", excludes: "")
        func retention(_ answers: SetupAnswers) -> [String: String] {
            Dictionary(uniqueKeysWithValues: answers.configValues(home: home.path, resticBinary: config.resticBinary, passwordFile: nil))
        }
        answers.intervalMinutes = 30
        #expect(retention(answers)["KEEP_HOURLY"] == "24h")
        #expect(retention(answers)["KEEP_DAILY"] == "1y6m")
        answers.keepAllDays += 1
        #expect(retention(answers)["KEEP_HOURLY"] == "2d")
        #expect(retention(answers)["KEEP_DAILY"] == "1y6m")
    }

    @Test func suggestsStrongPasswords() {
        let password = SetupAnswers.suggestedPassword()
        #expect(password.count == 29)
        #expect(password.split(separator: "-").count == 5)
        #expect(password != SetupAnswers.suggestedPassword())
    }
}

@Suite struct ConfigFileWriting {
    let home = "/Users/alex"
    let text = """
    # Where the backup goes.
    RESTIC_REPOSITORY="s3:s3.us-west-004.backblazeb2.com/my-backup-bucket"

    # The host name.
    RESTIC_HOST="my-mac"
    KEEP_HOURLY="7d"

    """

    @Test func changesLinesInPlaceAndKeepsComments() throws {
        let updated = try ConfigWriter.update(text, with: [("RESTIC_HOST", "alex-air"), ("KEEP_HOURLY", "7d")], home: home)
        #expect(updated == text.replacingOccurrences(of: "RESTIC_HOST=\"my-mac\"", with: "RESTIC_HOST=\"alex-air\""))
    }

    @Test func addsMissingKeysAtTheEnd() throws {
        let updated = try ConfigWriter.update(text, with: [("RESTIC_PASSWORD_FILE", "/Users/alex/.config/backup-monitor/password")], home: home)
        #expect(updated.hasSuffix("# Set by macOS Restic Pilot.\nRESTIC_PASSWORD_FILE=\"$HOME/.config/backup-monitor/password\"\n"))
        let values = BackupConfig.parse(updated, home: home)
        #expect(values["RESTIC_PASSWORD_FILE"] == "/Users/alex/.config/backup-monitor/password")
    }

    @Test func leavesAnUnchangedFileAlone() throws {
        #expect(try ConfigWriter.update(text, with: [("RESTIC_HOST", "my-mac")], home: home) == text)
    }

    @Test func refusesValuesTheShellWouldExpand() {
        for bad in ["a\"b", "$(rm)", "`x`", "back\\slash", "two\nlines"] {
            #expect(throws: ConfigWriter.Failure.self) { try ConfigWriter.update(text, with: [("RESTIC_HOST", bad)], home: home) }
        }
    }
}

@Suite struct SetupMessages {
    @Test func explainsResticErrors() {
        #expect(SetupRunner.explain("Fatal: wrong password or no key found", choice: .connect).contains("password does not open"))
        #expect(SetupRunner.explain("Fatal: create key in repository at s3:x failed: repository master key and config already initialized", choice: .create)
            .contains("already a backup repository"))
        #expect(SetupRunner.explain("Fatal: unable to open config file: Stat: The Access Key Id you provided does not exist in our records. InvalidAccessKeyId", choice: .connect)
            .contains("refused the key"))
        #expect(SetupRunner.explain("Fatal: unable to open repository at s3:x: dial tcp: lookup s3.nowhere: no such host", choice: .connect)
            .contains("could not be reached"))
        #expect(SetupRunner.explain("Fatal: unable to open config file: stat /tmp/repo/config: no such file or directory\nIs there a repository at the following location?", choice: .connect)
            .contains("No backup repository was found"))
        #expect(SetupRunner.explain("something new", choice: .create) == "restic could not create the repository.")
    }

    @Test func keychainCommandQuotesTheSecret() {
        let command = KeychainStore.saveCommand(#"pa"ss\word with spaces"#, service: "restic-data-repo", account: "operator")
        #expect(command == #"add-generic-password -a "operator" -s "restic-data-repo" -w "pa\"ss\\word with spaces""# + "\n")
    }

    @Test func deleteCommandTargetsOnlyTheQuotedAccountAndService() {
        let command = KeychainStore.deleteCommand(service: #"test\service"2"#, account: #"an "operator""#)
        #expect(command == #"delete-generic-password -a "an \"operator\"" -s "test\\service\"2""# + "\n")
    }

    @Test func describesSchedules() {
        #expect(BackupConfig.describeInterval(60) == "every hour")
        #expect(BackupConfig.describeInterval(30) == "every 30 minutes")
        #expect(BackupConfig.describeInterval(240) == "every 4 hours")
        #expect(BackupConfig.describeInterval(1440) == "once a day")
        #expect(BackupConfig.intervalLength(60) == "an hour")
        #expect(BackupConfig.intervalLength(120) == "2 hours")
    }

    @Test func readsTheScheduleFromTheSettings() {
        func interval(_ value: String) -> Int {
            BackupConfig(values: ["BACKUP_INTERVAL_MINUTES": value], home: "/Users/alex").backupIntervalMinutes
        }
        #expect(interval("30") == 30)
        #expect(interval("2") == 60)
        #expect(interval("soon") == 60)
    }

    @Test func healthFollowsTheSchedule() {
        let now = Date.now
        func health(ago hours: Double, interval: Double) -> BackupModel.Health {
            BackupModel.health(isBackingUp: false, lastBackupRun: nil, lastSuccess: now.addingTimeInterval(-hours * 3600), hasRuns: true,
                               interval: interval * 3600, watchdog: 3 * 3600, now: now)
        }
        #expect(health(ago: 2, interval: 1) == .late)
        #expect(health(ago: 2, interval: 4) == .healthy)
        #expect(health(ago: 7, interval: 4) == .late)
        #expect(health(ago: 9, interval: 4) == .failing)
    }
}
