# frozen_string_literal: true

module Flagman
  # Classifies test and gate-ceiling changes in a pull request's unified diff.
  # Pure Ruby, zero runtime dependencies.
  #
  # Supports Ruby (Minitest & RSpec), JavaScript/TypeScript (Jest/Vitest/Playwright),
  # Python (pytest/unittest), Go (`*_test.go`), and Swift (Swift Testing/XCTest).
  #
  # Fails when a diff deletes or moves away a test file, removes a test case,
  # adds a skip/disable marker, trivializes an assertion (`assert true`),
  # weakens a snapshot/ORACLE_* constant, or raises/deletes a configured ceiling
  # file without an explicit PR body acknowledgement:
  #   Test change: <path> — <reason>
  #   Gate change: <path> — <reason>
  class TestIntegrityDiff
    Finding = Data.define(:kind, :path, :detail)

    TEST_FAILING_KINDS = %i[
      deleted_test_file
      removed_test_case
      added_skip
      weakened_assertion
      changed_snapshot
      changed_oracle
    ].freeze
    GATE_FAILING_KINDS = %i[raised_ceiling deleted_ceiling_file].freeze
    FAILING_KINDS = (TEST_FAILING_KINDS + GATE_FAILING_KINDS).freeze

    ACKNOWLEDGEMENT = /^\s*(?:(?:[-*+]|\d+\.)\s+)?(?:\*\*)?Test change:(?:\*\*)?\s*`?([^\s`]+)`?\s*[—–-]+\s*(\S.*?)\s*$/
    GATE_ACKNOWLEDGEMENT = /^\s*(?:(?:[-*+]|\d+\.)\s+)?(?:\*\*)?Gate change:(?:\*\*)?\s*`?([^\s`]+)`?\s*[—–-]+\s*(\S.*?)\s*$/

    ORACLE_ASSIGNMENT = /\A\s*(ORACLE_[A-Z0-9_]*)\s*=/
    SNAPSHOT_OPENER = /\b(?:assert_equal|assert_projection_text)\b\s*\(?\s*<<[~-]?["']?(\w+)["']?/
    HEREDOC_OPENER = /<<[~-]?(["']?)([A-Z_][A-Z0-9_]*)\1/
    DIFF_HEADER = %r{\Adiff --git (?:"a/(.+)" "b/(.+)"|a/(.+) b/(.+))\z}
    RUBY_SCOPE = /\A(\s*)(?:class|module)\s+([A-Z][\w:]*)/
    RUBY_END = /\A(\s*)end\b/
    SWIFT_TEST_ATTR_ONLY = /\A\s*@Test\b/
    SWIFT_ATTR_LINE = /\A\s*@[A-Za-z_]\w*/
    SWIFT_FUNC = /\A\s*(?:(?:public|internal|private|fileprivate|open)\s+)?func\s+(\w+)\s*\(/

    LANGUAGES = {
      ruby: {
        file_pattern: %r{\A(?:test/.+_test\.rb|spec/.+_spec\.rb)\z},
        helper_pattern: %r{\A(?:test|spec)/.+\.rb\z},
        test_case: /\A\s*(?:(?:test|it|specify)\s*\(?\s*(["'])(.+)\1|def\s+(test_\w+))/,
        skip: /(?:\A|\bdo)\s*(?:skip|pending)(?:\s+(?!=)|\(|;|\z)|\A\s*(?:xit|xspecify|xdescribe|xcontext)\b/,
        assertion: /\A\s*(?:assert|refute)\w*(?:\s|\()|\bexpect\s*\(/,
        weak_assertion: /\A\s*(?:assert(?:\s*\(\s*true(?:\s*,.*)?\)|\s+true(?:\s*,.*)?)|refute(?:\s*\(\s*false(?:\s*,.*)?\)|\s+false(?:\s*,.*)?))\s*(?:#.*)?\z/
      },
      js: {
        file_pattern: %r{(?:^|/)(?:[^/]+\.(?:test|spec)\.[cm]?[jt]sx?|__tests__/.+\.[cm]?[jt]sx?)\z},
        helper_pattern: nil,
        test_case: /\A\s*(?:test|it)\s*\(\s*(["'`])(.+?)\1/,
        skip: /\b(?:test|it|describe)\.(?:skip|fixme|todo)\s*\(|\A\s*(?:xit|xtest|xdescribe)\s*\(/,
        assertion: /\b(?:expect|assert)\s*[.(]/,
        weak_assertion: /\bexpect\s*\(\s*true\s*\)\s*\.to(?:Be|Equal)\s*\(\s*true\s*\)/
      },
      python: {
        file_pattern: %r{(?:^|/)(?:test_[^/]+|[^/]+_test)\.py\z},
        helper_pattern: nil,
        test_case: /\A\s*(?:async\s+)?def\s+(test_\w+)\s*\(/,
        skip: /@(?:pytest\.mark\.skip|pytest\.mark\.xfail|unittest\.skip)\b|\bpytest\.skip\s*\(/,
        assertion: /\A\s*assert\b|\bself\.assert\w+\s*\(/,
        weak_assertion: /\A\s*assert\s+True\s*(?:#.*)?\z/
      },
      go: {
        file_pattern: %r{_test\.go\z},
        helper_pattern: nil,
        test_case: /\A\s*func\s+(Test\w+)\s*\(/,
        skip: /\bt\.(?:Skip|Skipf|SkipNow)\s*\(/,
        assertion: /\b(?:t\.(?:Error|Errorf|Fatal|Fatalf|Fail|FailNow)|require\.|assert\.)/,
        weak_assertion: /\A\s*_\s*=\s*true\s*\z/
      },
      swift: {
        file_pattern: %r{(?:Tests?|Spec)\.swift\z},
        helper_pattern: nil,
        test_case: /\A\s*(?:(?:public|internal|private|fileprivate|open)\s+)?(?:func\s+(test\w+)\s*\(|@Test\b[^\n]*?\bfunc\s+(\w+)\s*\()/,
        skip: /\bXCTSkip\s*\(|\.\s*disabled\s*\(/,
        assertion: /(?:(?<![\w#])(?:#expect|#require)|\bXCTAssert\w*)\s*\(/,
        weak_assertion: /(?:(?<![\w#])#expect|\bXCTAssert(?:True)?)\s*\(\s*true(?:\s*,[^)]*)?\s*\)/
      }
    }.freeze

    SUPPORTED_LANGUAGES = ([ :auto ] + LANGUAGES.keys).freeze

    def self.findings(diff_text, ceiling_files: [], language: :auto)
      new(diff_text.to_s, ceiling_files:, language:).findings
    end

    def self.unacknowledged(findings, pr_body)
      clean_body = pr_body.to_s.gsub(/<!--.*?-->/m, "")
      test_acknowledged = clean_body.scan(ACKNOWLEDGEMENT).map { |m| m.first.delete_prefix("./") }
      gate_acknowledged = clean_body.scan(GATE_ACKNOWLEDGEMENT).map { |m| m.first.delete_prefix("./") }

      findings.select do |finding|
        if TEST_FAILING_KINDS.include?(finding.kind)
          !test_acknowledged.include?(finding.path)
        elsif GATE_FAILING_KINDS.include?(finding.kind)
          !gate_acknowledged.include?(finding.path)
        else
          false
        end
      end
    end

    def self.report(findings, pr_body)
      return [ "Test integrity: no test changes need a reason.", 0 ] if findings.empty?

      open = unacknowledged(findings, pr_body)
      lines = [ "Test integrity: #{findings.size} finding(s)." ]
      findings.each do |finding|
        status = if !FAILING_KINDS.include?(finding.kind) then "report only"
        elsif open.include?(finding) then "UNACKNOWLEDGED"
        else "acknowledged"
        end
        lines << "  #{finding.kind} #{finding.path}: #{finding.detail} (#{status})"
      end
      if open.any? { |finding| TEST_FAILING_KINDS.include?(finding.kind) }
        lines << "A test or ORACLE_* constant was deleted, skipped, or weakened without a named reason."
        lines << "Add one line per path in the PR body: Test change: <path> — <reason>"
      end
      if open.any? { |finding| GATE_FAILING_KINDS.include?(finding.kind) }
        lines << "A gate ceiling file was raised or deleted without an explicit owner-approved reason."
        lines << "Add one line per path in the PR body: Gate change: <path> — <reason>"
      end
      [ lines.join("\n"), open.any? ? 1 : 0 ]
    end

    def initialize(diff_text, ceiling_files: [], language: :auto)
      @diff_text = diff_text
      @ceiling_files = Array(ceiling_files).map { |p| p.to_s.delete_prefix("./") }
      @language = language.to_sym
      unless SUPPORTED_LANGUAGES.include?(@language)
        raise ArgumentError, "unsupported language #{@language.inspect} (expected one of #{SUPPORTED_LANGUAGES.join(', ')})"
      end
    end

    def findings
      sections.flat_map { |section| section_findings(section) }
    end

    private

    Section = Struct.new(:old_path, :new_path, :deleted, :lines)

    def sections
      sections = []
      @diff_text.each_line(chomp: true) do |line|
        if (match = line.match(DIFF_HEADER))
          sections << Section.new(match[1] || match[3], match[2] || match[4], false, [])
        elsif sections.any?
          section = sections.last
          section.deleted = true if line.start_with?("deleted file mode")
          section.lines << line
        end
      end
      sections
    end

    def active_languages
      @language == :auto ? LANGUAGES : { @language => LANGUAGES.fetch(@language) }
    end

    def detect_test_language(path)
      return nil if path.to_s.empty?

      active_languages.each do |name, rules|
        return [ name, rules, :test ] if path.match?(rules[:file_pattern])
      end
      active_languages.each do |name, rules|
        return [ name, rules, :helper ] if rules[:helper_pattern] && path.match?(rules[:helper_pattern])
      end
      nil
    end

    def section_findings(section)
      path = section.deleted ? section.old_path : section.new_path

      if @ceiling_files.include?(section.old_path) || @ceiling_files.include?(section.new_path)
        if section.deleted || (@ceiling_files.include?(section.old_path) && !@ceiling_files.include?(section.new_path))
          return [ Finding.new(:deleted_ceiling_file, section.old_path, "guarded ceiling file deleted or moved") ]
        end
        return ceiling_findings(path, section.lines)
      end

      old_match = detect_test_language(section.old_path)
      new_match = section.deleted ? nil : detect_test_language(section.new_path)

      if old_match && old_match[2] == :test
        if section.deleted || !(new_match && new_match[2] == :test)
          return [ Finding.new(:deleted_test_file, section.old_path, "file deleted or moved out of test discovery") ]
        end
      end

      return [] unless new_match

      lang_name, rules, _kind = new_match
      content_findings(path, section.lines, lang_name, rules)
    end

    def content_findings(path, lines, lang_name, rules)
      findings = []
      removed_cases = []
      added_cases = []
      net_assertions = 0
      old_doc = nil
      new_doc = nil
      old_pending_oracle = false
      new_pending_oracle = false
      old_scope = []
      new_scope = []
      old_pending_swift_test = false
      new_pending_swift_test = false
      in_hunk = false

      lines.each do |line|
        if line.start_with?("@@")
          in_hunk = true
          old_doc = new_doc = nil
          old_pending_oracle = new_pending_oracle = false
          old_pending_swift_test = new_pending_swift_test = false
          next
        end
        next unless in_hunk

        body = line[1..].to_s
        if line.start_with?("+")
          new_scope = update_scope(new_scope, body, lang_name)
          if lang_name == :ruby && old_doc&.last == :oracle && body.strip != old_doc.first
            findings << Finding.new(:changed_oracle, path, "added inside ORACLE heredoc #{old_doc.first}: #{body.strip}")
          end
          unless new_doc
            findings << Finding.new(:added_skip, path, body.strip) if body.match?(rules[:skip])
            findings << Finding.new(:weakened_assertion, path, body.strip) if rules[:weak_assertion] && body.match?(rules[:weak_assertion])
            name, new_pending_swift_test = extract_test_name(body, rules, lang_name, new_scope, new_pending_swift_test)
            added_cases << name if name
            net_assertions -= 1 if body.match?(rules[:assertion])
          end
          new_doc, new_pending_oracle = heredoc_step(new_doc, body, new_pending_oracle) if lang_name == :ruby
        elsif line.start_with?("-")
          old_scope = update_scope(old_scope, body, lang_name)
          if lang_name == :ruby && old_doc
            if old_doc.last == :snapshot && body.strip != old_doc.first
              findings << Finding.new(:changed_snapshot, path, "removed inside heredoc #{old_doc.first}: #{body.strip}")
            elsif old_doc.last == :oracle && body.strip != old_doc.first
              findings << Finding.new(:changed_oracle, path, "changed inside ORACLE heredoc #{old_doc.first}: #{body.strip}")
            end
          else
            if lang_name == :ruby && (oracle = body.match(ORACLE_ASSIGNMENT))
              findings << Finding.new(:changed_oracle, path, "#{oracle[1]} modified: #{body.strip}")
            end
            name, old_pending_swift_test = extract_test_name(body, rules, lang_name, old_scope, old_pending_swift_test)
            removed_cases << name if name
            net_assertions += 1 if body.match?(rules[:assertion])
          end
          old_doc, old_pending_oracle = heredoc_step(old_doc, body, old_pending_oracle) if lang_name == :ruby
        else
          old_scope = update_scope(old_scope, body, lang_name)
          new_scope = update_scope(new_scope, body, lang_name)
          if lang_name == :ruby && !old_doc && !new_doc && scope_name(old_scope) != scope_name(new_scope)
            raw = match_test_name(body, rules)
            if raw
              removed_cases << qualify_ruby_name(old_scope, raw)
              added_cases << qualify_ruby_name(new_scope, raw)
            end
          end
          if lang_name == :swift
            old_name, old_pending_swift_test = extract_test_name(body, rules, lang_name, old_scope, old_pending_swift_test)
            new_name, new_pending_swift_test = extract_test_name(body, rules, lang_name, new_scope, new_pending_swift_test)
            removed_cases << old_name if old_name && new_name.nil?
            added_cases << new_name if new_name && old_name.nil?
          end
          if lang_name == :ruby
            old_doc, old_pending_oracle = heredoc_step(old_doc, body, old_pending_oracle)
            new_doc, new_pending_oracle = heredoc_step(new_doc, body, new_pending_oracle)
          end
        end
      end

      (removed_cases.uniq - added_cases).each do |name|
        findings << Finding.new(:removed_test_case, path, name)
      end

      findings << Finding.new(:removed_assertions, path, "net #{net_assertions} assertion(s) removed") if net_assertions.positive?
      findings
    end

    def update_scope(stack, body, lang_name)
      return stack unless lang_name == :ruby

      if (m = body.match(RUBY_SCOPE))
        indent = m[1].length
        next_stack = stack.reject { |entry_indent, _| entry_indent >= indent }
        next_stack + [ [ indent, m[2] ] ]
      elsif (m = body.match(RUBY_END))
        indent = m[1].length
        stack.reject { |entry_indent, _| entry_indent >= indent }
      else
        stack
      end
    end

    def scope_name(stack)
      return nil if stack.empty?

      stack.map(&:last).join("::")
    end

    def qualify_ruby_name(stack, raw)
      prefix = scope_name(stack)
      prefix ? "#{prefix}##{raw}" : raw
    end

    def swift_attr_line?(body)
      body.match?(SWIFT_TEST_ATTR_ONLY) && !body.include?("func ")
    end

    def extract_test_name(body, rules, lang_name, scope, pending_swift_test)
      if lang_name == :swift
        return [ nil, true ] if swift_attr_line?(body)
        if pending_swift_test
          return [ nil, true ] if body.strip.empty? || body.match?(SWIFT_ATTR_LINE)
          if (m = body.match(SWIFT_FUNC))
            return [ m[1], false ]
          end
        end
        raw = match_test_name(body, rules)
        return [ raw, false ]
      end

      raw = match_test_name(body, rules)
      return [ nil, false ] unless raw

      qualified = lang_name == :ruby ? qualify_ruby_name(scope, raw) : raw
      [ qualified, false ]
    end

    def match_test_name(body, rules)
      match = body.match(rules[:test_case])
      return nil unless match

      match.captures.compact.last
    end

    def heredoc_step(doc, body, pending_oracle)
      return [ body.strip == doc.first ? nil : doc, false ] if doc

      is_oracle_line = body.match?(ORACLE_ASSIGNMENT)
      if (snapshot = body[SNAPSHOT_OPENER, 1])
        [ [ snapshot, :snapshot ], false ]
      elsif (other = body[HEREDOC_OPENER, 2])
        [ [ other, (is_oracle_line || pending_oracle) ? :oracle : :other ], false ]
      elsif is_oracle_line && body.rstrip.end_with?("=")
        [ nil, true ]
      else
        [ nil, false ]
      end
    end

    def ceiling_findings(path, lines)
      old_lines = []
      new_lines = []
      in_hunk = false

      lines.each do |line|
        if line.start_with?("@@")
          in_hunk = true
          next
        end
        next unless in_hunk

        body = line[1..].to_s
        if line.start_with?("+")
          new_lines << body
        elsif line.start_with?("-")
          old_lines << body
        else
          old_lines << body
          new_lines << body
        end
      end

      old_map = extract_ceilings(path, old_lines)
      new_map = extract_ceilings(path, new_lines)

      new_map.filter_map do |key, new_val|
        old_val = old_map[key]
        next unless old_val && new_val > old_val

        Finding.new(:raised_ceiling, path, "#{key} raised #{old_val} -> #{new_val}")
      end
    end

    def extract_ceilings(path, lines)
      return extract_yaml_ceilings(lines) if path.end_with?(".yml", ".yaml")

      hash_map = extract_hash_ceilings(lines)
      rule_map = extract_rule_backlogs(lines)
      hash_map.merge(rule_map)
    end

    def extract_hash_ceilings(lines)
      map = {}
      lines.each do |line|
        next if line.lstrip.start_with?("#")

        if (match = line.match(/["']([^"']+)["']\s*=>\s*(\d+)\b/))
          map[match[1]] = match[2].to_i
        end
      end
      map
    end

    def extract_rule_backlogs(lines)
      map = {}
      current_rule = "backlog"
      lines.each do |line|
        next if line.lstrip.start_with?("#")

        if (name_match = line.match(/\bname:\s*["']([^"']+)["']/))
          current_rule = name_match[1]
        end
        if (backlog_match = line.match(/\bbacklog:\s*(\d+)\b/))
          map[current_rule] = backlog_match[1].to_i
        end
      end
      map
    end

    def extract_yaml_ceilings(lines)
      map = {}
      current_section = nil
      lines.each do |line|
        next if line.lstrip.start_with?("#")

        if (section = line.match(/\A([a-zA-Z0-9_-]+):\s*\z/))
          current_section = section[1]
        elsif (flat = line.match(/\A([a-zA-Z0-9_-]+):\s*(\d+)\b/))
          current_section = nil
          map[flat[1]] = flat[2].to_i
        elsif (metric = line.match(/\A\s+([a-zA-Z0-9_-]+):\s*(\d+)\b/))
          key = current_section ? "#{current_section}.#{metric[1]}" : metric[1]
          map[key] = metric[2].to_i
        end
      end
      map
    end
  end
end
