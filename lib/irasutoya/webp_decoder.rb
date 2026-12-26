# frozen_string_literal: true

require_relative 'decoder_library'

module Irasutoya
  module WebPDecoder
    extend FFI::Library

    DecoderLibrary.bind(
      self,
      names: %w[libwebp.so.7 libwebp.7.dylib webp],
      windows_names: %w[libwebp-7.dll libwebp.dll webp.dll],
      exports: {
        decode_rgba_into: [:WebPDecodeRGBAInto, %i[buffer_in size_t pointer size_t int], :pointer]
      }
    )

    def self.valid?(data, width, height)
      stride = width * 4
      size = stride * height
      decoded = false
      FFI::MemoryPointer.new(:uint8, size, false) do |output|
        decoded = !decode_rgba_into(data, data.bytesize, output, size, stride).null?
      end
      decoded
    end

    private_class_method :decode_rgba_into
  end
  private_constant :WebPDecoder
end
