# Makefile — FineTune Dual Engine (Zero-Dot HAL + Process Tap + GitHub OTA)
# Works out of the box with BOTH Xcode.app AND standalone macOS Command Line Tools!
#
# Usage on macOS (macOS 15.4+):
#   make all              # Build FineTuneHAL.driver, watchdog, and FineTune Dual Engine.app (Release)
#   make driver           # Build only FineTuneHAL.driver + finetune-audio-ctl
#   make install-driver   # Install FineTuneHAL.driver into /Library/Audio/Plug-Ins/HAL + restart coreaudiod
#   make uninstall-driver # Uninstall FineTuneHAL.driver and restore physical output
#   make app              # Build "./build/FineTune Dual Engine.app"
#   make install          # Install driver + install "/Applications/FineTune Dual Engine.app" (migrating old FineTune.app)
#   make package-ota      # Package OTA .zip + .dmg + SHA256SUMS.txt in ./build/
#   make publish-github   # Push repo + v1.9.9 tag to GitHub (triggers automated GitHub Actions OTA release)
#   make test             # Run C11 lock-free SPMC & 10-min +150 ppm crystal-drift verification test

SHELL := /bin/bash
UNAME_S := $(shell uname -s)
TEST_LIBS := $(if $(filter Darwin,$(UNAME_S)),-lm,-lm -lrt)
BUILD_DIR := $(CURDIR)/build
HAL_STAGE_DIR := $(BUILD_DIR)/HALSupport
APP_BUNDLE := $(BUILD_DIR)/FineTune Dual Engine.app

.PHONY: all driver app install install-driver uninstall-driver package-ota publish-github test clean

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
	@killall "FineTune" "FineTune Dual Engine" 2>/dev/null || true
	@rm -rf "/Applications/FineTune.app" "/Applications/FineTune Dual Engine.app"
	@/usr/bin/ditto "$(APP_BUNDLE)" "/Applications/FineTune Dual Engine.app"
	@/usr/bin/xattr -cr "/Applications/FineTune Dual Engine.app" 2>/dev/null || true
	@echo "[Install] Installed /Applications/FineTune Dual Engine.app"
	@open "/Applications/FineTune Dual Engine.app"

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
