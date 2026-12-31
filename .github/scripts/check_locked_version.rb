# frozen_string_literal: true

require 'bundler'

gemspec = Gem::Specification.load('irasutoya.gemspec')
lockfile = Bundler::LockfileParser.new(File.read('Gemfile.lock'))
specs = lockfile.specs.select { |spec| spec.name == gemspec.name }
# Bundler deduplicates specs by full name but retains the gem names for each source.
sources = lockfile.sources.select { |source| source.dependency_names&.include?(gemspec.name) }
local = sources.any? && sources.all? do |source|
  source.instance_of?(Bundler::Source::Path) && source.path.expand_path == Pathname.pwd
end

unless local && specs.map { |spec| spec.version.to_s }.uniq == [gemspec.version.to_s]
  abort "Gemfile.lock must list #{gemspec.name} at version #{gemspec.version} only from the repository root. " \
        'Run `bundle lock` and commit it.'
end
