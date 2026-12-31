# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

class ParallelStepsTest < Minitest::Test
  FakeCi = Struct.new(:results, :headings, :echoes) do
    def initialize
      super([], [], [])
    end

    def heading(title, command, type:)
      headings << [ title, command, type ]
    end

    def echo(text, type:)
      echoes << [ text, type ]
    end
  end

  class FakeCiRailsMain < FakeCi
    def group(*)
      yield
    end
  end

  def test_around_overlaps_passing_checks_and_preserves_multi_arg_commands
    ci = FakeCi.new
    checks = [
      [ "Lint", "true" ],
      [ "Argv Check", RbConfig.ruby, "-e", "exit(ARGV == ['a b', '--strict'] ? 0 : 1)", "a b", "--strict" ]
    ]

    Flagman::ParallelSteps.around(ci, checks, alongside: "Tests") do |overlap|
      assert overlap.step("Tests", RbConfig.ruby, "-e", "exit(ARGV == ['x y'] ? 0 : 1)", "x y")
    end

    assert_equal [ true, true, true ], ci.results
    assert_equal 3, ci.headings.size
  end

  def test_records_pair_results_for_rails_main_ci_shape
    ci = FakeCiRailsMain.new
    Flagman::ParallelSteps.around(ci, [ [ "Lint", "true" ] ], alongside: "Tests") do |overlap|
      assert overlap.step("Tests", "true")
    end

    assert_equal [ [ true, "Tests" ], [ true, "Lint" ] ], ci.results
  end

  def test_around_stops_long_step_early_when_overlapped_check_fails
    ci = FakeCi.new
    checks = [
      [ "Broken Check", RbConfig.ruby, "-e", "sleep 0.05; exit 1" ],
      [ "Healthy Check", "true" ]
    ]

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Flagman::ParallelSteps.around(ci, checks, alongside: "Long Suite") do |overlap|
      refute overlap.step("Long Suite", RbConfig.ruby, "-e", "sleep 10")
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 5.0
    assert_equal [ false, false, true ], ci.results
    assert(ci.echoes.any? { |line, _| line.include?("stopped after") && line.include?("Broken Check failed") })
  end

  def test_cleans_up_surviving_grandchild_in_background_step
    Dir.mktmpdir do |dir|
      pid_file = File.join(dir, "bg_child.pid")
      bg_script = <<~RUBY
        child = Process.spawn(RbConfig.ruby, "-e", 'Signal.trap("TERM", "IGNORE"); sleep 30')
        File.write(#{pid_file.inspect}, child.to_s)
      RUBY

      ci = FakeCi.new
      Flagman::ParallelSteps.around(ci, [ [ "BG", RbConfig.ruby, "-e", bg_script ] ], alongside: "Main") do |overlap|
        assert overlap.step("Main", "true")
      end

      child_pid = File.read(pid_file).to_i
      sleep 0.05
      alive = begin
        Process.kill(0, child_pid)
        true
      rescue Errno::ESRCH
        false
      end
      refute alive, "expected background grandchild #{child_pid} to be terminated"
    end
  end

  def test_run_inside_rescue_records_failed_check_instead_of_false_green
    ci = FakeCi.new
    begin
      raise "outer error"
    rescue RuntimeError
      Flagman::ParallelSteps.run(ci, [ [ "Red", RbConfig.ruby, "-e", "exit 1" ] ], alongside: "rescue")
    end

    assert_equal [ false ], ci.results
  end
end
