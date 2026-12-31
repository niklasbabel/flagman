# frozen_string_literal: true

require_relative "test_helper"

class GemspecTest < Minitest::Test
  def test_zero_runtime_dependencies_and_expected_executable
    spec = Gem::Specification.load(File.expand_path("../flagman.gemspec", __dir__))
    assert_equal "flagman", spec.name
    assert_equal Flagman::VERSION, spec.version.to_s
    assert_empty spec.runtime_dependencies
    assert_equal [ "flagman" ], spec.executables
    assert_includes spec.files, "sig/flagman.rbs"
  end
end
