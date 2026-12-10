# frozen_string_literal: true

module Irasutoya
  module ImageValidator
    class WebpChunkReader
      BUFFER_SIZE = 16 * 1024
      private_constant :BUFFER_SIZE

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

      def zero_byte_at?(offset)
        read_at(offset, 1) == "\0"
      end

      private

      def read_at(offset, length)
        return read_file(offset, length) if length > BUFFER_SIZE

        index = offset - @buffer_start
        if index.negative? || index + length > @buffer.bytesize
          refill(offset, index)
          index = 0
        end
        @buffer.byteslice(index, length).to_s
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
