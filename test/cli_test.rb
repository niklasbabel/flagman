# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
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

  def test_run_subcommand_writes_output_for_minitest_and_junit_xml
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
      assert_equal "minitest_stdout", parsed["evidence"]
      assert_equal 9, parsed["tests_run"]

      xml_path = File.join(dir, "report.xml")
      rc_junit = Flagman::CLI.run(
        [ "run", "--output", output_path, "--min-tests", "2", "--junit", xml_path, "--",
          RbConfig.ruby, "-e", "File.write(#{xml_path.inspect}, '<testsuite tests=\"2\"><testcase name=\"a\"/><testcase name=\"b\"/></testsuite>')" ],
        out: StringIO.new, err: StringIO.new
      )
      assert_equal 0, rc_junit
      parsed_junit = JSON.parse(File.read(output_path))
      assert_equal "junit_xml", parsed_junit["evidence"]
      assert_equal 2, parsed_junit["tests_run"]

      # --strict-evidence rejects stdout-only spoofing via CLI
      rc_strict = Flagman::CLI.run(
        [ "run", "--output", output_path, "--min-tests", "1", "--strict-evidence", "--",
          RbConfig.ruby, "-e", 'puts "10 runs, 20 assertions, 0 failures, 0 errors, 0 skips"' ],
        out: StringIO.new, err: StringIO.new
      )
      assert_equal 1, rc_strict
      refute File.exist?(output_path)
    end
  end

  def test_integrity_handles_diff_noprefix_and_missing_gh_binary
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        system("git", "init", "-q", "-b", "main", exception: true)
        system("git", "config", "user.name", "Test", exception: true)
        system("git", "config", "user.email", "test@example.com", exception: true)
        system("git", "config", "diff.noprefix", "true", exception: true)

        Dir.mkdir("test")
        File.write("test/order_test.rb", "class OrderTest\n  def test_ok\n    assert_equal 1, 1\n  end\nend\n")
        system("git", "add", ".", exception: true)
        system("git", "commit", "-q", "-m", "init", exception: true)
        base_sha = `git rev-parse HEAD`.strip

        File.write("test/order_test.rb", "class OrderTest\n  def test_ok\n    skip 'later'\n    assert_equal 1, 1\n  end\nend\n")
        system("git", "add", ".", exception: true)
        system("git", "commit", "-q", "-m", "add skip", exception: true)

        out = StringIO.new
        err = StringIO.new
        # Empty PATH hides `gh` (while `git` is resolved via explicit env? No, keep git's dir only via temp bin dir).
        git_bin = File.dirname(`which git`.strip)
        fake_bin = File.join(dir, "only-git-bin")
        Dir.mkdir(fake_bin)
        File.symlink(File.join(git_bin, "git"), File.join(fake_bin, "git"))

        original_path = ENV["PATH"]
        begin
          ENV["PATH"] = fake_bin
          rc = Flagman::CLI.run([ "integrity" ], out:, err:, env: { "FLAGMAN_DIFF_BASE" => base_sha })
        ensure
          ENV["PATH"] = original_path
        end

        assert_equal 1, rc
        assert_includes err.string, "added_skip test/order_test.rb"
      end
    end
  end

  def test_shard_subcommand_normalizes_dot_slash_and_rejects_conflicting_specs
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("test")
        Dir.mkdir("test/system")
        %w[a_test.rb b_test.rb c_test.rb d_test.rb].each { |f| File.write(File.join("test", f), "x" * 10) }
        File.write("test/system/ui_test.rb", "x" * 10)

        out1 = StringIO.new
        out2 = StringIO.new
        assert_equal 0, Flagman::CLI.run([ "shard", "1/2", "--glob", "./test/**/*_test.rb" ], out: out1, err: StringIO.new)
        assert_equal 0, Flagman::CLI.run([ "shard", "2/2", "--glob", "./test/**/*_test.rb" ], out: out2, err: StringIO.new)

        all = (out1.string.lines(chomp: true) + out2.string.lines(chomp: true)).sort
        assert_equal %w[test/a_test.rb test/b_test.rb test/c_test.rb test/d_test.rb], all

        err = StringIO.new
        assert_equal 2, Flagman::CLI.run([ "shard", "--shard", "1/2", "2/2" ], out: StringIO.new, err:)
        assert_includes err.string, "conflicting shard specs"
      end
    end
  end
end
