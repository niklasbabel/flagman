# frozen_string_literal: true

require "json"
require "securerandom"
require "tmpdir"
require_relative "process_runner"

module Flagman
  # One retry for at most MAX_RERUN failed Minitest system tests. A passing
  # retry is reported loudly as a flake (not silent success); crashes, timeouts,
  # incomplete runs, signals, and skips never clear a failure.
  #
  # When invoked inside `flagman run`, writes a structured recovery record to
  # `FLAGMAN_RUN_EVIDENCE_DIR` so recovered flakes are accounted for without
  # trusting spoofable stdout text.
  class SystemTestRerun
    MAX_RERUN = 5
    ANNOTATION_TITLE = "Flaky system test"
    SYSTEM_LOCATION = %r{\Atest/system/(?:[\w-]+/)*[\w-]+_test\.rb:[1-9]\d*\z}
    FILTER_FLAGS = %w[-n --name -i --include].freeze
    EVIDENCE_DIR_ENV = "FLAGMAN_RUN_EVIDENCE_DIR"

    Failure = Struct.new(:name, :location, :code) do
      def to_s = "#{name} #{location}"
    end

    def initialize(command:, run: nil, out: $stdout, env: ENV, max_rerun: MAX_RERUN, rerun_args: [], timeout: nil)
      @command = Array(command).map(&:to_s)
      raise ArgumentError, "command is empty" if @command.empty?

      @run = run || method(:stream)
      @out = out
      @env = env
      @max_rerun = max_rerun
      @rerun_args = Array(rerun_args).map(&:to_s)
      @timeout = timeout
    end

    def call
      first_attempt = @run.call(@command)
      first = verified_results(first_attempt)
      return failure_exit(first_attempt, "system tests: incomplete execution, timeout, crash or non-test failure, not rerun") unless first

      failed = first.select { |result| %w[F E].include?(result["code"]) }
        .map { |result| Failure.new(result["name"], result["location"], result["code"]) }
      return 0 if failed.empty?
      return red("system tests: #{failed.size} failed, more than #{@max_rerun}, not rerun") if failed.size > @max_rerun
      return red("system tests: failed test has no safe system-test location, not rerun") unless failed.all? { |failure| SYSTEM_LOCATION.match?(failure.location.to_s) }

      @out.puts "", "system tests: rerunning #{failed.size} failed tests once: #{failed.join(', ')}"
      names = failed.map(&:name)
      files = failed.map { |failure| failure.location.split(":").first }.uniq
      filter = "/\\A(?:#{names.map { |name| Regexp.escape(name) }.join('|')})\\z/"
      minitest_major = first_attempt[2].is_a?(Hash) ? first_attempt[2]["minitest_major"] : nil
      rerun_cmd = build_rerun_command(files, filter, minitest_major:)
      rerun_attempt = @run.call(rerun_cmd)
      rerun = verified_results(rerun_attempt, expected: names)
      return failure_exit(rerun_attempt, "system tests: incomplete or invalid rerun, original failures remain: #{failed.join(', ')}") unless rerun

      passing = rerun.select { |result| result["code"] == "." }.map { |result| result["name"] }
      recovered = failed.select { |failure| passing.include?(failure.name) }
      recovered.each { |failure| report(failure) }
      still = failed.reject { |failure| passing.include?(failure.name) }
      if still.empty?
        write_recovery_evidence(recovered, rerun)
        return 0
      end

      red("system tests: still red on the rerun: #{still.join(', ')}")
    end

    private

    def write_recovery_evidence(recovered, rerun_results)
      dir = @env[EVIDENCE_DIR_ENV].to_s
      return if dir.empty? || !File.directory?(dir) || File.symlink?(dir)

      payload = {
        "schema" => "flagman-rerun-recovery/v1",
        "recovered_failures" => recovered.count { |f| f.code == "F" },
        "recovered_errors" => recovered.count { |f| f.code == "E" },
        "rerun_tests_run" => rerun_results.count { |r| r["code"] != "S" }
      }
      target = File.join(dir, "recovery-#{Process.pid}-#{SecureRandom.hex(6)}.json")
      File.write(target, JSON.generate(payload))
    rescue SystemCallError
      nil
    end

    # Preserve caller's launcher prefix AND trailing runner options (e.g. `--seed`),
    # replacing `test:system` with `test <files>` and stripping any prior filter flags.
    # Uses `--include` on Minitest 6+ to avoid deprecation warnings, `--name` on Minitest 5.
    def build_rerun_command(files, filter, minitest_major: nil)
      idx = @command.index("test:system") || @command.index("test")
      prefix = idx ? @command[0...idx] : [ "bin/rails" ]
      trailing = idx ? extract_trailing_options(@command[(idx + 1)..]) : []
      filter_flag = minitest_major.to_i >= 6 ? "--include" : "--name"
      [ *prefix, "test", *files, *trailing, *@rerun_args, filter_flag, filter ]
    end

    def extract_trailing_options(tokens)
      kept = []
      skip_next = false
      Array(tokens).each do |tok|
        if skip_next
          skip_next = false
          next
        end
        if FILTER_FLAGS.include?(tok)
          skip_next = true
          next
        end
        next if tok.start_with?("--name=", "--include=", "-n", "-i") && tok.length > 2 && FILTER_FLAGS.any? { |f| tok.start_with?(f) }
        next unless tok.start_with?("-") || kept.last&.start_with?("-")

        kept << tok
      end
      kept
    end

    def failure_exit(attempt, message)
      _output, exit_status, _evidence = attempt
      @out.puts "", message
      return exit_status if exit_status.is_a?(Integer) && exit_status.positive?

      1
    end

    def verified_results(attempt, expected: nil)
      output, exit_status, evidence = attempt
      return unless [ 0, 1 ].include?(exit_status)
      return if output.to_s.include?("Interrupted. Exiting...")
      return unless evidence.is_a?(Hash) && evidence["complete"] == true

      selected, results = evidence.values_at("selected", "results")
      return unless selected.is_a?(Array) && !selected.empty? && selected.all? { |name| name.is_a?(String) }
      return unless selected.uniq.size == selected.size && results.is_a?(Array)
      return unless results.all? { |result| result.is_a?(Hash) && %w[. F E S].include?(result["code"]) && !result["crashed"] }
      return unless results.map { |result| result["name"] }.sort == selected.sort
      return if expected && selected.sort != expected.sort

      failures = results.count { |result| %w[F E].include?(result["code"]) }
      return unless exit_status == (failures.zero? ? 0 : 1)

      results
    end

    def red(message)
      @out.puts "", message
      1
    end

    def report(failure)
      path, line = failure.location.split(":")
      @out.puts "FLAKY system test (failed, then passed on the rerun): #{failure}"
      return unless @env["GITHUB_ACTIONS"] == "true"

      @out.puts "::warning file=#{path},line=#{line},title=#{ANNOTATION_TITLE}::#{escape_annotation(failure.to_s)} failed and then passed on the rerun"
      summary = @env["GITHUB_STEP_SUMMARY"]
      File.open(summary, "a") { |file| file.puts "- #{ANNOTATION_TITLE}: `#{failure}`" } if summary
    end

    def escape_annotation(text)
      text.gsub("%", "%25").gsub("\r", "%0D").gsub("\n", "%0A")
    end

    def stream(command)
      Dir.mktmpdir("flagman-system-rerun-") do |dir|
        report_path = File.join(dir, "report.json")
        reporters_dir = File.expand_path("reporters", __dir__)
        child_env = {
          "FLAGMAN_SYSTEM_TEST_REPORT" => report_path,
          "RUBYLIB" => [ reporters_dir, @env["RUBYLIB"] ].compact.reject(&:empty?).join(File::PATH_SEPARATOR),
          "RUBYOPT" => [ @env["RUBYOPT"], "-rflagman_system_test_reporter" ].compact.reject(&:empty?).join(" ")
        }

        run_result = ProcessRunner.run(command, env: child_env, out: @out, timeout: @timeout)
        evidence = if !run_result.timed_out && File.file?(report_path)
          JSON.parse(File.read(report_path))
        end
        [ run_result.output, run_result.exit_code, evidence ]
      rescue JSON::ParserError
        [ run_result&.output.to_s, run_result&.exit_code || 1, nil ]
      end
    end
  end
end
