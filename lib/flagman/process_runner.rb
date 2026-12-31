# frozen_string_literal: true

module Flagman
  # Supervised process-group runner shared by GateResult and SystemTestRerun.
  # Owns the child process group, forwards INT/TERM, enforces wall-clock
  # deadlines (always returning timed_out: true even if a child catches TERM
  # and exits 0), and ensures remaining same-group descendants are terminated
  # before returning.
  class ProcessRunner
    Result = Data.define(:output, :exit_code, :timed_out, :signaled)

    KILL_GRACE_SECONDS = 2.0
    POST_EXIT_GRACE_SECONDS = 0.2

    def self.run(command, env: {}, out: $stdout, timeout: nil)
      new(command, env:, out:, timeout:).call
    end

    def self.terminate_group(pid, signal: "TERM")
      return if pid.nil?

      Process.kill(signal, -pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end

    def self.group_alive?(pid)
      return false if pid.nil?

      Process.kill(0, -pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    def self.cleanup_group(pid, grace: POST_EXIT_GRACE_SECONDS)
      return unless group_alive?(pid)

      terminate_group(pid, signal: "TERM")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + grace
      while group_alive?(pid) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        sleep 0.02
      end
      terminate_group(pid, signal: "KILL") if group_alive?(pid)
    end

    def initialize(command, env: {}, out: $stdout, timeout: nil)
      @command = Array(command).map(&:to_s)
      raise ArgumentError, "command is empty" if @command.empty?

      @env = env
      @out = out
      @timeout = timeout
    end

    def call
      read_io, write_io = IO.pipe
      pid = nil
      output = +""
      status = nil
      timed_out = false
      prev_int = nil
      prev_term = nil

      interactive = ENV["FLAGMAN_INTERACTIVE"] == "1"
      spawn_opts = { out: write_io, err: write_io, pgroup: true }
      spawn_opts[:in] = File::NULL unless interactive
      interrupted_signal = nil

      begin
        pid = Process.spawn(@env, *@command, **spawn_opts)
        write_io.close

        forward = ->(sig) {
          interrupted_signal ||= sig
          self.class.terminate_group(pid, signal: sig)
        }
        prev_int = Signal.trap("INT") { forward.call("INT") }
        prev_term = Signal.trap("TERM") { forward.call("TERM") }

        deadline = @timeout ? monotonic + @timeout : nil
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

          if interrupted_signal
            status = reap_with_escalation(pid, grace: 0.5)
            break
          end

          if deadline && monotonic >= deadline
            timed_out = true
            self.class.terminate_group(pid, signal: "TERM")
            status = reap_with_escalation(pid)
            break
          end
          sleep 0.05
        end

        # Ensure any remaining descendants in the child's process group are stopped
        # before waiting on pipe EOF (otherwise a lingering grandchild keeps write_io open).
        self.class.cleanup_group(pid)
        reader.join(2)
      rescue Errno::ENOENT, Errno::EACCES => e
        msg = "flagman: cannot execute #{@command.first.inspect}: #{e.message}\n"
        output << msg
        @out.write(msg)
        return Result.new(output:, exit_code: 127, timed_out: false, signaled: false)
      ensure
        Signal.trap("INT", prev_int) if prev_int
        Signal.trap("TERM", prev_term) if prev_term
        write_io.close unless write_io.closed?
        read_io.close unless read_io.closed?
        self.class.terminate_group(pid, signal: "KILL") if pid && self.class.group_alive?(pid)
      end

      signaled = status&.signaled? == true
      exit_code = if timed_out
        124
      elsif status.nil?
        1
      elsif signaled
        128 + status.termsig
      else
        status.exitstatus
      end

      Result.new(output:, exit_code:, timed_out:, signaled:)
    end

    private

    def reap_with_escalation(pid, grace: KILL_GRACE_SECONDS)
      deadline = monotonic + grace
      loop do
        reaped, status = Process.wait2(pid, Process::WNOHANG)
        return status if reaped
        break if monotonic >= deadline

        sleep 0.05
      end
      self.class.terminate_group(pid, signal: "KILL")
      Process.wait2(pid).last
    rescue Errno::ECHILD
      nil
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
