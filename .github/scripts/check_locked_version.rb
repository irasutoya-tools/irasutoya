# frozen_string_literal: true

require 'bundler'

gemspec = Gem::Specification.load('irasutoya.gemspec')
lockfile = Bundler::LockfileParser.new(File.read('Gemfile.lock'))
versions = lockfile.specs.filter_map { |spec| spec.version.to_s if spec.name == gemspec.name }.uniq

unless versions == [gemspec.version.to_s]
  abort "Gemfile.lock must list #{gemspec.name} at version #{gemspec.version} only. Run `bundle lock` and commit it."
end
