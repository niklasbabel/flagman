# frozen_string_literal: true

require "digest"

module Flagman
  # Per-runner, per-run Postgres database prefix guaranteed to stay within
  # PostgreSQL's 63-byte identifier limit even with the longest suffix
  # (`_development` or `_test_12`). Accepts both plain numeric CI run IDs
  # (`12345`) and attempt-qualified run keys (`12345_1`).
  class GateDatabasePrefix
    DEFAULT_STEM = "flagman_gate"
    STEM_PATTERN = /\A[a-z][a-z0-9_]*\z/
    RUN_ID_PATTERN = /\A[0-9]+(?:_[0-9]+)?\z/
    RUNNER_KEY_LENGTH = 8
    IDENTIFIER_LIMIT = 63
    LONGEST_SUFFIX = "_development"
    MAX_RUN_ID_BYTES = 24

    def self.for(runner_name:, run_id:, stem: DEFAULT_STEM)
      new(runner_name, run_id, stem:)
    end

    def initialize(runner_name, run_id, stem: DEFAULT_STEM)
      @stem = stem.to_s
      @runner_name = runner_name.to_s
      @run_id = run_id.to_s
      raise ArgumentError, "stem is invalid: #{@stem.inspect}" unless @stem.match?(STEM_PATTERN)
      raise ArgumentError, "runner name is blank" if @runner_name.empty?
      raise ArgumentError, "run id is not a valid numeric id or run key" unless @run_id.match?(RUN_ID_PATTERN)
      raise ArgumentError, "run id is longer than #{MAX_RUN_ID_BYTES} bytes" if @run_id.bytesize > MAX_RUN_ID_BYTES
    end

    def runner_key
      Digest::SHA256.hexdigest(@runner_name)[0, RUNNER_KEY_LENGTH].to_s
    end

    def to_s
      prefix = "#{@stem}_#{runner_key}_#{@run_id}"
      longest = "#{prefix}#{LONGEST_SUFFIX}"
      if longest.bytesize > IDENTIFIER_LIMIT
        raise ArgumentError, "database name is #{longest.bytesize} bytes (limit #{IDENTIFIER_LIMIT}): #{longest}"
      end

      prefix
    end
  end
end
