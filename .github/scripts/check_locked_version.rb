# frozen_string_literal: true

require 'bundler'

gemspec = Gem::Specification.load('irasutoya.gemspec')
lockfile = Bundler::LockfileParser.new(File.read('Gemfile.lock'))
locked = lockfile.specs.find { |spec| spec.name == gemspec.name }&.version

unless locked.to_s == gemspec.version.to_s
  abort "Gemfile.lock must list #{gemspec.name} at version #{gemspec.version}. Run `bundle lock` and commit the result."
end
