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

  def test_fails_closed_when_minitest_summary_reports_failures_despite_exit_zero
    Dir.mktmpdir do |dir|
      result_path = File.join(dir, "tmp", "flagman-result.json")
      out = StringIO.new

      rc = Flagman::GateResult.new(
        command: [ RbConfig.ruby, "-e", 'puts "5 runs, 5 assertions, 1 failures, 0 errors, 0 skips"' ],
        result_path:,
        min_tests: 1,
        out:
      ).call

      assert_equal 1, rc
      refute File.exist?(result_path)
      assert_includes out.string, "failures=1"
    end
  end

  def test_timeout_always_fails_even_if_child_traps_term_and_exits_zero
    Dir.mktmpdir do |dir|
      result_path = File.join(dir, "tmp", "flagman-result.json")
      out = StringIO.new
      script = <<~RUBY
        Signal.trap("TERM") do
          puts "1 runs, 1 assertions, 0 failures, 0 errors, 0 skips"
          $stdout.flush
          exit 0
        end
        sleep 5
      RUBY

      rc = Flagman::GateResult.new(
        command: [ RbConfig.ruby, "-e", script ],
        result_path:,
        min_tests: 1,
        timeout: 0.15,
        out:
      ).call

      assert_equal 124, rc
      refute File.exist?(result_path)
      assert_includes out.string, "exceeded timeout"
    end
  end

  def test_cleans_up_grandchild_ignoring_term_after_leader_exits
    Dir.mktmpdir do |dir|
      pid_file = File.join(dir, "grandchild.pid")
      leader_script = <<~RUBY
        child = Process.spawn(RbConfig.ruby, "-e", 'Signal.trap("TERM", "IGNORE"); sleep 30')
        File.write(#{pid_file.inspect}, child.to_s)
        puts "1 runs, 1 assertions, 0 failures, 0 errors, 0 skips"
      RUBY

      rc = Flagman::GateResult.new(
        command: [ RbConfig.ruby, "-e", leader_script ],
        result_path: File.join(dir, "result.json"),
        min_tests: 1,
        out: StringIO.new
      ).call

      assert_equal 0, rc
      grandchild_pid = File.read(pid_file).to_i
      sleep 0.05
      alive = begin
        Process.kill(0, grandchild_pid)
        true
      rescue Errno::ESRCH
        false
      end
      refute alive, "expected grandchild #{grandchild_pid} to be terminated"
    end
  end

  def test_junit_xml_evidence_counts_fresh_reports_and_rejects_stale_invalid_or_failed_reports
    Dir.mktmpdir do |dir|
      xml_path = File.join(dir, "junit.xml")
      result_path = File.join(dir, "result.json")

      # Stale pre-existing JUnit XML must NEVER certify a zero-work command.
      File.write(xml_path, '<testsuite tests="1"><testcase name="old"/></testsuite>')
      rc_stale = Flagman::GateResult.new(
        command: [ "true" ],
        result_path:,
        min_tests: 1,
        junit_glob: File.join(dir, "*.xml"),
        out: StringIO.new
      ).call
      assert_equal 1, rc_stale
      refute File.exist?(result_path)
      File.delete(xml_path)

      # Fresh passing suite with `>` in quoted name, 1 skipped test, and CDATA `<failure>` text
      write_fresh_xml = lambda do |content|
        [ RbConfig.ruby, "-e", "File.write(#{xml_path.inspect}, #{content.inspect})" ]
      end

      good_xml = <<~XML
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites failures="0" errors="0">
          <testsuite name="api" tests="3" failures="0" errors="0" skipped="1">
            <testcase name="a > b"/>
            <testcase name="test_two"><system-out><![CDATA[<failure>not real</failure>]]></system-out></testcase>
            <testcase name="test_three"><skipped message="later"/></testcase>
          </testsuite>
        </testsuites>
      XML

      rc = Flagman::GateResult.new(
        command: write_fresh_xml.call(good_xml),
        result_path:,
        min_tests: 1,
        junit_glob: File.join(dir, "*.xml"),
        out: StringIO.new
      ).call

      assert_equal 0, rc
      data = JSON.parse(File.read(result_path))
      assert_equal "junit_xml", data["evidence"]
      assert_equal 2, data["tests_run"]

      # Root <testsuites failures = "1"> with whitespace around '=' must fail closed
      root_fail_xml = '<testsuites failures = "1"><testsuite tests="1"><testcase name="a"/></testsuite></testsuites>'
      File.delete(xml_path)
      rc_root_fail = Flagman::GateResult.new(
        command: write_fresh_xml.call(root_fail_xml),
        result_path:,
        min_tests: 1,
        junit_glob: File.join(dir, "*.xml"),
        out: StringIO.new
      ).call
      assert_equal 1, rc_root_fail
      refute File.exist?(result_path)

      # Multiple root XML elements must fail closed
      two_roots_xml = '<testsuite tests="1"><testcase name="a"/></testsuite><testsuite tests="1"><testcase name="b"/></testsuite>'
      File.delete(xml_path)
      rc_two_roots = Flagman::GateResult.new(
        command: write_fresh_xml.call(two_roots_xml),
        result_path:,
        min_tests: 1,
        junit_glob: File.join(dir, "*.xml"),
        out: StringIO.new
      ).call
      assert_equal 1, rc_two_roots
      refute File.exist?(result_path)

      # Mismatched XML tags must fail closed
      bad_xml = '<testsuite tests="1"><testcase name="a"></testsuite>'
      File.delete(xml_path)
      rc_bad = Flagman::GateResult.new(
        command: write_fresh_xml.call(bad_xml),
        result_path:,
        min_tests: 1,
        junit_glob: File.join(dir, "*.xml"),
        out: StringIO.new
      ).call
      assert_equal 1, rc_bad
      refute File.exist?(result_path)

      # Unmatched glob must fail closed
      rc_missing = Flagman::GateResult.new(
        command: [ "true" ],
        result_path:,
        min_tests: 1,
        junit_glob: File.join(dir, "none-*.xml"),
        out: StringIO.new
      ).call
      assert_equal 1, rc_missing
    end
  end

  def test_wrapped_flagman_system_tests_recovers_flaky_test_cleanly
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("test/system")
        marker = File.join(dir, "failed_once")
        File.write("test/system/flaky_test.rb", <<~RUBY)
          require "minitest/autorun"
          class FlakyDemoTest < Minitest::Test
            def test_recovers
              unless File.exist?(#{marker.inspect})
                File.write(#{marker.inspect}, "1")
                flunk "transient flake"
              end
              assert_equal 2, 1 + 1
            end
          end
        RUBY

        # Minimal fake `bin/rails` launcher supporting both `test:system` and `test <file> --name/--include <filter>`
        FileUtils.mkdir_p("bin")
        rails_bin = File.join(dir, "bin/rails")
        File.write(rails_bin, <<~RUBY)
          #!#{RbConfig.ruby}
          cmd = ARGV.shift
          if cmd == "test:system"
            exec(RbConfig.ruby, "test/system/flaky_test.rb", *ARGV)
          elsif cmd == "test"
            file = ARGV.shift
            exec(RbConfig.ruby, file, *ARGV)
          else
            abort "unexpected rails subcommand: \#{cmd}"
          end
        RUBY
        File.chmod(0o755, rails_bin)

        flagman_exe = File.expand_path("../exe/flagman", __dir__)
        flagman_lib = File.expand_path("../lib", __dir__)
        result_path = File.join(dir, "tmp", "flagman-result.json")
        out = StringIO.new

        rc = Flagman::GateResult.new(
          command: [ RbConfig.ruby, "-I", flagman_lib, flagman_exe, "system-tests", rails_bin, "test:system" ],
          result_path:,
          min_tests: 1,
          strict_evidence: true,
          out:
        ).call

        assert_equal 0, rc, "expected recovered flake to pass gate, output:\n#{out.string}"
        data = JSON.parse(File.read(result_path))
        assert_equal "minitest_reporter", data["evidence"]
        assert_equal 1, data["tests_run"]
        assert_equal 1, data["recovered_flakes"]
        assert_includes out.string, "FLAKY system test"
      end
    end
  end

  def test_structured_minitest_reporter_ignores_spoofed_stdout_and_enforces_strict_evidence
    Dir.mktmpdir do |dir|
      test_file = File.join(dir, "real_test.rb")
      File.write(test_file, <<~RUBY)
        require "minitest/autorun"
        class RealDemoTest < Minitest::Test
          def test_passing
            puts "999 runs, 999 assertions, 0 failures, 0 errors, 0 skips"
            assert_equal 4, 2 + 2
          end

          def test_skipped
            skip "not counted"
          end
        end
      RUBY

      result_path = File.join(dir, "result.json")
      out = StringIO.new
      rc = Flagman::GateResult.new(
        command: [ RbConfig.ruby, test_file ],
        result_path:,
        min_tests: 1,
        strict_evidence: true,
        out:
      ).call

      assert_equal 0, rc, "expected real minitest run to pass:\n#{out.string}"
      data = JSON.parse(File.read(result_path))
      assert_equal "minitest_reporter", data["evidence"]
      assert_equal 1, data["tests_run"]

      # Fake stdout-only process MUST fail closed under strict_evidence.
      out_fake = StringIO.new
      rc_fake = Flagman::GateResult.new(
        command: [ RbConfig.ruby, "-e", 'puts "50 runs, 50 assertions, 0 failures, 0 errors, 0 skips"' ],
        result_path:,
        min_tests: 1,
        strict_evidence: true,
        out: out_fake
      ).call
      assert_equal 1, rc_fake
      refute File.exist?(result_path)
      assert_includes out_fake.string, "strict evidence enabled"

      # Real Minitest failure swallowed by a shell wrapper (`|| true`) MUST fail closed via structured evidence.
      failing_file = File.join(dir, "fail_test.rb")
      File.write(failing_file, <<~RUBY)
        require "minitest/autorun"
        class FailDemoTest < Minitest::Test
          def test_boom
            flunk "real failure"
          end
        end
      RUBY
      out_fail = StringIO.new
      rc_swallowed = Flagman::GateResult.new(
        command: [ "sh", "-c", "#{RbConfig.ruby} #{failing_file} || true" ],
        result_path:,
        min_tests: 1,
        strict_evidence: true,
        out: out_fail
      ).call
      assert_equal 1, rc_swallowed
      refute File.exist?(result_path)
      assert_includes out_fail.string, "failures=1"

      # Bootsnap-style Kernel#alias_method require hook resolving absolute .../minitest.rb paths
      # MUST NOT raise NoMethodError and MUST still emit structured minitest_reporter evidence.
      bootsnap_sim = File.join(dir, "bootsnap_sim_test.rb")
      File.write(bootsnap_sim, <<~RUBY)
        module Kernel
          alias_method :require_without_sim_bootsnap, :require
          def require(path)
            if path == "minitest/autorun"
              resolved = $LOAD_PATH.map { |d| File.join(d, "minitest/autorun.rb") }.find { |p| File.file?(p) }
              return require_without_sim_bootsnap(resolved) if resolved
            end
            require_without_sim_bootsnap(path)
          end
          private :require
        end
        require "minitest/autorun"
        class BootsnapSimTest < Minitest::Test
          def test_ok
            assert_equal 3, 1 + 2
          end
        end
      RUBY
      out_bs = StringIO.new
      rc_bs = Flagman::GateResult.new(
        command: [ RbConfig.ruby, bootsnap_sim ],
        result_path:,
        min_tests: 1,
        strict_evidence: true,
        out: out_bs
      ).call
      assert_equal 0, rc_bs, "expected Bootsnap-style require hook to pass:\n#{out_bs.string}"
      bs_data = JSON.parse(File.read(result_path))
      assert_equal "minitest_reporter", bs_data["evidence"]
      assert_equal 1, bs_data["tests_run"]
    end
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
      assert_equal "minitest_stdout", data["evidence"]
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

      # Missing executable returns 127 cleanly instead of raising ENOENT.
      rc_missing = Flagman::GateResult.new(
        command: [ "flagman-definitely-not-a-real-binary-xyz" ],
        result_path:,
        out: StringIO.new
      ).call
      assert_equal 127, rc_missing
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
