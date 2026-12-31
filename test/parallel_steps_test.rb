# frozen_string_literal: true

require_relative "test_helper"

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
    assert ci.echoes.any? { |line, _| line.include?("stopped after") && line.include?("Broken Check failed") }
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
