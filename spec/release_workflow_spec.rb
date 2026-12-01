# frozen_string_literal: true

require 'open3'
require 'tmpdir'
require 'yaml'

RSpec.describe 'Release workflow' do
  let(:project) { File.expand_path('..', __dir__) }
  let(:workflow) { YAML.safe_load_file(File.join(project, '.github/workflows/release.yaml')) }
  let(:ci) { YAML.safe_load_file(File.join(project, '.github/workflows/test.yml')) }
  let(:changelog_step) do
    ci.dig('jobs', 'lint', 'steps').find { |step| step['name'] == 'Validate release changelog' }
  end
  let(:notes_step) do
    workflow.dig('jobs', 'push', 'steps').find { |step| step['name'] == 'Write release notes to the job summary' }
  end

  it 'runs on version tag pushes' do
    expect(workflow.fetch('on')).to eq('push' => { 'tags' => ['v*'] })
  end

  it 'accepts the gem version and rejects mismatched or malformed tags before publishing' do
    steps = workflow.dig('jobs', 'push', 'steps')
    check = steps.find { |step| step['name'] == 'Verify release tag' }
    publish = steps.find { |step| step['uses']&.start_with?('rubygems/release-gem@') }

    expect(steps.index(check)).to be < steps.index(publish)
    version = Gem::Specification.load(File.join(project, 'irasutoya.gemspec')).version
    expect(run_tag_check(check, "v#{version}")).to be_success
    different_version = "v#{version.segments.first + 1}.0.0"
    ["v#{version}.1", "v#{version}.pre", different_version].each do |tag|
      expect(run_tag_check(check, tag)).not_to be_success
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

    entry = "## [2.0.5] - 2026-12-01\n\n### Fixed\n\n- Sample release note."
    with_release_changelog(entry) do |checkout, summary|
      expect(run_step(changelog_step, checkout, summary)).to be_success
      expect(File.read(summary)).to eq("Previous summary\n")
      expect(run_step(notes_step, checkout, summary)).to be_success
      expect(File.read(summary)).to eq("Previous summary\n#{entry}\n")
    end
  end

  {
    missing: '',
    empty: "## [2.0.5] - 2026-12-01\n  ",
    malformed: "## [2.0.5] - 2026/12/01\n\n- Sample release note."
  }.each do |kind, entry|
    it "rejects the changelog in both workflows when the entry is #{kind}" do
      with_release_changelog(entry) do |checkout, summary|
        [changelog_step, notes_step].each do |step|
          expect(run_step(step, checkout, summary)).not_to be_success
        end
        expect(File.read(summary)).to eq("Previous summary\n")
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
    Open3.capture2e({ 'GITHUB_REF_NAME' => tag }, 'bash', '-e', '-c', step.fetch('run'), chdir: project).last
  end

  def with_release_changelog(entry)
    Dir.mktmpdir do |checkout|
      File.symlink(File.join(project, 'script'), File.join(checkout, 'script'))
      File.write(File.join(checkout, 'irasutoya.gemspec'), "Gem::Specification.new { |spec| spec.version = '2.0.5' }")
      File.write(File.join(checkout, 'CHANGELOG.md'), "#{entry}\n\n## [2.0.4] - 2026-11-14\n\n- Older notes.\n")
      summary = File.join(checkout, 'summary')
      File.write(summary, "Previous summary\n")
      yield checkout, summary
    end
  end

  def run_step(step, checkout, summary)
    env = { 'GITHUB_STEP_SUMMARY' => summary }
    output, status = Open3.capture2e(env, 'bash', '-e', '-c', step.fetch('run'), chdir: checkout)
    expect(output).to include('CHANGELOG.md must contain release notes for 2.0.5.') unless status.success?
    status
  end
end
