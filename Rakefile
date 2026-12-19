# frozen_string_literal: true

require 'bundler/gem_tasks'
require 'rspec/core/rake_task'

RSpec::Core::RakeTask.new(:spec)

desc 'Run all RuboCop checks on lib and lint the entire repository'
task :lint do
  sh 'rubocop', 'lib'
  sh 'rubocop', '--lint', '.', '.github/scripts'
end

task default: :spec
