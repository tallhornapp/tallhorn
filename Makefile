# Bison: local build, test, and the notarized disk image people download. `make` lists the targets.
#
# `make dmg` signs with the team in app/config/Team.local.xcconfig (not in Git) and the Apple ID signed in to Xcode.
# Releases are built by GitHub (docs/release/ci.md). BUILD_NUMBER=… overrides the build number (default: a UTC
# timestamp).

export BUILD_NUMBER

SCRIPTS := app/scripts
PROJECT := app/Bison.xcodeproj
DD := app/build/dd
# Packages resolve only to the versions in the tracked Package.resolved inside the generated project.
PINNED := -onlyUsePackageVersionsFromResolvedFile

.DEFAULT_GOAL := help
.PHONY: help bootstrap project build run test test-integration test-ui test-all test-swiftpm coverage spec-coverage \
	lint format strings strings-check strings-types dmg version bump acknowledgements

help: ## List the targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  \033[1m%-18s\033[0m %s\n", $$1, $$2}'

bootstrap: ## Install tools, build the C libraries if missing, generate the Xcode project
	$(SCRIPTS)/bootstrap.sh

project: ## Regenerate app/Bison.xcodeproj from project.yml
	xcodegen generate --spec app/project.yml

build: ## Debug build of the app
	xcodebuild -project $(PROJECT) -scheme Bison $(PINNED) -derivedDataPath $(DD) build

run: build ## Build and open the app in demo mode (sample catalog, isolated data)
	open -n --env BISON_UI_TEST=1 --env BISON_SAMPLE_CATALOG=1 $(DD)/Build/Products/Debug/Tallhorn.app

test: ## Package tests (unit + snapshot), no MongoDB
	$(SCRIPTS)/test.sh unit

test-integration: ## Package tests plus integration tests against a real mongod
	$(SCRIPTS)/test.sh integration

test-ui: ## XCUITest E2E (takes over the mouse and keyboard for about a minute)
	$(SCRIPTS)/test.sh ui

test-all: ## Integration + UI tests, coverage gate and spec coverage
	$(SCRIPTS)/test.sh all

test-swiftpm: ## Package tests + coverage gate through `swift test` only
	$(SCRIPTS)/test.sh swiftpm

coverage: ## Re-run the coverage gate on existing results
	$(SCRIPTS)/test.sh coverage

spec-coverage: ## List SPEC IDs without tests
	$(SCRIPTS)/spec-coverage.sh

lint: ## swift-format lint (strict)
	xcrun swift-format lint --strict --recursive --configuration app/.swift-format app/Apps app/Packages app/Tools

format: ## swift-format in place
	xcrun swift-format format --in-place --recursive --configuration app/.swift-format app/Apps app/Packages app/Tools

strings: ## Regenerate app/Generated/Localizable.xcstrings from app/Localizations/*.json (and SuiteKit's)
	cd app && swift run --package-path Tools/BuildStrings build-strings

strings-check: ## Check the catalog is current, the code matches en.json (no bare Text("…") literals), and translations keep their placeholders
	cd app && swift run --package-path Tools/BuildStrings build-strings check

strings-types: ## Build with string extraction and check every placeholder's type against en.json (slower: a full build)
	xcodebuild -project $(PROJECT) -scheme Bison $(PINNED) -derivedDataPath app/build/loc build -quiet SWIFT_EMIT_LOC_STRINGS=YES
	cd app && swift run --package-path Tools/BuildStrings build-strings check-types build/loc

dmg: ## Maintainer: The download: signed, notarized disk image and latest.json in app/build/release-dmg; publishes nothing
	$(SCRIPTS)/release.sh dmg

version: ## Print the current version
	@$(SCRIPTS)/bump-version.sh

bump: ## Bump the version: make bump [part=patch|minor|major] or make bump v=1.2.3
	@$(SCRIPTS)/bump-version.sh $(or $(v),$(part),patch)

acknowledgements: ## Regenerate the Acknowledgements after bumping a vendored library
	app/scripts/acknowledgements.py
