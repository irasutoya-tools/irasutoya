# frozen_string_literal: true

require 'bundler/gem_tasks'
require 'rspec/core/rake_task'

RSpec::Core::RakeTask.new(:spec)

desc 'Run all RuboCop checks on lib and Lint and Security checks across the repository'
task :lint do
  sh 'rubocop', 'lib'
  sh 'rubocop', '--only', 'Lint,Security', '.', '.github/scripts'
end

task default: :spec
