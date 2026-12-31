# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "tempfile"
require "tmpdir"
require_relative "process_runner"

module Flagman
  # Wraps a CI command (e.g. `bin/ci`, `npm test`, `pytest`), streams its output
  # live, owns the child process group (forwarding INT/TERM and enforcing
  # wall-clock deadlines), verifies executed non-skipped tests via fresh JUnit XML
  # or Minitest summaries (accounting for structured flake recoveries from
  # `flagman system-tests`, and failing closed on unrecovered failures/errors or
  # zero work), and atomically writes a structured JSON result file on success.
  class GateResult
    DEFAULT_RESULT_PATH = "tmp/flagman-result.json"
    SCHEMA = "flagman-result/v1"
    EVIDENCE_DIR_ENV = "FLAGMAN_RUN_EVIDENCE_DIR"
    ANSI_ESCAPE = /\e\[[0-9;]*[A-Za-z]/
    MINITEST_SUMMARY = /^\s*(\d+)\s+runs,\s+(\d+)\s+assertions,\s+(\d+)\s+failures,\s+(\d+)\s+errors,\s+(\d+)\s+skips\s*$/
    SYSTEM_ROOT_SYMLINKS = %w[/var /tmp /etc].freeze
    XML_ATTRS = /(?:[^>"'\/]|\/(?!>)|"[^"]*"|'[^']*')*/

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
    # Bundler isolation). Validates balanced XML tag nesting, root element,
    # quoted attributes (including `>` inside quotes), non-skipped <testcase>
    # counts, and failures/errors from both <testsuites>/<testsuite> attributes
    # and <failure>/<error> child elements.
    def self.parse_junit_files(paths)
      files = Array(paths).map(&:to_s).select { |p| File.file?(p) }.sort
      raise ArgumentError, "no JUnit XML files matched" if files.empty?

      tests_run = 0
      failures = 0
      errors = 0
      skips = 0

      files.each do |path|
        xml = File.read(path, encoding: "UTF-8")
        stripped = strip_xml_non_tags(xml)
        validate_xml_structure!(stripped, path)

        attr_failures = 0
        attr_errors = 0
        stripped.scan(/<testsuites?\b(#{XML_ATTRS})>/i).each do |(attrs)|
          attr_failures += attrs[/\bfailures\s*=\s*["'](\d+)["']/i, 1].to_i
          attr_errors += attrs[/\berrors\s*=\s*["'](\d+)["']/i, 1].to_i
        end

        case_count = 0
        case_skips = 0
        case_failures = 0
        case_errors = 0

        # Self-closing <testcase .../>
        stripped.scan(/<testcase\b#{XML_ATTRS}\/>/i) { case_count += 1 }
        # Block <testcase ...>...</testcase>
        stripped.scan(/<testcase\b#{XML_ATTRS}>(.*?)<\/testcase>/im).each do |(inner)|
          case_count += 1
          case_skips += 1 if inner.match?(/<skipped\b/i)
          case_failures += 1 if inner.match?(/<failure\b/i)
          case_errors += 1 if inner.match?(/<error\b/i)
        end

        tests_run += [ case_count - case_skips, 0 ].max
        skips += case_skips
        failures += [ case_failures, attr_failures ].max
        errors += [ case_errors, attr_errors ].max
      end

      Summary.new(tests_run:, failures:, errors:, skips:, evidence: "junit_xml")
    end

    def self.strip_xml_non_tags(xml)
      xml.gsub(/<!--.*?-->/m, "")
        .gsub(/<!\[CDATA\[.*?\]\]>/m, "")
        .gsub(/<\?.*?\?>/m, "")
        .gsub(/<!DOCTYPE[^>]*>/im, "")
    end

    def self.validate_xml_structure!(stripped, path)
      stack = []
      root_name = nil
      root_count = 0

      stripped.scan(/<(\/?)([A-Za-z_][\w:.-]*)(#{XML_ATTRS})(\/?)>/m) do |closing, name, _attrs, self_closing|
        if !closing.empty?
          raise ArgumentError, "invalid JUnit XML (unexpected closing </#{name}>): #{path}" if stack.empty? || stack.last != name

          stack.pop
        else
          if stack.empty?
            root_count += 1
            root_name ||= name
          end
          stack.push(name) if self_closing.empty?
        end
      end

      unless root_count == 1 && stack.empty? && %w[testsuite testsuites].include?(root_name&.downcase)
        raise ArgumentError, "invalid JUnit XML (unbalanced tags, multiple roots, or missing testsuite root): #{path}"
      end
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
        tmp.write("#{JSON.pretty_generate(payload)}\n")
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

    def initialize(command:, result_path: DEFAULT_RESULT_PATH, out: $stdout, min_tests: 0, timeout: nil, junit_glob: nil, strict_evidence: false)
      @command = Array(command).map(&:to_s)
      raise ArgumentError, "command is empty" if @command.empty?

      @result_path = result_path
      @out = out
      @min_tests = min_tests.to_i
      @timeout = timeout
      @junit_glob = junit_glob && !junit_glob.to_s.strip.empty? ? junit_glob.to_s : nil
      @strict_evidence = strict_evidence == true
    end

    def call
      safe_path = @result_path && !@result_path.empty? ? self.class.validate_safe_path!(@result_path) : nil
      File.delete(safe_path) if safe_path && File.exist?(safe_path)

      before_junit = @junit_glob ? snapshot_junit_files(@junit_glob) : {}
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      Dir.mktmpdir("flagman-run-evidence-") do |evidence_dir|
        child_env = build_child_env(evidence_dir)
        run_result = ProcessRunner.run(@command, env: child_env, out: @out, timeout: @timeout)
        wall_s = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2)

        if run_result.timed_out
          @out.puts "\nflagman run: command exceeded timeout (#{@timeout}s)"
          return 124
        end

        return run_result.exit_code unless run_result.exit_code.zero?

        summary, recovered = evaluate_evidence(run_result.output, before_junit:, evidence_dir:)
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
          payload = {
            "schema" => SCHEMA,
            "evidence" => summary.evidence,
            "tests_run" => summary.tests_run,
            "wall_s" => wall_s
          }
          payload["recovered_flakes"] = recovered if recovered.positive?
          self.class.write_atomic(safe_path, payload)
        end
        0
      end
    end

    private

    def build_child_env(evidence_dir)
      env = { EVIDENCE_DIR_ENV => evidence_dir }
      return env if @junit_glob

      reporters_dir = File.expand_path("reporters", __dir__)
      rubylib = [ reporters_dir, ENV["RUBYLIB"] ].compact.reject(&:empty?).uniq.join(File::PATH_SEPARATOR)
      rubyopt = ENV["RUBYOPT"].to_s
      rubyopt = [ rubyopt, "-rflagman_run_hook" ].reject(&:empty?).join(" ") unless rubyopt.include?("-rflagman_run_hook")
      env.merge("RUBYLIB" => rubylib, "RUBYOPT" => rubyopt)
    end

    def snapshot_junit_files(glob)
      Dir.glob(glob).each_with_object({}) do |path, map|
        next unless File.file?(path) && !File.symlink?(path)

        st = File.stat(path)
        map[path] = [ st.mtime.to_i, st.mtime.nsec, st.size, st.ino ]
      rescue Errno::ENOENT
        nil
      end
    end

    def read_recovered_evidence(evidence_dir)
      recovered_failures = 0
      recovered_errors = 0
      rerun_tests_run = 0

      Dir.glob(File.join(evidence_dir, "*.json")).sort.each do |path|
        next unless File.file?(path) && !File.symlink?(path)

        data = JSON.parse(File.read(path))
        next unless data.is_a?(Hash) && data["schema"] == "flagman-rerun-recovery/v1"

        recovered_failures += [ data["recovered_failures"].to_i, 0 ].max
        recovered_errors += [ data["recovered_errors"].to_i, 0 ].max
        rerun_tests_run += [ data["rerun_tests_run"].to_i, 0 ].max
      rescue JSON::ParserError, Errno::ENOENT
        nil
      end

      [ recovered_failures, recovered_errors, rerun_tests_run ]
    end

    def read_minitest_evidence(evidence_dir)
      files = Dir.glob(File.join(evidence_dir, "minitest-*.json")).sort
      return nil if files.empty?

      valid_files = 0
      tests_run = 0
      failures = 0
      errors = 0
      skips = 0

      files.each do |path|
        raise ArgumentError, "refusing symlinked Minitest evidence file: #{File.basename(path)}" if File.symlink?(path)
        next unless File.file?(path)

        data = begin
          JSON.parse(File.read(path))
        rescue JSON::ParserError
          raise ArgumentError, "corrupt Minitest reporter evidence in #{File.basename(path)}"
        end
        unless data.is_a?(Hash) && data["schema"] == "flagman-minitest-evidence/v1"
          raise ArgumentError, "invalid Minitest reporter evidence schema in #{File.basename(path)}"
        end
        unless data["complete"] == true && data["crashed"].to_i.zero?
          raise ArgumentError, "incomplete or crashed Minitest reporter evidence in #{File.basename(path)}"
        end

        valid_files += 1
        tests_run += [ data["tests_run"].to_i, 0 ].max
        failures += [ data["failures"].to_i, 0 ].max
        errors += [ data["errors"].to_i, 0 ].max
        skips += [ data["skips"].to_i, 0 ].max
      end

      raise ArgumentError, "no valid Minitest reporter evidence files found" if valid_files.zero?

      Summary.new(tests_run:, failures:, errors:, skips:, evidence: "minitest_reporter")
    end

    def evaluate_evidence(output, before_junit:, evidence_dir:)
      if @junit_glob
        after_junit = snapshot_junit_files(@junit_glob)
        fresh = after_junit.reject { |path, sig| before_junit[path] == sig }.keys.sort
        raise ArgumentError, "no fresh JUnit XML files written during this run (stale reports are rejected)" if fresh.empty?

        [ self.class.parse_junit_files(fresh), 0 ]
      else
        reporter_summary = read_minitest_evidence(evidence_dir)
        if reporter_summary.nil? && @strict_evidence
          raise ArgumentError, "strict evidence enabled but no structured Minitest reporter or JUnit XML evidence was produced"
        end

        raw = reporter_summary || self.class.parse_minitest(output)
        rec_f, rec_e, rerun_runs = read_recovered_evidence(evidence_dir)
        adjusted = Summary.new(
          tests_run: [ raw.tests_run - rerun_runs, 0 ].max,
          failures: [ raw.failures - rec_f, 0 ].max,
          errors: [ raw.errors - rec_e, 0 ].max,
          skips: raw.skips,
          evidence: raw.evidence
        )
        [ adjusted, rec_f + rec_e ]
      end
    rescue ArgumentError => e
      @out.puts "\nflagman run: #{e.message}"
      [ nil, 0 ]
    end
  end
end
