VERSION      := 1.0.0
BUNDLE_ID    := com.gabriel.slimshot
NOTARY_PROFILE ?= apple-notary

BUILD_DIR    := build
DIST_DIR     := dist
LOCAL_APP    := $(HOME)/Applications/SlimShot.app
PLIST_LAUNCH := $(HOME)/Library/LaunchAgents/$(BUNDLE_ID).plist

ARCH := $(shell uname -m)
ifeq ($(ARCH),arm64)
    ARCH_CFLAGS := -mcpu=apple-m1
    DEFAULT_PREFIX := /opt/homebrew
else
    ARCH_CFLAGS := -march=x86-64
    DEFAULT_PREFIX := /usr/local
endif

BREW_PREFIX := $(shell brew --prefix 2>/dev/null || echo $(DEFAULT_PREFIX))
PKG_CFLAGS  := $(shell pkg-config --cflags libavformat libavcodec libswresample libavutil x264 2>/dev/null || echo "-I$(BREW_PREFIX)/include")
PKG_LIBS    := $(shell pkg-config --libs libavformat libavcodec libswresample libavutil x264 2>/dev/null || echo "-L$(BREW_PREFIX)/lib -lavformat -lavcodec -lswresample -lavutil -lx264")

CFLAGS  := -O3 $(ARCH_CFLAGS) $(PKG_CFLAGS)
LDFLAGS := -L$(BREW_PREFIX)/lib -Xlinker -rpath -Xlinker $(BREW_PREFIX)/lib $(PKG_LIBS) -lpthread
FRAMEWORKS := -framework AppKit -framework CoreGraphics -framework QuartzCore -framework CoreAudio -framework CoreVideo -framework ServiceManagement

# Identity auto-detection:
# - Local dev builds prefer "Apple Development:" (persists TCC permissions without release prompts)
# - Release builds (RELEASE=1 / make release) prefer "Developer ID Application:" + "Developer ID Installer:"
APPLE_DEV_ID := $(shell security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $$2; exit}')
DEV_ID_APP   := $(shell security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $$2; exit}')
DEV_ID_PKG   := $(shell security find-identity -v -p basic 2>/dev/null | awk -F'"' '/Developer ID Installer:/ {print $$2; exit}')

ifeq ($(RELEASE),1)
    APP_SIGN_ID ?= $(if $(DEV_ID_APP),$(DEV_ID_APP),$(if $(APPLE_DEV_ID),$(APPLE_DEV_ID),-))
    SIGN_TIMESTAMP := $(if $(filter -,$(APP_SIGN_ID)),,--timestamp)
else
    APP_SIGN_ID ?= $(if $(APPLE_DEV_ID),$(APPLE_DEV_ID),$(if $(DEV_ID_APP),$(DEV_ID_APP),-))
    SIGN_TIMESTAMP :=
endif
PKG_SIGN_ID ?= $(DEV_ID_PKG)

SRCS_SWIFT := src/main.swift
OBJS       := $(BUILD_DIR)/engine.o $(BUILD_DIR)/sysaudio.o
ICON_ICNS  := assets/AppIcon.icns

.PHONY: all icon build install standalone dmg notarize-dmg release-dmg pkg sign-pkg notarize release clean

all: build

$(ICON_ICNS): scripts/generate_icon.swift
	swift scripts/generate_icon.swift assets

icon: $(ICON_ICNS)

$(BUILD_DIR)/engine.o: src/engine.c src/engine.h
	mkdir -p "$(BUILD_DIR)"
	clang $(CFLAGS) -c src/engine.c -o "$(BUILD_DIR)/engine.o"

$(BUILD_DIR)/sysaudio.o: src/sysaudio.m src/sysaudio.h
	mkdir -p "$(BUILD_DIR)"
	clang -O3 $(ARCH_CFLAGS) -fobjc-arc -c src/sysaudio.m -o "$(BUILD_DIR)/sysaudio.o"

build: $(OBJS) $(ICON_ICNS)
	mkdir -p "$(BUILD_DIR)/SlimShot.app/Contents/MacOS" "$(BUILD_DIR)/SlimShot.app/Contents/Resources"
	cp src/Info.plist "$(BUILD_DIR)/SlimShot.app/Contents/Info.plist"
	cp "$(ICON_ICNS)" "$(BUILD_DIR)/SlimShot.app/Contents/Resources/AppIcon.icns"
	cp scripts/uninstall.sh "$(BUILD_DIR)/SlimShot.app/Contents/Resources/uninstall.sh"
	chmod 755 "$(BUILD_DIR)/SlimShot.app/Contents/Resources/uninstall.sh"
	/usr/bin/swiftc -O $(SRCS_SWIFT) $(OBJS) -import-objc-header src/bridge.h $(LDFLAGS) $(FRAMEWORKS) -o "$(BUILD_DIR)/SlimShot.app/Contents/MacOS/SlimShot"
	codesign --force --sign "$(APP_SIGN_ID)" --identifier "$(BUNDLE_ID)" "$(BUILD_DIR)/SlimShot.app"

# Local developer install into ~/Applications + ~/.local/bin + ~/Library/LaunchAgents (uses self-contained bundle so 'brew upgrade ffmpeg' never breaks it)
install: standalone
	mkdir -p "$(HOME)/Applications" "$(HOME)/.local/bin" "$(HOME)/Library/LaunchAgents"
	rm -rf "$(LOCAL_APP)"
	cp -R "$(BUILD_DIR)/dist-app/SlimShot.app" "$(LOCAL_APP)"
	cp scripts/slimshot-cli "$(HOME)/.local/bin/slimshot"
	chmod 755 "$(HOME)/.local/bin/slimshot"
	printf '%s\n' \
		'<?xml version="1.0" encoding="UTF-8"?>' \
		'<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
		'<plist version="1.0">' \
		'<dict>' \
		'    <key>Label</key><string>$(BUNDLE_ID)</string>' \
		'    <key>ProgramArguments</key><array><string>$(LOCAL_APP)/Contents/MacOS/SlimShot</string></array>' \
		'    <key>RunAtLoad</key><true/>' \
		'    <key>KeepAlive</key><true/>' \
		'    <key>ProcessType</key><string>Interactive</string>' \
		'</dict>' \
		'</plist>' > "$(PLIST_LAUNCH)"
	-launchctl bootout gui/$$(id -u)/$(BUNDLE_ID) 2>/dev/null || true
	sleep 0.3
	launchctl bootstrap gui/$$(id -u) "$(PLIST_LAUNCH)" || true
	launchctl kickstart -k gui/$$(id -u)/$(BUNDLE_ID)

# Self-contained app bundle with all FFmpeg + x264 dylibs relocated into Contents/Frameworks and signed inside-out
standalone: $(OBJS) $(ICON_ICNS)
	rm -rf "$(BUILD_DIR)/dist-app"
	mkdir -p "$(BUILD_DIR)/dist-app/SlimShot.app/Contents/MacOS" "$(BUILD_DIR)/dist-app/SlimShot.app/Contents/Resources"
	cp src/Info.plist "$(BUILD_DIR)/dist-app/SlimShot.app/Contents/Info.plist"
	cp "$(ICON_ICNS)" "$(BUILD_DIR)/dist-app/SlimShot.app/Contents/Resources/AppIcon.icns"
	cp scripts/uninstall.sh "$(BUILD_DIR)/dist-app/SlimShot.app/Contents/Resources/uninstall.sh"
	chmod 755 "$(BUILD_DIR)/dist-app/SlimShot.app/Contents/Resources/uninstall.sh"
	/usr/bin/swiftc -O $(SRCS_SWIFT) $(OBJS) -import-objc-header src/bridge.h $(LDFLAGS) $(FRAMEWORKS) -o "$(BUILD_DIR)/dist-app/SlimShot.app/Contents/MacOS/SlimShot"
	python3 scripts/bundle_dylibs.py "$(BUILD_DIR)/dist-app/SlimShot.app" "$(BREW_PREFIX)/lib"
	for dylib in "$(BUILD_DIR)/dist-app/SlimShot.app/Contents/Frameworks/"*.dylib; do \
		codesign --force --options runtime $(SIGN_TIMESTAMP) --sign "$(APP_SIGN_ID)" "$$dylib"; \
	done
	codesign --force --options runtime $(SIGN_TIMESTAMP) --entitlements packaging/entitlements.plist --sign "$(APP_SIGN_ID)" --identifier "$(BUNDLE_ID)" "$(BUILD_DIR)/dist-app/SlimShot.app"
	codesign --verify --deep --strict "$(BUILD_DIR)/dist-app/SlimShot.app"

# Build drag-to-Applications .dmg (only requires Developer ID Application cert)
dmg: standalone
	mkdir -p "$(DIST_DIR)"
	rm -rf "$(BUILD_DIR)/dmg-stage" "$(DIST_DIR)/SlimShot-$(VERSION).dmg"
	mkdir -p "$(BUILD_DIR)/dmg-stage"
	ditto "$(BUILD_DIR)/dist-app/SlimShot.app" "$(BUILD_DIR)/dmg-stage/SlimShot.app"
	ln -s /Applications "$(BUILD_DIR)/dmg-stage/Applications"
	hdiutil create -volname "SlimShot" -srcfolder "$(BUILD_DIR)/dmg-stage" -ov -format UDZO "$(DIST_DIR)/SlimShot-$(VERSION).dmg"
	rm -rf "$(BUILD_DIR)/dmg-stage"
	@if [ "$(APP_SIGN_ID)" != "-" ] && [ "$(RELEASE)" = "1" ]; then \
		codesign --force --timestamp --sign "$(APP_SIGN_ID)" "$(DIST_DIR)/SlimShot-$(VERSION).dmg"; \
	fi

notarize-dmg:
	xcrun notarytool submit "$(DIST_DIR)/SlimShot-$(VERSION).dmg" --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple "$(DIST_DIR)/SlimShot-$(VERSION).dmg"
	spctl -a -vv -t open --context context:primary-signature "$(DIST_DIR)/SlimShot-$(VERSION).dmg"

release-dmg:
	$(MAKE) dmg RELEASE=1
	$(MAKE) notarize-dmg RELEASE=1

# Build macOS .pkg installer (installs /Applications/SlimShot.app + /usr/local/bin/slimshot + starts LaunchAgent)
pkg: standalone
	rm -rf "$(BUILD_DIR)/pkgroot" "$(BUILD_DIR)/SlimShot-component.pkg"
	mkdir -p "$(BUILD_DIR)/pkgroot/Applications" "$(BUILD_DIR)/pkgroot/usr/local/bin" "$(DIST_DIR)"
	cp -R "$(BUILD_DIR)/dist-app/SlimShot.app" "$(BUILD_DIR)/pkgroot/Applications/SlimShot.app"
	cp scripts/slimshot-cli "$(BUILD_DIR)/pkgroot/usr/local/bin/slimshot"
	chmod 755 "$(BUILD_DIR)/pkgroot/usr/local/bin/slimshot" packaging/scripts/preinstall packaging/scripts/postinstall
	pkgbuild \
		--root "$(BUILD_DIR)/pkgroot" \
		--scripts packaging/scripts \
		--identifier "$(BUNDLE_ID).pkg" \
		--version "$(VERSION)" \
		--install-location "/" \
		"$(BUILD_DIR)/SlimShot-component.pkg"
	@if [ -n "$(PKG_SIGN_ID)" ] && [ "$(RELEASE)" = "1" ]; then \
		echo "Signing installer package with: $(PKG_SIGN_ID)"; \
		productbuild \
			--distribution packaging/distribution.xml \
			--resources packaging/resources \
			--package-path "$(BUILD_DIR)" \
			--sign "$(PKG_SIGN_ID)" \
			--timestamp \
			"$(DIST_DIR)/SlimShot-$(VERSION).pkg"; \
	else \
		productbuild \
			--distribution packaging/distribution.xml \
			--resources packaging/resources \
			--package-path "$(BUILD_DIR)" \
			"$(DIST_DIR)/SlimShot-$(VERSION).pkg"; \
		echo "Built $(DIST_DIR)/SlimShot-$(VERSION).pkg (run 'make release' after installing Developer ID Installer cert to sign & notarize)."; \
	fi

sign-pkg:
	@if [ -z "$(PKG_SIGN_ID)" ]; then \
		echo "ERROR: No 'Developer ID Installer' certificate found in Keychain. See PACKAGING.md." >&2; \
		exit 1; \
	fi
	mv "$(DIST_DIR)/SlimShot-$(VERSION).pkg" "$(BUILD_DIR)/SlimShot-unsigned.pkg"
	productsign --sign "$(PKG_SIGN_ID)" --timestamp "$(BUILD_DIR)/SlimShot-unsigned.pkg" "$(DIST_DIR)/SlimShot-$(VERSION).pkg"
	rm -f "$(BUILD_DIR)/SlimShot-unsigned.pkg"
	pkgutil --check-signature "$(DIST_DIR)/SlimShot-$(VERSION).pkg"

notarize:
	xcrun notarytool submit "$(DIST_DIR)/SlimShot-$(VERSION).pkg" --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple "$(DIST_DIR)/SlimShot-$(VERSION).pkg"
	spctl -a -vvv -t install "$(DIST_DIR)/SlimShot-$(VERSION).pkg"

# Full signed + notarized + stapled public release build
release:
	$(MAKE) pkg RELEASE=1
	$(MAKE) notarize RELEASE=1

clean:
	rm -rf "$(BUILD_DIR)" "$(DIST_DIR)"
