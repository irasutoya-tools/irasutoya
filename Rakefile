# frozen_string_literal: true

require 'bundler/gem_tasks'
require 'rspec/core/rake_task'

RSpec::Core::RakeTask.new(:spec)

desc 'Lint the library, check gemspec attributes, and run Lint and Security checks across the repository'
task :lint do
  sh 'rubocop', 'lib'
  checks = %w[
    Lint Security
    Gemspec/DeprecatedAttributeAssignment
    Gemspec/DuplicatedAssignment
    Gemspec/RequiredRubyVersion
  ]
  sh 'rubocop', '--only', checks.join(','), '.', '.github/scripts'
end

task default: :spec
