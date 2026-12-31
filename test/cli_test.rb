# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "stringio"
require "tmpdir"

class CLITest < Minitest::Test
  def test_version_help_and_unknown_command
    out = StringIO.new
    err = StringIO.new

    assert_equal 0, Flagman::CLI.run([ "version" ], out:, err:)
    assert_equal "flagman #{Flagman::VERSION}\n", out.string

    out.reopen
    assert_equal 0, Flagman::CLI.run([ "--help" ], out:, err:)
    assert_includes out.string, "Usage: flagman <command>"

    err.reopen
    assert_equal 2, Flagman::CLI.run([ "nope" ], out:, err:)
    assert_includes err.string, "unknown command"
  end

  def test_db_prefix_subcommand
    out = StringIO.new
    err = StringIO.new

    rc = Flagman::CLI.run([ "db-prefix", "--runner", "ci-host-1", "--run-id", "9999_2", "--stem", "app_gate" ], out:, err:)
    assert_equal 0, rc
    prefix = out.string.strip
    assert prefix.start_with?("app_gate_")
    assert prefix.end_with?("_9999_2")
    assert_operator "#{prefix}_development".bytesize, :<=, 63
  end

  def test_run_subcommand_writes_output_and_enforces_min_tests
    Dir.mktmpdir do |dir|
      output_path = File.join(dir, "result.json")
      out = StringIO.new
      err = StringIO.new

      rc = Flagman::CLI.run(
        [ "run", "--output", output_path, "--min-tests", "1", "--", RbConfig.ruby, "-e", 'puts "10 runs, 20 assertions, 0 failures, 0 errors, 1 skips"' ],
        out:, err:
      )
      assert_equal 0, rc
      parsed = JSON.parse(File.read(output_path))
      assert_equal "flagman-result/v1", parsed["schema"]
      assert_equal 9, parsed["tests_run"]
    end
  end

  def test_shard_subcommand_accepts_positional_spec
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("test")
        %w[a_test.rb b_test.rb c_test.rb d_test.rb].each { |f| File.write(File.join("test", f), "x" * 10) }

        out1 = StringIO.new
        out2 = StringIO.new
        assert_equal 0, Flagman::CLI.run([ "shard", "1/2" ], out: out1, err: StringIO.new)
        assert_equal 0, Flagman::CLI.run([ "shard", "2/2" ], out: out2, err: StringIO.new)

        all = (out1.string.lines(chomp: true) + out2.string.lines(chomp: true)).sort
        assert_equal %w[test/a_test.rb test/b_test.rb test/c_test.rb test/d_test.rb], all
      end
    end
  end
end
