# Makefile — FineTune Dual-Engine Fork (Zero-Dot HAL + Process Tap)
# Works out of the box with BOTH Xcode.app AND standalone macOS Command Line Tools!
#
# Usage on macOS (macOS 15.4+):
#   make all              # Build FineTuneHAL.driver, watchdog, and FineTune.app (Release)
#   make driver           # Build only FineTuneHAL.driver + finetune-audio-ctl
#   make install-driver   # Install FineTuneHAL.driver into /Library/Audio/Plug-Ins/HAL + restart coreaudiod
#   make uninstall-driver # Uninstall FineTuneHAL.driver and restore physical output
#   make app              # Build FineTune.app (auto-uses Xcode if installed, or Command Line Tools SwiftPM)
#   make test             # Run C11 lock-free SPMC & 10-min +150 ppm crystal-drift verification test

SHELL := /bin/bash
UNAME_S := $(shell uname -s)
TEST_LIBS := $(if $(filter Darwin,$(UNAME_S)),-lm,-lm -lrt)
BUILD_DIR := $(CURDIR)/build
HAL_STAGE_DIR := $(BUILD_DIR)/HALSupport

.PHONY: all driver app install-driver uninstall-driver test clean

all: driver app

driver:
	@chmod +x scripts/build_hal_components.sh scripts/build_app.sh scripts/install_hal_driver.sh scripts/uninstall_hal_driver.sh
	@./scripts/build_hal_components.sh "$(HAL_STAGE_DIR)"

app: driver
	@chmod +x scripts/build_app.sh
	@./scripts/build_app.sh

install-driver: driver
	@./scripts/install_hal_driver.sh "$(HAL_STAGE_DIR)"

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
