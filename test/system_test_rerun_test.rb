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
      run: lambda { |cmd|
        calls << cmd
        [ "1 runs", 0, { "complete" => true, "selected" => [ "FooTest#test_ok" ], "results" => [ { "name" => "FooTest#test_ok", "location" => "test/system/foo_test.rb:10", "code" => ".", "crashed" => false } ] } ]
      }
    )

    assert_equal 0, runner.call
    assert_equal 1, calls.size
  end

  def test_flaky_failure_preserves_launcher_trailing_flags_and_uses_include_on_minitest_6
    calls = []
    out = StringIO.new
    runner = Flagman::SystemTestRerun.new(
      command: %w[bundle exec rails test:system --seed 12345],
      rerun_args: %w[--profile 40],
      out:,
      env: { "GITHUB_ACTIONS" => "true" },
      run: lambda { |cmd|
        calls << cmd
        if calls.size == 1
          [ "1 failure", 1, { "minitest_major" => 6, "complete" => true, "selected" => [ "FooTest#test_flake" ], "results" => [ { "name" => "FooTest#test_flake", "location" => "test/system/foo_test.rb:12", "code" => "F", "crashed" => false } ] } ]
        else
          [ "1 pass", 0, { "minitest_major" => 6, "complete" => true, "selected" => [ "FooTest#test_flake" ], "results" => [ { "name" => "FooTest#test_flake", "location" => "test/system/foo_test.rb:12", "code" => ".", "crashed" => false } ] } ]
        end
      }
    )

    assert_equal 0, runner.call
    assert_equal 2, calls.size
    assert_equal %w[bundle exec rails test test/system/foo_test.rb --seed 12345 --profile 40 --include], calls[1][0..9]
    assert_includes out.string, "FLAKY system test"
    assert_includes out.string, "::warning file=test/system/foo_test.rb,line=12"
  end

  def test_incomplete_or_signaled_run_preserves_exit_and_never_clears_failure
    out = StringIO.new
    runner = Flagman::SystemTestRerun.new(
      command: %w[bin/rails test:system],
      out:,
      env: {},
      run: lambda { |_cmd|
        [ "terminated", 143, nil ]
      }
    )

    assert_equal 143, runner.call
    assert_includes out.string, "incomplete execution"
  end

  def test_real_subprocess_loads_bundled_reporter_and_handles_plain_name_filter
    Dir.mktmpdir do |dir|
      test_file = File.join(dir, "sample_test.rb")
      File.write(test_file, <<~RUBY)
        require "minitest/autorun"
        class SampleSubprocessTest < Minitest::Test
          def test_smoke
            assert_equal 2, 1 + 1
          end

          def test_smoke_extra
            assert_equal 4, 2 + 2
          end
        end
      RUBY

      filter_flag = Minitest::VERSION.to_i >= 6 ? "--include" : "--name"
      out = StringIO.new
      runner = Flagman::SystemTestRerun.new(
        command: [ RbConfig.ruby, test_file, filter_flag, "test_smoke" ],
        out:
      )
      assert_equal 0, runner.call
      assert_includes out.string, "1 runs, 1 assertions, 0 failures, 0 errors, 0 skips"
    end
  end
end
