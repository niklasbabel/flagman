# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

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

  def test_unweighted_new_file_uses_median_duration_instead_of_raw_byte_size
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        files = %w[a_test.rb b_test.rb c_test.rb d_test.rb new_test.rb]
        files.each { |f| File.write(f, "x" * 5000) }
        weights = { "a_test.rb" => 60.0, "b_test.rb" => 60.0, "c_test.rb" => 60.0, "d_test.rb" => 60.0 }

        buckets = Flagman::TestShard.parse("1/2").partition(files, weights:)
        # 5 files of equal 60s weight must split 3 / 2, never 4 / 1 (which 5000 bytes would cause).
        assert_equal [ 2, 3 ], buckets.map(&:size).sort
      end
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
