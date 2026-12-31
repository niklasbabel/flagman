# frozen_string_literal: true

require "json"
require "securerandom"

module Flagman
  # Structured Minitest 5 & 6 reporter auto-loaded by flagman_run_hook.rb when
  # running inside `flagman run`. Writes per-process JSON completion evidence
  # into FLAGMAN_RUN_EVIDENCE_DIR so `flagman run` verifies real executed tests
  # without parsing spoofable stdout text.
  class RunEvidenceReporter < Minitest::Reporter
    SCHEMA = "flagman-minitest-evidence/v1"

    class << self
      attr_reader :instance
    end

    def self.minitest_plugin_init(options)
      if @instance && Minitest.reporter.respond_to?(:reporters) && Minitest.reporter.reporters.include?(@instance)
        return @instance
      end

      @instance = new(options[:io], options)
      Minitest.reporter << @instance
    end

    def initialize(io = $stdout, options = {})
      super
      @owner_pid = Process.pid
      @passed = 0
      @failures = 0
      @errors = 0
      @skips = 0
      @crashed = 0
      @complete = false
    end

    def record(result)
      crashed = result.failures.any? do |failure|
        failure.is_a?(Minitest::UnexpectedError) && failure.error.message == "result not reported"
      end
      @crashed += 1 if crashed

      case result.result_code
      when "."
        @passed += 1
      when "F"
        @failures += 1
      when "E"
        @errors += 1
      when "S"
        @skips += 1
      end
    end

    def report
      @complete = true
    end

    def write_report(aborted: false)
      return unless Process.pid == @owner_pid

      dir = ENV["FLAGMAN_RUN_EVIDENCE_DIR"].to_s
      return if dir.empty? || !File.directory?(dir) || File.symlink?(dir)

      payload = {
        "schema" => SCHEMA,
        "minitest_major" => Minitest::VERSION.to_i,
        "complete" => @complete == true && !aborted,
        "tests_run" => @passed + @failures + @errors,
        "passed" => @passed,
        "failures" => @failures,
        "errors" => @errors,
        "skips" => @skips,
        "crashed" => @crashed
      }
      target = File.join(dir, "minitest-#{Process.pid}-#{SecureRandom.hex(6)}.json")
      tmp = "#{target}.tmp"
      File.write(tmp, JSON.generate(payload))
      File.rename(tmp, target)
    rescue SystemCallError
      nil
    end
  end
end

if ENV["FLAGMAN_RUN_EVIDENCE_DIR"] && !ENV["FLAGMAN_RUN_EVIDENCE_DIR"].empty? &&
   !Flagman::RunEvidenceReporter.instance_variable_defined?(:@registered)
  Flagman::RunEvidenceReporter.instance_variable_set(:@registered, true)
  if Minitest.respond_to?(:register_plugin)
    Minitest.register_plugin(Flagman::RunEvidenceReporter)
  else
    module Minitest
      def self.plugin_flagman_run_reporter_init(options)
        Flagman::RunEvidenceReporter.minitest_plugin_init(options)
      end
    end
    Minitest.extensions << "flagman_run_reporter" unless Minitest.extensions.include?("flagman_run_reporter")
  end

  Minitest.after_run do
    Flagman::RunEvidenceReporter.instance&.write_report(aborted: !$!.nil?)
  end
end
