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

  def test_does_not_let_unrelated_file_mask_removed_test_case
    diff = <<~DIFF
      diff --git a/test/models/alpha_test.rb b/test/models/alpha_test.rb
      --- a/test/models/alpha_test.rb
      +++ b/test/models/alpha_test.rb
      @@ -1,5 +1,1 @@
       class AlphaTest < ActiveSupport::TestCase
      -  def test_smoke
      -    assert_equal 1, 1
      -  end
       end
      diff --git a/test/models/beta_test.rb b/test/models/beta_test.rb
      --- a/test/models/beta_test.rb
      +++ b/test/models/beta_test.rb
      @@ -1,1 +1,5 @@
       class BetaTest < ActiveSupport::TestCase
      +  def test_smoke
      +    assert_equal 2, 2
      +  end
       end
    DIFF

    findings = Flagman::TestIntegrityDiff.findings(diff)
    removed = findings.select { |f| f.kind == :removed_test_case }
    assert_equal 1, removed.size
    assert_equal "test/models/alpha_test.rb", removed.first.path
    assert_equal "AlphaTest#test_smoke", removed.first.detail
  end

  def test_same_file_class_scope_and_swift_jest_and_ruby_edge_cases
    diff = <<~DIFF
      diff --git a/test/models/multi_test.rb b/test/models/multi_test.rb
      --- a/test/models/multi_test.rb
      +++ b/test/models/multi_test.rb
      @@ -1,8 +1,8 @@
       class AlphaTest < ActiveSupport::TestCase
      -  def test_smoke
      -    assert_equal 1, 1
      -  end
       end
       class BetaTest < ActiveSupport::TestCase
      +  def test_smoke
      +    assert true, "always ok"
      +  end
       end
      diff --git a/ios/AppTests/SyncTests.swift b/ios/AppTests/SyncTests.swift
      --- a/ios/AppTests/SyncTests.swift
      +++ b/ios/AppTests/SyncTests.swift
      @@ -1,6 +1,4 @@
      -@Test
      -func oldSync() {
      -  #expect(1 == 1)
      -}
       @Test func keepsPassing() {
      +  #expect(true)
      +  XCTAssertTrue(true)
       }
      diff --git a/web/src/__tests__/nested/cart.ts b/web/src/__tests__/nested/cart.ts
      --- a/web/src/__tests__/nested/cart.ts
      +++ b/web/src/__tests__/nested/cart.ts
      @@ -1,3 +1,1 @@
      -test("checks cart", () => {
      -  expect(1).toBe(1)
      -})
    DIFF

    findings = Flagman::TestIntegrityDiff.findings(diff, ceiling_files: [ "./config/ceilings.yml" ])
    by_path = findings.group_by(&:path).transform_values { |list| list.map(&:kind) }

    assert_includes by_path["test/models/multi_test.rb"], :removed_test_case
    assert_includes by_path["test/models/multi_test.rb"], :weakened_assertion
    assert_includes by_path["ios/AppTests/SyncTests.swift"], :removed_test_case
    assert_includes by_path["ios/AppTests/SyncTests.swift"], :weakened_assertion
    assert_includes by_path["web/src/__tests__/nested/cart.ts"], :removed_test_case
  end

  def test_nested_ruby_helper_class_and_context_rename_and_swift_attr_variants
    diff = <<~DIFF
      diff --git a/test/models/helper_scope_test.rb b/test/models/helper_scope_test.rb
      --- a/test/models/helper_scope_test.rb
      +++ b/test/models/helper_scope_test.rb
      @@ -1,6 +1,10 @@
       class ATest < ActiveSupport::TestCase
      +  class FakeClient
      +    def ok? = true
      +  end
      -  test "does x" do
      +  test "does x" do # touched
           assert_equal 1, 1
         end
       end
      diff --git a/test/models/context_rename_test.rb b/test/models/context_rename_test.rb
      --- a/test/models/context_rename_test.rb
      +++ b/test/models/context_rename_test.rb
      @@ -1,5 +1,5 @@
      -class AlphaTest < ActiveSupport::TestCase
      +class BetaTest < ActiveSupport::TestCase
         def test_smoke
      +    assert true, "covered by foo()"
           assert_equal 1, 1
         end
       end
      diff --git a/ios/AppTests/AttrTests.swift b/ios/AppTests/AttrTests.swift
      --- a/ios/AppTests/AttrTests.swift
      +++ b/ios/AppTests/AttrTests.swift
      @@ -1,12 +1,5 @@
      -@Test
       func disabledByRemovingAttr() {
         #expect(1 == 1)
       }
      -@Test(.enabled(if: ok()))
      -@MainActor
      -func removedWithNestedParensAndActor() {
      -  #expect(2 == 2)
      -}
    DIFF

    findings = Flagman::TestIntegrityDiff.findings(diff)
    by_path = findings.group_by(&:path).transform_values { |list| list.map { |f| [ f.kind, f.detail ] } }

    # Adding a nested FakeClient class must NOT cause a false-red on ATest#does x
    assert_nil by_path["test/models/helper_scope_test.rb"]

    # Renaming AlphaTest -> BetaTest above context method + weak assertion with parens in message
    assert_includes by_path["test/models/context_rename_test.rb"], [ :removed_test_case, "AlphaTest#test_smoke" ]
    assert(by_path["test/models/context_rename_test.rb"].any? { |k, _| k == :weakened_assertion })

    # Swift standalone @Test deletion and @Test(.enabled(if: ok())) + @MainActor removal
    swift_removed = by_path["ios/AppTests/AttrTests.swift"].select { |k, _| k == :removed_test_case }.map(&:last)
    assert_includes swift_removed, "disabledByRemovingAttr"
    assert_includes swift_removed, "removedWithNestedParensAndActor"
  end

  def test_flags_deleted_ceiling_file_and_flat_yaml_ceiling_raise
    diff = <<~DIFF
      diff --git a/config/flat_ceilings.yml b/config/flat_ceilings.yml
      --- a/config/flat_ceilings.yml
      +++ b/config/flat_ceilings.yml
      @@ -1,2 +1,2 @@
      -max_queries: 10
      +max_queries: 99
      diff --git a/config/deleted_ceilings.yml b/config/deleted_ceilings.yml
      deleted file mode 100644
      --- a/config/deleted_ceilings.yml
      +++ /dev/null
      @@ -1,1 +0,0 @@
      -max_queries: 10
    DIFF

    findings = Flagman::TestIntegrityDiff.findings(
      diff,
      ceiling_files: %w[config/flat_ceilings.yml config/deleted_ceilings.yml]
    )
    assert_equal %i[raised_ceiling deleted_ceiling_file], findings.map(&:kind)

    _text, status = Flagman::TestIntegrityDiff.report(findings, "Gate change: config/flat_ceilings.yml — approved")
    assert_equal 1, status

    full_ack = <<~BODY
      Gate change: config/flat_ceilings.yml — approved
      Gate change: config/deleted_ceilings.yml — retired ceiling
    BODY
    _text, status = Flagman::TestIntegrityDiff.report(findings, full_ack)
    assert_equal 0, status
  end

  def test_flags_weakened_trivial_assertions_and_multi_language_skips
    diff = <<~DIFF
      diff --git a/test/models/order_test.rb b/test/models/order_test.rb
      --- a/test/models/order_test.rb
      +++ b/test/models/order_test.rb
      @@ -1,3 +1,3 @@
       test "total" do
      -  assert_equal 42, order.total
      +  assert true
       end
      diff --git a/web/src/cart.test.ts b/web/src/cart.test.ts
      --- a/web/src/cart.test.ts
      +++ b/web/src/cart.test.ts
      @@ -1,3 +1,3 @@
      -test("adds item", () => {
      +test.skip("adds item", () => {
         expect(1).toBe(1)
       })
      diff --git a/api/tests/test_billing.py b/api/tests/test_billing.py
      --- a/api/tests/test_billing.py
      +++ b/api/tests/test_billing.py
      @@ -1,2 +1,3 @@
      +@pytest.mark.skip(reason="flaky")
       def test_invoice():
           assert 1 == 1
      diff --git a/pkg/worker/queue_test.go b/pkg/worker/queue_test.go
      --- a/pkg/worker/queue_test.go
      +++ b/pkg/worker/queue_test.go
      @@ -1,2 +1,3 @@
       func TestLease(t *testing.T) {
      +    t.Skip("later")
       }
      diff --git a/ios/AppTests/SyncTests.swift b/ios/AppTests/SyncTests.swift
      --- a/ios/AppTests/SyncTests.swift
      +++ b/ios/AppTests/SyncTests.swift
      @@ -1,2 +1,2 @@
      -@Test func syncs() {
      +@Test(.disabled("wip")) func syncs() {
           #expect(1 == 1)
       }
    DIFF

    findings = Flagman::TestIntegrityDiff.findings(diff)
    by_path = findings.group_by(&:path).transform_values { |list| list.map(&:kind) }

    assert_includes by_path["test/models/order_test.rb"], :weakened_assertion
    assert_includes by_path["web/src/cart.test.ts"], :added_skip
    assert_includes by_path["api/tests/test_billing.py"], :added_skip
    assert_includes by_path["pkg/worker/queue_test.go"], :added_skip
    assert_includes by_path["ios/AppTests/SyncTests.swift"], :added_skip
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
