# frozen_string_literal: true

# Loaded only in `flagman system-tests` children via RUBYOPT. Preserves the
# normal Rails/Minitest reporters while writing completion evidence for
# Flagman::SystemTestRerun. Compatible with both Minitest 5 and Minitest 6.
begin
  require "bundler/setup"
rescue LoadError
  nil
end
require "minitest"
require "json"
require "pathname"

module Flagman
  class SystemTestReporter < Minitest::Reporter
    module WorkerWait
      def waitpid(...)
        pid = super
        statuses = Thread.current[:flagman_system_test_worker_statuses]
        statuses[pid] = $? if pid && statuses
        pid
      end
    end

    module WorkerShutdown
      def shutdown
        previous = Thread.current[:flagman_system_test_worker_statuses]
        statuses = {}
        Thread.current[:flagman_system_test_worker_statuses] = statuses
        super
      ensure
        Thread.current[:flagman_system_test_worker_statuses] = previous
        Flagman::SystemTestReporter.instance&.record_worker_exits(@worker_pool, statuses)
      end
    end

    class << self
      attr_reader :instance
    end

    def self.minitest_plugin_init(options)
      @instance = new(options[:io], options)
      Minitest.reporter << @instance
      begin
        require "active_support/testing/parallelization"
        Process.singleton_class.prepend(WorkerWait)
        ActiveSupport::Testing::Parallelization.prepend(WorkerShutdown)
      rescue LoadError
        nil
      end
    end

    def initialize(io = $stdout, options = {})
      super
      @owner_pid = Process.pid
      @selected = []
      @results = []
      @workers_successful = true
      @complete = false
    end

    def start
      @selected = Minitest::Runnable.runnables.flat_map do |suite|
        filtered_methods_for(suite).map { |name| "#{suite.name}##{name}" }
      end
      @results = []
      @workers_successful = true
    end

    def record(result)
      file, line = result.source_location
      location = Pathname.new(file).expand_path.relative_path_from(Pathname.pwd).to_s
      crashed = result.failures.any? do |failure|
        failure.is_a?(Minitest::UnexpectedError) && failure.error.message == "result not reported"
      end
      @results << {
        name: "#{result.klass}##{result.name}",
        location: "#{location}:#{line}",
        code: result.result_code,
        crashed: crashed
      }
    end

    def record_worker_exits(pids, statuses)
      failed = Array(pids).reject { |pid| statuses[pid]&.success? }
      return if failed.empty?

      @workers_successful = false
      failed.each do |pid|
        io.puts "system tests: parallel worker did not exit successfully: #{pid} (#{statuses[pid] || 'status missing'})"
      end
    end

    def report
      @complete = @workers_successful
    end

    def write_report
      return unless Process.pid == @owner_pid

      File.write(
        ENV.fetch("FLAGMAN_SYSTEM_TEST_REPORT"),
        JSON.generate(selected: @selected, results: @results, complete: @complete == true)
      )
    end

    private

    # Minitest 6 provides `Runnable.filter_runnable_methods(options)`;
    # Minitest 5 uses `Runnable.runnable_methods` + `options[:filter]` / `options[:exclude]`.
    def filtered_methods_for(suite)
      return suite.filter_runnable_methods(options) if suite.respond_to?(:filter_runnable_methods)

      methods = suite.runnable_methods
      filter = options[:filter]
      exclude = options[:exclude]
      filter_re = compile_filter(filter)
      exclude_re = compile_filter(exclude)

      methods.select do |method_name|
        full = "#{suite.name}##{method_name}"
        matched = filter_re.nil? || filter_re === method_name || filter_re === full
        excluded = !exclude_re.nil? && (exclude_re === method_name || exclude_re === full)
        matched && !excluded
      end
    end

    def compile_filter(pattern)
      return nil if pattern.nil?
      return pattern if pattern.is_a?(Regexp)

      if pattern.is_a?(String) && pattern =~ %r{\A/(.*)/\z}
        Regexp.new(Regexp.last_match(1))
      else
        Regexp.new(Regexp.escape(pattern.to_s))
      end
    end
  end
end

if ENV["FLAGMAN_SYSTEM_TEST_REPORT"]
  if Minitest.respond_to?(:register_plugin)
    Minitest.register_plugin(Flagman::SystemTestReporter)
  else
    # Minitest 5 plugin hook
    module Minitest
      def self.plugin_flagman_system_test_reporter_init(options)
        Flagman::SystemTestReporter.minitest_plugin_init(options)
      end
    end
    Minitest.extensions << "flagman_system_test_reporter" unless Minitest.extensions.include?("flagman_system_test_reporter")
  end

  Minitest.after_run do
    Flagman::SystemTestReporter.instance&.write_report unless $!
  end
end
