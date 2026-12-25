# frozen_string_literal: true

require 'bundler/gem_tasks'
require 'rspec/core/rake_task'

RSpec::Core::RakeTask.new(:spec)

desc 'Lint the library, run Lint and Security checks across the repository, and verify the gemspec Ruby version'
task :lint do
  sh 'rubocop', 'lib'
  sh 'rubocop', '--only', 'Lint,Security,Gemspec/RequiredRubyVersion', '.', '.github/scripts'
end

task default: :spec
