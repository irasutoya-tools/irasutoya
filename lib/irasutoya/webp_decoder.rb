# frozen_string_literal: true

require 'ffi'

module Irasutoya
  module WebPDecoder
    extend FFI::Library

    ffi_lib %w[libwebp.so.7 libwebp.7.dylib libwebp-7.dll libwebp.dll webp]
    attach_function :decode_rgba_into, :WebPDecodeRGBAInto,
                    %i[buffer_in size_t pointer size_t int], :pointer, blocking: true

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
