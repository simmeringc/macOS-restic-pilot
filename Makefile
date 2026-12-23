# macOS Restic Pilot. Everything here works on a clone; nothing needs Xcode's project files.
.PHONY: build test app dmg install update status uninstall

build:            ## Compile the app
	swift build -c release --product BackupMonitor

test:             ## Unit tests, the installer test and the script tests
	swift test
	backup/tests/install-test.sh
	backup/tests/script-test.sh
	backup/tests/mirror-test.sh
	backup/tests/database-test.sh
	backup/tests/secondary-test.sh

app:              ## Build and install ~/Applications/macOS Restic Pilot.app, then open it
	scripts/build-app.sh

dmg:              ## Build a release app and a drag-to-Applications disk image in dist/
	scripts/package.sh

install update:   ## Install or update the backup scripts and launchd jobs
	backup/install.sh install

status:           ## Show what is installed and whether it matches this copy
	backup/install.sh status

uninstall:        ## Unload the jobs and remove the scripts (keeps settings, logs and Keychain items)
	backup/install.sh uninstall
