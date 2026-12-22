# frozen_string_literal: true

require_relative 'decode_limits'
require_relative 'native_decoder'

module Irasutoya
  module ImageValidator
    module Jpeg
      # Skip ordinary bytes, stuffed bytes, and restart markers before matching a scan boundary.
      SCAN_MARKER = /\G(?:[^\xff]++|\xff++[\x00\xd0-\xd7])*+\K\xff++(?=[^\x00\xff\xd0-\xd7]|\z)/n
      RESTART_MARKERS = /\A(?:\xff++[\xd0-\xd7])*\z/n
      DECODER = NativeDecoder.new('irasutoya/jpeg_decoder')
      private_constant :DECODER, :SCAN_MARKER, :RESTART_MARKERS

      class HuffmanTables
        def initialize
          @defined = {}
        end

        def read(buffer, remaining)
          while remaining >= 17
            return unless (header = buffer.read(17))

            symbols = huffman_symbol_count(header)
            return unless symbols && symbols <= remaining - 17
            return unless buffer.read(symbols, capture: false)

            @defined[header.getbyte(0).to_i] = true
            remaining -= 17 + symbols
            return '' if remaining.zero?
          end
          nil
        end

        def available?(frame, scan, components)
          components.times.all? { |index| defined_for?(frame, scan, scan.getbyte(2 + (2 * index)).to_i) }
        end

        private

        def defined_for?(frame, scan, selector)
          dc = @defined.key?(selector >> 4)
          ac = @defined.key?(0x10 | (selector & 0x0f))
          case frame
          when 0xc0, 0xc1, 0xc5 then dc && ac
          when 0xc3, 0xc7 then dc
          when 0xc2, 0xc6
            return ac unless scan.getbyte(-3).to_i.zero?

            scan.getbyte(-1).to_i >= 0x10 || dc # DC refinement uses raw bits.
          else true # Arithmetic coding
          end
        end

        def huffman_symbol_count(header)
          selector, *counts = header.bytes
          return unless (0x00..0x03).cover?(selector) || (0x10..0x13).cover?(selector)

          symbols = counts.sum
          symbols if symbols.between?(1, 256)
        end
      end
      private_constant :HuffmanTables

      class ScanBuffer
        attr_accessor :offset

        def initialize(file)
          @file = file
          @chunk = ''.b
          @offset = 0
          @component_ids = []
          @frame = 0
          @tables = HuffmanTables.new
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

        def read_huffman_tables(length)
          @tables.read(self, length)
        end

        def accept_frame?(marker, segment)
          return false unless jpeg_frame_valid?(marker, segment)

          @frame = marker
          @component_ids = segment.getbyte(5).to_i.times.map { |index| segment.getbyte(6 + (3 * index)).to_i }
          true
        end

        def valid_scan_header?(segment)
          components = segment.getbyte(0).to_i
          return false unless components.positive? && segment.bytesize == 4 + (2 * components)

          selectors = components.times.map { |index| segment.getbyte(1 + (2 * index)) }
          selectors.intersection(@component_ids).size == components && @tables.available?(@frame, segment, components)
        end

        def eof?
          exhausted? && @file.eof?
        end

        private

        def jpeg_frame_valid?(marker, segment)
          return false if segment.bytesize < 6

          precision, height, width, components = segment.unpack('CnnC') # : [Integer, Integer, Integer, Integer]
          jpeg_precision_valid?(marker, precision) && (width * height).between?(1, MAX_NATIVE_DECODE_PIXELS) &&
            components.positive? && segment.bytesize == 6 + (3 * components)
        end

        def jpeg_precision_valid?(marker, precision)
          return precision == 8 if marker == 0xc0
          return precision.between?(2, 16) if [0xc3, 0xc7, 0xcb, 0xcf].include?(marker)

          [8, 12].include?(precision)
        end

        def exhausted?
          @offset == @chunk.bytesize
        end
      end
      private_constant :ScanBuffer

      class << self
        def matches?(header)
          header.start_with?("\xff\xd8\xff".b)
        end

        def valid?(file)
          file.seek(2)
          buffer = ScanBuffer.new(file)
          frame = read_jpeg_frame(buffer)
          return false unless frame && jpeg_scans_valid?(buffer)

          marker, precision = frame
          return true unless precision == 8 && [0xc0, 0xc1, 0xc2, 0xc9, 0xca].include?(marker)

          jpeg_decode_valid?(file, marker)
        end

        private

        def jpeg_decode_valid?(file, marker)
          return true unless DECODER.available?

          file.rewind
          JPEGDecoder.valid?(file.read.to_s, scalable: [0xc0, 0xc1, 0xc2].include?(marker))
        end

        def read_jpeg_frame(buffer)
          while (marker = read_jpeg_marker(buffer))
            return if marker == 0xda

            segment = read_jpeg_segment(buffer, marker)
            return unless segment
            next unless jpeg_frame_marker?(marker)
            return unless buffer.accept_frame?(marker, segment)

            return [marker, segment.getbyte(0).to_i]
          end
        end

        def jpeg_scans_valid?(buffer)
          # @type var marker: Integer?
          marker = read_jpeg_marker(buffer)
          has_scan = false
          while marker && marker != 0xd9
            segment = read_jpeg_segment(buffer, marker)
            return false unless segment

            has_scan = true if marker == 0xda
            marker = jpeg_segment_following_marker(buffer, marker, segment)
          end
          has_scan && marker == 0xd9 && buffer.eof?
        end

        def jpeg_segment_following_marker(buffer, marker, segment)
          return nil if jpeg_frame_marker?(marker) && !buffer.accept_frame?(marker, segment)
          return read_jpeg_marker(buffer) unless marker == 0xda

          read_jpeg_scan(buffer) if buffer.valid_scan_header?(segment)
        end

        def read_jpeg_marker(buffer)
          buffer.marker_code if buffer.getbyte == 0xff
        end

        def read_jpeg_segment(buffer, marker)
          return '' if marker == 0x01 # TEM is a standalone marker.
          return unless (0xc0..0xcf).cover?(marker) || (0xda..0xfe).cover?(marker)

          length = buffer.segment_length(marker)
          return unless length
          return buffer.read_huffman_tables(length - 2) if marker == 0xc4

          buffer.read(length - 2, capture: marker == 0xda || jpeg_frame_marker?(marker))
        end

        def jpeg_frame_marker?(marker)
          (0xc0..0xcf).cover?(marker) && ![0xc4, 0xc8, 0xcc].include?(marker)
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
          nil
        end

        def jpeg_scan_data?(chunk, range)
          !RESTART_MARKERS.match?(chunk.byteslice(range).to_s)
        end
      end
    end
    private_constant :Jpeg
  end
end
