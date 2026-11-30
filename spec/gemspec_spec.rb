# frozen_string_literal: true

require 'rubygems/package'
require 'tmpdir'

RSpec.describe 'Irasutoya gem metadata' do
  subject(:specification) { Gem::Specification.load(File.expand_path('../irasutoya.gemspec', __dir__)) }

  it 'describes the Ruby library in the summary and description' do
    expect([specification.summary, specification.description]).to all(include('Ruby library for'))
  end

  it 'does not advertise a command-line interface' do
    expect([specification.summary, specification.description].join(' ')).not_to match(/\b(?:CLI|command[- ]line)\b/i)
  end

  it 'packages the gem without a platform-specific WebP runtime gem' do
    Dir.mktmpdir do |dir|
      package_path = File.join(dir, 'irasutoya.gem')
      Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
        Gem::Package.build(specification, false, false, package_path)
      end
      packaged = Gem::Package.new(package_path)
      expect(packaged.contents).to include('lib/irasutoya/webp_decoder.rb')
      dependencies = packaged.spec.runtime_dependencies
      expect(dependencies.map(&:name)).not_to include('webp-ffi')
    end
  end
end
