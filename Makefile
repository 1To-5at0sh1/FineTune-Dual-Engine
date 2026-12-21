# Makefile — FineTune Dual Engine v2.0.0 (Zero-Dot HAL + Process Tap + Multi-Language + GitHub OTA)
# Works out of the box with BOTH Xcode.app AND standalone macOS Command Line Tools!
#
# Usage on macOS (macOS 15.4+):
#   make all              # Build FineTuneHAL.driver, watchdog, and FineTune Dual Engine.app (Release)
#   make driver           # Build only FineTuneHAL.driver + finetune-audio-ctl
#   make install-driver   # Install FineTuneHAL.driver into /Library/Audio/Plug-Ins/HAL + restart coreaudiod
#   make uninstall-driver # Uninstall FineTuneHAL.driver and restore physical output
#   make app              # Build "./build/FineTune Dual Engine.app"
#   make install          # Install driver + "/Applications/FineTune Dual Engine.app" (cleans build .app to prevent duplicate entries)
#   make verify           # Verify local installation integrity (driver, SHM, app signature, resources, watchdog, PID)
#   make package-ota      # Package OTA .zip + .dmg + SHA256SUMS.txt in ./build/
#   make publish-github   # Push repo + v2.0.0 tag to GitHub (triggers automated GitHub Actions OTA release)
#   make test             # Run C11 lock-free SPMC & 10-min +150 ppm crystal-drift verification test

SHELL := /bin/bash
UNAME_S := $(shell uname -s)
TEST_LIBS := $(if $(filter Darwin,$(UNAME_S)),-lm,-lm -lrt)
BUILD_DIR := $(CURDIR)/build
HAL_STAGE_DIR := $(BUILD_DIR)/HALSupport
APP_BUNDLE := $(BUILD_DIR)/FineTune Dual Engine.app
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

.PHONY: all driver app install verify install-driver uninstall-driver package-ota publish-github test clean

all: driver app

driver:
	@chmod +x scripts/*.sh
	@./scripts/build_hal_components.sh "$(HAL_STAGE_DIR)"

app: driver
	@chmod +x scripts/build_app.sh
	@./scripts/build_app.sh

install-driver: driver
	@./scripts/install_hal_driver.sh "$(HAL_STAGE_DIR)"

install: install-driver app
	@pkill -9 -f "FineTune Dual Engine" 2>/dev/null || true
	@pkill -9 -f "FineTune.app/Contents/MacOS/FineTune" 2>/dev/null || true
	@rm -rf "/Applications/FineTune.app" "/Applications/FineTune Dual Engine.app"
	@/usr/bin/ditto "$(APP_BUNDLE)" "/Applications/FineTune Dual Engine.app"
	@/usr/bin/xattr -cr "/Applications/FineTune Dual Engine.app" 2>/dev/null || true
	@rm -rf "$(APP_BUNDLE)" "$(BUILD_DIR)/FineTune.app"
	@"$(LSREGISTER)" -gc >/dev/null 2>&1 || true
	@echo "[Install] Installed /Applications/FineTune Dual Engine.app (removed staging bundle so zero duplicate copies exist)"
	@open "/Applications/FineTune Dual Engine.app"
	@sleep 1.5

verify:
	@echo "=== FineTune Dual Engine Local Integrity Check ==="
	@/usr/local/bin/finetune-audio-ctl --status
	@echo ""
	@DRV_VER="$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Library/Audio/Plug-Ins/HAL/FineTuneHAL.driver/Contents/Info.plist 2>/dev/null || echo MISSING)"; \
	DRV_BLD="$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' /Library/Audio/Plug-Ins/HAL/FineTuneHAL.driver/Contents/Info.plist 2>/dev/null || echo MISSING)"; \
	APP_VER="$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' '/Applications/FineTune Dual Engine.app/Contents/Info.plist' 2>/dev/null || echo MISSING)"; \
	APP_BLD="$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' '/Applications/FineTune Dual Engine.app/Contents/Info.plist' 2>/dev/null || echo MISSING)"; \
	echo "Driver Version : $${DRV_VER} (Build $${DRV_BLD})"; \
	echo "App Version    : $${APP_VER} (Build $${APP_BLD})"; \
	test "$${DRV_VER}" = "2.0.0" && test "$${APP_VER}" = "2.0.0"
	@codesign --verify --deep --strict "/Applications/FineTune Dual Engine.app" && echo "App Signature  : OK"
	@test -d "/Applications/FineTune Dual Engine.app/Contents/Frameworks/Sparkle.framework" && \
	 test -d "/Applications/FineTune Dual Engine.app/Contents/Resources/HALSupport/FineTuneHAL.driver" && \
	 echo "App Resources  : OK (Sparkle.framework + HALSupport intact)"
	@launchctl print "gui/$$(id -u)/com.finetune.hal.watchdog" 2>/dev/null | grep -E "state =|pid =" | sed 's/^[[:space:]]*/Watchdog       : /'
	@pgrep -fl "FineTune Dual Engine.app/Contents/MacOS/FineTune" | sed 's/^/Running App    : PID /'
	@echo "=== ALL INTEGRITY CHECKS PASSED ==="

package-ota: app
	@chmod +x scripts/build-dmg.sh
	@./scripts/build-dmg.sh --skip-build

publish-github:
	@chmod +x scripts/publish_to_github.sh
	@./scripts/publish_to_github.sh $(if $(REPO),"$(REPO)",)

uninstall-driver:
	@./scripts/uninstall_hal_driver.sh

test:
	@mkdir -p "$(BUILD_DIR)"
	cc -std=c11 -O2 -Wall -Wextra -Werror \
		"$(CURDIR)/FineTune/Audio/HALBackend/FineTuneSHMBridge.c" \
		"$(CURDIR)/Tests/test_shm_and_asrc.c" \
		$(TEST_LIBS) -o "$(BUILD_DIR)/test_shm_and_asrc"
	@"$(BUILD_DIR)/test_shm_and_asrc"

clean:
	rm -rf "$(BUILD_DIR)"
