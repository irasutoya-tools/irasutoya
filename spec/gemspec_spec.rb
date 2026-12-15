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

  it 'resolves the packaged signatures with only their standard library dependencies' do
    signatures = specification.files.grep(%r{\Asig/.*\.rbs\z})
    expect(signatures).to include('sig/irasutoya/windows_image_staging.rbs')

    paths = signatures.flat_map { |file| ['-I', file] }
    libraries = %w[date ipaddr net-http open-uri tempfile zlib].flat_map { |name| ['-r', name] }
    output, status = Open3.capture2e(RbConfig.ruby, Gem.bin_path('rbs', 'rbs'), '--no-collection',
                                     *paths, *libraries, 'validate')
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
