# frozen_string_literal: true

require_relative 'decode_limits'
require_relative 'native_decoder'

module Irasutoya
  module ImageValidator
    module Jpeg
      # Skip ordinary bytes, stuffed bytes, and restart markers before matching a scan boundary.
      SCAN_MARKER = /\G(?:[^\xff]++|\xff++[\x00\xd0-\xd7])*+\K\xff++(?=[^\x00\xff\xd0-\xd7]|\z)/n
      RESTART_MARKERS = /\A(?:\xff++[\xd0-\xd7])*\z/n
      NON_FRAME_MARKERS = [0xc4, 0xc8, 0xcc].freeze
      CAPTURE_MARKERS = [0xda, 0xdd].freeze
      DECODER = NativeDecoder.new('irasutoya/jpeg_decoder')
      private_constant :CAPTURE_MARKERS, :DECODER, :NON_FRAME_MARKERS, :SCAN_MARKER, :RESTART_MARKERS

      class ScanBuffer
        attr_accessor :offset

        def initialize(file)
          @file = file
          @chunk = ''.b
          @offset = 0
        end

        def scan_chunk
          return @chunk unless exhausted?

          @offset = 0
          @chunk = @file.read(16 * 1024).to_s
          @chunk unless @chunk.empty?
        end

        def getbyte
          return unless scan_chunk

          byte = @chunk.getbyte(@offset)
          @offset += 1
          byte
        end

        def read_marker
          marker_code if getbyte == 0xff
        end

        def marker_code
          marker = getbyte
          marker = code_after_fill if marker == 0xff
          # Group complete TEM markers in this chunk, leaving split prefixes for the next read.
          @offset = @chunk.byteindex(/\G(?:\xff++\x01)*+\K/n, @offset) || @offset if marker == 0x01
          marker
        end

        def segment_length(marker)
          return unless segment_marker?(marker)

          high = getbyte
          low = getbyte
          return unless high && low

          length = (high << 8) | low
          return if marker == 0xdd && length != 4 # DRI contains exactly one two-byte interval.

          length if length >= 2
        end

        def read(length, capture: true)
          payload = ''.b if capture
          while length.positive?
            chunk = scan_chunk
            return unless chunk

            size = [length, chunk.bytesize - @offset].min.to_i
            payload << chunk.byteslice(@offset, size).to_s if payload
            @offset += size
            length -= size
          end
          payload || ''
        end

        def read_huffman_counts
          remaining = 16
          symbols = 0
          while (chunk = scan_chunk)
            size = [remaining, chunk.bytesize - @offset].min.to_i
            symbols += sum_bytes(@offset, @offset + size)
            @offset += size
            remaining -= size
            return symbols if remaining.zero?
          end
        end

        def read_quantization_tables(remaining)
          return if remaining.zero?

          while remaining.positive?
            size = quantization_table_size(getbyte)
            return unless size

            remaining -= 1 + size
            return if remaining.negative?
            return unless read(size, capture: false)
          end
          ''
        end

        def eof?
          exhausted? && @file.eof?
        end

        private

        def code_after_fill
          while (chunk = scan_chunk)
            code_offset = chunk.byteindex(/[^\xff]/n, @offset)
            @offset = code_offset || chunk.bytesize
            return getbyte if code_offset
          end
          nil
        end

        def sum_bytes(index, limit)
          sum = 0
          while index < limit
            sum += @chunk.getbyte(index).to_i
            index += 1
          end
          sum
        end

        def segment_marker?(marker)
          (0xc0..0xcf).cover?(marker) || (0xda..0xfe).cover?(marker)
        end

        def quantization_table_size(header)
          return 64 if (0x00..0x03).cover?(header)

          128 if (0x10..0x13).cover?(header)
        end

        def exhausted?
          @offset == @chunk.bytesize
        end
      end
      private_constant :ScanBuffer

      class FrameState
        LOSSLESS_MARKERS = [0xc3, 0xc7, 0xcb, 0xcf].freeze

        attr_writer :restart_interval

        def initialize
          @horizontal_sampling = {}
          @restart_interval = 0
          @lossless_width = nil
          @first_marker = nil
          @first_precision = nil
          @scan_seen = false
        end

        def scan_seen?
          @scan_seen
        end

        def decodable?
          @first_precision == 8 && [0xc0, 0xc1, 0xc2, 0xc9, 0xca].include?(@first_marker)
        end

        def scalable?
          [0xc0, 0xc1, 0xc2].include?(@first_marker)
        end

        def accept_frame?(marker, segment)
          return false unless @horizontal_sampling.empty? || @scan_seen

          width = valid_frame_width(marker, segment)
          return false unless width

          sampling = frame_sampling(marker, segment)
          return false unless sampling

          @horizontal_sampling = sampling
          @lossless_width = LOSSLESS_MARKERS.include?(marker) ? width : nil
          @scan_seen = false
          record_first_frame(marker, segment)
          true
        end

        def accept_scan?(segment)
          components = segment.getbyte(0).to_i
          return false unless components.positive? && segment.bytesize == 4 + (2 * components)

          selectors = scan_selectors(segment, components)
          return false unless selectors.intersection(@horizontal_sampling.keys).size == components
          return false unless restart_aligned?(selectors)

          @scan_seen = true
        end

        private

        def record_first_frame(marker, segment)
          return if @first_marker

          @first_marker = marker
          @first_precision = segment.getbyte(0).to_i
        end

        def scan_selectors(segment, components)
          components.times.map { |index| segment.getbyte(1 + (2 * index)).to_i }
        end

        def restart_aligned?(selectors)
          width = @lossless_width
          return true unless width && @restart_interval.positive?

          maximum = @horizontal_sampling.values.max.to_i
          factor = selectors.one? ? @horizontal_sampling.fetch(selectors.fetch(0)) : 1
          return false if maximum.zero? || factor.zero?

          mcus_per_row = ((width * factor) + maximum - 1) / maximum
          (@restart_interval % mcus_per_row).zero?
        end

        def frame_sampling(marker, segment)
          (6...segment.bytesize).step(3).to_h do |offset|
            break if segment.getbyte(offset + 2).to_i > 3 && !LOSSLESS_MARKERS.include?(marker)

            [segment.getbyte(offset).to_i, segment.getbyte(offset + 1).to_i >> 4]
          end
        end

        def valid_frame_width(marker, segment)
          return if segment.bytesize < 6

          precision, height, width, components = segment.unpack('CnnC') # : [Integer, Integer, Integer, Integer]
          return unless jpeg_precision_valid?(marker, precision)
          return unless (width * height).between?(1, MAX_NATIVE_DECODE_PIXELS)

          width if components.positive? && segment.bytesize == 6 + (3 * components)
        end

        def jpeg_precision_valid?(marker, precision)
          return precision == 8 if marker == 0xc0
          return precision.between?(2, 16) if LOSSLESS_MARKERS.include?(marker)

          [8, 12].include?(precision)
        end
      end
      private_constant :FrameState

      class << self
        def matches?(header)
          header.start_with?("\xff\xd8\xff".b)
        end

        def valid?(file)
          file.seek(2)
          state = FrameState.new
          return false unless jpeg_structure_valid?(ScanBuffer.new(file), state)
          return true unless state.decodable? && DECODER.available?

          file.rewind
          JPEGDecoder.valid?(file.read.to_s, scalable: state.scalable?)
        end

        private

        def jpeg_structure_valid?(buffer, state)
          # @type var marker: Integer?
          marker = buffer.read_marker
          while marker && marker != 0xd9
            segment = read_jpeg_segment(buffer, marker)
            return false unless segment

            marker = jpeg_segment_following_marker(buffer, state, marker, segment)
          end
          state.scan_seen? && marker == 0xd9 && buffer.eof?
        end

        def jpeg_segment_following_marker(buffer, state, marker, segment)
          state.restart_interval = segment.unpack1('n').to_i if marker == 0xdd
          return nil if jpeg_frame_marker?(marker) && !state.accept_frame?(marker, segment)
          return buffer.read_marker unless marker == 0xda

          read_jpeg_scan(buffer) if state.accept_scan?(segment)
        end

        def read_jpeg_segment(buffer, marker)
          return '' if marker == 0x01 # TEM is a standalone marker.

          length = buffer.segment_length(marker)
          return unless length

          return buffer.read_quantization_tables(length - 2) if marker == 0xdb
          return read_huffman_tables(buffer, length - 2) if marker == 0xc4
          return read_comments(buffer, length - 2) if marker == 0xfe

          buffer.read(length - 2, capture: CAPTURE_MARKERS.include?(marker) || jpeg_frame_marker?(marker))
        end

        def read_comments(buffer, size)
          return buffer.read(size, capture: false) if size.positive?

          # Leave split comments and comments with payloads for the segment parser.
          chunk = buffer.scan_chunk
          buffer.offset = chunk.byteindex(/\G(?:\xff\xfe\x00\x02)*+\K/n, buffer.offset) || buffer.offset if chunk
          ''
        end

        def read_huffman_tables(buffer, remaining)
          while remaining >= 17
            symbols = huffman_symbol_count(buffer)
            return unless symbols && symbols <= remaining - 17
            return unless buffer.read(symbols, capture: false)

            remaining -= 17 + symbols
            return '' if remaining.zero?
          end
        end

        def huffman_symbol_count(buffer)
          selector = buffer.getbyte
          return unless (0x00..0x03).cover?(selector) || (0x10..0x13).cover?(selector)

          symbols = buffer.read_huffman_counts
          symbols if symbols&.between?(1, 256)
        end

        def jpeg_frame_marker?(marker)
          (0xc0..0xcf).cover?(marker) && !NON_FRAME_MARKERS.include?(marker)
        end

        def read_jpeg_scan(buffer) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/MethodLength
          has_data = false
          while (chunk = buffer.scan_chunk)
            match = SCAN_MARKER.match(chunk, buffer.offset)
            boundary = match ? match.begin(0).to_i : chunk.bytesize
            has_data ||= jpeg_scan_data?(chunk, buffer.offset...boundary)
            # Consume the prefix before reading a marker code that may extend past this chunk.
            buffer.offset = match ? boundary + 1 : boundary
            next unless match

            case (marker = buffer.marker_code)
            when 0 then has_data = true
            when 0xd0..0xd7 then next
            else return has_data ? marker : nil
            end
          end
        end

        def jpeg_scan_data?(chunk, range)
          !RESTART_MARKERS.match?(chunk.byteslice(range).to_s)
        end
      end
    end
    private_constant :Jpeg
  end
end
