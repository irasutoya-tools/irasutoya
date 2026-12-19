# frozen_string_literal: true

require_relative 'animation_budget'
require_relative 'decode_limits'
require_relative 'native_decoder'
require_relative 'webp_chunk_reader'

module Irasutoya
  module ImageValidator
    module Webp # rubocop:disable Metrics/ModuleLength
      MAX_WEBP_CANVAS_PIXELS = 0xffff_ffff
      DECODER = NativeDecoder.new('irasutoya/webp_decoder')
      private_constant :DECODER, :MAX_WEBP_CANVAS_PIXELS

      class << self # rubocop:disable Metrics/ClassLength
        def matches?(header)
          header.match?(/\ARIFF....WEBPVP8[ LX]/mn)
        end

        def valid?(io, header, bytes)
          return false unless header.byteslice(4, 4) == [bytes - 8].pack('V')

          io.seek(12)
          file = WebpChunkReader.new(io, bytes)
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

          dimensions = webp_frame_dimensions(file, type, length)
          return false unless dimensions

          file.rewind
          webp_decode_valid?(dimensions[0], dimensions[1]) { file.read(bytes).to_s }
        end

        def webp_frame_dimensions(file, type, length)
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
            image = webp_chunk_result(file, end_offset, dimensions, has_image: has_image)
            return false if image == false

            has_image ||= image == true
          end
          has_image
        end

        def webp_chunk_result(file, end_offset, dimensions, has_image:)
          chunk = read_webp_chunk(file, end_offset)
          return false unless chunk

          type, length, payload_end = chunk
          return false if has_image && ['ALPH', 'VP8 ', 'VP8L'].include?(type)

          return webp_alpha_frame_valid?(file, length, end_offset, dimensions) if type == 'ALPH'

          return webp_frame_valid?(file, chunk, dimensions) if ['VP8 ', 'VP8L'].include?(type)

          file.seek(payload_end + (length % 2))
          false if %w[VP8X ANIM ANMF].include?(type)
        end

        def webp_alpha_frame_valid?(file, length, end_offset, dimensions)
          alpha_offset = file.pos
          return false unless dimensions && webp_alpha_payload_valid?(file, length, dimensions)

          file.seek(alpha_offset + length + (length % 2))
          frame = read_webp_reconstruction_chunk(file, end_offset)
          return false unless frame && frame[0] == 'VP8 '

          webp_frame_valid?(file, frame, dimensions) do
            file.seek(alpha_offset)
            file.read(length).to_s
          end
        end

        def webp_alpha_payload_valid?(file, length, dimensions)
          return false if length <= 1

          header = file.read(1).getbyte(0)
          return false unless header

          case header & 0x03
          when 0 then length - 1 >= dimensions[0] * dimensions[1]
          when 1 then true
          else false
          end
        end

        def read_webp_reconstruction_chunk(file, end_offset)
          while (chunk = read_webp_chunk(file, end_offset))
            type, length, payload_end = chunk
            return chunk if ['VP8X', 'ICCP', 'ANIM', 'ANMF', 'ALPH', 'VP8 ', 'VP8L'].include?(type)

            file.seek(payload_end + (length % 2))
          end
          nil
        end

        def webp_frame_valid?(file, chunk, dimensions, &alpha)
          type, length, payload_end = chunk
          payload_offset = file.pos
          image_dimensions = webp_frame_dimensions(file, type, length)
          return false unless image_dimensions && (!dimensions || dimensions == image_dimensions)

          valid = webp_decode_valid?(image_dimensions[0], image_dimensions[1]) do
            file.seek(payload_offset)
            webp_frame_data(file.read(length).to_s, type, image_dimensions, &alpha)
          end
          file.seek(payload_end + (length % 2))
          valid
        end

        def webp_frame_data(payload, type, dimensions)
          # @type var chunks: Array[[String, String]]
          chunks = []
          if block_given?
            chunks << ['VP8X', webp_alpha_header(dimensions)]
            chunks << ['ALPH', yield]
          end
          chunks << [type, payload]
          webp_riff(chunks)
        end

        def webp_riff(chunks)
          size = 4 + chunks.sum { |_, data| 8 + data.bytesize + (data.bytesize % 2) }
          buffer = String.new(capacity: size + 8, encoding: Encoding::BINARY)
          buffer << 'RIFF' << [size].pack('V') << 'WEBP'
          chunks.each { |name, data| append_webp_chunk(buffer, name, data) }
          buffer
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

        def webp_vp8l_dimensions(payload, length)
          return if length <= 5

          signature, flags = payload.unpack('CV')
          return unless signature == 0x2f && flags.is_a?(Integer) && (flags >> 29).zero?

          [(flags & 0x3fff) + 1, ((flags >> 14) & 0x3fff) + 1]
        end

        def webp_alpha_header(dimensions)
          canvas = dimensions.map { |dimension| [dimension - 1].pack('V').byteslice(0, 3) }.join
          "\x10\0\0\0#{canvas}"
        end

        def append_webp_chunk(buffer, type, payload)
          buffer << type << [payload.bytesize].pack('V') << payload
          buffer << "\0" if payload.bytesize.odd?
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
          return if length.odd? && !file.zero_byte_at?(payload_end)

          [type, length, payload_end]
        end

        def webp_animation_valid?(file, end_offset, canvas)
          has_control = false
          budget = AnimationBudget.new
          while file.pos < end_offset
            result = webp_animation_chunk(file, end_offset, canvas, has_control, budget)
            return false unless result
            return false if has_control && result == :control

            has_control ||= result == :control
          end
          budget.any_frames?
        end

        def webp_animation_chunk(file, end_offset, canvas, has_control, budget)
          chunk = read_webp_chunk(file, end_offset)
          return unless chunk

          _, length, payload_end = chunk
          result = webp_animation_chunk_type(file, chunk, canvas, has_control, budget)
          file.seek(payload_end + (length % 2))
          result
        end

        def webp_animation_chunk_type(file, chunk, canvas, has_control, budget)
          type, length, payload_end = chunk
          return :control if type == 'ANIM' && length == 6
          return webp_animation_frame(file, length, payload_end, canvas, budget) if type == 'ANMF' && has_control
          return if ['ANIM', 'ANMF', 'VP8X', 'ALPH', 'VP8 ', 'VP8L'].include?(type)

          :metadata
        end

        def webp_animation_frame(file, length, payload_end, canvas, budget)
          return if length <= 16

          frame = file.read(16).to_s
          x = webp_uint24(frame, 0) * 2
          y = webp_uint24(frame, 3) * 2
          width, height = webp_dimensions(frame, 6)
          return if x + width > canvas[0] || y + height > canvas[1]

          valid = budget.accept_frame?(width * height) do
            webp_chunks_valid?(file, payload_end, dimensions: [width, height])
          end
          :frame if valid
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
