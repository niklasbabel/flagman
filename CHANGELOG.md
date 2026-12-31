# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.1] - 2026-12-31

### Fixed

- **Bootsnap & Bundler/Ruby 4.0 compatibility for structured Minitest evidence:** Added official Minitest 5 & 6 plugin discovery (`lib/minitest/flagman_run_evidence_plugin.rb`, complete no-op outside `flagman run`) and replaced `Kernel.prepend` in `flagman_run_hook.rb` with `Kernel#alias` (matching Bootsnap and RubyGems' own `require` chain) with idempotent reporter registration, so `flagman run --strict-evidence` works seamlessly under Rails 8.1 + Bootsnap + Zeitwerk + Bundler + Ruby 4.0 as well as standalone scripts.

## [0.2.0] - 2026-12-31

### Added

- **Structured Minitest Run Evidence Reporter (`"evidence": "minitest_reporter"`):** `flagman run` now injects a lazy `Kernel#require` hook (`flagman_run_hook.rb`) that adds zero overhead to non-Minitest Ruby processes (`rubocop`, `brakeman`, `rails setup`) and auto-registers `Flagman::RunEvidenceReporter` as soon as Minitest 5 or 6 loads. Executed tests, failures, errors, skips, and incomplete/aborted runs are recorded directly to private JSON evidence files rather than parsed from spoofable stdout, and coordinate seamlessly with `flagman system-tests` flake recovery records.
- **`--strict-evidence` flag on `flagman run` (and `strict_evidence: true` on `Flagman::GateResult`):** Fails closed if a command exits `0` without emitting structured Minitest reporter evidence or fresh JUnit XML (rejecting stdout-only spoofing).
- **Static Type Checking (`Steepfile` + `steep check`) & Linting (`.rubocop.yml` + `rubocop`):** Added `steep check` to the CI `types` job and a dedicated `lint` job in `.github/workflows/ci.yml`, fixing a `String | nil` slice return type in `Flagman::GateDatabasePrefix#runner_key` and shadowed `EOFError` rescue in `Flagman::ProcessRunner`.

## [0.1.3] - 2026-12-31

### Fixed

- **JUnit XML strictness:** Accept whitespace around `=` in `failures = "1"` / `errors = "1"` attributes and reject malformed XML documents with multiple root elements.
- **Ruby & Swift integrity precision:** Use an indentation-aware Ruby class/module scope stack so nested helper classes (`class FakeClient ... end`) do not cause false-red test removals while renaming `class AlphaTest` → `class BetaTest` above a context method is caught; catch deleting only a standalone `@Test` attribute above an unchanged Swift `func`, `@Test` with nested parentheses or intervening `@MainActor`, and Ruby `assert true, "covered by foo()"`.
- **Nested supervisor cleanup & `FLAGMAN_INTERACTIVE=1`:** `Flagman::ProcessRunner` now escalates to `KILL` on its child process group when terminated by an outer supervisor timeout and honors `FLAGMAN_INTERACTIVE=1` consistently with `ParallelSteps`.

## [0.1.2] - 2026-12-31

### Fixed

- **Recovered flaky system tests inside `flagman run`:** `Flagman::SystemTestRerun` now writes a structured recovery record into `flagman run`'s private `FLAGMAN_RUN_EVIDENCE_DIR` when a flaky test passes on rerun, so `flagman run --min-tests 1 -- flagman system-tests ...` passes cleanly and records `"recovered_flakes"` without double-counting reruns or trusting spoofable stdout.
- **Strict, fresh-only JUnit XML parsing:** `flagman run --junit GLOB` now rejects stale pre-existing XML files not written/updated during the current run, validates balanced XML tag nesting, inspects `<testsuites failures="..." errors="...">` root attributes, and handles `>` inside quoted `<testcase name="...">` attributes.
- **Multi-language & Ruby integrity edge cases:** Fixed Swift `#expect(true)` / `#require` / `XCTAssertTrue(true)` detection and multi-line `@Test\nfunc` removal, Ruby `assert true, "msg"` and same-file class-scoped test removal (`AlphaTest#test_smoke` vs `BetaTest#test_smoke`), nested Jest `__tests__/**` paths, and `./` normalization on `--ceiling-file`.
- **Zero orphaned processes on TTY:** `Flagman::ParallelSteps` and `Flagman::ProcessRunner` now isolate process groups with `in: File::NULL` by default (preventing both TTY `SIGTTIN` hangs and orphaned grandchildren); set `FLAGMAN_INTERACTIVE=1` for local interactive `debugger` runs.
- Granted `contents: write` in `.github/workflows/release.yml` so `rubygems/release-gem@v1` can push new release tags cleanly.

## [0.1.1] - 2026-12-31

### Added

- Shared `Flagman::ProcessRunner` for consistent process-group ownership, strict wall-clock timeouts (exit `124` even if a child catches `TERM` and exits `0`), and guaranteed cleanup of surviving descendants across `GateResult`, `SystemTestRerun`, and `ParallelSteps`.
- Language-agnostic JUnit XML verification in `flagman run --junit GLOB` (pure stdlib, zero runtime dependencies) with `"evidence": "junit_xml"` vs `"minitest_stdout"` in `flagman-result.json`.
- Multi-language test-integrity rules in `flagman integrity` (`--lang auto|ruby|js|python|go|swift`, `--path DIR`) covering Minitest, RSpec, Jest/Vitest/Playwright, pytest/unittest, Go tests, and Swift Testing/XCTest, plus trivialized assertion detection (`assert true`, `expect(true).toBe(true)`, `assert True`, `#expect(true)`).
- `bundler/gem_tasks` in `Rakefile` + `bundle install` in `.github/workflows/release.yml` so RubyGems Trusted Publishing (`rake release`) works end to end.

### Fixed

- `flagman run` now fails closed if a Minitest summary or JUnit XML reports non-zero `failures` or `errors` even when a piped command exits `0`.
- `flagman integrity` now passes `--src-prefix=a/ --dst-prefix=b/` to `git diff` (immune to `diff.noprefix=true`), scopes removed vs. added test cases per file, flags deleted ceiling files (`:deleted_ceiling_file`), parses flat top-level YAML ceilings, prefers live `gh pr view` over stale `GITHUB_EVENT_PATH`, and catches missing `gh` (`Errno::ENOENT`).
- `Flagman::SystemTestReporter` now matches Minitest 5's exact plain-string `--name` semantics and records `minitest_major` so reruns use `--include` on Minitest 6+ and preserve trailing flags like `--seed`.
- `Flagman::ParallelSteps` now supports both Rails 8.1 (`ci.results` booleans) and Rails `main`/8.2 (`[ok, title]` pairs) and preserves interactive TTY stdin during local non-CI runs.
- `Flagman::TestShard` uses the median duration weight for unweighted files when duration weights are provided (instead of mixing raw byte sizes with seconds); `flagman shard` normalizes leading `./` before filtering `test/system/` and rejects conflicting positional vs. `--shard` specs.
- Corrected README comparison of Rails 8.1 vs. Rails `main` and documented all CLI flags and environment variables.

## [0.1.0] - 2026-12-31

### Added

- Initial release of Flagman (`run`, `integrity`, `system-tests`, `shard`, `db-prefix`, `ParallelSteps`, `SystemTestRerun`, `TestIntegrityDiff`, `GateResult`, `TestShard`, `GateDatabasePrefix`, RBS types).
