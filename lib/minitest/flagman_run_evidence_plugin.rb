# frozen_string_literal: true

# Official Minitest 5 & 6 plugin discovered automatically via Gem.find_files
# whenever `flagman` is in the bundle (100% compatible with Bundler, Bootsnap,
# Zeitwerk, Ruby 3.2-4.0, and Rails 8.1+). Complete no-op unless invoked inside
# `flagman run` (when FLAGMAN_RUN_EVIDENCE_DIR is set).
if ENV["FLAGMAN_RUN_EVIDENCE_DIR"] && !ENV["FLAGMAN_RUN_EVIDENCE_DIR"].empty?
  require_relative "../flagman/reporters/flagman_run_reporter"

  module Minitest
    def self.plugin_flagman_run_evidence_init(options)
      Flagman::RunEvidenceReporter.minitest_plugin_init(options)
    end
  end
end
