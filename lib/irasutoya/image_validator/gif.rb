# frozen_string_literal: true

module Irasutoya
  module ImageValidator
    module Gif
      MAX_FRAMES = 1024
      MAX_TOTAL_FRAME_PIXELS = 40 * 1024 * 1024
      private_constant :MAX_FRAMES, :MAX_TOTAL_FRAME_PIXELS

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

        # rubocop:disable-next Metrics/CyclomaticComplexity, Metrics/MethodLength
        def gif_blocks_valid?(file, screen_width, screen_height, global_entries)
          frames = 0
          remaining_pixels = MAX_TOTAL_FRAME_PIXELS
          loop do
            case file.getbyte
            when 0x21 then return false unless gif_extension_valid?(file)
            when 0x2c
              return false if frames >= MAX_FRAMES

              pixels = gif_image_pixels(file, screen_width, screen_height, global_entries, remaining_pixels)
              return false unless pixels

              frames += 1
              remaining_pixels -= pixels
            when 0x3b then return frames.positive? && file.eof?
            else return false
            end
          end
        end

        def gif_extension_valid?(file)
          case file.getbyte
          when 0xf9 then gif_graphic_control_valid?(file)
          when 0xff then gif_fixed_header_valid?(file, 11) && gif_sub_blocks_valid?(file)
          when 0x01 then gif_fixed_header_valid?(file, 12) && gif_sub_blocks_valid?(file)
          when nil then false
          else gif_sub_blocks_valid?(file)
          end
        end

        def gif_graphic_control_valid?(file)
          gif_fixed_header_valid?(file, 4) && (file.getbyte&.zero? || false)
        end

        def gif_fixed_header_valid?(file, size)
          file.getbyte == size && file.read(size).to_s.bytesize == size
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

          validator = GifLzwValidator.new(code_size, pixel_count, palette_entries)
          gif_sub_blocks_valid?(file) { |block| return false unless validator.consume_block?(block) } &&
            validator.complete?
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
        def initialize(minimum_width, pixel_count, palette_entries)
          @minimum_width = minimum_width
          @remaining_pixels = pixel_count
          @palette_entries = palette_entries
          @clear_code = 1 << minimum_width
          @end_code = @clear_code + 1
          @lengths = Array.new(@end_code + 1, 1)
          @pending_bits = 0
          @pending_count = 0
          @ended = false
          reset_dictionary
        end

        def consume_block?(block)
          return true if @ended

          block.each_byte do |byte|
            @pending_bits |= byte << @pending_count
            @pending_count += 8
            return false unless consume_pending_codes?
            break if @ended
          end
          true
        end

        def complete?
          @ended && @remaining_pixels.zero?
        end

        private

        def consume_pending_codes?
          while (code = read_code)
            case code
            when @end_code
              @ended = true
              return true
            when @clear_code then reset_dictionary
            else return false unless consume_code?(code)
            end
          end
          true
        end

        def reset_dictionary
          @width = @minimum_width + 1
          @next_code = @end_code + 1
          @previous_length = 0
        end

        def read_code
          return if @pending_count < @width

          code = @pending_bits & ((1 << @width) - 1)
          @pending_bits >>= @width
          @pending_count -= @width
          code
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
