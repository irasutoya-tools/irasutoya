# frozen_string_literal: true

HTML_BLOCK_TAGS = %w[
  address article aside base basefont blockquote body caption center col colgroup dd details dialog dir div dl dt
  fieldset figcaption figure footer form frame frameset h1 h2 h3 h4 h5 h6 head header hr html iframe legend li link
  main menu menuitem nav noframes ol optgroup option p param search section summary table tbody td tfoot th thead
  title tr track ul
].freeze
HTML_BLOCK_TAG = %r{\A</?(?:#{HTML_BLOCK_TAGS.join('|')})(?=[ \t]|/?>|\z)}i
HTML_ATTRIBUTE = /[ \t]+[A-Za-z_:][A-Za-z0-9_.:-]*(?:[ \t]*=[ \t]*(?:[^ \t"'=<>\x60]+|'[^']*'|"[^"]*"))?/
HTML_TAG_LINE = %r{\A(?:<[A-Za-z][A-Za-z0-9-]*(?:#{HTML_ATTRIBUTE})*[ \t]*/?>|</[A-Za-z][A-Za-z0-9-]*[ \t]*>)[ \t]*\z}
HTML_BLOCK_BLANK_LINE = /\A[ \t]*\r?\n?\z/
THEMATIC_BREAK = /\A {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*\r?\n?\z/
OPENING_FENCE = /\A {0,3}(?:(`{3,})[^`\r\n]*|(~{3,}).*)\r?\n?\z/
QUOTE_PREFIX = /\A(?: {0,3}>[ \t]?)+/

def release_heading_indices(lines)
  closing_fence = nil
  closing_html = nil
  paragraph_start = nil
  list_indent = nil
  list_paragraph = false
  closing_list_fence = nil
  quote_paragraph = false
  closing_quote_block = nil
  lines.each_index.filter_map do |index|
    line = lines[index]
    continuing_quote = quote_paragraph
    quote_paragraph = false
    quote_prefix = line[QUOTE_PREFIX]
    closing_quote_block = nil unless quote_prefix
    blank = HTML_BLOCK_BLANK_LINE.match?(line)
    content = list_indent && list_content(line, list_indent)
    closing_list_fence = nil unless list_indent && (blank || content)
    if closing_fence
      closing_fence = nil if closing_fence.match?(line)
    elsif closing_html
      closing_html = nil if closing_html.match?(line)
    elsif list_indent && blank
      list_paragraph = false
      next
    elsif list_indent && content
      if closing_list_fence
        closing_list_fence = nil if closing_list_fence.match?(content)
      else
        closing_list_fence = fence_end(content)
        list_paragraph = !closing_list_fence && paragraph_line?(content, continuing: list_paragraph)
      end
      next
    elsif (closing_html = html_block_end(line, continuing: continuing_quote || !paragraph_start.nil?))
      closing_html = nil if closing_html.match?(line)
    elsif (closing_fence = fence_end(line))
      # The opening fence starts a new block.
    elsif line.match?(/\A {0,3}##(?:[ \t]|\r?\n?\z)/)
      paragraph_start = nil
      list_indent = nil
      list_paragraph = false
      next index
    elsif paragraph_start && line.match?(/\A {0,3}-+[ \t]*\r?\n?\z/)
      heading_start = paragraph_start
      paragraph_start = nil
      next heading_start
    elsif (item = list_item(line, continuing: continuing_quote || !paragraph_start.nil?))
      paragraph_start = nil
      list_indent, list_paragraph, closing_list_fence = item
      next
    elsif list_paragraph && paragraph_line?(line, continuing: true)
      next
    elsif quote_prefix
      content = line[quote_prefix.length..]
      if closing_quote_block
        closing_quote_block = nil if closing_quote_block.match?(content)
      elsif (closing_quote_block = html_block_end(content, continuing: continuing_quote))
        closing_quote_block = nil if closing_quote_block.match?(content)
      elsif (closing_quote_block = fence_end(content))
        # A quoted fence can continue only on lines with a quote marker.
      else
        quote_paragraph = paragraph_line?(content, continuing: continuing_quote)
      end
    elsif continuing_quote && paragraph_line?(line, continuing: true)
      quote_paragraph = true
    elsif paragraph_line?(line, continuing: !paragraph_start.nil?)
      list_indent = nil
      paragraph_start ||= index
      next
    end
    paragraph_start = nil
    list_indent = nil
    list_paragraph = false
  end
end

def fence_end(line)
  opening = line.match(OPENING_FENCE)
  return unless opening

  markers = opening[1] || opening[2]
  /\A {0,3}#{markers[0]}{#{markers.length},}[ \t]*\r?\n?\z/
end

def html_block_end(line, continuing:)
  opening = line.chomp[/\A {0,3}(<.*)/, 1]
  return unless opening

  return /--!?>/ if opening.start_with?('<!--')
  return /\?>/ if opening.start_with?('<?')
  return /\]\]>/ if opening.start_with?('<![CDATA[')
  return />/ if opening.match?(/\A<![A-Za-z]/)

  tag = opening[/\A<(pre|script|style|textarea)(?=[ \t>]|\z)/i, 1]
  return %r{</#{tag}>}i if tag

  HTML_BLOCK_BLANK_LINE if HTML_BLOCK_TAG.match?(opening) || (!continuing && HTML_TAG_LINE.match?(opening))
end

def paragraph_line?(line, continuing:)
  return false if line.strip.empty? || OPENING_FENCE.match?(line)
  return continuing if line.match?(/\A(?: {4}| {0,3}\t)/)

  !line.match?(/\A {0,3}(?:>|(?:\#{1,6}|[-+*])(?:[ \t]|\r?\n?\z))/) &&
    !line.match?(/\A {0,3}=+[ \t]*\r?\n?\z/) && !THEMATIC_BREAK.match?(line) &&
    !ordered_list_start?(line, continuing: continuing)
end

def list_item(line, continuing:)
  marker = line.match(/\A( {0,3}(?:[-+*]|\d{1,9}[.)]))(?=[ \t]|\r?\n?\z)([ \t]*)(.*)/)
  return if !marker || THEMATIC_BREAK.match?(line)
  return if continuing && marker[3].strip.empty?
  return if continuing && marker[1].match?(/\d/) && !ordered_list_start?(line, continuing: true)

  width = marker[1].length
  padding = column_after(marker[2], width) - width
  return [width + 1, false] if marker[3].strip.empty? || !(1..4).cover?(padding)

  content = marker[3]
  [width + padding, paragraph_line?(content, continuing: false), fence_end(content)]
end

def list_content(line, indent)
  whitespace = line[/\A[ \t]*/]
  width = column_after(whitespace, 0)
  return if width < indent

  (' ' * (width - indent)) + line[whitespace.length..]
end

def column_after(whitespace, column)
  whitespace.each_char.reduce(column) { |width, char| width + (char == "\t" ? 4 - (width % 4) : 1) }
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
