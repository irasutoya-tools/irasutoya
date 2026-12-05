# frozen_string_literal: true

module Irasutoya
  module ImageValidator
    module Gif
      MAX_TOTAL_FRAME_PIXELS = 40 * 1024 * 1024
      private_constant :MAX_TOTAL_FRAME_PIXELS

      class << self
        def matches?(header)
          header.match?(/\AGIF8[79]a/n)
        end

        def valid?(file)
          file.seek(6)
          screen = file.read(7).to_s
          return false unless screen.bytesize == 7

          width, height = screen.unpack('v2')
          return false if width.to_i * height.to_i > MAX_NATIVE_DECODE_PIXELS

          flags = screen.getbyte(4)
          global_entries = gif_color_table_entries(file, flags.to_i)
          return false unless global_entries

          gif_blocks_valid?(file, width.to_i, height.to_i, global_entries)
        end

        private

        def gif_blocks_valid?(file, screen_width, screen_height, global_entries) # rubocop:disable Metrics/MethodLength
          remaining_pixels = MAX_TOTAL_FRAME_PIXELS
          loop do
            case file.getbyte
            when 0x21 then return false unless gif_extension_valid?(file)
            when 0x2c
              pixels = gif_image_pixels(file, screen_width, screen_height, global_entries, remaining_pixels)
              return false unless pixels

              remaining_pixels -= pixels
            when 0x3b then return remaining_pixels < MAX_TOTAL_FRAME_PIXELS && file.eof?
            else return false
            end
          end
        end

        def gif_extension_valid?(file)
          case file.getbyte
          when 0xf9
            return false unless file.getbyte == 4 && file.read(4).to_s.bytesize == 4

            file.getbyte&.zero? || false
          when nil then false
          else gif_sub_blocks_valid?(file)
          end
        end

        def gif_image_pixels(file, screen_width, screen_height, global_entries, remaining_pixels)
          descriptor = file.read(9).to_s
          flags = descriptor.getbyte(8)
          return unless flags

          pixel_count = gif_frame_pixel_count(descriptor, screen_width, screen_height)
          return unless pixel_count.positive? && pixel_count <= remaining_pixels

          local_entries = gif_color_table_entries(file, flags)
          return unless local_entries

          palette_entries = local_entries.nonzero? || global_entries
          pixel_count if gif_image_data_valid?(file, pixel_count, palette_entries)
        end

        def gif_frame_pixel_count(descriptor, screen_width, screen_height)
          left = descriptor.unpack1('v').to_i
          top = descriptor.unpack1('@2v').to_i
          width = descriptor.unpack1('@4v').to_i
          height = descriptor.unpack1('@6v').to_i
          return 0 if left + width > screen_width || top + height > screen_height

          width * height
        end

        def gif_image_data_valid?(file, pixel_count, palette_entries)
          code_size = file.getbyte
          return false unless code_size && (2..8).cover?(code_size)

          data = ''.b
          gif_sub_blocks_valid?(file) { |block| data << block } &&
            GifLzwValidator.new(data, code_size, pixel_count, palette_entries).valid?
        end

        def gif_color_table_entries(file, flags)
          return 0 if flags.nobits?(0x80)

          entries = 2 << (flags & 7)
          size = 3 * entries
          entries if file.read(size).to_s.bytesize == size
        end

        def gif_sub_blocks_valid?(file)
          while (size = file.getbyte)
            return true if size.zero?

            block = file.read(size).to_s
            return false unless block.bytesize == size

            yield block if block_given?
          end
          false
        end
      end

      class GifLzwValidator
        def initialize(data, minimum_width, pixel_count, palette_entries)
          @data = data
          @minimum_width = minimum_width
          @remaining_pixels = pixel_count
          @palette_entries = palette_entries
          @clear_code = 1 << minimum_width
          @end_code = @clear_code + 1
          @lengths = Array.new(@end_code + 1, 1)
          @bit_offset = 0
          reset_dictionary
        end

        def valid?
          while (code = read_code)
            return @remaining_pixels.zero? if code == @end_code

            if code == @clear_code
              reset_dictionary
            else
              return false unless consume_code?(code)
            end
          end
          false
        end

        private

        def reset_dictionary
          @width = @minimum_width + 1
          @next_code = @end_code + 1
          @previous_length = 0
        end

        def read_code
          end_offset = @bit_offset + @width
          return if end_offset > @data.bytesize * 8

          byte = @bit_offset >> 3
          shift = @bit_offset & 7
          @bit_offset = end_offset
          (read_bits(byte) >> shift) & ((1 << @width) - 1)
        end

        def read_bits(byte)
          @data.getbyte(byte).to_i | (@data.getbyte(byte + 1).to_i << 8) | (@data.getbyte(byte + 2).to_i << 16)
        end

        def consume_code?(code)
          length = code_length(code)
          return false unless length && length <= @remaining_pixels

          @remaining_pixels -= length
          add_entry if @previous_length.positive? && @next_code < 4096
          @previous_length = length
          true
        end

        # Dictionary entries only combine previously validated pixels.
        def code_length(code)
          return if code < @clear_code && code >= @palette_entries

          return @lengths.fetch(code) if code < @next_code
          return @previous_length + 1 if code == @next_code && @previous_length.positive?

          nil
        end

        def add_entry
          @lengths[@next_code] = @previous_length + 1
          @next_code += 1
          @width += 1 if @width < 12 && @next_code == 1 << @width
        end
      end
      private_constant :GifLzwValidator
    end
    private_constant :Gif
  end
end
