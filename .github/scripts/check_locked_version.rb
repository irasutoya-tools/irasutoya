# frozen_string_literal: true

require 'bundler'

gemspec = Gem::Specification.load('irasutoya.gemspec')
lockfile = Bundler::LockfileParser.new(File.read('Gemfile.lock'))
specs = lockfile.specs.select { |spec| spec.name == gemspec.name }
local = specs.all? do |spec|
  spec.source.instance_of?(Bundler::Source::Path) && spec.source.path.expand_path == Pathname.pwd
end

unless local && specs.map { |spec| spec.version.to_s }.uniq == [gemspec.version.to_s]
  abort "Gemfile.lock must list #{gemspec.name} at version #{gemspec.version} only from the repository root. " \
        'Run `bundle lock` and commit it.'
end
