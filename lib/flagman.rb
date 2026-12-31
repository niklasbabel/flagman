# frozen_string_literal: true

require_relative "flagman/version"
require_relative "flagman/process_runner"
require_relative "flagman/parallel_steps"
require_relative "flagman/system_test_rerun"
require_relative "flagman/test_integrity_diff"
require_relative "flagman/gate_database_prefix"
require_relative "flagman/gate_result"
require_relative "flagman/test_shard"
require_relative "flagman/cli"

module Flagman
  class Error < StandardError; end
end
