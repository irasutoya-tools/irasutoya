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

          expect(valid_image?(animated_webp(image))).to be(true)
        end
      end
    end
  end

  def valid_image?(bytes)
    described_class.valid?(StringIO.new(bytes), bytes.bytesize)
  end

  def animated_webp(image)
    frame = "\0" * 16 + image.byteslice(12..)
    chunks = webp_chunk('VP8X', "\x02" + "\0" * 9) + webp_chunk('ANIM', "\0" * 6)
    webp_chunk('RIFF', 'WEBP' + chunks + webp_chunk('ANMF', frame) * 2)
  end

  def webp_chunk(type, payload)
    type + [payload.bytesize].pack('V') + payload
  end
end
