# Contributing to Flagman

Contributions are welcome! Flagman aims to stay **small, zero-dependency, and fail-closed**.

## Design guidelines

- **Zero runtime dependencies.** Pure Ruby stdlib (`>= 3.2`) only.
- **Fail closed on ambiguity.** Missing reports, crashes, signals, invalid shard specs, or symlinks in state paths must never turn green.
- **Test across Minitest 5 & 6.** Every change should pass under both `MINITEST_VERSION="~> 5.25"` and `MINITEST_VERSION="~> 6.0"`.
- **Keep RBS signatures in sync.** Update `sig/flagman.rbs` when changing public APIs and verify with `rbs -I sig validate`.
- **Prove every fix.** Include a regression test that fails before the change and passes after it.

## AI-assisted contributions

AI-assisted pull requests are welcome as long as **you** take full ownership of the submission:

- Read and understand every line of the diff.
- Reproduce the bug or verify the behavior locally (paste exact command output in the PR).
- Run both Minitest 5 and Minitest 6 suites plus `rbs -I sig validate`.

Unverified drive-by or speculative AI-generated PRs will be closed without extended review.

## Local setup

```bash
git clone https://github.com/niklasbabel/flagman.git
cd flagman
bundle install
bundle exec rake test
MINITEST_VERSION="~> 5.25" bundle exec rake test
rbs -I sig validate
```

## Releases

Flagman is configured for [RubyGems Trusted Publishing](https://guides.rubygems.org/trusted-publishing/) via `.github/workflows/release.yml` (OIDC, protected `release` environment, no long-lived API keys).
