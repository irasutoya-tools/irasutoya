# frozen_string_literal: true

require_relative 'native_decoder'

module Irasutoya
  module ImageValidator
    module Jpeg
      # Skip ordinary bytes, stuffed bytes, and restart markers before matching a scan boundary.
      SCAN_MARKER = /\A(?:[^\xff]++|\xff++[\x00\xd0-\xd7])*+\K\xff++(?=[^\x00\xff\xd0-\xd7]|\z)/n
      RESTART_MARKERS = /\A(?:\xff++[\xd0-\xd7])*\z/n
      DECODER = NativeDecoder.new('irasutoya/jpeg_decoder')
      private_constant :DECODER, :SCAN_MARKER, :RESTART_MARKERS

      class << self
        def matches?(header)
          header.start_with?("\xff\xd8\xff".b)
        end

        def valid?(file)
          file.seek(2)
          frame = read_jpeg_frame(file)
          return false unless frame && jpeg_scans_valid?(file)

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

        def read_jpeg_frame(file)
          while (marker = read_jpeg_marker(file))
            return if marker == 0xda

            segment = read_jpeg_segment(file, marker)
            return unless segment
            return jpeg_frame_valid?(segment) ? [marker, segment.getbyte(0).to_i] : nil if jpeg_frame_marker?(marker)
          end
          nil
        end

        def jpeg_scans_valid?(file)
          # @type var marker: Integer?
          marker = read_jpeg_marker(file)
          has_scan = false
          while marker && marker != 0xd9
            segment = read_jpeg_segment(file, marker)
            return false unless segment

            has_scan = true if marker == 0xda
            marker = jpeg_segment_following_marker(file, marker, segment)
          end
          has_scan && marker == 0xd9 && file.eof?
        end

        def jpeg_segment_following_marker(file, marker, segment)
          return nil if jpeg_frame_marker?(marker) && !jpeg_frame_valid?(segment)
          return read_jpeg_marker(file) unless marker == 0xda

          read_jpeg_scan(file) if jpeg_scan_header_valid?(segment)
        end

        def read_jpeg_marker(file)
          jpeg_marker_code(file) if file.getbyte == 0xff
        end

        def jpeg_marker_code(file)
          # @type var marker: Integer?
          marker = file.getbyte
          marker = file.getbyte while marker == 0xff
          marker
        end

        def read_jpeg_segment(file, marker)
          return ''.b if marker == 0x01 # TEM is a standalone marker.
          return unless (0xc0..0xcf).cover?(marker) || (0xda..0xfe).cover?(marker)

          length = file.read(2).to_s.unpack1('n')
          return unless length.is_a?(Integer) && length >= 2

          segment = file.read(length - 2).to_s
          segment if segment.bytesize == length - 2
        end

        def jpeg_frame_marker?(marker)
          (0xc0..0xcf).cover?(marker) && ![0xc4, 0xc8, 0xcc].include?(marker)
        end

        def jpeg_frame_valid?(segment)
          return false if segment.bytesize < 6

          components = segment.getbyte(5).to_i
          height = segment.unpack1('@1n').to_i
          width = segment.unpack1('@3n').to_i

          (width * height).between?(1, MAX_NATIVE_DECODE_PIXELS) &&
            components.positive? && segment.bytesize == 6 + (3 * components)
        end

        def jpeg_scan_header_valid?(segment)
          components = segment.getbyte(0)
          !!(components&.positive? && segment.bytesize == 4 + (2 * components))
        end

        def read_jpeg_scan(file) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/MethodLength
          has_data = false
          while (chunk = file.read(16 * 1024))
            match = SCAN_MARKER.match(chunk)
            has_data ||= !RESTART_MARKERS.match?(match ? match.pre_match : chunk)
            next unless match

            # Resume just after the first prefix byte so fill bytes can extend past this chunk.
            file.seek(match.begin(0).to_i + 1 - chunk.bytesize, IO::SEEK_CUR)
            case (marker = jpeg_marker_code(file))
            when 0 then has_data = true
            when 0xd0..0xd7 then next
            else return has_data ? marker : nil
            end
          end
          nil
        end
      end
    end
    private_constant :Jpeg
  end
end
