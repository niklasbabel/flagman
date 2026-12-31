# frozen_string_literal: true

require_relative "test_helper"

class TestIntegrityDiffTest < Minitest::Test
  def test_flags_silent_skip_and_allows_explicit_acknowledgement
    diff = <<~DIFF
      diff --git a/test/models/order_test.rb b/test/models/order_test.rb
      index 111..222 100644
      --- a/test/models/order_test.rb
      +++ b/test/models/order_test.rb
      @@ -1,4 +1,5 @@
       class OrderTest < ActiveSupport::TestCase
         test "calculates total" do
      +    skip "temporary"
           assert_equal 10, 10
         end
       end
    DIFF

    findings = Flagman::TestIntegrityDiff.findings(diff)
    assert_equal [ :added_skip ], findings.map(&:kind)

    _text, status = Flagman::TestIntegrityDiff.report(findings, "")
    assert_equal 1, status

    ack = "Test change: test/models/order_test.rb — waiting on upstream fix"
    _text, status = Flagman::TestIntegrityDiff.report(findings, ack)
    assert_equal 0, status
  end

  def test_flags_deleted_test_file_and_configurable_ceiling_raise
    diff = <<~DIFF
      diff --git a/test/models/old_test.rb b/test/models/old_test.rb
      deleted file mode 100644
      --- a/test/models/old_test.rb
      +++ /dev/null
      @@ -1,1 +0,0 @@
      -class OldTest; end
      diff --git a/config/ceilings.yml b/config/ceilings.yml
      --- a/config/ceilings.yml
      +++ b/config/ceilings.yml
      @@ -1,2 +1,2 @@
       checkout:
      -  queries: 10
      +  queries: 12
    DIFF

    findings = Flagman::TestIntegrityDiff.findings(diff, ceiling_files: [ "config/ceilings.yml" ])
    assert_equal %i[deleted_test_file raised_ceiling], findings.map(&:kind)

    _text, status = Flagman::TestIntegrityDiff.report(findings, "Test change: test/models/old_test.rb — merged into new_test.rb")
    assert_equal 1, status

    full_ack = <<~BODY
      Test change: test/models/old_test.rb — merged into new_test.rb
      Gate change: config/ceilings.yml — owner approved new query budget
    BODY
    _text, status = Flagman::TestIntegrityDiff.report(findings, full_ack)
    assert_equal 0, status
  end

  def test_flags_rename_that_drops_test_suffix
    diff = <<~DIFF
      diff --git a/test/models/important_test.rb b/test/models/important_helper.rb
      similarity index 100%
      rename from test/models/important_test.rb
      rename to test/models/important_helper.rb
    DIFF

    findings = Flagman::TestIntegrityDiff.findings(diff)
    assert_equal [ :deleted_test_file ], findings.map(&:kind)
    assert_equal [ "test/models/important_test.rb" ], findings.map(&:path)
  end
end
