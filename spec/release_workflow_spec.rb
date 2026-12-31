# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'tempfile'
require 'tmpdir'
require 'yaml'

RSpec.describe 'Release workflow' do
  let(:project) { File.expand_path('..', __dir__) }
  let(:workflow) { YAML.safe_load_file(File.join(project, '.github/workflows/release.yaml')) }
  let(:ci) { YAML.safe_load_file(File.join(project, '.github/workflows/test.yml')) }
  let(:validation_step) do
    ci.dig('jobs', 'lint', 'steps').find { |step| step['name'] == 'Validate release changelog' }
  end
  let(:notes_step) do
    workflow.dig('jobs', 'push', 'steps').find { |step| step['name'] == 'Write release notes to the job summary' }
  end
  let(:tag_step) do
    workflow.dig('jobs', 'push', 'steps').find { |step| step['name'] == 'Verify release tag' }
  end

  it 'runs on version tag pushes' do
    expect(workflow.fetch('on')).to eq('push' => { 'tags' => ['v*'] })
  end

  it 'accepts the gem version and rejects mismatched or malformed tags before publishing' do
    steps = workflow.dig('jobs', 'push', 'steps')
    publish = steps.find { |step| step['uses']&.start_with?('rubygems/release-gem@') }

    expect(steps.index(tag_step)).to be < steps.index(publish)
    version = Gem::Specification.load(File.join(project, 'irasutoya.gemspec')).version
    expect(run_tag_check(tag_step, "v#{version}")).to be_success
    different_version = "v#{version.segments.first + 1}.0.0"
    ["v#{version}.1", "v#{version}.pre", different_version].each do |tag|
      expect(run_tag_check(tag_step, tag)).not_to be_success
    end
  end

  it 'requires the checked-out lockfile before Bundler can generate one' do
    [ci.dig('jobs', 'lint', 'steps'), workflow.dig('jobs', 'push', 'steps')].each do |steps|
      check = steps.find { |step| step['name'] == 'Require Gemfile.lock before Bundler setup' }
      setup = steps.find { |step| step['uses']&.start_with?('ruby/setup-ruby@') }
      expect(steps.index(check)).to be < steps.index(setup)
      expect(run_step(check, project).last).to be_success
      Dir.mktmpdir do |directory|
        expect(run_step(check, directory).last).not_to be_success
      end
    end
  end

  it 'checks the locked gem version in CI and before publishing' do
    steps = workflow.dig('jobs', 'push', 'steps')
    publish = steps.find { |step| step['uses']&.start_with?('rubygems/release-gem@') }
    check = steps.find { |step| step['name'] == 'Verify locked gem version' }
    expect(steps.index(check)).to be < steps.index(publish)
    expect(ci.dig('jobs', 'lint', 'steps')).to include(check)
    expect(run_step(check, project).last).to be_success

    with_proposed_release('', version: '2.0.5') do |directory|
      File.write(File.join(directory, 'Gemfile'), 'gemspec')
      [[], %w[2.0.4], %w[2.0.5 2.0.6]].each do |versions|
        specs = versions.map { |version| "    irasutoya (#{version})\n" }.join
        File.write(File.join(directory, 'Gemfile.lock'), "PATH\n  remote: .\n  specs:\n#{specs}")
        output, status = run_step(check, directory)
        expect(status).not_to be_success
        expect(output).to include('Gemfile.lock must list irasutoya at version 2.0.5')
      end
    end
  end

  {
    'a registry' => "GEM\n  remote: https://rubygems.org/",
    'another directory' => "PATH\n  remote: vendor/irasutoya"
  }.each do |kind, source|
    it "rejects a matching version from #{kind} even when the repository root also lists it" do
      check = ci.dig('jobs', 'lint', 'steps').find { |step| step['name'] == 'Verify locked gem version' }
      with_proposed_release('') do |directory|
        File.write(File.join(directory, 'Gemfile'), 'gemspec')
        root = "PATH\n  remote: ."
        [[source], [source, root], [root, source]].each do |sources|
          lockfile = sources.map { |entry| "#{entry}\n  specs:\n    irasutoya (2.0.5)\n" }.join("\n")
          File.write(File.join(directory, 'Gemfile.lock'), lockfile)
          output, status = run_step(check, directory)
          expect(status).not_to be_success
          expect(output).to include('from the repository root')
        end
      end
    end
  end

  it 'uses the repository Ruby version and tests it in CI' do
    ruby_version = File.read(File.join(project, '.ruby-version')).strip
    steps = workflow.fetch('jobs').fetch('push').fetch('steps')
    setup = steps.find { |step| step['uses']&.start_with?('ruby/setup-ruby@') }
    tested_versions = ci.dig('jobs', 'test', 'strategy', 'matrix', 'ruby')

    expect(setup.dig('with', 'ruby-version')).to eq('.ruby-version')
    expect(tested_versions).to include(ruby_version)
  end

  it 'writes only the matching changelog section before publishing' do
    steps = workflow.dig('jobs', 'push', 'steps')
    publish = steps.find { |step| step['uses']&.start_with?('rubygems/release-gem@') }
    expect(steps.index(notes_step)).to be < steps.index(publish)

    Tempfile.create do |summary|
      expected_notes = <<~MARKDOWN
        ## [2.0.5] - 2026-12-01

        ```markdown
        ## Example heading
        Example Setext heading
        ----------------------
        <!-- An unclosed comment inside a fence
        ```

          ~~~~markdown
        ~~~
        ````
        ~~~~text
        ## Another example heading
          ~~~~~

        - Release note.

        <!--
        Hidden Setext heading
        ---------------------
        ## Hidden ATX heading
        ~~~
        -->

        <!-- A single-line comment -->

        More notes after the comments.

          <PRE class="example">
        Example text
        ------------

        ## Example heading inside HTML
        </pre>

        More notes after the HTML block.

          <DIV class="example">
        ## Example ATX heading inside a div
        Example Setext heading inside a div
        -----------------------------------
        </DIV>
        ## Still inside the Markdown HTML block

        More notes after the blank line.

        A release note before a source tag.
          <SOURCE src="example.webm"
            type="video/webm">
        ## Example ATX heading inside a source block
        Example Setext heading inside a source block
        --------------------------------------------

        - A release note with a continuation
          that stays in the list.
        ---
        Notes after the first thematic break.

        1. Another release note
        with a lazy continuation.
        ---
        Notes after the second thematic break.

        <custom-element data-example="a>b">
        ## Example heading inside a custom element
        </custom-element>

            Indented code example
        ---

        ### More details

        More release notes.

        <!--
        ## Hidden ATX heading
        --!>
        ## Still inside the Markdown comment
        -->

        More notes after the comment closes.
      MARKDOWN
      changelog = <<~MARKDOWN
        ## [Unreleased]

        ```markdown
        ## [2.0.5] - 2026-12-01
        - Example note.
        ```

        #{expected_notes}
          Older release
          <span>
          2. Maintenance update
              Compatibility details
          1.
          -------------
        - Older note.
      MARKDOWN

      with_proposed_release(changelog) do |directory|
        output, status = run_step(notes_step, directory, 'GITHUB_STEP_SUMMARY' => summary.path)
        expect(status).to be_success, output
        expect(summary.read).to eq(expected_notes)

        output, status = run_step(validation_step, directory)
        expect(status).to be_success, output
        expect(output).to eq(expected_notes)

        output, status = run_step(tag_step, directory, 'GITHUB_REF_NAME' => 'v2.0.5')
        expect(status).to be_success, output
      end
    end
  end

  it 'rejects duplicate release sections in CI and before publishing' do
    changelog = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01
      - Stale note.

      ## [2.0.4] - 2026-11-14
      - Older note.

      ## [2.0.5] - 2026-12-02
      - Corrected note.
    MARKDOWN

    with_proposed_release(changelog) do |directory|
      Tempfile.create do |summary|
        [validation_step, notes_step].each do |step|
          output, status = run_step(step, directory, 'GITHUB_STEP_SUMMARY' => summary.path)
          expect(status).not_to be_success
          expect(output).to eq("CHANGELOG.md contains multiple release headings for 2.0.5 on lines 1, 7.\n")
        end
        expect(summary.read).to be_empty
      end
    end
  end

  it 'validates the current gemspec version in CI' do
    output, status = run_step(validation_step, project)
    expect(status).to be_success, output
  end

  it 'rejects an impossible release date in CI and before publishing' do
    changelog = "## [2.0.5] - 2026-02-30\n\n- Release note.\n"
    with_proposed_release(changelog) do |directory|
      Tempfile.create do |summary|
        [validation_step, notes_step].each do |step|
          output, status = run_step(step, directory, 'GITHUB_STEP_SUMMARY' => summary.path)
          expect(status).not_to be_success
          expect(output).to include('invalid release date 2026-02-30')
        end
        expect(summary.read).to be_empty
      end
    end
  end

  it 'prints release notes dated on a valid leap day' do
    changelog = "## [2.0.5] - 2028-02-29\n\n- Release note.\n"
    with_proposed_release(changelog) do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(changelog)
    end
  end

  it 'rejects a prerelease gemspec with matching nonempty notes and tag' do
    version = '2.0.5.pre'
    changelog = "## [#{version}] - 2026-12-08\n\n- Release note.\n"
    with_proposed_release(changelog, version: version) do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).not_to be_success
      expect(output).to include('must be a stable MAJOR.MINOR.PATCH version')

      output, status = run_step(tag_step, directory, 'GITHUB_REF_NAME' => "v#{version}")
      expect(status).not_to be_success
      expect(output).to include('must be a stable version matching the gemspec')
    end
  end

  it 'keeps comments in lists and quotes through the Markdown comment terminator' do
    expected_notes = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01

      A visible release note.

      - <!-- --!>
        ## List comment example
        -->

      > <!-- --!>
      > ## Quoted comment example
      > -->
    MARKDOWN

    with_proposed_release("#{expected_notes}Older release\n-------------\n- Older note.\n") do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(expected_notes)
    end
  end

  it 'preserves visible HTML container content in CI and before publishing' do
    expected_notes = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01

      <div
        class="release-notes">
      <!-- Draft placeholder
      --> <p>A release note.</p>
      </div>
    MARKDOWN

    with_proposed_release(expected_notes) do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(expected_notes)

      Tempfile.create do |summary|
        output, status = run_step(notes_step, directory, 'GITHUB_STEP_SUMMARY' => summary.path)
        expect(status).to be_success, output
        expect(summary.read).to eq(expected_notes)
      end
    end
  end

  {
    'Unicode whitespace and entities around visible text' => "\u3000**Fixed**\u00A0a&nbsp;bug.&#160;\n",
    'a literal whitespace entity in indented code' => "    &nbsp;\n",
    'a labeled link' => "[Read the migration guide](https://example.org)\n",
    'an empty link inside a fenced example' => "```markdown\n[](https://example.org)\n```\n",
    'an empty link inside inline code' => "`[](https://example.org)`\n",
    'a visible note using a reference link' => <<~MARKDOWN,
      [project]:
        <https://example.com/project>
        "Project documentation"

      See the [project][project] for details.
    MARKDOWN
    'a reference link and its definition inside a list' => <<~MARKDOWN,
      - Read the [project documentation][project].
      - [project]:
          <https://example.com/project>
          "Project documentation"
    MARKDOWN
    'reference-definition syntax in a list code block' => <<~MARKDOWN,
      - ```markdown
        [project]: https://example.com/project
        ## Example heading
        ```
    MARKDOWN
    'reference-definition syntax in indented list code' => "-     [project]: /project\n",
    'reference-like text in separate list items' => "- [project]:\n- /project\n",
    'reference-like text with trailing content' => "[project]: /project trailing text\n",
    'a visible note after an incomplete reference title' => "[project]: /project\n\"Draft\n\nA visible note.\"\n",
    'a comment and a visible note' => "<!-- Draft placeholder -->\n- A visible release note.\n",
    'visible text in a span' => "<span><!-- TODO -->Fixed search.</span>\n",
    'visible emphasized text' => "<em>Fixed search.<!-- TODO --></em>\n",
    'visible bold Markdown text' => "**Fixed search.<!-- TODO -->**\n",
    'visible italic Markdown text' => "*Improved results.*\n",
    'visible struck-through Markdown text' => "~~Removed behavior~~\n",
    'visible Markdown emphasis between comments' => "**<!-- draft -->Fixed search.<!-- TODO -->**\n",
    'visible text between emphasized comments' => "*<!-- draft -->Fixed search.<!-- TODO -->*\n",
    'unmatched emphasis markers around a comment' => "**<!-- TODO -->*\n",
    'Markdown emphasis inside a fenced example' => "```markdown\n**<!-- TODO -->**\n*<!-- TODO -->*\n```\n",
    'a struck-through comment inside a fenced example' => "```markdown\n~~<!-- TODO -->~~\n```\n",
    'inline HTML inside a fenced example' => "```html\n<span><!-- TODO --></span>\n```\n",
    'inline HTML inside an indented example' => "    <em><!-- TODO --></em>\n",
    'a blockquote with text' => "  >\n  > > **A quoted release note.**\n",
    'quoted release note text following a reference definition' => <<~MARKDOWN,
      > [docs]: /docs
      >
      > See the [documentation][docs].
    MARKDOWN
    'text outside a blockquote that resembles a reference destination' => "> [docs]:\n/visible-note\n",
    'a visible note following a comment on the same line' => "<!-- Placeholder --> A visible release note.\n",
    'a visible note after another comment on the closing line' =>
      "<!-- Draft --!>\nHidden note.\n--> <!-- Another comment --> A visible release note.\n",
    'a visible note after consecutive multiline comments' => <<~MARKDOWN,
      <!-- First comment
      --> <!-- Second comment
      ## Hidden heading
      --> A visible release note.
    MARKDOWN
    'a heading with text' => "### Fixes\n",
    'a heading with text and a comment' => "### Fixes <!-- internal note -->\n",
    'a heading with text between comments' => "### <!-- draft --> Fixes <!-- internal note -->\n",
    'a heading with a comment in inline code' => "### `<!-- TODO -->`\n",
    'a comment-only heading inside a fenced example' => "```markdown\n### <!-- TODO -->\n```\n",
    'visible preformatted text with a heading after a blank line' => <<~MARKDOWN,
      <PRE class="example">
        A release note.

      ## Example heading
      </pre>
    MARKDOWN
    'a literal thematic break inside an HTML container' => "<div>\n---\n</div>\n",
    'a literal reference definition inside an HTML container' => "<div>\n[project]: https://example.com\n</div>\n",
    'heading syntax inside a fenced example' => "```markdown\n###\n```\n",
    'heading syntax inside an indented code example' => "    ###\n",
    'comment syntax inside a fenced example' => "```html\n<!-- Literal comment syntax\n```\n",
    'a fenced Ruby example with indentation and blank lines' => "  ```ruby\n\n    puts :ready\n\n  ```\n",
    'a shorter fence marker inside a quoted code example' => "> ~~~~text\n> ~~~\n> ~~~~\n"
  }.each do |kind, notes|
    it "preserves #{kind} in CI and the job summary" do
      expected_notes = "## [2.0.5] - 2026-12-01\n\n#{notes}"

      with_proposed_release("#{expected_notes}\n## Older release\n- Older note.\n") do |directory|
        Tempfile.create do |summary|
          output, status = run_step(validation_step, directory)
          expect(status).to be_success, output
          expect(output).to eq(expected_notes)

          output, status = run_step(notes_step, directory, 'GITHUB_STEP_SUMMARY' => summary.path)
          expect(status).to be_success, output
          expect(summary.read).to eq(expected_notes)
        end
      end
    end
  end

  it 'keeps release notes after a thematic break following link reference definitions' do
    [
      "[project]: /project\n",
      "[project]: /project\n[docs]:\n  <https://example.com/docs>\n  \"Documentation\"\n"
    ].each do |definitions|
      expected_notes = "## [2.0.5] - 2026-12-01\n\n#{definitions}---\n- New release note.\n"
      older_release = "[older]: /older\nOlder release\n-------------\n- Older note.\n"

      with_proposed_release("#{expected_notes}\n#{older_release}") do |directory|
        output, status = run_step(validation_step, directory)
        expect(status).to be_success, output
        expect(output).to eq("#{expected_notes}\n[older]: /older\n")
      end
    end
  end

  it 'keeps lazy block quote continuations before a thematic break' do
    expected_notes = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01

      > A quoted release note
      with a lazy continuation
      and another continuation.
      ---
      More release notes.

      > ```text
      > Quoted code.
    MARKDOWN
    ["## Older release\n", "Older release\n-------------\n"].each do |heading|
      with_proposed_release("#{expected_notes}#{heading}- Older note.\n") do |directory|
        output, status = run_step(validation_step, directory)
        expect(status).to be_success, output
        expect(output).to eq(expected_notes)
      end
    end
  end

  it 'keeps headings inside list items and stops at an outdented release heading' do
    expected_notes = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01

      - A release note.
        ## Details inside a bullet

        Nested Setext heading
        ---------------------

        More details.

      1. An ordered release note.

         ## Details inside an ordered item

         More ordered details.

         ```markdown
         ## Heading inside a fenced example
         ```
    MARKDOWN
    ["  ## Older release\n", "  Older release\n  -------------\n"].each do |heading|
      with_proposed_release("#{expected_notes}#{heading}\n- Older note.\n") do |directory|
        output, status = run_step(validation_step, directory)
        expect(status).to be_success, output
        expect(output).to eq(expected_notes)
      end
    end
  end

  it 'keeps lazy block quote continuations inside list items before thematic breaks' do
    expected_notes = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01

      - > A quoted release note
      with a lazy continuation.
      ---
      More release notes.

      1. Another release note.
         > A second quoted paragraph
         with a continuation inside the item
      and a continuation outside its indentation.
      ---
      Final release note.
    MARKDOWN
    older_release = "Older release\n-------------\n- Older note.\n"

    with_proposed_release("#{expected_notes}\n#{older_release}") do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(expected_notes)
    end
  end

  it 'keeps lazy nested list continuations before thematic breaks' do
    expected_notes = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01

      - A release note
        1. An ordered subitem
           - A nested bullet
      continuation outside all item indentation
      ---
      More release notes.
    MARKDOWN
    older_release = "Older release\n-------------\n- Older note.\n"

    with_proposed_release("#{expected_notes}\n#{older_release}") do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(expected_notes)
    end
  end

  it 'keeps release notes after a thematic break immediately following a table' do
    expected_notes = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01

      | Feature | Result |
      | :------ | -----: |
      | Lookup  | Faster |
      ---
      More release notes.
    MARKDOWN
    older_release = "Older release\n-------------\n- Older note.\n"

    with_proposed_release("#{expected_notes}\n#{older_release}") do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(expected_notes)
    end
  end

  it 'keeps notes after a thematic break following an outdented quote paragraph' do
    expected_notes = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01

      > > ```text
      > > Nested code.
      > Outer paragraph
      continues without a quote marker.
      ---
      More release notes.
    MARKDOWN
    older_release = "Older release\n-------------\n- Older note.\n"

    with_proposed_release("#{expected_notes}\n#{older_release}") do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(expected_notes)
    end
  end

  it 'stops at a top-level Setext heading after a quoted Setext heading with a short underline' do
    %w[- --].each do |underline|
      expected_notes = "## [2.0.5] - 2026-12-01\n\n> Quoted heading\n> #{underline}\n"
      older_release = "Older release\n-------------\n- Older note.\n"

      with_proposed_release("#{expected_notes}#{older_release}") do |directory|
        output, status = run_step(validation_step, directory)
        expect(status).to be_success, output
        expect(output).to eq(expected_notes)
      end
    end
  end

  it 'stops at a Setext heading after quoted code inside a list item' do
    expected_notes = "## [2.0.5] - 2026-12-01\n\n- > ```text\n  > Quoted code.\n"
    older_release = "Older release\n-------------\n- Older note.\n"

    with_proposed_release("#{expected_notes}#{older_release}") do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(expected_notes)
    end
  end

  it 'keeps an extra quote marker inside a fenced list quote' do
    expected_notes = <<~MARKDOWN
      ## [2.0.5] - 2026-12-01

      - > ```markdown
        > > ```
        > Still inside the fence.
    MARKDOWN
    older_release = "Older release\n-------------\n- Older note.\n"

    with_proposed_release("#{expected_notes}#{older_release}") do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(expected_notes)
    end
  end

  it 'stops at an outdented Setext heading after a list code fence' do
    [
      "- ```markdown\n  ## Fenced example\n\n  More code.\n",
      "1. A release note.\n\n   ~~~markdown\n   ## Fenced example\n",
      "- ```markdown\n  ## Fenced example\n  ```\n"
    ].each do |list|
      expected_notes = "## [2.0.5] - 2026-12-01\n\n#{list}"
      changelog = "#{expected_notes}Older release\n-------------\n- Older note.\n"

      with_proposed_release(changelog) do |directory|
        output, status = run_step(validation_step, directory)
        expect(status).to be_success, output
        expect(output).to eq(expected_notes)
      end
    end
  end

  it 'stops at a top-level Setext heading after a code fence in a quoted list item' do
    [
      "> - ```markdown\n>   ## Fenced example\n",
      "> 1. ~~~markdown\n>    ## Fenced example\n>    ~~~\n"
    ].each do |quote|
      expected_notes = "## [2.0.5] - 2026-12-01\n\n#{quote}"
      older_release = "Older release\n-------------\n- Older note.\n"

      with_proposed_release("#{expected_notes}#{older_release}") do |directory|
        output, status = run_step(validation_step, directory)
        expect(status).to be_success, output
        expect(output).to eq(expected_notes)
      end
    end
  end

  it 'stops at an outdented Setext heading after a list HTML block' do
    [
      "- <pre>Example</pre>\n",
      "- <pre>\n  Example\n\n  </pre>\n",
      "- A release note.\n  <pre>\n  Example\n  </pre>\n"
    ].each do |list|
      expected_notes = "## [2.0.5] - 2026-12-01\n\n#{list}"
      changelog = "#{expected_notes}Older release\n-------------\n- Older note.\n"

      with_proposed_release(changelog) do |directory|
        output, status = run_step(validation_step, directory)
        expect(status).to be_success, output
        expect(output).to eq(expected_notes)
      end
    end
  end

  it 'keeps immediate content in a list item and stops at a heading after an empty item' do
    expected_notes = "## [2.0.5] - 2026-12-01\n\n-\n  Current note\n  ------------\n\n-\n"
    changelog = "#{expected_notes}\n  Older release\n  -------------\n- Older note.\n"

    with_proposed_release(changelog) do |directory|
      output, status = run_step(validation_step, directory)
      expect(status).to be_success, output
      expect(output).to eq(expected_notes)
    end
  end

  {
    'missing' => '',
    'empty' => "## [2.0.5] - 2026-12-01\n  \n",
    'an ideographic space only' => "## [2.0.5] - 2026-12-01\n\n\u3000\n",
    'a nonbreaking space only' => "## [2.0.5] - 2026-12-01\n\n\u00A0\n",
    'a nonbreaking space entity only' => "## [2.0.5] - 2026-12-01\n\n&nbsp;\n",
    'whitespace entities inside HTML' => "## [2.0.5] - 2026-12-01\n\n<div>&emsp;&#160;&#x3000;</div>\n\n",
    'indented Unicode whitespace only' => "## [2.0.5] - 2026-12-01\n\n    \u3000\n",
    'an empty heading only' => "## [2.0.5] - 2026-12-01\n\n###\n",
    'a comment-only heading' => "## [2.0.5] - 2026-12-01\n### <!-- TODO -->\n",
    'a quoted heading with only comments and closing markers' =>
      "## [2.0.5] - 2026-12-01\n> ### <!-- TODO --> <!-- draft --> ###\n",
    'empty headings with closing markers' => "## [2.0.5] - 2026-12-01\n\n # #\n   ######\t###  \n",
    'empty headings in containers' => "## [2.0.5] - 2026-12-01\n\n> ###\n\n- ###\n",
    'empty and whitespace-only code fences' =>
      "## [2.0.5] - 2026-12-01\n\n```ruby\n```\n\n  ~~~~text\n \t \n  ~~~~~\n\n",
    'empty fenced code in a quoted list' => "## [2.0.5] - 2026-12-01\n\n> - ```ruby\n>   \n>   ```\n\n",
    'empty blockquotes only' => "## [2.0.5] - 2026-12-01\n\n>\n>\n  > >\t \n",
    'quoted thematic break only' => "## [2.0.5] - 2026-12-01\n\n> ---\n",
    'quoted empty list item only' => "## [2.0.5] - 2026-12-01\n\n> -\n",
    'quoted link reference definition only' => "## [2.0.5] - 2026-12-01\n\n> [unused]: https://example.com\n",
    'link reference definitions only across quote depths' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      > [a]: /a
      >> 2. [b]: /b
    MARKDOWN
    'nested quoted multiline link reference definition only' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      > > [unused]:
      >>   <https://example.com>
      >>   "Unused reference"
    MARKDOWN
    'thematic break only' => "## [2.0.5] - 2026-12-01\n\n---\n  \n",
    'spaced thematic breaks only' => "## [2.0.5] - 2026-12-01\n\n  * * *\n\n_ _ _\n",
    'single-line comments only' => "## [2.0.5] - 2026-12-01\n\n<!-- Draft placeholder --> <!-- Another comment -->\n",
    'a comment-only span' => "## [2.0.5] - 2026-12-01\n\n<span><!-- TODO --></span>\n",
    'a comment-only emphasis element' => "## [2.0.5] - 2026-12-01\n\n<em><!-- TODO --></em>\n",
    'a bold Markdown comment' => "## [2.0.5] - 2026-12-01\n\n**<!-- TODO -->**\n",
    'an italic Markdown comment' => "## [2.0.5] - 2026-12-01\n\n*<!-- TODO -->*\n",
    'a struck-through Markdown comment' => "## [2.0.5] - 2026-12-01\n\n~~<!-- TODO -->~~\n",
    'comments in underscore emphasis only' => "## [2.0.5] - 2026-12-01\n\n_<!-- TODO -->_ __<!-- draft -->__\n",
    'comments separated by a full-width space' => "## [2.0.5] - 2026-12-01\n\n**<!-- draft -->\u3000<!-- TODO -->**\n",
    'multiple emphasized comments' => "## [2.0.5] - 2026-12-01\n\n__<!-- draft --> <!-- TODO -->__\n",
    'empty nested inline HTML' => "## [2.0.5] - 2026-12-01\n\n<span><em> </em></span>\n",
    'a multiline comment inside inline HTML' => "## [2.0.5] - 2026-12-01\n\n<span><!--\nTODO\n--></span>\n",
    'an HTML container with a comment only' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      <div>
      <!-- Draft placeholder -->
      </div>

    MARKDOWN
    'an HTML container with multiline tags and a comment only' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      <div
        class="release-notes"
        data-label="draft >
        final">
      <!-- Draft placeholder -->
      </div
      >

    MARKDOWN
    'a quoted HTML container with multiline attributes and a comment only' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      > <div
      >   class="release-notes"><!--
      >   Draft placeholder.
      > --></div>

    MARKDOWN
    'nested HTML containers with a multiline comment only' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      > <div data-label="draft > final"><p><!--
      > Hidden note.
      > --></p></div>

    MARKDOWN
    'an empty preformatted block' => "## [2.0.5] - 2026-12-01\n\n<pre></pre>\n",
    'a blank multiline preformatted block' => "## [2.0.5] - 2026-12-01\n\n<pre>\n\n</pre>\n",
    'a comment-only preformatted block' => "## [2.0.5] - 2026-12-01\n\n<pre><!-- TODO --></pre>\n",
    'a preformatted block with only a multiline comment' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      <pre>
      <!-- Draft

      Hidden note.
      -->
      </pre>
    MARKDOWN
    'a quoted preformatted block with only a multiline comment' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      > <pre>
      > <!-- Draft
      > Hidden note.
      > -->
      > </pre>
    MARKDOWN
    'an empty HTML container' => "## [2.0.5] - 2026-12-01\n\n<div></div>\n\n",
    'multiline comment followed by a comment on the closing line' =>
      "## [2.0.5] - 2026-12-01\n\n<!-- Draft --!>\nHidden note.\n--> <!-- Another comment -->\n",
    'consecutive comments with a multiline second comment' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      <!-- First comment --> <!--
      - Hidden note.
      ## Hidden heading
      -->
    MARKDOWN
    'multiline comment only' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      <!--
      ## Hidden heading

      - Hidden note.
      -->
    MARKDOWN
    'list and quote comments only' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      - <!--
        Hidden list note.
        -->

      > <!-- Hidden quoted note. -->
    MARKDOWN
    'an empty link only' => "## [2.0.5] - 2026-12-01\n\n[](https://example.org)\n",
    'multiple empty links with titles' => "## [2.0.5] - 2026-12-01\n\n[](a(b) 'Title') [ ](<guide> \"Guide\")\n",
    'single-line link reference definition only' =>
      "## [2.0.5] - 2026-12-01\n\n[project]: https://example.com/project\n",
    'link reference definition followed by an empty list item' =>
      "## [2.0.5] - 2026-12-01\n\n[project]: /project\n-\n",
    'link reference definition only in a list item' =>
      "## [2.0.5] - 2026-12-01\n\n- [project]: https://example.com/project\n",
    'link reference definitions only in a list item and its quoted ordered list' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      - [a]: /a
        > 2. [b]: /b
    MARKDOWN
    'link reference definitions only in nested list items' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      > 1. [project]: /project
      >    - [docs]:
      >        </docs>
      >        "Documentation"

      - > - [help]: /help
    MARKDOWN
    'multiline link reference definitions and a comment only' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      [project]: /project
      [docs]:
        <https://example.com/docs>
        "Documentation for
        the project"

      <!-- Draft placeholder -->
      [help]: /help
    MARKDOWN
    'empty list item before an indented Setext heading' =>
      "## [2.0.5] - 2026-12-01\n\n-\n\n  Older release\n  -------------\n- Older note.\n",
    'empty before a Setext heading' => "## [2.0.5] - 2026-12-01\n\nOlder release\n-------------\n- Older note.\n\n",
    'empty before a Setext heading with a reference-like line' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01
      Older release
      [docs]: /docs
      ---
      - Older note.
    MARKDOWN
    'empty before a Setext heading with an invalid reference definition' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01
      [docs]: /docs "title" trailing text
      ---
      - Older note.
    MARKDOWN
    'empty before a Setext heading whose text is an equals sign' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01
      =
      ---
      - Older note.
    MARKDOWN
    'empty before a Setext heading with an empty ordered list marker' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      Older release
      1.
      -------------
      - Older note.
    MARKDOWN
    'empty before a Setext heading with an empty bullet marker' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      Older release
      *
      -------------
      - Older note.
    MARKDOWN
    'empty before a Setext heading with an indented continuation' => <<~MARKDOWN,
      ## [2.0.5] - 2026-12-01

      Older release
          2. Maintenance update
      ---------------------
      - Older note.

    MARKDOWN
    'empty before an indented ATX heading' => "## [2.0.5] - 2026-12-01\n  ##\tOlder release ##\n- Older note.\n\n",
    'malformed' => "## [2.0.5] - 2026/12/01\n- Release note.\n",
    'fenced' => "~~~markdown\n## [2.0.5] - 2026-12-01\n- Example note.\n~~~\n",
    'commented out' => "<!--\n## [2.0.5] - 2026-12-01\n- Example note.\n-->\n"
  }.each do |kind, entry|
    it "rejects #{kind} changelog entries in CI and before publishing" do
      with_proposed_release("#{entry}## [2.0.4] - 2026-11-14\n- Older note.\n") do |directory|
        Tempfile.create do |summary|
          [validation_step, notes_step].each do |step|
            output, status = run_step(step, directory, 'GITHUB_STEP_SUMMARY' => summary.path)
            expect(status).not_to be_success
            expect(output).to include('CHANGELOG.md must contain release notes for 2.0.5.')
          end
          expect(summary.read).to be_empty
        end
      end
    end
  end

  it 'pins every action and reusable workflow to a full commit SHA' do
    jobs = workflow.fetch('jobs').values
    references = jobs.flat_map { |job| [job, *job.fetch('steps', [])] }.filter_map { |entry| entry['uses'] }

    expect(references).not_to be_empty
    expect(references).to all(match(/@\h{40}\z/))
  end

  def run_tag_check(step, tag)
    run_step(step, project, 'GITHUB_REF_NAME' => tag).last
  end

  def run_step(step, directory, env = {})
    Open3.capture2e(env, 'bash', '-e', '-c', step.fetch('run'), chdir: directory)
  end

  def with_proposed_release(changelog, version: '2.0.5')
    Dir.mktmpdir do |directory|
      FileUtils.mkdir_p(File.join(directory, '.github'))
      FileUtils.cp_r(File.join(project, '.github/scripts'), File.join(directory, '.github'))
      gemspec = "Gem::Specification.new { |spec| spec.name = 'irasutoya'; spec.version = #{version.inspect} }\n"
      File.write(File.join(directory, 'irasutoya.gemspec'), gemspec)
      File.write(File.join(directory, 'CHANGELOG.md'), changelog)
      yield directory
    end
  end
end
