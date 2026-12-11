# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe 'DownloadDestination' do
  it 'checks an existing destination when required without image staging' do
    skip 'POSIX only' if Gem.win_platform?

    script = <<~RUBY
      require 'irasutoya/download_destination'
      destination = Irasutoya.const_get(:DownloadDestination)
      destination.open(ARGV.fetch(0)) { |target| target.check }
      abort 'ImageStaging was loaded' if Irasutoya.const_defined?(:ImageStaging, false)
    RUBY

    Dir.mktmpdir do |directory|
      path = File.join(directory, 'image.png')
      File.write(path, 'existing image')
      lib = File.expand_path('../../lib', __dir__)
      output, status = Open3.capture2e(RbConfig.ruby, '-I', lib, '-e', script, path)
      expect(status.success?).to be(true), output
    end
  end
end
