# frozen_string_literal: true

module Flagman
  # Classifies the test/ and optional gate-ceiling parts of a pull request's
  # unified diff. Plain Ruby, zero Rails boot cost.
  #
  # Fails when a diff deletes or renames away a test file, removes a test case,
  # adds `skip`, weakens a snapshot/ORACLE_* constant, or raises a configured
  # ceiling file without an explicit PR body acknowledgement:
  #   Test change: test/models/x_test.rb — reason
  #   Gate change: path/to/ceiling.yml — owner approved reason
  class TestIntegrityDiff
    Finding = Data.define(:kind, :path, :detail)

    TEST_FAILING_KINDS = %i[deleted_test_file removed_test_case added_skip changed_snapshot changed_oracle].freeze
    GATE_FAILING_KINDS = %i[raised_ceiling].freeze
    FAILING_KINDS = (TEST_FAILING_KINDS + GATE_FAILING_KINDS).freeze

    ACKNOWLEDGEMENT = /^\s*(?:(?:[-*+]|\d+\.)\s+)?(?:\*\*)?Test change:(?:\*\*)?\s*`?([^\s`]+)`?\s*[—–-]+\s*(\S.*?)\s*$/
    GATE_ACKNOWLEDGEMENT = /^\s*(?:(?:[-*+]|\d+\.)\s+)?(?:\*\*)?Gate change:(?:\*\*)?\s*`?([^\s`]+)`?\s*[—–-]+\s*(\S.*?)\s*$/
    TEST_CASE = /\A\s*(?:test\s*\(?\s*(["'])(.+)\1|def\s+(test_\w+))/
    SKIP = /(?:\A|\bdo)\s*skip(?:\s+(?!=)|\(|;|\z)/
    ASSERTION = /\A\s*(?:assert|refute)\w*(?:\s|\()/
    ORACLE_ASSIGNMENT = /\A\s*(ORACLE_[A-Z0-9_]*)\s*=/
    SNAPSHOT_OPENER = /\b(?:assert_equal|assert_projection_text)\b\s*\(?\s*<<[~-]?["']?(\w+)["']?/
    HEREDOC_OPENER = /<<[~-]?(["']?)([A-Z_][A-Z0-9_]*)\1/
    DIFF_HEADER = %r{\Adiff --git (?:"a/(.+)" "b/(.+)"|a/(.+) b/(.+))\z}

    def self.findings(diff_text, ceiling_files: [])
      new(diff_text.to_s, ceiling_files:).findings
    end

    def self.unacknowledged(findings, pr_body)
      clean_body = pr_body.to_s.gsub(/<!--.*?-->/m, "")
      test_acknowledged = clean_body.scan(ACKNOWLEDGEMENT).map(&:first)
      gate_acknowledged = clean_body.scan(GATE_ACKNOWLEDGEMENT).map(&:first)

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
        lines << "A gate ceiling or backlog was raised without an explicit owner-approved reason."
        lines << "Add one line per path in the PR body: Gate change: <path> — <reason>"
      end
      [ lines.join("\n"), open.any? ? 1 : 0 ]
    end

    def initialize(diff_text, ceiling_files: [])
      @diff_text = diff_text
      @ceiling_files = Array(ceiling_files).map(&:to_s)
    end

    def findings
      @removed_cases = []
      @added_cases = []
      findings = sections.flat_map { |section| section_findings(section) }
      @removed_cases.reject { |_, name| @added_cases.include?(name) }.uniq.each do |path, name|
        findings << Finding.new(:removed_test_case, path, name)
      end
      findings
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

    def section_findings(section)
      path = section.deleted ? section.old_path : section.new_path

      if @ceiling_files.include?(path)
        return section.deleted ? [] : ceiling_findings(path, section.lines)
      end

      return [] unless (path.start_with?("test/") && path.end_with?(".rb")) ||
        (section.old_path.to_s.start_with?("test/") && section.old_path.to_s.end_with?("_test.rb"))

      if section.deleted ||
          (section.old_path.to_s.start_with?("test/") && section.old_path.to_s.end_with?("_test.rb") &&
           !(section.new_path.to_s.start_with?("test/") && section.new_path.to_s.end_with?("_test.rb")))
        return section.old_path.to_s.end_with?("_test.rb") ? [ Finding.new(:deleted_test_file, section.old_path, "file deleted or moved out of test discovery") ] : []
      end

      content_findings(path, section.lines)
    end

    def content_findings(path, lines)
      findings = []
      net_assertions = 0
      old_doc = nil
      new_doc = nil
      old_pending_oracle = false
      new_pending_oracle = false
      in_hunk = false

      lines.each do |line|
        if line.start_with?("@@")
          in_hunk = true
          old_doc = new_doc = nil
          old_pending_oracle = new_pending_oracle = false
          next
        end
        next unless in_hunk

        body = line[1..].to_s
        if line.start_with?("+")
          if old_doc&.last == :oracle && body.strip != old_doc.first
            findings << Finding.new(:changed_oracle, path, "added inside ORACLE heredoc #{old_doc.first}: #{body.strip}")
          end
          unless new_doc
            findings << Finding.new(:added_skip, path, body.strip) if body.match?(SKIP)
            @added_cases << test_name(body) if test_name(body)
            net_assertions -= 1 if body.match?(ASSERTION)
          end
          new_doc, new_pending_oracle = heredoc_step(new_doc, body, new_pending_oracle)
        elsif line.start_with?("-")
          if old_doc
            if old_doc.last == :snapshot && body.strip != old_doc.first
              findings << Finding.new(:changed_snapshot, path, "removed inside heredoc #{old_doc.first}: #{body.strip}")
            elsif old_doc.last == :oracle && body.strip != old_doc.first
              findings << Finding.new(:changed_oracle, path, "changed inside ORACLE heredoc #{old_doc.first}: #{body.strip}")
            end
          else
            if (oracle = body.match(ORACLE_ASSIGNMENT))
              findings << Finding.new(:changed_oracle, path, "#{oracle[1]} modified: #{body.strip}")
            end
            @removed_cases << [ path, test_name(body) ] if test_name(body)
            net_assertions += 1 if body.match?(ASSERTION)
          end
          old_doc, old_pending_oracle = heredoc_step(old_doc, body, old_pending_oracle)
        else
          old_doc, old_pending_oracle = heredoc_step(old_doc, body, old_pending_oracle)
          new_doc, new_pending_oracle = heredoc_step(new_doc, body, new_pending_oracle)
        end
      end

      findings << Finding.new(:removed_assertions, path, "net #{net_assertions} assertion(s) removed") if net_assertions.positive?
      findings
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

        if (section = line.match(/\A([a-zA-Z0-9_]+):\s*\z/))
          current_section = section[1]
        elsif (metric = line.match(/\A\s+([a-zA-Z0-9_]+):\s*(\d+)\b/))
          key = current_section ? "#{current_section}.#{metric[1]}" : metric[1]
          map[key] = metric[2].to_i
        end
      end
      map
    end

    def test_name(body)
      match = body.match(TEST_CASE)
      match && (match[2] || match[3])
    end
  end
end
