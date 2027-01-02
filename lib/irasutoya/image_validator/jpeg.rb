# frozen_string_literal: true

require_relative 'decode_limits'
require_relative 'native_decoder'

module Irasutoya
  module ImageValidator
    module Jpeg
      SCAN_MARKER = /\G(?:[^\xff]++|\xff++\x00)*+\K\xff++/n
      # Skip ordinary bytes, stuffed bytes, and restart markers before matching a scan boundary.
      SCAN_MARKER_WITH_RESTARTS = /\G(?:[^\xff]++|\xff++[\x00\xd0-\xd7])*+\K\xff++(?=[^\x00\xff\xd0-\xd7]|\z)/n
      RESTART_MARKERS = /\A(?:\xff++[\xd0-\xd7])*\z/n
      DECODER = NativeDecoder.new('irasutoya/jpeg_decoder')
      private_constant :DECODER, :SCAN_MARKER, :SCAN_MARKER_WITH_RESTARTS, :RESTART_MARKERS

      class ScanHeader
        attr_reader :component_ids, :table_selectors, :spectral_start, :spectral_end,
                    :approximation_high, :approximation_low

        def self.parse(segment)
          count = segment.getbyte(0).to_i
          new(segment, count) if count.positive? && segment.bytesize == 4 + (2 * count)
        end

        def initialize(segment, count)
          @component_ids = []
          @table_selectors = []
          count.times do |index|
            id, selector = segment.unpack('CC', offset: 1 + (2 * index)) # : [Integer, Integer]
            @component_ids << id
            @table_selectors << selector.divmod(16)
          end
          @spectral_start = segment.getbyte(-3).to_i
          @spectral_end = segment.getbyte(-2).to_i
          @approximation_high, @approximation_low = segment.getbyte(-1).to_i.divmod(16)
        end
      end
      private_constant :ScanHeader

      class FrameMode
        # SOF bits 3 and 2 indicate arithmetic and differential coding.
        # The low two bits select the process, with zero reserved for baseline SOF0.
        def self.frame_marker?(marker)
          marker == 0xc0 || (marker.between?(0xc1, 0xcf) && marker.anybits?(3))
        end

        def initialize(marker)
          @levels = {}
          @baseline = marker == 0xc0
          @arithmetic = marker.anybits?(8)
          @differential = marker.anybits?(4)
          @process = case marker & 3
                     when 2 then :progressive
                     when 3 then :lossless
                     else :sequential
                     end
        end

        attr_reader :process

        def lossless?
          @process == :lossless
        end

        def decodable?
          !@differential && !lossless?
        end

        def scalable?
          decodable? && !@arithmetic
        end

        def valid_precision?(precision)
          return precision == 8 if @baseline
          return precision.between?(2, 16) if lossless?

          [8, 12].include?(precision)
        end

        def valid_selectors?(dc_id, ac_id)
          limit = @baseline ? 1 : 3
          dc_id <= limit && ac_id <= (lossless? ? 0 : limit)
        end

        def required_huffman_tables(scan)
          return :none if @arithmetic
          return :both if @process == :sequential
          return :dc if lossless?
          return :ac unless scan.spectral_start.zero?

          scan.approximation_high.positive? ? :none : :dc # DC refinement uses raw bits.
        end

        def accept_progression?(scan)
          return true unless @process == :progressive

          band = scan.spectral_start..scan.spectral_end
          components = scan.component_ids.map { |id| @levels[id] ||= [] }
          return false unless components.all? { |levels| matches_level?(levels, band, scan.approximation_high) }

          components.each { |levels| levels.fill(scan.approximation_low, band) }
          true
        end

        private

        def matches_level?(levels, band, high)
          high.zero? || band.all? { |index| levels[index] == high }
        end
      end
      private_constant :FrameMode

      class HuffmanTables
        def initialize
          @defined = {}
        end

        def read(buffer, remaining)
          while remaining >= 17
            return unless (selector = buffer.getbyte)

            symbols = read_huffman_table(buffer, selector, remaining - 17)
            return unless symbols

            @defined[selector] = true
            remaining -= 17 + symbols
            return '' if remaining.zero?
          end
        end

        def available?(mode, scan)
          required = mode.required_huffman_tables(scan)
          return true if required == :none

          scan.table_selectors.all? do |dc, ac|
            case required
            when :dc then @defined.key?(dc)
            when :ac then @defined.key?(0x10 | ac)
            else @defined.key?(dc) && @defined.key?(0x10 | ac)
            end
          end
        end

        private

        def read_huffman_table(buffer, selector, available)
          dc = (0x00..0x03).cover?(selector)
          return unless dc || (0x10..0x13).cover?(selector)

          symbols = buffer.read_huffman_counts
          return unless symbols&.between?(1, [available, 256].min)

          valid = dc ? valid_dc_symbols?(buffer, symbols) : buffer.read(symbols, capture: false)
          symbols if valid
        end

        def valid_dc_symbols?(buffer, count)
          count.times { return false unless (0..16).cover?(buffer.getbyte) }
          true
        end
      end
      private_constant :HuffmanTables

      class ScanBuffer
        def initialize(file)
          @file = file
          @chunk = ''.b
          @offset = 0
        end

        def getbyte
          return unless scan_chunk

          byte = @chunk.getbyte(@offset)
          @offset += 1
          byte
        end

        def read_marker
          return unless getbyte == 0xff

          marker = getbyte
          marker = code_after_fill if marker == 0xff
          # Group complete TEM markers in this chunk, leaving split prefixes for the next read.
          @offset = @chunk.byteindex(/\G(?:\xff++\x01)*+\K/n, @offset) || @offset if marker == 0x01
          marker
        end

        def read_scan(restart_interval: 0)
          has_data = false
          while scan_chunk
            has_data = consume_scan_bytes(has_data, restart_interval.positive?)
            next if exhausted?

            marker = read_marker
            next if restart_interval.positive? && (0xd0..0xd7).cover?(marker)
            return [marker, has_data] unless marker&.zero?

            has_data = true
          end
          [nil, has_data]
        end

        def read_uint16
          high = getbyte
          low = getbyte
          (high << 8) | low if high && low
        end

        def read_restart_interval
          return unless read_uint16 == 4

          # Skip an interval only when another complete DRI follows, leaving its interval to read.
          @offset = @chunk.byteindex(/\G(?:..\xff++\xdd\x00\x04(?=..))*+\K/mn, @offset) || @offset
          read_uint16
        end

        def read(length, capture: true)
          payload = ''.b if capture
          while length.positive?
            return unless scan_chunk

            size = [length, @chunk.bytesize - @offset].min.to_i
            payload << @chunk.byteslice(@offset, size).to_s if payload
            @offset += size
            length -= size
          end
          payload || ''
        end

        def read_metadata(size)
          return unless read(size, capture: false)

          # Batch complete APP and COM segments with zero or one payload byte in this chunk.
          if size <= 1 && scan_chunk
            @offset = @chunk.byteindex(/\G(?:\xff++[\xe0-\xef\xfe]\x00(?:\x02|\x03.))*+\K/mn, @offset) || @offset
          end
          ''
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

        def eof?
          exhausted? && @file.eof?
        end

        private

        def consume_scan_bytes(has_data, restarts)
          start = @offset
          @offset = @chunk.byteindex(restarts ? SCAN_MARKER_WITH_RESTARTS : SCAN_MARKER, start) || @chunk.bytesize
          has_data || !RESTART_MARKERS.match?(@chunk.byteslice(start...@offset).to_s)
        end

        def scan_chunk
          return @chunk unless exhausted?

          @offset = 0
          @chunk = @file.read(16 * 1024).to_s
          @chunk unless @chunk.empty?
        end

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
          index.upto(limit - 1) { |position| sum += @chunk.getbyte(position).to_i }
          sum
        end

        def exhausted?
          @offset == @chunk.bytesize
        end
      end
      private_constant :ScanBuffer

      class FrameState
        MAX_INTERLEAVED_BLOCKS = 10

        attr_reader :tables
        attr_accessor :restart_interval

        def initialize
          @restart_interval = 0
          @block_counts = {}
          @mode = nil
          @tables = HuffmanTables.new
          @first_mode = nil
          @first_precision = nil
          @scan_seen = false
        end

        def scan_seen?
          @scan_seen
        end

        def decodable?
          @first_precision == 8 && @first_mode&.decodable? == true
        end

        def scalable?
          @first_mode&.scalable? == true
        end

        def accept_frame?(marker, segment)
          return false unless @block_counts.empty? || @scan_seen

          mode = FrameMode.new(marker)
          return false unless jpeg_frame_valid?(mode, segment)
          return false unless (counts = frame_block_counts(mode, segment))

          @block_counts = counts
          @mode = mode
          @scan_seen = false
          @first_mode ||= mode
          @first_precision ||= segment.getbyte(0).to_i
          true
        end

        def accept_scan?(segment)
          mode = @mode
          scan = ScanHeader.parse(segment)
          return false unless mode && scan && valid_scan_parameters?(mode, scan)
          return false unless scan_components_valid?(mode, scan.component_ids)
          return false unless valid_scan_tables?(mode, scan)
          return false unless mode.accept_progression?(scan)

          @scan_seen = true
        end

        private

        def valid_scan_parameters?(mode, scan)
          case mode.process
          when :sequential
            scan.spectral_start.zero? && scan.spectral_end == 63 &&
              scan.approximation_high.zero? && scan.approximation_low.zero?
          when :progressive
            valid_progressive_band?(scan) && valid_approximation?(scan.approximation_high, scan.approximation_low)
          else
            true
          end
        end

        def valid_progressive_band?(scan)
          return scan.spectral_end.zero? if scan.spectral_start.zero?

          scan.component_ids.size == 1 && scan.spectral_end.between?(scan.spectral_start, 63)
        end

        def valid_approximation?(high, low)
          high <= 13 && low <= 13 && (high.zero? || high == low + 1)
        end

        def scan_components_valid?(mode, ids)
          return @block_counts.key?(ids.first) if ids.size == 1
          return false unless ids.intersection(@block_counts.keys).size == ids.size
          return true if mode.lossless?

          ids.sum { |id| @block_counts.fetch(id) } <= MAX_INTERLEAVED_BLOCKS
        end

        def valid_scan_tables?(mode, scan)
          return false unless @tables.available?(mode, scan)

          scan.table_selectors.all? { |dc, ac| mode.valid_selectors?(dc, ac) }
        end

        def frame_block_counts(mode, segment)
          counts = {} # : Hash[Integer, Integer]
          (6...segment.bytesize).step(3) do |offset|
            id, sampling, table = segment.unpack('CCC', offset: offset) # : [Integer, Integer, Integer]
            horizontal, vertical = sampling.divmod(16)
            return nil unless horizontal.between?(1, 4) && vertical.between?(1, 4)
            return nil if table > 3 && !mode.lossless?

            counts[id] = horizontal * vertical
          end
          counts
        end

        def jpeg_frame_valid?(mode, segment)
          return false if segment.bytesize < 6

          precision, height, width, components = segment.unpack('CnnC') # : [Integer, Integer, Integer, Integer]
          mode.valid_precision?(precision) && (width * height).between?(1, MAX_NATIVE_DECODE_PIXELS) &&
            components.positive? && segment.bytesize == 6 + (3 * components)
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
          marker = jpeg_segment_following_marker(buffer, state, marker) while marker && marker != 0xd9
          state.scan_seen? && marker == 0xd9 && buffer.eof?
        end

        def jpeg_segment_following_marker(buffer, state, marker)
          return marker_after_restart_interval(buffer, state) if marker == 0xdd

          segment = read_jpeg_segment(buffer, state, marker)
          return unless segment
          return nil if FrameMode.frame_marker?(marker) && !state.accept_frame?(marker, segment)
          return buffer.read_marker unless marker == 0xda

          marker_after_scan(buffer, state, segment)
        end

        def marker_after_scan(buffer, state, segment)
          return unless state.accept_scan?(segment)

          next_marker, has_data = buffer.read_scan(restart_interval: state.restart_interval)
          next_marker if has_data
        end

        def marker_after_restart_interval(buffer, state)
          interval = buffer.read_restart_interval
          return unless interval

          state.restart_interval = interval
          buffer.read_marker
        end

        def read_jpeg_segment(buffer, state, marker)
          return '' if marker == 0x01 # TEM is a standalone marker.

          return unless (0xc0..0xcf).cover?(marker) || (0xda..0xfe).cover?(marker)

          length = buffer.read_uint16
          read_jpeg_payload(buffer, state, marker, length - 2) if length && length >= 2
        end

        def read_jpeg_payload(buffer, state, marker, size)
          return read_quantization_tables(buffer, size) if marker == 0xdb
          return state.tables.read(buffer, size) if marker == 0xc4
          return buffer.read_metadata(size) if marker == 0xfe || marker.between?(0xe0, 0xef)

          buffer.read(size, capture: marker == 0xda || FrameMode.frame_marker?(marker))
        end

        def read_quantization_tables(buffer, remaining)
          return if remaining.zero?

          while remaining.positive?
            size = quantization_table_size(buffer.getbyte)
            return unless size

            remaining -= 1 + size
            return if remaining.negative?
            return unless buffer.read(size, capture: false)
          end
          ''
        end

        def quantization_table_size(header)
          return 64 if (0x00..0x03).cover?(header)

          128 if (0x10..0x13).cover?(header)
        end
      end
    end
    private_constant :Jpeg
  end
end
