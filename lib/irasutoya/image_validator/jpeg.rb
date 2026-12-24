# frozen_string_literal: true

require_relative 'decode_limits'
require_relative 'native_decoder'
require_relative 'lossless_scan'

module Irasutoya
  module ImageValidator
    module Jpeg
      # Skip ordinary bytes, stuffed bytes, and restart markers before matching a scan boundary.
      SCAN_MARKER = /\G(?:[^\xff]++|\xff++[\x00\xd0-\xd7])*+\K\xff++(?=[^\x00\xff\xd0-\xd7]|\z)/n
      RESTART_MARKERS = /\A(?:\xff++[\xd0-\xd7])*\z/n
      NON_FRAME_MARKERS = [0xc4, 0xc8, 0xcc].freeze
      DECODER = NativeDecoder.new('irasutoya/jpeg_decoder')
      private_constant :DECODER, :NON_FRAME_MARKERS, :SCAN_MARKER, :RESTART_MARKERS

      class ScanBuffer
        attr_accessor :offset, :restart_interval
        attr_reader :tables

        def initialize(file)
          @file = file
          @restart_interval = 0
          @tables = Array.new(4) { ''.b }
          @ac_table = ''.b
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
          return marker unless marker == 0xff

          while (chunk = scan_chunk)
            code_offset = chunk.byteindex(/[^\xff]/n, @offset)
            @offset = code_offset || chunk.bytesize
            return getbyte if code_offset
          end
          nil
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

        def read_huffman_table(remaining)
          table = huffman_table(getbyte)
          return unless table && append_bytes?(table.clear, 16)

          symbols = table.sum
          return unless symbols.between?(1, 256) && symbols <= remaining - 17

          17 + symbols if append_bytes?(table, symbols)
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

        def huffman_table(selector)
          return @tables[selector] if selector && selector < 4

          @ac_table if (0x10..0x13).cover?(selector)
        end

        def append_bytes?(table, length)
          length.times do
            byte = getbyte
            return false unless byte

            table << byte
          end
          true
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

        attr_reader :lossless_frame

        def initialize
          @component_ids = []
          @first_marker = nil
          @first_precision = nil
          @scan_seen = false
        end

        def complete?
          @scan_seen && (!@lossless_frame || @component_ids.empty?)
        end

        def decodable?
          @first_precision == 8 && [0xc0, 0xc1, 0xc2, 0xc9, 0xca].include?(@first_marker)
        end

        def scalable?
          [0xc0, 0xc1, 0xc2].include?(@first_marker)
        end

        def accept_frame?(marker, segment)
          return false unless @component_ids.empty? || complete?
          return false unless jpeg_frame_valid?(marker, segment)

          ids = frame_component_ids(marker, segment)
          return false unless ids

          @lossless_frame = lossless_segment(marker, segment)
          @component_ids = ids
          @scan_seen = false
          @first_marker ||= marker
          @first_precision ||= segment.getbyte(0).to_i
          true
        end

        def accept_scan?(segment)
          components = segment.getbyte(0).to_i
          return false unless components.positive? && segment.bytesize == 4 + (2 * components)

          selectors = components.times.map { |index| segment.getbyte(1 + (2 * index)) }
          return false unless selectors.intersection(@component_ids).size == components

          @component_ids -= selectors if @lossless_frame
          @scan_seen = true
        end

        private

        def lossless_segment(marker, segment)
          segment if LOSSLESS_MARKERS.include?(marker)
        end

        def frame_component_ids(marker, segment)
          ids = (6...segment.bytesize).step(3).map do |offset|
            return nil if segment.getbyte(offset + 2).to_i > 3 && !LOSSLESS_MARKERS.include?(marker)

            segment.getbyte(offset).to_i
          end
          ids unless LOSSLESS_MARKERS.include?(marker) && ids != ids.uniq
        end

        def jpeg_frame_valid?(marker, segment)
          return false if segment.bytesize < 6 || [0xcb, 0xcf].include?(marker) # Arithmetic lossless coding

          precision, height, width, components = segment.unpack('CnnC') # : [Integer, Integer, Integer, Integer]
          jpeg_precision_valid?(marker, precision) && (width * height).between?(1, MAX_NATIVE_DECODE_PIXELS) &&
            components.positive? && segment.bytesize == 6 + (3 * components)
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
          state.complete? && marker == 0xd9 && buffer.eof?
        end

        def jpeg_segment_following_marker(buffer, state, marker, segment)
          return nil if jpeg_frame_marker?(marker) && !state.accept_frame?(marker, segment)
          return buffer.read_marker unless marker == 0xda

          return unless state.accept_scan?(segment)

          frame = state.lossless_frame
          frame ? LosslessScan.new(buffer, frame).read(segment) : read_jpeg_scan(buffer)
        end

        def read_jpeg_segment(buffer, marker)
          return '' if marker == 0x01 # TEM is a standalone marker.

          length = buffer.segment_length(marker)
          return unless length

          return buffer.read_quantization_tables(length - 2) if marker == 0xdb
          return read_huffman_tables(buffer, length - 2) if marker == 0xc4
          return read_restart_interval(buffer) if marker == 0xdd

          buffer.read(length - 2, capture: marker == 0xda || jpeg_frame_marker?(marker))
        end

        def read_huffman_tables(buffer, remaining)
          while remaining >= 17
            size = buffer.read_huffman_table(remaining)
            return unless size

            remaining -= size
            return '' if remaining.zero?
          end
        end

        def read_restart_interval(buffer)
          interval = buffer.read(2)
          return unless interval

          buffer.restart_interval = interval.unpack1('n').to_i
          ''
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
