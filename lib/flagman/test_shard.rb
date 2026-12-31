# frozen_string_literal: true

module Flagman
  # Deterministic longest-first bin-packing sharder for test suites.
  # Guarantees that shards 1..count form a complete, pairwise-disjoint partition
  # of all discovered test files. Fails closed on invalid shard specs or weights.
  class TestShard
    SPEC_PATTERN = /\A([1-9]\d*)\/([1-9]\d*)\z/
    MAX_SHARDS = 64

    attr_reader :index, :count

    def self.parse(spec)
      match = spec.to_s.strip.match(SPEC_PATTERN)
      raise ArgumentError, "invalid shard spec #{spec.inspect} (expected i/N with 1 <= i <= N)" unless match

      index = match[1].to_i
      count = match[2].to_i
      raise ArgumentError, "shard count #{count} exceeds limit #{MAX_SHARDS}" if count > MAX_SHARDS
      raise ArgumentError, "shard index #{index} exceeds shard count #{count}" if index > count

      new(index:, count:)
    end

    def self.validate_weights!(weights)
      raise ArgumentError, "weights must be a Hash" unless weights.is_a?(Hash)

      validated = {}
      weights.each do |path, raw|
        raise ArgumentError, "weight key must be a String: #{path.inspect}" unless path.is_a?(String) && !path.empty?
        raise ArgumentError, "weight for #{path} must be a finite positive number: #{raw.inspect}" unless raw.is_a?(Numeric) && !raw.is_a?(Complex)

        val = raw.to_f
        raise ArgumentError, "weight for #{path} must be finite and positive: #{raw.inspect}" unless val.finite? && val.positive?

        validated[path] = val
      end
      validated
    end

    def initialize(index:, count:)
      raise ArgumentError, "invalid shard count #{count.inspect}" unless count.is_a?(Integer) && count >= 1 && count <= MAX_SHARDS
      raise ArgumentError, "invalid shard index #{index.inspect} for count #{count}" unless index.is_a?(Integer) && index >= 1 && index <= count

      @index = index
      @count = count
    end

    def partition(files, weights: {})
      validated_weights = self.class.validate_weights!(weights)
      unique_files = Array(files).map(&:to_s).uniq.sort
      buckets = Array.new(@count) { { weight: 0.0, files: [] } }

      # Never mix duration weights (seconds) with raw byte sizes for new files.
      # When duration weights are supplied, unweighted files default to the median weight.
      default_weight = median_weight(validated_weights)

      weighted = unique_files.map do |path|
        w = if validated_weights.key?(path)
          validated_weights[path]
        elsif default_weight
          default_weight
        elsif File.file?(path)
          [ File.size(path).to_f, 1.0 ].max
        else
          1.0
        end
        [ path, w ]
      end

      weighted.sort_by { |path, w| [ -w, path ] }.each do |path, w|
        target = buckets.min_by.with_index { |bucket, idx| [ bucket[:weight], bucket[:files].size, idx ] }
        target[:weight] += w
        target[:files] << path
      end

      buckets.map { |bucket| bucket[:files].sort }
    end

    def select(files, weights: {})
      partition(files, weights:)[@index - 1]
    end

    private

    def median_weight(validated_weights)
      return nil if validated_weights.empty?

      sorted = validated_weights.values.sort
      mid = sorted.length / 2
      sorted.length.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
    end
  end
end
