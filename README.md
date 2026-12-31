# Flagman

[![CI](https://github.com/niklasbabel/flagman/actions/workflows/ci.yml/badge.svg)](https://github.com/niklasbabel/flagman/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE.txt)
[![Ruby >= 3.2](https://img.shields.io/badge/Ruby-%3E%3D%203.2-CC342D.svg)](https://www.ruby-lang.org/)

**The honest CI gate** — fast-fail parallel checks, crash-safe flaky reruns, zero-cheating test integrity, and deterministic sharding. Pure Ruby, zero runtime dependencies. Built for Rails 8+ and Minitest today, designed to grow across languages.

---

## Why Flagman?

Fast teams and AI coding agents ship at full speed — which turns small CI blind spots into real production outages:

- **Silent test cheating:** A PR adds `skip`, deletes a failing test, renames `*_test.rb` out of discovery, or bumps a query/audit ceiling — and CI happily reports green.
- **Vacuous greens:** A broken glob or skipped suite exits `0` with `0 runs`, and branch protection lets it merge.
- **Wasted CI minutes:** `bin/ci` runs RuboCop, Brakeman, audits, and tests sequentially — or runs them in parallel without cancelling the 10-minute test suite when RuboCop fails at second 4.
- **Noisy or hidden flakes:** Blind test retries swallow crashes and hide flakiness; zero retries waste 15-minute runs on one flaky Capybara click.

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

## How this compares to Rails 8.1's `group parallel:`

Rails 8.1 added `group "Checks", parallel: 3` to `ActiveSupport::ContinuousIntegration`. That runs static checks alongside each other, then waits for all of them before starting `Tests: Rails`.

Flagman goes further:

- **`Flagman::ParallelSteps.around`** overlaps RuboCop, Brakeman, audits, and `flagman integrity` **during** `Tests: Rails` — and **immediately kills the test process group** if any overlapped check fails.
- **`flagman integrity`** inspects the unified git diff so tests cannot be silently skipped, deleted, or weakened.
- **`flagman system-tests`** retries at most 5 failed Minitest system tests once with process-level completion evidence (compatible with Minitest 5 & 6) and emits GitHub Actions `::warning` annotations for flakes.
- **`flagman run`** wraps your entire CI command with process-group signal forwarding, a `--min-tests` zero-work guard, and atomic `tmp/flagman-result.json` output.

---

## Installation

Add Flagman to your `Gemfile` (`development` and `test` only — zero production footprint):

```ruby
group :development, :test do
  gem "flagman", github: "niklasbabel/flagman", tag: "v0.1.0", require: false
end
```

```bash
bundle install
```

> Flagman requires **Ruby >= 3.2** and has **zero runtime dependencies**.

---

## Quickstart (Rails 8+ `config/ci.rb`)

```ruby
# config/ci.rb
require "flagman"

CI.run do
  step "Setup", "bin/setup --skip-server"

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

Then wrap `bin/ci` in your CI workflow so a zero-test run can never pass green:

```bash
bundle exec flagman run --min-tests 1 -- bin/ci
```

---

## CLI Reference

Flagman ships a single executable: `flagman`.

| Command | What it does |
|---|---|
| `flagman run [opts] -- <cmd>` | Streams command output live, owns the child process group (`INT`/`TERM` forwarded), enforces `--min-tests N`, and writes atomic JSON results (`tmp/flagman-result.json` by default). |
| `flagman integrity [opts]` | Compares `HEAD` against `origin/main` (auto-fetches/unshallows in shallow clones) and fails on unacknowledged test deletions, skips, removed cases, weakened `ORACLE_*` / snapshot assertions, or raised ceiling files. |
| `flagman system-tests [opts] -- <cmd>` | Runs Minitest system tests with an injected Minitest 5/6 completion reporter. Retries up to 5 failures once, preserves crashes/signals, and announces flakes loudly. |
| `flagman shard [i/N] [opts]` | Deterministically partitions test files into balanced, pairwise-disjoint shards using longest-first bin packing (optional JSON duration weights). |
| `flagman db-prefix [opts]` | Generates a PostgreSQL 63-byte-safe per-runner, per-run database prefix (supports numeric run IDs and attempt keys like `12345_1`). |

### `flagman run`

```bash
bundle exec flagman run \
  --min-tests 1 \
  --output tmp/flagman-result.json \
  --timeout 1800 \
  -- bin/ci
```

Writes on success (and deletes any stale result file before running):

```json
{
  "schema": "flagman-result/v1",
  "tests_run": 1420,
  "wall_s": 84.12
}
```

### `flagman integrity`

```bash
bundle exec flagman integrity \
  --base-ref origin/main \
  --ceiling-file config/query_ceilings.yml
```

Environment variables (optional):

- `FLAGMAN_DIFF_BASE` (or `CI_DIFF_BASE`): explicit base commit SHA/ref
- `FLAGMAN_PR_BODY` (or `CI_PR_BODY`): PR description text (otherwise read from `GITHUB_EVENT_PATH` or `gh pr view`)
- `FLAGMAN_PR_NUMBER` (or `CI_PR_NUMBER`): PR number fallback for `gh pr view`

Acknowledgement lines in the PR body:

```markdown
Test change: test/models/order_test.rb — reason for removing or skipping
Gate change: config/query_ceilings.yml — owner-approved reason for raising ceiling
```

### `flagman system-tests`

```bash
bundle exec flagman system-tests --max-rerun 5 -- bin/rails test:system
```

- Preserves your launcher prefix (`bin/rails`, `bundle exec rails`, etc.) when building the targeted `--name` rerun.
- Compatible with **Minitest 5 and Minitest 6**, serial runs, and Rails `parallelize(workers:)`.
- Crashes, signals (`SIGINT`/`SIGTERM`), parallel worker failures, or skipped tests on rerun **never** clear a failure.

### `flagman shard`

```bash
files=$(bundle exec flagman shard 1/4 --weights tmp/test-timings.json)
bin/rails test $files
```

- Validates shard spec (`1 <= i <= N <= 64`) and refuses symlinks escaping `--root`.
- Fails closed if a shard selects 0 files unless `--allow-empty` is passed.

### `flagman db-prefix`

```bash
export DATABASE_PREFIX=$(bundle exec flagman db-prefix \
  --runner "$RUNNER_NAME" \
  --run-id "${GITHUB_RUN_ID}_${GITHUB_RUN_ATTEMPT}" \
  --stem myapp_gate)
```

Guaranteed to keep `"#{prefix}_development".bytesize <= 63`.

---

## Ruby API

Every primitive is also available directly in Ruby (with bundled RBS type signatures in `sig/flagman.rbs`):

- `Flagman::ParallelSteps.around(ci, checks, alongside: "Tests: Rails") { |overlap| ... }`
- `Flagman::TestIntegrityDiff.findings(diff_text, ceiling_files: [])`
- `Flagman::SystemTestRerun.new(command: %w[bin/rails test:system]).call`
- `Flagman::GateResult.new(command: %w[bin/ci], min_tests: 1).call`
- `Flagman::TestShard.parse("1/4").select(files, weights: {})`
- `Flagman::GateDatabasePrefix.for(runner_name:, run_id:, stem: "myapp_gate").to_s`

---

## Beyond Rails

Four of Flagman's six primitives (`integrity`, `run`, `shard`, and `db-prefix`) are conceptually language-agnostic. Flagman starts as a focused, zero-dependency Ruby gem because Rails 8 `config/ci.rb` and Minitest integration live in-process — while keeping the `flagman` CLI surface clean enough to support other test frameworks and ecosystems cleanly over time.

---

## Development

```bash
bundle install
bundle exec rake test
rbs -I sig validate
```

CI runs across **Ruby 3.2, 3.4, and 4.0** paired with both **Minitest 5 and Minitest 6**.

## License

MIT — see [LICENSE.txt](LICENSE.txt).
