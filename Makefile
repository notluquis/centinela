# Centinela is built with SwiftPM and the app bundle is assembled here, by hand.
#
# There is no `.xcodeproj` on purpose. A `project.pbxproj` is a generated file tens of thousands
# of lines long that nobody reviews in a diff and that conflicts just from opening it. For an app
# with one binary and no extensions, `swift build` plus a few lines of `Makefile` do the same and
# can be read end to end.

# The compiler resolves to the toolchain's REAL binary, not to whatever `swift` is on PATH.
#
# With swiftly installed, `~/.swiftly/bin/swift` is a proxy that picks the toolchain at run time.
# Under `make` that decision comes out differently than under an interactive shell: SwiftPM ends
# up compiling the manifest with `/Library/Developer/CommandLineTools/usr/bin/swiftc`, whose
# `PackageDescription` does not know `swiftLanguageMode`, and `Package.swift` fails to parse with
# an error that mentions none of this. Asking swiftly where the toolchain lives takes the proxy
# out of the picture.
SWIFTLY   := $(shell command -v swiftly 2>/dev/null)
TOOLCHAIN := $(if $(SWIFTLY),$(shell $(SWIFTLY) use --print-location 2>/dev/null))
SWIFT     ?= $(if $(TOOLCHAIN),$(TOOLCHAIN)/usr/bin/swift,swift)

# Which SDK the binary says it was built with, and macOS believes it: below 26 the system's
# controls get the look from before Liquid Glass. swiftly's toolchain hands the linker a `--sysroot`, which clang
# does not read the version from, so it stamped the deployment target instead: `sdk 14.0`,
# measured, against 26.2 with this set. `make app` checks the stamp.
SDKROOT ?= $(shell xcrun --show-sdk-path 2>/dev/null)
export SDKROOT
# Swift 6.4 changed SwiftPM's build engine, and the new one keeps `SDKROOT` from the linker: back
# to `sdk 14.0`, measured. `-isysroot` is the spelling clang does read the version from.
LINK_SDK := $(if $(SDKROOT),-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc $(SDKROOT))

# swiftlint needs `sourcekitdInProc.framework`, which it only looks for inside Xcode. With a
# swiftly toolchain it has to be pointed at it by hand or it dies with a dlopen `Fatal error`.
SOURCEKIT := $(if $(TOOLCHAIN),$(TOOLCHAIN)/usr/lib)

# Where SwiftPM unpacked Sparkle's XCFramework. Resolved rather than hardcoded so it survives a
# version bump.
#
# `=` and NOT `:=`: an immediate assignment is evaluated when the Makefile is PARSED, which is
# before `swift build` has downloaded the artifact. On a machine that already had it the variable
# was fine and on a clean CI runner it came out empty, so the recipe ran `cp -R "" …`. Lazy
# assignment evaluates it when the recipe actually uses it, by which time `build` has run.
SPARKLE        = $(shell find .build/artifacts -maxdepth 5 -name Sparkle.framework -type d 2>/dev/null | head -1)

APP           := Centinela
BUNDLE_ID     := cl.bioalergia.centinela
VERSION       ?= $(shell git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' | grep . || echo 0.0.0)
BUILD         ?= $(shell git rev-list --count HEAD 2>/dev/null || echo 1)
CONFIG        ?= release
BUILD_DIR     := .build/$(CONFIG)
APP_DIR       := build/$(APP).app
# The signing identity. This is not cosmetic: with an ad-hoc signature the app's designated
# requirement is literally its code hash, so every build looks like a different application to the
# Keychain and macOS asks the user for their password on every update. Measured: the same read took
# 23 ms from the build that wrote the item and 7709 ms from a rebuild, the gap being the dialog.
#
# A self-signed certificate makes the requirement identity-based instead:
#
#     designated => identifier "cl.bioalergia.centinela" and certificate root = H"303ec746…"
#
# which is stable across builds. Measured after switching: 25 ms, 18 ms, 18 ms, and no dialog.
# See SECURITY.md for how to create one. Falls back to ad-hoc when it is not installed, which
# builds and runs fine and only costs the Keychain prompt.
SIGNING_NAME  ?= Centinela Signing
IDENTITY      ?= $(shell security find-identity -v -p codesigning 2>/dev/null | grep -q "$(SIGNING_NAME)" && echo "$(SIGNING_NAME)" || echo "-")

.PHONY: build app run test lint clean install toolchain screenshot dmg

toolchain:
	@echo "swift: $(SWIFT)"
	@$(SWIFT) --version | head -1

build:
	$(SWIFT) build -c $(CONFIG) $(LINK_SDK)

test:
	$(SWIFT) test

lint:
	@command -v swiftlint >/dev/null 2>&1 || { \
		echo "swiftlint is not installed: brew install swiftlint"; \
		echo "(this used to skip silently, which is how 80 violations reached CI)"; \
		exit 1; \
	}
	DYLD_FRAMEWORK_PATH="$(SOURCEKIT)" swiftlint lint --quiet --strict

app: build
	rm -rf $(APP_DIR)
	mkdir -p $(APP_DIR)/Contents/MacOS $(APP_DIR)/Contents/Resources
	cp $(BUILD_DIR)/$(APP) $(APP_DIR)/Contents/MacOS/$(APP)
	@stamped="$$(otool -l $(APP_DIR)/Contents/MacOS/$(APP) | awk '$$1 == "sdk" { print $$2; exit }')"; \
	wanted="$$(xcrun --show-sdk-version)"; \
	[ "$$stamped" = "$$wanted" ] || { \
		echo "The binary says SDK $$stamped and was built with $$wanted: macOS would draw its controls in the old style."; \
		echo "A build cached from before is not linked again when only the SDK changes: make clean, and repeat."; \
		exit 1; }
	sed -e 's/__VERSION__/$(VERSION)/' -e 's/__BUILD__/$(BUILD)/' \
		Resources/Info.plist > $(APP_DIR)/Contents/Info.plist
	# `swift build` leaves the target's resource bundle next to the binary; if it exists it has
	# to travel inside the app bundle or `Bundle.module` will not find it at run time.
	@if [ -d "$(BUILD_DIR)/$(APP)_$(APP).bundle" ]; then \
		cp -R "$(BUILD_DIR)/$(APP)_$(APP).bundle" $(APP_DIR)/Contents/Resources/; \
	fi
	cp -R Resources/*.lproj $(APP_DIR)/Contents/Resources/
	cp Resources/Centinela.icns $(APP_DIR)/Contents/Resources/
	# Sparkle's licence travels with Sparkle. It is MIT, and MIT asks that the notice be included
	# in "all copies or substantial portions of the Software" — shipping the framework inside this
	# bundle without it is the one condition that licence sets, unmet. Resolved from the artifact
	# rather than vendored, so a version bump cannot leave a stale notice behind.
	@sparkle_license=$$(find .build/artifacts -maxdepth 4 -iname 'LICENSE*' -path '*[Ss]parkle*' | head -1); \
	if [ -n "$$sparkle_license" ]; then \
		cp "$$sparkle_license" $(APP_DIR)/Contents/Resources/Sparkle-LICENSE.txt; \
	else \
		echo "error: Sparkle's licence was not found; the bundle would ship it without one" >&2; \
		exit 1; \
	fi
	# Sparkle travels inside the bundle. It arrives ad-hoc signed from its own project, which is
	# consistent with how this app is signed.
	mkdir -p $(APP_DIR)/Contents/Frameworks
	@test -n "$(SPARKLE)" || { echo "Sparkle.framework not found under .build/artifacts. Run 'swift package resolve'."; exit 1; }
	cp -R "$(SPARKLE)" $(APP_DIR)/Contents/Frameworks/
	# `swift build` writes an rpath pointing at the build directory, which does not exist on
	# anyone else's machine. Without this the app launches to a dyld error about Sparkle.
	install_name_tool -add_rpath @executable_path/../Frameworks $(APP_DIR)/Contents/MacOS/$(APP) 2>/dev/null || true
	# Signed from the inside out. `--deep` is discouraged by Apple and gets the nested XPC
	# services wrong; each piece is signed in order instead.
	codesign --force --options runtime --sign "$(IDENTITY)" \
		$(APP_DIR)/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/*.xpc
	codesign --force --options runtime --sign "$(IDENTITY)" \
		$(APP_DIR)/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app
	codesign --force --options runtime --sign "$(IDENTITY)" \
		$(APP_DIR)/Contents/Frameworks/Sparkle.framework
	codesign --force --options runtime --entitlements Centinela.entitlements \
		--sign "$(IDENTITY)" $(APP_DIR)
	@echo "Done: $(APP_DIR) (version $(VERSION), build $(BUILD), signature '$(IDENTITY)')"

run: app
	open $(APP_DIR)

install: app
	rm -rf /Applications/$(APP).app
	cp -R $(APP_DIR) /Applications/
	@echo "Installed at /Applications/$(APP).app"

# Regenerates the README image. Compiles `Tools/screenshot.swift` against the app's own sources
# rather than duplicating the panel, so an image that stops matching the UI is a compile error
# rather than a picture that quietly lies.
#
# `CentinelaApp.swift` is excluded because the tool brings its own `@main`, and `CentinelaCore` is
# linked from its object file, where SwiftPM leaves it from Swift 6.4 on.
screenshot: build
	@SDK="$$(xcrun --show-sdk-path)"; \
	APPSRC="$$(ls Sources/Centinela/*.swift | grep -v CentinelaApp.swift)"; \
	$(TOOLCHAIN)/usr/bin/swiftc -O -sdk "$$SDK" -target arm64-apple-macos14.0 \
	  -I $(BUILD_DIR) -L $(BUILD_DIR) -F $(BUILD_DIR) -framework Sparkle \
	  -Xlinker -rpath -Xlinker "$(PWD)/$(BUILD_DIR)" \
	  $$APPSRC Tools/screenshot.swift $(BUILD_DIR)/CentinelaCore.o -o $(BUILD_DIR)/screenshot
	$(BUILD_DIR)/screenshot docs/panel.png

# A disk image for people, next to the zip Sparkle updates from.
#
# The zip stays the update artifact: Sparkle reads it from the appcast and a DMG would only add a
# mount step to something nobody watches. The DMG is for the first install, where "drag this onto
# that" is a picture and "unzip, then move it to Applications" is instructions.
#
# UDZO is the compressed read-only format; the Applications symlink is what makes the window a
# drag target rather than a folder.
# NOT `dmg: app`. That rebuilds and re-signs the bundle, so in the release workflow the disk
# image would carry a copy assembled AFTER the guards that check the signature had already run:
# the guards would be vouching for one artifact and the download would be another. That guard
# exists because a release once went out ad-hoc signed and nobody noticed.
dmg:
	@test -d $(APP_DIR) || { echo "error: $(APP_DIR) is not there. Run 'make app' first, or 'make app dmg'." >&2; exit 1; }
	rm -rf build/dmg build/$(APP).dmg
	mkdir -p build/dmg
	cp -R $(APP_DIR) build/dmg/
	ln -s /Applications build/dmg/Applications
	@# `diskutil image create` on macOS 26 and newer; `hdiutil create` says of itself that it is
	@# deprecated and names this as the replacement. The fallback is not ceremony: `diskutil
	@# image create` does not exist before 26, and this project builds on 14.
	@if diskutil image create from --help >/dev/null 2>&1; then \
		diskutil image create from --format UDZO --volumeName "$(APP)" build/dmg build/$(APP).dmg; \
	else \
		hdiutil create -volname "$(APP)" -srcfolder build/dmg -ov -format UDZO build/$(APP).dmg; \
	fi
	@rm -rf build/dmg
	@echo "Done: build/$(APP).dmg"

clean:
	rm -rf .build build
