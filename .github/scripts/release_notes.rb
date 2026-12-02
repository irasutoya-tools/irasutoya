# frozen_string_literal: true

def release_heading_indices(lines)
  closing_fence = nil
  lines.each_index.filter_map do |index|
    line = lines[index]
    if closing_fence
      closing_fence = nil if closing_fence.match?(line)
    elsif (opening_fence = line.match(/\A {0,3}(?:(`{3,})[^`\r\n]*|(~{3,}).*)\r?\n?\z/))
      markers = opening_fence[1] || opening_fence[2]
      closing_fence = /\A {0,3}#{markers[0]}{#{markers.length},}[ \t]*\r?\n?\z/
    elsif line.start_with?('## ')
      next index
    end
    nil
  end
end

version = Gem::Specification.load('irasutoya.gemspec').version.to_s
heading = /^## \[#{Regexp.escape(version)}\] - \d{4}-\d{2}-\d{2}\s*$/
lines = File.readlines('CHANGELOG.md')
start, finish = release_heading_indices(lines).drop_while { |index| !heading.match?(lines[index]) }
notes = start ? lines[(start + 1)...finish] : []
last_note = notes.rindex { |line| !line.strip.empty? }
abort "CHANGELOG.md must contain release notes for #{version}." unless last_note

puts lines[start], notes[0..last_note]
