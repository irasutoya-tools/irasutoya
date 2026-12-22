# frozen_string_literal: true

require 'open3'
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

  it 'validates signatures using only the dependencies declared by the gem' do
    expect(specification.files).to include('sig/manifest.yaml', 'sig/irasutoya/windows_image_staging.rbs')
    expect(specification.files).to include(*Dir['sig/**/*.rbs'])

    output, status = Open3.capture2e(Gem.ruby, Gem.bin_path('rbs', 'rbs'), '--no-collection',
                                     '-r', specification.name, 'validate')
    expect(status).to be_success, output
  end

  it 'packages the gem without a platform-specific WebP runtime gem' do
    Dir.mktmpdir do |dir|
      package_path = File.join(dir, 'irasutoya.gem')
      Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
        Gem::Package.build(specification, false, true, package_path)
      end
      packaged = Gem::Package.new(package_path)
      expect(packaged.contents).to include('lib/irasutoya/webp_decoder.rb')
      dependencies = packaged.spec.runtime_dependencies
      expect(dependencies.map(&:name)).not_to include('webp-ffi')
    end
  end
end
