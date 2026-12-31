# frozen_string_literal: true

require_relative "test_helper"

class GateDatabasePrefixTest < Minitest::Test
  def test_respects_postgres_63_byte_limit_for_long_runner_names_and_run_keys
    prefix = Flagman::GateDatabasePrefix.for(
      stem: "myapp_gate",
      runner_name: "runner-linux-west-very-long-hostname-ci-01",
      run_id: "123456789012345678_1"
    ).to_s

    assert_operator "#{prefix}_development".bytesize, :<=, 63
    assert prefix.start_with?("myapp_gate_")
    assert prefix.end_with?("_123456789012345678_1")
  end

  def test_rejects_oversized_stem_or_invalid_inputs
    assert_raises(ArgumentError) { Flagman::GateDatabasePrefix.for(stem: "Bad-Stem", runner_name: "r1", run_id: "1") }
    assert_raises(ArgumentError) { Flagman::GateDatabasePrefix.for(stem: "a" * 30, runner_name: "r1", run_id: "12345678901234567890").to_s }
    assert_raises(ArgumentError) { Flagman::GateDatabasePrefix.for(runner_name: "", run_id: "1") }
    assert_raises(ArgumentError) { Flagman::GateDatabasePrefix.for(runner_name: "r1", run_id: "abc") }
  end
end
