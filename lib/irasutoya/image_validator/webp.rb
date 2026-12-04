# frozen_string_literal: true

require_relative 'native_decoder'

module Irasutoya
  module ImageValidator
    module Webp # rubocop:disable Metrics/ModuleLength
      MAX_WEBP_ANIMATION_PIXELS = 40 * 1024 * 1024
      MAX_WEBP_CANVAS_PIXELS = 0xffff_ffff
      DECODER = NativeDecoder.new('irasutoya/webp_decoder')
      private_constant :DECODER, :MAX_WEBP_ANIMATION_PIXELS, :MAX_WEBP_CANVAS_PIXELS

      class << self # rubocop:disable Metrics/ClassLength
        def matches?(header)
          header.match?(/\ARIFF....WEBPVP8[ LX]/mn)
        end

        def valid?(file, header, bytes)
          return false unless header.byteslice(4, 4) == [bytes - 8].pack('V')

          file.seek(12)
          return webp_extended_valid?(file, bytes) if header.end_with?('VP8X')

          standalone = validate_webp_standalone(file, bytes)
          return standalone unless standalone.nil?

          file.seek(12)
          webp_chunks_valid?(file, bytes)
        end

        private

        def validate_webp_standalone(file, bytes)
          chunk = read_webp_chunk(file, bytes)
          return false unless chunk

          type, length, payload_end = chunk
          return unless payload_end + (length % 2) == bytes

          dimensions = webp_standalone_dimensions(file, type, length)
          return false unless dimensions

          file.rewind
          webp_decode_valid?(dimensions[0], dimensions[1]) { file.read(bytes).to_s }
        end

        def webp_standalone_dimensions(file, type, length)
          return webp_vp8_dimensions(file.read([length, 10].min).to_s, length) if type == 'VP8 '

          webp_vp8l_dimensions(file.read([length, 5].min).to_s, length)
        end

        def webp_extended_valid?(file, bytes)
          chunk = read_webp_chunk(file, bytes)
          return false unless chunk && chunk[1] == 10

          extended = file.read(10).to_s
          canvas = webp_dimensions(extended, 4)
          animated = extended.getbyte(0).to_i.anybits?(2)
          pixel_limit = animated ? MAX_NATIVE_DECODE_PIXELS : MAX_WEBP_CANVAS_PIXELS
          return false if canvas[0] * canvas[1] > pixel_limit

          return webp_animation_valid?(file, bytes, canvas) if animated

          webp_chunks_valid?(file, bytes, dimensions: canvas)
        end

        def webp_chunks_valid?(file, end_offset, dimensions: nil)
          has_image = false
          while file.pos < end_offset
            image = webp_chunk_result(file, end_offset, dimensions)
            return false if image == false || (has_image && image == true)

            has_image ||= image == true
          end
          has_image
        end

        def webp_chunk_result(file, end_offset, dimensions)
          chunk = read_webp_chunk(file, end_offset)
          return false unless chunk

          type, length, payload_end = chunk
          return webp_alpha_frame_valid?(file, length, end_offset, dimensions) if type == 'ALPH'

          image = webp_image_chunk?(file, type, length, dimensions)
          file.seek(payload_end + (length % 2))
          image
        end

        def webp_alpha_frame_valid?(file, length, end_offset, dimensions)
          return false if length <= 1

          alpha = file.read(length).to_s
          file.seek(length % 2, IO::SEEK_CUR)
          frame = read_webp_reconstruction_chunk(file, end_offset)
          return false unless frame && frame[0] == 'VP8 '

          _, frame_length, frame_end = frame
          valid = webp_vp8_valid?(file, frame_length, alpha: alpha, dimensions: dimensions)
          file.seek(frame_end + (frame_length % 2))
          valid
        end

        def read_webp_reconstruction_chunk(file, end_offset)
          while (chunk = read_webp_chunk(file, end_offset))
            type, length, payload_end = chunk
            return chunk if ['VP8X', 'ICCP', 'ANIM', 'ANMF', 'ALPH', 'VP8 ', 'VP8L'].include?(type)

            file.seek(payload_end + (length % 2))
          end
          nil
        end

        def webp_image_chunk?(file, type, length, dimensions)
          case type
          when 'VP8 ' then webp_vp8_valid?(file, length, dimensions: dimensions)
          when 'VP8L' then webp_vp8l_valid?(file, length, dimensions)
          when 'VP8X', 'ANIM', 'ANMF' then false
          end
        end

        def webp_vp8_valid?(file, length, alpha: nil, dimensions: nil)
          payload = file.read(length).to_s
          image_dimensions = webp_vp8_dimensions(payload, length)
          return false unless image_dimensions && (!dimensions || dimensions == image_dimensions)

          width, height = image_dimensions
          chunks = webp_chunk('VP8 ', payload)
          chunks = webp_alpha_chunks(width, height, alpha) + chunks if alpha
          webp_image_data_valid?(chunks, width, height)
        end

        def webp_vp8_dimensions(payload, length)
          return if length <= 10 || payload.byteslice(3, 3) != "\x9d\x01\x2a".b
          return unless webp_vp8_frame_tag_valid?(payload.unpack1('V').to_i, length - 10)

          [payload.unpack1('v', offset: 6).to_i & 0x3fff, payload.unpack1('v', offset: 8).to_i & 0x3fff]
        end

        def webp_vp8_frame_tag_valid?(frame_tag, payload_size)
          return false unless (frame_tag & 0x11) == 0x10 && ((frame_tag >> 1) & 7) <= 3

          ((frame_tag & 0xffffff) >> 5).between?(1, payload_size - 1)
        end

        def webp_vp8l_valid?(file, length, dimensions)
          payload = file.read(length).to_s
          image_dimensions = webp_vp8l_dimensions(payload, length)
          return false unless image_dimensions && (!dimensions || dimensions == image_dimensions)

          width, height = image_dimensions
          webp_image_data_valid?(webp_chunk('VP8L', payload), width, height)
        end

        def webp_vp8l_dimensions(payload, length)
          return if length <= 5

          signature, flags = payload.unpack('CV')
          return unless signature == 0x2f && flags.is_a?(Integer) && (flags >> 29).zero?

          [(flags & 0x3fff) + 1, ((flags >> 14) & 0x3fff) + 1]
        end

        def webp_alpha_chunks(width, height, alpha)
          canvas = [width - 1, height - 1].map { |dimension| [dimension].pack('V').byteslice(0, 3) }.join
          webp_chunk('VP8X', "\x10\0\0\0#{canvas}") + webp_chunk('ALPH', alpha)
        end

        def webp_chunk(type, payload)
          length = payload.bytesize
          "#{type}#{[length].pack('V')}#{payload}#{"\0" if length.odd?}"
        end

        def webp_image_data_valid?(chunks, width, height)
          webp_decode_valid?(width, height) { "RIFF#{[4 + chunks.bytesize].pack('V')}WEBP#{chunks}" }
        end

        def webp_decode_valid?(width, height)
          return false unless (width * height).between?(1, MAX_NATIVE_DECODE_PIXELS)

          return true unless DECODER.available?

          WebPDecoder.valid?(yield, width, height)
        end

        def read_webp_chunk(file, end_offset)
          return if end_offset - file.pos < 8

          header = file.read(8).to_s
          type = header.byteslice(0, 4)
          length = header.unpack1('@4V')
          return unless type && length.is_a?(Integer)

          payload_end = file.pos + length
          return if payload_end + (length % 2) > end_offset

          [type, length, payload_end]
        end

        def webp_animation_valid?(file, end_offset, canvas)
          has_control = false
          remaining_pixels = MAX_WEBP_ANIMATION_PIXELS
          while file.pos < end_offset
            result = webp_animation_chunk(file, end_offset, canvas, has_control, remaining_pixels)
            return false unless result
            return false if has_control && result == :control

            has_control ||= result == :control
            remaining_pixels -= result if result.is_a?(Integer)
          end
          remaining_pixels < MAX_WEBP_ANIMATION_PIXELS
        end

        def webp_animation_chunk(file, end_offset, canvas, has_control, remaining_pixels)
          chunk = read_webp_chunk(file, end_offset)
          return unless chunk

          _, length, payload_end = chunk
          result = webp_animation_chunk_type(file, chunk, canvas, has_control, remaining_pixels)
          file.seek(payload_end + (length % 2))
          result
        end

        def webp_animation_chunk_type(file, chunk, canvas, has_control, remaining_pixels)
          type, length, payload_end = chunk
          return :control if type == 'ANIM' && length == 6
          return webp_frame_pixels(file, length, payload_end, canvas, remaining_pixels) if type == 'ANMF' && has_control
          return if ['ANIM', 'ANMF', 'VP8X', 'ALPH', 'VP8 ', 'VP8L'].include?(type)

          :metadata
        end

        def webp_frame_pixels(file, length, payload_end, canvas, remaining_pixels)
          return if length <= 16

          frame = file.read(16).to_s
          x = webp_uint24(frame, 0) * 2
          y = webp_uint24(frame, 3) * 2
          width, height = webp_dimensions(frame, 6)
          return if x + width > canvas[0] || y + height > canvas[1]

          pixels = width * height
          return if pixels > remaining_pixels

          pixels if webp_chunks_valid?(file, payload_end, dimensions: [width, height])
        end

        def webp_dimensions(data, offset)
          [webp_uint24(data, offset) + 1, webp_uint24(data, offset + 3) + 1]
        end

        def webp_uint24(data, offset)
          data.byteslice(offset, 3).to_s.ljust(4, "\0").unpack1('V').to_i
        end
      end
    end
    private_constant :Webp
  end
end
