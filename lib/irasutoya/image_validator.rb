# frozen_string_literal: true

require_relative 'image_validator/png'
require_relative 'image_validator/webp'
require_relative 'image_validator/jpeg'
require_relative 'image_validator/gif'

module Irasutoya
  module ImageValidator
    MAX_NATIVE_DECODE_PIXELS = 40 * 1024 * 1024
    private_constant :MAX_NATIVE_DECODE_PIXELS

    def self.valid?(file, bytes)
      return false if bytes < 16

      file.rewind
      header = file.read(16).to_s
      return Webp.valid?(file, header, bytes) if Webp.matches?(header)
      return Jpeg.valid?(file) if Jpeg.matches?(header)
      return Gif.valid?(file) if Gif.matches?(header)
      return Png.valid?(file, header, bytes) if Png.matches?(header)

      false
    end
  end
  private_constant :ImageValidator
end
