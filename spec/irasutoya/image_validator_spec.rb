# frozen_string_literal: true

require 'stringio'

RSpec.describe Irasutoya.const_get(:ImageValidator) do
  let(:png) { File.binread('spec/files/images/pixel.png') }

  %w[png webp jpeg gif].each do |format|
    it "accepts complete #{format} bytes" do
      expect(valid_image?(File.binread("spec/files/images/pixel.#{format}"))).to be(true)
    end

    it "rejects truncated #{format} bytes" do
      expect(valid_image?(File.binread("spec/files/images/pixel.#{format}")[0...-1])).to be(false)
    end
  end

  it 'rejects an unrecognized signature' do
    expect(valid_image?('not an image file')).to be(false)
  end

  {
    'None' => "\x00\x01\x02", 'Sub' => "\x01\x01\x01", 'Up' => "\x02\x00\x01",
    'Average' => "\x03\x01\x01", 'Paeth' => "\x04\x00\x01"
  }.each do |filter, invalid_row|
    it "rejects an out-of-range palette index after reversing the #{filter} filter" do
      ihdr = [2, 2, 8, 3, 0, 0, 0].pack('NNCCCCC')
      idat = png_chunk('IDAT', Zlib.deflate("\x00\x01\x01" + invalid_row))
      body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + png_chunk('PLTE', "\0" * 6) + idat + png.byteslice(-12, 12)
      expect(valid_image?(body)).to be(false)
    end
  end

  [false, true].each do |invalid|
    it "#{invalid ? 'rejects invalid indices' : 'ignores unused padding bits'} in packed Adam7 rows" do
      ihdr = [2, 2, 2, 3, 0, 0, 1].pack('NNCCCCC')
      # Up must use a zero row at the start of a pass, even with nonzero padding in earlier passes.
      scanlines = "\x00\x7f\x02\x7f\x02".b + (invalid ? "\x6f".b : "\x5f".b)
      idat = png_chunk('IDAT', Zlib.deflate(scanlines))
      body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + png_chunk('PLTE', "\0" * 6) + idat + png.byteslice(-12, 12)
      expect(valid_image?(body)).to eq(!invalid)
    end
  end

  def valid_image?(bytes)
    described_class.valid?(StringIO.new(bytes), bytes.bytesize)
  end

  def png_chunk(type, data)
    chunk = type + data
    [data.bytesize].pack('N') + chunk + [Zlib.crc32(chunk)].pack('N')
  end
end
