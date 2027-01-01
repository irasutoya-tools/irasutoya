# frozen_string_literal: true

require 'cgi'
require 'date'
require_relative 'release_version'

HTML_BLOCK_TAGS = %w[
  address article aside base basefont blockquote body caption center col colgroup dd details dialog dir div dl dt
  fieldset figcaption figure footer form frame frameset h1 h2 h3 h4 h5 h6 head header hr html iframe legend li link
  main menu menuitem nav noframes ol optgroup option p param search section source summary table tbody td tfoot th
  thead title tr track ul
].freeze
HTML_BLOCK_TAG = %r{\A</?(?:#{HTML_BLOCK_TAGS.join('|')})(?=[ \t]|/?>|\z)}i
HTML_ATTRIBUTE = /
  [ \t\r\n]+[A-Za-z_:][A-Za-z0-9_.:-]*
  (?:[ \t\r\n]*=[ \t\r\n]*(?:[^ \t\r\n"'=<>\x60]+|'[^']*'|"[^"]*"))?
/x
HTML_TAG = %r{<([A-Za-z][A-Za-z0-9-]*)(?:#{HTML_ATTRIBUTE})*[ \t\r\n]*/?>|</[A-Za-z][A-Za-z0-9-]*[ \t\r\n]*>}
HTML_TAG_LINE = /\A(?:#{HTML_TAG})[ \t]*\z/
HTML_CONTAINER_MARKUP = /<!--(?:.*?-->|.*\z)|#{HTML_TAG}/m
HTML_WHITESPACE_ENTITY = /
  &(?:emsp13|emsp14|emsp|ensp|hairsp|MediumSpace|nbsp|NewLine|NonBreakingSpace|
      numsp|puncsp|Tab|ThickSpace|thinsp|ThinSpace|VeryThinSpace);
/x
HTML_RENDERED_ELEMENTS = %w[audio br canvas embed hr iframe img input meter progress select svg video wbr].freeze
HTML_PRE_END = %r{</pre>}i
HTML_BLOCK_BLANK_LINE = /\A[ \t]*\r?\n?\z/
EMPHASIZED_COMMENTS = /(\*{1,3}|_{1,3}|~~)(?><!--.*?-->)(?:[[:space:]]*(?><!--.*?-->))*\1/m
THEMATIC_BREAK = /\A {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*\r?\n?\z/
EMPTY_ATX_HEADING = /
  \A[ ]{0,3}\#{1,6}(?=[ \t]|\r?\n?\z)
  (?:[ \t]*(?><!--.*?-->))*
  (?:[ \t]+\#+)?[ \t]*\r?\n?\z
/x
SETEXT_LEVEL_TWO_UNDERLINE = /\A {0,3}-+[ \t]*\r?\n?\z/
CODE_INDENT = /\A(?: {4}| {0,3}\t)/
OPENING_FENCE = /\A {0,3}(?:(`{3,})[^`\r\n]*|(~{3,}).*)\r?\n?\z/
QUOTE_MARKER = / {0,3}>[ \t]?/
QUOTE_PREFIX = /\A(?:#{QUOTE_MARKER})+/
REFERENCE_BACKSLASH = /\\(?:[[:punct:]]|(?![[:punct:]]))/
REFERENCE_DESTINATION_CHAR = /#{REFERENCE_BACKSLASH}|[^()\\\x00-\x20\x7f]/
LINK_DESTINATION_AND_TITLE = /
  (?:<(?:#{REFERENCE_BACKSLASH}|[^<>\\\r\n])*>|
     (?!<)(?:#{REFERENCE_DESTINATION_CHAR}|(?<balanced>\((?:#{REFERENCE_DESTINATION_CHAR}|\g<balanced>)*\)))+)
  (?:(?:[ \t]+|[ \t]*\r?\n[ \t]*)
     (?:"(?:#{REFERENCE_BACKSLASH}|[^"\\])*"|
        '(?:#{REFERENCE_BACKSLASH}|[^'\\])*'|
        \((?:#{REFERENCE_BACKSLASH}|[^()\\])*\)))?
/x
EMPTY_INLINE_LINK = /\[[ \t\r\n]*\]\([ \t\r\n]*(?:#{LINK_DESTINATION_AND_TITLE}[ \t\r\n]*)?\)/
LINK_REFERENCE_DEFINITION = /
  \G[ ]{0,3}\[(?![ \t\r\n]*\])(?:#{REFERENCE_BACKSLASH}|[^\[\]\\]){1,999}\]:
  [ \t]*(?:\r?\n[ \t]*)?
  #{LINK_DESTINATION_AND_TITLE}
  [ \t]*(?:\r?\n|\z)
/x

MarkdownLine = Struct.new(:text, :kind, :starts_block, :quote_depth)

def parse_release_markdown(lines)
  parsed_lines = lines.map { |line| MarkdownLine.new(line, nil, false, 0) }
  headings = release_heading_indices(lines, parsed_lines)
  [headings, parsed_lines]
end

def release_heading_indices(lines, parsed_lines)
  closing_fence = nil
  closing_html = nil
  paragraph_start = nil
  table = false
  list_indent = nil
  list_paragraph = false
  closing_list_block = nil
  closing_list_quote_block = nil
  nested_list = nil
  quote_paragraph = false
  closing_quote_block = nil
  closing_nested_quote_block = nil
  quoted_list = nil
  quote_depth = 0
  lines.each_index.filter_map do |index|
    line = lines[index]
    parsed_line = parsed_lines[index]
    mark_line = lambda do |kind, text: nil, starts_block: false, added_quote_depth: 0|
      parsed_line.kind = kind
      parsed_line.text = text if text
      parsed_line.starts_block ||= starts_block
      parsed_line.quote_depth += added_quote_depth
    end
    continuing_table = table
    table = false
    continuing_quote = quote_paragraph
    quote_paragraph = false
    quote_prefix = line[QUOTE_PREFIX]
    depth = quote_prefix ? quote_prefix.count('>') : 0
    if closing_quote_block && depth > quote_depth
      # Extra quote markers are part of the open block's content.
      quote_prefix = quote_prefix.scan(QUOTE_MARKER).first(quote_depth).join
      depth = quote_depth
    end
    if depth != quote_depth
      closing_quote_block = closing_nested_quote_block = quoted_list = nil
      continuing_quote = false if quote_prefix
    end
    quote_depth = depth
    blank = HTML_BLOCK_BLANK_LINE.match?(line)
    content = list_indent && !blank && list_content(line, list_indent)
    closing_list_block = nil unless list_indent && (blank || content)
    continuing_list = list_indent && (content || (blank && !list_paragraph.nil?))
    if closing_fence
      closing_fence = remaining_fence(closing_fence, line, &mark_line)
    elsif closing_html || (!continuing_list &&
          (closing_html = html_block_end(line, continuing: continuing_quote || !paragraph_start.nil?)))
      closing_html = remaining_html_block(closing_html, line, &mark_line)
    elsif continuing_list
      list_paragraph, closing_list_block, closing_list_quote_block, nested_list = list_block_state(
        content || line, closing_list_block, closing_list_quote_block, nested_list,
        continuing: list_paragraph, &mark_line
      )
      next
    elsif (closing_fence = fence_markers(line))
      mark_line.call(:fence_delimiter)
    elsif continuing_table && paragraph_line?(line, continuing: false)
      table = true
      next
    elsif line.match?(/\A {0,3}##(?:[ \t]|\r?\n?\z)/)
      paragraph_start = nil
      list_indent = nil
      list_paragraph = false
      next index
    elsif EMPTY_ATX_HEADING.match?(line)
      mark_line.call(:empty_heading)
    elsif paragraph_start && SETEXT_LEVEL_TWO_UNDERLINE.match?(line)
      heading_start = setext_heading_start(lines, paragraph_start, index)
      if heading_start
        paragraph_start = nil
        next heading_start
      end
      if (item = list_item(line, continuing: false, &mark_line))
        paragraph_start = nil
        list_indent, list_paragraph, closing_list_block, closing_list_quote_block, nested_list = item
        next
      end
    elsif paragraph_start && table_delimiter?(lines[index - 1], line)
      table = true
    elsif (item = list_item(line, continuing: continuing_quote || !paragraph_start.nil?, &mark_line))
      paragraph_start = nil
      list_indent, list_paragraph, closing_list_block, closing_list_quote_block, nested_list = item
      next
    elsif list_paragraph && paragraph_line?(line, continuing: true)
      next
    elsif quote_prefix
      parsed_line.quote_depth = depth
      quote_paragraph, closing_quote_block, closing_nested_quote_block, quoted_list = list_block_state(
        line[quote_prefix.length..], closing_quote_block, closing_nested_quote_block, quoted_list,
        continuing: continuing_quote, &mark_line
      )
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

def table_delimiter?(header, delimiter)
  return unless paragraph_line?(delimiter, continuing: false)

  cells = table_cells(delimiter)
  !cells.empty? && cells.all? { |cell| cell.strip.match?(/\A:?-+:?\z/) } &&
    cells.length == table_cells(header).length
end

def table_cells(line)
  row = line.strip.delete_prefix('|').sub(/(?<!\\)\|\z/, '')
  row.split(/(?<!\\)\|/, -1)
end

def setext_heading_start(lines, paragraph_start, underline)
  paragraph = lines[paragraph_start...underline].join
  offset = 0
  while (definition = LINK_REFERENCE_DEFINITION.match(paragraph, offset))
    offset = definition.end(0)
  end
  return if offset == paragraph.length

  paragraph_start + paragraph[0...offset].count("\n")
end

def fence_markers(line)
  opening = line.match(OPENING_FENCE)
  opening && (opening[1] || opening[2])
end

def remaining_fence(markers, line)
  if /\A {0,3}#{markers[0]}{#{markers.length},}[ \t]*\r?\n?\z/.match?(line)
    yield :fence_delimiter
    return
  end

  yield(line.match?(/[^[:space:]]/) ? :code_content : :fence_blank)
  markers
end

def html_block_end(line, continuing:)
  opening = line.chomp[/\A {0,3}(<.*)/, 1]
  return unless opening

  return :html_comment if opening.start_with?('<!--')
  return /\?>/ if opening.start_with?('<?')
  return /\]\]>/ if opening.start_with?('<![CDATA[')
  return />/ if opening.match?(/\A<![A-Za-z]/)

  tag = opening[/\A<(pre|script|style|textarea)(?=[ \t>]|\z)/i, 1]
  return HTML_PRE_END if tag&.casecmp?('pre')
  return %r{</#{tag}>}i if tag

  HTML_BLOCK_BLANK_LINE if HTML_BLOCK_TAG.match?(opening) || (!continuing && HTML_TAG_LINE.match?(opening))
end

def html_container?(terminator)
  terminator == HTML_BLOCK_BLANK_LINE || terminator == HTML_PRE_END
end

def remaining_html_block(terminator, line)
  if html_container?(terminator)
    finished = terminator.match?(line)
    yield :html_container unless finished && terminator == HTML_BLOCK_BLANK_LINE
    return finished ? nil : terminator
  end

  return terminator.match?(line) ? nil : terminator unless terminator == :html_comment

  closing = line.index('-->')
  while closing
    offset = line.match(/\G[ \t\r\n\v\f\0]*/, closing + 3).end(0)
    break if offset == line.length
    return unless line[offset, 4] == '<!--'

    closing = line.index('-->', offset + 4)
  end

  yield :html_comment
  :html_comment unless closing
end

def paragraph_line?(line, continuing:)
  return false if line.strip.empty? || OPENING_FENCE.match?(line)
  return continuing if line.match?(CODE_INDENT)
  return false if continuing && line.match?(/\A {0,3}=+[ \t]*\r?\n?\z/)

  !line.match?(/\A {0,3}(?:>|\#{1,6}(?:[ \t]|\r?\n?\z))/) &&
    !THEMATIC_BREAK.match?(line) &&
    !list_marker(line, continuing: continuing)
end

def list_item(line, continuing:, &mark_line)
  marker = list_marker(line, continuing: continuing)
  return if !marker || THEMATIC_BREAK.match?(line)

  width = marker[:prefix].length
  padding = column_after(marker[:padding], width) - width
  content = line[marker.begin(:content)..]
  # A nil paragraph marks an empty item whose first content cannot follow a blank line.
  if content.strip.empty?
    mark_line.call(:empty_item, text: content, starts_block: true)
    return [width + 1, nil]
  end
  unless (1..4).cover?(padding)
    mark_line.call(:code_content, text: content, starts_block: true)
    return [width + 1, false]
  end

  [width + padding, *list_block_state(content, nil, nil, nil, continuing: false, &mark_line)]
end

def list_block_state(content, closing_block, closing_quote_block, nested_list, continuing:, &mark_line)
  if nested_list && (item = continue_nested_list(content, nested_list, &mark_line))
    return [!!item[1], nil, nil, item]
  end

  continuing &&= nested_list.nil?
  quote_prefix = content[QUOTE_PREFIX] unless closing_block
  unless quote_prefix
    item = list_item(content, continuing: continuing, &mark_line) unless closing_block
    return [!!item[1], nil, nil, item] if item

    return block_state(content, closing_block, continuing: continuing, &mark_line)
  end

  list_quote_block_state(content, quote_prefix, closing_quote_block, continuing: continuing, &mark_line)
end

def list_quote_block_state(content, quote_prefix, quoted_block, continuing:, &mark_line)
  depth = quote_prefix.count('>')
  block_depth, state = quoted_block
  closing_block, closing_quote_block, nested_list = state if block_depth && depth >= block_depth
  if closing_block && depth > block_depth
    quote_prefix = quote_prefix.scan(QUOTE_MARKER).first(block_depth).join
    depth = block_depth
  end

  mark_line.call(nil, added_quote_depth: depth)
  paragraph, *state = list_block_state(content[quote_prefix.length..], closing_block, closing_quote_block, nested_list,
                                       continuing: continuing && depth == block_depth, &mark_line)
  [paragraph, nil, [depth, state]]
end

def continue_nested_list(line, item, &mark_line)
  indent, paragraph, closing_block, closing_quote_block, nested_list = item
  blank = HTML_BLOCK_BLANK_LINE.match?(line)
  return if blank && paragraph.nil?

  content = blank ? line : list_content(line, indent)
  if content
    state = list_block_state(content, closing_block, closing_quote_block, nested_list,
                             continuing: paragraph, &mark_line)
    return [indent, *state]
  end

  item if paragraph && paragraph_line?(line, continuing: true) && !html_block_end(line, continuing: true)
end

def block_state(content, closing_block, continuing:, &mark_line)
  mark_line.call(nil, text: content, starts_block: !continuing && !html_container?(closing_block))
  return [false, remaining_fence(closing_block, content, &mark_line)] if closing_block.is_a?(String)

  closing_block ||= html_block_end(content, continuing: continuing)
  return [false, remaining_html_block(closing_block, content, &mark_line)] if closing_block
  return [false, nil] if continuing && SETEXT_LEVEL_TWO_UNDERLINE.match?(content)

  mark_line.call(:empty_heading) if EMPTY_ATX_HEADING.match?(content)
  closing_fence = fence_markers(content)
  mark_line.call(:fence_delimiter) if closing_fence
  [!closing_fence && paragraph_line?(content, continuing: continuing), closing_fence]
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

def list_marker(line, continuing:)
  marker = line.match(
    /\A(?<prefix> {0,3}(?:[-+*]|(?<number>\d{1,9})[.)]))(?=[ \t]|\r?\n?\z)(?<padding>[ \t]*)(?<content>.*)/
  )
  return marker unless marker && continuing
  return if marker[:content].strip.empty? || (marker[:number] && marker[:number].to_i != 1)

  marker
end

def release_notes?(parsed_lines)
  # Container markers have already been consumed by the block parser.
  blocks = parsed_lines.slice_when do |left, right|
    right.starts_block || left.quote_depth != right.quote_depth ||
      (left.kind != :html_container && HTML_BLOCK_BLANK_LINE.match?(left.text)) ||
      (left.kind == :html_container) != (right.kind == :html_container)
  end
  blocks.any? { |block| release_notes_in_block?(block) }
end

def release_notes_in_block?(block)
  markdown = block.map(&:text).join
  return visible_html?(markdown) if block.first.kind == :html_container

  offset = definition_end = 0
  content = block.filter_map do |line|
    line_start = offset
    offset += line.text.length
    return true if line.kind == :code_content
    next if line.kind
    next if line_start < definition_end || !line.text.match?(/[^[:space:]]/) || THEMATIC_BREAK.match?(line.text)

    definition = LINK_REFERENCE_DEFINITION.match(markdown, line_start)
    definition_end = definition.end(0) if definition
    line.text unless definition
  end.join
  content.match?(CODE_INDENT) || visible_html?(content.gsub(EMPHASIZED_COMMENTS, '').gsub(EMPTY_INLINE_LINK, ''))
end

def visible_html?(html)
  content = html.gsub(HTML_CONTAINER_MARKUP) do |markup|
    tag = Regexp.last_match(1)
    tag && HTML_RENDERED_ELEMENTS.include?(tag.downcase) ? markup : ''
  end
  CGI.unescapeHTML(content.gsub(HTML_WHITESPACE_ENTITY, ' ')).match?(/[^[:space:]]/)
end

version = Gem::Specification.load('irasutoya.gemspec').version.to_s
unless ReleaseVersion.stable?(version)
  abort "Gemspec version #{version.inspect} must be a stable MAJOR.MINOR.PATCH version."
end

heading = /^## \[#{Regexp.escape(version)}\] - (\d{4}-\d{2}-\d{2})\s*$/
lines = File.readlines('CHANGELOG.md')
heading_indices, parsed_lines = parse_release_markdown(lines)
matching_indices = heading_indices.select { |index| heading.match?(lines[index]) }
if matching_indices.length > 1
  line_numbers = matching_indices.map { |index| index + 1 }.join(', ')
  abort "CHANGELOG.md contains multiple release headings for #{version} on lines #{line_numbers}."
end

start = matching_indices.first
abort "CHANGELOG.md must contain release notes for #{version}." unless start

date = heading.match(lines[start])[1]
unless Date.valid_date?(*date.split('-').map(&:to_i), Date::GREGORIAN)
  abort "CHANGELOG.md contains an invalid release date #{date} for #{version}."
end

finish = heading_indices[heading_indices.index(start) + 1] || lines.length
note_indices = (start + 1)...finish
has_notes = release_notes?(parsed_lines[note_indices])
abort "CHANGELOG.md must contain release notes for #{version}." unless has_notes

notes = lines[note_indices]
last_note = notes.rindex { |line| !line.strip.empty? }

puts lines[start], notes[0..last_note]
