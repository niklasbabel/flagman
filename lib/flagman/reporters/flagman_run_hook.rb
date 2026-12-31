# frozen_string_literal: true

# Loaded via RUBYOPT only inside `flagman run` (when FLAGMAN_RUN_EVIDENCE_DIR is set).
# Hooks Kernel#require via alias_method (never Kernel.prepend, which collides with
# Bootsnap's `alias_method :require_without_bootsnap, :require` + `super`), so
# non-Minitest Ruby processes (RuboCop, Brakeman, Bundler, Rails setup) pay zero
# overhead and never load Minitest. As soon as a child loads Minitest 5 or 6
# (bare name or Bootsnap-resolved `.../minitest.rb`), loads Flagman::RunEvidenceReporter.
if ENV["FLAGMAN_RUN_EVIDENCE_DIR"] && !ENV["FLAGMAN_RUN_EVIDENCE_DIR"].empty? &&
   !Kernel.private_method_defined?(:flagman_orig_require)
  module Kernel
    alias flagman_orig_require require

    def require(name)
      result = flagman_orig_require(name)
      return result if defined?(::Flagman::RunEvidenceReporter) || !defined?(::Minitest)

      str = name.to_s
      if str == "minitest" || str == "minitest/autorun" || str == "minitest/test" ||
         str.end_with?("/minitest.rb", "/minitest/autorun.rb", "/minitest/test.rb")
        begin
          require_relative "flagman_run_reporter"
        rescue LoadError
          nil
        end
      end
      result
    end

    private :require
  end
end
