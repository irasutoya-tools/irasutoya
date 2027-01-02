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

  [16, 24].each do |size|
    it "checks the PNG IHDR length and type with a #{size}-byte prefix" do
      wrong_length = png.dup
      wrong_length.setbyte(11, 12)

      expect(valid_with_prefix?(:Png, png, size)).to be(true)
      expect(valid_with_prefix?(:Png, wrong_length, size)).to be(false)
      expect(valid_with_prefix?(:Png, png.sub('IHDR', 'IDAT'), size)).to be(false)
    end
  end

  describe 'WebP chunks' do
    let(:lossless_chunk) { File.binread('spec/files/images/pixel-lossless.webp').byteslice(12..) }
    let(:extended_chunks) { webp_chunk('VP8X', "\0" * 10) + lossless_chunk }
    let(:odd_chunk) { webp_chunk('JUNK', 'x') }

    [16, 24].each do |size|
      it "checks the WebP VP8X length with a #{size}-byte prefix" do
        malformed = webp_chunk('VP8X', "\0" * 8) + lossless_chunk

        expect(valid_with_prefix?(:Webp, webp_image(extended_chunks), size)).to be(true)
        expect(valid_with_prefix?(:Webp, webp_image(malformed), size)).to be(false)
      end
    end

    it 'returns separate payload and traversal boundaries across a buffer refill' do
      alpha = webp_chunk('ALPH', 'x' * ((16 * 1024) - 7))
      bytes = alpha + webp_chunk('VP8 ', 'ab')
      reader = described_class.const_get(:WebpChunkReader).new(StringIO.new(bytes), bytes.bytesize)

      odd = reader.read_chunk(bytes.bytesize)
      expect(odd).to have_attributes(payload_end: alpha.bytesize - 1, next_offset: alpha.bytesize)
      expect(reader.pos).to eq(8)

      reader.seek(odd.next_offset)
      even = reader.read_chunk(bytes.bytesize)
      expect(even).to have_attributes(type: 'VP8 ', payload_end: bytes.bytesize, next_offset: bytes.bytesize)
    end

    it 'distinguishes ICCP from EXIF without reading either full payload' do
      payload = 'x' * (1024 * 1024)
      profile = webp_chunk('ICCP', payload)
      bytes = profile + webp_chunk('EXIF', payload)
      file = StringIO.new(bytes)
      reader = described_class.const_get(:WebpChunkReader).new(file, bytes.bytesize)

      expect(reader.read_chunk(bytes.bytesize)).to eq(:profile)
      expect(reader.pos).to eq(profile.bytesize)
      expect(file.pos).to be < profile.bytesize

      expect(reader.read_chunk(bytes.bytesize)).to eq(:metadata)
      expect(reader.pos).to eq(bytes.bytesize)
      expect(file.pos).to be < bytes.bytesize
    end

    it 'requires the nested image padding to be inside its animation frame' do
      header = webp_chunk('VP8X', "\x02" + ("\0" * 9)) + webp_chunk('ANIM', "\0" * 6)
      frame = ("\0" * 16) + lossless_chunk

      expect(valid_image?(webp_image(header + webp_chunk('ANMF', frame)))).to be(true)
      expect(valid_image?(webp_image(header + webp_chunk('ANMF', frame.chop)))).to be(false)
      expect(valid_image?(webp_image(header + webp_chunk('ANMF', frame.chop + "\1")))).to be(false)
    end

    it 'batches reads and avoids backward seeks while skipping a million odd-length chunks' do
      baseline = measure_webp_reads(extended_chunks)
      reads, backward_seeks = measure_webp_reads(extended_chunks + (odd_chunk * 1_000_000))

      expect(reads - baseline[0]).to be_between(600, 620)
      expect(backward_seeks).to eq(baseline[1])
    end

    %w[JUNK ICCP].each do |type|
      it "skips a million odd-length #{type} chunks without allocating per chunk" do
        header = webp_chunk('VP8X', "\x20" + ("\0" * 9))
        bytes = webp_image(header + (webp_chunk(type, 'x') * 1_000_000) + lossless_chunk)
        file = StringIO.new(bytes)

        before = GC.stat(:total_allocated_objects)
        valid = described_class.valid?(file, bytes.bytesize)
        allocations = GC.stat(:total_allocated_objects) - before

        expect(valid).to be(true)
        expect(allocations).to be < 20_000
      end
    end

    it 'rejects nonzero ICCP padding before image data' do
      header = webp_chunk('VP8X', "\x20" + ("\0" * 9))
      profile = webp_chunk('ICCP', 'x')
      profile.setbyte(-1, 1)

      expect(valid_image?(webp_image(header + profile + lossless_chunk))).to be(false)
    end

    it 'seeks over large metadata payloads and still checks their padding' do
      large_chunk = webp_chunk('JUNK', 'x' * ((1024 * 1024) + 1))
      reads, backward_seeks = measure_webp_reads(extended_chunks + large_chunk + odd_chunk)

      expect(reads).to be <= 3
      expect(backward_seeks).to eq(1)
      large_chunk.setbyte(-1, 1)
      expect(valid_image?(webp_image(extended_chunks + large_chunk))).to be(false)
    end

    it 'validates a header split across two reads' do
      prefix = extended_chunks + webp_chunk('JUNK', 'x' * ((16 * 1024) - extended_chunks.bytesize - 12))

      expect(valid_image?(webp_image(prefix + odd_chunk))).to be(true)
      expect(valid_image?(webp_image(prefix + odd_chunk.byteslice(0, 6)))).to be(false)
    end

    it 'rejects an oversized length split across two reads' do
      prefix = extended_chunks + webp_chunk('JUNK', 'x' * ((16 * 1024) - extended_chunks.bytesize - 14))

      expect(valid_image?(webp_image(prefix + 'JUNK' + [65_536].pack('V')))).to be(false)
    end

    it 'rejects prohibited chunk types split across two reads' do
      prefix = extended_chunks + webp_chunk('JUNK', 'x' * ((16 * 1024) - extended_chunks.bytesize - 10))

      ['VP8X', 'ICCP', 'ANIM', 'ANMF', 'ALPH', 'VP8 ', 'VP8L'].each do |type|
        expect(valid_image?(webp_image(prefix + webp_chunk(type, 'x')))).to be(false)
      end
    end

    it 'requires ICCP before still image data and allows trailing EXIF' do
      header = webp_chunk('VP8X', "\x28" + ("\0" * 9))
      profile = webp_chunk('ICCP', 'x')
      exif = webp_chunk('EXIF', 'x')

      expect(valid_image?(webp_image(header + profile + lossless_chunk + exif))).to be(true)
      expect(valid_image?(webp_image(header + lossless_chunk + profile + exif))).to be(false)
    end

    it 'requires ICCP before animation control and frames' do
      header = webp_chunk('VP8X', "\x22" + ("\0" * 9))
      profile = webp_chunk('ICCP', 'x')
      control = webp_chunk('ANIM', "\0" * 6)
      frame = webp_chunk('ANMF', ("\0" * 16) + lossless_chunk)

      expect(valid_image?(webp_image(header + profile + control + frame + odd_chunk))).to be(true)
      expect(valid_image?(webp_image(header + control + profile + frame))).to be(false)
      expect(valid_image?(webp_image(header + control + frame + profile + frame))).to be(false)
    end

    it 'rejects ICCP inside an animation frame' do
      header = webp_chunk('VP8X', "\x22" + ("\0" * 9)) + webp_chunk('ANIM', "\0" * 6)
      frame = ("\0" * 16) + webp_chunk('ICCP', 'x') + lossless_chunk

      expect(valid_image?(webp_image(header + webp_chunk('ANMF', frame)))).to be(false)
    end

    it 'rejects ICCP between alpha and its frame' do
      profile = webp_chunk('ICCP', 'x')
      alpha = webp_chunk('ALPH', "\0x")
      frame = File.binread('spec/files/images/pixel.webp').byteslice(12..)
      header = webp_chunk('VP8X', "\x10" + ("\0" * 9))

      expect(valid_image?(webp_image(header + alpha + profile + frame))).to be(false)
    end

    it 'checks padding when a chunk payload extends into the next read' do
      prefix = extended_chunks + webp_chunk('JUNK', 'x' * ((16 * 1024) - extended_chunks.bytesize - 16))

      expect(valid_image?(webp_image(prefix + odd_chunk))).to be(true)
      expect(valid_image?(webp_image(prefix + odd_chunk.byteslice(0, 9) + "\1"))).to be(false)
      expect(valid_image?(webp_image(prefix + odd_chunk.byteslice(0, 9)))).to be(false)
    end

    def measure_webp_reads(chunks)
      bytes = webp_image(chunks)
      file = StringIO.new(bytes)
      reads = backward_seeks = largest_read = 0
      allow(file).to receive(:read).and_wrap_original do |read, size|
        reads += 1
        largest_read = [largest_read, size].max
        read.call(size)
      end
      allow(file).to receive(:seek).and_wrap_original do |seek, offset|
        backward_seeks += 1 if offset < file.pos
        seek.call(offset)
      end

      expect(described_class.valid?(file, bytes.bytesize)).to be(true)
      expect(largest_read).to be <= 16 * 1024
      [reads, backward_seeks]
    end

    def webp_image(chunks)
      "RIFF#{[4 + chunks.bytesize].pack('V')}WEBP#{chunks}"
    end

    def webp_chunk(type, payload)
      "#{type}#{[payload.bytesize].pack('V')}#{payload}#{"\0" if payload.bytesize.odd?}"
    end
  end

  describe 'PNG metadata CRCs' do
    let(:ihdr) { png_chunk('IHDR', [1, 1, 8, 0, 0, 0, 0].pack('NNCCCCC')) }
    let(:idat) { png_chunk('IDAT', Zlib.deflate("\0\0")) }
    let(:comment) { png_chunk('tEXt', "Comment\0" + ('a' * (9 * 1024 * 1024))) }

    let(:metadata_slice_size) { 16 * 1024 }

    it 'checks the pHYs payload and CRC before IDAT when pHYs is forbidden after IDAT' do
      forbidden = described_class.const_get(:Png).const_get(:PNG_FORBIDDEN_TRAILING_CHUNKS)
      stub_const('Irasutoya::ImageValidator::Png::PNG_FORBIDDEN_TRAILING_CHUNKS', forbidden + ['pHYs'])
      chunk = png_chunk('pHYs', [100, 100, 1].pack('NNC'))
      corrupt = chunk.dup
      corrupt.setbyte(-1, corrupt.getbyte(-1) ^ 1)

      expect(valid_image?(image_with_metadata(chunk))).to be(true)
      expect(valid_image?(image_with_metadata(corrupt))).to be(false)
      expect(valid_image?(png.byteslice(0, 8) + ihdr + idat + chunk + png.byteslice(-12, 12))).to be(false)
    end

    it 'validates small comments before and after IDAT without allocating per chunk' do
      comments = png_chunk('tEXt', "A\0") * 300_000
      bytes = png.byteslice(0, 8) + ihdr + comments + idat + comments + png.byteslice(-12, 12)
      file = StringIO.new(bytes)

      before = GC.stat(:total_allocated_objects)
      valid = described_class.valid?(file, bytes.bytesize)
      allocations = GC.stat(:total_allocated_objects) - before

      expect(valid).to be(true)
      expect(allocations).to be < 20_000
    end

    it 'parses small iTXt chunks without allocating iterators for each header' do
      bytes = image_with_metadata(png_chunk('iTXt', "A\0\0\0\0\0") * 10_000)
      file = StringIO.new(bytes)

      before = GC.stat(:total_allocated_objects)
      valid = described_class.valid?(file, bytes.bytesize)
      allocations = GC.stat(:total_allocated_objects) - before

      expect(valid).to be(true)
      expect(allocations).to be < 80_000
    end

    it 'checks small ancillary chunks at every header, payload and CRC split' do
      chunk = png_chunk('tEXt', "A\0value")
      corrupt = chunk.dup
      corrupt.setbyte(-1, corrupt.getbyte(-1) ^ 1)

      (1...chunk.bytesize).each do |split|
        padding = png_chunk('vpAg', 'a' * (metadata_slice_size - 12 - split))
        expect(valid_image?(image_with_metadata(padding + chunk))).to be(true)
        expect(valid_image?(image_with_metadata(padding + corrupt))).to be(false)
      end
    end

    it 'rejects every truncation of a small trailing comment before an intact IEND' do
      chunk = png_chunk('tEXt', "A\0value")
      prefix = png.byteslice(0, 8) + ihdr + idat

      (1...chunk.bytesize).each do |size|
        expect(valid_image?(prefix + chunk.byteslice(0, size) + png.byteslice(-12, 12))).to be(false)
      end
    end

    it 'accepts a PNG with a 9 MiB comment using bounded reads' do
      expect_bounded_metadata_reads(comment)
    end

    it 'accepts a PNG with 9 MiB of low-compressibility zTXt using bounded reads' do
      text = Random.new(42).bytes(9 * 1024 * 1024).tr("\0", ' ')
      expect_bounded_metadata_reads(png_chunk('zTXt', "Comment\0\0" + Zlib.deflate(text)))
    end

    it 'accepts the same maximum-length zTXt keyword with default and 64-byte reads' do
      chunk = png_chunk('zTXt', ('a' * 79) + "\0\0" + Zlib.deflate('test'))
      image = image_with_metadata(chunk)

      expect(valid_image?(image)).to be(true)
      stub_const('Irasutoya::ImageValidator::Png::PNG_READ_SIZE', 64)
      expect(valid_image?(image)).to be(true)
    end

    [
      ['zTXt', "\0\0", true], ['iCCP', "\0\0", true],
      ['iTXt', "\0\x01\0en\0Title\0", true], ['iTXt', "\0\0\0en\0Title\0", false]
    ].each do |type, fields, compressed|
      it "accepts #{compressed ? 'compressed' : 'uncompressed'} #{type} split at every header boundary" do
        header = ('a' * 79) + fields
        payload = header + (compressed ? Zlib.deflate('test') : 'test')

        (1..header.bytesize).each do |split|
          expect(valid_metadata?(type, payload.byteslice(0, split), payload.byteslice(split..))).to be(true)
        end
        expect(valid_metadata?(type, *payload.chars)).to be(true)
      end
    end

    it 'rejects malformed metadata headers across reads' do
      compressed = Zlib.deflate('test')
      expect(valid_metadata?('zTXt', "\0", "\0" + compressed)).to be(false)
      expect(valid_metadata?('zTXt', 'a' * 79, "b\0\0" + compressed)).to be(false)
      expect(valid_metadata?('iCCP', "a\0", "\x01" + compressed)).to be(false)
      expect(valid_metadata?('iTXt', "a\0", "\x02\0\0\0" + compressed)).to be(false)
      expect(valid_metadata?('iTXt', "a\0\x01", "\x01\0\0" + compressed)).to be(false)
      expect(valid_metadata?('iTXt', 'a', "\0\0")).to be(false)
    end

    def valid_metadata?(type, *slices)
      described_class.const_get(:Png).const_get(:PngMetadata).open(32) do |metadata|
        metadata.valid?(type) { |consume| slices.all?(&consume) }
      end
    end

    it 'accepts iCCP spanning multiple reads' do
      profile = Random.new(42).bytes(2 * metadata_slice_size)
      expect_bounded_metadata_reads(png_chunk('iCCP', "Profile\0\0" + Zlib.deflate(profile)))
    end

    it 'accepts iTXt with header delimiters and compressed text in separate reads' do
      prefix = "Title\0\x01\0"
      language = 'a' * (metadata_slice_size - prefix.bytesize)
      translated_title = 'b' * (metadata_slice_size - 2)
      header = "#{prefix}#{language}\0#{translated_title}\0"
      expect_bounded_metadata_reads(png_chunk('iTXt', header + Zlib.deflate('text')))
    end

    it 'creates only the IDAT inflater for uncompressed iTXt, including a split header' do
      short = png_chunk('iTXt', "a\0\0\0\0\0b")
      split = png_chunk('iTXt', "Title\0\0\0en\0#{'a' * metadata_slice_size}\0text")
      expect(Zlib::Inflate).to receive(:new).once.and_call_original

      expect_bounded_metadata_reads(short + split)
    end

    it 'reuses and closes one metadata inflater across consecutive streams and plain iTXt' do
      text = png_chunk('zTXt', "a\0\0" + Zlib.deflate('b'))
      plain = png_chunk('iTXt', "a\0\0\0\0\0plain")
      international = png_chunk('iTXt', "a\0\x01\0\0\0" + Zlib.deflate('translated'))
      metadata = Zlib::Inflate.new
      idat_inflater = Zlib::Inflate.new
      expect(Zlib::Inflate).to receive(:new).twice.and_return(metadata, idat_inflater)

      expect(valid_image?(image_with_metadata((text * 3) + plain + international))).to be(true)
      expect(metadata).to be_closed
    end

    it 'closes the reused inflater when a later compressed chunk fails its CRC' do
      chunk = png_chunk('zTXt', "a\0\0" + Zlib.deflate('b'))
      corrupt = chunk.dup
      corrupt.setbyte(-1, corrupt.getbyte(-1) ^ 1)
      inflater = Zlib::Inflate.new
      expect(Zlib::Inflate).to receive(:new).once.and_return(inflater)

      expect(valid_image?(image_with_metadata(chunk + corrupt))).to be(false)
      expect(inflater).to be_closed
    end

    it 'rejects uncompressed iTXt with an invalid CRC' do
      chunk = png_chunk('iTXt', "a\0\0\0\0\0b")
      chunk.setbyte(-1, chunk.getbyte(-1) ^ 1)
      expect(valid_image?(image_with_metadata(chunk))).to be(false)
    end

    it 'rejects iTXt without the translated keyword delimiter' do
      chunk = png_chunk('iTXt', "Title\0\0\xffen\0".b + ('a' * metadata_slice_size))
      expect(valid_image?(image_with_metadata(chunk))).to be(false)
    end

    it 'rejects trailing bytes after the metadata stream even in a later read' do
      header = "Title\0\x01\0en\0"
      compressed = Zlib.deflate('text')
      title = 'a' * (metadata_slice_size - header.bytesize - compressed.bytesize - 1)
      chunk = png_chunk('iTXt', "#{header}#{title}\0#{compressed}trailing")
      expect(valid_image?(image_with_metadata(chunk))).to be(false)
    end

    def image_with_metadata(chunk)
      png.byteslice(0, 8) + ihdr + chunk + idat + png.byteslice(-12, 12)
    end

    def expect_bounded_metadata_reads(chunk)
      bytes = image_with_metadata(chunk)
      file = StringIO.new(bytes)
      largest_read = 0
      allow(file).to receive(:read).and_wrap_original do |read, size, *args|
        largest_read = size if size > largest_read
        read.call(size, *args)
      end

      expect(described_class.valid?(file, bytes.bytesize)).to be(true)
      expect(largest_read).to be <= metadata_slice_size
    end

    it 'rejects an incorrect CRC on a comment after IDAT' do
      comment.setbyte(-1, comment.getbyte(-1) ^ 1)
      bytes = png.byteslice(0, 8) + ihdr + idat + comment + png.byteslice(-12, 12)
      expect(valid_image?(bytes)).to be(false)
    end

    it 'rejects a truncated comment payload before an intact IEND' do
      truncated_comment = comment.byteslice(0, comment.bytesize - 5)
      bytes = png.byteslice(0, 8) + ihdr + idat + truncated_comment + png.byteslice(-12, 12)
      expect(valid_image?(bytes)).to be(false)
    end
  end

  describe 'PNG image data' do
    let(:ihdr) { png_chunk('IHDR', [1, 1, 8, 0, 0, 0, 0].pack('NNCCCCC')) }
    let(:compressed) { Zlib.deflate("\0\0") }
    let(:header) { png.byteslice(0, 8) + ihdr }
    let(:iend) { png.byteslice(-12, 12) }
    let(:read_size) { 16 * 1024 }

    describe 'IDAT header boundaries' do
      let(:reader_class) { described_class.const_get(:Png).const_get(:PngChunkReader) }
      let(:idat) { png_chunk('IDAT', compressed) }

      def reader_for(chunk)
        file = StringIO.new(header + chunk + iend)
        file.pos = header.bytesize
        reader_class.new(file, header.bytesize + chunk.bytesize)
      end

      it 'accepts both header paths when the CRC ends exactly at IEND' do
        expect(reader_for(idat).read_header).to eq(['IDAT', compressed.bytesize])
        expect(reader_for(idat).next_idat_length).to eq(compressed.bytesize)
      end

      { 'payload' => 5, 'CRC' => 1 }.each do |part, missing|
        it "rejects both header paths when the #{part} extends one byte into IEND" do
          truncated = idat.byteslice(0...-missing)
          expect(reader_for(truncated).read_header).to be_nil
          expect(reader_for(truncated).next_idat_length).to be_nil
        end
      end
    end

    it 'accepts a single large IDAT using bounded reads' do
      width = height = 3072
      random = Random.new(42)
      scanlines = Array.new(height) { "\0".b + random.bytes(width) }.join
      bytes = grayscale_png(width, height, scanlines)
      file = StringIO.new(bytes)
      largest_read = 0
      allow(file).to receive(:read).and_wrap_original do |read, size, *args|
        largest_read = size if size > largest_read
        read.call(size, *args)
      end

      expect(described_class.valid?(file, bytes.bytesize)).to be(true)
      expect(largest_read).to be <= 16 * 1024
    end

    it 'accepts a zlib stream split across consecutive IDAT chunks, including empty chunks' do
      chunks = ['', compressed.byteslice(0, 1), compressed.byteslice(1..), '']
      expect(valid_image?(header + chunks.map { |data| png_chunk('IDAT', data) }.join + iend)).to be(true)
    end

    it 'batches one-byte IDATs across empty chunks and flushes the final partial buffer' do
      width = read_size * 2
      data = Zlib::Deflate.deflate("\0" * (width + 1), 0)
      chunks = data.each_byte.map { |byte| png_chunk('IDAT', byte.chr) }
      chunks.insert(read_size, png_chunk('IDAT', '') * 3)
      grayscale = png_chunk('IHDR', [width, 1, 8, 0, 0, 0, 0].pack('NNCCCCC'))
      bytes = png.byteslice(0, 8) + grayscale + chunks.join + png_chunk('tEXt', "key\0value") + iend
      inflater = Zlib::Inflate.new
      allow(Zlib::Inflate).to receive(:new).and_return(inflater)
      sizes = []
      allow(inflater).to receive(:inflate).and_wrap_original do |inflate, input, &block|
        sizes << input.bytesize
        inflate.call(input, &block)
      end

      expect(valid_image?(bytes)).to be(true)
      expect(sizes).to eq([read_size, read_size, data.bytesize % read_size])
    end

    it 'checks each buffered CRC and rejects interrupted IDAT runs' do
      first = png_chunk('IDAT', compressed.byteslice(0, 1))
      middle = png_chunk('IDAT', compressed.byteslice(1, 1))
      last = png_chunk('IDAT', compressed.byteslice(2..))
      corrupt = middle.dup
      corrupt.setbyte(-1, corrupt.getbyte(-1) ^ 1)

      expect(valid_image?(header + first + middle + last + iend)).to be(true)
      expect(valid_image?(header + first + corrupt + last + iend)).to be(false)
      expect(valid_image?(header + first + png_chunk('tEXt', "key\0value") + middle + last + iend)).to be(false)
    end

    it 'rejects every truncation of a subsequent IDAT even after a complete zlib stream' do
      prefix = header + png_chunk('IDAT', compressed)
      extra = png_chunk('IDAT', 'x')
      expect(valid_image?(prefix + extra + iend)).to be(true)

      (1...extra.bytesize).each do |length|
        expect(valid_image?(prefix + extra.byteslice(0, length) + iend)).to be(false)
      end
    end

    it 'streams a large IDAT between small chunks and verifies the split zlib trailer' do
      width = read_size * 2
      data = Zlib::Deflate.deflate("\0" * (width + 1), 0)
      grayscale = png_chunk('IHDR', [width, 1, 8, 0, 0, 0, 0].pack('NNCCCCC'))
      prefix = png.byteslice(0, 8) + grayscale + png_chunk('IDAT', data.byteslice(0, 1))
      prefix << png_chunk('IDAT', data.byteslice(1...-1))

      expect(valid_image?(prefix + png_chunk('IDAT', data.byteslice(-1, 1)) + iend)).to be(true)
      expect(valid_image?(prefix + iend)).to be(false)
      expect(valid_image?(prefix + png_chunk('IDAT', (data.getbyte(-1) ^ 1).chr) + iend)).to be(false)
    end

    it 'reads heavily fragmented IDAT chunks in bounded batches' do
      chunks = (png_chunk('IDAT', '') * 6000) + png_chunk('IDAT', compressed)
      bytes = header + chunks + iend
      file = StringIO.new(bytes)
      reads = []
      allow(file).to receive(:read).and_wrap_original do |read, size, *args|
        reads << size
        read.call(size, *args)
      end

      expect(described_class.valid?(file, bytes.bytesize)).to be(true)
      expect(reads.size).to be <= 4 + chunks.bytesize.fdiv(read_size).ceil
      expect(reads.max).to be <= read_size
    end

    it 'validates consecutive empty IDAT chunks without allocating per chunk' do
      bytes = header + (png_chunk('IDAT', '') * 600_000) + png_chunk('IDAT', compressed) + iend
      file = StringIO.new(bytes)

      before = GC.stat(:total_allocated_objects)
      valid = described_class.valid?(file, bytes.bytesize)
      allocations = GC.stat(:total_allocated_objects) - before

      expect(valid).to be(true)
      expect(allocations).to be < 20_000
    end

    it 'checks consecutive empty IDAT chunks at every header and CRC split' do
      empty_idat = png_chunk('IDAT', '')
      idat = png_chunk('IDAT', compressed)
      corrupt = empty_idat.dup
      corrupt.setbyte(-1, corrupt.getbyte(-1) ^ 1)

      (1..empty_idat.bytesize).each do |split|
        padding = png_chunk('tEXt', 'a' * (read_size - 12 - idat.bytesize - empty_idat.bytesize - split))
        prefix = header + padding + idat + empty_idat
        expect(valid_image?(prefix + empty_idat + iend)).to be(true)
        expect(valid_image?(prefix + corrupt + iend)).to be(false)
        expect(valid_image?(prefix + empty_idat.byteslice(0...-1) + iend)).to be(false)
      end
    end

    it 'rejects an IDAT whose CRC is truncated across refills' do
      idat = png_chunk('IDAT', compressed)
      padding = png_chunk('tEXt', 'a' * (read_size - 22 - compressed.bytesize))

      expect(valid_image?(header + padding + idat + iend)).to be(true)
      expect(valid_image?(header + padding + idat.byteslice(0...-1) + iend)).to be(false)
    end

    it 'rejects nonconsecutive IDAT chunks with a header split across refills' do
      idat = png_chunk('IDAT', compressed)
      padding = png_chunk('tEXt', 'a' * (read_size - 16 - idat.bytesize))

      expect(valid_image?(header + idat + padding + iend)).to be(true)
      expect(valid_image?(header + idat + padding + png_chunk('IDAT', '') + iend)).to be(false)
    end

    it 'checks the CRC of payload bytes beyond the end of the zlib stream' do
      idat = png_chunk('IDAT', compressed + ('a' * 32 * 1024))
      expect(valid_image?(header + idat + iend)).to be(true)

      idat.setbyte(-5, idat.getbyte(-5) ^ 1)
      expect(valid_image?(header + idat + iend)).to be(false)
    end

    it 'rejects a truncated IDAT payload before an intact IEND' do
      idat = png_chunk('IDAT', compressed)
      expect(valid_image?(header + idat.byteslice(0...-5) + iend)).to be(false)
    end
  end

  describe 'GIF graphic control extensions' do
    let(:gif) { File.binread('spec/files/images/pixel.gif') }
    let(:control) { gif.byteslice(19, 8) }

    it 'consumes a control at an image before the next controlled image' do
      frame = gif.byteslice(57...-1)
      expect(valid_image?(gif.insert(-2, control + frame))).to be(true)
    end

    it 'keeps a control pending across a comment' do
      expect(valid_image?(gif.insert(27, "\x21\xfe\x02ab\x00".b + control))).to be(false)
    end

    it 'keeps a control pending across the application extension' do
      expect(valid_image?(gif.insert(57, control))).to be(false)
    end

    it 'consumes a control at a plain text extension before the next controlled image' do
      plain_text = "\x21\x01\x0c" + [0, 0, 1, 1, 1, 1, 0, 1].pack('v4C4') + "\x01A\x00"
      expect(valid_image?(gif.insert(57, plain_text + control))).to be(true)
    end
  end

  describe 'GIF plain text colors' do
    let(:gif) { File.binread('spec/files/images/pixel.gif') }
    let(:plain_text) { "\x21\x01\x0c" + [0, 0, 1, 1, 1, 1, 2, 0].pack('v4C4') + "\x01A\x00" }

    it 'rejects a color present only in the local table of the preceding image' do
      gif.setbyte(66, 0x81)
      gif.insert(67, "\0" * 12)

      expect(valid_image?(gif.insert(-2, plain_text))).to be(false)
    end

    it 'skips color checks when there is no global table' do
      gif.setbyte(66, 0x80)
      gif.insert(67, gif.byteslice(13, 6))
      gif.setbyte(10, 0)
      gif.slice!(13, 6)

      expect(valid_image?(gif.insert(-2, plain_text))).to be(true)
    end
  end

  describe 'GIF block buffering' do
    let(:header) { 'GIF89a' + [1, 1, 0x80, 0, 0].pack('v2C3') + ("\x00" * 6) }
    let(:frame) { ',' + [0, 0, 1, 1, 0, 2].pack('v4C2') + "\x02\x44\x01\x00;" }
    let(:comment) { header + "\x21\xfe".b }
    let(:read_size) { 16 * 1024 }

    let(:empty_comments) { "\x21\xfe\x00".b * 12_000 }
    let(:short_comments) { (0..255).map { |byte| "\x21\xfe\x01".b + byte.chr + "\x00" }.join }
    let(:control) { "\x21\xf9\x04\x00\x00\x00\x00\x00".b }

    let(:mixed_comments) do
      (0..255).map do |byte|
        "\x21\xfe\x00\x21\xfe\x02".b + [byte, 255 - byte].pack('C2') + "\x00"
      end.join + short_comments
    end

    let(:application_header) { "\x21\xff\x0bEXAMPLE1001".b }
    let(:applications) do
      (0..255).map { |byte| "\x21\xff\x0b".b + (byte.chr * 11) + "\x01" + byte.chr + "\x00" }.join
    end

    it 'batches binary application headers and payloads across every buffer split' do
      gif = described_class.const_get(:Gif)
      extensions = applications * 64
      allow(gif).to receive(:control_after_extension).and_call_original

      expect(valid_image?(header + control + extensions + frame)).to be(true)
      expect(gif).to have_received(:control_after_extension)
        .with(anything, 0xff, true, anything).at_most(extensions.bytesize / read_size).times
    end

    it 'keeps a control pending across application extensions and comments' do
      extensions = applications + (application_header + "\x00") + mixed_comments + (application_header + "\x02ab\x00")
      expect(valid_image?(header + control + extensions + control + frame)).to be(false)
    end

    it 'resumes parsing at an application extension with multiple sub-blocks' do
      blocks = application_header + "\x01a\x02bc\x00"
      expect(valid_image?(header + applications + blocks + applications + frame)).to be(true)
    end

    it 'rejects a wrong header length or incomplete application after a batch' do
      prefix = header + frame.chop + applications
      invalid = "\x21\xff\x0aEXAMPLE100\x00".b
      expect(valid_image?(prefix + invalid + ';')).to be(false)
      expect(valid_image?(prefix + application_header.chop)).to be(false)
      expect(valid_image?(prefix + application_header + "\x01")).to be(false)
      expect(valid_image?(prefix + application_header + "\x01a;")).to be(false)
      expect(valid_image?(prefix + application_header + "\x02ab;")).to be(false)
    end

    it 'batches mixed comments across read boundaries between a control and its image' do
      gif = described_class.const_get(:Gif)
      comments = mixed_comments * 32
      boundaries = comments.bytesize / read_size
      allow(gif).to receive(:control_after_extension).and_call_original

      expect(valid_image?(header + control + comments + frame)).to be(true)
      expect(gif).to have_received(:control_after_extension)
        .with(anything, 0xfe, true, anything).at_most(boundaries).times
    end

    let(:application_header) { "\x21\xff\x0bEXAMPLE1001".b }
    let(:applications) do
      (0..255).map { |byte| "\x21\xff\x0b".b + (byte.chr * 11) + "\x01" + byte.chr + "\x00" }.join
    end

    it 'batches arbitrary application headers and payloads across reads before a controlled image' do
      gif = described_class.const_get(:Gif)
      extensions = applications * 80
      allow(gif).to receive(:control_after_extension).and_call_original

      expect(valid_image?(header + control + extensions + frame)).to be(true)
      expect(gif).to have_received(:control_after_extension)
        .with(anything, 0xff, true, anything).at_most(extensions.bytesize / read_size).times
    end

    it 'keeps a control pending across empty and one-byte application extensions' do
      extensions = applications + application_header + "\x00" + applications
      expect(valid_image?(header + control + extensions + control + frame)).to be(false)
    end

    it 'resumes parsing at an application extension with multiple sub-blocks' do
      extension = application_header + "\x01a\x02bc\x00"
      expect(valid_image?(header + applications + extension + applications + frame)).to be(true)
    end

    it 'rejects an incorrect application header length after a batch' do
      extension = application_header.dup
      extension.setbyte(2, 10)
      expect(valid_image?(header + applications + extension + "\x01a\x00" + frame)).to be(false)
    end

    it 'rejects a missing application payload or terminator after a batch' do
      prefix = header + frame.chop + applications + application_header + "\x01"
      expect(valid_image?(prefix)).to be(false)
      expect(valid_image?(prefix + 'a;')).to be(false)
    end

    it 'batches two-byte comments and application extensions together' do
      gif = described_class.const_get(:Gif)
      extensions = ("\x21\xfe\x02ab\x00".b + application_header + "\x02cd\x00") * 100
      allow(gif).to receive(:control_after_extension).and_call_original

      expect(valid_image?(header + control + extensions + frame)).to be(true)
      expect(gif).to have_received(:control_after_extension).once
    end

    it 'preserves a pending control across mixed comments' do
      expect(valid_image?(header + control + mixed_comments + control + frame)).to be(false)
    end

    it 'accepts a two-byte comment split at every read boundary' do
      extension = "\x21\xfe\x02\x00\xff\x00".b
      (1...extension.bytesize).each do |split|
        expect(valid_image?(padded_comment(split + 1) + "\x00" + extension + frame)).to be(true)
      end
    end

    it 'resumes parsing at a comment with multiple sub-blocks' do
      blocks = "\x21\xfe\x02ab\x01c\x00".b
      expect(valid_image?(header + mixed_comments + blocks + mixed_comments + frame)).to be(true)
    end

    it 'rejects a truncated two-byte payload or missing terminator after mixed comments' do
      prefix = header + frame.chop + mixed_comments + "\x21\xfe\x02".b
      expect(valid_image?(prefix + 'a')).to be(false)
      expect(valid_image?(prefix + 'ab;')).to be(false)
    end

    it 'rejects a missing payload or terminator after one-byte comments' do
      prefix = header + frame.chop + short_comments + "\x21\xfe\x01".b
      expect(valid_image?(prefix)).to be(false)
      expect(valid_image?(prefix + 'x;')).to be(false)
    end

    it 'accepts empty comments spanning multiple reads between a control and its image' do
      expect(valid_image?(header + control + empty_comments + frame)).to be(true)
    end

    it 'rejects duplicate controls separated by empty comments' do
      expect(valid_image?(header + control + empty_comments + control + frame)).to be(false)
    end

    it 'rejects a dangling control followed by empty comments' do
      expect(valid_image?(header + frame.chop + control + empty_comments + ';')).to be(false)
    end

    it 'resumes parsing at a nonempty comment containing extension bytes' do
      payload = "\x21\xfe\x03\x21\xfe\x00\x00".b
      expect(valid_image?(header + empty_comments + payload + empty_comments + frame)).to be(true)
    end

    it 'rejects a truncated comment after complete empty comments' do
      expect(valid_image?(header + frame.chop + empty_comments + "\x21\xfe;".b)).to be(false)
    end

    it 'batches one-byte comment blocks without allocating a string per payload' do
      bytes = comment + ("\x01a" * 2_040_000) + "\x00" + frame
      file = StringIO.new(bytes)
      reads = []
      file.define_singleton_method(:read) do |size|
        reads << size
        super(size)
      end

      before = GC.stat(:total_allocated_objects)
      valid = described_class.valid?(file, bytes.bytesize)
      allocations = GC.stat(:total_allocated_objects) - before

      expect(valid).to be(true)
      expect(reads.size).to be <= 2 + bytes.bytesize.fdiv(read_size).ceil
      expect(reads.max).to be <= read_size
      expect(allocations).to be < 20_000
    end

    it 'decodes one-byte image sub-blocks across reads without allocating a string per payload' do
      screen = 'GIF89a' + [200, 200, 0x80, 0, 0].pack('v2C3') + ("\x00" * 6)
      descriptor = ',' + [0, 0, 200, 200, 0, 2].pack('v4C2')
      # Each repetition encodes four clear-code/literal-zero pairs in three one-byte sub-blocks.
      blocks = "\x01\x04\x01\x41\x01\x10" * 10_000
      bytes = screen + descriptor + blocks + "\x01\x05\x00;"
      file = StringIO.new(bytes)

      before = GC.stat(:total_allocated_objects)
      valid = described_class.valid?(file, bytes.bytesize)
      allocations = GC.stat(:total_allocated_objects) - before

      expect(valid).to be(true)
      expect(allocations).to be < 5_000
    end

    it 'skips a comment payload spanning two reads' do
      expect(valid_image?(padded_comment(2) + "\x03abc\x00" + frame)).to be(true)
    end

    it 'decodes image data split across reads inside a sub-block' do
      expect(valid_image?(padded_comment(14) + "\x00" + frame)).to be(true)
    end

    it 'rejects a truncated comment payload across a read boundary' do
      expect(valid_image?(padded_comment(2) + "\x03ab")).to be(false)
    end

    it 'rejects a missing comment terminator after a complete frame' do
      expect(valid_image?(header + frame.chop + "\x21\xfe\x01a;".b)).to be(false)
    end

    it 'rejects trailing bytes buffered after the trailer' do
      expect(valid_image?(header + frame + 'x')).to be(false)
    end

    {
      'application' => "\x21\xff\x0bEXAMPLE1001\x01a\x00".b,
      'plain text' => "\x21\x01\x0c" + [0, 0, 1, 1, 1, 1, 0, 1].pack('v4C4') + "\x01A\x00"
    }.each do |name, extension|
      it "validates #{name} headers without allocating a string per extension" do
        bytes = header + (extension * 10_000) + frame
        file = StringIO.new(bytes)

        before = GC.stat(:total_allocated_objects)
        valid = described_class.valid?(file, bytes.bytesize)
        allocations = GC.stat(:total_allocated_objects) - before

        expect(valid).to be(true)
        expect(allocations).to be < 5_000
      end
    end

    # Leave room for the comment terminator, extension introducer, label, size and two header bytes.
    let(:extension_prefix) { padded_comment(6) + "\x00" }

    {
      'application' => [0xff, 'NETSCAPE2.0', "\x03\x01\x00\x00".b],
      'plain text' => [0x01, [0, 0, 1, 1, 1, 1, 0, 1].pack('v4C4'), "\x01A".b],
      'graphic control' => [0xf9, "\x00" * 4, '']
    }.each do |name, (label, fields, data)|
      prefix = [0x21, label, fields.bytesize].pack('C*')
      extension = prefix + fields + data

      it "accepts a #{name} extension header spanning two reads" do
        expect(valid_image?(extension_prefix + extension + "\x00" + frame)).to be(true)
      end

      it "rejects a nonzero incorrect header size for the #{name} extension" do
        short = [0x21, label, fields.bytesize - 1].pack('C*') + fields.chop + data + "\x00"
        expect(valid_image?(extension_prefix + short + frame)).to be(false)
      end

      it "rejects a truncated #{name} extension header across a read boundary" do
        expect(valid_image?(extension_prefix + prefix + fields.chop)).to be(false)
      end

      it "rejects a missing #{name} extension terminator" do
        expect(valid_image?(extension_prefix + extension + frame)).to be(false)
      end
    end

    def padded_comment(remaining)
      # The first buffer starts after the 13-byte GIF header and screen descriptor.
      padding = read_size - (comment.bytesize - 13) - remaining
      blocks, tail = padding.divmod(256)
      comment + (("\xff".b + ('a' * 255)) * blocks) + [tail - 1].pack('C') + ('a' * (tail - 1))
    end
  end

  describe 'GIF LZW clear runs' do
    def clear_run_gif(minimum, codes, pixels: 1, block_size: 101)
      screen = 'GIF89a' + [pixels, 1, 0x80, 0, 0].pack('v2C3') + ("\x00" * 6)
      descriptor = ',' + [0, 0, pixels, 1, 0, minimum].pack('v4C2')
      bits = codes.map do |code|
        value, width = code
        value.to_s(2).rjust(width || (minimum + 1), '0').reverse
      end.join
      blocks = [bits].pack('b*').bytes.each_slice(block_size).map { |bytes| [bytes.size, *bytes].pack('C*') }
      screen + descriptor + blocks.join + "\x00;"
    end

    (2..8).each do |minimum|
      it "resumes after clears spanning sub-blocks with minimum code size #{minimum}" do
        clear = 1 << minimum
        codes = ([clear] * 513) + [1, clear + 1]
        expect(valid_image?(clear_run_gif(minimum, codes))).to be(true)
      end
    end

    (2..8).each do |minimum|
      it "batches repeated pairs across sub-blocks with minimum code size #{minimum}" do
        clear = 1 << minimum
        codes = ([clear, 1] * 1024) + [clear + 2, clear + 1]
        gif = clear_run_gif(minimum, codes, pixels: 1026, block_size: 16 * (minimum + 1))
        reads = 0
        trace = TracePoint.new(:call) { |event| reads += 1 if event.method_id == :read_code }

        expect(trace.enable { valid_image?(gif) }).to be(true)
        expect(reads).to be < 512
      end
    end

    [0, 1, 2].each do |prefix|
      it "resumes dictionary decoding after pairs preceded by #{prefix} extra clears" do
        codes = [4, 0, 1, 0, [4, 4]] + ([4] * prefix) + ([4, 1] * 321) + ([4, 0] * 129) + [6, 0, [5, 4]]
        expect(valid_image?(clear_run_gif(2, codes, pixels: 456))).to be(true)
      end
    end

    it 'preserves a partial end code before bytes matching a pair batch' do
      codes = ([4, 0] * 257) + [5, 0] + ([4, 0] * 63) + [5]
      expect(valid_image?(clear_run_gif(2, codes, pixels: 321))).to be(false)
    end

    it 'rejects a repeated literal outside the palette after a valid pair' do
      codes = [4, 0] + ([4, 2] * 128) + [5]
      expect(valid_image?(clear_run_gif(2, codes, pixels: 129))).to be(false)
    end

    it 'rejects a bad palette index inside a candidate batch' do
      codes = ([4, 0] * 100) + [4, 2] + ([4, 0] * 99) + [5]
      expect(valid_image?(clear_run_gif(2, codes, pixels: 200))).to be(false)
    end

    it 'rejects pairs exceeding the remaining pixel count' do
      expect(valid_image?(clear_run_gif(2, ([4, 0] * 129) + [5], pixels: 128))).to be(false)
    end

    it 'rejects a missing or truncated end code after repeated pairs' do
      pairs = [4, 0] * 257
      expect(valid_image?(clear_run_gif(2, pairs, pixels: 257))).to be(false)
      expect(valid_image?(clear_run_gif(2, pairs + [[1, 2]], pixels: 257))).to be(false)
    end

    it 'avoids allocating batch slices for alternating clears and literals' do
      pixels = 32_768
      gif = clear_run_gif(2, ([4, 0] * pixels) + [5], pixels: pixels)

      before = GC.stat(:total_allocated_objects)
      valid = valid_image?(gif)
      allocations = GC.stat(:total_allocated_objects) - before

      expect(valid).to be(true)
      expect(allocations).to be < 1_000
    end

    # The first 101-byte sub-block holds 269 three-bit codes and one bit of the next code.
    [268, 269, 270, 272, 274].each do |count|
      it "decodes a literal after #{count} clears near the sub-block boundary" do
        codes = ([4] * count) + [0] + ([4] * 128) + [1, 5]
        expect(valid_image?(clear_run_gif(2, codes, pixels: 2))).to be(true)
      end
    end

    it 'preserves a partial end code even when the following bytes match a clear batch' do
      codes = [4, 4, 5] + ([4] * 63) + [0, 5]
      expect(valid_image?(clear_run_gif(2, codes))).to be(false)
    end

    it 'batches clears without reading each code individually' do
      gif = clear_run_gif(2, ([4] * 4096) + [0, 5])
      reads = 0
      trace = TracePoint.new(:call) { |event| reads += 1 if event.method_id == :read_code }
      expect(trace.enable { valid_image?(gif) }).to be(true)
      expect(reads).to be < 1024
    end

    it 'resets the expanded width before a run and preserves the pixel count' do
      codes = [4, 0, 1, 0, [4, 4]] + ([4] * 300) + [1, 5]
      expect(valid_image?(clear_run_gif(2, codes, pixels: 4))).to be(true)
    end

    {
      'an invalid dictionary reference' => [6, 5],
      'a missing end code' => [0],
      'too few pixels' => [5],
      'too many pixels' => [0, 1, 5]
    }.each do |error, suffix|
      it "rejects #{error} after a clear run" do
        expect(valid_image?(clear_run_gif(2, ([4] * 513) + suffix))).to be(false)
      end
    end
  end

  describe 'GIF LZW code boundaries' do
    let(:header) do
      'GIF89a' + [5, 1, 0x80, 0, 0].pack('v2C3') + ("\x00" * 6) + ',' + [0, 0, 5, 1, 0, 2].pack('v4C2')
    end

    # Clear, three 3-bit literals, a 4-bit clear, two 3-bit literals, and a 3-bit end code.
    let(:codes) { "\x44\x40\x49\x01".b }
    let(:split_codes) { codes.bytes.map { |byte| [1, byte].pack('CC') }.join }

    it 'accepts a stream that increases the code width and then resets the dictionary' do
      expect(valid_image?(header + "\x04" + codes + "\x00;")).to be(true)
    end

    it 'rejects an end code truncated mid-code inside an otherwise complete GIF' do
      expect(valid_image?(header + "\x03" + codes.byteslice(0, 3) + "\x00;")).to be(false)
    end

    it 'decodes codes split across one-byte sub-blocks' do
      expect(valid_image?(header + split_codes + "\x00;")).to be(true)
    end

    it 'accepts complete sub-blocks after the end code' do
      expect(valid_image?(header + split_codes + "\x02\xff\xff\x00;".b)).to be(true)
    end

    it 'rejects a truncated sub-block after the end code' do
      expect(valid_image?(header + split_codes + "\x02\xff".b)).to be(false)
    end

    it 'rejects a missing sub-block terminator after the end code' do
      expect(valid_image?(header + split_codes + ';')).to be(false)
    end
  end

  describe 'JPEG quantization tables without TurboJPEG' do
    let(:jpeg) { File.binread('spec/files/images/pixel.jpeg') }
    let(:table8) { "\x00" + ("\x01" * 64) }
    let(:table16) { "\x11" + ("\x00\x01" * 64) }

    before { allow(described_class.const_get(:Jpeg).const_get(:DECODER)).to receive(:available?).and_return(false) }

    it 'rejects a 16-bit table with only 64 coefficient bytes' do
      jpeg.setbyte(jpeg.index("\xff\xdb".b) + 4, 0x10)
      expect(valid_image?(jpeg)).to be(false)
    end

    it 'accepts complete 8-bit and 16-bit tables in one segment' do
      jpeg.setbyte(jpeg.index("\xff\xc0".b) + 1, 0xc1)
      expect(valid_image?(with_tables(table8 + table16))).to be(true)
    end

    it 'rejects a truncated second table before the scan' do
      expect(valid_image?(with_tables(table8 + table16.chop))).to be(false)
    end

    it 'rejects an empty segment' do
      expect(valid_image?(with_tables(''))).to be(false)
    end

    it 'rejects reserved precision and table identifiers' do
      [0x20, 0x04].each do |header|
        expect(valid_image?(with_tables(header.chr + table8.byteslice(1..)))).to be(false)
      end
    end

    def with_tables(payload)
      jpeg.dup.insert(jpeg.index("\xff\xda".b), [0xffdb, payload.bytesize + 2].pack('nn') + payload)
    end
  end

  describe 'JPEG Huffman tables' do
    let(:jpeg) { File.binread('spec/files/images/pixel-lossless.jpeg') }
    let(:dht) { jpeg.index("\xff\xc4".b) }
    let(:scan) { jpeg.index("\xff\xda".b) }
    let(:table) { jpeg.byteslice((dht + 4)...scan) }

    def huffman_segment(payload)
      [0xffc4, 2 + payload.bytesize].pack('nn') + payload
    end

    it 'validates repeated DHT segments without allocating an object per table' do
      bytes = jpeg.insert(dht, huffman_segment(table) * 400_000)
      file = StringIO.new(bytes)

      before = GC.stat(:total_allocated_objects)
      expect(described_class.valid?(file, bytes.bytesize)).to be(true)
      expect(GC.stat(:total_allocated_objects) - before).to be < 100_000
    end

    it 'reads counts split across scan buffers' do
      header_offset = dht + 4 - 2 # The scan buffer starts after SOI.
      padding = "\xff".b * ((16 * 1024) - header_offset - 2)
      expect(valid_image?(jpeg.insert(dht, padding))).to be(true)
    end

    it 'rejects EOF in the symbol counts' do
      expect(valid_image?(jpeg.byteslice(0, dht + 4 + 16))).to be(false)
    end

    it 'rejects EOF in the symbol payload' do
      expect(valid_image?(jpeg.byteslice(0, scan - 1))).to be(false)
    end

    it 'rejects a symbol count that exceeds the DHT payload' do
      jpeg.setbyte(38, 3)
      expect(valid_image?(jpeg)).to be(false)
    end

    [0x04, 0x14, 0x20].each do |selector|
      it "rejects reserved Huffman table selector #{selector}" do
        jpeg.setbyte(dht + 4, selector)
        expect(valid_image?(jpeg)).to be(false)
      end
    end

    it 'accepts lossless DC categories from 0 through 16' do
      jpeg.setbyte(scan - 2, 0)
      jpeg.setbyte(scan - 1, 16)
      expect(valid_image?(jpeg)).to be(true)
    end

    it 'rejects an invalid first DC symbol' do
      jpeg.setbyte(scan - 2, 255)
      expect(valid_image?(jpeg)).to be(false)
    end

    it 'rejects a later DC symbol above category 16' do
      jpeg.setbyte(scan - 1, 17)
      expect(valid_image?(jpeg)).to be(false)
    end

    it 'allows AC run-length symbols above 16 in the same segment' do
      ac_table = table.dup
      ac_table.setbyte(0, 0x10)
      ac_table.setbyte(-1, 0xf0)
      jpeg[dht...scan] = huffman_segment(table + ac_table)
      expect(valid_image?(jpeg)).to be(true)
    end

    it 'rejects a table without symbols' do
      jpeg[dht...scan] = huffman_segment("\0" * 17)
      expect(valid_image?(jpeg)).to be(false)
    end

    it 'rejects more than 256 symbols even when they fit in the segment' do
      counts = ("\0" * 14) + "\xff\x02".b
      jpeg[dht...scan] = huffman_segment("\0" + counts + ("\0" * 257))
      expect(valid_image?(jpeg)).to be(false)
    end

    it 'accepts a scan selecting the second table in a DHT segment' do
      second_table = table.dup
      second_table.setbyte(0, 1)
      jpeg[dht...scan] = huffman_segment(table + second_table)
      jpeg.setbyte(jpeg.index("\xff\xda".b) + 6, 0x10)
      expect(valid_image?(jpeg)).to be(true)
    end

    it 'rejects an invalid DC symbol in a second table even when the scan selects the first' do
      second_table = table.dup
      second_table.setbyte(0, 1)
      second_table.setbyte(-1, 17)
      jpeg[dht...scan] = huffman_segment(table + second_table)
      expect(valid_image?(jpeg)).to be(false)
    end

    it 'rejects a partial second table before the frame' do
      segment = huffman_segment(table + "\x01")
      expect(valid_image?(jpeg.insert(2, segment))).to be(false)
    end
  end

  describe 'lossless JPEG structure' do
    let(:jpeg) { File.binread('spec/files/images/pixel-lossless.jpeg') }
    let(:restart_jpeg) { File.binread('spec/files/images/pixel-restart.jpeg') }

    it 'checks each single-component scan against the IDs in a 255-component frame' do
      components = (1..255).map { |id| [id, 0x11, 0].pack('C*') }.join
      jpeg[22, 2] = [8 + components.bytesize].pack('n')
      jpeg[29, 4] = "\xff".b + components
      scan = jpeg.byteslice(jpeg.index("\xff\xda".b)...-2)
      jpeg.insert(-3, scan)
      selector = jpeg.rindex("\xff\xda".b) + 5

      jpeg.setbyte(selector, 255)
      expect(valid_image?(jpeg)).to be(true)
      jpeg.setbyte(selector, 0)
      expect(valid_image?(jpeg)).to be(false)
    end

    it 'rejects a second frame header before the first scan' do
      expect(valid_image?(jpeg.insert(33, jpeg.byteslice(20, 13)))).to be(false)
    end

    it 'requires a scan in the final frame even after an earlier scan' do
      expect(valid_image?(jpeg.insert(-3, jpeg.byteslice(20, 13)))).to be(false)
    end

    [2, 3, 5].each do |length|
      it "rejects a DRI segment of length #{length} before the frame" do
        segment = [0xffdd, length].pack('nn') + ("\0" * (length - 2))
        expect(valid_image?(jpeg.insert(2, segment))).to be(false)
      end
    end

    it 'validates repeated DRI segments without allocating a string per interval' do
      bytes = jpeg.insert(2, [0xffdd, 4, 1].pack('nnn') * 50_000)
      before = GC.stat(:total_allocated_objects)
      expect(valid_image?(bytes)).to be(true)
      expect(GC.stat(:total_allocated_objects) - before).to be < 10_000
    end

    it 'enables restarts when a later interval replaces zero' do
      expect(valid_image?(restart_jpeg.insert(2, [0xffdd, 4, 0].pack('nnn')))).to be(true)
    end

    it 'rejects a restart marker without a DRI segment' do
      expect(valid_image?(jpeg.insert(68, "\xff\xd0".b))).to be(false)
    end

    it 'accepts a lossless scan with a restart interval of one row' do
      expect(valid_image?(restart_jpeg)).to be(true)
    end

    it 'disables a previously defined interval when a zero DRI precedes the scan' do
      restart_jpeg.insert(restart_jpeg.index("\xff\xda".b), [0xffdd, 4, 0].pack('nnn'))
      expect(valid_image?(restart_jpeg)).to be(false)
    end

    it 'accepts a DRI segment with a two-byte interval' do
      expect(valid_image?(jpeg.insert(2, [0xffdd, 4, 4].pack('nnn')))).to be(true)
    end
  end

  describe 'JPEG scan parameters without TurboJPEG' do
    before { allow(described_class.const_get(:Jpeg).const_get(:DECODER)).to receive(:available?).and_return(false) }

    {
      'a nonzero sequential start' => ['pixel.jpeg', 277, 1],
      'a shortened sequential band' => ['pixel.jpeg', 278, 62],
      'sequential approximation' => ['pixel.jpeg', 279, 1],
      'a progressive DC band including AC coefficients' => ['large.jpeg', 133, 1],
      'an excessive initial approximation' => ['large.jpeg', 134, 14],
      'a reversed progressive AC band' => ['large.jpeg', 65_766, 6],
      'an out-of-range progressive AC coefficient' => ['large.jpeg', 65_767, 64],
      'an excessive refinement approximation' => ['large.jpeg', 65_926, 0xed],
      'a skipped refinement bit' => ['large.jpeg', 65_926, 0x20]
    }.each do |description, (filename, offset, value)|
      it "rejects #{description}" do
        bytes = File.binread("spec/files/images/#{filename}")
        expect(valid_image?(bytes)).to be(true)
        bytes.setbyte(offset, value)
        expect(valid_image?(bytes)).to be(false)
      end
    end

    it 'rejects a progressive AC scan with multiple components' do
      bytes = File.binread('spec/files/images/pixel.jpeg')
      bytes.setbyte(bytes.index("\xff\xc0".b) + 1, 0xc2)
      bytes.setbyte(277, 1)
      expect(valid_image?(bytes)).to be(false)
    end
  end

  describe 'JPEG sample precision' do
    it 'accepts 12-bit extended sequential frames' do
      bytes = File.binread('spec/files/images/pixel.jpeg')
      frame = bytes.index("\xff\xc0".b)
      bytes.setbyte(frame + 1, 0xc1)
      bytes.setbyte(frame + 4, 12)
      expect(valid_image?(bytes)).to be(true)
    end

    it 'rejects 10-bit progressive frames' do
      bytes = File.binread('spec/files/images/large.jpeg')
      bytes.setbyte(bytes.index("\xff\xc2".b) + 4, 10)
      expect(valid_image?(bytes)).to be(false)
    end

    { 1 => false, 2 => true, 16 => true, 17 => false }.each do |precision, valid|
      it "#{valid ? 'accepts' : 'rejects'} #{precision}-bit lossless frames" do
        bytes = File.binread('spec/files/images/pixel-lossless.jpeg')
        bytes.setbyte(bytes.index("\xff\xc3".b) + 4, precision)
        expect(valid_image?(bytes)).to be(valid)
      end
    end
  end

  describe 'JPEG scan block counts without TurboJPEG' do
    let(:jpeg) { File.binread('spec/files/images/pixel.jpeg') }
    let(:frame) { jpeg.index("\xff\xc0".b) }

    before do
      allow(described_class.const_get(:Jpeg).const_get(:DECODER)).to receive(:available?).and_return(false)
    end

    it 'accepts ten blocks and rejects eleven in an interleaved DCT scan' do
      jpeg.setbyte(frame + 11, 0x42)
      expect(valid_image?(jpeg)).to be(true)

      jpeg.setbyte(frame + 17, 0x12)
      expect(valid_image?(jpeg)).to be(false)
    end

    it 'does not apply the DCT block limit to lossless frames' do
      jpeg.setbyte(frame + 1, 0xc3)
      jpeg.setbyte(frame + 11, 0x44)
      scan = jpeg.index("\xff\xda".b)
      jpeg.setbyte(scan + 8, 0x10)
      jpeg.setbyte(scan + 10, 0x10)
      expect(valid_image?(jpeg)).to be(true)
    end

    it 'counts only selected components and exempts single-component scans' do
      jpeg.setbyte(frame + 11, 0x44)
      expect(valid_image?(jpeg)).to be(false)

      scan = jpeg.index("\xff\xda".b)
      jpeg[scan, 14] = "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x11".b +
                       "\xff\xda\x00\x0a\x02\x02\x11\x03\x11\x00\x3f\x00".b
      expect(valid_image?(jpeg)).to be(true)
    end
  end

  describe 'JPEG scan boundaries' do
    let(:jpeg) { described_class.const_get(:Jpeg) }
    let(:state) { jpeg.const_get(:FrameState).new }
    let(:padding) { "\x7f".b * ((16 * 1024) - 1) }
    let(:tables) { [0xffc4, 38].pack('nn') + [0, 1, 0x10, 1].pack('CCx16CCx16') }
    let(:frame) { "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00".b + tables }
    let(:empty_apps) { (0xe0..0xef).map { |marker| [0xff, marker, 2].pack('CCn') }.join }
    let(:empty_comment) { "\xff\xfe\x00\x02".b }
    let(:scan_header) { "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00".b }

    it 'rejects a lossless scan selecting an undefined DC table' do
      bytes = File.binread('spec/files/images/pixel-lossless.jpeg')
      bytes.setbyte(bytes.index("\xff\xda".b) + 6, 0x20)
      expect(valid_image?(bytes)).to be(false)
    end

    { 'DC' => 0x20, 'AC' => 0x02 }.each do |kind, selector|
      it "rejects an undefined #{kind} table on a later sequential component without TurboJPEG" do
        bytes = File.binread('spec/files/images/pixel.jpeg')
        bytes.setbyte(bytes.index("\xff\xc0".b) + 1, 0xc1) # Extended sequential permits table 2.
        bytes.setbyte(bytes.index("\xff\xda".b) + 8, selector)
        allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)
        expect(valid_image?(bytes)).to be(false)
      end
    end

    it 'requires the AC table before the first progressive AC scan' do
      bytes = File.binread('spec/files/images/large.jpeg')
      first_scan = bytes.index("\xff\xda".b)
      ac_table = bytes.index("\xff\xc4".b, first_scan)
      ac_scan = bytes.index("\xff\xda".b, ac_table)
      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
      bytes.slice!(ac_table...ac_scan)
      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(false)
    end

    it 'uses a DC table defined before the frame and needs none for progressive DC refinement' do
      bytes = File.binread('spec/files/images/large.jpeg')
      table = bytes.slice!(bytes.index("\xff\xc4".b)...bytes.index("\xff\xda".b))
      table.setbyte(4, 1)
      bytes.insert(2, table)
      bytes.setbyte(bytes.index("\xff\xda".b) + 6, 0x10)
      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
    end

    it 'rejects a second Huffman table missing its last symbol' do
      tables.setbyte(3, tables.bytesize - 3)
      tables.chop!
      expect(valid_jpeg_structure?(StringIO.new(frame + scan_header + "\x11\xff\xd9".b))).to be(false)
    end

    it 'accepts arithmetic scans without Huffman tables' do
      bytes = frame.delete_suffix(tables)
      bytes.setbyte(3, 0xc9)
      expect(valid_jpeg_structure?(StringIO.new(bytes + scan_header + "\x11\xff\xd9".b))).to be(true)
    end

    it 'uses the new frame type when switching from sequential to progressive scans' do
      prefix = frame + scan_header + "\x11".b
      progressive = frame.byteslice(2..)
      progressive.setbyte(1, 0xc2)
      suffix = "\x11\xff\xd9".b

      expect(valid_jpeg_structure?(StringIO.new(prefix + progressive + scan_header + suffix))).to be(false)
      scan_header.setbyte(-2, 0)
      expect(valid_jpeg_structure?(StringIO.new(prefix + progressive + scan_header + suffix))).to be(true)
    end

    it 'checks the quantization table selector of every frame component without TurboJPEG' do
      bytes = File.binread('spec/files/images/pixel.jpeg')
      last_selector = bytes.index("\xff\xc0".b) + 18
      allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)

      bytes.setbyte(last_selector, 3)
      expect(valid_image?(bytes)).to be(true)
      bytes.setbyte(last_selector, 4)
      expect(valid_image?(bytes)).to be(false)
    end

    it 'rejects an undefined scan component after the first selector without TurboJPEG' do
      bytes = File.binread('spec/files/images/pixel.jpeg')
      bytes.setbyte(bytes.index("\xff\xda".b) + 7, 255)
      allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)

      expect(valid_image?(bytes)).to be(false)
    end

    [0x20, 0x02, 0x40, 0x04].each do |selectors|
      it "rejects baseline Huffman selectors #{selectors.to_s(16)} in a later component without TurboJPEG" do
        bytes = File.binread('spec/files/images/pixel.jpeg')
        bytes.setbyte(bytes.index("\xff\xda".b) + 8, selectors)
        allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)

        expect(valid_image?(bytes)).to be(false)
      end
    end

    it 'allows AC table 3 but rejects table 4 in the last progressive scan without TurboJPEG' do
      bytes = File.binread('spec/files/images/large.jpeg')
      offset = bytes.rindex("\xff\xda".b) + 6
      allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)

      bytes.setbyte(offset, 0x03)
      expect(valid_image?(bytes)).to be(false)
      bytes.setbyte(bytes.rindex("\xff\xc4".b) + 4, 0x13)
      expect(valid_image?(bytes)).to be(true)
      bytes.setbyte(offset, 0x04)
      expect(valid_image?(bytes)).to be(false)
    end

    it 'allows DC table 3 but requires a zero AC selector for lossless JPEG' do
      bytes = File.binread('spec/files/images/pixel-lossless.jpeg')
      offset = bytes.index("\xff\xda".b) + 6

      bytes.setbyte(offset, 0x30)
      expect(valid_image?(bytes)).to be(false)
      bytes.setbyte(bytes.index("\xff\xc4".b) + 4, 0x03)
      expect(valid_image?(bytes)).to be(true)
      bytes.setbyte(offset, 0x40)
      expect(valid_image?(bytes)).to be(false)
      bytes.setbyte(offset, 0x31)
      expect(valid_image?(bytes)).to be(false)
    end

    it 'rejects duplicate component selectors within a scan without TurboJPEG' do
      bytes = File.binread('spec/files/images/pixel.jpeg')
      bytes.setbyte(bytes.index("\xff\xda".b) + 7, 1)
      allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)

      expect(valid_image?(bytes)).to be(false)
    end

    it 'matches selectors by declared ID even when the frame has only one component' do
      frame.setbyte(12, 255)
      allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)

      expect(valid_image?(frame + scan_header + "\x11\xff\xd9".b)).to be(false)
      scan_header.setbyte(5, 255)
      expect(valid_image?(frame + scan_header + "\x11\xff\xd9".b)).to be(true)
    end

    it 'checks component IDs in later progressive scans without TurboJPEG' do
      bytes = File.binread('spec/files/images/large.jpeg')
      allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)

      expect(valid_image?(bytes)).to be(true)
      bytes.setbyte(bytes.rindex("\xff\xda".b) + 5, 255)
      expect(valid_image?(bytes)).to be(false)
    end

    it 'rejects invalid precision in a later baseline frame' do
      later_frame = frame.byteslice(2..)
      later_frame.setbyte(4, 12)
      bytes = frame + scan_header + "\x11".b + later_frame + scan_header + "\x11\xff\xd9".b
      expect(jpeg.const_get(:DECODER)).not_to receive(:available?)
      expect(valid_image?(bytes)).to be(false)
    end

    it 'buffers 400,000 comments before the first frame without allocating a string per comment' do
      comments = "\xff\xfe\x00\x03a".b * 400_000
      bytes = File.binread('spec/files/images/large.jpeg').insert(2, comments)
      file = StringIO.new(bytes)
      reads = 0
      allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)
      expect(file).not_to receive(:getbyte)
      allow(file).to receive(:read).and_wrap_original do |read, length|
        reads += 1
        expect(reads).to be <= 1 + (bytes.bytesize - 2).ceildiv(16 * 1024)
        expect(length).to be <= 16 * 1024
        read.call(length)
      end

      before = GC.stat(:total_allocated_objects)
      expect(described_class.valid?(file, bytes.bytesize)).to be(true)
      expect(GC.stat(:total_allocated_objects) - before).to be < 100_000
    end

    [*(0xe0..0xef), 0xfe].each do |marker|
      [1, 2].each do |size|
        it "handles metadata marker 0x#{marker.to_s(16)} after #{size} payload bytes, including split segments" do
          prefix = [0xff, 0xe1, size + 2].pack('CCn') + ('x' * size)
          segment = [0xff, marker, 3, 0xff].pack('CCnC')
          bytes = prefix + segment + empty_comment + "\xff\xd9".b

          buffer = scan_buffer(StringIO.new(bytes))
          expect_metadata_dispatch(buffer, marker, batched: size == 1)

          (1...segment.bytesize).each do |split|
            fill = "\xff".b * ((16 * 1024) - prefix.bytesize - split)
            expect_metadata_dispatch(scan_buffer(StringIO.new(fill + bytes)), marker, batched: false)
          end
        end
      end
    end

    def expect_metadata_dispatch(buffer, marker, batched:)
      following = jpeg.send(:jpeg_segment_following_marker, buffer, state, buffer.read_marker)
      expect(following).to eq(batched ? 0xd9 : marker)
      return if batched

      expect(jpeg.send(:jpeg_segment_following_marker, buffer, state, following)).to eq(0xd9)
    end

    (1..4).each do |split|
      it "batches one-byte metadata split after byte #{split} at a chunk boundary" do
        comments = ("\xff".b * (4 - split)) + ("\xff\xfe\x00\x03x".b * 3276)
        metadata = (0..255).map do |byte|
          [0xff, 0xe0 + (byte % 16), 3, byte].pack('CCnC') + "\xff\xff\xfe\x00\x03\xff".b
        end.join
        bytes = frame.dup.insert(2, comments + metadata) + scan_header + "\x11\xff\xd9".b
        allow(jpeg).to receive(:read_jpeg_segment).and_call_original

        expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
        expect(jpeg).to have_received(:read_jpeg_segment).with(anything, anything, a_value_between(0xe0, 0xfe)).twice
      end
    end

    it 'rejects invalid lengths, missing payloads and stray bytes after one-byte metadata' do
      prefix = frame + scan_header + "\x11".b + ("\xff\xfe\x00\x03x".b * 2)
      ["\xff\xe0\x00\x01\xff\xd9".b, "\xff\xfe\x00\x03".b, "x\xff\xd9".b].each do |suffix|
        expect(valid_jpeg_structure?(StringIO.new(prefix + suffix))).to be(false)
      end
    end

    (1..3).each do |split|
      it "batches mixed empty APP segments split after byte #{split} at a chunk boundary" do
        apps = ("\xff".b * (4 - split)) + (empty_apps * 320) + (("\xff".b + empty_apps) * 320)
        bytes = frame.dup.insert(2, apps) + scan_header + "\x11\xff\xd9".b
        allow(jpeg).to receive(:read_jpeg_segment).and_call_original

        expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
        expect(jpeg).to have_received(:read_jpeg_segment).with(anything, anything, 0xe0..0xef).at_most(3).times
      end
    end

    it 'respects APP payloads containing markers between runs of empty APP segments' do
      payload = empty_apps + "\xff\xd9".b
      app = "\xff\xe1".b + [payload.bytesize + 2].pack('n') + payload
      bytes = frame + scan_header + "\x11".b + empty_apps + app + empty_apps + "\xff\xd9".b
      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
    end

    it 'rejects invalid lengths and truncated APP segments after empty APP segments' do
      prefix = frame + scan_header + "\x11".b + empty_apps + "\xff\xef".b
      ["".b, "\x00".b, "\x00\x00\xff\xd9".b, "\x00\x01\xff\xd9".b, "\x00\x05\xff\xd9".b].each do |suffix|
        expect(valid_jpeg_structure?(StringIO.new(prefix + suffix))).to be(false)
      end
    end

    (1..3).each do |split|
      it "batches empty comments split after byte #{split} at a chunk boundary" do
        comments = ("\xff".b * (4 - split)) + (empty_comment * 10_000)
        bytes = frame.dup.insert(2, comments) + scan_header + "\x11\xff\xd9".b
        allow(jpeg).to receive(:read_jpeg_segment).and_call_original

        expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
        expect(jpeg).to have_received(:read_jpeg_segment).with(anything, anything, 0xfe).at_most(3).times
      end
    end

    it 'batches empty comments with marker fill bytes across chunks' do
      comments = ("\xff".b + empty_comment) * 10_000
      bytes = frame.dup.insert(2, comments) + scan_header + "\x11\xff\xd9".b
      allow(jpeg).to receive(:read_jpeg_segment).and_call_original

      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
      expect(jpeg).to have_received(:read_jpeg_segment).with(anything, anything, 0xfe).at_most(4).times
    end

    it 'respects comment payloads containing markers between runs of empty comments after scan data' do
      comments = empty_comment * 10
      payload = empty_comment + "\xff\xd9".b
      comment = "\xff\xfe".b + [payload.bytesize + 2].pack('n') + payload
      bytes = frame + scan_header + "\x11".b + comments + comment + comments + "\xff\xd9".b
      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
    end

    it 'rejects truncated or invalid comment lengths after empty comments' do
      prefix = frame + scan_header + "\x11".b + (empty_comment * 10) + "\xff\xfe".b
      ["".b, "\x00".b, "\x00\x00\xff\xd9".b, "\x00\x01\xff\xd9".b].each do |suffix|
        expect(valid_jpeg_structure?(StringIO.new(prefix + suffix))).to be(false)
      end
    end

    it 'skips a comment spanning multiple chunks and resumes at the next marker' do
      comment = "\xff\xfe\xff\xff".b + ("a" * 65_533)
      bytes = frame.dup.insert(2, comment) + scan_header + "\x11\xff\xd9".b
      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
    end

    it 'rejects a comment whose length is missing its second byte' do
      buffer = scan_buffer(StringIO.new(padding + "\x03".b))
      buffer.read(padding.bytesize)
      expect(jpeg.send(:read_jpeg_segment, buffer, jpeg.const_get(:FrameState).new, 0xfe)).to be_nil
    end

    it 'rejects a skipped comment missing its last payload byte across chunks' do
      buffer = scan_buffer(StringIO.new("\xff\xff".b + ("a" * 65_532)))
      expect(jpeg.send(:read_jpeg_segment, buffer, jpeg.const_get(:FrameState).new, 0xfe)).to be_nil
    end

    it 'validates an 8 MiB marker fill run with bounded reads and few getbyte calls' do
      bytes = File.binread('spec/files/images/large.jpeg').insert(2, "\xff".b * (8 * 1024 * 1024))
      file = StringIO.new(bytes)
      getbyte_calls = 0
      allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)
      allow(file).to receive(:getbyte).and_wrap_original do |getbyte|
        getbyte_calls += 1
        expect(getbyte_calls).to be <= 16
        getbyte.call
      end
      allow(file).to receive(:read).and_wrap_original do |read, length|
        expect(length).to be <= 16 * 1024
        read.call(length)
      end

      expect(described_class.valid?(file, bytes.bytesize)).to be(true)
    end

    it 'rejects a marker fill run that ends at EOF before the marker code' do
      bytes = "\xff\xd8".b + ("\xff".b * (32 * 1024))
      expect(valid_image?(bytes)).to be(false)
    end

    it 'groups TEM markers across chunks before frame and scan headers' do
      markers = "\xff".b + ("\xff\x01".b * 20_000) + "\xff\xff\x01\xff".b
      bytes = frame.dup.insert(2, markers) + markers + scan_header + "\x11\xff\xd9".b
      allow(jpeg).to receive(:read_jpeg_segment).and_call_original

      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
      expect(jpeg).to have_received(:read_jpeg_segment).with(anything, anything, 0x01).at_most(6).times
    end

    it 'rejects a TEM run after scan data without a complete end marker' do
      bytes = frame + scan_header + "\x11".b + ("\xff\x01".b * 10_000)
      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(false)
      expect(valid_jpeg_structure?(StringIO.new(bytes + "\xff".b))).to be(false)
    end

    [16_382, 16_383].each do |size|
      it "consumes the end marker after #{size} bytes of scan data" do
        scan = scan_buffer(StringIO.new(("a" * size) + "\xff\xd9".b))
        expect(scan.read_scan).to eq([0xd9, true])
        expect(scan).to be_eof
      end
    end

    it 'reports an immediate end marker without scan data' do
      scan = scan_buffer(StringIO.new("\xff\xd9".b))
      expect(scan.read_scan).to eq([0xd9, false])
    end

    it 'counts a stuffed byte split across chunks as scan data' do
      restarts = "\xff\xd0".b * ((8 * 1024) - 1)
      scan = scan_buffer(StringIO.new(restarts + "\xff\xff\x00\xff\xd9".b))
      expect(scan.read_scan(restart_interval: 1)).to eq([0xd9, true])
      expect(scan).to be_eof
    end

    it 'batches alternating DRI segments with fill bytes across chunks' do
      intervals = ([0xffdd, 4, 0].pack('nnn') + "\xff".b + [0xffdd, 4, 10].pack('nnn')) * 5000
      bytes = frame + intervals + scan_header + "\x11\xff\xd0\x11\xff\xd9".b
      allow(jpeg).to receive(:marker_after_restart_interval).and_call_original

      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
      expect(jpeg).to have_received(:marker_after_restart_interval).at_most(8).times
    end

    it 'applies the last DRI in each run to its following scan' do
      enabled = [0xffdd, 4, 0, 0xffdd, 4, 1].pack('n*')
      disabled = [0xffdd, 4, 1, 0xffdd, 4, 0].pack('n*')
      restart = "\x11\xff\xd0\x11".b
      prefix = frame + enabled + scan_header + restart + disabled + scan_header

      expect(valid_jpeg_structure?(StringIO.new(prefix + "\x11\xff\xd9".b))).to be(true)
      expect(valid_jpeg_structure?(StringIO.new(prefix + restart + "\xff\xd9".b))).to be(false)
    end

    it 'rejects invalid lengths and truncated intervals after a DRI run' do
      prefix = frame + scan_header + "\x11".b + ([0xffdd, 4, 1].pack('nnn') * 3)
      [2, 3, 5].each do |length|
        expect(valid_jpeg_structure?(StringIO.new(prefix + [0xffdd, length, 1, 0xffd9].pack('n*')))).to be(false)
      end
      expect(valid_jpeg_structure?(StringIO.new(prefix + "\xff\xdd\x00\x04\x01".b))).to be(false)
    end

    it 'reads a big-endian DRI interval split across chunks' do
      prefix = "\xff".b * ((16 * 1024) - 5)
      buffer = scan_buffer(StringIO.new(prefix + [0xffdd, 4, 0x1234, 0xffd9].pack('nnnn')))
      expect(jpeg.send(:jpeg_segment_following_marker, buffer, state, buffer.read_marker)).to eq(0xd9)
      expect(state.restart_interval).to eq(0x1234)
      expect(buffer).to be_eof
    end

    it 'preserves the restart interval across a two-byte comment' do
      state.restart_interval = 3
      buffer = scan_buffer(StringIO.new([4, 7, 0xffd9].pack('nnn')))
      expect(jpeg.send(:jpeg_segment_following_marker, buffer, state, 0xfe)).to eq(0xd9)
      expect(state.restart_interval).to eq(3)
    end

    [0, 1].each do |size|
      it "rejects a DRI segment with only #{size} interval bytes" do
        buffer = scan_buffer(StringIO.new([4].pack('n') + ("\x01" * size)))
        state.restart_interval = 3
        expect(jpeg.send(:jpeg_segment_following_marker, buffer, state, 0xdd)).to be_nil
        expect(state.restart_interval).to eq(3)
      end
    end

    it 'rejects a split restart marker without a DRI segment' do
      header = frame + scan_header
      bytes = header + ("a" * (16_383 - header.bytesize + 2)) + "\xff\xd0\x43\xff\xd9".b
      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(false)
    end

    it 'skips a restart marker with fill bytes spanning the chunk boundary' do
      scan = scan_buffer(StringIO.new(padding + "\xff\xff\xd7\x43\xff\xd9".b))
      expect(scan.read_scan(restart_interval: 1)).to eq([0xd9, true])
      expect(scan).to be_eof
    end

    it 'leaves the stream after a split marker and before the next segment' do
      scan = scan_buffer(StringIO.new(padding + "\xff\xff\xda\x00\x08".b))
      expect(scan.read_scan).to eq([0xda, true])
      expect(scan.read(2)).to eq("\x00\x08".b)
    end

    it 'leaves the stream after a marker found inside the chunk' do
      scan = scan_buffer(StringIO.new("\x43\xff\xda\x00\x08".b))
      expect(scan.read_scan).to eq([0xda, true])
      expect(scan.read(2)).to eq("\x00\x08".b)
    end

    it 'reports no scan data for restart markers alone' do
      scan = scan_buffer(StringIO.new(("\xff\xd0".b * (16 * 1024)) + "\xff\xd9".b))
      expect(scan.read_scan(restart_interval: 1)).to eq([0xd9, false])
    end

    it 'reports a missing marker code after a truncated prefix' do
      scan = scan_buffer(StringIO.new(padding + "\xff\xff".b))
      expect(scan.read_scan).to eq([nil, true])
    end

    it 'reads the short scans without rereading buffered bytes' do
      bytes = frame + ((scan_header + "\x11".b) * 10_000) + "\xff\xd9".b
      file = StringIO.new(bytes)
      bytes_read = 0
      allow(file).to receive(:read).and_wrap_original do |read, *args|
        read.call(*args).tap { |chunk| bytes_read += chunk.to_s.bytesize }
      end

      expect(valid_jpeg_structure?(file)).to be(true)
      expected_reads = (bytes.bytesize - 2).fdiv(16 * 1024).ceil
      expect(file).to have_received(:read).exactly(expected_reads).times
      expect(bytes_read).to be <= bytes.bytesize
    end

    [3, 5].each do |header_bytes|
      it "reads a following scan header split after #{header_bytes} bytes" do
        prefix_size = frame.bytesize - 2 + scan_header.bytesize
        data = "\x11".b * ((16 * 1024) - prefix_size - header_bytes)
        bytes = frame + scan_header + data + scan_header + "\x11\xff\xd9".b
        expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(true)
      end
    end

    it 'rejects trailing bytes buffered after the end marker' do
      bytes = frame + scan_header + "\x11\xff\xd9\x00".b
      expect(valid_jpeg_structure?(StringIO.new(bytes))).to be(false)
    end

    def scan_buffer(file)
      jpeg.const_get(:ScanBuffer).new(file)
    end

    def valid_jpeg_structure?(file)
      allow(jpeg.const_get(:DECODER)).to receive(:available?).and_return(false)
      jpeg.valid?(file)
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
    'accepts out-of-range padding bits' => [[0x12, 0x2f], [0x12, 0x1d], true],
    'rejects an out-of-range second sample in a full byte' => [[0x13, 0x2f], [0x13, 0x1c], false],
    'rejects an out-of-range sample in the final byte' => [[0x12, 0x3f], [0x12, 0x2d], false]
  }.each do |behavior, (unfiltered, sub_filtered, valid)|
    { 'None' => [0, *unfiltered], 'Sub' => [1, *sub_filtered] }.each do |filter, scanline|
      it "#{behavior} in a packed PNG row with the #{filter} filter" do
        ihdr = [3, 1, 4, 3, 0, 0, 0].pack('NNCCCCC')
        idat = png_chunk('IDAT', Zlib.deflate(scanline.pack('C*')))
        body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + png_chunk('PLTE', "\0" * 9) + idat +
               png.byteslice(-12, 12)
        expect(valid_image?(body)).to eq(valid)
      end
    end
  end

  describe 'indexed PNG rows' do
    def indexed_png(width, height, scanlines, depth: 8, interlace: 0, entries: 2)
      ihdr = [width, height, depth, 3, 0, 0, interlace].pack('NNCCCCC')
      idat = png_chunk('IDAT', Zlib.deflate(scanlines))
      palette = entries ? png_chunk('PLTE', "\0" * (entries * 3)) : ''
      png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + palette + idat + png.byteslice(-12, 12)
    end

    { 1 => 2, 2 => 4, 4 => 16, 8 => 256 }.each do |depth, capacity|
      context "with #{depth}-bit indexed color" do
        let(:bit_depth) { depth }

        def valid_pixel?(index, entries)
          row = [0, index << (8 - bit_depth)].pack('CC')
          valid_image?(indexed_png(1, 1, row, depth: bit_depth, entries: entries))
        end

        it 'requires a palette' do
          expect(valid_pixel?(0, nil)).to be(false)
        end

        it 'checks indices against the last available entry in a partial palette' do
          entries = capacity - 1
          expect(valid_pixel?(entries - 1, entries)).to be(true)
          expect(valid_pixel?(entries, entries)).to be(false)
        end

        it 'accepts the highest index in a full palette' do
          expect(valid_pixel?(capacity - 1, capacity)).to be(true)
        end

        it 'rejects an oversized palette even for index zero' do
          expect(valid_pixel?(0, capacity + 1)).to be(false)
        end
      end
    end

    (0..4).each do |filter|
      it "validates a split single row with filter #{filter} without buffering decoded samples" do
        validator = described_class.const_get(:Png).const_get(:PngIndexedRows)
        rows = validator.new([[32_769, 1, 32_768]], 8, 2)
        expect(rows.valid_chunk?([filter, 1].pack('CC') + ("\0" * 16_382))).to be(true)
        expect(rows.valid_chunk?("\0" * 16_384)).to be(true)
        expect(rows.instance_variable_get(:@previous)).to be_empty
        expect(rows.valid_chunk?("\x02")).to be(false)
      end
    end

    it 'leaves prediction buffers unchanged on the final rows of Adam7 passes' do
      png_validator = described_class.const_get(:Png)
      passes = png_validator.send(:png_adam7_layout, 4, 4, 8)
      rows = png_validator.const_get(:PngIndexedRows).new(passes, 8, 2)
      passes.each do |_stride, height, width|
        first = "\0" + ("\x01" * width)
        expect(rows.valid_chunk?(first)).to be(true) if height == 2
        previous = rows.instance_variable_get(:@previous)
        final = height == 1 ? first : "\x02".b + ("\xff".b * width)
        expect(rows.valid_chunk?(final)).to be(true)
        expect(previous).to eq(height == 1 ? '' : "\x01" * width)
      end
    end

    it 'checks every index in a run of one-pixel rows across inflater chunks' do
      rows = "\x00\x01".b * 20_000
      expect(valid_image?(indexed_png(1, 20_000, rows))).to be(true)
      rows.setbyte(-3, 2)
      expect(valid_image?(indexed_png(1, 20_000, rows))).to be(false)
    end

    it 'validates single-byte Sub rows across inflater chunks without allocating a string per row' do
      rows = "\x01\x01".b * 20_000
      image = indexed_png(1, 20_000, rows)
      before = GC.stat(:total_allocated_objects)
      valid = valid_image?(image)
      allocations = GC.stat(:total_allocated_objects) - before

      expect(valid).to be(true)
      expect(allocations).to be < 5_000
      rows.setbyte(-1, 2)
      expect(valid_image?(indexed_png(1, 20_000, rows))).to be(false)
    end

    [1, 2, 15].each do |width|
      it "reconstructs alternating #{width}-byte Up rows across inflater chunks without allocating a string per row" do
        pair = [2, *([1] * width), 2, *([255] * width)].pack('C*')
        rows = pair * 10_000
        image = indexed_png(width, 20_000, rows)
        before = GC.stat(:total_allocated_objects)
        valid = valid_image?(image)
        allocations = GC.stat(:total_allocated_objects) - before

        expect(valid).to be(true)
        expect(allocations).to be < 5_000
        rows.setbyte(-1, 1)
        expect(valid_image?(indexed_png(width, 20_000, rows))).to be(false)
      end
    end

    {
      1 => [2, 0x10, 2, 0x0f, 2],
      3 => [2, 0x01, 0x10, 2, 0xff, 0x0f, 2, 0x01]
    }.each do |width, prefix|
      it "retains reconstructed Up padding in #{width}-pixel packed rows at every chunk split" do
        validator = described_class.const_get(:Png).const_get(:PngIndexedRows)
        [0xe1, 1].each do |residual|
          rows = [*prefix, residual].pack('C*')
          (1...rows.bytesize).each do |split|
            indexed = validator.new([[rows.bytesize / 3, 3, width]], 4, 2)
            valid = indexed.valid_chunk?(rows.byteslice(0, split)) && indexed.valid_chunk?(rows.byteslice(split..))
            expect(valid).to eq(residual == 0xe1)
          end
        end
      end
    end

    it 'resets single-byte Up prediction between Adam7 passes' do
      rows = [2, 1, 2, 1, 2, 1, 2, 0, 2, 1, 2, 255, 2, 1, 2, 255].pack('C*')
      expect(valid_image?(indexed_png(1, 8, rows, interlace: 1))).to be(true)
    end

    it 'validates isolated None and Sub rows across inflater chunks without allocating per match' do
      rows = [0, 1, 2, 0, 1, 1, 3, 1, 0, 1, 4, 0].pack('C*') * 4_000
      image = indexed_png(1, 24_000, rows)
      before = GC.stat(:total_allocated_objects)
      valid = valid_image?(image)
      allocations = GC.stat(:total_allocated_objects) - before

      expect(valid).to be(true)
      expect(allocations).to be < 5_000
      rows.setbyte(-3, 2)
      expect(valid_image?(indexed_png(1, 24_000, rows))).to be(false)
    end

    it 'checks mixed None and Sub runs across inflater chunks without visiting each short row' do
      rows = "\x00\x01\x01\x00".b * 10_000
      validator = described_class.const_get(:Png).const_get(:PngIndexedRows)
      indexed = validator.new([[2, 20_000, 1]], 8, 2)
      expect(indexed).not_to receive(:valid_short_row?)
      expect(indexed.valid_chunk?(rows)).to be(true)
      expect(valid_image?(indexed_png(1, 20_000, rows))).to be(true)
      rows.setbyte(20_003, 2)
      expect(valid_image?(indexed_png(1, 20_000, rows))).to be(false)
    end

    { 2 => 0x1f, 3 => 0x0f, 4 => 0x1f }.each do |filter, prediction|
      it "preserves packed padding from batched and isolated Sub rows for filter #{filter} at every chunk split" do
        validator = described_class.const_get(:Png).const_get(:PngIndexedRows)
        [0, 2].product([0, 0x20]).each do |first_filter, decoded|
          rows = [first_filter, 0, 1, 0x1f, filter, decoded - prediction, 1, 0, 0, 0x1f].pack('C*')
          (0..rows.bytesize).each do |split|
            indexed = validator.new([[2, 5, 1]], 4, 2)
            valid = indexed.valid_chunk?(rows.byteslice(0, split)) && indexed.valid_chunk?(rows.byteslice(split..))
            expect(valid).to eq(decoded.zero?)
          end
        end
      end
    end

    it 'changes the packed sample mask between consecutive single-byte Adam7 passes' do
      rows = [0, 0x1f, 1, 0x1f, 0, 0x1f, 1, 0x1f, 1, 0x11, 2, 0].pack('C*')
      expect(valid_image?(indexed_png(2, 4, rows, depth: 4, interlace: 1))).to be(true)
      rows.setbyte(-3, 0x1f)
      expect(valid_image?(indexed_png(2, 4, rows, depth: 4, interlace: 1))).to be(false)
    end

    it 'resets prediction after single-byte Sub rows at Adam7 pass boundaries' do
      rows = [1, 1, 1, 1, 2, 1, 2, 255].pack('C*')
      expect(valid_image?(indexed_png(1, 4, rows, interlace: 1))).to be(true)
    end

    it 'reconstructs the second byte of a wider Sub row' do
      expect(valid_image?(indexed_png(2, 1, [1, 1, 255].pack('C*')))).to be(true)
      expect(valid_image?(indexed_png(2, 1, [1, 1, 1].pack('C*')))).to be(false)
    end

    it 'retains the last packed row including padding for Up at every chunk split' do
      validator = described_class.const_get(:Png).const_get(:PngIndexedRows)
      [0xff, 1].each do |residual|
        rows = [0, 0, 0, 0, 0x01, 0x1f, 2, 0xff, residual].pack('C*')
        (1...rows.bytesize).each do |split|
          indexed = validator.new([[3, 3, 3]], 4, 2)
          valid = indexed.valid_chunk?(rows.byteslice(0, split)) && indexed.valid_chunk?(rows.byteslice(split..))
          expect(valid).to eq(residual == 0xff)
        end
      end
    end

    it 'resets the predictor between consecutive unfiltered Adam7 passes' do
      rows = [0, 1, 0, 1, 2, 1, 2, 255].pack('C*')
      expect(valid_image?(indexed_png(1, 4, rows, interlace: 1))).to be(true)
    end

    it 'handles isolated Sub and Up zeros without scanning for runs at every inflater split' do
      validator = described_class.const_get(:Png).const_get(:PngIndexedRows)
      sub = [1, 0, 0x01, 0, 0x10, 0].pack('C*')
      up = [2, 1, 0, 255, 0, 0x0e].pack('C*')
      [255, 1].each do |residual|
        rows = sub + up + [2, 255, 0, 1, 0, residual].pack('C*')
        (1...rows.bytesize).each do |split|
          indexed = validator.new([[6, 3, 9]], 4, 2)
          expect(indexed).not_to receive(:consume_zero_run)
          valid = indexed.valid_chunk?(rows.byteslice(0, split)) && indexed.valid_chunk?(rows.byteslice(split..))
          expect(valid).to eq(residual == 255)
        end
      end
    end

    it 'rejects an invalid Sub index immediately after an isolated zero' do
      expect(valid_image?(indexed_png(3, 1, [1, 1, 0, 1].pack('C*')))).to be(false)
    end

    it 'retains packed Sub zero pairs for Up without scanning runs at every inflater split' do
      validator = described_class.const_get(:Png).const_get(:PngIndexedRows)
      sub = [1, 0x01, 0, 0, 0x10, 0, 0].pack('C*')
      [0x0e, 0x0f].each do |residual|
        rows = sub + [2, 0xff, 0xff, 0xff, 0xef, 0xef, residual].pack('C*')
        (1...rows.bytesize).each do |split|
          indexed = validator.new([[7, 2, 11]], 4, 2)
          expect(indexed).not_to receive(:consume_zero_run)
          valid = indexed.valid_chunk?(rows.byteslice(0, split)) && indexed.valid_chunk?(rows.byteslice(split..))
          expect(valid).to eq(residual == 0x0e)
        end
      end
    end

    it 'rejects an invalid Sub index immediately after a zero pair' do
      expect(valid_image?(indexed_png(4, 1, [1, 1, 0, 0, 1].pack('C*')))).to be(false)
    end

    it 'repeats Sub samples across inflater chunks and retains each run for the next Up row' do
      width = 32_768
      first = "\0" * (width + 1)
      sub = "\x01\x01".b + ("\0" * (width - 1))
      sub.setbyte(width - 3, 255)
      sub.setbyte(width - 1, 1)
      up = "\x02".b + ("\0" * width)
      up.setbyte(width - 4, 255)
      up.setbyte(width - 2, 1)
      up.setbyte(width, 255)
      rows = described_class.const_get(:Png).const_get(:PngIndexedRows)
      expect_any_instance_of(rows).to receive(:unfilter).exactly(6).times.and_call_original

      expect(valid_image?(indexed_png(width, 3, first + sub + up))).to be(true)
    end

    it 'rejects an invalid Sub index reconstructed after a run of nonzero samples' do
      scanline = "\x01\x01" + ("\0" * 32_766) + "\x01"
      expect(valid_image?(indexed_png(32_768, 1, scanline))).to be(false)
    end

    it 'retains a repeated packed Sub byte including its padding for the next Up row' do
      rows = [1, 0x11, 0, 0, 2, 0, 0, 0x0e].pack('C*')
      expect(valid_image?(indexed_png(5, 2, rows, depth: 4))).to be(true)
      rows.setbyte(-1, 0x0f)
      expect(valid_image?(indexed_png(5, 2, rows, depth: 4))).to be(false)
    end

    it 'reuses unchanged samples across inflater chunks and retains changes for the next row' do
      width = 32_768
      first = "\x00".b + ("\x01".b * width)
      up = "\x02".b + ("\0".b * width)
      mixed = up.dup
      mixed.setbyte(3, 255)
      mixed.setbyte(width - 1, 255)
      last = up.dup
      last.setbyte(3, 1)
      last.setbyte(width - 1, 1)
      last.setbyte(width, 255)
      rows = described_class.const_get(:Png).const_get(:PngIndexedRows)
      expect_any_instance_of(rows).to receive(:unfilter).exactly(5).times.and_call_original

      expect(valid_image?(indexed_png(width, 4, first + mixed + up + last))).to be(true)
    end

    it 'rejects an invalid reconstructed index after a zero run spanning inflater chunks' do
      width = 32_768
      scanlines = "\x00" + ("\x01" * width) + "\x02" + ("\0" * (width - 2)) + "\x01\x00"
      expect(valid_image?(indexed_png(width, 2, scanlines))).to be(false)
    end

    it 'preserves padding bits when skipping the last packed byte' do
      rows = [0, 0x01, 0x1f, 2, 0xff, 0, 2, 0, 0].pack('C*')
      expect(valid_image?(indexed_png(3, 3, rows, depth: 4))).to be(true)
      rows.setbyte(-1, 1)
      expect(valid_image?(indexed_png(3, 3, rows, depth: 4))).to be(false)
    end

    it 'skips unchanged Paeth samples across inflater chunks and checks the next residual' do
      width = 32_768
      first = "\x00" + ("\x00\x01" * (width / 2))
      paeth = "\x04" + ("\0" * width)
      rows = described_class.const_get(:Png).const_get(:PngIndexedRows)
      expect_any_instance_of(rows).to receive(:paeth).once.and_call_original

      expect(valid_image?(indexed_png(width, 3, first + paeth + paeth.chop + "\x01"))).to be(false)
    end

    it 'reconstructs zero Paeth residuals until the left and upper-left bytes agree again' do
      first = [0, 1, 1, 1, 0, 1, 1]
      paeth = [4, 0, 255, 0, 0, 0, 0]
      up = [2, 255, 1, 1, 1, 255, 255]
      rows = (first + paeth + up).pack('C*')
      expect(valid_image?(indexed_png(6, 3, rows))).to be(true)
      rows.setbyte(13, 1)
      expect(valid_image?(indexed_png(6, 3, rows))).to be(false)
    end

    it 'repeats the left sample after a nonzero residual on the first Paeth row' do
      rows = [4, 0, 1, 0, 0, 2, 0, 0, 255, 255].pack('C*')
      expect(valid_image?(indexed_png(4, 2, rows))).to be(true)
      rows.setbyte(4, 1)
      expect(valid_image?(indexed_png(4, 2, rows))).to be(false)
    end

    it 'preserves packed padding across a Paeth zero pair without scanning for a longer run' do
      validator = described_class.const_get(:Png).const_get(:PngIndexedRows)
      expect_any_instance_of(validator).not_to receive(:consume_zero_run)

      rows = [0, 0x01, 0x1f, 4, 0, 0, 2, 0, 0].pack('C*')
      expect(valid_image?(indexed_png(3, 3, rows, depth: 4))).to be(true)
      rows.setbyte(-1, 1)
      expect(valid_image?(indexed_png(3, 3, rows, depth: 4))).to be(false)
    end

    it 'resets Paeth predictors and stores zero runs at the start of each Adam7 pass' do
      rows = [4, 1, 4, 1, 4, 0, 4, 1].pack('C*')
      expect(valid_image?(indexed_png(1, 4, rows, interlace: 1))).to be(true)
      rows.setbyte(-1, 255)
      expect(valid_image?(indexed_png(1, 4, rows, interlace: 1))).to be(false)
    end

    it 'retains isolated Average zeros for Up without searching for runs at every inflater split' do
      validator = described_class.const_get(:Png).const_get(:PngIndexedRows)
      average = [3] + ([1, 0, 0] * 6)
      [1, 2].product([255, 1]).each do |count, residual|
        rows = ((average * count) + [2] + ([255, 0, 0] * 5) + [residual, 0, 0]).pack('C*')
        (1...rows.bytesize).each do |split|
          indexed = validator.new([[19, count + 1, 18]], 8, 2)
          expect(indexed).not_to receive(:zero_run_end)
          valid = indexed.valid_chunk?(rows.byteslice(0, split)) && indexed.valid_chunk?(rows.byteslice(split..))
          expect(valid).to eq(residual == 255)
        end
      end
    end

    it 'rejects an invalid Average index immediately after an isolated zero' do
      rows = [3] + ([1, 0, 0] * 5) + [2]
      expect(valid_image?(indexed_png(16, 1, rows.pack('C*')))).to be(false)
    end

    it 'batches Average zeros across inflater chunks on first and subsequent rows' do
      width = 32_768
      average = "\x03" + ("\0" * width)
      rows = described_class.const_get(:Png).const_get(:PngIndexedRows)
      expect_any_instance_of(rows).not_to receive(:predictor)

      expect(valid_image?(indexed_png(width, 2, average * 2))).to be(true)
    end

    it 'resumes Average batching after nonzero residuals and upper neighbors' do
      first = [3, 0, 0, 1, 0, 0, 0, 0]
      second = [3, 0, 0, 0, 0, 1, 0, 0]
      up = [2, 0, 0, 1, 0, 255, 0, 0]
      rows = (first + second + up).pack('C*')
      expect(valid_image?(indexed_png(7, 3, rows))).to be(true)
      rows.setbyte(-3, 1)
      expect(valid_image?(indexed_png(7, 3, rows))).to be(false)
    end

    {
      'left' => [3, 0, 0x10, 0, 0],
      'upper' => [0, 0, 0, 0x10, 0, 3, 0, 0, 0, 0]
    }.each do |neighbor, bytes|
      it "rejects an invalid packed index predicted from a nonzero #{neighbor} byte with zero residual" do
        expect(valid_image?(indexed_png(8, bytes.size / 5, bytes.pack('C*'), depth: 4))).to be(false)
      end
    end

    it 'retains Average padding after a zero run for the next Up row' do
      rows = [3, 0, 0, 0x1f, 2, 0, 0, 0].pack('C*')
      expect(valid_image?(indexed_png(5, 2, rows, depth: 4))).to be(true)
      rows.setbyte(-1, 1)
      expect(valid_image?(indexed_png(5, 2, rows, depth: 4))).to be(false)
    end

    it 'resets Average neighbors at Adam7 pass boundaries' do
      rows = [3, 0x10, 3, 0x10, 3, 0, 2, 0x1f].pack('C*')
      expect(valid_image?(indexed_png(1, 4, rows, depth: 4, interlace: 1))).to be(true)
      rows.setbyte(-1, 0x20)
      expect(valid_image?(indexed_png(1, 4, rows, depth: 4, interlace: 1))).to be(false)
    end

    it 'starts each Adam7 pass with zero predictors and retains its first Up row' do
      rows = [2, 1, 2, 1, 2, 1, 2, 255].pack('C*')
      expect(valid_image?(indexed_png(1, 4, rows, interlace: 1))).to be(true)
      rows.setbyte(5, 0)
      expect(valid_image?(indexed_png(1, 4, rows, interlace: 1))).to be(false)
    end
  end

  describe 'PNG filter boundaries' do
    [1, 2].each do |width|
      stride = width + 1
      height = 10_000

      it "checks filters around an inflater chunk boundary with stride #{stride}" do
        rows = (0..4).map { |filter| [filter].pack('C') + "\n\xff".b.byteslice(0, width) }
        scanlines = rows.join * (height / rows.size)
        inflater = Zlib::Inflate.new
        boundary = nil
        inflater.inflate(Zlib.deflate(scanlines)) { |chunk| boundary ||= chunk.bytesize }
        expect(boundary).to be < scanlines.bytesize
        first_row = (boundary + stride - 1) / stride
        expect(valid_image?(grayscale_png(width, height, scanlines))).to be(true)

        [first_row - 1, first_row].each do |row_index|
          invalid = scanlines.dup
          invalid.setbyte(row_index * stride, 5)
          expect(valid_image?(grayscale_png(width, height, invalid))).to be(false)
        end
      ensure
        inflater&.close
      end
    end

    it 'checks filter offsets at the start of each nonempty Adam7 pass' do
      passes = [[2, 1], [2, 1], [2, 2], [3, 1], [2, 3], [4, 2]]
      scanlines = passes.map { |stride, rows| ("\x04".b + ("\xff".b * (stride - 1))) * rows }.join
      expect(valid_image?(grayscale_png(3, 5, scanlines, interlace: 1))).to be(true)

      pass_start = 0
      passes.each do |stride, rows|
        invalid = scanlines.dup
        invalid.setbyte(pass_start, 255)
        expect(valid_image?(grayscale_png(3, 5, invalid, interlace: 1))).to be(false)
        pass_start += stride * rows
      end
    end
  end

  [0, 32_767, nil].each do |invalid_position|
    behavior = invalid_position ? "rejects an invalid index at #{invalid_position}" : 'accepts an Up-filtered row'
    it "#{behavior} when the unfiltered row spans inflater chunks" do
      width = 32_768
      samples = "\x01".b * width
      samples.setbyte(invalid_position, 2) if invalid_position
      ihdr = [width, 2, 8, 3, 0, 0, 0].pack('NNCCCCC')
      idat = png_chunk('IDAT', Zlib.deflate("\x00".b + samples + "\x02".b + ("\xff".b * width)))
      body = png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + png_chunk('PLTE', "\0" * 6) + idat + png.byteslice(-12, 12)
      expect(valid_image?(body)).to eq(invalid_position.nil?)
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

  {
    'grayscale with a two-byte tRNS' => [0, 1, 2, true],
    'grayscale with a one-byte tRNS' => [0, 1, 1, false],
    'truecolor with a six-byte tRNS' => [2, 3, 6, true],
    'truecolor with a seven-byte tRNS' => [2, 3, 7, false],
    'grayscale with alpha and tRNS' => [4, 2, 2, false],
    'truecolor with alpha and tRNS' => [6, 4, 6, false]
  }.each do |description, (color, channels, size, valid)|
    it "#{valid ? 'accepts' : 'rejects'} #{description}" do
      ihdr = png_chunk('IHDR', [1, 1, 8, color, 0, 0, 0].pack('NNCCCCC'))
      idat = png_chunk('IDAT', Zlib.deflate("\0" * (channels + 1)))
      body = png.byteslice(0, 8) + ihdr + png_chunk('tRNS', "\0" * size) + idat + png.byteslice(-12, 12)
      expect(valid_image?(body)).to eq(valid)
    end
  end

  it 'rejects truecolor tRNS before an optional PLTE chunk' do
    ihdr = png_chunk('IHDR', [1, 1, 8, 2, 0, 0, 0].pack('NNCCCCC'))
    transparency = png_chunk('tRNS', "\0" * 6)
    palette = png_chunk('PLTE', "\0" * 3)
    idat = png_chunk('IDAT', Zlib.deflate("\0" * 4))
    body = png.byteslice(0, 8) + ihdr + transparency + palette + idat + png.byteslice(-12, 12)
    expect(valid_image?(body)).to be(false)
  end

  describe 'PNG backgrounds and histograms' do
    let(:palette) { png_chunk('PLTE', "\0" * 6) }
    let(:background) { png_chunk('bKGD', "\x01") }
    let(:histogram) { png_chunk('hIST', [0, 1].pack('n*')) }
    let(:idat) { png_chunk('IDAT', Zlib.deflate("\0\x01")) }

    def valid_chunks?(chunks, color: 3)
      ihdr = png_chunk('IHDR', [1, 1, 8, color, 0, 0, 0].pack('NNCCCCC'))
      valid_image?(png.byteslice(0, 8) + ihdr + chunks + png.byteslice(-12, 12))
    end

    it 'accepts the last palette index and one histogram entry per color in either order' do
      expect(valid_chunks?(palette + background + histogram + idat)).to be(true)
      expect(valid_chunks?(palette + histogram + background + idat)).to be(true)
    end

    %i[background histogram].each do |name|
      it "requires a single #{name} after PLTE and before IDAT when present" do
        chunk = public_send(name)
        expect(valid_chunks?(chunk + idat)).to be(false)
        expect(valid_chunks?(chunk + palette + idat)).to be(false)
        expect(valid_chunks?(palette + chunk + chunk + idat)).to be(false)
        expect(valid_chunks?(palette + idat + chunk)).to be(false)
      end

      it "checks the #{name} CRC" do
        chunk = public_send(name).dup
        chunk.setbyte(-1, chunk.getbyte(-1) ^ 1)
        expect(valid_chunks?(palette + chunk + idat)).to be(false)
      end
    end

    it 'rejects malformed background and histogram sizes' do
      expect(valid_chunks?(palette + png_chunk('bKGD', '') + idat)).to be(false)
      expect(valid_chunks?(palette + png_chunk('bKGD', "\0\0") + idat)).to be(false)
      expect(valid_chunks?(palette + png_chunk('hIST', "\0" * 6) + idat)).to be(false)
    end

    it 'allows truecolor backgrounds without a palette but requires one before a histogram' do
      rgb = png_chunk('bKGD', "\0" * 6)
      pixels = png_chunk('IDAT', Zlib.deflate("\0" * 4))
      expect(valid_chunks?(rgb + pixels, color: 2)).to be(true)
      expect(valid_chunks?(rgb + palette + pixels, color: 2)).to be(false)
      expect(valid_chunks?(histogram + pixels, color: 2)).to be(false)
      expect(valid_chunks?(palette + histogram + pixels, color: 2)).to be(true)
    end
  end

  def valid_with_prefix?(format, bytes, size)
    file = StringIO.new(bytes)
    described_class.const_get(format).valid?(file, file.read(size), bytes.bytesize)
  end

  def valid_image?(bytes)
    described_class.valid?(StringIO.new(bytes), bytes.bytesize)
  end

  def grayscale_png(width, height, scanlines, interlace: 0)
    ihdr = [width, height, 8, 0, 0, 0, interlace].pack('NNCCCCC')
    idat = png_chunk('IDAT', Zlib.deflate(scanlines))
    png.byteslice(0, 8) + png_chunk('IHDR', ihdr) + idat + png.byteslice(-12, 12)
  end

  def png_chunk(type, data)
    chunk = type + data
    [data.bytesize].pack('N') + chunk + [Zlib.crc32(chunk)].pack('N')
  end
end
