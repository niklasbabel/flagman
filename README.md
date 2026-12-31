# Flagman

[![CI](https://github.com/niklasbabel/flagman/actions/workflows/ci.yml/badge.svg)](https://github.com/niklasbabel/flagman/actions/workflows/ci.yml)
[![Gem Version](https://badge.fury.io/rb/flagman.svg)](https://rubygems.org/gems/flagman)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE.txt)
[![Ruby >= 3.2](https://img.shields.io/badge/Ruby-%3E%3D%203.2-CC342D.svg)](https://www.ruby-lang.org/)

**The honest CI gate** — zero-cheating test integrity (Ruby, JS/TS, Python, Go, Swift), zero-work & JUnit XML verification, fast-fail parallel checks for Rails 8.1+ `config/ci.rb`, crash-safe flaky Minitest reruns, and deterministic test sharding. Pure Ruby, zero runtime dependencies.

---

## Why Flagman?

Fast teams and AI coding agents ship at full speed — which turns small CI blind spots into production outages:

- **Silent test cheating:** A PR adds `skip` / `.skip` / `@pytest.mark.skip`, deletes a test file, removes a test case, turns an assertion into `assert true`, or raises/deletes a ceiling file — and CI still goes green.
- **Vacuous greens:** A broken glob, skipped suite, or piped command without `pipefail` exits `0` with `0 runs` or `1 failures`, and branch protection merges it.
- **Wasted CI minutes:** `bin/ci` runs static checks and tests sequentially — or lets a 10-minute test suite keep burning runner time after RuboCop fails at second 4.
- **Hidden or noisy flakes:** Blind retries swallow crashes and hide flakiness; zero retries waste 15-minute runs on one flaky Capybara click.

**Flagman stands at the gate and raises the green flag only when the track is genuinely clear.**

### What happens when someone silently skips a test

```text
$ bundle exec flagman integrity
Test integrity: 1 finding(s).
  added_skip test/models/order_test.rb: skip "temporary" (UNACKNOWLEDGED)
A test or ORACLE_* constant was deleted, skipped, or weakened without a named reason.
Add one line per path in the PR body: Test change: <path> — <reason>
```

Once the author explains the intentional change in the PR description:

```markdown
Test change: test/models/order_test.rb — replaced by test/models/checkout_pricing_test.rb
```

```text
$ bundle exec flagman integrity
Test integrity: 1 finding(s).
  added_skip test/models/order_test.rb: skip "temporary" (acknowledged)
```

---

## How this compares to native Rails `config/ci.rb`

| Capability | Rails 8.1 | Rails `main` (upcoming 8.2) | Flagman |
|---|---|---|---|
| `config/ci.rb` (`ActiveSupport::ContinuousIntegration`) | Sequential `step`s | Adds `group parallel:` | Overlaps static checks **during** `Tests: Rails` |
| Immediately kills `Tests: Rails` when an overlapped check fails | No | No | **Yes** (`Flagman::ParallelSteps.around`, Rails 8.1 & `main` compatible) |
| PR test-integrity diff guard (Ruby, JS/TS, Python, Go, Swift) | No | No | **Yes** (`flagman integrity`) |
| Crash-safe single flaky Minitest rerun + GitHub annotations | No | No | **Yes** (`flagman system-tests`, Minitest 5 & 6) |
| Zero-work guard + structured Minitest reporter / JUnit XML verification + timeout enforcement | No | No | **Yes** (`flagman run`) |

---

## Installation

Add Flagman to your `Gemfile` (`development` and `test` only — zero production footprint):

```bash
bundle add flagman --group development,test --require=false
```

Or manually in your `Gemfile`:

```ruby
group :development, :test do
  gem "flagman", require: false
end
```

> Requires **Ruby >= 3.2** and has **zero runtime dependencies**.

---

## Quickstart (Rails 8.1+ `config/ci.rb`)

```ruby
# config/ci.rb
require "flagman"

CI.run do
  step "Setup", "bin/setup --skip-server"
  step "Security: Gem audit", "bin/bundler-audit"
  step "Security: Importmap audit", "bin/importmap audit"

  checks = [
    [ "Style: Ruby", "bin/rubocop" ],
    [ "Security: Brakeman", "bin/brakeman --quiet --no-pager --exit-on-warn --exit-on-error" ],
    [ "Audit: Test integrity", "bundle exec flagman integrity" ]
  ]

  Flagman::ParallelSteps.around(self, checks, alongside: "Tests: Rails") do |overlap|
    overlap.step "Tests: Rails", "bin/rails db:test:prepare test"
  end

  step "Tests: System", "bundle exec flagman system-tests bin/rails test:system"
  step "Tests: Seeds", "env RAILS_ENV=test bin/rails db:seed:replant"
end
```

Then wrap your CI command so a zero-test run, failed suite, or timeout can never pass green:

```bash
# Rails / Minitest
bundle exec flagman run --min-tests 1 -- bin/ci

# Any language emitting JUnit XML (Jest, Vitest, Pytest, Go, Swift, RSpec)
flagman run --junit "reports/**/*.xml" --min-tests 1 -- pytest --junitxml=reports/junit.xml
```

---

## CLI Reference

Flagman ships a single executable: `flagman`.

| Command | Scope | What it does |
|---|---|---|
| `flagman run [opts] -- <cmd>` | **Any language** (`--junit`) & Minitest | Streams output live, supervises the full process group (`INT`/`TERM` forwarded, descendants cleaned up), enforces `--timeout` & `--min-tests`, fails on any reported failure/error, and writes atomic JSON (`tmp/flagman-result.json`). |
| `flagman integrity [opts]` | **Ruby, JS/TS, Python, Go, Swift** | Inspects the unified git diff (immune to `diff.noprefix=true`, auto-fetches/unshallows in shallow clones) and fails on unacknowledged test deletions, skips, removed cases, trivialized assertions (`assert true`), weakened `ORACLE_*`/snapshot heredocs, or raised/deleted ceiling files. |
| `flagman system-tests [opts] -- <cmd>` | **Rails / Minitest 5 & 6** | Runs Minitest system tests with an injected completion reporter. Retries up to 5 failures once (`--include` on Minitest 6, `--name` on Minitest 5), preserves trailing flags (`--seed`), never clears crashes/timeouts/signals, and announces flakes loudly. |
| `flagman shard [i/N] [opts]` | **Any test suite** | Deterministically partitions test files into balanced, pairwise-disjoint shards via longest-first bin packing (optional JSON duration weights; unweighted files use median duration instead of raw bytes). |
| `flagman db-prefix [opts]` | **Any PostgreSQL app** | Prints a 63-byte-safe per-runner, per-run PostgreSQL database prefix (supports numeric run IDs and attempt keys like `12345_1`). |

### `flagman run`

```bash
bundle exec flagman run \
  --min-tests 1 \
  --strict-evidence \
  --output tmp/flagman-result.json \
  --junit "tmp/junit/*.xml" \
  --timeout 1800 \
  -- bin/ci
```

- **Structured Minitest evidence (automatic):** When `--junit` is not set, `flagman run` injects a lightweight lazy hook (`RUBYOPT=-rflagman_run_hook`) that activates only when a child loads Minitest 5 or 6, recording per-process completion JSON (`"evidence": "minitest_reporter"`) and ignoring spoofable stdout text. Non-Minitest Ruby processes (`rubocop`, `brakeman`, `rails setup`) pay zero overhead.
- **`--strict-evidence`:** Fail closed if neither structured Minitest reporter evidence nor fresh JUnit XML was produced (rejects stdout-only output).
- Environment variables: `FLAGMAN_RESULT_PATH` (default `tmp/flagman-result.json`), `FLAGMAN_JUNIT_GLOB`.
- Writes on verified success (and deletes any stale result file before running):

```json
{
  "schema": "flagman-result/v1",
  "evidence": "minitest_reporter",
  "tests_run": 1420,
  "wall_s": 84.12
}
```

### `flagman integrity`

```bash
bundle exec flagman integrity \
  --base-ref origin/main \
  --lang auto \
  --path test \
  --ceiling-file config/query_ceilings.yml
```

- **Failing findings (exit 1 unless acknowledged):** `deleted_test_file`, `removed_test_case`, `added_skip`, `weakened_assertion`, `changed_snapshot`, `changed_oracle`, `raised_ceiling`, `deleted_ceiling_file`.
- **Report-only findings (printed, exit 0):** `removed_assertions` (net assertion count drop, so extracting test helpers does not false-positive).
- **Languages (`--lang`):** `auto` (default), `ruby` (Minitest + RSpec), `js` (Jest/Vitest/Playwright `.test`/`.spec`), `python` (`test_*.py` / `*_test.py`), `go` (`*_test.go`), `swift` (`*Test.swift` / `*Tests.swift`).
- **Environment variables:** `FLAGMAN_DIFF_BASE` (or `CI_DIFF_BASE`), `FLAGMAN_PR_BODY` (or `CI_PR_BODY`), `FLAGMAN_PR_NUMBER` (or `CI_PR_NUMBER`), `GITHUB_EVENT_PATH`.

Acknowledgement lines in the PR body:

```markdown
Test change: test/models/order_test.rb — reason for removing or skipping
Gate change: config/query_ceilings.yml — owner-approved reason for raising/removing ceiling
```

### `flagman system-tests`

```bash
bundle exec flagman system-tests \
  --max-rerun 5 \
  --rerun-arg --verbose \
  --timeout 1200 \
  -- bin/rails test:system
```

### `flagman shard`

```bash
files=$(bundle exec flagman shard 1/4 \
  --glob "test/**/*_test.rb" \
  --root test \
  --weights tmp/test-timings.json)
bin/rails test $files
```

- Options: `--shard i/N` (or positional `i/N`), `--glob PATTERN`, `--root DIR`, `--include-system`, `--weights FILE`, `--allow-empty`.
- Environment variables: `FLAGMAN_TEST_SHARD` (or `CI_TEST_SHARD`).

### `flagman db-prefix`

```bash
export DATABASE_PREFIX=$(bundle exec flagman db-prefix \
  --runner "$RUNNER_NAME" \
  --run-id "${GITHUB_RUN_ID}_${GITHUB_RUN_ATTEMPT}" \
  --stem flagman_gate)
```

Guaranteed to keep `"#{prefix}_development".bytesize <= 63`.

---

## Ruby API

Every primitive is also available directly in Ruby (with bundled RBS type signatures in `sig/flagman.rbs`):

- `Flagman::ParallelSteps.around(ci, checks, alongside: "Tests: Rails") { |overlap| ... }`
- `Flagman::TestIntegrityDiff.findings(diff_text, ceiling_files: [], language: :auto)`
- `Flagman::SystemTestRerun.new(command: %w[bin/rails test:system]).call`
- `Flagman::GateResult.new(command: %w[bin/ci], min_tests: 1, junit_glob: nil, strict_evidence: false).call`
- `Flagman::TestShard.parse("1/4").select(files, weights: {})`
- `Flagman::GateDatabasePrefix.for(runner_name:, run_id:, stem: "flagman_gate").to_s`

---

## Development

```bash
bundle install
bundle exec rake test
rbs -I sig validate
steep check
rubocop
```

CI runs across **Ruby 3.2, 3.4, and 4.0** paired with both **Minitest 5 and Minitest 6**, plus static type checking (`rbs` + `steep`) and linting (`rubocop`).

## License

MIT — see [LICENSE.txt](LICENSE.txt).
