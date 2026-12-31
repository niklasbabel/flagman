# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-31

### Added

- Unified `flagman` CLI (`run`, `integrity`, `system-tests`, `shard`, `db-prefix`, `version`, `help`).
- `Flagman::ParallelSteps` — fast-fail parallel step overlap for Rails 8+ `config/ci.rb` with exact argv preservation and process-group teardown.
- `Flagman::SystemTestRerun` + bundled Minitest 5 & 6 completion reporter (`lib/flagman/reporters/flagman_system_test_reporter.rb`) for crash-safe single reruns and loud GitHub Actions flake annotations.
- `Flagman::TestIntegrityDiff` — unified git-diff guard catching deleted/moved test files, removed cases, silent `skip`s, weakened `ORACLE_*` / snapshot assertions, and raised ceiling files without PR acknowledgement.
- `Flagman::GateResult` — process-group-owning CI wrapper with `INT`/`TERM` forwarding, `--min-tests` zero-work guard, symlink-safe atomic JSON output (`tmp/flagman-result.json`).
- `Flagman::TestShard` — deterministic longest-first bin-packing test sharder with strict input/weight validation.
- `Flagman::GateDatabasePrefix` — PostgreSQL 63-byte-safe per-runner, per-run database prefix generator.
- Bundled RBS type signatures (`sig/flagman.rbs`) and RubyGems Trusted Publishing workflow (`.github/workflows/release.yml`).
