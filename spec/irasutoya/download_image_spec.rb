# frozen_string_literal: true

require 'open3'
require 'pathname'
require 'socket'
require 'tempfile'
require 'timeout'
require 'tmpdir'
require 'zlib'

RSpec.describe 'Irasutoya::Irasuto#download_image' do # rubocop:disable Metrics/BlockLength
  let(:illustration) do
    Irasutoya::Irasuto.new(
      url: 'https://www.irasutoya.com/2014/03/blog-post.html',
      title: 'Title',
      description: 'Description',
      image_urls: image_urls
    )
  end

  let(:png) { File.binread('spec/files/images/pixel.png') }
  let(:image_validator) { Irasutoya.const_get(:ImageValidator) }
  let(:gif_validator) { image_validator.const_get(:Gif) }
  let(:jpeg_loader) { image_validator.const_get(:Jpeg).const_get(:DECODER) }
  let(:webp_validator) { image_validator.const_get(:Webp) }
  let(:webp_loader) { webp_validator.const_get(:DECODER) }

  before { allow(Net::HTTP).to receive(:new).and_call_original }

  it 'rejects an HTTP image URL before resolving its host and preserves the existing destination' do
    self.image_urls = ['http://images.example/image.png']
    expect(Addrinfo).not_to receive(:getaddrinfo)
    expect(Net::HTTP).not_to receive(:new)
    expect_blocked_download('Expected an HTTPS image URL')
  end

  {
    'PNG' => 'pixel.png', 'JPEG' => 'pixel.jpeg', 'GIF' => 'pixel.gif',
    'lossy WebP' => 'pixel.webp', 'lossless WebP' => 'pixel-lossless.webp',
    '8193 by 4096 progressive JPEG' => 'large.jpeg', '8193 by 4096 lossless WebP' => 'large-lossless.webp'
  }.each do |format, filename|
    it "validates well-formed #{format} before replacing the destination" do
      body = File.binread("spec/files/images/#{filename}")
      expect_successful_download(body)
    end
  end

  %w[pixel.webp pixel-lossless.webp].each do |filename|
    it "passes the original #{filename} RIFF to the native decoder without rebuilding chunks" do
      begin
        require 'irasutoya/webp_decoder'
      rescue LoadError
        skip 'libwebp is unavailable'
      end

      body = File.binread("spec/files/images/#{filename}")
      decoder = Irasutoya.const_get(:WebPDecoder)
      expect_successful_download(body) do
        expect(webp_validator).not_to receive(:webp_frame_data)
        expect(decoder).to receive(:valid?).with(body, 1, 1).and_call_original
      end
    end
  end

  [0, 12, 255].each do |precision|
    it "rejects a baseline JPEG with precision #{precision} before decoder selection and preserves the destination" do
      body = File.binread('spec/files/images/pixel.jpeg')
      body.setbyte(body.index("\xff\xc0".b) + 4, precision)

      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image') do
        expect(jpeg_loader).not_to receive(:available?)
      end
    end
  end

  it 'rejects oversized progressive JPEG dimensions before native decoding and preserves the destination' do
    body = File.binread('spec/files/images/large.jpeg')
    frame = body.index("\xff\xc2".b)
    body[frame + 5, 2] = [8192].pack('n')

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image') do
      expect(jpeg_loader).not_to receive(:available?)
    end
  end

  it 'rejects oversized lossless WebP dimensions before native decoding and preserves the destination' do
    body = File.binread('spec/files/images/large-lossless.webp')
    body[21, 4] = [8192 | (8191 << 14)].pack('V')

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image') do
      expect(webp_loader).not_to receive(:available?)
    end
  end

  context 'with a lossless JPEG' do
    let(:jpeg) { File.binread('spec/files/images/pixel-lossless.jpeg') }

    it 'replaces the destination after structural validation without loading TurboJPEG' do
      expect_successful_download(jpeg) do
        expect(jpeg_loader).not_to receive(:available?)
      end
    end

    it 'rejects an undefined DC Huffman table and preserves the destination' do
      jpeg.setbyte(jpeg.index("\xff\xda".b) + 6, 0x20)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{jpeg.bytesize}", jpeg, IOError,
                             message: 'Image response body is not a supported image')
    end

    [0x01, 0x10, 0x51, 0x15].each do |sampling|
      it "rejects #{sampling >> 4}x#{sampling & 0x0f} sampling and preserves the destination" do
        frame = jpeg.index("\xff\xc3".b)
        jpeg.setbyte(frame + 11, sampling)

        expect_failed_download("Content-Length: #{jpeg.bytesize}", jpeg, IOError,
                               message: 'Image response body is not a supported image') do
          expect(jpeg_loader).not_to receive(:available?)
        end
      end
    end

    it 'rejects a second frame header before the first scan and preserves the destination' do
      body = jpeg.insert(33, jpeg.byteslice(20, 13))
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end

    it 'rejects a restart marker without a DRI segment and preserves the destination' do
      body = jpeg.insert(68, "\xff\xd0".b)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end

    it 'rejects an invalid DC Huffman symbol and preserves the destination' do
      jpeg.setbyte(54, 255)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{jpeg.bytesize}", jpeg, IOError,
                             message: 'Image response body is not a supported image')
    end

    it 'rejects a truncated Huffman symbol list and preserves the destination' do
      jpeg.setbyte(38, 3)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{jpeg.bytesize}", jpeg, IOError,
                             message: 'Image response body is not a supported image')
    end

    it 'rejects an empty DRI segment before the scan and preserves the destination' do
      body = jpeg.insert(jpeg.index("\xff\xda".b), [0xffdd, 2].pack('nn'))
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end

    it 'rejects a missing end marker and preserves the destination' do
      body = jpeg.byteslice(0...-2)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  context 'when the JPEG decoder is unavailable' do
    let(:jpeg) { File.binread('spec/files/images/pixel.jpeg') }

    it 'saves a structurally valid JPEG' do
      expect_successful_download(jpeg) do
        expect(jpeg_loader).to receive(:available?).and_return(false)
      end
    end

    { 'pixel.jpeg' => 277, 'large.jpeg' => 133 }.each do |filename, offset|
      it "rejects invalid spectral selection in #{filename} and preserves the destination" do
        body = File.binread("spec/files/images/#{filename}")
        body.setbyte(offset, 1)
        expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{body.bytesize}", body, IOError,
                               message: 'Image response body is not a supported image') do
          allow(jpeg_loader).to receive(:available?).and_return(false)
        end
      end
    end

    it 'rejects a truncated 16-bit quantization table and preserves the destination' do
      jpeg.setbyte(jpeg.index("\xff\xdb".b) + 4, 0x10)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{jpeg.bytesize}", jpeg, IOError,
                             message: 'Image response body is not a supported image') do
        allow(jpeg_loader).to receive(:available?).and_return(false)
      end
    end

    it 'rejects an invalid quantization table selector and preserves the destination' do
      jpeg.setbyte(jpeg.index("\xff\xc0".b) + 12, 4)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{jpeg.bytesize}", jpeg, IOError,
                             message: 'Image response body is not a supported image') do
        expect(jpeg_loader).not_to receive(:available?)
      end
    end

    it 'rejects an oversized interleaved JPEG scan and preserves the destination' do
      jpeg.setbyte(jpeg.index("\xff\xc0".b) + 11, 0x44)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{jpeg.bytesize}", jpeg, IOError,
                             message: 'Image response body is not a supported image') do
        allow(jpeg_loader).to receive(:available?).and_return(false)
      end
    end

    it 'rejects an undefined scan component and preserves the destination' do
      jpeg.setbyte(jpeg.index("\xff\xda".b) + 5, 255)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{jpeg.bytesize}", jpeg, IOError,
                             message: 'Image response body is not a supported image') do
        allow(jpeg_loader).to receive(:available?).and_return(false)
      end
    end

    { 'DC' => 0x40, 'AC' => 0x04 }.each do |table, selectors|
      it "rejects #{table} Huffman table 4 and preserves the destination" do
        jpeg.setbyte(jpeg.index("\xff\xda".b) + 6, selectors)
        expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{jpeg.bytesize}", jpeg, IOError,
                               message: 'Image response body is not a supported image') do
          allow(jpeg_loader).to receive(:available?).and_return(false)
        end
      end
    end

    it 'rejects duplicate component selectors within a scan and preserves the destination' do
      jpeg.setbyte(jpeg.index("\xff\xda".b) + 7, 1)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{jpeg.bytesize}", jpeg, IOError,
                             message: 'Image response body is not a supported image') do
        allow(jpeg_loader).to receive(:available?).and_return(false)
      end
    end

    it 'rejects a JPEG missing its end marker and preserves the destination' do
      body = jpeg.byteslice(0...-2)
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image') do
        expect(jpeg_loader).not_to receive(:available?)
      end
    end
  end

  it 'rejects a GIF with an oversized logical screen and a one-pixel frame, preserving the destination' do
    body = File.binread('spec/files/images/pixel.gif')
    body[6, 4] = [8192, 5121].pack('v2')

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image') do
      expect(gif_validator).not_to receive(:gif_blocks_valid?)
    end
  end

  it 'saves a GIF whose logical screen is exactly at the decoded pixel budget' do
    body = File.binread('spec/files/images/pixel.gif')
    body[6, 4] = [8192, 5120].pack('v2')

    expect_successful_download(body)
  end

  it 'saves a GIF with LZW dictionary codes and a code spanning two sub-blocks' do
    body = File.binread('spec/files/images/pixel.gif').byteslice(0, 68)
    body[6, 2] = body[62, 2] = [6].pack('v')
    body << "\x01\x84\x01\x5f\x00;".b

    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  it 'downloads an image to a Pathname destination' do
    with_response("Content-Length: #{png.bytesize}", png) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        destination = Pathname.new(path)
        expect(illustration.download_image(destination)).to eq(png.bytesize)
        expect(destination.binread).to eq(png)
      end
    end
  end

  it 'saves a GIF with a second frame touching the right and bottom edges of the logical screen' do
    body = File.binread('spec/files/images/pixel.gif')
    frame = body.byteslice(57...-1)
    body[6, 4] = [2, 2].pack('v2')
    frame[1, 4] = [1, 1].pack('v2')
    body.insert(-2, frame)

    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  { 'right' => [2, 1], 'bottom' => [1, 2] }.each do |edge, dimensions|
    it "rejects a GIF whose second frame extends past the #{edge} edge and preserves the destination" do
      body = File.binread('spec/files/images/pixel.gif')
      frame = body.byteslice(57...-1)
      body[6, 4] = [2, 2].pack('v2')
      frame[1, 8] = [1, 1, *dimensions].pack('v4')
      frame[12, 2] = "\x04\x0a".b
      body.insert(-2, frame)
      expect_failed_download("Content-Type: image/gif\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  context 'with one-pixel GIF frames' do
    let(:gif) { File.binread('spec/files/images/pixel.gif') }
    let(:frame) { gif.byteslice(57...-1) }
    let(:control) { gif.byteslice(19, 8) }

    it 'saves an animation with one graphic control extension per frame' do
      expect_successful_download(gif.insert(-2, control + frame))
    end

    { 'duplicate' => 19, 'dangling' => -2 }.each do |problem, offset|
      it "rejects a #{problem} GIF graphic control extension and preserves the destination" do
        body = gif.insert(offset, control)
        expect_failed_download("Content-Type: image/gif\r\nContent-Length: #{body.bytesize}", body, IOError,
                               message: 'Image response body is not a supported image')
      end
    end

    [1023, 1024].each do |frame_count|
      it "saves a GIF with #{frame_count} one-pixel frames unchanged" do
        expect_successful_download(gif.insert(-2, frame * (frame_count - 1)))
      end
    end

    it 'saves a GIF with comments between frames and after the 1024th frame' do
      comment = "!\xfe\x01x\0".b
      expect_successful_download(gif.insert(-2, comment + (frame * 1023) + comment))
    end

    it 'rejects the 1025th GIF frame before validating its LZW data and preserves the destination' do
      body = gif.insert(-2, frame * 1024)
      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image') do
        expect(gif_validator).to receive(:gif_image_data_valid?).exactly(1024).times.and_call_original
      end
    end
  end

  context 'with a GIF frame pixel budget of two pixels' do
    let(:gif) { File.binread('spec/files/images/pixel.gif') }
    let(:frame) { gif.byteslice(57...-1) }

    before do
      stub_const('Irasutoya::ImageValidator::AnimationBudget::MAX_TOTAL_FRAME_PIXELS', 2)
      gif[6, 4] = [2, 2].pack('v2')
    end

    it 'saves an animation at the cumulative frame pixel limit unchanged' do
      expect_successful_download(gif.insert(-2, frame))
    end

    it 'rejects an animation over the cumulative frame pixel limit and preserves the destination' do
      body = gif.insert(-2, frame * 2)
      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image') do
        expect(gif_validator).to receive(:gif_image_data_valid?).twice.and_call_original
      end
    end
  end

  %w[text/html image/png].each do |media_type|
    it "rejects HTML served as #{media_type} and preserves the destination" do
      body = '<html><body>Unavailable</body></html>'
      headers = "Content-Type: #{media_type}\r\nContent-Length: #{body.bytesize}"
      expect_failed_download(headers, body, IOError, message: 'Image response body is not a supported image')
    end
  end

  it 'rejects an incomplete PNG even when its header is present' do
    body = png.byteslice(0...-12)
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'rejects a PNG without an IDAT chunk and preserves the destination' do
    body = png.byteslice(0, 48) + png.byteslice(-12, 12)
    expect_failed_download("Content-Type: image/png\r\nContent-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  context 'with an indexed PNG whose Paeth filter selects the upper-left pixel' do
    let(:body) do
      header = png_chunk('IHDR', [2, 2, 8, 3, 0, 0, 0].pack('NNCCCCC'))
      palette = png_chunk('PLTE', "\0" * 15)
      # The first three decoded indices are 2, 0, and 4, so Paeth predicts 2 for the last pixel.
      scanlines = [0, 2, 0, 4, 2, residual].pack('C*')
      data = png_chunk('IDAT', Zlib.deflate(scanlines))
      png.byteslice(0, 8) + header + palette + data + png.byteslice(-12, 12)
    end

    context 'when the decoded index is the last palette entry' do
      let(:residual) { 2 }

      it 'saves the downloaded image' do
        expect_successful_download(body)
      end
    end

    context 'when the decoded index is one past the palette' do
      let(:residual) { 3 }

      it 'reports an invalid image and preserves the destination' do
        expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                               message: 'Image response body is not a supported image')
      end
    end
  end

  {
    'a missing palette' => ->(_palette, idat) { idat },
    'a palette after IDAT' => ->(palette, idat) { idat + palette },
    'duplicate palettes' => ->(palette, idat) { palette + palette + idat },
    'an empty palette' => ->(_palette, idat) { png_chunk('PLTE', '') + idat },
    'an incomplete palette entry' => ->(_palette, idat) { png_chunk('PLTE', "\xff\x00".b) + idat },
    'too many palette entries for its bit depth' => ->(_palette, idat) { png_chunk('PLTE', "\0" * 9) + idat }
  }.each do |problem, image_chunks|
    it "rejects an indexed PNG with #{problem} and preserves the destination" do
      chunks = instance_exec(png.byteslice(33, 15), png.byteslice(48, 22), &image_chunks)
      body = png.byteslice(0, 33) + chunks + png.byteslice(-12, 12)
      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  {
    'too many alpha values' => [[48, 2]],
    'tRNS before PLTE' => [[33, 1]],
    'tRNS after IDAT' => [[70, 1]],
    'duplicate tRNS chunks' => [[48, 1], [48, 1]]
  }.each do |problem, chunks|
    it "rejects an indexed PNG with #{problem} and preserves the destination" do
      body = png.dup
      chunks.each { |offset, size| body.insert(offset, png_chunk('tRNS', "\0" * size)) }
      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  { 'bKGD' => "\x02", 'hIST' => [1].pack('n') }.each do |type, payload|
    it "rejects #{type} inconsistent with a two-entry palette and preserves the destination" do
      palette = png_chunk('PLTE', "\x00\x00\x00\xff\xff\xff".b)
      body = png.byteslice(0, 33) + palette + png_chunk(type, payload) + png.byteslice(48..)
      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  { 'all' => 2, 'some' => 1 }.each do |coverage, alpha_count|
    it "saves an indexed PNG with transparency for #{coverage} palette entries" do
      palette = png_chunk('PLTE', "\x00\x00\x00\xff\xff\xff".b)
      body = png.byteslice(0, 33) + palette + png_chunk('tRNS', "\0" * alpha_count) + png.byteslice(48..)
      expect_successful_download(body)
    end
  end

  { 'before IDAT' => 48, 'after IDAT' => 70 }.each do |position, offset|
    it "rejects an unknown critical PNG chunk #{position} and preserves the destination" do
      body = png.dup.insert(offset, png_chunk('VpAG', 'unknown'))
      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  it 'accepts a PNG with an unknown ancillary chunk' do
    body = png.dup.insert(48, png_chunk('vpAG', 'unknown'))
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  {
    'iCCP' => "Profile\0\0" + Zlib.deflate('profile'),
    'cICP' => [1, 13, 0, 1].pack('C*'),
    'eXIf' => ['49492a0008000000010012010300010000000100000000000000'].pack('H*')
  }.each do |type, payload|
    context "with PNG #{type} metadata" do
      let(:chunk) { png_chunk(type, payload) }

      it 'accepts a single chunk before PLTE' do
        expect_successful_download(png.dup.insert(33, chunk))
      end

      it 'rejects duplicate chunks and preserves the destination' do
        expect_invalid_png_download(png.dup.insert(33, chunk * 2))
      end

      it 'rejects a chunk after IDAT and preserves the destination' do
        expect_invalid_png_download(png.dup.insert(70, chunk))
      end

      if type == 'eXIf'
        it 'accepts a chunk between PLTE and IDAT' do
          expect_successful_download(png.dup.insert(48, chunk))
        end
      else
        it 'rejects a chunk after PLTE and preserves the destination' do
          expect_invalid_png_download(png.dup.insert(48, chunk))
        end
      end
    end
  end

  context 'with compressed PNG metadata' do
    before { stub_const('Irasutoya::ImageValidator::Png::MAX_PNG_METADATA_BYTES', 32) }

    let(:text_prefix) { "Comment\0\x00" }
    let(:international_prefix) { "Title\0\x01\x00en\0Title\0" }
    let(:profile) { png_chunk('iCCP', "Profile\0\x00" + Zlib.deflate('b' * 8)) }

    {
      'zTXt' => "Comment\0\x00", 'iTXt' => "Title\0\x01\x00en\0Title\0", 'iCCP' => "Profile\0\x00"
    }.each do |type, prefix|
      it "rejects #{type} metadata over the limit and preserves the destination" do
        metadata = png_chunk(type, prefix + Zlib.deflate('a' * 33))
        body = png.dup.insert(33, metadata)
        expect_invalid_png_download(body)
      end
    end

    it 'shares the metadata budget across chunks before and after IDAT' do
      before_idat = png_chunk('zTXt', text_prefix + Zlib.deflate('a' * 16))
      after_idat = png_chunk('iTXt', international_prefix + Zlib.deflate('c' * 9))
      body = png.dup.insert(png.bytesize - 12, after_idat).insert(33, before_idat + profile)
      expect_invalid_png_download(body)
    end

    it 'preserves compressed metadata at the cumulative limit and uncompressed international text' do
      before_idat = png_chunk('zTXt', text_prefix + Zlib.deflate('a' * 16))
      after_idat = png_chunk('iTXt', international_prefix + Zlib.deflate('c' * 8))
      after_idat += png_chunk('iTXt', "Title\0\x00\x00\0\0" + ('c' * 33))
      body = png.dup.insert(png.bytesize - 12, after_idat).insert(33, before_idat + profile)
      expect_successful_download(body)
    end

    it 'rejects incomplete compressed metadata with a valid CRC' do
      metadata = png_chunk('zTXt', text_prefix + Zlib.deflate('comment').byteslice(0...-1))
      expect_invalid_png_download(png.dup.insert(33, metadata))
    end

    it 'rejects compressed metadata with a corrupt zlib checksum and a valid PNG CRC' do
      compressed = Zlib.deflate('comment')
      compressed.setbyte(-1, compressed.getbyte(-1) ^ 1)
      metadata = png_chunk('zTXt', text_prefix + compressed)
      expect_invalid_png_download(png.dup.insert(33, metadata))
    end

    it 'rejects compressed metadata with an invalid CRC' do
      metadata = png_chunk('zTXt', text_prefix + Zlib.deflate('comment'))
      metadata.setbyte(-1, metadata.getbyte(-1) ^ 1)
      expect_invalid_png_download(png.dup.insert(33, metadata))
    end
  end

  it 'rejects a PNG whose IDAT chunk extends into the IEND chunk' do
    body = png.dup
    body[48, 4] = [11].pack('N')
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  {
    'invalid compressed data' => 'not a zlib stream',
    'a truncated zlib stream' => Zlib.deflate("\x00\x00").byteslice(0...-1),
    'an empty zlib stream' => Zlib.deflate(''),
    'an invalid scanline filter' => Zlib.deflate("\x05\x00"),
    'a complete zlib stream missing a scanline byte' => Zlib.deflate("\x00"),
    'a zlib stream exceeding the declared scanline size' => Zlib.deflate("\x00" * 65_536)
  }.each do |problem, data|
    it "rejects a PNG with #{problem} and preserves the destination" do
      body = png.byteslice(0, 48) + png_chunk('IDAT', data) + png.byteslice(-12, 12)
      expect_failed_download("Content-Type: image/png\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  it 'rejects a PNG with zero width and a valid IHDR CRC' do
    ihdr = [0, 1, 1, 3, 0, 0, 0].pack('NNCCCCC')
    body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + png.byteslice(33..)
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'saves a 4096x4096 RGBA PNG within the image response limit' do
    ihdr = [4096, 4096, 8, 6, 0, 0, 0].pack('NNCCCCC')
    idat = png_chunk('IDAT', deflate_scanlines("\0" * (1 + (4096 * 4)), 4096))
    body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + idat + png.byteslice(-12, 12)
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  it 'saves a packed PNG at the pixel limit' do
    body = packed_grayscale_png(8192, 5120)
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  it 'rejects a packed PNG above the pixel limit and preserves the destination' do
    body = packed_grayscale_png(8192, 5121)
    expect(body.bytesize).to be < Irasutoya::Irasuto::MAX_IMAGE_BYTES
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'rejects a PNG whose scanlines exceed the decompressed size limit and preserves the destination' do
    ihdr = [4096, 5120, 8, 6, 0, 0, 0].pack('NNCCCCC')
    idat = png_chunk('IDAT', deflate_scanlines("\0" * (1 + (4096 * 4)), 5120))
    body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + idat + png.byteslice(-12, 12)
    expect(body.bytesize).to be < Irasutoya::Irasuto::MAX_IMAGE_BYTES
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  {
    'acTL' => [1, 0].pack('NN'),
    'fcTL' => [0, 1, 1, 0, 0, 1, 10, 0, 0].pack('N5n2C2'),
    'fdAT' => [1].pack('N') + Zlib.deflate("\x00\x00")
  }.each do |type, data|
    it "rejects a PNG containing #{type} and preserves the destination" do
      offset = type == 'fdAT' ? png.bytesize - 12 : 33
      body = png.byteslice(0, offset) + png_chunk(type, data) + png.byteslice(offset..)
      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  it 'rejects a two-frame APNG within both size limits and preserves the destination' do
    ihdr = [1, 1, 8, 0, 0, 0, 0].pack('NNCCCCC')
    first_frame = [0, 1, 1, 0, 0, 1, 10, 0, 0].pack('N5n2C2')
    second_frame = [1, 1, 1, 0, 0, 1, 10, 0, 0].pack('N5n2C2')
    body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + png_chunk('acTL', [2, 0].pack('NN'))
    body << png_chunk('fcTL', first_frame) << png_chunk('IDAT', Zlib.deflate("\x00\x00"))
    body << png_chunk('fcTL', second_frame) << png_chunk('fdAT', [2].pack('N') + Zlib.deflate("\x00\xff"))
    body << png_chunk('IEND', '')
    expect_failed_download("Content-Type: image/png\r\nContent-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'rejects an APNG whose animation frames exceed the decoded scanline budget and preserves the destination' do
    width = 4096
    height = 3072
    scanline = "\0" * (1 + (width * 4))
    frame_data = deflate_scanlines(scanline, height)
    ihdr = [width, height, 8, 6, 0, 0, 0].pack('NNCCCCC')
    frames = [0, 2].map do |sequence|
      control = [sequence, width, height, 0, 0, 1, 10, 0, 0].pack('N5n2C2')
      png_chunk('fcTL', control) + png_chunk('fdAT', [sequence + 1].pack('N') + frame_data)
    end

    body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + png_chunk('acTL', [frames.size, 0].pack('NN'))
    body << png_chunk('IDAT', frame_data) << frames.join << png_chunk('IEND', '')
    expect(scanline.bytesize * height).to be <= 80 * 1024 * 1024
    expect(scanline.bytesize * height * frames.size).to be > 80 * 1024 * 1024
    expect(body.bytesize).to be < Irasutoya::Irasuto::MAX_IMAGE_BYTES
    expect_failed_download("Content-Type: image/png\r\nContent-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'accepts packed scanlines from all seven Adam7 passes' do
    ihdr = [5, 5, 1, 0, 0, 0, 1].pack('NNCCCCC')
    scanlines = [1, 1, 1, 2, 1, 3, 2].map { |rows| "\x00\x00" * rows }.join
    idat = png_chunk('IDAT', Zlib.deflate(scanlines))
    body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + idat + png.byteslice(-12, 12)
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  it 'rejects an invalid filter in a later Adam7 pass and preserves the destination' do
    ihdr = [9, 5, 8, 0, 0, 0, 1].pack('NNCCCCC')
    passes = [[2, 1], [1, 1], [3, 1], [2, 2], [5, 1], [4, 3], [9, 2]]
    scanlines = passes.map { |columns, rows| ("\x04" + ("\xff" * columns)) * rows }.join
    scanlines.setbyte(-10, 255)
    idat = png_chunk('IDAT', Zlib.deflate(scanlines))
    body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + idat + png.byteslice(-12, 12)
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'accepts a PNG with one zlib stream split across consecutive IDAT chunks' do
    data = png.byteslice(56, 10)
    chunks = png_chunk('IDAT', data.byteslice(0, 1)) + png_chunk('IDAT', data.byteslice(1..))
    body = png.byteslice(0, 48) + chunks + png.byteslice(-12, 12)
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  { 'IHDR' => 29, 'PLTE' => 44, 'IDAT' => 66, 'IEND' => 78 }.each do |chunk, crc_offset|
    it "rejects a PNG with an invalid #{chunk} CRC and preserves the destination" do
      body = png.dup
      body.setbyte(crc_offset, body.getbyte(crc_offset) ^ 1)
      expect_failed_download("Content-Type: image/png\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  {
    'jpeg' => {
      'only start and end markers around text' => "\xff\xd8\xff<html>Unavailable</html>\xff\xd9".b,
      'a short frame header' => "\xff\xd8\xff\xe0\x00\x04\x00\x00\xff\xc0\x00\x04\x08\x00\xff\xd9".b,
      'a scan header without scan data' => File.binread('spec/files/images/pixel.jpeg').byteslice(0...-6) +
        "\xff\xd9".b
    },
    'gif' => {
      'only metadata before the trailer' => File.binread('spec/files/images/pixel.gif').byteslice(0, 57) + ';',
      'an image descriptor without image data' => File.binread('spec/files/images/pixel.gif').byteslice(0, 68) +
        "\x00;",
      'a data sub-block that consumes the trailer' => File.binread('spec/files/images/pixel.gif').byteslice(0, 68) +
        "\x04\x44\x01\x00;",
      'a missing trailer after a complete image' => File.binread('spec/files/images/pixel.gif').byteslice(0...-1),
      'an extension introducer without a label' =>
        File.binread('spec/files/images/pixel.gif').byteslice(0...-1) + "\x21",
      'a truncated comment extension after a complete image' =>
        File.binread('spec/files/images/pixel.gif').byteslice(0...-1) + "\x21\xfe\x03ab".b,
      'an unknown block marker before the trailer' => File.binread('spec/files/images/pixel.gif').insert(-2, "\x01")
    }
  }.each do |format, invalid_bodies|
    invalid_bodies.each do |problem, body|
      it "rejects #{format} with #{problem} and preserves the destination" do
        expect_failed_download("Content-Type: image/#{format}\r\nContent-Length: #{body.bytesize}", body, IOError,
                               message: 'Image response body is not a supported image')
      end
    end
  end

  {
    'a one-byte payload' => "\x21\xf9\x01\x00\x00",
    'an extra sub-block before the terminator' => "\x21\xf9\x04\x00\x00\x00\x00\x01\x00\x00"
  }.each do |problem, extension|
    it "rejects a GIF with #{problem} in its graphic control extension and preserves the destination" do
      body = File.binread('spec/files/images/pixel.gif')
      body[19, 8] = extension.b
      expect_failed_download("Content-Type: image/gif\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  { 'application' => 0xff, 'plain text' => 0x01 }.each do |name, label|
    it "rejects a GIF with a missing #{name} extension header and preserves the destination" do
      body = File.binread('spec/files/images/pixel.gif').insert(57, [0x21, label, 0].pack('C*'))
      expect_failed_download("Content-Type: image/gif\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  { 'foreground' => [2, 1], 'background' => [0, 2] }.each do |field, (foreground, background)|
    it "rejects a GIF plain text #{field} outside the global color table and preserves the destination" do
      header = [0, 0, 1, 1, 1, 1, foreground, background].pack('v4C4')
      body = File.binread('spec/files/images/pixel.gif').insert(19, "\x21\x01\x0c" + header + "\x01A\x00")

      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  it 'rejects a JPEG that ends after its metadata without a frame and preserves the destination' do
    jpeg = File.binread('spec/files/images/pixel.jpeg')
    body = jpeg.byteslice(0, jpeg.index("\xff\xc0".b))

    expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'rejects invalid sampling in the last baseline JPEG component before native decoding' do
    jpeg = File.binread('spec/files/images/pixel.jpeg')
    frame = jpeg.index("\xff\xc0".b)
    jpeg.setbyte(frame + 11 + (2 * 3), 0x10)

    expect_failed_download("Content-Length: #{jpeg.bytesize}", jpeg, IOError,
                           message: 'Image response body is not a supported image') do
      expect(jpeg_loader).not_to receive(:available?)
    end
  end

  context 'when the JPEG decoder is available' do
    let(:jpeg) { File.binread('spec/files/images/pixel.jpeg') }

    before do
      require 'irasutoya/jpeg_decoder'
    rescue LoadError
      skip 'TurboJPEG is unavailable'
    end

    it 'rejects a JPEG with truncated entropy data' do
      body = jpeg.byteslice(0...-5) + "\xff\xd9".b
      expect_failed_download("Content-Type: image/jpeg\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  {
    'an undefined LZW code' => "\x01\x3c",
    'a missing LZW end code' => "\x01\x04",
    'too few decoded pixels' => "\x01\x2c",
    'too many decoded pixels' => "\x02\x04\x0a"
  }.each do |problem, data|
    it "rejects a GIF with #{problem} and preserves the destination" do
      body = File.binread('spec/files/images/pixel.gif').byteslice(0, 68) + data.b + "\x00;"
      expect_failed_download("Content-Type: image/gif\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  it 'saves a GIF whose background color is the last entry in the global color table' do
    body = File.binread('spec/files/images/pixel.gif')
    body.setbyte(11, 1)

    expect_successful_download(body)
  end

  it 'rejects a GIF background index outside the global color table and preserves the destination' do
    body = File.binread('spec/files/images/pixel.gif')
    body.setbyte(11, 2)

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'rejects a GIF pixel outside the global color table and preserves the destination' do
    body = File.binread('spec/files/images/pixel.gif')
    body.setbyte(69, 0x54) # Clear, color index 2, end.

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'rejects a GIF pixel outside its local color table even when the global table contains that index' do
    body = File.binread('spec/files/images/pixel.gif')
    body.setbyte(10, 0xf1)
    body.setbyte(66, 0x80)
    body.setbyte(69, 0x54)
    body[67, 0] = "\0" * 6
    body[19, 0] = "\0" * 6

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  it 'saves a GIF whose local color table contains a pixel index outside the global color table' do
    body = File.binread('spec/files/images/pixel.gif')
    body.setbyte(66, 0x81)
    body.setbyte(69, 0x54)
    body[67, 0] = "\0" * 12

    expect_successful_download(body)
  end

  it 'ignores the background index in a GIF with only a local color table' do
    body = File.binread('spec/files/images/pixel.gif')
    body.setbyte(10, 0)
    body.setbyte(11, 2)
    body.setbyte(66, 0x80)
    body[67, 0] = body.byteslice(13, 6)
    body.slice!(13, 6)

    expect_successful_download(body)
  end

  it 'rejects a GIF without a color table and preserves the destination' do
    body = File.binread('spec/files/images/pixel.gif')
    body.setbyte(10, 0)
    body.slice!(13, 6)

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  { 'width' => 62, 'height' => 64 }.each do |dimension, offset|
    it "rejects a GIF with zero image #{dimension} and preserves the destination" do
      body = File.binread('spec/files/images/pixel.gif')
      body[offset, 2] = "\0\0"
      expect_failed_download("Content-Type: image/gif\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  vp8_chunk = File.binread('spec/files/images/pixel.webp').byteslice(12..)
  still_header = 'VP8X' + [10].pack('V') + ("\0" * 10)
  alpha_header = 'VP8X' + [10].pack('V') + "\x10" + ("\0" * 9)
  alpha_chunk = 'ALPH' + [2].pack('V') + "\x00\x40"
  corrupt_alpha_chunk = 'ALPH' + [2].pack('V') + "\x01\x00"
  vp8_without_tokens = 'VP8 ' + [24].pack('V') + vp8_chunk.byteslice(8, 24)
  vp8l_chunk = File.binread('spec/files/images/pixel-lossless.webp').byteslice(12..)
  truncated_vp8l = vp8l_chunk.byteslice(8...-2)
  truncated_vp8l_chunk = 'VP8L' + [truncated_vp8l.bytesize].pack('V') + truncated_vp8l
  animation_header = 'VP8X' + [10].pack('V') + "\x02" + ("\0" * 9) + 'ANIM' + [6].pack('V') + ("\0" * 6)
  profile_chunk = 'ICCP' + [1].pack('V') + "x\0"
  lossless_frame = 'ANMF' + [16 + vp8l_chunk.bytesize].pack('V') + ("\0" * 16) + vp8l_chunk

  [false, true].each do |animated|
    context "with an #{animated ? 'animated' : 'extended'} WebP alpha plane" do
      it 'rejects one sample for a 2x2 frame before checking libwebp and preserves the destination' do
        body = alpha_webp(vp8_chunk, 2, "\0\x40", animated: animated)
        expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                               message: 'Image response body is not a supported image') do
          expect(webp_loader).not_to receive(:available?)
        end
      end

      it 'rejects three filtered samples for a 2x2 frame without libwebp' do
        body = alpha_webp(vp8_chunk, 2, "\x04abc", animated: animated)
        expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                               message: 'Image response body is not a supported image') do
          allow(webp_loader).to receive(:available?).and_return(false)
        end
      end

      it 'accepts all four samples for a 2x2 frame without libwebp' do
        body = alpha_webp(vp8_chunk, 2, "\0abcd", animated: animated)
        expect_successful_download(body) { allow(webp_loader).to receive(:available?).and_return(false) }
      end

      it 'accepts a compressed alpha plane shorter than the pixel count' do
        alpha = ['010750c088084444ff03'].pack('H*')
        expect_successful_download(alpha_webp(vp8_chunk, 8, alpha, animated: animated))
      end
    end
  end

  [2, 3].each do |method|
    pair = 'ALPH' + [2, method, 64].pack('VCC') + vp8_chunk
    frame = ("\0" * 16) + pair
    {
      'still' => alpha_header + pair,
      'animation' => animation_header.sub("\x02", "\x12") + 'ANMF' + [frame.bytesize].pack('V') + frame
    }.each do |kind, chunks|
      it "rejects a WebP #{kind} with reserved alpha compression method #{method} before checking libwebp" do
        body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
        expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                               message: 'Image response body is not a supported image') do
          expect(webp_loader).not_to receive(:available?)
        end
      end
    end
  end

  it 'saves a WebP animation with an ancillary chunk before its frame' do
    chunks = animation_header + 'TEST' + [1].pack('V') + "x\0" + lossless_frame
    body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks

    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  # Compressed ALPH uses the VP8L bitstream without its five-byte image header.
  compressed_alpha = "\x01" + vp8l_chunk.byteslice(13, vp8l_chunk.unpack1('@4V') - 5)
  compressed_chunk = 'ALPH' + [compressed_alpha.bytesize].pack('V') + compressed_alpha + "\0"
  {
    'paired image data' => alpha_chunk,
    'an ancillary chunk before VP8' => alpha_chunk + 'TEST' + [1].pack('V') + "x\0",
    'filtered uncompressed alpha' => 'ALPH' + [2, 4, 64].pack('VCC'),
    'losslessly compressed alpha' => compressed_chunk
  }.each do |kind, alpha|
    it "validates a lossy WebP with transparency and #{kind} before replacing the destination" do
      chunks = alpha_header + alpha + vp8_chunk
      body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
      with_response("Content-Length: #{body.bytesize}", body) do |url|
        self.image_urls = [url]
        with_destination do |path, _dir|
          expect(illustration.download_image(path)).to eq(body.bytesize)
          expect(File.binread(path)).to eq(body)
        end
      end
    end
  end

  it 'saves a WebP animation at both pixel limits with lossy alpha and lossless frames' do
    stub_const('Irasutoya::ImageValidator::AnimationBudget::MAX_TOTAL_FRAME_PIXELS', 2)
    frames = [alpha_chunk + vp8_chunk, vp8l_chunk].map.with_index do |chunk, x|
      frame_header = [x].pack('C') + ("\0" * 11) + [100].pack('V')
      'ANMF' + [frame_header.bytesize + chunk.bytesize].pack('V') + frame_header + chunk
    end
    chunks = animation_header.dup
    chunks.setbyte(8, 0x12)
    chunks[12, 6] = [8191, 5119].map { |dimension| [dimension].pack('V').byteslice(0, 3) }.join
    chunks += frames.join
    body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  it 'rejects a WebP animation with an oversized canvas and a one-pixel frame, preserving the destination' do
    chunks = animation_header.dup
    chunks[12, 6] = [8191, 5120].map { |dimension| [dimension].pack('V').byteslice(0, 3) }.join
    chunks += 'ANMF' + [16 + vp8l_chunk.bytesize].pack('V') + ("\0" * 16) + vp8l_chunk
    body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image') do
      expect(webp_validator).not_to receive(:webp_animation_chunk)
    end
  end

  it 'rejects a WebP frame before decoding when the animation exceeds its pixel budget' do
    stub_const('Irasutoya::ImageValidator::AnimationBudget::MAX_TOTAL_FRAME_PIXELS', 2)
    frame = 'ANMF' + [16 + vp8l_chunk.bytesize].pack('V') + ("\0" * 16) + vp8l_chunk
    chunks = animation_header + (frame * 3)
    body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image') do
      expect(webp_validator).to receive(:webp_decode_valid?).with(1, 1).twice.and_call_original
    end
  end

  it 'saves a WebP animation with 1024 one-pixel frames followed by an ancillary chunk' do
    chunks = animation_header + (lossless_frame * 1024) + 'TEST' + [1].pack('V') + "x\0"
    body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks

    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  it 'rejects the 1025th one-pixel WebP frame before validating its payload' do
    chunks = animation_header + (lossless_frame * 1025)
    body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image') do
      expect(webp_validator).to receive(:webp_chunks_valid?).exactly(1024).times.and_call_original
    end
  end

  it 'preserves the destination when a WebP animation exceeds 1024 frames without libwebp' do
    chunks = animation_header + (lossless_frame * 1025)
    body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks

    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image') do
      expect(webp_loader).to receive(:available?).exactly(1024).times.and_return(false)
    end
  end

  it 'preserves the destination when a WebP animation exceeds its pixel budget without libwebp' do
    stub_const('Irasutoya::ImageValidator::AnimationBudget::MAX_TOTAL_FRAME_PIXELS', 2)
    frame = 'ANMF' + [16 + vp8l_chunk.bytesize].pack('V') + ("\0" * 16) + vp8l_chunk
    chunks = animation_header + (frame * 3)
    body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image') do
      expect(webp_loader).to receive(:available?).twice.and_return(false)
    end
  end

  it 'rejects a WebP animation canvas of 2**32 pixels and preserves the destination' do
    chunks = animation_header.dup
    chunks[12, 6] = "\xff\xff\x00".b * 2
    chunks += 'ANMF' + [16 + vp8l_chunk.bytesize].pack('V') + ("\0" * 16) + vp8l_chunk
    body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  {
    'a horizontal offset outside the canvas' => [0, 1],
    'a vertical offset outside the canvas' => [3, 1],
    'a width outside the canvas' => [6, 2],
    'a height outside the canvas' => [9, 2],
    'a declared width larger than the encoded width' => [6, 1],
    'a declared height larger than the encoded height' => [9, 1]
  }.each do |problem, (offset, value)|
    it "rejects an animation frame with #{problem} and preserves the destination" do
      chunks = animation_header.dup
      chunks.setbyte(12, 1)
      chunks.setbyte(15, 1)
      frame = "\0" * 16
      frame.setbyte(offset, value)
      chunks += 'ANMF' + [frame.bytesize + vp8l_chunk.bytesize].pack('V') + frame + vp8l_chunk
      body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
      expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  {
    'two lossy bitstreams' => [animation_header, vp8_chunk * 2],
    'two lossless bitstreams' => [animation_header, vp8l_chunk * 2],
    'both a lossy bitstream with alpha and a lossless bitstream' =>
      [animation_header.sub("\x02", "\x12"), alpha_chunk + vp8_chunk + vp8l_chunk]
  }.each do |problem, (header, frame_chunks)|
    it "rejects an animation frame with #{problem} and preserves the destination" do
      frame = ("\0" * 16) + frame_chunks
      chunks = header + 'ANMF' + [frame.bytesize].pack('V') + frame
      body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
      expect_failed_download("Content-Type: image/webp\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  it 'rejects corrupt compressed data in a large WebP and preserves the destination' do
    begin
      require 'irasutoya/webp_decoder'
    rescue LoadError
      skip 'libwebp is unavailable'
    end

    body = File.binread('spec/files/images/large-lossless.webp', 25) + "\0"
    body[4, 4] = [body.bytesize - 8].pack('V')
    body[16, 4] = [6].pack('V')
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  { 'lossy' => vp8_chunk, 'lossless' => vp8l_chunk }.each do |format, chunks|
    it "saves a structurally valid #{format} WebP when libwebp cannot be loaded" do
      body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
      expect_successful_download(body) do
        expect(webp_loader).to receive(:available?).and_return(false)
      end
    end
  end

  it 'preserves the destination for a truncated WebP when libwebp cannot be loaded' do
    body = File.binread('spec/files/images/pixel.webp').byteslice(0...-2)
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image') do
      allow(webp_loader).to receive(:available?).and_return(false)
    end
  end

  {
    'a truncated chunk header' => 'VP8 ',
    'an empty image chunk' => 'VP8L' + [0].pack('V'),
    'a truncated image payload' => vp8_chunk.byteslice(0...-2),
    'a VP8L payload that ends before its declared length' => vp8l_chunk.byteslice(0...-2),
    'an invalid VP8 start code' => vp8_chunk.dup.tap { |chunk| chunk.setbyte(11, 0) },
    'a VP8 interframe' => vp8_chunk.dup.tap { |chunk| chunk.setbyte(8, chunk.getbyte(8) | 1) },
    'an invalid VP8 profile' => vp8_chunk.dup.tap { |chunk| chunk.setbyte(8, chunk.getbyte(8) | 8) },
    'an invisible VP8 frame' => vp8_chunk.dup.tap { |chunk| chunk.setbyte(8, chunk.getbyte(8) & ~0x10) },
    'a zero-width VP8 frame' => vp8_chunk.dup.tap { |chunk| chunk[14, 2] = "\0\0" },
    'a VP8 partition that extends past its chunk' => vp8_chunk.dup.tap { |chunk| chunk.setbyte(9, 0xff) },
    'missing VP8 token data in a complete chunk' => vp8_without_tokens,
    'an alpha chunk without a following image' => alpha_header + alpha_chunk,
    'corrupt compressed alpha in a lossy image' => alpha_header + corrupt_alpha_chunk + vp8_chunk,
    'corrupt compressed alpha after a valid animation frame' => animation_header.sub("\x02", "\x12") +
      'ANMF' + [16 + vp8l_chunk.bytesize].pack('V') + ("\0" * 16) + vp8l_chunk +
      'ANMF' + [16 + corrupt_alpha_chunk.bytesize + vp8_chunk.bytesize].pack('V') + ("\0" * 16) +
      corrupt_alpha_chunk + vp8_chunk,
    'missing VP8 token data after a valid animation frame' => animation_header +
      'ANMF' + [16 + vp8l_chunk.bytesize].pack('V') + ("\0" * 16) + vp8l_chunk +
      'ANMF' + [16 + vp8_without_tokens.bytesize].pack('V') + ("\0" * 16) + vp8_without_tokens,
    'truncated VP8L data in a complete chunk' => truncated_vp8l_chunk,
    'truncated VP8L data in an animation frame' => animation_header +
      'ANMF' + [16 + truncated_vp8l_chunk.bytesize].pack('V') + ("\0" * 16) + truncated_vp8l_chunk,
    'an invalid VP8L signature' => vp8l_chunk.dup.tap { |chunk| chunk.setbyte(8, 0) },
    'an invalid VP8L version' => vp8l_chunk.dup.tap { |chunk| chunk.setbyte(12, 0x20) },
    'a color profile after still image data' => still_header.dup.tap { |header| header.setbyte(8, 0x20) } +
      vp8l_chunk + profile_chunk,
    'a color profile after an animation frame' => animation_header.sub("\x02", "\x22") + lossless_frame + profile_chunk,
    'an extended header without image data' => still_header,
    'a duplicate extended header before a still image' => still_header + still_header + vp8l_chunk,
    'an animation header before a still image' => animation_header.sub("\x02", "\x00") + vp8l_chunk,
    'an animation frame before a still image' => still_header + lossless_frame + vp8l_chunk,
    'a chunk missing its padding byte' => vp8_chunk + 'EXIF' + [1].pack('V') + 'x',
    'nonzero padding in a standalone lossless chunk' => vp8l_chunk.dup.tap { |chunk| chunk.setbyte(-1, 1) },
    'nonzero padding in an ancillary chunk' => animation_header + 'TEST' + [1].pack('V') + "x\x01" +
      lossless_frame,
    'nonzero padding in an animation frame subchunk' => animation_header +
      lossless_frame.dup.tap { |frame| frame.setbyte(-1, 1) },
    'an animation frame after a still image' => vp8l_chunk + lossless_frame,
    'top-level still image data after an animation frame' => animation_header + lossless_frame + vp8l_chunk,
    'an animation frame without image data' => animation_header + 'ANMF' + [16].pack('V') + ("\0" * 16)
  }.each do |problem, chunks|
    it "rejects WebP with #{problem} and preserves the destination" do
      body = 'RIFF' + [4 + chunks.bytesize].pack('V') + 'WEBP' + chunks
      expect_failed_download("Content-Type: image/webp\r\nContent-Length: #{body.bytesize}", body, IOError,
                             message: 'Image response body is not a supported image')
    end
  end

  it 'rejects partial content before reading the body and preserves the existing destination' do
    expect_any_instance_of(Net::HTTPPartialContent).not_to receive(:read_body)
    headers = "Content-Length: 3\r\nContent-Range: bytes 0-2/100"
    with_response(headers, 'abc', status: '206 Partial Content') do |url|
      self.image_urls = [url]
      with_destination do |path, dir|
        expect { illustration.download_image(path) }.to raise_error(Net::HTTPError, '206 Partial Content')
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  { '204 No Content' => 'Content-Type: image/png', '200 OK' => 'Content-Length: 0' }.each do |status, headers|
    it "raises IOError and preserves the destination when #{status} has an empty body" do
      with_response(headers, '', status: status) do |url|
        self.image_urls = [url]
        with_destination do |path, dir|
          expect { illustration.download_image(path) }.to raise_error(IOError, 'Image response body is empty')
          expect(File.binread(path)).to eq('existing image')
          expect(Dir.children(dir)).to eq(['image.png'])
        end
      end
    end
  end

  [1, -1].each do |index|
    it "downloads the second image at index #{index}" do
      second = png
      with_response("Content-Length: #{second.bytesize}", second) do |second_url|
        self.image_urls = ['http://unused.invalid/first.png', second_url]
        Tempfile.create('irasuto-image') do |file|
          illustration.download_image(file.path, index: index)

          expect(File.binread(file.path)).to eq(second)
        end
      end
    end
  end

  it 'publishes the validated image when a writer replaces the visible staging path' do
    self.image_urls = ['https://images.example/image.png']
    with_destination do |path, dir|
      File.chmod(0o777, dir)
      allow(Irasutoya::ResponseFetcher).to receive(:stream) do |*, &write|
        staging = Dir.glob(File.join(dir, '.irasuto-image-*')).fetch(0)
        write.call(png)
        File.rename(staging, File.join(dir, 'moved'))
        if File.directory?(File.join(dir, 'moved'))
          Dir.mkdir(staging)
          File.binwrite(File.join(staging, 'image'), 'unvalidated image')
        else
          File.binwrite(staging, 'unvalidated image')
        end
        png.bytesize
      end

      expect(illustration.download_image(path)).to eq(png.bytesize)
      expect(File.binread(path)).to eq(png)
    end
  end

  it 'publishes in the resolved directory when its parent path is replaced during streaming' do
    self.image_urls = ['https://images.example/image.png']
    Dir.mktmpdir('irasuto-download') do |root|
      parent = File.join(root, 'parent')
      moved = File.join(root, 'moved')
      path = File.join(parent, 'image.png')
      resolved_image = File.join(moved, 'image.png')
      Dir.mkdir(parent)
      File.binwrite(path, 'existing image')
      File.chmod(0o640, path)

      allow(Irasutoya::ResponseFetcher).to receive(:stream) do |*, &write|
        write.call(png)
        File.rename(parent, moved)
        Dir.mkdir(parent)
        File.binwrite(path, 'substitute image')
        File.chmod(0o600, path)
        png.bytesize
      end

      File.open(path, 'rb') do |existing|
        expect(illustration.download_image(path)).to eq(png.bytesize)
        expect(existing.read).to eq('existing image')
      end
      expect(File.binread(path)).to eq('substitute image')
      expect(File.stat(path).mode & 0o777).to eq(0o600)
      expect(File.binread(resolved_image)).to eq(png)
      expect(File.stat(resolved_image).mode & 0o777).to eq(0o640)
    end
  end

  it 'stages in the destination directory when procfs descriptor paths are unavailable' do
    self.image_urls = ['https://images.example/image.png']
    with_destination do |path, dir|
      allow(File).to receive(:directory?).and_call_original
      allow(File).to receive(:directory?).with(a_string_starting_with('/proc/self/fd/')).and_return(false)
      expect(Dir).to receive(:mktmpdir).with(anything, File.realpath(dir)).and_call_original
      allow(Irasutoya::ResponseFetcher).to receive(:stream).and_yield(png).and_return(png.bytesize)

      expect(illustration.download_image(path)).to eq(png.bytesize)
      expect(File.binread(path)).to eq(png)
      expect(Dir.children(dir)).to eq(['image.png'])
    end
  end

  it 'stages and publishes in the open parent when its path is replaced before staging' do
    skip 'Requires Linux with procfs' unless RUBY_PLATFORM.include?('linux') && File.directory?('/proc/self/fd')

    self.image_urls = ['https://images.example/image.png']
    Dir.mktmpdir('irasuto-download') do |root|
      parent = File.join(root, 'parent')
      moved = File.join(root, 'moved')
      path = File.join(parent, 'image.png')
      Dir.mkdir(parent)
      Irasutoya.const_get(:ImageStaging)
      destination = Irasutoya.const_get(:DownloadDestination)
      expect(destination).to receive(:open_directory).and_wrap_original do |open_directory, directory|
        open_directory.call(directory).tap do
          File.rename(directory, moved)
          Dir.mkdir(directory)
        end
      end
      allow(Irasutoya::ResponseFetcher).to receive(:stream) do |*, &write|
        expect(Dir.children(moved)).to include(a_string_starting_with('.irasuto-image-'))
        write.call(png)
        png.bytesize
      end

      expect(illustration.download_image(path)).to eq(png.bytesize)
      expect(File.binread(File.join(moved, File.basename(path)))).to eq(png)
      expect(Dir.children(moved)).to eq(['image.png'])
      expect(Dir.children(parent)).to be_empty
    end
  end

  [false, true].each do |existing|
    action = existing ? 'replaces' : 'creates'
    it "#{action} an image in a directory with write and search permissions only" do
      with_destination do |path, dir|
        File.unlink(path) unless existing
        File.chmod(0o300, dir)
        skip 'Process can read directories without read permission' if File.readable?(dir)

        with_response("Content-Length: #{png.bytesize}", png) do |url|
          self.image_urls = [url]
          expect(illustration.download_image(path)).to eq(png.bytesize)
        end
        expect(File.binread(path)).to eq(png)
      ensure
        File.chmod(0o700, dir)
      end
    end
  end

  it 'atomically replaces the destination and preserves its access permissions' do
    with_destination do |path, _dir|
      File.chmod(0o640, path)
      with_response("Content-Length: #{png.bytesize}", png) do |url|
        self.image_urls = [url]
        File.open(path, 'rb') do |existing|
          expect(illustration.download_image(path)).to eq(png.bytesize)
          expect(existing.read).to eq('existing image')
          expect(File.binread(path)).to eq(png)
          expect(File.stat(path).mode & 0o777).to eq(0o640)
        end
      end
    end
  end

  context 'with Linux POSIX ACLs' do
    before do
      skip 'POSIX ACL tests require Linux' unless RUBY_PLATFORM.include?('linux')

      require 'irasutoya/access_acl'
    end

    let(:named_uid) { mapped_acl_id('uid', Process.uid) }
    let(:named_gid) { mapped_acl_id('gid', Process.gid) }
    let(:extended_acl) { "g::---,u:#{named_uid}:r--,g:#{named_gid}:---" }

    [false, true].each do |named_entries|
      it "inherits the default ACL for new images #{named_entries ? 'with' : 'without'} named entries" do
        previous_umask = File.umask(0o022)
        with_destination do |path, dir|
          File.unlink(path)
          defaults = 'd:u::rwx,d:g::---,d:o::---'
          defaults += ",d:u:#{named_uid}:r--,d:g:#{named_gid}:---" if named_entries
          set_access_acl(dir, defaults)
          ordinary_file = File.join(dir, 'ordinary')
          File.open(ordinary_file, 'w', 0o666).close

          validator = Irasutoya.const_get(:ImageValidator)
          expect(validator).to receive(:valid?).and_wrap_original do |validate, file, bytes|
            expect(file.stat.mode & 0o077).to eq(0)
            validate.call(file, bytes)
          end

          with_response("Content-Length: #{png.bytesize}", png) do |url|
            self.image_urls = [url]
            expect(illustration.download_image(path)).to eq(png.bytesize)
          end

          expect(File.binread(path)).to eq(png)
          expect(File.stat(path).mode & 0o007).to eq(0)
          expect(access_acl(path)).to eq(access_acl(ordinary_file))
          expect(Dir.children(dir)).to contain_exactly('image.png', 'ordinary')
        end
      ensure
        File.umask(previous_umask)
      end
    end

    it 'preserves named entries and the owning group permissions' do
      with_destination do |path, _dir|
        File.chmod(0o600, path)
        set_access_acl(path, extended_acl)
        original_acl = access_acl(path)
        expect(File.stat(path).mode & 0o777).to eq(0o640)

        with_response("Content-Length: #{png.bytesize}", png) do |url|
          self.image_urls = [url]
          expect(illustration.download_image(path)).to eq(png.bytesize)
        end

        expect(File.binread(path)).to eq(png)
        expect(access_acl(path)).to eq(original_acl)
      end
    end

    it 'clears inherited named entries when the destination has a minimal ACL' do
      with_destination do |path, dir|
        File.chmod(0o640, path)
        original_acl = access_acl(path)
        set_access_acl(dir, "d:u:#{named_uid}:r--")

        with_response("Content-Length: #{png.bytesize}", png) do |url|
          self.image_urls = [url]
          expect(illustration.download_image(path)).to eq(png.bytesize)
        end

        expect(File.binread(path)).to eq(png)
        expect(access_acl(path)).to eq(original_acl)
      end
    end

    it 'preserves the destination mode when there is no inherited ACL to clear' do
      with_destination do |path, _dir|
        File.chmod(0o640, path)
        stub_acl_removal_error(Errno::ENODATA)

        with_response("Content-Length: #{png.bytesize}", png) do |url|
          self.image_urls = [url]
          expect(illustration.download_image(path)).to eq(png.bytesize)
        end

        expect(File.binread(path)).to eq(png)
        expect(File.stat(path).mode & 0o777).to eq(0o640)
      end
    end

    it 'keeps the original image and cleans up when clearing the inherited ACL is denied' do
      with_destination do |path, dir|
        original = File.stat(path)
        stub_acl_removal_error(Errno::EPERM)

        with_response("Content-Length: #{png.bytesize}", png) do |url|
          self.image_urls = [url]
          expect { illustration.download_image(path) }.to raise_error(Errno::EPERM, /clear inherited access ACL/)
        end

        expect(File.binread(path)).to eq('existing image')
        expect(File.stat(path)).to have_attributes(ino: original.ino, mode: original.mode)
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end

    it 'leaves the original file intact and cleans up when reading its access ACL fails' do
      with_destination do |path, dir|
        original = File.stat(path)
        acl = Irasutoya.const_get(:AccessACL)
        allow(acl).to receive(:fgetxattr).and_return(-1)
        allow(FFI).to receive(:errno).and_return(Errno::EIO::Errno)

        with_response("Content-Length: #{png.bytesize}", png) do |url|
          self.image_urls = [url]
          expect { illustration.download_image(path) }.to raise_error(Errno::EIO, /read destination access ACL/)
        end

        expect(File.binread(path)).to eq('existing image')
        expect(File.stat(path).ino).to eq(original.ino)
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end

    it 'leaves the original inode and ACL intact when applying the access ACL fails' do
      with_destination do |path, dir|
        set_access_acl(path, extended_acl)
        original_acl = access_acl(path)
        original = File.stat(path)
        acl = Irasutoya.const_get(:AccessACL)
        allow(acl).to receive(:fsetxattr).and_return(-1)
        allow(FFI).to receive(:errno).and_return(Errno::EPERM::Errno)

        with_response("Content-Length: #{png.bytesize}", png) do |url|
          self.image_urls = [url]
          expect { illustration.download_image(path) }.to raise_error(Errno::EPERM, /set replacement access ACL/)
        end

        expect(File.binread(path)).to eq('existing image')
        expect(File.stat(path)).to have_attributes(ino: original.ino, gid: original.gid, mode: original.mode)
        expect(access_acl(path)).to eq(original_acl)
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end

    def stub_acl_removal_error(error)
      acl = Irasutoya.const_get(:AccessACL)
      allow(acl).to receive(:fgetxattr).and_return(-1)
      allow(acl).to receive(:fremovexattr).and_return(-1)
      allow(FFI).to receive(:errno).and_return(Errno::ENODATA::Errno, error::Errno)
    end

    def mapped_acl_id(kind, current)
      candidate = current == 65_534 ? 65_533 : 65_534
      mapped = File.foreach("/proc/self/#{kind}_map").any? do |line|
        first, _, length = line.split.map(&:to_i)
        candidate.between?(first, first + length - 1)
      end
      mapped ? candidate : current
    rescue Errno::ENOENT
      candidate
    end

    def set_access_acl(path, entries)
      output, status = Open3.capture2e('setfacl', '-m', entries, path)
      skip 'Filesystem does not support POSIX ACLs' if !status.success? && output.include?('Operation not supported')
      expect(status).to be_success, output
    rescue Errno::ENOENT
      skip 'setfacl is required'
    end

    def access_acl(path)
      output, status = Open3.capture2e('getfacl', '-cn', '--', path)
      expect(status).to be_success, output
      output
    rescue Errno::ENOENT
      skip 'getfacl is required'
    end
  end

  [0o640, 0o660].each do |mode|
    it "preserves the existing group and mode #{mode.to_s(8)} when new files have a different group" do
      with_destination do |path, _dir|
        group = assign_alternate_group(path)
        File.chmod(mode, path)

        with_response("Content-Length: #{png.bytesize}", png) do |url|
          self.image_urls = [url]
          expect(illustration.download_image(path)).to eq(png.bytesize)
          expect(File.binread(path)).to eq(png)
          expect(File.stat(path)).to have_attributes(gid: group)
          expect(File.stat(path).mode & 0o777).to eq(mode)
        end
      end
    end
  end

  it 'leaves the original image intact when setting the replacement group fails' do
    with_destination do |path, dir|
      File.chmod(0o660, path)
      original = File.stat(path)
      allow(image_validator).to receive(:valid?).and_wrap_original do |validate, file, bytes|
        metadata = file.stat
        allow(metadata).to receive(:gid).and_return(original.gid + 1)
        allow(file).to receive(:stat).and_return(metadata)
        expect(file).to receive(:chown).with(nil, original.gid) do
          expect(file.stat.mode & 0o070).to eq(0)
          raise Errno::EPERM
        end
        validate.call(file, bytes)
      end

      with_response("Content-Length: #{png.bytesize}", png) do |url|
        self.image_urls = [url]
        expect { illustration.download_image(path) }.to raise_error(Errno::EPERM)
        expect(File.binread(path)).to eq('existing image')
        expect(File.stat(path)).to have_attributes(ino: original.ino, gid: original.gid, mode: original.mode)
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  { 0o027 => 0o640, 0o477 => 0o200, 0o777 => 0o000 }.each do |mask, mode|
    it "applies umask #{format('%04o', mask)} when creating a new image" do
      with_destination do |path, dir|
        File.unlink(path)
        with_response("Content-Length: #{png.bytesize}", png) do |url|
          self.image_urls = [url]
          previous_umask = File.umask(mask)
          expect(illustration.download_image(path)).to eq(png.bytesize)
          expect(File.stat(path).mode & 0o777).to eq(mode)
          expect(Dir.children(dir)).to eq(['image.png'])
        ensure
          File.umask(previous_umask) if previous_umask
        end
      end
    end
  end

  it 'downloads under a restrictive umask on Linux without procfs' do
    skip 'Linux only' unless RUBY_PLATFORM.include?('linux')

    filesystem = Irasutoya.const_get(:PosixFilesystem)
    allow(filesystem).to receive(:fchmodat).and_wrap_original do |chmod, *args|
      result = chmod.call(*args)
      unsupported = [Errno::ENOSYS::Errno, Errno::EINVAL::Errno, Errno::EOPNOTSUPP::Errno]
      skip 'fchmodat with AT_EMPTY_PATH is unavailable' if result.negative? && unsupported.include?(FFI.errno)
      result
    end
    allow(File).to receive(:chmod).and_call_original
    allow(File).to receive(:chmod).with(anything, a_string_starting_with('/proc/self/fd/')).and_raise(Errno::ENOENT)

    with_destination do |path, dir|
      File.unlink(path)
      with_response("Content-Length: #{png.bytesize}", png) do |url|
        self.image_urls = [url]
        previous_umask = File.umask(0o777)
        expect(illustration.download_image(path)).to eq(png.bytesize)
        expect(File.stat(path).mode & 0o777).to eq(0)
        expect(Dir.children(dir)).to eq(['image.png'])
      ensure
        File.umask(previous_umask) if previous_umask
      end
    end
  end

  it 'downloads under a restrictive umask when Linux fchmodat does not support AT_EMPTY_PATH' do
    skip 'Requires Linux with procfs' unless RUBY_PLATFORM.include?('linux') && File.directory?('/proc/self/fd')

    require 'irasutoya/posix_filesystem'
    filesystem = Irasutoya.const_get(:PosixFilesystem)
    expect(filesystem).to receive(:fchmodat).with(Integer, '', 0o700, filesystem::LINUX_AT_EMPTY_PATH) do
      allow(FFI).to receive(:errno) do
        allow(FFI).to receive(:errno).and_call_original
        Errno::EINVAL::Errno
      end
      -1
    end
    self.image_urls = ['https://images.example/image.png']
    allow(Irasutoya::ResponseFetcher).to receive(:stream) do |*, &write|
      write.call(png)
      png.bytesize
    end

    with_destination do |path, dir|
      original_mode = File.stat(path).mode
      previous_umask = File.umask(0o777)
      expect(illustration.download_image(path)).to eq(png.bytesize)
      expect(File.binread(path)).to eq(png)
      expect(File.stat(path).mode).to eq(original_mode)
      expect(Dir.children(dir)).to eq(['image.png'])
    ensure
      File.umask(previous_umask) if previous_umask
    end
  end

  it 'preserves an invalid staging directory substituted before the initial stat' do
    self.image_urls = ['https://images.example/image.png']
    with_destination do |path, dir|
      moved = File.join(dir, 'moved')
      replacement = File.join(dir, 'replacement')
      Dir.mkdir(replacement)
      File.chmod(0o755, replacement)
      replacement_inode = File.stat(replacement).ino
      allow(Dir).to receive(:mktmpdir).and_call_original
      parent = satisfy { |entry| File.identical?(entry, dir) }
      expect(Dir).to receive(:mktmpdir).with('.irasuto-image-', parent).and_wrap_original do |create, *args|
        staging = create.call(*args)
        File.rename(staging, moved)
        File.rename(replacement, staging)
        staging
      end

      expect(illustration).not_to receive(:stream_image)
      expect { illustration.download_image(path) }.to raise_error(IOError, 'Image staging directory is not private')
      expect(File.binread(path)).to eq('existing image')
      staging_entries = Dir.glob(File.join(dir, '.irasuto-image-*'))
      expect(staging_entries.map { |entry| File.stat(entry).ino }).to eq([replacement_inode])
      expect(Dir.children(moved)).to be_empty
    end
  end

  it 'rejects a different private staging directory opened after the initial stat' do
    self.image_urls = ['https://images.example/image.png']
    expect(Irasutoya::ResponseFetcher).not_to receive(:stream)

    with_destination do |path, dir|
      moved = File.join(dir, 'moved')
      allow(File).to receive(:open).and_call_original
      staging_path = satisfy do |entry|
        File.basename(entry).start_with?('.irasuto-image-') && File.identical?(File.dirname(entry), dir)
      end
      flags = File::RDONLY | File::NOFOLLOW | File::NONBLOCK
      expect(File).to receive(:open).with(staging_path, flags).and_wrap_original do |open, staging, mode, &block|
        File.rename(staging, moved)
        Dir.mkdir(staging, 0o700)
        open.call(staging, mode, &block)
      end

      expect { illustration.download_image(path) }.to raise_error(IOError, 'Image staging directory was replaced')
      expect(File.binread(path)).to eq('existing image')
      replacement = Dir.glob(File.join(dir, '.irasuto-image-*')).fetch(0)
      expect(Dir.children(replacement)).to be_empty
      expect(Dir.children(moved)).to be_empty
    end
  end

  [false, true].each do |replace_staging|
    failure = replace_staging ? 'leaves the substituted entry alone' : 'removes the staging directory'
    it "#{failure} when opening the staging directory fails" do
      self.image_urls = ['https://images.example/image.png']
      with_destination do |path, dir|
        allow(File).to receive(:open).and_call_original
        staging_path = satisfy do |entry|
          File.basename(entry).start_with?('.irasuto-image-') && File.identical?(File.dirname(entry), dir)
        end
        flags = File::RDONLY | File::NOFOLLOW | File::NONBLOCK
        expect(File).to receive(:open).with(staging_path, flags) do |staging, _flags|
          if replace_staging
            File.rename(staging, File.join(dir, 'moved'))
            Dir.mkdir(staging)
          end
          raise Errno::EACCES, staging
        end

        expect(illustration).not_to receive(:stream_image)
        expect { illustration.download_image(path) }.to raise_error(Errno::EACCES)
        expect(File.binread(path)).to eq('existing image')
        entries = Dir.children(dir)
        if replace_staging
          expect(entries).to contain_exactly('image.png', 'moved', a_string_starting_with('.irasuto-image-'))
        else
          expect(entries).to eq(['image.png'])
        end
      end
    end
  end

  it 'preserves the existing image when the staging directory disappears before it can be opened' do
    self.image_urls = ['https://images.example/image.png']
    expect(Irasutoya::ResponseFetcher).not_to receive(:stream)
    open_error = Errno::ENOENT.new('opening image staging directory')

    with_destination do |path, dir|
      allow(File).to receive(:open).and_call_original
      staging_path = satisfy do |entry|
        File.basename(entry).start_with?('.irasuto-image-') && File.identical?(File.dirname(entry), dir)
      end
      flags = File::RDONLY | File::NOFOLLOW | File::NONBLOCK
      expect(File).to receive(:open).with(staging_path, flags) do |staging, _flags|
        Dir.rmdir(staging)
        raise open_error
      end

      expect { illustration.download_image(path) }.to raise_error(Errno::ENOENT) do |error|
        expect(error).to equal(open_error)
      end
      expect(File.binread(path)).to eq('existing image')
      expect(Dir.children(dir)).to eq(['image.png'])
    end
  end

  context 'when POSIX image staging fails' do
    before do
      skip 'POSIX only' if Gem.win_platform?

      require 'irasutoya/posix_filesystem'
      self.image_urls = ['https://images.example/image.png']
    end

    let(:filesystem) { Irasutoya.const_get(:PosixFilesystem) }

    it 'preserves the destination and removes the staging directory when file creation fails' do
      allow(filesystem).to receive(:openat).and_call_original
      expect(filesystem).to receive(:openat).with(Integer, 'image', anything, :int, 0o600) do
        allow(FFI).to receive(:errno).and_return(Errno::ENOSPC::Errno)
        -1
      end
      expect(Irasutoya::ResponseFetcher).not_to receive(:stream)

      expect_blocked_download(/create image staging file/, Errno::ENOSPC)
    end

    it 'preserves the destination and removes the staged image when publication fails' do
      expect(Irasutoya::ResponseFetcher).to receive(:stream).and_yield(png).and_return(png.bytesize)
      expect(filesystem).to receive(:renameat) do
        allow(FFI).to receive(:errno).and_return(Errno::EACCES::Errno)
        -1
      end

      expect_blocked_download(/publish image/, Errno::EACCES)
    end
  end

  context 'when Linux denies access during destination checks' do
    before do
      skip 'Linux only' unless RUBY_PLATFORM.include?('linux')

      self.image_urls = ['https://images.example/image.png']
      expect(Irasutoya::ResponseFetcher).not_to receive(:stream)
    end

    it 'propagates permission errors when opening the parent directory' do
      with_destination do |path, dir|
        allow(File).to receive(:open).and_call_original
        allow(File).to receive(:open).with(File.realpath(dir), anything).and_raise(Errno::EACCES)

        expect { illustration.download_image(path) }.to raise_error(Errno::EACCES)
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end

    it 'propagates permission errors without retrying the existing file for writing' do
      require 'irasutoya/posix_filesystem'
      filesystem = Irasutoya.const_get(:PosixFilesystem)
      with_destination do |path, dir|
        expect(filesystem).to receive(:openat).with(Integer, File.basename(path), anything, :int, 0)
                                              .once.and_raise(Errno::EACCES)

        expect { illustration.download_image(path) }.to raise_error(Errno::EACCES)
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  it 'preserves an existing image when the destination cannot be opened for writing' do
    with_destination do |path, dir|
      File.chmod(0o444, path)
      skip 'Process can write to read-only files' if File.writable?(path)
      expect(File.writable?(dir)).to be(true)

      with_response("Content-Length: #{png.bytesize}", png) do |url|
        self.image_urls = [url]
        expect { illustration.download_image(path) }.to raise_error(Errno::EACCES)
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  it 'creates a new image when the existing destination disappears just before it is opened' do
    previous_umask = File.umask(0o027)
    with_destination do |path, dir|
      File.chmod(0o600, path)
      before_destination_write(path) { File.unlink(path) }

      with_response("Content-Length: #{png.bytesize}", png) do |url|
        self.image_urls = [url]
        expect(illustration.download_image(path)).to eq(png.bytesize)
      end
      expect(File.binread(path)).to eq(png)
      expect(File.stat(path).mode & 0o777).to eq(0o640)
      expect(Dir.children(dir)).to eq(['image.png'])
    end
  ensure
    File.umask(previous_umask)
  end

  it 'rejects a destination replaced by a symbolic link just before opening it for writing' do
    self.image_urls = ['https://images.example/image.png']
    allow(Irasutoya::ResponseFetcher).to receive(:stream).and_yield(png).and_return(png.bytesize)

    with_destination do |path, dir|
      original = File.join(dir, 'original.png')
      before_destination_write(path) do
        File.rename(path, original)
        File.symlink(original, path)
      end

      expect { illustration.download_image(path) }
        .to raise_error(ArgumentError, 'Image download destination must be a regular file')
      expect(File.readlink(path)).to eq(original)
      expect(File.binread(original)).to eq('existing image')
      expect(Dir.children(dir)).to match_array(%w[image.png original.png])
    end
  end

  it 'updates the target of a relative symbolic link while preserving the link' do
    body = png
    with_destination do |path, dir|
      link = File.join(dir, 'linked.png')
      File.symlink(File.basename(path), link)
      File.chmod(0o640, path)
      with_response("Content-Length: #{body.bytesize}", body) do |url|
        self.image_urls = [url]
        expect(illustration.download_image(link)).to eq(body.bytesize)
        expect(File.readlink(link)).to eq(File.basename(path))
        expect(File.binread(path)).to eq(body)
        expect(File.stat(path).mode & 0o777).to eq(0o640)
      end
    end
  end

  it 'creates the missing target of a dangling symbolic link' do
    body = png
    with_destination do |path, dir|
      File.unlink(path)
      link = File.join(dir, 'linked.png')
      File.symlink(path, link)
      with_response("Content-Length: #{body.bytesize}", body) do |url|
        self.image_urls = [url]
        expect(illustration.download_image(link)).to eq(body.bytesize)
        expect(File.readlink(link)).to eq(path)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  it 'rejects a named pipe and preserves its inode' do
    Dir.mktmpdir('irasuto-download') do |dir|
      pipe = File.join(dir, 'image.png')
      File.mkfifo(pipe)
      expect_pipe_destination_rejected(pipe, pipe)
    end
  end

  it 'rejects a symbolic link to a named pipe and preserves both' do
    Dir.mktmpdir('irasuto-download') do |dir|
      pipe = File.join(dir, 'image.png')
      link = File.join(dir, 'linked.png')
      File.mkfifo(pipe)
      File.symlink(File.basename(pipe), link)

      expect_pipe_destination_rejected(link, pipe)
      expect(File.readlink(link)).to eq(File.basename(pipe))
    end
  end

  it 'writes a near-limit gzip image incrementally and replaces the destination when complete' do
    body = near_limit_png
    midpoint = body.bytesize / 2
    first = Zlib.gzip(body.byteslice(0, midpoint))
    last = Zlib.gzip(body.byteslice(midpoint..))
    with_destination do |path, dir|
      between_members = lambda do |socket|
        temp_path = Dir.glob(File.join(dir, '.irasuto-image-*')).first
        sleep(0.001) until temp_path && File.size(temp_path).positive?
        expect(File.binread(path)).to eq('existing image')
        socket.write(last)
      end
      with_response(gzip_headers(first.bytesize + last.bytesize), first, after_write: between_members) do |url|
        self.image_urls = [url]
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  it 'preserves the destination and removes the temporary file when the decoded byte cap is exceeded' do
    compressed = Zlib.gzip('a' * 65_536)
    stub_const('Irasutoya::Irasuto::MAX_IMAGE_BYTES', 32_768)

    expect_failed_download(gzip_headers(compressed.bytesize), compressed, Irasutoya::ResponseTooLargeError)
  end

  it 'preserves the destination and removes the temporary file when the encoded byte cap is exceeded' do
    compressed = Zlib.gzip('image') + Zlib.gzip('')
    stub_const('Irasutoya::Irasuto::MAX_IMAGE_BYTES', compressed.bytesize - 1)

    expect_failed_download(gzip_headers(compressed.bytesize), compressed, Irasutoya::ResponseTooLargeError)
  end

  it 'preserves the destination and removes the temporary file when chunked gzip decoding fails' do
    headers = "Content-Encoding: gzip\r\nTransfer-Encoding: chunked"
    expect_failed_download(headers, "4\r\noops", Zlib::DataError)
  end

  it 'preserves the destination and closes a keep-alive connection when a chunk terminator is invalid' do
    headers = "Content-Type: image/png\r\nTransfer-Encoding: chunked"
    body = "#{png.bytesize.to_s(16)}\r\n#{png}\n\r0\r\n\r\n"

    expect_failed_download(headers, body, Net::HTTPBadResponse, message: 'Invalid HTTP chunk terminator',
                                                                connection: 'keep-alive')
  end

  it 'preserves an error raised while consuming a chunk before validating its terminator' do
    error = RuntimeError.new('Could not consume the payload')
    with_response('Transfer-Encoding: chunked', "2\r\nok\n\r0\r\n\r\n") do |url|
      expect { Irasutoya::ResponseFetcher.stream(url, max_bytes: 2) { raise error } }
        .to raise_error(RuntimeError) { |raised| expect(raised).to equal(error) }
    end
  end

  %w[identity deflate].each do |encoding|
    it "preserves the destination and removes the temporary file when #{encoding} trailers exceed the framing limit" do
      stub_const('Irasutoya::ChunkedReadGuard::MAX_FRAMING_BYTES', 64)
      payload = encoding == 'deflate' ? Zlib.deflate(png) : png
      trailer = "X-Trailer: #{'a' * 30}\r\n"
      body = "#{payload.bytesize.to_s(16)}\r\n#{payload}\r\n0\r\n#{trailer * 2}\r\n"
      headers = "Content-Encoding: #{encoding}\r\nTransfer-Encoding: chunked"

      expect_failed_download(headers, body, Irasutoya::ResponseTooLargeError, message: /chunk framing/)
    end
  end

  it 'preserves the destination and removes the temporary file when a chunk extension exceeds the framing limit' do
    stub_const('Irasutoya::ChunkedReadGuard::MAX_FRAMING_BYTES', 64)
    headers = "Content-Type: image/png\r\nTransfer-Encoding: chunked"
    body = "#{png.bytesize.to_s(16)};padding=#{'a' * 64}\r\n#{png}\r\n0\r\n\r\n"

    expect_failed_download(headers, body, Irasutoya::ResponseTooLargeError, message: /chunk framing/)
  end

  it 'preserves the destination when an incomplete deflate stream yields a valid PNG prefix' do
    comment = "Comment\0"
    padding = 16_384 - png.bytesize - png_chunk('tEXt', comment).bytesize
    text = png_chunk('tEXt', comment + ('a' * padding))
    body = png.byteslice(0...-12) + text + png.byteslice(-12..) + 'a'
    compressed = Zlib.deflate(body).byteslice(0...-4)
    headers = "Content-Encoding: deflate\r\nContent-Length: #{compressed.bytesize}"

    expect_failed_download(headers, compressed, Zlib::BufError)
  end

  it 'preserves the destination when a valid deflate-compressed PNG is followed by a second stream' do
    compressed = Zlib.deflate(png) + Zlib.deflate('trailing')
    headers = "Content-Encoding: deflate\r\nContent-Length: #{compressed.bytesize}"

    expect_failed_download(headers, compressed, Zlib::DataError)
  end

  it 'replaces the destination after a complete deflate response' do
    compressed = Zlib.deflate(png)
    headers = "Content-Encoding: deflate\r\nContent-Length: #{compressed.bytesize}"
    with_destination do |path, dir|
      with_response(headers, compressed) do |url|
        self.image_urls = [url]
        expect(illustration.download_image(path)).to eq(png.bytesize)
        expect(File.binread(path)).to eq(png)
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  it 'preserves the destination and removes the temporary file when the transfer is truncated' do
    expect_failed_download('Content-Length: 65000', 'a' * 32_768, EOFError, close_after_write: true)
  end

  it 'preserves the destination and removes the temporary file when the fetch deadline expires' do
    stub_const('Irasutoya::FetchDeadline::DEFAULT_TIMEOUT', 0.2)
    expect_failed_download('Transfer-Encoding: chunked', "8000\r\n#{'a' * 32_768}", Timeout::Error)
  end

  context 'with an empty connection pool and a stalled first address' do
    before do
      stub_const('Irasutoya::HTTP_TRANSPORT', Irasutoya.const_get(:HttpSessionPool).new)
      stub_const('Irasutoya::FetchDeadline::DEFAULT_TIMEOUT', 0.5)
    end

    it 'downloads from the next validated address within the fetch deadline' do
      with_response("Content-Length: #{png.bytesize}", png,
                    unreachable_ip: '2001:4860::1', stall_connection: true) do |url|
        self.image_urls = [url]
        with_destination do |path, _dir|
          expect(illustration.download_image(path)).to eq(png.bytesize)
          expect(File.binread(path)).to eq(png)
        end
      end
    end

    it 'tries both addresses and keeps the destination when the fetch deadline expires' do
      self.image_urls = ['https://images.example/image.png']
      stub_tls_connection('images.example', 443)
      addresses = ['2001:4860::1', '8.8.8.8']
      allow(Addrinfo).to receive(:getaddrinfo)
        .with('images.example', 443, nil, :STREAM)
        .and_return(addresses.map { |ip| Addrinfo.tcp(ip, 443) })
      addresses.each do |ip|
        expect(TCPSocket).to(receive(:open).with(ip, 443, any_args).ordered { sleep })
      end

      with_destination do |path, dir|
        Timeout.timeout(2, RuntimeError) do
          expect { illustration.download_image(path) }.to raise_error(Timeout::Error) do |error|
            expect(error).to be_an_instance_of(Timeout::Error)
          end
        end
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  it 'preserves the destination when the deadline expires waiting for another origin to release a session' do
    pool = Irasutoya.const_get(:HttpSessionPool).new(max_total_connections: 1)
    stub_const('Irasutoya::HTTP_TRANSPORT', pool)
    stub_const('Irasutoya::FetchDeadline::DEFAULT_TIMEOUT', 0.2)
    self.image_urls = ['https://images.example/image.png']
    allow(Addrinfo).to receive(:getaddrinfo)
      .with('images.example', 443, nil, :STREAM)
      .and_return([Addrinfo.tcp('8.8.8.8', 443)])
    expect(Net::HTTP).not_to receive(:new)
    held_origin = [[Process.pid, 'https', 'example.com', 443, nil], nil]

    with_destination do |path, dir|
      pool.send(:with_session, held_origin) do
        expect { illustration.download_image(path) }.to raise_error(Timeout::Error)
      end
      expect(File.binread(path)).to eq('existing image')
      expect(Dir.children(dir)).to eq(['image.png'])
    end
  end

  [1, -2, 2**100, -(2**100)].each do |index|
    it "rejects out-of-range index #{index} before accessing the filesystem or network" do
      self.image_urls = ['https://images.example/image.png']
      expect(File).not_to receive(:realdirpath)
      expect(Addrinfo).not_to receive(:getaddrinfo)
      expect(Net::HTTP).not_to receive(:new)

      expect { illustration.download_image('unused', index: index) }
        .to raise_error(ArgumentError, "No image at index #{index}")
    end
  end

  {
    'a self-redirect' => { '/a' => '/a' },
    'a fragment-only redirect' => { '/a' => '#preview' },
    'a two-URL cycle' => { '/a' => '/b', '/b' => '/a' }
  }.each do |description, locations|
    it "stops #{description} before repeating an image request" do
      self.image_urls = ['https://images.example/a']
      expect(Addrinfo).to receive(:getaddrinfo)
        .with('images.example', 443, nil, :STREAM)
        .exactly(locations.size).times
        .and_return([Addrinfo.tcp('8.8.8.8', 443)])
      paths = []
      transport = Irasutoya.const_get(:HTTP_TRANSPORT)
      allow(transport).to receive(:request)
        .with(anything, ip_address: '8.8.8.8', connect_deadline: nil) do |uri, &request|
        paths << uri.request_uri
        response = Net::HTTPFound.new('1.1', '302', 'Found')
        response['Location'] = locations.fetch(uri.request_uri)
        request.call(nil, response)
      end

      Tempfile.create('irasuto-image') do |file|
        expect { illustration.download_image(file.path) }.to raise_error(IOError, 'HTTP redirect cycle detected')
        expect(paths).to eq(locations.keys)
      end
    end
  end

  it 'follows a redirect to a public CDN using its separately validated IP' do
    allow(TCPServer).to receive(:open).and_call_original
    with_response("Content-Length: #{png.bytesize}", png, host: 'cdn.example', ip: '2001:4860::1') do |cdn_url|
      with_response("Location: #{cdn_url}", '', status: '302 Found') do |url|
        self.image_urls = [url]
        Tempfile.create('irasuto-image') do |file|
          illustration.download_image(file.path)
          expect(File.binread(file.path)).to eq(png)
        end
      end
    end
  end

  it 'rejects a redirect to HTTP before resolving or connecting to its target' do
    expect(Addrinfo).not_to receive(:getaddrinfo).with('cdn.example', any_args)
    expect(Net::HTTP).not_to receive(:new).with('cdn.example', any_args)
    with_response('Location: http://cdn.example/image.png', '', status: '302 Found') do |url|
      self.image_urls = [url]
      expect_blocked_download('HTTP redirect to unsupported scheme: http', IOError)
    end
  end

  it 'tries the next validated public IP when the first connection is refused' do
    with_response("Content-Length: #{png.bytesize}", png, unreachable_ip: '2001:4860::1') do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(png.bytesize)
        expect(File.binread(path)).to eq(png)
      end
    end
  end

  it 'propagates the last connection error when all validated public IPs fail' do
    self.image_urls = ['https://images.example/image.png']
    stub_tls_connection('images.example', 443)
    expect(Addrinfo).to receive(:getaddrinfo)
      .with('images.example', 443, nil, :STREAM)
      .and_return([Addrinfo.tcp('2001:4860::1', 443), Addrinfo.tcp('8.8.8.8', 443)])
    expect(TCPSocket).to receive(:open).with('2001:4860::1', 443, any_args).ordered.and_raise(Errno::ENETUNREACH)
    expect(TCPSocket).to receive(:open).with('8.8.8.8', 443, any_args).ordered.and_raise(Errno::ECONNREFUSED)
    with_destination do |path, dir|
      expect { illustration.download_image(path) }.to raise_error(Errno::ECONNREFUSED)
      expect(File.binread(path)).to eq('existing image')
      expect(Dir.children(dir)).to eq(['image.png'])
    end
  end

  %w[127.0.0.1 10.0.0.1 172.31.0.1 192.168.0.1 169.254.169.254 0.0.0.0
     192.0.2.1 198.51.100.1 203.0.113.1 [2001:db8::1] [3fff::1] [3fff:fff::1]
     [::1] [fe80::1] [fd00::1] [::ffff:127.0.0.1]].each do |host|
    it "rejects #{host} before creating an HTTP session" do
      self.image_urls = ["https://#{host}/image.png"]
      expect(Net::HTTP).not_to receive(:new)
      expect_blocked_download
    end
  end

  %w[192.168.1.2 192.0.2.1 2001:db8::1].each do |address|
    it "rejects a hostname resolving to both a public IP and #{address}" do
      self.image_urls = ['https://images.example/image.png']
      expect(Addrinfo).to receive(:getaddrinfo)
        .with('images.example', 443, nil, :STREAM)
        .and_return([Addrinfo.tcp('8.8.8.8', 443), Addrinfo.tcp(address, 443)])
      expect(Net::HTTP).not_to receive(:new)
      expect_blocked_download
    end
  end

  it 'rejects a hostname with no DNS answers before creating an HTTP session' do
    self.image_urls = ['https://images.example/image.png']
    expect(Addrinfo).to receive(:getaddrinfo).with('images.example', 443, nil, :STREAM).and_return([])
    expect(Net::HTTP).not_to receive(:new)
    expect_blocked_download
  end

  it 'propagates DNS resolution errors and preserves the destination' do
    self.image_urls = ['https://images.example/image.png']
    expect(Addrinfo).to receive(:getaddrinfo)
      .with('images.example', 443, nil, :STREAM)
      .and_raise(SocketError, 'Name or service not known')
    expect(Net::HTTP).not_to receive(:new)
    with_destination do |path, dir|
      expect { illustration.download_image(path) }.to raise_error(SocketError, 'Name or service not known')
      expect(File.binread(path)).to eq('existing image')
      expect(Dir.children(dir)).to eq(['image.png'])
    end
  end

  %w[127.0.0.1 203.0.113.1 [3fff::1]].each do |host|
    it "rejects a redirect to #{host} before connecting to it" do
      target = URI("https://#{host}:1/internal")
      allow(Addrinfo).to receive(:getaddrinfo).with(target.hostname, 1, nil, :STREAM).and_call_original
      with_response("Location: #{target}", '', status: '302 Found') do |url|
        self.image_urls = [url]
        expect(Net::HTTP).not_to receive(:new).with(target.hostname, any_args)
        expect_blocked_download
      end
    end
  end

  it 'resolves a redirect hostname again and rejects a private DNS answer' do
    with_response('Location: /other.png', '', status: '302 Found') do |url|
      self.image_urls = [url]
      port = URI.parse(url).port
      expect(Addrinfo).to receive(:getaddrinfo)
        .with('images.example', port, nil, :STREAM)
        .and_return([Addrinfo.tcp('169.254.1.2', port)])
      expect_blocked_download
    end
  end

  attr_accessor :image_urls

  def before_destination_write(path)
    require 'irasutoya/posix_filesystem'
    filesystem = Irasutoya.const_get(:PosixFilesystem)
    allow(filesystem).to receive(:openat).and_call_original
    flags = File::WRONLY | File::NONBLOCK | File::NOFOLLOW
    expect(filesystem).to receive(:openat).with(Integer, File.basename(path), flags, :int, 0)
                                          .and_wrap_original do |open, *args|
      yield
      open.call(*args)
    end
  end

  def expect_pipe_destination_rejected(destination, pipe)
    self.image_urls = ['http://images.example/image.png']
    inode = File.lstat(pipe).ino
    expect(Irasutoya::ResponseFetcher).not_to receive(:stream)

    expect { illustration.download_image(destination) }
      .to raise_error(ArgumentError, /Image download destination must be a regular file/)
    expect(File.pipe?(pipe)).to be(true)
    expect(File.lstat(pipe).ino).to eq(inode)
  end

  def near_limit_png
    text_size = Irasutoya::Irasuto::MAX_IMAGE_BYTES - png.bytesize - 12 - 2
    text = "Comment\0".b.ljust(text_size, 'a')
    png.byteslice(0...-12) + png_chunk('tEXt', text) + png.byteslice(-12, 12)
  end

  def packed_grayscale_png(width, height)
    ihdr = [width, height, 1, 0, 0, 0, 0].pack('NNCCCCC')
    scanline = "\0" * (1 + (width + 7).div(8))
    idat = png_chunk('IDAT', deflate_scanlines(scanline, height))
    png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + idat + png.byteslice(-12, 12)
  end

  def png_chunk(type, data)
    chunk = type + data
    [data.bytesize].pack('N') + chunk + [Zlib.crc32(chunk)].pack('N')
  end

  def deflate_scanlines(scanline, rows)
    deflater = Zlib::Deflate.new
    rows.times { deflater << scanline }
    deflater.finish
  ensure
    deflater&.close
  end

  def gzip_headers(length)
    "Content-Encoding: gzip\r\nContent-Length: #{length}"
  end

  def with_destination
    Dir.mktmpdir('irasuto-download') do |dir|
      path = File.join(dir, 'image.png')
      File.binwrite(path, 'existing image')
      yield path, dir
    end
  end

  def assign_alternate_group(path)
    group = ((Process.groups | [Process.egid]) - [File.stat(path).gid]).first
    skip 'Process has no alternate group for the destination' unless group

    File.chown(nil, group, path)
    group
  rescue Errno::EINVAL, Errno::EPERM
    skip 'Filesystem does not allow assigning the alternate group'
  end

  def expect_invalid_png_download(body)
    expect_failed_download("Content-Length: #{body.bytesize}", body, IOError,
                           message: 'Image response body is not a supported image')
  end

  def alpha_webp(vp8, size, alpha, animated:)
    dimensions = [size - 1, 0].pack('vC') * 2
    frame = vp8.dup
    frame[14, 4] = [size, size].pack('v2')
    chunks = 'ALPH' + [alpha.bytesize].pack('V') + alpha + ("\0" * (alpha.bytesize % 2)) + frame
    if animated
      payload = ("\0" * 6) + dimensions + [100].pack('V') + chunks
      chunks = 'ANIM' + [6].pack('V') + ("\0" * 6) + 'ANMF' + [payload.bytesize].pack('V') + payload
    end
    header = 'VP8X' + [10, animated ? 0x12 : 0x10].pack('V2') + dimensions
    'RIFF' + [4 + header.bytesize + chunks.bytesize].pack('V') + 'WEBP' + header + chunks
  end

  def expect_successful_download(body)
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      yield if block_given?
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  def expect_failed_download(headers, body, error, message: nil, **options)
    with_destination do |path, dir|
      with_response(headers, body, **options) do |url|
        self.image_urls = [url]
        yield if block_given?
        expect { illustration.download_image(path) }.to raise_error(error, message)
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  def expect_blocked_download(message = /public IP addresses/, error = ArgumentError)
    with_destination do |path, dir|
      expect { illustration.download_image(path) }.to raise_error(error, message)
      expect(File.binread(path)).to eq('existing image')
      expect(Dir.children(dir)).to eq(['image.png'])
    end
  end

  def stub_tls_connection(host, port)
    allow(Net::HTTP).to receive(:new).with(host, port, any_args).and_wrap_original do |new_http, *args|
      new_http.call(*args).tap { |http| expect(http).to receive(:use_ssl=).with(true) }
    end
  end

  def stub_public_connection(host, port, ip, unreachable_ip, stall_connection:)
    if unreachable_ip
      expect(TCPSocket).to receive(:open).with(unreachable_ip, port, any_args).ordered do
        sleep if stall_connection
        raise Errno::ECONNREFUSED
      end
    end
    expect(Addrinfo).to receive(:getaddrinfo)
      .with(host, port, nil, :STREAM)
      .and_return([unreachable_ip, ip].compact.map { |address| Addrinfo.tcp(address, port) })
    connection = expect(TCPSocket).to receive(:open).with(ip, port, any_args)
    connection.ordered if unreachable_ip
    connection.and_wrap_original do |open, _, *args, **kwargs|
      open.call('127.0.0.1', *args, **kwargs)
    end
  end

  def with_response(headers, body, close_after_write: false, after_write: nil, status: '200 OK', connection: 'close',
                    host: 'images.example', ip: '8.8.8.8', unreachable_ip: nil, stall_connection: false)
    TCPServer.open('127.0.0.1', 0) do |server|
      port = server.addr[1]
      stub_tls_connection(host, port)
      stub_public_connection(host, port, ip, unreachable_ip, stall_connection: stall_connection)
      worker = Thread.new do
        socket = server.accept
        socket.gets("\r\n\r\n")
        socket.write("HTTP/1.1 #{status}\r\nConnection: #{connection}\r\n#{headers}\r\n\r\n", body)
        after_write&.call(socket)
        socket.read unless close_after_write
      ensure
        socket&.close
      end
      Timeout.timeout(5) do
        yield "https://#{host}:#{port}/"
        expect(worker.value).to eq(close_after_write ? nil : '')
      end
    ensure
      worker&.kill
      worker&.join
    end
  end
end
