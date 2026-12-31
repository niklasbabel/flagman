# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module Flagman
  # Runs independent CI checks (RuboCop, Brakeman, Bundler/Importmap audit,
  # `flagman integrity`) in parallel alongside a long step such as `Tests: Rails`,
  # and kills the long step immediately when any overlapped check fails.
  #
  # Printed "passed in" lines stay each command's own duration; the gate's wall
  # clock is the outer Continuous Integration line.
  #
  # Steps may be passed as `[title, "shell command"]` or `[title, "bin/cmd", "--flag"]`
  # (preserving argv boundaries when multiple command args are given).
  class ParallelSteps
    class Overlap
      def initialize(runner, ci)
        @runner = runner
        @ci = ci
      end

      def step(title, *command)
        @runner.run_main(@ci, title, command)
      end
    end

    def self.around(ci, steps, alongside:)
      runner = start(steps, alongside:)
      completed = false
      begin
        result = yield Overlap.new(runner, ci)
        completed = true
        result
      ensure
        if completed
          runner.record(ci)
        else
          runner.stop
        end
      end
    end

    def self.run(ci, steps, alongside:)
      around(ci, steps, alongside:) { nil }
    end

    def self.start(steps, alongside:)
      new(steps, alongside:).start
    end

    def self.elapsed_text(seconds)
      minutes, rest = seconds.to_f.divmod(60)
      prefix = minutes.positive? ? "#{minutes.to_i}m" : ""
      format("%s%.2fs", prefix, rest)
    end

    def initialize(steps, alongside:)
      @alongside = alongside
      @steps = steps.map do |title, *command|
        argv = command.length == 1 && command.first.is_a?(Array) ? command.first : command
        raise ArgumentError, "command missing for step #{title.inspect}" if argv.empty?

        { title:, argv: argv.map(&:to_s) }
      end
      @mutex = Mutex.new
      @stopped = false
      @recorded = false
    end

    def start
      started = false
      begin
        @steps.each { |step| spawn_one(step) }
        started = true
        self
      ensure
        stop if !started && !@stopped
      end
    end

    def record(ci)
      return if @recorded || @stopped

      @recorded = true
      join_waiters
      @steps.each { |step| replay(ci, step) }
    ensure
      stop_unreaped
      cleanup_files
    end

    def run_main(ci, title, command)
      argv = Array(command).map(&:to_s)
      raise ArgumentError, "command missing for step #{title.inspect}" if argv.empty?

      display = argv.join(" ")
      ci.heading title, display, type: :title
      started_at = monotonic
      pid = spawn_command(argv, pgroup: true)
      reaped_pid = false
      stopped_by = nil
      status = nil
      loop do
        reaped, status = Process.wait2(pid, Process::WNOHANG)
        if reaped
          reaped_pid = true
          break
        end

        if (failed = first_failed_step)
          stopped_by = failed
          terminate_group(pid)
          status = wait_status(pid, 5)
          terminate_group(pid, signal: "KILL")
          reaped_pid = true
          break
        end
        sleep 0.05
      end
      elapsed = self.class.elapsed_text(monotonic - started_at)
      ok = stopped_by.nil? && status&.success? == true
      ci.results << ok
      line = if stopped_by
        "❌ #{title} stopped after #{elapsed}: #{stopped_by[:title]} failed"
      else
        "#{ok ? "✅" : "❌"} #{title} #{ok ? "passed" : "failed"} in #{elapsed}"
      end
      ci.echo("\n#{line}", type: ok ? :success : :error)
      ok
    ensure
      if pid && !reaped_pid
        terminate_group(pid)
        wait_status(pid, 0.2)
        terminate_group(pid, signal: "KILL")
      end
    end

    def stop
      return if @stopped

      @stopped = true
      terminate_unreaped("TERM")
      join_waiters_with_timeout(0.2)
      @steps.each { |step| terminate_group(step[:spawned_pid], signal: "KILL") if step[:spawned_pid] }
      @steps.each { |step| step[:waiter]&.join }
    ensure
      cleanup_files
    end

    private

    def spawn_command(argv, **opts)
      if argv.length == 1
        Process.spawn(argv.first, **opts)
      else
        Process.spawn(*argv, **opts)
      end
    end

    def spawn_one(step)
      io = nil
      step[:dir] = Dir.mktmpdir("flagman-parallel-")
      step[:output] = File.join(step[:dir], "output")
      io = File.open(step[:output], "w")
      step[:started_at] = monotonic
      pid = spawn_command(step[:argv], out: io, err: io, pgroup: true)
      step[:pid] = pid
      step[:spawned_pid] = pid
      step[:waiter] = start_waiter(step, pid)
    ensure
      io&.close
    end

    def start_waiter(step, pid)
      Thread.new do
        _reaped, status = Process.wait2(pid)
        elapsed = monotonic - step[:started_at]
        @mutex.synchronize do
          step[:status] = status
          step[:elapsed] = elapsed
          step[:reaped] = true
        end
      rescue Errno::ECHILD
        @mutex.synchronize { step[:reaped] = true }
      end
    end

    def join_waiters
      @steps.each { |step| step[:waiter]&.join }
    end

    def join_waiters_with_timeout(seconds)
      deadline = monotonic + seconds
      @steps.each do |step|
        waiter = step[:waiter]
        next unless waiter

        remaining = deadline - monotonic
        waiter.join(remaining.positive? ? remaining : 0)
      end
    end

    def terminate_unreaped(signal)
      @steps.each do |step|
        pid = @mutex.synchronize { step[:reaped] ? nil : step[:pid] }
        next if pid.nil?

        terminate_group(pid, signal:)
      end
    end

    def first_failed_step
      @mutex.synchronize do
        @steps.find do |step|
          step[:reaped] && step[:status] && step[:status].success? != true
        end
      end
    end

    def wait_status(pid, kill_after)
      return Process.wait2(pid).last unless kill_after

      deadline = monotonic + kill_after
      loop do
        reaped, status = Process.wait2(pid, Process::WNOHANG)
        return status if reaped
        break if monotonic >= deadline

        sleep 0.05
      end
      terminate_group(pid, signal: "KILL")
      Process.wait2(pid).last
    rescue Errno::ECHILD
      nil
    end

    def replay(ci, step)
      ci.heading step[:title], "#{step[:argv].join(" ")} (during #{@alongside})", type: :title
      body = File.binread(step[:output]) if File.file?(step[:output])
      $stdout.write(body) if body && !body.empty?
      status, elapsed = @mutex.synchronize { [ step[:status], step[:elapsed] ] }
      unless status && elapsed
        ci.results << false
        ci.echo("\n❌ #{step[:title]} failed: process disappeared before it could be reaped", type: :error)
        return
      end

      ok = status.success? == true
      ci.results << ok
      line = "#{ok ? "✅" : "❌"} #{step[:title]} #{ok ? "passed" : "failed"} in #{self.class.elapsed_text(elapsed)}"
      ci.echo("\n#{line}", type: ok ? :success : :error)
    end

    def terminate_group(pid, signal: "TERM")
      Process.kill(signal, -pid)
    rescue Errno::ESRCH
      nil
    end

    def stop_unreaped
      return if @stopped
      return if @steps.all? { |step| step[:pid].nil? || (@mutex.synchronize { step[:reaped] } && !step[:waiter]&.alive?) }

      stop
    end

    def cleanup_files
      @steps.each do |step|
        directory = step[:dir]
        next if directory.nil? || !File.directory?(directory)

        FileUtils.remove_entry(directory)
        step[:dir] = nil
      end
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
