# frozen_string_literal: true

D = Steep::Diagnostic

target :lib do
  signature "sig"

  check "lib/flagman.rb"
  check "lib/flagman/version.rb"
  check "lib/flagman/gate_database_prefix.rb"
  check "lib/flagman/test_shard.rb"
  check "lib/flagman/process_runner.rb"
  check "lib/flagman/parallel_steps.rb"
  check "lib/flagman/system_test_rerun.rb"
  check "lib/flagman/test_integrity_diff.rb"
  check "lib/flagman/gate_result.rb"
  check "lib/flagman/cli.rb"

  library "digest"
  library "fileutils"
  library "json"
  library "open3"
  library "optparse"
  library "pathname"
  library "securerandom"
  library "tempfile"
  library "tmpdir"

  configure_code_diagnostics(D::Ruby.lenient)
end
