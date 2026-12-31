# frozen_string_literal: true

require_relative "test_helper"

class TestShardTest < Minitest::Test
  def test_partition_is_complete_disjoint_and_balanced
    files = (1..25).map { |i| "test/models/m_#{i}_test.rb" }
    weights = files.each_with_index.to_h { |f, idx| [ f, (idx + 1).to_f ] }

    (2..6).each do |count|
      selected = (1..count).map do |index|
        Flagman::TestShard.parse("#{index}/#{count}").select(files, weights:)
      end
      assert_equal files.sort, selected.flatten.sort
      assert_equal files.size, selected.flatten.uniq.size
    end
  end

  def test_invalid_shard_specs_and_weights_fail_closed
    %w[0/3 4/3 1/0 1/65 abc 1/3/2 -1/3].each do |bad|
      assert_raises(ArgumentError, "expected #{bad} to fail") { Flagman::TestShard.parse(bad) }
    end

    shard = Flagman::TestShard.parse("1/2")
    assert_raises(ArgumentError) { shard.select([ "a_test.rb" ], weights: "not-a-hash") }
    assert_raises(ArgumentError) { shard.select([ "a_test.rb" ], weights: { "a_test.rb" => 0 }) }
    assert_raises(ArgumentError) { shard.select([ "a_test.rb" ], weights: { "a_test.rb" => -1.5 }) }
    assert_raises(ArgumentError) { shard.select([ "a_test.rb" ], weights: { "a_test.rb" => Float::NAN }) }
    assert_raises(ArgumentError) { shard.select([ "a_test.rb" ], weights: { "a_test.rb" => Float::INFINITY }) }
    assert_raises(ArgumentError) { shard.select([ "a_test.rb" ], weights: { "a_test.rb" => "5.0" }) }
  end
end
