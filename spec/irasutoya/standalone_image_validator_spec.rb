# frozen_string_literal: true

require 'open3'
require 'rbconfig'

RSpec.describe 'Standalone image validators' do
  it 'checks GIF screen dimensions without the dispatcher' do
    check_validator('gif', <<~'RUBY')
      bytes = File.binread('spec/files/images/pixel.gif')
      p validator.valid?(StringIO.new(bytes))
      bytes[6, 4] = [8192, 5121].pack('v2')
      p validator.valid?(StringIO.new(bytes))
    RUBY
  end

  it 'checks JPEG frame dimensions without the dispatcher' do
    check_validator('jpeg', <<~'RUBY')
      bytes = File.binread('spec/files/images/pixel-lossless.jpeg')
      p validator.valid?(StringIO.new(bytes))
      frame = bytes.index("\xff\xc3".b)
      bytes[frame + 5, 4] = [5121, 8192].pack('n2')
      p validator.valid?(StringIO.new(bytes))
    RUBY
  end

  it 'checks WebP frame dimensions without the dispatcher' do
    check_validator('webp', <<~'RUBY')
      bytes = File.binread('spec/files/images/pixel-lossless.webp')
      p validator.valid?(StringIO.new(bytes), bytes.byteslice(0, 16), bytes.bytesize)
      bytes[21, 4] = [8191 | (5120 << 14)].pack('V')
      p validator.valid?(StringIO.new(bytes), bytes.byteslice(0, 16), bytes.bytesize)
    RUBY
  end

  def check_validator(format, checks)
    script = <<~RUBY
      require 'stringio'
      require 'irasutoya/image_validator/#{format}'
      dispatcher = Irasutoya.const_get(:ImageValidator)
      validator = dispatcher.const_get(:#{format.capitalize})
      #{checks}
      abort 'Dispatcher loaded' if dispatcher.respond_to?(:valid?)
    RUBY

    lib = File.expand_path('../../lib', __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, '-I', lib, '-e', script)
    expect(status.success?).to be(true), output
    expect(output.lines(chomp: true)).to eq(%w[true false])
  end
end
