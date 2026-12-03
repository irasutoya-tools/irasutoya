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

  describe 'JPEG scan boundaries' do
    let(:jpeg) { described_class.const_get(:Jpeg) }
    let(:padding) { "\x7f".b * ((16 * 1024) - 1) }

    it 'counts a stuffed byte split across chunks as scan data' do
      restarts = "\xff\xd0".b * (8 * 1024 - 1)
      scan = StringIO.new(restarts + "\xff\xff\x00\xff\xd9".b)
      expect(jpeg.send(:read_jpeg_scan, scan)).to eq(0xd9)
      expect(scan).to be_eof
    end

    it 'skips a restart marker with fill bytes spanning the chunk boundary' do
      scan = StringIO.new(padding + "\xff\xff\xd7\x43\xff\xd9".b)
      expect(jpeg.send(:read_jpeg_scan, scan)).to eq(0xd9)
      expect(scan).to be_eof
    end

    it 'leaves the stream after a split marker and before the next segment' do
      scan = StringIO.new(padding + "\xff\xff\xda\x00\x08".b)
      expect(jpeg.send(:read_jpeg_scan, scan)).to eq(0xda)
      expect(scan.read).to eq("\x00\x08".b)
    end

    it 'leaves the stream after a marker found inside the chunk' do
      scan = StringIO.new("\x43\xff\xda\x00\x08".b)
      expect(jpeg.send(:read_jpeg_scan, scan)).to eq(0xda)
      expect(scan.read).to eq("\x00\x08".b)
    end

    it 'rejects a scan with only restart markers' do
      scan = StringIO.new(("\xff\xd0".b * (16 * 1024)) + "\xff\xd9".b)
      expect(jpeg.send(:read_jpeg_scan, scan)).to be_nil
    end

    it 'rejects a scan truncated after a marker prefix' do
      scan = StringIO.new(padding + "\xff\xff".b)
      expect(jpeg.send(:read_jpeg_scan, scan)).to be_nil
    end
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

  {
    'left' => "\x00\x01\x00\x04\x02",
    'above' => "\x00\x01\x03\x04\xff"
  }.each do |predictor, scanlines|
    [253, 1].each do |residual|
      valid = residual == 253
      it "#{valid ? 'accepts' : 'rejects'} the decoded palette index when Paeth favors #{predictor} in a tie" do
        ihdr = [2, 2, 8, 3, 0, 0, 0].pack('NNCCCCC')
        idat = png_chunk('IDAT', Zlib.deflate(scanlines.b + [residual].pack('C')))
        body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + png_chunk('PLTE', "\0" * 12) + idat +
               png.byteslice(-12, 12)
        expect(valid_image?(body)).to eq(valid)
      end
    end
  end

  {
    'accepts out-of-range padding bits' => ["\x01\x12\x1d".b, true],
    'rejects an out-of-range second sample in a full byte' => ["\x01\x13\x1c".b, false],
    'rejects an out-of-range sample in the final byte' => ["\x01\x12\x2d".b, false]
  }.each do |behavior, (scanline, valid)|
    it "#{behavior} in an ordinary packed PNG row" do
      ihdr = [3, 1, 4, 3, 0, 0, 0].pack('NNCCCCC')
      idat = png_chunk('IDAT', Zlib.deflate(scanline))
      body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + png_chunk('PLTE', "\0" * 9) + idat + png.byteslice(-12, 12)
      expect(valid_image?(body)).to eq(valid)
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
