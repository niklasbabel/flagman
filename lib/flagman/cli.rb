# frozen_string_literal: true

require "json"
require "open3"
require "optparse"
require_relative "version"
require_relative "gate_result"
require_relative "system_test_rerun"
require_relative "test_integrity_diff"
require_relative "test_shard"
require_relative "gate_database_prefix"

module Flagman
  # Unified CLI dispatcher for `flagman <command> [options]`.
  # Returns an integer exit status so every subcommand can be tested in-process.
  class CLI
    COMMANDS = %w[run integrity system-tests shard db-prefix version help].freeze

    def self.run(argv = ARGV, out: $stdout, err: $stderr, env: ENV)
      new(out:, err:, env:).call(argv)
    end

    def initialize(out: $stdout, err: $stderr, env: ENV)
      @out = out
      @err = err
      @env = env
    end

    def call(argv)
      args = Array(argv).map(&:to_s)
      command = args.shift

      case command
      when nil, "help", "-h", "--help"
        @out.puts(main_help)
        0
      when "version", "-v", "--version"
        @out.puts("flagman #{Flagman::VERSION}")
        0
      when "run"
        run_gate(args)
      when "integrity"
        run_integrity(args)
      when "system-tests"
        run_system_tests(args)
      when "shard"
        run_shard(args)
      when "db-prefix"
        run_db_prefix(args)
      else
        @err.puts("flagman: unknown command #{command.inspect}\n\n#{main_help}")
        2
      end
    rescue OptionParser::ParseError, ArgumentError, JSON::ParserError => e
      @err.puts("flagman: #{e.message}")
      2
    end

    private

    def main_help
      <<~HELP
        flagman #{Flagman::VERSION} — The honest CI gate.

        Usage: flagman <command> [options]

        Commands:
          run           Wrap a CI command, enforce --min-tests (Minitest or --junit XML), and write JSON
          integrity     Fail if a PR deletes, skips, or weakens tests (Ruby, JS/TS, Python, Go, Swift)
          system-tests  Rerun up to 5 flaky Minitest system tests once and report flakes
          shard         Deterministically partition test files across i/N shards
          db-prefix     Print a PostgreSQL 63-byte-safe per-runner database prefix
          version       Print the flagman version
          help          Show this help message

        Run `flagman <command> --help` for command-specific options.
      HELP
    end

    def run_gate(args)
      result_path = @env.fetch("FLAGMAN_RESULT_PATH", GateResult::DEFAULT_RESULT_PATH)
      min_tests = 0
      timeout = nil
      junit_glob = @env["FLAGMAN_JUNIT_GLOB"]
      strict_evidence = false
      show_help = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: flagman run [--output PATH] [--min-tests N] [--junit GLOB] [--strict-evidence] [--timeout SECS] -- <command ...>"
        opts.on("--output PATH", "--result-path PATH", "Where to write JSON result on success (default: #{GateResult::DEFAULT_RESULT_PATH})") { |p| result_path = p }
        opts.on("--min-tests N", Integer, "Fail closed if fewer than N non-skipped tests ran") { |n| min_tests = n }
        opts.on("--junit GLOB", "Parse JUnit XML files matching GLOB instead of Minitest (language-agnostic)") { |g| junit_glob = g }
        opts.on("--strict-evidence", "Refuse stdout-regex fallback; require structured Minitest reporter or JUnit XML evidence") { strict_evidence = true }
        opts.on("--timeout SECS", Float, "Optional wall-clock timeout in seconds") { |v| timeout = v }
        opts.on("-h", "--help", "Show help") { show_help = true }
      end
      parser.order!(args)

      if show_help
        @out.puts(parser)
        return 0
      end

      args.shift if args.first == "--"
      if args.empty?
        @err.puts(parser.banner)
        return 2
      end
      raise ArgumentError, "--min-tests must be >= 0" if min_tests.negative?
      raise ArgumentError, "--timeout must be finite and positive" if timeout && (!timeout.finite? || !timeout.positive?)

      GateResult.new(command: args, result_path:, out: @out, min_tests:, timeout:, junit_glob:, strict_evidence:).call
    end

    def run_system_tests(args)
      rerun_args = []
      max_rerun = SystemTestRerun::MAX_RERUN
      timeout = nil
      show_help = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: flagman system-tests [--max-rerun N] [--rerun-arg ARG ...] [--timeout SECS] [--] <command ...>"
        opts.on("--max-rerun N", Integer, "Maximum failed tests eligible for a single rerun (default: #{SystemTestRerun::MAX_RERUN})") { |n| max_rerun = n }
        opts.on("--rerun-arg ARG", "Extra argument passed to rerun command (repeatable)") { |v| rerun_args << v }
        opts.on("--timeout SECS", Float, "Optional wall-clock timeout per attempt") { |v| timeout = v }
        opts.on("-h", "--help", "Show help") { show_help = true }
      end
      parser.order!(args)

      if show_help
        @out.puts(parser)
        return 0
      end

      args.shift if args.first == "--"
      if args.empty?
        @err.puts(parser.banner)
        return 2
      end
      raise ArgumentError, "--max-rerun must be >= 0" if max_rerun.negative?
      raise ArgumentError, "--timeout must be finite and positive" if timeout && (!timeout.finite? || !timeout.positive?)

      SystemTestRerun.new(command: args, out: @out, env: @env, max_rerun:, rerun_args:, timeout:).call
    end

    def run_integrity(args)
      ceiling_files = []
      base_ref = "origin/main"
      language = :auto
      paths = []
      show_help = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: flagman integrity [--base-ref REF] [--lang auto|ruby|js|python|go|swift] [--path DIR ...] [--ceiling-file PATH ...]"
        opts.on("--base-ref REF", "Default base ref when FLAGMAN_DIFF_BASE/CI_DIFF_BASE is unset (default: origin/main)") { |v| base_ref = v }
        opts.on("--lang LANG", "Language rules: auto, ruby, js, python, go, swift (default: auto)") { |v| language = v.to_sym }
        opts.on("--path PATH", "Limit diff inspection to specific path(s) (repeatable; default: whole repo)") { |p| paths << p }
        opts.on("--ceiling-file PATH", "Additional gate ceiling file to guard (repeatable)") { |p| ceiling_files << p.delete_prefix("./") }
        opts.on("-h", "--help", "Show help") { show_help = true }
      end
      parser.parse!(args)

      if show_help
        @out.puts(parser)
        return 0
      end

      unless TestIntegrityDiff::SUPPORTED_LANGUAGES.include?(language)
        raise ArgumentError, "unsupported --lang #{language.inspect} (expected #{TestIntegrityDiff::SUPPORTED_LANGUAGES.join(', ')})"
      end

      head_sha = verify_commit("HEAD")
      unless head_sha
        @err.puts("Test integrity: cannot resolve HEAD commit.")
        return 1
      end

      base_sha, early_rc = resolve_base(base_ref)
      return early_rc unless early_rc.nil?

      diff_cmd = [
        "diff", "--no-color", "--no-ext-diff", "--no-textconv",
        "--src-prefix=a/", "--dst-prefix=b/",
        "-M", "-U100000", base_sha, head_sha
      ]
      if !paths.empty? || !ceiling_files.empty?
        guarded = (paths.empty? ? [ "." ] : paths) + ceiling_files
        diff_cmd.push("--", *guarded.uniq)
      end

      diff, git_err, ok = run_git(*diff_cmd)
      unless ok
        @err.puts("Test integrity: git diff #{base_sha} #{head_sha} failed:\n#{git_err}")
        return 1
      end

      if diff.strip.empty?
        @out.puts("Test integrity: no test changes need a reason.")
        return 0
      end

      findings = TestIntegrityDiff.findings(diff, ceiling_files:, language:)
      if findings.empty?
        @out.puts("Test integrity: no test changes need a reason.")
        return 0
      end

      body, body_err = resolve_pr_body
      if body_err
        @err.puts(body_err)
        return 1
      end

      text, exit_status = TestIntegrityDiff.report(findings, body)
      (exit_status.zero? ? @out : @err).puts(text)
      exit_status
    end

    def run_shard(args)
      flag_spec = nil
      env_spec = @env["FLAGMAN_TEST_SHARD"] || @env["CI_TEST_SHARD"]
      glob = "test/**/*_test.rb"
      root = "test"
      exclude_system = true
      allow_empty = false
      weights_path = nil
      show_help = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: flagman shard [i/N] [--shard i/N] [--glob PATTERN] [--root DIR] [--include-system] [--weights FILE] [--allow-empty]"
        opts.on("--shard SPEC", "Shard index/count (e.g. 1/3)") { |v| flag_spec = v }
        opts.on("--glob PATTERN", "Glob pattern for test files (default: test/**/*_test.rb)") { |v| glob = v }
        opts.on("--root DIR", "Root directory for symlink-containment checks (default: test)") { |v| root = v }
        opts.on("--include-system", "Include test/system/**/*_test.rb") { exclude_system = false }
        opts.on("--weights FILE", "Optional JSON map of path => seconds") { |v| weights_path = v }
        opts.on("--allow-empty", "Exit 0 instead of failing when this shard has no files") { allow_empty = true }
        opts.on("-h", "--help", "Show help") { show_help = true }
      end
      parser.parse!(args)

      if show_help
        @out.puts(parser)
        return 0
      end

      raise ArgumentError, "unexpected extra arguments: #{args.drop(1).join(' ')}" if args.size > 1

      pos_spec = args.first
      if pos_spec && flag_spec && pos_spec.strip != flag_spec.strip
        raise ArgumentError, "conflicting shard specs: positional #{pos_spec.inspect} vs --shard #{flag_spec.inspect}"
      end

      spec = flag_spec || pos_spec || env_spec
      shard = TestShard.parse(spec)
      raise ArgumentError, "root directory does not exist: #{root}" unless File.directory?(root)

      root_real = File.realpath(root)
      files = Dir.glob(glob).select do |f|
        next false unless File.file?(f)
        next false if File.symlink?(f)

        real = File.realpath(f)
        real == root_real || real.start_with?("#{root_real}#{File::SEPARATOR}")
      end
      files.map! { |f| f.delete_prefix("./") }
      files.reject! { |f| f.start_with?("test/system/") } if exclude_system
      weights = weights_path ? JSON.parse(File.read(weights_path)) : {}

      selected = shard.select(files, weights:)
      if selected.empty? && !allow_empty
        @err.puts("flagman shard: shard #{shard.index}/#{shard.count} selected 0 files (pass --allow-empty to allow)")
        return 1
      end

      @out.puts(selected) unless selected.empty?
      0
    end

    def run_db_prefix(args)
      runner_name = @env["RUNNER_NAME"]
      run_id = @env["GITHUB_RUN_ID"]
      stem = GateDatabasePrefix::DEFAULT_STEM
      show_help = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: flagman db-prefix --runner NAME --run-id ID [--stem STEM]"
        opts.on("--runner NAME", "Runner or host name (default: $RUNNER_NAME)") { |v| runner_name = v }
        opts.on("--run-id ID", "Numeric run ID or attempt key like 12345_1 (default: $GITHUB_RUN_ID)") { |v| run_id = v }
        opts.on("--stem STEM", "Prefix stem (default: #{GateDatabasePrefix::DEFAULT_STEM})") { |v| stem = v }
        opts.on("-h", "--help", "Show help") { show_help = true }
      end
      parser.parse!(args)

      if show_help
        @out.puts(parser)
        return 0
      end

      @out.puts(GateDatabasePrefix.for(runner_name:, run_id:, stem:).to_s)
      0
    end

    def run_git(*git_args)
      out, err, status = Open3.capture3("git", *git_args)
      [ out, err, status.success? ]
    rescue Errno::ENOENT => e
      [ "", e.message, false ]
    end

    def verify_commit(rev)
      return nil if rev.to_s.strip.empty?

      out, _err, ok = run_git("rev-parse", "--verify", "--end-of-options", "#{rev}^{commit}")
      ok ? out.strip : nil
    end

    def resolve_base(base_ref)
      explicit = (@env["FLAGMAN_DIFF_BASE"] || @env["CI_DIFF_BASE"]).to_s.strip
      unless explicit.empty?
        sha = verify_commit(explicit)
        return [ sha, nil ] if sha

        @err.puts("Test integrity: diff base #{explicit.inspect} is not a valid commit.")
        return [ nil, 1 ]
      end

      out, _err, ok = run_git("merge-base", "HEAD", "--", base_ref)
      return [ out.strip, nil ] if ok && !out.strip.empty?

      if base_ref.start_with?("origin/")
        branch = base_ref.delete_prefix("origin/")
        run_git("fetch", "--no-tags", "origin", "#{branch}:refs/remotes/origin/#{branch}")
        out, _err, ok = run_git("merge-base", "HEAD", "--", base_ref)
        return [ out.strip, nil ] if ok && !out.strip.empty?

        shallow, _err, shallow_ok = run_git("rev-parse", "--is-shallow-repository")
        if shallow_ok && shallow.strip == "true"
          run_git("fetch", "--no-tags", "--unshallow", "origin")
          out, _err, ok = run_git("merge-base", "HEAD", "--", base_ref)
          return [ out.strip, nil ] if ok && !out.strip.empty?
        end
      end

      head = verify_commit("HEAD")
      ref_sha = verify_commit(base_ref)
      if head && ref_sha && head == ref_sha
        @out.puts("Test integrity: HEAD matches #{base_ref}, nothing to compare.")
        return [ nil, 0 ]
      end

      @err.puts("Test integrity: cannot resolve a diff base against #{base_ref}. Set FLAGMAN_DIFF_BASE or fetch #{base_ref}.")
      [ nil, 1 ]
    end

    def resolve_pr_body
      return [ @env["FLAGMAN_PR_BODY"], nil ] unless @env["FLAGMAN_PR_BODY"].nil?
      return [ @env["CI_PR_BODY"], nil ] unless @env["CI_PR_BODY"].nil?

      event_body = nil
      event_pr_number = nil
      event_path = @env["GITHUB_EVENT_PATH"].to_s
      if !event_path.empty? && File.readable?(event_path)
        begin
          payload = JSON.parse(File.read(event_path))
          body = payload.dig("pull_request", "body")
          event_body = body.to_s unless body.nil?
          num = payload.dig("pull_request", "number")
          event_pr_number = num.to_s if num.is_a?(Integer) && num.positive?
        rescue JSON::ParserError
          nil
        end
      end

      pr_num = (@env["FLAGMAN_PR_NUMBER"] || @env["CI_PR_NUMBER"] || event_pr_number).to_s.strip
      if !pr_num.empty? && !pr_num.match?(/\A[1-9]\d*\z/)
        return [ nil, "Test integrity: invalid PR number #{pr_num.inspect}" ]
      end

      # Prefer live `gh pr view` when available (picks up PR body edits on reruns),
      # gracefully falling back to GITHUB_EVENT_PATH or empty string when `gh` is
      # absent or lacks pull-requests:read permissions.
      cmd = [ "gh", "pr", "view", "--json", "body", "-q", ".body" ]
      cmd.push("--", pr_num) unless pr_num.empty?
      begin
        out, _err, status = Open3.capture3(*cmd)
        return [ out, nil ] if status.success?
      rescue Errno::ENOENT
        nil
      end

      [ event_body || "", nil ]
    end
  end
end
