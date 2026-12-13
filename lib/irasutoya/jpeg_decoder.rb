# frozen_string_literal: true

require 'ffi'

module Irasutoya
  module JPEGDecoder
    extend FFI::Library

    DECODE_SCALE_DENOMINATOR = 8
    RGB = 0
    CMYK = 11
    CMYK_COLORSPACES = [3, 4].freeze
    STOP_ON_WARNING = 8192
    LIMIT_SCANS = 32_768

    # @type var exports: WindowsDecoderLibrary::exports
    exports = {
      init_decompress: [:tjInitDecompress, [], :pointer],
      read_header: [:tjDecompressHeader3, %i[pointer buffer_in ulong pointer pointer pointer pointer], :int],
      decompress: [:tjDecompress2, %i[pointer buffer_in ulong pointer int int int int int], :int],
      destroy: [:tjDestroy, [:pointer], :int]
    }
    if Gem.win_platform?
      require_relative 'windows_decoder_library'
      WindowsDecoderLibrary.bind(self, %w[turbojpeg.dll libturbojpeg.dll], exports)
    else
      ffi_lib %w[libturbojpeg.so.0 libturbojpeg.0.dylib turbojpeg]
      exports.each do |method, (symbol, arguments, result)|
        attach_function method, symbol, arguments, result, blocking: true
      end
    end

    def self.valid?(data, scalable:)
      decoder = init_decompress
      return false if decoder.null?

      header = image_header(decoder, data)
      return false unless header

      width, height, colorspace = header
      # TurboJPEG reads the full scan data even when producing scaled output.
      width = scaled_dimension(width) if scalable
      height = scaled_dimension(height) if scalable
      decode_pixels(decoder, data, width, height, colorspace)
    ensure
      destroy(decoder) if decoder && !decoder.null?
    end

    def self.image_header(decoder, data)
      # @type var header: [Integer, Integer, Integer]?
      header = nil
      FFI::MemoryPointer.new(:int, 4, false) do |fields|
        width = fields[0]
        height = fields[1]
        colorspace = fields[3]
        next unless read_header(decoder, data, data.bytesize, width, height, fields[2], colorspace).zero?

        header = [width.read_int, height.read_int, colorspace.read_int]
      end
      header
    end

    def self.decode_pixels(decoder, data, width, height, colorspace)
      return false unless width.positive? && height.positive?

      format = CMYK_COLORSPACES.include?(colorspace) ? CMYK : RGB
      size = width * height * (format == CMYK ? 4 : 3)
      decoded = false
      FFI::MemoryPointer.new(:uint8, size, false) do |output|
        decoded = decompress(decoder, data, data.bytesize, output, width, 0, height, format,
                             STOP_ON_WARNING | LIMIT_SCANS).zero?
      end
      decoded
    end

    def self.scaled_dimension(dimension)
      (dimension + DECODE_SCALE_DENOMINATOR - 1) / DECODE_SCALE_DENOMINATOR
    end

    private_class_method :scaled_dimension
    private_class_method :init_decompress, :read_header, :decompress, :destroy, :image_header, :decode_pixels
  end
  private_constant :JPEGDecoder
end
