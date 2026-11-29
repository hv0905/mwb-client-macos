# MWB Client macOS

# Build configuration
PROJECT = MWBClient.xcodeproj
SCHEME = MWBClient
CONFIG = Debug
BUILD_DIR = ./build
XCODEBUILD = xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" \
	-destination 'platform=macOS' \
	-derivedDataPath "$(BUILD_DIR)/DerivedData" \
	SYMROOT="$(BUILD_DIR)/Products"

.PHONY: build test package clean run open generate

generate:
	xcodegen generate

build:
	$(XCODEBUILD) -configuration "$(CONFIG)" build

test:
	$(XCODEBUILD) -configuration Debug -parallel-testing-enabled NO test

package:
	$(XCODEBUILD) -configuration Release 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO build
	@set -eu; \
		staging=$$(mktemp -d "$(BUILD_DIR)/dmg-staging.XXXXXX"); \
		trap 'rm -rf "$$staging"' EXIT; \
		ditto "$(BUILD_DIR)/Products/Release/MWBClient.app" "$$staging/MWBClient.app"; \
		ln -s /Applications "$$staging/Applications"; \
		hdiutil create -volname MWBClient -srcfolder "$$staging" -ov -format UDZO "$(BUILD_DIR)/MWBClient.dmg"

clean:
	rm -rf $(BUILD_DIR)

run: build
	open $(BUILD_DIR)/Products/$(CONFIG)/MWBClient.app

open:
	open $(BUILD_DIR)/Products/$(CONFIG)/MWBClient.app
