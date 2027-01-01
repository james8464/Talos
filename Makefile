.PHONY: release-build release-check release-distribution release-smoke release-live
.PHONY: coverage-build coverage coverage-live workflow-smoke browser-bridge-test desktop-live agent-media agent-title
.PHONY: build release-local agent-all agent-workflows agent-transports agent-live agent-edit agent-guided agent-capable agent-stress agent-smoke test test-xcode run project clean check ax-audit semantic-eval semantic-heldout localization-check localization-coverage localization-eval localization-surfaces localization-test localization-format-eval

QA_DIR := $(CURDIR)/apps/macos/.build/qa
TEST_DERIVED_DATA := $(QA_DIR)/xctest
COVERAGE_DIR := $(QA_DIR)/coverage
COVERAGE_OPTIONS = -project "$(MACOS_PROJECT)" -configuration Debug -destination 'platform=macOS,arch=$(shell uname -m)' \
  -derivedDataPath "$(COVERAGE_DIR)" CODE_SIGNING_ALLOWED=NO \
  'OTHER_SWIFT_FLAGS=$$(inherited) -profile-generate -profile-coverage-mapping' 'OTHER_LDFLAGS=$$(inherited) -fprofile-instr-generate'
MACOS_PROJECT := apps/macos/Talos.xcodeproj
XCODEBUILD := xcodebuild $(if $(XCODE_JOBS),-jobs $(XCODE_JOBS))
SWIFT_QA := swiftc -module-cache-path "$(QA_DIR)/module-cache"

build:
	@cd apps/macos && if [ -n "$$TALOS_SIGN_IDENTITY" ]; then \
	  $(XCODEBUILD) -project Talos.xcodeproj -scheme Talos -configuration Debug -derivedDataPath .build \
	    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY="$$TALOS_SIGN_IDENTITY" build; \
	else \
	  $(XCODEBUILD) -project Talos.xcodeproj -scheme Talos -configuration Debug -derivedDataPath .build CODE_SIGNING_ALLOWED=NO build; \
	fi

RELEASE_PRODUCT := $(QA_DIR)/release/Build/Products/Release/Talos.app
PACKAGE := python3 -B apps/macos/scripts/package-release.py
BRIDGE_TEST = TALOS_NATIVE_HOST_BIN="$(1)/Contents/Helpers/TalosNativeHost" TALOS_EXTENSION_DIR="$(1)/Contents/Resources/talos-browser" node --test apps/macos/Tools/BrowserBridge/*.mjs

release-build:
	$(XCODEBUILD) -project "$(MACOS_PROJECT)" -scheme Talos -configuration Release -destination 'generic/platform=macOS' \
	  -derivedDataPath "$(QA_DIR)/release" CODE_SIGNING_ALLOWED=NO build

release-local: release-build
	$(PACKAGE) local "$(RELEASE_PRODUCT)"

release-check: release-local
	python3 -B apps/macos/Tools/test_release.py
	$(call BRIDGE_TEST,$(CURDIR)/apps/macos/.build/Release/Talos.app)

RELEASE_LIVE_MODEL ?= qwen3.5:4b-q4_K_M
release-smoke release-live: release-check
	$(SWIFT_QA) apps/macos/Tools/LocalizationEval/main.swift -o "$(QA_DIR)/localization-eval"
	"$(QA_DIR)/localization-eval" "$(CURDIR)/apps/macos/.build/Release/Talos.app" \
	  $(if $(filter release-live,$@),--release-live "$(RELEASE_LIVE_MODEL)",--release-smoke)

release-distribution:
	$(PACKAGE) preflight
	$(MAKE) release-check
	$(PACKAGE) distribution "$(RELEASE_PRODUCT)"

test:
	$(XCODEBUILD) -project "$(MACOS_PROJECT)" -scheme TalosTests -configuration Debug -destination 'platform=macOS' \
	  -derivedDataPath "$(TEST_DERIVED_DATA)" CODE_SIGNING_ALLOWED=NO build-for-testing
	"$$(xcode-select -p)/Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest" \
	  "$(TEST_DERIVED_DATA)/Build/Products/Debug/TalosTests.xctest"

agent-smoke: build
	python3 -B apps/macos/Tools/AgentSmoke/run.py

agent-live: build
	python3 -B apps/macos/Tools/LiveAgent/run.py

agent-edit agent-guided agent-title: build
	python3 -B apps/macos/Tools/LiveAgent/run.py $(@:agent-%=%)

LIVE_MODEL ?= gemma4:12b
agent-workflows agent-transports agent-media agent-all: build
	python3 -B apps/macos/Tools/LiveAgent/run.py $(@:agent-%=%) "$(LIVE_MODEL)"

agent-capable: build
	python3 -B apps/macos/Tools/LiveAgent/run.py suite "$(LIVE_MODEL)"

agent-stress: build
	TALOS_SMOKE_CYCLES=50 python3 -B apps/macos/Tools/AgentSmoke/run.py

browser-bridge-test: build
	$(call BRIDGE_TEST,$(CURDIR)/apps/macos/.build/Build/Products/Debug/Talos.app)

desktop-live: build
	python3 -B apps/macos/Tools/DesktopSmoke/run.py --live

workflow-smoke: build
	python3 -B apps/macos/Tools/WorkflowSmoke/run.py

coverage-build:
	$(XCODEBUILD) $(COVERAGE_OPTIONS) -scheme Talos build
	$(XCODEBUILD) $(COVERAGE_OPTIONS) -scheme TalosTests build-for-testing

coverage coverage-live: coverage-build
	python3 -B apps/macos/Tools/Coverage/run.py "$(COVERAGE_DIR)" $(if $(filter coverage-live,$@),--ui)

test-xcode:
	$(XCODEBUILD) -project "$(MACOS_PROJECT)" -scheme TalosTests -configuration Debug -destination 'platform=macOS' \
	  -derivedDataPath "$(QA_DIR)/xcode-test" CODE_SIGNING_ALLOWED=NO test

run: build
	open apps/macos/.build/Build/Products/Debug/Talos.app

project:
	cd apps/macos && xcodegen generate

clean:
	rm -rf apps/macos/.build

semantic-heldout:
	mkdir -p "$(QA_DIR)"
	$(SWIFT_QA) -O apps/macos/Talos/SemanticIndex.swift apps/macos/Tools/SemanticEval/HeldOut/main.swift -o "$(QA_DIR)/semantic-heldout"
	"$(QA_DIR)/semantic-heldout" .

localization-check:
	python3 -B apps/macos/Tools/localization_check.py

localization-coverage:
	python3 -B apps/macos/Tools/localization_coverage.py

localization-test:
	python3 -B -m unittest discover -s apps/macos/Tools -p 'test_localization.py'

localization-format-eval:
	mkdir -p "$(QA_DIR)/localization-format.bundle"
	xcrun xcstringstool compile apps/macos/Talos/Localizable.xcstrings --output-directory "$(QA_DIR)/localization-format.bundle"
	$(SWIFT_QA) apps/macos/Tools/LocalizationFormatEval/main.swift -o "$(QA_DIR)/localization-format-eval"
	"$(QA_DIR)/localization-format-eval" "$(QA_DIR)/localization-format.bundle"

localization-eval localization-surfaces:
	mkdir -p "$(QA_DIR)"
	$(SWIFT_QA) apps/macos/Tools/LocalizationEval/main.swift -o "$(QA_DIR)/localization-eval"
	"$(QA_DIR)/localization-eval" $(if $(APP), "$(APP)") $(if $(filter localization-surfaces,$@),--surfaces-only)

semantic-eval:
	mkdir -p "$(QA_DIR)"
	$(SWIFT_QA) -O apps/macos/Talos/SemanticIndex.swift apps/macos/Tools/SemanticEval/main.swift -o "$(QA_DIR)/semantic-eval"
	"$(QA_DIR)/semantic-eval" .

ax-audit:
	@pid="$(PID)"; if [ -z "$$pid" ]; then pid=$$(pgrep -x Talos || true); fi; \
	  case "$$pid" in ''|*[!0-9]*) echo 'Start one Talos instance or pass PID=<Talos process ID>.' >&2; exit 2 ;; esac; \
	  mkdir -p "$(QA_DIR)" && $(SWIFT_QA) apps/macos/Tools/AXAudit.swift -o "$(QA_DIR)/ax-audit" && \
	  "$(QA_DIR)/ax-audit" "$$pid"

check: benchmark-test localization-check localization-coverage localization-test localization-format-eval agent-smoke browser-bridge-test test semantic-heldout

.PHONY: benchmark benchmark-test
BENCH_CLIENT ?= talos
BENCH_LIMIT ?= 100
BENCH_MODEL ?= $(if $(filter talos,$(BENCH_CLIENT)),$(LIVE_MODEL))
BENCH_OUTPUT ?= $(QA_DIR)/benchmark-$(BENCH_CLIENT)-$(shell date +%Y%m%d-%H%M%S).jsonl

benchmark-test:
	python3 -B -m unittest discover -s apps/macos/Tools/Benchmark -p 'test_*.py'

benchmark: benchmark-test $(if $(filter talos,$(BENCH_CLIENT)),build)
	python3 -B apps/macos/Tools/Benchmark/bench.py --client "$(BENCH_CLIENT)" $(if $(BENCH_MODEL),--model "$(BENCH_MODEL)") --limit "$(BENCH_LIMIT)" --output "$(BENCH_OUTPUT)"

.PHONY: agent-soak
SOAK_SECONDS ?= 3600
SOAK_CYCLES ?= 50
agent-soak: build
	python3 -B apps/macos/Tools/AgentSmoke/soak.py --seconds "$(SOAK_SECONDS)" --cycles "$(SOAK_CYCLES)"
