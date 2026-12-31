# frozen_string_literal: true

# Loaded via RUBYOPT only inside `flagman run` (when FLAGMAN_RUN_EVIDENCE_DIR is set).
# Hooks Kernel#require lazily so non-Minitest Ruby processes (RuboCop, Brakeman,
# Bundler, Rails setup) pay zero overhead and never load Minitest. As soon as a
# child loads Minitest 5 or 6, loads Flagman::RunEvidenceReporter.
if ENV["FLAGMAN_RUN_EVIDENCE_DIR"] && !ENV["FLAGMAN_RUN_EVIDENCE_DIR"].empty? &&
   !defined?(FlagmanRunLazyHook)
  module FlagmanRunLazyHook
    def require(name)
      result = super
      str = name.to_s
      if (str == "minitest" || str == "minitest/autorun" || str == "minitest/test") &&
         defined?(::Minitest) && !defined?(::Flagman::RunEvidenceReporter)
        begin
          require_relative "flagman_run_reporter"
        rescue LoadError
          nil
        end
      end
      result
    end
  end

  Kernel.prepend(FlagmanRunLazyHook)
end
