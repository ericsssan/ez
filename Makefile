ZIG ?= zig

.PHONY: test test-fuzz test-js test-all build build-conformance test-conformance run napi ezlint ezlint-matrix ezlint-rules submodules

# Every target goes through `zig build`: ez's modules import the es_parser and
# ez_checker packages declared in build.zig.zon, which a bare `zig test` or
# `zig build-exe` invocation can't see.

# Unit, linter, error-recovery and config integration tests.
test:
	$(ZIG) build test

test-fuzz:
	$(ZIG) build fuzz

# JS unit tests against the freshly built ez.node (run `cd js && bun install` first).
test-js: napi
	cd tests/unit && bun test

build-conformance:
	$(ZIG) build conformance-runners

# Needs the parser corpora: git submodule update --init --depth 1 tests/conformance/{test262-parser-tests,test262,babel,typescript}
test-conformance: build-conformance
	scripts/check-parser-conformance.sh


test-differential: build napi
	bun tests/differential/run.js

differential-baseline: build napi
	bun tests/differential/run.js --save-baseline

test-e2e: build
	bash tests/e2e/run.sh

test-all: test test-fuzz test-js test-e2e test-differential test-conformance

build:
	$(ZIG) build -Doptimize=ReleaseFast

napi:
	$(ZIG) build napi

# ezlint: standalone CLI binary built by `bun build --compile`.
# Bun is bundled into the binary itself — no runtime Bun/Node dependency at
# install time.  Inputs: src/bun/lint.js (entry) + src/bun/lint-worker.js
# (worker — listed as a second entry so Bun follows it into the bundle even
# though `new URL("./lint-worker.js", import.meta.url)` is the runtime spawn).
# `--packages=bundle` inlines node_modules deps; src/bun/recommended-rules.js
# uses static requires so the rule modules + transitive deps come along.
#
# `--bytecode` enables JSC's bytecode cache for the bundled scripts.  A/B
# tested on bench/fixtures/typescript.js (8.7MB):
#   without --bytecode:  1365ms wall (single file), 1652ms (4 files)
#   with --bytecode:      788ms wall (single file), 1207ms (4 files)
# Trade: binary grows from 79MB → 167MB (+88MB for the cache).  Worth it
# for a CLI tool — the perf wins are 35-40% across both modes and beat
# even `bun run` from source (~860ms single-file).
EZ_BUN_TARGET ?= bun-darwin-arm64

# Regenerate src/bun/recommended-rules.js from the ESLint core rules dir.
# Run after an ESLint upgrade that adds/removes rules.  Output is a
# committed file (machine-generated but in-tree so it builds without
# extra steps); ezlint depends on it being current.
ezlint-rules:
	bun tools/gen-bundled-rules.js

ezlint: napi
	@mkdir -p dist
	bun build --compile --bytecode --packages=bundle --target=$(EZ_BUN_TARGET) \
	  ./src/bun/lint.js ./src/bun/lint-worker.js \
	  --outfile=dist/ezlint
	@ls -lh dist/ezlint

# Cross-platform build matrix. Each entry is out:zig-target:bun-target. For each,
# build the matching-arch native lib (so js/native-embed.mjs embeds the right
# ez.node into the binary) THEN bun-compile for that platform — order matters,
# `zig build napi -Dtarget=…` overwrites zig-out/lib/ez.node which the embed
# reads. The host lib is restored at the end so the dev tree is left native.
#
# darwin + linux. Windows still needs the opendir/readdir directory walker in
# napi.zig ported to Io.Dir.iterate (POSIX-only today); file stat/read already
# go through Io (cross-platform) after the napi.zig/module_cache.zig port.
EZLINT_MATRIX = darwin-arm64:aarch64-macos:bun-darwin-arm64 \
                darwin-x64:x86_64-macos:bun-darwin-x64 \
                linux-x64:x86_64-linux-gnu:bun-linux-x64 \
                linux-arm64:aarch64-linux-gnu:bun-linux-arm64

ezlint-matrix:
	@mkdir -p dist
	@for spec in $(EZLINT_MATRIX); do \
	  out=$${spec%%:*}; rest=$${spec#*:}; ztgt=$${rest%%:*}; btgt=$${rest##*:}; \
	  echo "=== ezlint-$$out  (zig=$$ztgt  bun=$$btgt) ==="; \
	  zig build napi -Dtarget=$$ztgt || exit 1; \
	  bun build --compile --packages=bundle --target=$$btgt \
	    ./src/bun/lint.js ./src/bun/lint-worker.js \
	    --outfile=dist/ezlint-$$out || exit 1; \
	  ls -lh dist/ezlint-$$out; \
	done
	@echo "--- restoring host native lib ---"; zig build napi >/dev/null

submodules:
	git submodule update --init --depth 1

run: build
	./zig-out/bin/ez $(ARGS)
