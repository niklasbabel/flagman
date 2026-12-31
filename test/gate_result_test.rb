# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "stringio"
require "tmpdir"

class GateResultTest < Minitest::Test
  def test_sums_non_skipped_minitest_summaries_and_ignores_inline_noise
    sample = "\e[32m120 runs, 400 assertions, 0 failures, 0 errors, 2 skips\e[0m\n" \
             "log noise: 999 runs, 999 assertions, 0 failures, 0 errors, 0 skips\n" \
             "45 runs, 90 assertions, 0 failures, 0 errors, 1 skips\n"
    assert_equal 162, Flagman::GateResult.parse_tests_run(sample)
  end

  def test_writes_result_on_success_enforces_min_tests_and_clears_stale_file_on_failure
    Dir.mktmpdir do |dir|
      result_path = File.join(dir, "tmp", "flagman-result.json")
      out = StringIO.new

      rc = Flagman::GateResult.new(
        command: [ RbConfig.ruby, "-e", 'puts "52 runs, 100 assertions, 0 failures, 0 errors, 2 skips"' ],
        result_path:,
        min_tests: 1,
        out:
      ).call

      assert_equal 0, rc
      data = JSON.parse(File.read(result_path))
      assert_equal "flagman-result/v1", data["schema"]
      assert_equal 50, data["tests_run"]
      assert_kind_of Numeric, data["wall_s"]

      # Zero-work guard fails closed when min_tests > 0 and no tests ran.
      rc_zero = Flagman::GateResult.new(
        command: [ RbConfig.ruby, "-e", 'puts "nothing ran"' ],
        result_path:,
        min_tests: 1,
        out: StringIO.new
      ).call
      assert_equal 1, rc_zero
      refute File.exist?(result_path)

      # Failed command preserves exact exit code.
      rc_fail = Flagman::GateResult.new(
        command: [ RbConfig.ruby, "-e", "exit 17" ],
        result_path:,
        out: StringIO.new
      ).call
      assert_equal 17, rc_fail
    end
  end

  def test_rejects_symlink_in_result_path
    Dir.mktmpdir do |dir|
      real_target = File.join(dir, "real")
      Dir.mkdir(real_target)
      link = File.join(dir, "link")
      File.symlink(real_target, link)

      assert_raises(ArgumentError) do
        Flagman::GateResult.new(
          command: [ "true" ],
          result_path: File.join(link, "flagman-result.json"),
          out: StringIO.new
        ).call
      end
    end
  end
end
