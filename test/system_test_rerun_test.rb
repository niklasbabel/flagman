# frozen_string_literal: true

require_relative "test_helper"
require "stringio"
require "tmpdir"

class SystemTestRerunTest < Minitest::Test
  def test_green_first_run_skips_rerun
    calls = []
    out = StringIO.new
    runner = Flagman::SystemTestRerun.new(
      command: %w[bin/rails test:system],
      out:,
      env: {},
      run: ->(cmd) {
        calls << cmd
        [ "1 runs", 0, { "complete" => true, "selected" => [ "FooTest#test_ok" ], "results" => [ { "name" => "FooTest#test_ok", "location" => "test/system/foo_test.rb:10", "code" => ".", "crashed" => false } ] } ]
      }
    )

    assert_equal 0, runner.call
    assert_equal 1, calls.size
  end

  def test_flaky_failure_preserves_launcher_reruns_once_and_reports_loudly
    calls = []
    out = StringIO.new
    runner = Flagman::SystemTestRerun.new(
      command: %w[bundle exec rails test:system],
      rerun_args: %w[--profile 40],
      out:,
      env: { "GITHUB_ACTIONS" => "true" },
      run: ->(cmd) {
        calls << cmd
        if calls.size == 1
          [ "1 failure", 1, { "complete" => true, "selected" => [ "FooTest#test_flake" ], "results" => [ { "name" => "FooTest#test_flake", "location" => "test/system/foo_test.rb:12", "code" => "F", "crashed" => false } ] } ]
        else
          [ "1 pass", 0, { "complete" => true, "selected" => [ "FooTest#test_flake" ], "results" => [ { "name" => "FooTest#test_flake", "location" => "test/system/foo_test.rb:12", "code" => ".", "crashed" => false } ] } ]
        end
      }
    )

    assert_equal 0, runner.call
    assert_equal 2, calls.size
    assert_equal %w[bundle exec rails test test/system/foo_test.rb --profile 40 --name], calls[1][0..7]
    assert_includes out.string, "FLAKY system test"
    assert_includes out.string, "::warning file=test/system/foo_test.rb,line=12"
  end

  def test_incomplete_or_signaled_run_preserves_exit_and_never_clears_failure
    out = StringIO.new
    runner = Flagman::SystemTestRerun.new(
      command: %w[bin/rails test:system],
      out:,
      env: {},
      run: ->(_cmd) {
        [ "terminated", 143, nil ]
      }
    )

    assert_equal 143, runner.call
    assert_includes out.string, "incomplete execution"
  end

  def test_real_subprocess_loads_bundled_reporter_end_to_end
    Dir.mktmpdir do |dir|
      test_file = File.join(dir, "sample_test.rb")
      File.write(test_file, <<~RUBY)
        require "minitest/autorun"
        class SampleSubprocessTest < Minitest::Test
          def test_passes
            assert_equal 2, 1 + 1
          end
        end
      RUBY

      out = StringIO.new
      runner = Flagman::SystemTestRerun.new(
        command: [ RbConfig.ruby, test_file ],
        out:
      )
      assert_equal 0, runner.call
      assert_includes out.string, "1 runs, 1 assertions, 0 failures, 0 errors, 0 skips"
    end
  end
end
