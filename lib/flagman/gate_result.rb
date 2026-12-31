# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "tempfile"
require_relative "process_runner"

module Flagman
  # Wraps a CI command (e.g. `bin/ci`, `npm test`, `pytest`), streams its output
  # live, owns the child process group (forwarding INT/TERM and enforcing
  # wall-clock deadlines), verifies executed non-skipped tests via JUnit XML or
  # Minitest summaries (failing closed on reported failures/errors or zero work),
  # and atomically writes a structured JSON result file on success.
  class GateResult
    DEFAULT_RESULT_PATH = "tmp/flagman-result.json"
    SCHEMA = "flagman-result/v1"
    ANSI_ESCAPE = /\e\[[0-9;]*[A-Za-z]/
    MINITEST_SUMMARY = /^\s*(\d+)\s+runs,\s+(\d+)\s+assertions,\s+(\d+)\s+failures,\s+(\d+)\s+errors,\s+(\d+)\s+skips\s*$/
    SYSTEM_ROOT_SYMLINKS = %w[/var /tmp /etc].freeze

    Summary = Data.define(:tests_run, :failures, :errors, :skips, :evidence)

    def self.parse_minitest(output)
      clean = output.to_s.gsub(ANSI_ESCAPE, "")
      runs_total = 0
      failures_total = 0
      errors_total = 0
      skips_total = 0

      clean.scan(MINITEST_SUMMARY).each do |runs, _assertions, failures, errors, skips|
        runs_total += runs.to_i
        failures_total += failures.to_i
        errors_total += errors.to_i
        skips_total += skips.to_i
      end

      Summary.new(
        tests_run: [ runs_total - skips_total, 0 ].max,
        failures: failures_total,
        errors: errors_total,
        skips: skips_total,
        evidence: "minitest_stdout"
      )
    end

    def self.parse_tests_run(output)
      parse_minitest(output).tests_run
    end

    # Pure-stdlib JUnit XML parser (no rexml dependency, safe under Ruby 3.2-4.0
    # Bundler isolation). Validates XML root, counts non-skipped <testcase> items,
    # and aggregates failures/errors from both attributes and child tags.
    def self.parse_junit_files(paths)
      files = Array(paths).map(&:to_s).select { |p| File.file?(p) }.sort
      raise ArgumentError, "no JUnit XML files matched" if files.empty?

      tests_run = 0
      failures = 0
      errors = 0
      skips = 0

      files.each do |path|
        xml = File.read(path, encoding: "UTF-8")
        # Strip XML comments and CDATA contents so literal `<failure` inside logs isn't misread.
        stripped = xml.gsub(/<!--.*?-->/m, "").gsub(/<!\[CDATA\[.*?\]\]>/m, "")
        unless stripped.match?(/<testsuites?\b/i) && stripped.match?(/<\/testsuites?>/i)
          raise ArgumentError, "invalid JUnit XML (missing testsuite root): #{path}"
        end

        suite_failures = 0
        suite_errors = 0
        stripped.scan(/<testsuite\b([^>]*)>/i).each do |(attrs)|
          suite_failures += attrs[/\bfailures=["'](\d+)["']/i, 1].to_i
          suite_errors += attrs[/\berrors=["'](\d+)["']/i, 1].to_i
        end

        case_count = 0
        case_skips = 0
        case_failures = 0
        case_errors = 0

        # Self-closing <testcase .../>
        stripped.scan(/<testcase\b[^>]*\/>/i) { case_count += 1 }
        # Block <testcase ...>...</testcase>
        stripped.scan(/<testcase\b[^>]*>(.*?)<\/testcase>/im).each do |(inner)|
          case_count += 1
          case_skips += 1 if inner.match?(/<skipped\b/i)
          case_failures += 1 if inner.match?(/<failure\b/i)
          case_errors += 1 if inner.match?(/<error\b/i)
        end

        tests_run += [ case_count - case_skips, 0 ].max
        skips += case_skips
        failures += [ case_failures, suite_failures ].max
        errors += [ case_errors, suite_errors ].max
      end

      Summary.new(tests_run:, failures:, errors:, skips:, evidence: "junit_xml")
    end

    def self.validate_safe_path!(path)
      raw = path.to_s
      raise ArgumentError, "result path is blank" if raw.empty?
      raise ArgumentError, "result path must not contain '..': #{raw}" if Pathname.new(raw).each_filename.any? { |part| part == ".." }

      expanded = File.expand_path(raw)
      cur = ""
      expanded.split(File::SEPARATOR).each do |part|
        next if part.empty?

        cur = "#{cur}#{File::SEPARATOR}#{part}"
        next if SYSTEM_ROOT_SYMLINKS.include?(cur)

        begin
          st = File.lstat(cur)
          raise ArgumentError, "refusing symlink in result path: #{cur}" if st.symlink?
          if cur == expanded && !st.file?
            raise ArgumentError, "result path exists and is not a regular file: #{cur}"
          end
        rescue Errno::ENOENT
          break
        end
      end
      expanded
    end

    def self.write_atomic(path, payload)
      safe_path = validate_safe_path!(path)
      dir = File.dirname(safe_path)
      FileUtils.mkdir_p(dir)
      validate_safe_path!(safe_path)

      tmp = Tempfile.new([ ".flagman-result-", ".json" ], dir)
      begin
        tmp.write(JSON.pretty_generate(payload) + "\n")
        tmp.flush
        tmp.fsync
        tmp.close
        File.rename(tmp.path, safe_path)
      rescue StandardError
        tmp.close unless tmp.closed?
        File.delete(tmp.path) if tmp.path && File.exist?(tmp.path)
        raise
      end
    end

    def initialize(command:, result_path: DEFAULT_RESULT_PATH, out: $stdout, min_tests: 0, timeout: nil, junit_glob: nil)
      @command = Array(command).map(&:to_s)
      raise ArgumentError, "command is empty" if @command.empty?

      @result_path = result_path
      @out = out
      @min_tests = min_tests.to_i
      @timeout = timeout
      @junit_glob = junit_glob && !junit_glob.to_s.strip.empty? ? junit_glob.to_s : nil
    end

    def call
      safe_path = @result_path && !@result_path.empty? ? self.class.validate_safe_path!(@result_path) : nil
      File.delete(safe_path) if safe_path && File.exist?(safe_path)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      run_result = ProcessRunner.run(@command, out: @out, timeout: @timeout)
      wall_s = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2)

      if run_result.timed_out
        @out.puts "\nflagman run: command exceeded timeout (#{@timeout}s)"
        return 124
      end

      return run_result.exit_code unless run_result.exit_code.zero?

      summary = evaluate_evidence(run_result.output)
      return 1 if summary.nil?

      if summary.failures.positive? || summary.errors.positive?
        @out.puts "\nflagman run: test summary reported failures=#{summary.failures}, errors=#{summary.errors} despite exit 0"
        return 1
      end

      if @min_tests.positive? && summary.tests_run < @min_tests
        @out.puts "\nflagman run: zero-work guard failed (tests_run=#{summary.tests_run} < min_tests=#{@min_tests})"
        return 1
      end

      if safe_path
        self.class.write_atomic(safe_path, {
          "schema" => SCHEMA,
          "evidence" => summary.evidence,
          "tests_run" => summary.tests_run,
          "wall_s" => wall_s
        })
      end
      0
    end

    private

    def evaluate_evidence(output)
      if @junit_glob
        matches = Dir.glob(@junit_glob).select { |p| File.file?(p) && !File.symlink?(p) }
        self.class.parse_junit_files(matches)
      else
        self.class.parse_minitest(output)
      end
    rescue ArgumentError => e
      @out.puts "\nflagman run: #{e.message}"
      nil
    end
  end
end
