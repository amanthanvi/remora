#!/usr/bin/make -f

SHELL := /bin/bash
.DEFAULT_GOAL := all

# Prefer rustup-managed toolchain over Homebrew Rust for cross-compilation targets.
# Also include ~/.cargo/bin for cargo-installed tools like cargo-ndk.
RUSTUP_TOOLCHAIN_BIN := $(shell rustup which cargo 2>/dev/null | xargs dirname 2>/dev/null)
CARGO_BIN := $(HOME)/.cargo/bin
ifneq ($(RUSTUP_TOOLCHAIN_BIN),)
  export PATH := $(RUSTUP_TOOLCHAIN_BIN):$(CARGO_BIN):$(PATH)
else ifneq ($(wildcard $(CARGO_BIN)),)
  export PATH := $(CARGO_BIN):$(PATH)
endif

ROOT := $(shell pwd)
STAMPS := $(ROOT)/.build-stamps
RUST_DIR := $(ROOT)/shared/rust-bridge
RAMA_DNS_DIR := $(ROOT)/shared/third_party/rama-dns
SUBMODULE_DIR := $(ROOT)/shared/third_party/codex
IOS_DIR := $(ROOT)/apps/ios
IOS_SCRIPTS := $(IOS_DIR)/scripts
IOS_FW_DIR := $(IOS_DIR)/Frameworks
IOS_GENERATED := $(IOS_DIR)/GeneratedRust
IOS_SOURCES := $(IOS_DIR)/Sources
IOS_RUN_ARTIFACTS_DIR ?= $(ROOT)/artifacts/ios-device-run
IOS_DEVICE_PROFILE ?= 0
IOS_DEVICE_PROFILE_TEMPLATE ?= Time Profiler
IOS_DEVICE_PROFILE_TIME_LIMIT ?=
IOS_SIM_RUN_ARTIFACTS_DIR ?= $(ROOT)/artifacts/ios-sim-run
IOS_SIM_PROFILE ?= 1
IOS_SIM_PROFILE_TEMPLATE ?= Time Profiler
IOS_SIM_PROFILE_TIME_LIMIT ?=
ANDROID_DEVICE_RUN_ARTIFACTS_DIR ?= $(ROOT)/artifacts/android-device-run
ANDROID_EMULATOR_RUN_ARTIFACTS_DIR ?= $(ROOT)/artifacts/android-emulator-run
ANDROID_DIR := $(ROOT)/apps/android
ANDROID_JNI := $(ANDROID_DIR)/core/bridge/src/main/jniLibs
GENERATED_DIR := $(RUST_DIR)/generated
PATCHES_DIR := $(ROOT)/patches/codex

IOS_DEPLOYMENT_TARGET ?= 18.0
IOS_SIM_DEVICE ?= iPhone 17 Pro
IOS_SIM_DESTINATION ?= platform=iOS Simulator,name=$(IOS_SIM_DEVICE)
IOS_SCHEME ?= Remora
XCODE_CONFIG ?= Debug
XCODE_DERIVED_DATA_PATH ?=
XCODE_SOURCE_PACKAGES_PATH ?=
XCODE_PACKAGE_CACHE_PATH ?=
XCODE_EXTRA_ARGS ?=
XCODE_CACHE_ARGS = $(if $(strip $(XCODE_DERIVED_DATA_PATH)),-derivedDataPath '$(XCODE_DERIVED_DATA_PATH)') $(if $(strip $(XCODE_SOURCE_PACKAGES_PATH)),-clonedSourcePackagesDirPath '$(XCODE_SOURCE_PACKAGES_PATH)') $(if $(strip $(XCODE_PACKAGE_CACHE_PATH)),-packageCachePath '$(XCODE_PACKAGE_CACHE_PATH)')
CARGO_FEATURES ?=
ANDROID_ABIS ?= arm64-v8a
ANDROID_RUST_PROFILE ?= android-dev
HOST_ARCH := $(shell uname -m)
ANDROID_EMULATOR_ABIS ?= $(if $(filter arm64 aarch64,$(HOST_ARCH)),arm64-v8a,x86_64)

# Source local env (credentials, SDK paths, cache settings) if present.
# This must precede cache setup and path auto-detection.
-include .env

REMORA_SHARED_CACHE_ROOT ?= $(HOME)/Library/Caches/remora-build
REMORA_SHARED_RUST_TARGET ?= 0
ifeq ($(REMORA_SHARED_RUST_TARGET),1)
  export CARGO_TARGET_DIR ?= $(REMORA_SHARED_CACHE_ROOT)/cargo-target
endif
RUST_TARGET := $(if $(CARGO_TARGET_DIR),$(CARGO_TARGET_DIR),$(RUST_DIR)/target)

AWS_SHARED_CREDENTIALS_FILE ?= $(HOME)/.aws/credentials

define aws_profile_credential
$(strip $(shell PROFILE='$(AWS_PROFILE)' CREDS_FILE='$(AWS_SHARED_CREDENTIALS_FILE)' KEY='$(1)' /bin/bash -lc '\
if [ -n "$$PROFILE" ] && [ -f "$$CREDS_FILE" ]; then \
  awk -F" *= *" -v profile="$$PROFILE" -v key="$$KEY" '\''
    $$0 == "[" profile "]" { in_profile = 1; next } \
    /^\[/ { in_profile = 0 } \
    in_profile && $$1 == key { print $$2; exit }\
  '\'' "$$CREDS_FILE"; \
fi'))
endef

# Auto-detect Android SDK/NDK/JDK paths (macOS defaults, overridable via env or .env)
ANDROID_SDK_ROOT ?= $(or $(ANDROID_HOME),$(wildcard $(HOME)/Library/Android/sdk))
ANDROID_NDK_HOME ?= $(shell ls -d $(ANDROID_SDK_ROOT)/ndk/*/ 2>/dev/null | sort -V | tail -1 | sed 's:/*$$::')
JAVA_HOME ?= $(or $(shell /usr/libexec/java_home 2>/dev/null),$(shell test -d '/Applications/Android Studio.app/Contents/jbr/Contents/Home' && echo '/Applications/Android Studio.app/Contents/jbr/Contents/Home'))
ANDROID_PLATFORM_TOOLS_DIR := $(ANDROID_SDK_ROOT)/platform-tools
ANDROID_EMULATOR_DIR := $(ANDROID_SDK_ROOT)/emulator
ANDROID_ENV := JAVA_HOME='$(JAVA_HOME)' ANDROID_SDK_ROOT='$(ANDROID_SDK_ROOT)' ANDROID_NDK_HOME='$(ANDROID_NDK_HOME)'

# Android app metadata
ANDROID_APK := $(ANDROID_DIR)/app/build/outputs/apk/debug/app-debug.apk
ANDROID_PACKAGE := com.remora.android
ANDROID_ACTIVITY := com.remora.android.MainActivity
ANDROID_DEVICE_SERIAL ?=
ANDROID_REINSTALL_ON_SIGNATURE_MISMATCH ?= 1

export ANDROID_SDK_ROOT
export ANDROID_NDK_HOME
export JAVA_HOME
ifneq ($(wildcard $(ANDROID_PLATFORM_TOOLS_DIR)),)
  export PATH := $(ANDROID_PLATFORM_TOOLS_DIR):$(PATH)
endif
ifneq ($(wildcard $(ANDROID_EMULATOR_DIR)),)
  export PATH := $(ANDROID_EMULATOR_DIR):$(PATH)
endif

SCCACHE := $(shell command -v sccache 2>/dev/null)
ifneq ($(SCCACHE),)
  ifeq ($(strip $(AWS_ACCESS_KEY_ID)),)
    AWS_ACCESS_KEY_ID := $(call aws_profile_credential,aws_access_key_id)
  endif
  ifeq ($(strip $(AWS_SECRET_ACCESS_KEY)),)
    AWS_SECRET_ACCESS_KEY := $(call aws_profile_credential,aws_secret_access_key)
  endif
  ifeq ($(strip $(AWS_SESSION_TOKEN)),)
    AWS_SESSION_TOKEN := $(call aws_profile_credential,aws_session_token)
  endif
  export RUSTC_WRAPPER := $(SCCACHE)
  ifdef SCCACHE_BUCKET
    export SCCACHE_BUCKET
    export SCCACHE_ENDPOINT
    export SCCACHE_REGION
    export SCCACHE_S3_KEY_PREFIX
    ifneq ($(strip $(AWS_ACCESS_KEY_ID)),)
      export AWS_ACCESS_KEY_ID
    endif
    ifneq ($(strip $(AWS_SECRET_ACCESS_KEY)),)
      export AWS_SECRET_ACCESS_KEY
    endif
    ifneq ($(strip $(AWS_SESSION_TOKEN)),)
      export AWS_SESSION_TOKEN
    endif
    $(info [cache] Using sccache: $(SCCACHE) → s3://$(SCCACHE_BUCKET))
  else
    $(info [cache] Using sccache: $(SCCACHE) (local only))
  endif
endif

PACKAGE_CARGO_ENV := CARGO_INCREMENTAL=0

# Local dev targets leave Cargo's incremental setting unset. This keeps the
# repo-wide sccache wrapper usable; sccache rejects explicitly enabled
# incremental compilation. CI calls build-rust.sh directly with its own env.
DEV_CARGO_ENV := env -u CARGO_INCREMENTAL
UPDATE_REMORA_LINK := $(ROOT)/tools/scripts/update-remora-link.sh
BOOTSTRAP_REMORA_LINK := $(ROOT)/tools/scripts/bootstrap-remora-link.sh

PATCH_FILES := \
	$(PATCHES_DIR)/ios-exec-hook.patch \
	$(PATCHES_DIR)/mobile-code-mode-stub.patch \
	$(PATCHES_DIR)/thread-read-permissions.patch \
	$(PATCHES_DIR)/mobile-shell-snapshot-timeout.patch \
	$(PATCHES_DIR)/remote-app-server-websocket-cap.patch \
	$(PATCHES_DIR)/absolute-path-cross-platform.patch \
	$(PATCHES_DIR)/android-installation-id-lock.patch \
	$(PATCHES_DIR)/dynamic-tool-call-arguments-delta.patch \
	$(PATCHES_DIR)/approval-timestamps-serde-default.patch \
	$(PATCHES_DIR)/realtime-webrtc-env-apikey.patch \
	$(PATCHES_DIR)/realtime-handoff-server-hint.patch \
	$(PATCHES_DIR)/realtime-dynamic-tools.patch \
	$(PATCHES_DIR)/realtime-client-controlled-handoff.patch

BOUNDARY_SOURCES := \
	$(RUST_DIR)/generate-bindings.sh \
	$(RUST_DIR)/codex-mobile-client/Cargo.toml \
	$(RUST_DIR)/codex-mobile-client/uniffi.toml \
	$(RUST_DIR)/codex-mobile-client/src/lib.rs \
	$(RUST_DIR)/codex-mobile-client/src/conversation_uniffi.rs \
	$(RUST_DIR)/codex-mobile-client/src/discovery_uniffi.rs

BOUNDARY_SOURCES += $(shell find $(RUST_DIR)/codex-mobile-client/src -type f -name '*.rs' 2>/dev/null)

STAMP_SYNC := $(STAMPS)/sync
STAMP_BINDINGS_S := $(STAMPS)/bindings-swift
STAMP_BINDINGS_K := $(STAMPS)/bindings-kotlin

GHOSTTY_DIR := $(ROOT)/shared/third_party/ghostty
GHOSTTY_COMMIT := $(shell git -C $(GHOSTTY_DIR) rev-parse --short=12 HEAD 2>/dev/null || echo missing)
GHOSTTY_PATCH_FILES := $(wildcard $(ROOT)/patches/ghostty/*.patch)
GHOSTTY_PATCH_FINGERPRINT := $(shell cat $(GHOSTTY_PATCH_FILES) 2>/dev/null | shasum -a 256 | cut -c1-12)
GHOSTTY_METAL_TOOLCHAIN_FINGERPRINT := $(shell printf '%s' '$(GHOSTTY_METAL_TOOLCHAIN_DIR)' | shasum -a 256 | cut -c1-12)
STAMP_SYNC_GHOSTTY := $(STAMPS)/sync-ghostty-$(GHOSTTY_COMMIT)-$(GHOSTTY_PATCH_FINGERPRINT)
STAMP_GHOSTTY_IOS := $(STAMPS)/ghostty-ios-$(GHOSTTY_COMMIT)-$(GHOSTTY_PATCH_FINGERPRINT)-$(GHOSTTY_METAL_TOOLCHAIN_FINGERPRINT)

empty :=
space := $(empty) $(empty)
ANDROID_ABIS_SAFE := $(subst $(space),_,$(subst /,_,$(ANDROID_ABIS)))
ANDROID_RUST_PROFILE_SAFE := $(subst /,_,$(ANDROID_RUST_PROFILE))
STAMP_GHOSTTY_ANDROID := $(STAMPS)/ghostty-android-$(GHOSTTY_COMMIT)-$(GHOSTTY_PATCH_FINGERPRINT)-$(ANDROID_ABIS_SAFE)
STAMP_RUST_ANDROID := $(STAMPS)/rust-android-$(ANDROID_RUST_PROFILE_SAFE)-$(ANDROID_ABIS_SAFE)
ANDROID_RUST_SOURCES := $(shell find $(RUST_DIR) \
	-path '*/target' -prune -o \
	-path '*/generated' -prune -o \
	-type f \( -name '*.rs' -o -name 'Cargo.toml' -o -name 'Cargo.lock' -o -name 'build.rs' \) -print 2>/dev/null)
ANDROID_RUST_SOURCES += $(RAMA_DNS_DIR)/Cargo.toml $(wildcard $(RAMA_DNS_DIR)/src/*.rs)
ANDROID_RUST_SOURCES += $(ROOT)/services/remora-link/Cargo.toml $(foreach crate,bridge-core claude-bridge pi-bridge opencode-bridge,$(shell find $(ROOT)/services/remora-link/crates/$(crate) -name '*.rs' -o -name Cargo.toml))

$(shell mkdir -p $(STAMPS))

.PHONY: all ios ios-sim ios-sim-fast ios-sim-run ios-device ios-device-fast ios-device-run ios-device-stop ios-run verify-ios-project catalyst catalyst-run catalyst-fast catalyst-fast-run \
	android android-fast android-emulator-fast android-emulator-run android-device-run android-debug android-install android-emulator-install \
	rust-ios rust-ios-package rust-ios-device-fast rust-ios-sim-fast rust-ios-macabi-fast rust-android rust-check rust-clippy rust-test rust-dns-test rust-host-dev rust-shellcheck \
	ghostty-ios ghostty-android \
	update-remora-link bootstrap-remora-link bootstrap-remora-link-test \
	bindings bindings-swift bindings-kotlin bindings-hardener-test \
	sync patch unpatch sync-ghostty unpatch-ghostty xcgen \
	ios-build ios-build-sim ios-build-sim-fast ios-build-device ios-build-device-fast \
	test test-rust test-ios test-android ci-tools-test dependency-boundaries-check \
	clean clean-rust clean-ios clean-android \
	rebuild-bindings tui tui-run export-fixture export-fixture-run help

all: ios android

# ios-build-* targets declare their real prerequisites so that `make -j`
# can run the Rust build and project generation in parallel.
ios-build-sim: rust-ios-package xcgen
ios-build-device: rust-ios-package xcgen

# Fast lanes use lightweight raw staticlib outputs instead of full packaging.
ios-build-sim-fast: rust-ios-sim-fast xcgen
ios-build-device-fast: rust-ios-device-fast xcgen

ios: ios-build-sim
ios-sim: ios-build-sim
ios-sim-fast: ios-build-sim-fast
ios-device: ios-build-device
ios-device-fast: ios-build-device-fast

# Mac Catalyst build. Uses the same rust-ios-package (macabi arches)
# + xcgen chain, but targets the `RemoraMac` scheme and writes into a
# separate DerivedData path so it doesn't collide with the iOS sim build
# cache.
CATALYST_DERIVED_DATA := $(IOS_DIR)/build/catalyst
catalyst: rust-ios-package xcgen
	@echo "==> Building RemoraMac for Mac Catalyst..."
	@cd $(IOS_DIR) && xcodebuild \
		-project Remora.xcodeproj \
		-scheme RemoraMac \
		-configuration $(XCODE_CONFIG) \
		-destination 'platform=macOS,variant=Mac Catalyst' \
		-derivedDataPath $(CATALYST_DERIVED_DATA) \
		build \
		| tail -6

# Build + (kill any running copy) + launch the freshly-built Catalyst app.
catalyst-run: catalyst
	@echo "==> Launching Catalyst app..."
	@pkill -9 -f "Debug-maccatalyst/Remora.app" 2>/dev/null; true
	@open $(CATALYST_DERIVED_DATA)/Build/Products/Debug-maccatalyst/Remora.app

# Fast Mac Catalyst dev lane. Mirrors `ios-sim-fast` for Catalyst:
# host-arch-only macabi staticlib via the `ios-dev` Cargo profile (no
# LTO, codegen-units=256, line-table debuginfo) instead of the full
# release+LTO+xcframework `rust-ios-package` chain. Warm rebuilds drop
# from minutes to seconds. Cold first build is still slow because cargo
# has to compile the codex workspace once for macabi.
catalyst-fast: rust-ios-macabi-fast xcgen
	@echo "==> Building RemoraMac for Mac Catalyst (fast)..."
	@cd $(IOS_DIR) && xcodebuild \
		-project Remora.xcodeproj \
		-scheme RemoraMac \
		-configuration $(XCODE_CONFIG) \
		-destination 'platform=macOS,variant=Mac Catalyst' \
		-derivedDataPath $(CATALYST_DERIVED_DATA) \
		build \
		| tail -6

catalyst-fast-run: catalyst-fast
	@echo "==> Launching Catalyst app..."
	@pkill -9 -f "Debug-maccatalyst/Remora.app" 2>/dev/null; true
	@open $(CATALYST_DERIVED_DATA)/Build/Products/Debug-maccatalyst/Remora.app

loop-sim:
	@$(ROOT)/tools/scripts/loop-ios.sh sim

loop-sim-run:
	@$(ROOT)/tools/scripts/loop-ios.sh sim-run

loop-device:
	@$(ROOT)/tools/scripts/loop-ios.sh device

loop-device-run:
	@$(ROOT)/tools/scripts/loop-ios.sh device-run

ios-sim-run: ios-sim-fast
	@echo "==> Installing and launching on booted simulator with saved logs/profile..."
	@cd $(ROOT) && \
	XCODE_CONFIG='$(XCODE_CONFIG)' \
	XCODE_DERIVED_DATA_PATH='$(XCODE_DERIVED_DATA_PATH)' \
	IOS_SIM_PROFILE='$(IOS_SIM_PROFILE)' \
	IOS_SIM_PROFILE_TEMPLATE='$(IOS_SIM_PROFILE_TEMPLATE)' \
	IOS_SIM_PROFILE_TIME_LIMIT='$(IOS_SIM_PROFILE_TIME_LIMIT)' \
	IOS_SIM_RUN_ARTIFACTS_DIR='$(IOS_SIM_RUN_ARTIFACTS_DIR)' \
	$(IOS_SCRIPTS)/run-sim.sh

ios-device-run: ios-device-fast
	@echo "==> Installing and launching on connected device with saved logs/profile..."
	@cd $(ROOT) && \
	IOS_DEVICE_PROFILE='$(IOS_DEVICE_PROFILE)' \
	IOS_DEVICE_PROFILE_TEMPLATE='$(IOS_DEVICE_PROFILE_TEMPLATE)' \
	IOS_DEVICE_PROFILE_TIME_LIMIT='$(IOS_DEVICE_PROFILE_TIME_LIMIT)' \
	IOS_DEVICE_PROFILE_LAUNCH='$(IOS_DEVICE_PROFILE_LAUNCH)' \
	IOS_DEVICE_PROFILE_DETACH='$(IOS_DEVICE_PROFILE_DETACH)' \
	IOS_RUN_ARTIFACTS_DIR='$(IOS_RUN_ARTIFACTS_DIR)' \
	$(IOS_SCRIPTS)/run-device.sh

# Gracefully stop the most-recent detached xctrace recording. Sends
# SIGINT (the same signal Ctrl+C would send) so xctrace finalizes the
# .trace file instead of truncating it. Use after `make ios-device-run`
# with `IOS_DEVICE_PROFILE_DETACH=1`.
ios-device-stop:
	@latest_pid_file=$$(ls -1t $(IOS_RUN_ARTIFACTS_DIR)/*/profile.pid 2>/dev/null | head -1); \
	if [[ -z "$$latest_pid_file" ]]; then \
		echo "==> No detached xctrace run found under $(IOS_RUN_ARTIFACTS_DIR)"; \
		exit 1; \
	fi; \
	pid=$$(cat "$$latest_pid_file"); \
	run_dir=$$(dirname "$$latest_pid_file"); \
	if ! kill -0 "$$pid" 2>/dev/null; then \
		echo "==> No xctrace process at pid $$pid (stale pid file: $$latest_pid_file)"; \
		exit 1; \
	fi; \
	echo "==> Stopping xctrace pid $$pid and finalizing trace..."; \
	kill -INT "$$pid"; \
	while kill -0 "$$pid" 2>/dev/null; do sleep 0.5; done; \
	echo "==> Finalized: $$run_dir/profile.trace"

ios-run: ios
	@open $(IOS_DIR)/Remora.xcodeproj

android: android-fast
android-fast: rust-android android-debug
android-emulator-fast:
	@$(MAKE) android-fast ANDROID_ABIS="$(ANDROID_EMULATOR_ABIS)"
android-emulator-run: android-emulator-fast
	@echo "==> Installing and launching on emulator with saved logcat..."
	@cd $(ROOT) && \
	ANDROID_RUN_MODE=emulator \
	ANDROID_RUN_ARTIFACTS_DIR='$(ANDROID_EMULATOR_RUN_ARTIFACTS_DIR)' \
	ANDROID_APK='$(ANDROID_APK)' \
	ANDROID_PACKAGE='$(ANDROID_PACKAGE)' \
	ANDROID_ACTIVITY='$(ANDROID_ACTIVITY)' \
	ANDROID_REINSTALL_ON_SIGNATURE_MISMATCH='$(ANDROID_REINSTALL_ON_SIGNATURE_MISMATCH)' \
	./tools/scripts/run-android.sh
android-device-run: android-fast
	@echo "==> Installing and launching on connected device with saved logcat..."
	@cd $(ROOT) && \
	ANDROID_RUN_MODE=device \
	ANDROID_RUN_ARTIFACTS_DIR='$(ANDROID_DEVICE_RUN_ARTIFACTS_DIR)' \
	ANDROID_APK='$(ANDROID_APK)' \
	ANDROID_PACKAGE='$(ANDROID_PACKAGE)' \
	ANDROID_ACTIVITY='$(ANDROID_ACTIVITY)' \
	ANDROID_REINSTALL_ON_SIGNATURE_MISMATCH='$(ANDROID_REINSTALL_ON_SIGNATURE_MISMATCH)' \
	./tools/scripts/run-android.sh

rust-ios: rust-ios-package

update-remora-link:
	@test -n "$(REV)" || { echo "usage: make update-remora-link REV=<40-character commit>" >&2; exit 1; }
	@$(UPDATE_REMORA_LINK) "$(REV)"

bootstrap-remora-link:
	@test -n "$(REV)" || { echo "usage: make bootstrap-remora-link REV=<40-character commit>" >&2; exit 1; }
	@$(BOOTSTRAP_REMORA_LINK) "$(REV)"

bootstrap-remora-link-test:
	@./tools/scripts/test-bootstrap-remora-link.sh

rust-ios-package: $(STAMP_SYNC) $(STAMP_GHOSTTY_IOS)
	@echo "==> Packaging Rust for iOS (device + simulator + xcframework)..."
	@cd $(ROOT) && $(PACKAGE_CARGO_ENV) $(IOS_SCRIPTS)/build-rust.sh --preserve-current $(CARGO_FEATURES)

rust-ios-device-fast: $(STAMP_SYNC) $(STAMP_GHOSTTY_IOS)
	@echo "==> Building Rust for fast iOS device iteration (raw staticlib + headers)..."
	@cd $(ROOT) && $(DEV_CARGO_ENV) $(IOS_SCRIPTS)/build-rust.sh --preserve-current --fast-device $(CARGO_FEATURES)

rust-ios-sim-fast: $(STAMP_SYNC) $(STAMP_GHOSTTY_IOS)
	@echo "==> Building Rust for fast iOS simulator iteration (raw staticlib + headers)..."
	@cd $(ROOT) && $(DEV_CARGO_ENV) $(IOS_SCRIPTS)/build-rust.sh --preserve-current --fast-sim $(CARGO_FEATURES)

rust-ios-macabi-fast: $(STAMP_SYNC) $(STAMP_GHOSTTY_IOS)
	@echo "==> Building Rust for fast Mac Catalyst iteration (raw macabi staticlib + headers, host arch only)..."
	@cd $(ROOT) && $(DEV_CARGO_ENV) $(IOS_SCRIPTS)/build-rust.sh --preserve-current --fast-macabi $(CARGO_FEATURES)

rust-check: patch
	@echo "==> cargo check (host, shared crates)..."
	@cd $(ROOT) && $(DEV_CARGO_ENV) cargo check --manifest-path $(RUST_DIR)/Cargo.toml -p codex-mobile-client

rust-clippy: patch
	@echo "==> cargo clippy (shared client, warnings denied)..."
	@cd $(ROOT) && $(DEV_CARGO_ENV) cargo clippy --locked --manifest-path $(RUST_DIR)/Cargo.toml -p codex-mobile-client --lib -- -D warnings

rust-test: patch rust-shellcheck rust-dns-test
	@echo "==> cargo test (host, shared crates)..."
	@cd $(ROOT) && $(DEV_CARGO_ENV) cargo test --locked --manifest-path $(RUST_DIR)/Cargo.toml --workspace --all-targets

rust-dns-test:
	@echo "==> cargo test (vendored DNS adapter)..."
	@cp $(RUST_DIR)/Cargo.lock $(RAMA_DNS_DIR)/Cargo.lock
	@cd $(ROOT) && $(DEV_CARGO_ENV) cargo test --manifest-path $(RAMA_DNS_DIR)/Cargo.toml --lib

# Lint the embedded SSH bootstrap shell scripts. shellcheck and pwsh are
# best-effort: missing tools warn but don't fail the build (matches the
# fresh-checkout reality where contributors may not have either installed).
SSH_SCRIPT_DIR := $(RUST_DIR)/codex-mobile-client/src/ssh_scripts
SHELLCHECK_TEMPLATE_EXCLUDES := SC1054,SC1056,SC1072,SC1073,SC1083,SC1090,SC2088
rust-shellcheck:
	@if command -v shellcheck >/dev/null 2>&1; then \
	  echo "==> shellcheck $(SSH_SCRIPT_DIR)/posix/*.sh"; \
	  shellcheck --shell=sh --severity=warning --exclude=$(SHELLCHECK_TEMPLATE_EXCLUDES) $(SSH_SCRIPT_DIR)/posix/*.sh || exit 1; \
	else \
	  echo "==> shellcheck not installed, skipping (brew install shellcheck)"; \
	fi
	@echo "==> bash -n on $(SSH_SCRIPT_DIR)/posix/*.sh"
	@for f in $(SSH_SCRIPT_DIR)/posix/*.sh; do bash -n "$$f" || exit 1; done
	@if command -v pwsh >/dev/null 2>&1; then \
	  echo "==> pwsh syntax check on $(SSH_SCRIPT_DIR)/powershell/*.ps1"; \
	  for f in $(SSH_SCRIPT_DIR)/powershell/*.ps1; do \
	    pwsh -NoProfile -Command "[void][scriptblock]::Create((Get-Content -Raw '$$f'))" || exit 1; \
	  done; \
	else \
	  echo "==> pwsh not installed, skipping ps1 check"; \
	fi

rust-host-dev: rust-check rust-test

rust-android: $(STAMP_RUST_ANDROID)
$(STAMP_RUST_ANDROID): $(STAMP_SYNC) $(STAMP_BINDINGS_K) $(STAMP_GHOSTTY_ANDROID) $(ANDROID_RUST_SOURCES) tools/scripts/build-android-rust.sh Makefile
	@echo "==> Building Rust for Android..."
	@cd $(ROOT) && $(ANDROID_ENV) ANDROID_ABIS="$(ANDROID_ABIS)" ANDROID_RUST_PROFILE="$(ANDROID_RUST_PROFILE)" $(DEV_CARGO_ENV) ./tools/scripts/build-android-rust.sh
	@touch $@

sync-ghostty: $(STAMP_SYNC_GHOSTTY)
$(STAMP_SYNC_GHOSTTY): $(GHOSTTY_PATCH_FILES) apps/ios/scripts/sync-ghostty.sh Makefile
	@echo "==> Syncing ghostty submodule + applying Remora patches..."
	@$(IOS_SCRIPTS)/sync-ghostty.sh --preserve-current
	@touch $@

ghostty-ios: $(STAMP_GHOSTTY_IOS)
$(STAMP_GHOSTTY_IOS): $(STAMP_SYNC_GHOSTTY) shared/third_party/ghostty/build.zig apps/ios/scripts/build-ghostty.sh tools/scripts/resolve-zig.sh Makefile
	@echo "==> Building Ghostty renderer for iOS..."
	@cd $(ROOT) && $(IOS_SCRIPTS)/build-ghostty.sh
	@touch $@

ghostty-android: $(STAMP_GHOSTTY_ANDROID)
$(STAMP_GHOSTTY_ANDROID): $(STAMP_SYNC_GHOSTTY) shared/third_party/ghostty/build.zig tools/scripts/build-ghostty-android.sh tools/scripts/resolve-zig.sh Makefile
	@echo "==> Building Ghostty renderer for Android..."
	@cd $(ROOT) && ANDROID_ABIS="$(ANDROID_ABIS)" ./tools/scripts/build-ghostty-android.sh
	@touch $@

help:
	@printf '%s\n' \
		'make ios                full iOS package lane + simulator build' \
		'make ios-sim-fast       fast simulator lane using raw staticlib outputs' \
		'make ios-sim-run        fast sim build + install + launch on booted simulator; saves console log and Time Profiler trace under artifacts/ios-sim-run (override IOS_SIM_PROFILE=0, IOS_SIM_PROFILE_TEMPLATE, IOS_SIM_PROFILE_TIME_LIMIT=30s to cap capture)' \
		'make ios-device         full iOS package lane + device build' \
		'make ios-device-fast    fast device lane using raw staticlib outputs' \
		'make ios-device-run     fast device build + install + launch on connected device; saves console log and Time Profiler trace for the whole run under artifacts/ios-device-run (override IOS_DEVICE_PROFILE=0, IOS_DEVICE_PROFILE_TEMPLATE, IOS_DEVICE_PROFILE_TIME_LIMIT=30s to cap capture)' \
		'make rust-ios-package   full Rust iOS package lane (bindings + xcframework)' \
		'make rust-ios-sim-fast  fast Rust iOS simulator lane (raw staticlib only)' \
		'make rust-ios-device-fast fast Rust iOS device lane (raw staticlib only)' \
		'make rust-ios-macabi-fast fast Rust Mac Catalyst lane (host-arch macabi staticlib only)' \
		'make ghostty-ios        build pinned Ghostty iOS renderer artifacts' \
		'make ghostty-android    build pinned Ghostty Android renderer artifacts (requires Android platform patch)' \
		'make update-remora-link REV=<sha>  pin a reviewed Remora Link source revision' \
		'make bootstrap-remora-link REV=<sha>  install Remora Link from reviewed source' \
		'make catalyst           full Mac Catalyst build (release+LTO macabi staticlib + xcodebuild)' \
		'make catalyst-run       full Mac Catalyst build + launch' \
		'make catalyst-fast      fast Mac Catalyst dev build (ios-dev profile, host arch)' \
		'make catalyst-fast-run  fast Mac Catalyst dev build + launch' \
		'make android            fast Android dev build (default ABI/profile: arm64-v8a/android-dev)' \
		'make android-emulator-fast fast Android dev build using emulator ABI ($(ANDROID_EMULATOR_ABIS))' \
		'make android-emulator-run  fast emulator build + install + launch on emulator; saves logcat under artifacts/android-emulator-run' \
		'make android-device-run    fast Android dev build + install + launch with saved logcat under artifacts/android-device-run (override ANDROID_DEVICE_SERIAL; auto-uninstalls on versionCode downgrade; set ANDROID_REINSTALL_ON_SIGNATURE_MISMATCH=1 to also uninstall on signature mismatch)' \
		'make rust-check         host cargo check for shared crates' \
		'make rust-test          host cargo test for shared crates' \
		'make rust-clippy        shared client Clippy with warnings denied' \
		'make bindings-hardener-test  generated secret-binding hardener regression tests'

sync: $(STAMP_SYNC)
$(STAMP_SYNC): $(IOS_SCRIPTS)/sync-codex.sh
	@echo "==> Syncing codex submodule..."
	@$(IOS_SCRIPTS)/sync-codex.sh --preserve-current
	@touch $@

patch: $(STAMP_SYNC)
	@echo "==> Verifying codex patch set..."
	@$(IOS_SCRIPTS)/sync-codex.sh --preserve-current

unpatch:
	@echo "==> Reverting codex patches..."
	@for pf in $(PATCH_FILES); do \
		if git -C $(SUBMODULE_DIR) apply --reverse --check "$$pf" >/dev/null 2>&1; then \
			git -C $(SUBMODULE_DIR) apply --reverse "$$pf"; \
		fi; \
	done
	@rm -f $(STAMP_SYNC)

unpatch-ghostty:
	@echo "==> Reverting ghostty patches..."
	@for pf in $(GHOSTTY_PATCH_FILES); do \
		if git -C $(GHOSTTY_DIR) apply --reverse --check "$$pf" >/dev/null 2>&1; then \
			git -C $(GHOSTTY_DIR) apply --reverse "$$pf"; \
		fi; \
	done
	@rm -f $(STAMPS)/sync-ghostty-* $(STAMPS)/ghostty-ios-* $(STAMPS)/ghostty-android-*

bindings: bindings-swift bindings-kotlin

bindings-hardener-test:
	@echo "==> Testing generated secret-binding hardener..."
	@python3 -m unittest discover -s $(RUST_DIR) -p 'test_harden_generated_secret_bindings.py' -v

bindings-swift: $(STAMP_BINDINGS_S)
$(STAMP_BINDINGS_S): $(STAMP_SYNC) $(BOUNDARY_SOURCES)
	@echo "==> Generating Swift bindings..."
	@cd $(RUST_DIR) && ./generate-bindings.sh --swift-only
	@mkdir -p $(IOS_GENERATED)/Headers
	@cp $(GENERATED_DIR)/swift/codex_mobile_client.swift $(IOS_SOURCES)/Remora/Bridge/UniFFICodexClient.generated.swift
	@cp $(GENERATED_DIR)/swift/codex_mobile_clientFFI.h $(IOS_GENERATED)/Headers/codex_mobile_clientFFI.h
	@cp $(GENERATED_DIR)/swift/codex_mobile_clientFFI.modulemap $(IOS_GENERATED)/Headers/codex_mobile_clientFFI.modulemap
	@cp $(GENERATED_DIR)/swift/module.modulemap $(IOS_GENERATED)/Headers/module.modulemap
	@touch $@

bindings-kotlin: $(STAMP_BINDINGS_K)
$(STAMP_BINDINGS_K): $(STAMP_SYNC) $(BOUNDARY_SOURCES)
	@echo "==> Generating Kotlin bindings..."
	@cd $(RUST_DIR) && ./generate-bindings.sh --kotlin-only
	@touch $@

xcgen:
	@echo "==> Regenerating Xcode project..."
	@$(IOS_SCRIPTS)/regenerate-project.sh

verify-ios-project:
	@$(IOS_SCRIPTS)/regenerate-project.sh --repair-only

ios-build-sim: verify-ios-project
	@echo "==> Building iOS ($(XCODE_CONFIG), simulator)..."
	@xcodebuild -project $(IOS_DIR)/Remora.xcodeproj \
		$(XCODE_CACHE_ARGS) \
		$(XCODE_EXTRA_ARGS) \
		-scheme $(IOS_SCHEME) \
		-configuration $(XCODE_CONFIG) \
		-destination '$(IOS_SIM_DESTINATION)' \
		COMPILER_INDEX_STORE_ENABLE=NO \
		build

ios-build-sim-fast: verify-ios-project
	@echo "==> Building iOS ($(XCODE_CONFIG), fast simulator)..."
	@xcodebuild -project $(IOS_DIR)/Remora.xcodeproj \
		$(XCODE_CACHE_ARGS) \
		$(XCODE_EXTRA_ARGS) \
		-scheme $(IOS_SCHEME) \
		-configuration $(XCODE_CONFIG) \
		-destination '$(IOS_SIM_DESTINATION)' \
		COMPILER_INDEX_STORE_ENABLE=NO \
		ONLY_ACTIVE_ARCH=YES \
		build

ios-build-device: verify-ios-project
	@echo "==> Building iOS ($(XCODE_CONFIG), device)..."
	@xcodebuild -project $(IOS_DIR)/Remora.xcodeproj \
		-scheme $(IOS_SCHEME) \
		-configuration $(XCODE_CONFIG) \
		-destination 'generic/platform=iOS' \
		-allowProvisioningUpdates \
		COMPILER_INDEX_STORE_ENABLE=NO \
		build

ios-build-device-fast: verify-ios-project
	@echo "==> Building iOS ($(XCODE_CONFIG), fast device)..."
	@xcodebuild -project $(IOS_DIR)/Remora.xcodeproj \
		-scheme $(IOS_SCHEME) \
		-configuration $(XCODE_CONFIG) \
		-destination 'generic/platform=iOS' \
		-allowProvisioningUpdates \
		COMPILER_INDEX_STORE_ENABLE=NO \
		ONLY_ACTIVE_ARCH=YES \
		build

ios-build: ios-build-sim

android-debug:
	@echo "==> Building Android debug..."
	@cd $(ANDROID_DIR) && $(ANDROID_ENV) ./gradlew :app:assembleDebug

android-install: android-debug
	@echo "==> Installing APK to device..."
	@DEVICE=$${ANDROID_DEVICE_SERIAL:-$$(adb devices | awk -F'\t' 'NR>1 && $$2=="device" && $$1 !~ /^emulator-/ {print $$1; exit}')} && \
	if [ -z "$$DEVICE" ]; then echo "ERROR: no connected Android device found (set ANDROID_DEVICE_SERIAL=<serial> to override)"; exit 1; fi && \
	echo "==> Using device $$DEVICE..." && \
	INSTALL_OUTPUT=$$(adb -s "$$DEVICE" install -r $(ANDROID_DIR)/app/build/outputs/apk/debug/app-debug.apk 2>&1) && \
	printf '%s\n' "$$INSTALL_OUTPUT" || { \
		status=$$?; \
		printf '%s\n' "$$INSTALL_OUTPUT"; \
		if printf '%s' "$$INSTALL_OUTPUT" | grep -q 'INSTALL_FAILED_UPDATE_INCOMPATIBLE'; then \
			if [ "$(ANDROID_REINSTALL_ON_SIGNATURE_MISMATCH)" = "1" ]; then \
				echo "==> Installed app has a different signing key; uninstalling $(ANDROID_PACKAGE) and retrying..."; \
				adb -s "$$DEVICE" uninstall $(ANDROID_PACKAGE) && \
				adb -s "$$DEVICE" install -r $(ANDROID_DIR)/app/build/outputs/apk/debug/app-debug.apk || exit $$?; \
			else \
				echo "ERROR: installed app signature does not match this APK. Re-run with ANDROID_REINSTALL_ON_SIGNATURE_MISMATCH=1 to uninstall the existing app and install this build."; \
				exit 1; \
			fi; \
		elif printf '%s' "$$INSTALL_OUTPUT" | grep -q 'INSTALL_FAILED_VERSION_DOWNGRADE'; then \
			echo "==> Installed app has a higher versionCode; uninstalling $(ANDROID_PACKAGE) and retrying..."; \
			adb -s "$$DEVICE" uninstall $(ANDROID_PACKAGE) && \
			adb -s "$$DEVICE" install -r $(ANDROID_DIR)/app/build/outputs/apk/debug/app-debug.apk || exit $$?; \
		else \
			exit $$status; \
		fi; \
	}

android-emulator-install: android-emulator-fast
	@echo "==> Installing APK to emulator..."
	@EMU=$$(adb devices | grep '^emulator-' | head -1 | cut -f1) && \
	if [ -z "$$EMU" ]; then echo "ERROR: no emulator found"; exit 1; fi && \
	adb -s "$$EMU" install -r $(ANDROID_APK)

ci-tools-test:
	@python3 -m unittest discover -s tools/ci -p 'test_*.py' -v

dependency-boundaries-check:
	@python3 tools/ci/check_dependency_boundaries.py

test: ci-tools-test bindings-hardener-test bootstrap-remora-link-test test-rust test-ios test-android

test-rust: rust-test

test-ios: xcgen
	@echo "==> Running iOS tests..."
	@xcodebuild test -project $(IOS_DIR)/Remora.xcodeproj \
		-scheme $(IOS_SCHEME) \
		-configuration Debug \
		-destination 'platform=iOS Simulator,name=$(IOS_SIM_DEVICE)'

test-android:
	@echo "==> Running Android tests..."
	@cd $(ANDROID_DIR) && ./gradlew :app:testDebugUnitTest

clean: clean-rust clean-ios clean-android
	@rm -rf $(STAMPS)
	@echo "==> Clean complete"

clean-rust:
	@echo "==> Cleaning Rust build artifacts..."
	@if [ "$(REMORA_SHARED_RUST_TARGET)" = "1" ] && [ "$(RUST_TARGET)" != "$(RUST_DIR)/target" ]; then \
		echo "==> Shared Rust target is enabled; leaving $(RUST_TARGET) intact."; \
		echo "==> Remove it manually if you really want to clear the shared cache."; \
	else \
		rm -rf $(RUST_TARGET); \
	fi

clean-ios:
	@echo "==> Cleaning iOS artifacts..."
	@rm -rf $(IOS_FW_DIR)/codex_mobile_client.xcframework $(IOS_FW_DIR)/GhosttyKit.xcframework $(IOS_GENERATED)
	@rm -f $(STAMPS)/xcodegen-cache $(STAMP_BINDINGS_S) $(STAMPS)/ghostty-ios-*

clean-android:
	@echo "==> Cleaning Android artifacts..."
	@rm -rf $(ANDROID_JNI)/arm64-v8a $(ANDROID_JNI)/x86_64 $(ANDROID_DIR)/core/bridge/src/main/cpp/include/ghostty.h
	@rm -f $(STAMP_BINDINGS_K) $(STAMPS)/rust-android-* $(STAMPS)/ghostty-android-*
	@cd $(ANDROID_DIR) && ./gradlew clean 2>/dev/null || true

rebuild-bindings:
	@rm -f $(STAMP_BINDINGS_S) $(STAMP_BINDINGS_K)
	@$(MAKE) bindings

tui:
	@echo "── Building codex-tui ──"
	cd shared/rust-bridge && cargo build -p codex-tui --release

tui-run:
	@echo "── Running codex-tui ──"
	cd shared/rust-bridge && cargo run -p codex-tui --release

export-fixture:
	@echo "── Building export-fixture ──"
	cd shared/rust-bridge && cargo build -p codex-tui --bin export-fixture --release

export-fixture-run:
	@cd shared/rust-bridge && cargo run -p codex-tui --bin export-fixture --release -- $(ARGS)
