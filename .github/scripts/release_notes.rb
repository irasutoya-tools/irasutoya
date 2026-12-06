# frozen_string_literal: true

def release_heading_indices(lines)
  closing_fence = nil
  closing_html = nil
  paragraph_start = nil
  lines.each_index.filter_map do |index|
    line = lines[index]
    if closing_fence
      closing_fence = nil if closing_fence.match?(line)
    elsif (closing_html ||= html_block_end(line))
      closing_html = nil if closing_html.match?(line)
    elsif (opening_fence = line.match(/\A {0,3}(?:(`{3,})[^`\r\n]*|(~{3,}).*)\r?\n?\z/))
      markers = opening_fence[1] || opening_fence[2]
      closing_fence = /\A {0,3}#{markers[0]}{#{markers.length},}[ \t]*\r?\n?\z/
    elsif line.match?(/\A {0,3}##(?:[ \t]|\r?\n?\z)/)
      paragraph_start = nil
      next index
    elsif paragraph_start && line.match?(/\A {0,3}-+[ \t]*\r?\n?\z/)
      heading_start = paragraph_start
      paragraph_start = nil
      next heading_start
    elsif paragraph_line?(line, continuing: !paragraph_start.nil?)
      paragraph_start ||= index
      next
    end
    paragraph_start = nil
  end
end

def html_block_end(line)
  return /--!?>/ if line.match?(/\A {0,3}<!--/)

  tag = line[/\A {0,3}<(pre|script|style|textarea)(?=[ \t>]|\r?\n?\z)/i, 1]
  %r{</#{tag}>}i if tag
end

def paragraph_line?(line, continuing:)
  return false if line.strip.empty?
  return continuing if line.match?(/\A(?: {4}| {0,3}\t)/)

  !line.match?(/\A {0,3}(?:>|(?:\#{1,6}|[-+*])(?:[ \t]|\r?\n?\z))/) &&
    !line.match?(/\A {0,3}(?:=+[ \t]*|([-*_])(?:[ \t]*\1){2,}[ \t]*)\r?\n?\z/) &&
    !ordered_list_start?(line, continuing: continuing)
end

def ordered_list_start?(line, continuing:)
  marker = line.match(/\A {0,3}(\d{1,9})[.)](?:[ \t]|\r?\n?\z)/)
  # Only a list starting with 1 can interrupt a paragraph.
  marker && (!continuing || marker[1].to_i == 1)
end

version = Gem::Specification.load('irasutoya.gemspec').version.to_s
heading = /^## \[#{Regexp.escape(version)}\] - \d{4}-\d{2}-\d{2}\s*$/
lines = File.readlines('CHANGELOG.md')
start, finish = release_heading_indices(lines).drop_while { |index| !heading.match?(lines[index]) }
notes = start ? lines[(start + 1)...finish] : []
last_note = notes.rindex { |line| !line.strip.empty? }
abort "CHANGELOG.md must contain release notes for #{version}." unless last_note

puts lines[start], notes[0..last_note]
