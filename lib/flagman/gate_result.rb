# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "tempfile"

module Flagman
  # Wraps a gate command (typically `bin/ci`), streams its combined output live,
  # owns the child process group (forwarding INT/TERM), preserves exact exit and
  # signal codes, enforces a zero-work `--min-tests` guard, and atomically writes
  # a structured JSON result file on success with symlink-safe path validation.
  class GateResult
    DEFAULT_RESULT_PATH = "tmp/flagman-result.json"
    SCHEMA = "flagman-result/v1"
    ANSI_ESCAPE = /\e\[[0-9;]*[A-Za-z]/
    MINITEST_SUMMARY = /^\s*(\d+)\s+runs,\s+(\d+)\s+assertions,\s+(\d+)\s+failures,\s+(\d+)\s+errors,\s+(\d+)\s+skips\s*$/
    SYSTEM_ROOT_SYMLINKS = %w[/var /tmp /etc].freeze

    def self.parse_tests_run(output)
      clean = output.to_s.gsub(ANSI_ESCAPE, "")
      clean.scan(MINITEST_SUMMARY).sum do |runs, _assertions, _failures, _errors, skips|
        [ runs.to_i - skips.to_i, 0 ].max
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

    def initialize(command:, result_path: DEFAULT_RESULT_PATH, out: $stdout, min_tests: 0, timeout: nil)
      @command = Array(command).map(&:to_s)
      raise ArgumentError, "command is empty" if @command.empty?

      @result_path = result_path
      @out = out
      @min_tests = min_tests.to_i
      @timeout = timeout
    end

    def call
      safe_path = @result_path && !@result_path.empty? ? self.class.validate_safe_path!(@result_path) : nil
      File.delete(safe_path) if safe_path && File.exist?(safe_path)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      output = +""
      status = run_command(output)

      exit_code = if status.nil?
        1
      elsif status.signaled?
        128 + status.termsig
      else
        status.exitstatus
      end

      wall_s = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2)
      if exit_code.zero?
        tests_run = self.class.parse_tests_run(output)
        if @min_tests.positive? && tests_run < @min_tests
          @out.puts "\nflagman run: zero-work guard failed (tests_run=#{tests_run} < min_tests=#{@min_tests})"
          return 1
        end
        if safe_path
          self.class.write_atomic(safe_path, {
            "schema" => SCHEMA,
            "tests_run" => tests_run,
            "wall_s" => wall_s
          })
        end
      end
      exit_code
    end

    private

    def run_command(output)
      read_io, write_io = IO.pipe
      pid = nil
      status = nil
      prev_int = nil
      prev_term = nil

      begin
        pid = Process.spawn(*@command, out: write_io, err: write_io, pgroup: true)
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
      status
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
