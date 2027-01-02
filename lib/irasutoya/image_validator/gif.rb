# frozen_string_literal: true

require_relative 'animation_budget'
require_relative 'decode_limits'

module Irasutoya
  module ImageValidator
    module Gif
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

          buffer = BlockBuffer.new(file)
          global_entries = gif_global_color_table_entries(buffer, screen)
          return false unless global_entries

          gif_blocks_valid?(buffer, width.to_i, height.to_i, global_entries)
        end

        private

        def gif_global_color_table_entries(file, screen)
          entries = gif_color_table_entries(file, screen.getbyte(4).to_i)
          background_index = screen.getbyte(5).to_i
          entries if entries && (entries.zero? || background_index < entries)
        end

        def gif_blocks_valid?(file, width, height, global_entries)
          budget = AnimationBudget.new
          loop do
            case next_gif_block(file, global_entries)
            when 0x2c then return false unless gif_image_valid?(file, width, height, global_entries, budget)
            when 0x3b then return budget.any_frames? && file.eof?
            else return false
            end
          end
        end

        def next_gif_block(file, global_entries)
          pending_control = false
          while (marker = file.block_marker) == 0x21
            next_control = control_after_extension(file, file.getbyte, pending_control, global_entries)
            return if next_control.nil?

            pending_control = next_control
          end
          marker unless pending_control && marker == 0x3b
        end

        def control_after_extension(file, label, pending_control, global_entries)
          case label
          when 0xf9 then read_graphic_control(file, pending_control)
          when 0xff then pending_control if gif_application_valid?(file)
          when 0x01 then false if gif_plain_text_valid?(file, global_entries)
          else pending_control if file.sub_blocks_valid?
          end
        end

        def read_graphic_control(file, pending_control)
          return if pending_control

          true if gif_fixed_header_valid?(file, 4) && file.getbyte&.zero?
        end

        def gif_application_valid?(file)
          gif_fixed_header_valid?(file, 11) && file.sub_blocks_valid?
        end

        def gif_plain_text_valid?(file, global_entries)
          file.plain_text_header_valid?(global_entries) && file.sub_blocks_valid?
        end

        def gif_fixed_header_valid?(file, size)
          file.getbyte == size && file.skip?(size)
        end

        def gif_image_valid?(file, screen_width, screen_height, global_entries, budget)
          descriptor = file.read(9).to_s
          flags = descriptor.getbyte(8)
          return false unless flags

          pixel_count = gif_frame_pixel_count(descriptor, screen_width, screen_height)
          budget.accept_frame?(pixel_count) do
            local_entries = gif_color_table_entries(file, flags)
            next false unless local_entries

            gif_image_data_valid?(file, pixel_count, local_entries.nonzero? || global_entries)
          end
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
          file.sub_blocks_valid?(validator) && validator.complete?
        end

        def gif_color_table_entries(file, flags)
          return 0 if flags.nobits?(0x80)

          entries = 2 << (flags & 7)
          size = 3 * entries
          entries if file.read(size).to_s.bytesize == size
        end
      end

      class BlockBuffer
        def initialize(file)
          @file = file
          @buffer = ''.b
          @offset = 0
        end

        def getbyte
          return unless skip?(1)

          @buffer.getbyte(@offset - 1)
        end

        def read(size)
          return unless skip?(size)

          @buffer.byteslice(@offset - size, size)
        end

        def plain_text_header_valid?(global_entries)
          return false unless getbyte == 12 && skip?(12)

          global_entries.zero? || (@buffer.getbyte(@offset - 2).to_i < global_entries &&
                                   @buffer.getbyte(@offset - 1).to_i < global_entries)
        end

        def sub_blocks_valid?(validator = nil)
          while (size = getbyte)
            return true if size.zero?
            return false unless skip?(size)

            return false if validator && !validator.consume_block?(@buffer, @offset - size, @offset)
          end
          false
        end

        def block_marker
          return getbyte unless @buffer.getbyte(@offset + 1) == 0xfe

          run = /\G(?:\x21\xfe(?:\x00|\x01.\x00))+/mn.match(@buffer, @offset)
          @offset = run&.end(0) || @offset
          getbyte
        end

        def eof?
          @offset == @buffer.bytesize && @file.eof?
        end

        def skip?(size)
          while @offset + size > @buffer.bytesize
            chunk = @file.read(16 * 1024)
            return false if chunk.nil? || chunk.empty?

            @buffer = @buffer.byteslice(@offset..).to_s << chunk
            @offset = 0
          end
          @offset += size
          true
        end
      end
      private_constant :BlockBuffer

      class PairBatches
        PAIRS = 64
        CODES = PAIRS * 2

        def initialize(width, clear_code, palette_entries)
          @width = width
          @clear_code = clear_code
          @mask = (1 << width) - 1
          @literal_limit = [clear_code, palette_entries].min
          @patterns = {}
        end

        def count(buffer, offset, limit, shift, pixels)
          bits = buffer.unpack1('V', offset: offset).to_i << shift
          return 0 unless bits & @mask == @clear_code && (bits >> (2 * @width)) & @mask == @clear_code

          literal = (bits >> @width) & @mask
          return 0 if literal >= @literal_limit

          batch = @patterns[(shift << 8) | literal] ||= pattern(literal, shift)
          matching_batches(buffer, offset, limit, batch, pixels)
        end

        private

        # Each batch ends with a literal and the same pending low zero bits of the next clear.
        def pattern(literal, shift)
          pair = (@clear_code | (literal << @width)).to_s(2).rjust(2 * @width, '0').reverse
          [(pair * (PAIRS + 1))[shift, @width * CODES]].pack('b*')
        end

        def matching_batches(buffer, offset, limit, batch, pixels)
          size = batch.bytesize
          count = 0
          while offset + size <= limit && pixels >= PAIRS && buffer.byteslice(offset, size) == batch
            count += 1
            offset += size
            pixels -= PAIRS
          end
          count
        end
      end
      private_constant :PairBatches

      class GifLzwValidator
        # A clear code is zero bits followed by a single high bit, read least significant bit first.
        # After 64 clears the same number of zero bits is pending at every byte alignment.
        CLEAR_BATCHES = (3..9).to_h do |width|
          bits = "#{'0' * (width - 1)}1" * 65
          [width, Array.new(width) { |shift| [bits[shift, width * 64]].pack('b*').freeze }.freeze]
        end.freeze

        def initialize(minimum_width, pixel_count, palette_entries)
          @minimum_width = minimum_width
          @remaining_pixels = pixel_count
          @palette_entries = palette_entries
          @clear_code = 1 << minimum_width
          @end_code = @clear_code + 1
          @first_code = @end_code + 1
          @lengths = Array.new(@first_code, 1)
          @pending_bits = @pending_count = 0
          @ended = false
          reset_dictionary
        end

        def consume_block?(buffer, offset, limit)
          while offset < limit && !@ended
            offset = skip_batches(buffer, offset, limit) if @next_code == @first_code
            return true if offset == limit

            return false unless (byte = buffer.getbyte(offset))

            @pending_bits |= byte << @pending_count
            @pending_count += 8
            return false unless consume_pending_codes?

            offset += 1
          end
          true
        end

        def complete?
          @ended && @remaining_pixels.zero?
        end

        private

        def skip_batches(buffer, offset, limit)
          return offset unless @pending_bits.zero?

          offset = skip_clear_batches(buffer, offset, limit) if @previous_length.zero?
          size = @width * (PairBatches::CODES / 8)
          return offset if limit - offset < size || @remaining_pixels < PairBatches::PAIRS

          batches = @pair_batches ||= PairBatches.new(@width, @clear_code, @palette_entries)
          count = batches.count(buffer, offset, limit, @pending_count, @remaining_pixels)
          @previous_length = 1 if count.positive?
          @remaining_pixels -= count * PairBatches::PAIRS
          offset + (count * size)
        end

        def skip_clear_batches(buffer, offset, limit)
          return offset if limit - offset < @width * 8

          batch = CLEAR_BATCHES.fetch(@width).fetch(@pending_count)
          size = batch.bytesize
          first_byte = batch.getbyte(0)
          while offset + size <= limit && buffer.getbyte(offset) == first_byte
            break unless buffer.byteslice(offset, size) == batch

            offset += size
          end
          offset
        end

        def consume_pending_codes?
          while (code = read_code)
            case code
            when @end_code
              @ended = true
              return true
            when @clear_code then reset_dictionary unless @previous_length.zero?
            else return false unless consume_code?(code)
            end
          end
          true
        end

        def reset_dictionary
          @width = @minimum_width + 1
          @next_code = @first_code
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
