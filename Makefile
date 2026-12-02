.PHONY: test test-fast test-cargo test-compose golden check check-fast check-build golden-update vet-lock audit

# Every cargo invocation shares one target dir, so gpui compiles once for the whole suite.
# Respect exec-runner's CARGO_TARGET_DIR when set; default to $(CURDIR)/target locally.
CARGO_TARGET_DIR ?= $(CURDIR)/target
export CARGO_TARGET_DIR

# Ruby only: refusals, dependency analysis, goldens, and which files an edit rewrites.
test-fast:
	ruby -Ilib -Itest -e 'Dir.glob("test/test_*.rb").sort.each { |f| require "./#{f}" }'

# Builds the example: the state crate's reactivity tests (no gpui), the whole workspace against gpui, and the
# incremental rebuild (one view edited -> that view's crate and the app recompile, nothing else).
test-cargo:
	GPUI_DSL_CARGO=1 ruby -Ilib -Itest test/test_e2e.rb

# Builds the themes example composed with a clap command into one binary by the r2r kernel, and runs the command.
test-compose:
	GPUI_DSL_CARGO=1 ruby -Ilib -Itest test/test_compose.rb

# Re-resolve the dependency set emitted workspaces start from (lib/gpui_dsl/vetted/Cargo.lock). Pins libc to
# 0.2.189, which still has the ENOATTR gpui's xattr 0.2 dependency needs (0.2.191 does not; other crates in the
# tree need at least 0.2.18x, so an older pin does not resolve).
# Builds then run with --locked against it (`Lockfile.pin`), so it must hold every crate the emitter can declare and the
# example bindings name: the pedal example uses all of them (unicode-segmentation for its text field, proptest for its
# laws, gpui's test support for its window laws, midir for its MIDI binding). midir resolves for every platform, so the
# lock holds coremidi, alsa and the Windows crates alike. The inbox's --locked build (make test-cargo) checks that
# nothing it needs is missing. Run `make check` before committing the new lock.
# gpui-component 0.5.1 (the `tree` element) is added by hand: no example uses a tree yet. It is the last release
# built on gpui 0.2.2; the later ones (gpui-kit) need another gpui.
vet-lock:
	rm -rf build/vet
	ruby -Ilib exe/gpui_dsl emit examples/pedal.rbst -o build/vet
	rm -f build/vet/Cargo.lock
	cargo add --manifest-path build/vet/store/Cargo.toml gpui-component@=0.5.1
	cargo add --manifest-path build/vet/state/Cargo.toml jiff@0.2
	cargo generate-lockfile --manifest-path build/vet/Cargo.toml
	cargo update --manifest-path build/vet/Cargo.toml -p libc --precise 0.2.189
	mkdir -p lib/gpui_dsl/vetted
	cp build/vet/Cargo.lock lib/gpui_dsl/vetted/Cargo.lock
	@if cargo audit --version >/dev/null 2>&1; then $(MAKE) audit; else \
		echo "vet-lock: the lock is made, but its advisories are NOT checked: cargo-audit is not installed."; \
		echo "  cargo install cargo-audit --locked, then: make audit"; fi

# RustSec advisories against the vetted set: every generated workspace's lock is a part of it. Needs cargo-audit:
# without it this says how to get it and fails, so `make check` never passes with the advisories unread.
audit:
	@cargo audit --version >/dev/null 2>&1 || { \
		echo "audit: cargo-audit is not installed: cargo install cargo-audit --locked"; exit 1; }
	cargo audit --file lib/gpui_dsl/vetted/Cargo.lock

golden:
	GOLDEN=update ruby -Ilib -Itest test/test_golden.rb

# The names the raj-dev hooks call (dsl-check runs check-fast), same as the other dialects.
check-fast: test-fast

check-build: test-cargo

golden-update: golden

check: test-fast test-cargo test-compose audit

test: check
