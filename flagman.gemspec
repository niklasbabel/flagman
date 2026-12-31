# frozen_string_literal: true

require_relative "lib/flagman/version"

Gem::Specification.new do |spec|
  spec.name = "flagman"
  spec.version = Flagman::VERSION
  spec.authors = [ "Niklas Babel" ]
  spec.summary = "The honest CI gate: zero-cheating test integrity, JUnit/Minitest zero-work verification, fast-fail parallel Rails CI, and crash-safe flaky reruns."
  spec.description = <<~DESC.strip
    Pure-Ruby, zero-runtime-dependency CI gate toolkit. Provides multi-language
    PR test-integrity diff guards (Ruby, JS/TS, Python, Go, Swift), zero-work
    and JUnit XML / Minitest gate verification with strict timeout and process-group
    supervision, fast-failing parallel CI step overlap for Rails 8.1+ config/ci.rb,
    crash-safe flaky Minitest 5/6 system-test reruns, deterministic test sharding,
    and PostgreSQL 63-byte-safe per-runner database prefixes.
  DESC
  spec.homepage = "https://github.com/niklasbabel/flagman"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2.0"

  spec.metadata["source_code_uri"] = "https://github.com/niklasbabel/flagman"
  spec.metadata["changelog_uri"] = "https://github.com/niklasbabel/flagman/blob/main/CHANGELOG.md"
  spec.metadata["bug_tracker_uri"] = "https://github.com/niklasbabel/flagman/issues"
  spec.metadata["documentation_uri"] = "https://github.com/niklasbabel/flagman#readme"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.chdir(__dir__) do
    tracked = if File.directory?(File.join(__dir__, ".git"))
      IO.popen(%w[git ls-files -z], &:read).split("\x0")
    else
      Dir.glob("{lib,exe,sig}/**/*").select { |f| File.file?(f) } +
        %w[README.md CHANGELOG.md LICENSE.txt]
    end
    tracked.select do |f|
      f.start_with?("lib/", "exe/", "sig/") || %w[README.md CHANGELOG.md LICENSE.txt].include?(f)
    end.sort
  end

  spec.bindir = "exe"
  spec.executables = [ "flagman" ]
  spec.require_paths = [ "lib" ]
end
