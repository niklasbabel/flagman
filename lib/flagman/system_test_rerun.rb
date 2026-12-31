# frozen_string_literal: true

require "json"
require "tmpdir"

module Flagman
  # One retry for at most MAX_RERUN failed system tests. A passing retry is
  # reported loudly as a flake (not silent success); crashes, incomplete runs,
  # signals, and skips never clear a failure.
  class SystemTestRerun
    MAX_RERUN = 5
    ANNOTATION_TITLE = "Flaky system test"
    SYSTEM_LOCATION = %r{\Atest/system/(?:[\w-]+/)*[\w-]+_test\.rb:[1-9]\d*\z}

    Failure = Struct.new(:name, :location) do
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
      return failure_exit(first_attempt, "system tests: incomplete execution, crash or non-test failure, not rerun") unless first

      failed = first.select { |result| %w[F E].include?(result["code"]) }
        .map { |result| Failure.new(result["name"], result["location"]) }
      return 0 if failed.empty?
      return red("system tests: #{failed.size} failed, more than #{@max_rerun}, not rerun") if failed.size > @max_rerun
      return red("system tests: failed test has no safe system-test location, not rerun") unless failed.all? { |failure| SYSTEM_LOCATION.match?(failure.location.to_s) }

      @out.puts "", "system tests: rerunning #{failed.size} failed tests once: #{failed.join(', ')}"
      names = failed.map(&:name)
      files = failed.map { |failure| failure.location.split(":").first }.uniq
      filter = "/\\A(?:#{names.map { |name| Regexp.escape(name) }.join('|')})\\z/"
      rerun_cmd = build_rerun_command(files, filter)
      rerun_attempt = @run.call(rerun_cmd)
      rerun = verified_results(rerun_attempt, expected: names)
      return failure_exit(rerun_attempt, "system tests: incomplete or invalid rerun, original failures remain: #{failed.join(', ')}") unless rerun

      passing = rerun.select { |result| result["code"] == "." }.map { |result| result["name"] }
      failed.select { |failure| passing.include?(failure.name) }.each { |failure| report(failure) }
      still = failed.reject { |failure| passing.include?(failure.name) }
      return 0 if still.empty?

      red("system tests: still red on the rerun: #{still.join(', ')}")
    end

    private

    # Preserve caller's launcher prefix (e.g. `bundle exec rails` or `bin/rails`)
    # while replacing `test:system` with `test <files> --name <filter>`.
    def build_rerun_command(files, filter)
      idx = @command.index("test:system") || @command.index("test")
      prefix = idx ? @command[0...idx] : [ "bin/rails" ]
      [ *prefix, "test", *files, *@rerun_args, "--name", filter ]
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

        read_io, write_io = IO.pipe
        pid = nil
        output = +""
        status = nil
        prev_int = nil
        prev_term = nil

        begin
          pid = Process.spawn(child_env, *command, out: write_io, err: write_io, pgroup: true)
          write_io.close

          forward = ->(sig) {
            begin
              Process.kill(sig, -pid)
            rescue Errno::ESRCH
              nil
            end
          }
          prev_int = Signal.trap("INT") { forward.call("INT") }
          prev_term = Signal.trap("TERM") { forward.call("TERM") }

          deadline = @timeout ? Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout : nil
          reader = Thread.new do
            loop do
              chunk = read_io.readpartial(4096)
              output << chunk
              @out.write(chunk)
              @out.flush
            rescue EOFError, IOError
              break
            end
          end

          loop do
            reaped, status = Process.wait2(pid, Process::WNOHANG)
            break if reaped

            if deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
              terminate_group(pid)
              status = reap_with_escalation(pid)
              break
            end
            sleep 0.05
          end
          reader.join(2)
        ensure
          Signal.trap("INT", prev_int) if prev_int
          Signal.trap("TERM", prev_term) if prev_term
          write_io.close unless write_io.closed?
          read_io.close unless read_io.closed?
          terminate_group(pid, signal: "KILL") if pid && status.nil?
        end

        exit_status = if status.nil?
          1
        elsif status.signaled?
          128 + status.termsig
        else
          status.exitstatus
        end

        evidence = JSON.parse(File.read(report_path)) if File.file?(report_path)
        [ output, exit_status, evidence ]
      rescue JSON::ParserError
        [ output, exit_status, nil ]
      end
    end

    def terminate_group(pid, signal: "TERM")
      Process.kill(signal, -pid)
    rescue Errno::ESRCH
      nil
    end

    def reap_with_escalation(pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3.0
      loop do
        reaped, status = Process.wait2(pid, Process::WNOHANG)
        return status if reaped
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep 0.05
      end
      terminate_group(pid, signal: "KILL")
      Process.wait2(pid).last
    rescue Errno::ECHILD
      nil
    end
  end
end
