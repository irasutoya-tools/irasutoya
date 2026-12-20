# frozen_string_literal: true

module Irasutoya
  module ImageValidator
    class WebpChunkReader
      BUFFER_SIZE = 16 * 1024
      CHUNK_TYPES = ['VP8X', 'ICCP', 'ANIM', 'ANMF', 'ALPH', 'VP8 ', 'VP8L'].to_h do |type|
        [type.unpack1('V').to_i, type]
      end.freeze
      private_constant :BUFFER_SIZE, :CHUNK_TYPES

      attr_reader :pos

      def initialize(file, end_offset)
        @file = file
        @end_offset = end_offset
        @pos = @buffer_start = file.pos
        @buffer = ''.b
      end

      def read(length)
        data = read_at(@pos, length)
        @pos += data.bytesize
        data
      end

      def seek(offset)
        @pos = offset
      end

      def rewind
        seek(0)
      end

      def read_chunk(end_offset, reconstruction: false)
        return if end_offset - @pos < 8

        index = buffer_index(@pos, 8)
        return if index + 8 > @buffer.bytesize

        type = chunk_type(index, reconstruction)
        length = @buffer.unpack1('V', offset: index + 4).to_i

        @pos += 8
        payload_end = @pos + length
        return unless valid_payload?(payload_end, length, end_offset)
        return [type, length, payload_end] if type

        skip_metadata(payload_end, length)
      end

      private

      def chunk_type(index, reconstruction)
        type = CHUNK_TYPES[@buffer.unpack1('V', offset: index).to_i]
        type unless type == 'ICCP' && !reconstruction
      end

      def skip_metadata(payload_end, length)
        @pos = payload_end + (length % 2)
        :metadata
      end

      def valid_payload?(payload_end, length, end_offset)
        return false if payload_end + (length % 2) > end_offset
        return true if length.even?

        index = buffer_index(payload_end, 1)
        @buffer.getbyte(index).eql?(0)
      end

      def read_at(offset, length)
        return read_file(offset, length) if length > BUFFER_SIZE

        index = buffer_index(offset, length)
        @buffer.byteslice(index, length).to_s
      end

      def buffer_index(offset, length)
        index = offset - @buffer_start
        return index if index >= 0 && index + length <= @buffer.bytesize

        refill(offset, index)
        0
      end

      def refill(offset, index)
        # Retain bytes from a split header so the refill continues forward.
        tail = index.negative? ? ''.b : @buffer.byteslice(index..).to_s
        start = offset + tail.bytesize
        length = [BUFFER_SIZE - tail.bytesize, @end_offset - start].min
        @buffer = tail + read_file(start, length)
        @buffer_start = offset
      end

      def read_file(offset, length)
        return ''.b unless length.positive?

        @file.seek(offset) unless @file.pos == offset
        @file.read(length).to_s
      end
    end
    private_constant :WebpChunkReader
  end
end
