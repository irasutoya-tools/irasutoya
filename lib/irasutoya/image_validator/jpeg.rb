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

        def accept?(segment)
          offset = 0
          while offset < segment.bytesize
            id = segment.getbyte(offset).to_i
            return false unless id.between?(0, 3) || id.between?(0x10, 0x13)

            symbols = segment.byteslice(offset + 1, 16).to_s.sum
            return false unless symbols.between?(1, 256)

            offset += 17 + symbols
            @defined[id] = true
          end
          offset.positive? && offset == segment.bytesize
        end

        def available?(frame, scan, selector)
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
          segment = read(length)
          segment if segment && @tables.accept?(segment)
        end

        def accept_frame?(marker, segment)
          return false unless jpeg_frame_valid?(segment)

          @frame = marker
          @component_ids = segment.getbyte(5).to_i.times.map { |index| segment.getbyte(6 + (3 * index)).to_i }
          true
        end

        def valid_scan_header?(segment)
          components = segment.getbyte(0).to_i
          return false unless components.positive? && segment.bytesize == 4 + (2 * components)

          components.times.all? { |index| valid_scan_component?(segment, 1 + (2 * index)) }
        end

        def eof?
          exhausted? && @file.eof?
        end

        private

        def valid_scan_component?(segment, offset)
          @component_ids.include?(segment.getbyte(offset)) &&
            @tables.available?(@frame, segment, segment.getbyte(offset + 1).to_i)
        end

        def jpeg_frame_valid?(segment)
          return false if segment.bytesize < 6

          components = segment.getbyte(5).to_i
          height = segment.unpack1('@1n').to_i
          width = segment.unpack1('@3n').to_i

          (width * height).between?(1, MAX_NATIVE_DECODE_PIXELS) &&
            components.positive? && segment.bytesize == 6 + (3 * components)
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

            return buffer.accept_frame?(marker, segment) ? [marker, segment.getbyte(0).to_i] : nil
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
