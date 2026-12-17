# frozen_string_literal: true

require 'stringio'

RSpec.describe Irasutoya.const_get(:ImageValidator) do
  { jpeg: %w[Jpeg JPEGDecoder], webp: %w[Webp WebPDecoder] }.each do |format, (validator, decoder_name)|
    context "with the #{format} decoder" do
      let(:image) { File.binread("spec/files/images/pixel.#{format}") }
      let(:path) { "irasutoya/#{format}_decoder" }
      let(:loader) { described_class.const_get(:NativeDecoder).new(path) }

      before { stub_const("#{described_class}::#{validator}::DECODER", loader) }

      it 'shares a failed load across concurrent and later validations' do
        expect(loader).to receive(:require).with(path).once do
          Thread.pass
          raise LoadError
        end

        validations = Array.new(5) { Thread.new { valid_image?(image) } }
        expect(validations.map(&:value)).to all(be(true))
        expect(valid_image?(image)).to be(true)
        expect(valid_image?(image[0...-1])).to be(false)
      end

      it 'runs native validation each time even if the decoder was already required' do
        decoder = double('native decoder')
        stub_const("Irasutoya::#{decoder_name}", decoder)
        expect(loader).to receive(:require).with(path).once.and_return(false)
        expect(decoder).to receive(:valid?).twice.and_return(true, false)

        expect(valid_image?(image)).to be(true)
        expect(valid_image?(image)).to be(false)
      end

      if format == :webp
        it 'attempts one load across both frames of an animation' do
          expect(loader).to receive(:require).with(path).once.and_raise(LoadError)

          expect(valid_image?(animated_webp(image.byteslice(12..)))).to be(true)
        end
      end
    end
  end

  context 'when reconstructing WebP frames' do
    let(:decoder) { double('WebP decoder') }

    before do
      loader = described_class.const_get(:Webp).const_get(:DECODER)
      allow(loader).to receive(:available?).and_return(true)
      stub_const('Irasutoya::WebPDecoder', decoder)
    end

    { 'VP8' => 'pixel.webp', 'odd-length VP8L' => 'pixel-lossless.webp' }.each do |format, filename|
      it "passes the original standalone #{format} bytes for an extended image" do
        original = File.binread("spec/files/images/#{filename}")
        expect(decoder).to receive(:valid?).with(original, 1, 1).and_return(true)

        expect(valid_image?(extended_webp(original.byteslice(12..), 0))).to be(true)
      end
    end

    it 'pads odd alpha and VP8 payloads separately and omits intervening metadata' do
      alpha = webp_chunk('ALPH', "\0xx") + "\0"
      frame = webp_chunk('VP8 ', File.binread('spec/files/images/pixel.webp').byteslice(20..) + "x") + "\0"
      expected = extended_webp(alpha + frame, 0x10)
      expect(decoder).to receive(:valid?).with(expected, 1, 1).twice.and_return(true)

      chunks = alpha + webp_chunk('JUNK', 'skip') + frame
      expect(valid_image?(animated_webp(chunks, flags: 0x10))).to be(true)
    end
  end

  context 'with libwebp available' do
    let(:decoder) { Irasutoya.const_get(:WebPDecoder) }
    let(:alpha_pair) { "ALPH\x02\0\0\0\0\x40" + File.binread('spec/files/images/pixel.webp').byteslice(12..) }

    before do
      require 'irasutoya/webp_decoder'
    rescue LoadError
      skip 'libwebp is unavailable'
    end

    it 'rejects a second large lossless chunk before native decoding' do
      chunk = File.binread('spec/files/images/large-lossless.webp').byteslice(12..)
      expect(decoder).to receive(:valid?).with(anything, 8193, 4096).once.and_call_original

      expect(valid_image?(webp_chunk('RIFF', 'WEBP' + (chunk * 2)))).to be(false)
    end

    it 'rejects a second alpha-paired image in an extended still before native decoding' do
      expect(decoder).to receive(:valid?).with(anything, 1, 1).once.and_call_original

      expect(valid_image?(extended_webp(alpha_pair * 2, 0x10))).to be(false)
    end

    it 'rejects a second lossy chunk within an animation frame before native decoding' do
      chunk = File.binread('spec/files/images/pixel.webp').byteslice(12..)
      expect(decoder).to receive(:valid?).with(anything, 1, 1).once.and_call_original

      expect(valid_image?(animated_webp(chunk * 2))).to be(false)
    end

    it 'decodes the image in each valid animation frame' do
      expect(decoder).to receive(:valid?).with(anything, 1, 1).twice.and_call_original

      expect(valid_image?(animated_webp(alpha_pair, flags: 0x10))).to be(true)
    end
  end

  context 'without the WebP decoder' do
    before do
      loader = described_class.const_get(:Webp).const_get(:DECODER)
      allow(loader).to receive(:available?).and_return(false)
    end

    {
      'VP8' => ['pixel.webp', 0, ''],
      'VP8L' => ['pixel-lossless.webp', 0, ''],
      'VP8 with alpha' => ['pixel.webp', 0x10, "ALPH\x03\0\0\0\0xx\0"]
    }.each do |format, (filename, flags, alpha)|
      [false, true].each do |animated|
        it "uses bounded reads for #{animated ? 'animated' : 'extended'} #{format}" do
          frame = File.binread("spec/files/images/#{filename}").byteslice(12..)
          length = frame.unpack1('@4V')
          payload = frame.byteslice(8, length) + ("\0" * (128 * 1024))
          frame_chunks = alpha + webp_chunk(frame.byteslice(0, 4), payload)
          frame_chunks << "\0" if length.odd?
          image = if animated
                    animated_webp(frame_chunks, flags: flags)
                  else
                    extended_webp(frame_chunks, flags)
                  end
          file = StringIO.new(image)
          reads = []
          allow(file).to receive(:read).and_wrap_original do |read, *args|
            reads << args.first
            read.call(*args)
          end

          expect(described_class.valid?(file, image.bytesize)).to be(true)
          expect(reads.max).to be <= 16 * 1024
          expect(reads.sum).to be < image.bytesize / 2
        end
      end
    end
  end

  def valid_image?(bytes)
    described_class.valid?(StringIO.new(bytes), bytes.bytesize)
  end

  def animated_webp(frame_chunks, flags: 0)
    frame = ("\0" * 16) + frame_chunks
    chunks = webp_chunk('ANIM', "\0" * 6) + (webp_chunk('ANMF', frame) * 2)
    extended_webp(chunks, flags | 2)
  end

  def extended_webp(chunks, flags)
    webp_chunk('RIFF', 'WEBP' + webp_chunk('VP8X', [flags].pack('C') + ("\0" * 9)) + chunks)
  end

  def webp_chunk(type, payload)
    type + [payload.bytesize].pack('V') + payload
  end
end
