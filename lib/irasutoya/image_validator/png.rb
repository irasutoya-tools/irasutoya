# frozen_string_literal: true

require 'zlib'

module Irasutoya
  module ImageValidator
    module Png # rubocop:disable Metrics/ModuleLength
      MAX_PNG_PIXELS = 40 * 1024 * 1024
      MAX_PNG_SCANLINE_BYTES = 80 * 1024 * 1024
      MAX_PNG_METADATA_BYTES = 80 * 1024 * 1024
      PNG_READ_SIZE = 16 * 1024
      PNG_COLOR_CHUNKS = %w[PLTE tRNS bKGD hIST].freeze
      PNG_SAMPLE_CHUNKS = %w[gAMA sRGB sBIT].freeze
      PNG_FORBIDDEN_TRAILING_CHUNKS = (PNG_COLOR_CHUNKS + PNG_SAMPLE_CHUNKS + ['IDAT']).freeze
      PNG_ANIMATION_CHUNKS = %w[acTL fcTL fdAT].freeze
      PNG_COMPRESSED_METADATA_CHUNKS = %w[zTXt iTXt iCCP].freeze
      PNG_CHANNELS = { 0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4 }.freeze
      PNG_BIT_DEPTHS = {
        0 => [1, 2, 4, 8, 16].freeze, 2 => [8, 16].freeze, 3 => [1, 2, 4, 8].freeze,
        4 => [8, 16].freeze, 6 => [8, 16].freeze
      }.freeze
      # Each Adam7 pass specifies the starting column and row, then the column and row strides.
      # @type var adam7_passes: Array[[Integer, Integer, Integer, Integer]]
      adam7_passes = [
        [0, 0, 8, 8], [4, 0, 8, 8], [0, 4, 4, 8], [2, 0, 4, 4],
        [0, 2, 2, 4], [1, 0, 2, 2], [0, 1, 1, 2]
      ]
      PNG_ADAM7_PASSES = adam7_passes.each(&:freeze).freeze
      # Batch the strides with the most rows per chunk using binary, non-backtracking patterns.
      PNG_FILTER_PATTERNS = (2..16).to_h do |stride|
        [stride, /\A(?:[\x00-\x04].{#{stride - 1}})*+[\x00-\x04]\z/mn]
      end.freeze
      private_constant :MAX_PNG_PIXELS, :MAX_PNG_SCANLINE_BYTES, :PNG_CHANNELS, :PNG_BIT_DEPTHS, :PNG_ADAM7_PASSES
      private_constant :PNG_COLOR_CHUNKS, :PNG_SAMPLE_CHUNKS, :PNG_FORBIDDEN_TRAILING_CHUNKS
      private_constant :PNG_ANIMATION_CHUNKS, :PNG_COMPRESSED_METADATA_CHUNKS
      private_constant :PNG_FILTER_PATTERNS, :MAX_PNG_METADATA_BYTES, :PNG_READ_SIZE

      class << self # rubocop:disable Metrics/ClassLength
        def matches?(header)
          header.start_with?("\x89PNG\r\n\x1a\n".b)
        end

        def valid?(file, header, bytes)
          return false unless header.byteslice(8, 8) == "\x00\x00\x00\x0dIHDR".b

          end_offset = bytes - 12
          file.seek(end_offset)
          return false unless file.read(12) == "\x00\x00\x00\x00IEND\xae\x42\x60\x82".b

          file.seek(16)
          payload = read_png_chunk_payload(file, 13, 'IHDR')
          ihdr = payload && PngHeader.parse(payload)
          return false unless ihdr

          reader = PngChunkReader.new(file, end_offset)
          PngMetadata.open(MAX_PNG_METADATA_BYTES) { |metadata| png_data_chunks_valid?(reader, ihdr, metadata) }
        end

        private

        def png_scanline_layout(ihdr)
          return png_adam7_layout(ihdr.width, ihdr.height, ihdr.bits_per_pixel) if ihdr.interlaced?

          [[png_scanline_stride(ihdr.width, ihdr.bits_per_pixel), ihdr.height, ihdr.width]]
        end

        def png_adam7_layout(width, height, bits_per_pixel)
          PNG_ADAM7_PASSES.filter_map do |x, y, dx, dy|
            columns = (width - x + dx - 1) / dx
            rows = (height - y + dy - 1) / dy
            [png_scanline_stride(columns, bits_per_pixel), rows, columns] if columns.positive? && rows.positive?
          end
        end

        def png_scanline_stride(columns, bits_per_pixel)
          1 + (((columns * bits_per_pixel) + 7) / 8)
        end

        def png_data_chunks_valid?(file, ihdr, metadata)
          first_idat_length, palette_entries = read_png_first_idat(file, ihdr, metadata)
          return false unless first_idat_length && (!ihdr.indexed? || palette_entries)

          passes = png_scanline_layout(ihdr)
          indexed_rows = png_indexed_rows(ihdr, passes, palette_entries)
          size = passes.sum { |stride, rows, _columns| stride * rows }
          return false if size > MAX_PNG_SCANLINE_BYTES

          png_inflate_valid?(file, first_idat_length, size, metadata) do |chunk, total_out|
            total_out <= size && png_scanline_chunk_valid?(chunk, total_out, passes, indexed_rows)
          end
        end

        def png_inflate_valid?(file, first_idat_length, size, metadata)
          inflater = Zlib::Inflate.new
          valid_chunks = read_png_data_chunks?(file, first_idat_length, metadata) do |data|
            next if inflater.finished?

            inflater.inflate(data) { |chunk| return false unless yield(chunk, inflater.total_out) }
          end
          valid_chunks && inflater.finished? && inflater.total_out == size
        rescue Zlib::Error
          false
        ensure
          inflater&.close
        end

        def png_scanline_chunk_valid?(chunk, total_out, passes, indexed_rows)
          png_filters_valid?(chunk, total_out - chunk.bytesize, passes) &&
            (!indexed_rows || indexed_rows.valid_chunk?(chunk))
        end

        def png_indexed_rows(ihdr, passes, palette_entries)
          return unless ihdr.indexed? && palette_entries && palette_entries < ihdr.palette_capacity

          PngIndexedRows.new(passes, ihdr.depth, palette_entries)
        end

        def png_filters_valid?(decoded, offset, passes)
          pass_start = -offset
          passes.all? do |stride, rows, _columns|
            pass_end = pass_start + (stride * rows)
            valid = png_pass_filters_valid?(decoded, pass_start, pass_end, stride)
            pass_start = pass_end
            valid
          end
        end

        def png_pass_filters_valid?(decoded, pass_start, pass_end, stride)
          # Offsets are relative to the current output chunk.
          first_filter = pass_start.negative? ? pass_start % stride : pass_start
          last_byte = [pass_end, decoded.bytesize].min.to_i - 1
          pattern = PNG_FILTER_PATTERNS[stride]
          return png_filter_batch_valid?(decoded, first_filter, last_byte, stride, pattern) if pattern

          first_filter.step(last_byte, stride).all? { |position| decoded.getbyte(position)&.between?(0, 4) }
        end

        def png_filter_batch_valid?(decoded, first_filter, last_byte, stride, pattern)
          return true if first_filter > last_byte

          # End at the last filter byte, even if its row continues in the next chunk.
          length = last_byte - first_filter
          pattern.match?(decoded.byteslice(first_filter, length - (length % stride) + 1).to_s)
        end

        def read_png_first_idat(file, ihdr, metadata)
          chunk_sizes = {} # : Hash[String, Integer]
          until file.at_end?
            chunk = read_png_chunk_header(file)
            return unless chunk

            return [chunk.last, chunk_sizes['PLTE']&.div(3)] if chunk.first == 'IDAT'
            return unless consume_png_pre_idat_chunk?(file, chunk, ihdr, chunk_sizes, metadata)
          end
        end

        def consume_png_pre_idat_chunk?(file, chunk, ihdr, chunk_sizes, metadata)
          type, length = chunk
          return png_sample_chunk_valid?(file, type, length, ihdr) if PNG_SAMPLE_CHUNKS.include?(type)
          return png_ancillary_chunk_valid?(file, length, type, metadata) unless PNG_COLOR_CHUNKS.include?(type)
          return false unless png_color_chunk_valid?(file, type, length, ihdr, chunk_sizes)

          chunk_sizes[type] = length
          true
        end

        def png_sample_chunk_valid?(file, type, length, ihdr)
          case type
          when 'gAMA'
            length == 4 && png_chunk_crc_valid?(file, length, type) { |data| return false if data == "\0" * 4 }
          when 'sRGB'
            length == 1 && png_chunk_crc_valid?(file, length, type) { |data| return false if data.ord > 3 }
          else
            png_significant_bits_valid?(file, length, ihdr)
          end
        end

        def png_significant_bits_valid?(file, length, ihdr)
          channels = ihdr.indexed? ? 3 : PNG_CHANNELS.fetch(ihdr.color)
          return false unless length == channels

          maximum = ihdr.indexed? ? 8 : ihdr.depth
          png_chunk_crc_valid?(file, length, 'sBIT') do |data|
            return false unless data.each_byte.all? { |bits| bits.between?(1, maximum) }
          end
        end

        def png_color_chunk_valid?(file, type, size, ihdr, chunk_sizes)
          out_of_order = type == 'PLTE' ? !chunk_sizes.empty? : chunk_sizes.key?(type)
          return false if out_of_order

          entries = chunk_sizes['PLTE']&.div(3)
          return false unless png_color_size_valid?(type, size, ihdr, entries)
          return png_chunk_crc_valid?(file, size, type) unless type == 'bKGD' && ihdr.indexed?

          png_background_index_valid?(file, entries)
        end

        def png_background_index_valid?(file, entries)
          return false unless entries

          png_chunk_crc_valid?(file, 1, 'bKGD') { |data| return false if data.getbyte(0).to_i >= entries }
        end

        def png_color_size_valid?(type, size, ihdr, entries)
          case type
          when 'PLTE' then png_palette_size_valid?(size, ihdr)
          when 'tRNS' then png_transparency_size_valid?(size, ihdr, entries)
          when 'hIST' then !entries.nil? && size == entries * 2
          when 'bKGD' then size == ihdr.background_size
          else false
          end
        end

        def read_png_data_chunks?(file, first_idat_length, metadata, &)
          pending = ''.b
          valid = read_png_idats?(file, first_idat_length) { |data| batch_png_data(pending, data, &) }
          return false unless valid

          yield pending unless pending.empty?
          png_trailing_chunks_valid?(file, metadata)
        end

        def read_png_idats?(file, length, &)
          loop do
            return false unless png_chunk_crc_valid?(file, length, 'IDAT', &)

            file.skip_empty_idats if length.zero?
            next_length = file.next_idat_length
            return true unless next_length

            length = next_length
          end
        end

        def batch_png_data(pending, data)
          if pending.bytesize + data.bytesize > PNG_READ_SIZE
            yield pending
            pending.clear
          end
          data.bytesize == PNG_READ_SIZE ? yield(data) : pending << data
        end

        def png_trailing_chunks_valid?(file, metadata)
          until file.at_end?
            chunk = read_png_chunk_header(file)
            return false unless chunk

            type, length = chunk
            return false if PNG_FORBIDDEN_TRAILING_CHUNKS.include?(type)
            return false unless png_ancillary_chunk_valid?(file, length, type, metadata)
          end
          true
        end

        def png_palette_size_valid?(size, ihdr)
          return false unless [2, 3, 6].include?(ihdr.color)

          size.between?(3, ihdr.palette_capacity * 3) && (size % 3).zero?
        end

        def png_transparency_size_valid?(size, ihdr, palette_entries)
          case ihdr.color
          when 0 then size == 2
          when 2 then size == 6
          when 3 then !palette_entries.nil? && size <= palette_entries
          else false
          end
        end

        def read_png_chunk_header(file)
          header = file.read_header
          return unless header

          type = header.first
          return unless type.match?(/\A(?:[a-z][A-Za-z]{3}|PLTE|IDAT)\z/n)
          return if PNG_ANIMATION_CHUNKS.include?(type)

          header
        end

        def png_ancillary_chunk_valid?(file, length, type, metadata)
          return png_chunk_crc_valid?(file, length, type) unless PNG_COMPRESSED_METADATA_CHUNKS.include?(type)

          metadata.valid?(type) do |consume|
            png_chunk_crc_valid?(file, length, type) { |buffer| return false unless consume.call(buffer) }
          end
        end

        def png_chunk_crc_valid?(file, length, type)
          crc = Zlib.crc32(type)
          while length.positive?
            size = [length, PNG_READ_SIZE].min
            buffer = block_given? ? file.read(size) : file.read_crc_data(size)
            return false unless buffer

            crc = Zlib.crc32(buffer, crc)
            yield buffer if block_given?
            length -= size
          end
          crc == file.read_uint32
        end

        def read_png_chunk_payload(file, length, type)
          data = file.read(length).to_s
          expected_crc = file.read(4).to_s.unpack1('N')
          data if data.bytesize == length && Zlib.crc32(data, Zlib.crc32(type)) == expected_crc
        end
      end

      class PngHeader
        attr_reader :width, :height, :depth, :color, :palette_capacity

        def self.parse(payload)
          fields = payload.unpack('NNCCCCC') # : [Integer, Integer, Integer, Integer, Integer, Integer, Integer]
          width, height, depth, color, compression, filter, interlace = fields
          return unless (width * height).between?(1, MAX_PNG_PIXELS)
          return unless [compression, filter] == [0, 0] && [0, 1].include?(interlace)
          return unless PNG_BIT_DEPTHS.fetch(color, []).include?(depth)

          new(width, height, depth, color, interlace)
        end

        def initialize(width, height, depth, color, interlace)
          @width = width
          @height = height
          @depth = depth
          @color = color
          @interlace = interlace
          @palette_capacity = indexed? ? 1 << depth : 256
        end

        def indexed?
          color == 3
        end

        def interlaced?
          @interlace == 1
        end

        def background_size
          return 1 if indexed?

          [0, 4].include?(color) ? 2 : 6
        end

        def bits_per_pixel
          depth * PNG_CHANNELS.fetch(color)
        end
      end
      private_constant :PngHeader

      class PngChunkReader
        # Match complete zero-length IDAT chunks, including the CRC of "IDAT".
        EMPTY_IDATS = /\G(?:\x00{4}IDAT\x35\xaf\x06\x1e)++/n

        IDAT_TYPE = 'IDAT'.unpack1('N') # : Integer
        SINGLE_BYTES = Array.new(256) { |byte| byte.chr.freeze }.freeze

        def initialize(file, end_offset)
          @file = file
          @end_offset = end_offset
          @pos = file.pos
          @buffer = ''.b
          @offset = 0
          @header = [''.b, 0]
          @crc_data = ''.b
        end

        # The header and CRC data are borrowed until the next read of the same kind.
        def read_header
          length = peek_chunk_length
          return unless length

          advance(4)
          read_into(@header[0], 4)
          @header[1] = length
          @header
        end

        def read_crc_data(size)
          read_into(@crc_data, size)
        end

        def at_end?
          @pos >= @end_offset
        end

        def read(size)
          refill if @buffer.bytesize - @offset < size
          return if @buffer.bytesize - @offset < size

          data = size == 1 ? SINGLE_BYTES.fetch(@buffer.getbyte(@offset).to_i) : @buffer.byteslice(@offset, size)
          advance(size)
          data
        end

        def read_uint32
          refill if @buffer.bytesize - @offset < 4
          return if @buffer.bytesize - @offset < 4

          value = @buffer.unpack1('N', offset: @offset) # : Integer
          advance(4)
          value
        end

        def skip_empty_idats
          next_offset = EMPTY_IDATS.match(@buffer, @offset)&.end(0)
          advance(next_offset - @offset) if next_offset
        end

        def next_idat_length
          length = peek_chunk_length
          return unless length && @buffer.unpack1('N', offset: @offset + 4) == IDAT_TYPE

          advance(8)
          length
        end

        private

        def peek_chunk_length
          return if at_end?

          refill if @buffer.bytesize - @offset < 8
          return if @buffer.bytesize - @offset < 8

          length = @buffer.unpack1('N', offset: @offset) # : Integer
          length if @pos + 8 + length + 4 <= @end_offset
        end

        def read_into(data, size)
          refill if @buffer.bytesize - @offset < size
          return if @buffer.bytesize - @offset < size

          data.bytesplice(0, data.bytesize, @buffer, @offset, size)
          advance(size)
          data
        end

        def advance(size)
          @offset += size
          @pos += size
        end

        def refill
          remaining = @buffer.byteslice(@offset..).to_s
          # Read up to the IEND boundary and retain any unconsumed bytes.
          size = [PNG_READ_SIZE, @end_offset - @pos].min - remaining.bytesize
          @buffer = remaining + @file.read(size).to_s
          @offset = 0
        end
      end
      private_constant :PngChunkReader

      class PngMetadata
        def self.open(limit)
          metadata = new(limit)
          yield metadata
        ensure
          metadata&.close
        end

        def initialize(limit)
          @remaining = limit
        end

        def valid?(type)
          header = PngMetadataHeader.new(type)
          consume = ->(buffer) { consume_metadata?(header, buffer) } # : ^(String) -> bool
          yield(consume) && header.complete? && (!header.compressed? || finish_stream?)
        rescue Zlib::Error
          false
        end

        def close
          @inflater&.close
        end

        private

        def finish_stream?
          inflater = @inflater
          return false unless inflater&.finished?

          @remaining -= inflater.total_out
          inflater.reset
          true
        end

        def consume_metadata?(header, buffer)
          offset = header.text_offset(buffer)
          return false if header.invalid?
          return true unless offset && header.compressed?

          inflater = (@inflater ||= Zlib::Inflate.new)
          inflate_slice?(inflater, buffer.byteslice(offset..).to_s)
        end

        def inflate_slice?(inflater, data)
          return true if data.empty?
          return false if inflater.finished?

          expected_input = inflater.total_in + data.bytesize
          inflater.inflate(data) { return false if inflater.total_out > @remaining }
          inflater.total_in == expected_input
        end
      end
      private_constant :PngMetadata

      class PngMetadataHeader
        def initialize(type)
          @international = type == 'iTXt'
          @compressed = true
          @separators = @international ? 2 : 0
          @field = :keyword
          @keyword_length = 0
          @invalid = false
        end

        def text_offset(buffer)
          offset = @field == :text ? 0 : start_header(buffer)
          return unless offset

          while @separators.positive?
            separator = buffer.index("\0", offset)
            return unless separator

            @separators -= 1
            offset = separator + 1
          end
          offset
        end

        def compressed?
          @compressed
        end

        def complete?
          @field == :text && @separators.zero?
        end

        def invalid?
          @invalid
        end

        private

        def start_header(buffer)
          offset = 0
          while (byte = buffer.getbyte(offset))
            consume_field(byte)
            break if @invalid

            offset += 1
            return offset if @field == :text
          end
          nil
        end

        def consume_field(byte)
          case @field
          when :keyword then consume_keyword(byte)
          when :flag
            @invalid = byte > 1
            @compressed = byte == 1
            @field = :method
          when :method
            @invalid = @compressed && !byte.zero?
            @field = :text unless @invalid
          end
        end

        def consume_keyword(byte)
          if byte.zero?
            @invalid = @keyword_length.zero?
            @field = @international ? :flag : :method
          else
            @keyword_length += 1
            @invalid = @keyword_length > 79
          end
        end
      end
      private_constant :PngMetadataHeader

      class PngIndexedRows # rubocop:disable Metrics/ClassLength
        def initialize(passes, depth, palette_entries)
          @passes = passes.dup
          @samples_per_byte = 8 / depth
          @sample_tables = build_sample_tables(depth, palette_entries)
          @full_byte_table = @sample_tables.fetch(@samples_per_byte - 1)
          invalid_bytes = @full_byte_table.each_index.reject { |byte| @full_byte_table.fetch(byte) }.pack('C*')
          @invalid_samples = Regexp.new("[#{Regexp.escape(invalid_bytes)}]", Regexp::NOENCODING)
          start_pass
        end

        def valid_chunk?(chunk)
          position = 0
          while position < chunk.bytesize
            consumed = consume_samples(chunk, position)
            return false unless consumed

            position += consumed
          end
          true
        end

        private

        def consume_samples(chunk, position)
          return consume_row_start(chunk, position) if @offset.zero?

          return consume_short_samples(chunk, position) if @stride <= 16

          samples = chunk.byteslice(position, @stride - @offset).to_s
          return unless valid_samples?(samples)

          next_row if @offset == @stride
          samples.bytesize
        end

        def consume_short_samples(chunk, position)
          cursor = position
          while @offset < @stride && cursor < chunk.bytesize
            return unless consume_filtered_byte?(chunk.getbyte(cursor).to_i)

            cursor += 1
          end
          next_row if @offset == @stride
          cursor - position
        end

        def consume_row_start(chunk, position)
          filter = chunk.getbyte(position).to_i
          return start_row(filter) if filter > @max_direct_filter || @stride > 16 || position + @stride > chunk.bytesize

          limit = [chunk.bytesize, position + (@rows * @stride)].min
          return consume_single_byte_rows(chunk, position, limit) if batch_single_byte_rows?(chunk, position, limit)

          consume_short_rows(chunk, position, limit)
        end

        def batch_single_byte_rows?(chunk, position, limit)
          @stride == 2 && position + 4 <= limit && chunk.getbyte(position + 2).to_i <= @max_direct_filter
        end

        # Stop at the pass boundary even if the next row also needs no reconstruction.
        def consume_single_byte_rows(chunk, position, limit)
          chunk = chunk.byteslice(0, limit).to_s if limit < chunk.bytesize
          cursor = single_byte_rows.match(chunk, position)&.end(0)
          return unless cursor

          consumed = cursor - position
          @rows -= consumed / 2
          @rows.zero? ? start_pass : @previous.clear << chunk.getbyte(cursor - 1).to_i
          consumed
        end

        def single_byte_rows
          @single_byte_rows ||= begin
            bytes = @last_byte_table.each_index.select { |byte| @last_byte_table.fetch(byte) }.pack('C*')
            /\G(?:[\x00\x01][#{Regexp.escape(bytes)}])++/n
          end
        end

        def consume_short_rows(chunk, position, limit)
          cursor = position
          while cursor + @stride <= limit && chunk.getbyte(cursor).to_i <= @max_direct_filter
            return unless valid_short_row?(chunk, cursor + 1)

            cursor += @stride
            @rows -= 1
          end
          start_pass if @rows.zero?
          cursor - position
        end

        def valid_short_row?(chunk, position)
          @previous.clear
          last = position + @stride - 2
          while position <= last
            byte = chunk.getbyte(position).to_i
            table = position == last ? @last_byte_table : @full_byte_table
            return false unless table.fetch(byte)

            @previous << byte if @rows > 1
            position += 1
          end
          true
        end

        def valid_samples?(samples)
          return consume_unfiltered?(samples) if @filter.zero?
          return consume_average?(samples) if @filter == 3

          consume_filtered?(samples)
        end

        def consume_filtered?(samples, start = @offset)
          while (byte = samples.getbyte(@offset - start))
            if byte.zero? && (@filter != 4 || @left == @upper_left)
              consume_zero_residual(samples, @offset - start)
              # Equal left neighbors make Paeth predict above throughout the run.
              @left = @upper_left = @previous.getbyte(@offset - 2).to_i if @filter == 4
            elsif !consume_filtered_byte?(byte)
              return false
            end
          end
          true
        end

        def consume_zero_residual(samples, position)
          return consume_repeated_zeros(samples, position) if samples.getbyte(position + 1)&.zero?

          @previous << @left if @filter == 1 && @rows > 1
          @offset += 1
        end

        def consume_repeated_zeros(samples, position)
          return consume_zero_run(samples, position) if samples.getbyte(position + 2)&.zero?

          @previous << @left << @left if @filter == 1 && @rows > 1
          @offset += 2
        end

        def consume_zero_run(samples, position)
          changed = samples.index(/[^\x00]/n, position) || samples.bytesize
          length = changed - position
          # Sub repeats zero or a validated full byte, also valid with padding. Up keeps the previous bytes.
          @previous << (@left.chr * length) if @filter == 1 && @rows > 1
          @offset += length
        end

        def consume_average?(samples, start = @offset)
          zero_end = 0
          while (byte = samples.getbyte(@offset - start))
            if byte.zero? && @left.zero? && @previous.getbyte(@offset - 1).to_i.zero?
              zero_end = consume_average_zero(samples, @offset - start, zero_end)
            else
              return false unless consume_filtered_byte?(byte)
            end
          end
          true
        end

        def consume_average_zero(samples, position, cached)
          if samples.getbyte(position + 1)&.zero?
            cached = zero_run_end(samples, position, cached)
            consume_average_zeros(cached - position)
          else
            @previous << 0 if @rows > 1 && @offset > @previous.bytesize
            @offset += 1
          end
          cached
        end

        # Cache both run ends so interruptions in one row never rescan the other.
        def zero_run_end(bytes, position, cached)
          return cached if position < cached

          bytes.index(/[^\x00]/n, position) || bytes.bytesize
        end

        def consume_average_zeros(length)
          above = @offset - 1
          if above < @previous.bytesize
            @zero_above_end = zero_run_end(@previous, above, @zero_above_end)
            length = [length, @zero_above_end - above].min
          elsif @rows > 1
            @previous << ("\0" * length)
          end
          @offset += length
        end

        def build_sample_tables(depth, palette_entries)
          mask = (1 << depth) - 1
          Array.new(@samples_per_byte) do |index|
            Array.new(256) do |byte|
              (0..index).all? { |sample| ((byte >> (8 - ((sample + 1) * depth))) & mask) < palette_entries }
            end
          end
        end

        def start_pass
          @stride, @rows, columns = @passes.shift || [0, 0, 0]
          # Sub predicts zero for the first sample byte, the only byte when the stride is two.
          @single_byte_rows = nil
          @max_direct_filter = @stride == 2 ? 1 : 0
          trailing_samples = columns % @samples_per_byte
          @last_byte_table = trailing_samples.zero? ? @full_byte_table : @sample_tables.fetch(trailing_samples - 1)
          @previous = ''.b
          @offset = 0
        end

        def consume_filtered_byte?(byte)
          position = @offset - 1
          decoded = unfilter(byte, position)
          @offset += 1
          table = @offset == @stride ? @last_byte_table : @full_byte_table
          table.fetch(decoded)
        end

        def start_row(filter)
          # With no previous row, Up reduces to None and Paeth reduces to Sub.
          @filter = filter
          if @previous.empty?
            @filter = 0 if filter == 2
            @filter = 1 if filter == 4
          end
          @left = @upper_left = @zero_above_end = 0
          @previous.clear if @filter <= 1
          @offset = 1
        end

        def consume_unfiltered?(samples)
          @offset += samples.bytesize
          row_complete = @offset == @stride
          return false if row_complete && !@last_byte_table.fetch(samples.getbyte(-1).to_i)

          full_bytes = row_complete ? samples.byteslice(0, samples.bytesize - 1).to_s : samples
          return false if @invalid_samples.match?(full_bytes)

          @previous << samples if @rows > 1
          true
        end

        def unfilter(byte, position)
          above = @previous.getbyte(position).to_i
          decoded = (byte + predictor(above)) & 255
          # Reuse the previous row as it is consumed, retaining the original upper-left byte.
          if @rows > 1
            @previous.setbyte(position, decoded) if position < @previous.bytesize
            @previous << decoded if position == @previous.bytesize
          end
          @left = decoded
          @upper_left = above
          decoded
        end

        def next_row
          @offset = 0
          @rows -= 1
          start_pass if @rows.zero?
        end

        def predictor(above)
          case @filter
          when 1 then @left
          when 2 then above
          when 3 then (@left + above) / 2
          when 4 then paeth(above)
          else 0
          end
        end

        def paeth(above)
          estimate = @left + above - @upper_left
          left_distance = (estimate - @left).abs
          above_distance = (estimate - above).abs
          upper_left_distance = (estimate - @upper_left).abs
          return @left if left_distance <= above_distance && left_distance <= upper_left_distance
          return above if above_distance <= upper_left_distance

          @upper_left
        end
      end
      private_constant :PngIndexedRows
    end
    private_constant :Png
  end
end
