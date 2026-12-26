# frozen_string_literal: true

module Irasutoya
  module ImageValidator
    module Jpeg
      class LosslessScan
        def initialize(buffer, frame)
          @buffer = buffer
          @height, @width = frame.unpack('xnn') # : [Integer, Integer]
          @sampling = {}
          (6...frame.bytesize).step(3) do |offset|
            factors = frame.getbyte(offset + 1).to_i
            @sampling[frame.getbyte(offset).to_i] = [factors >> 4, factors & 15]
          end
          @bits = 0
          @available = 0
        end

        def read(scan)
          count = scan.getbyte(0).to_i
          return unless count.between?(1, 4) && @sampling.values.flatten.all? { |factor| factor.between?(1, 4) }

          tables = sample_tables(scan, count)
          return unless tables

          @buffer.read_marker if complete?(unit_count(scan, count), tables)
        end

        private

        def complete?(units, tables)
          interval = @buffer.restart_interval
          units.times do |index|
            return false unless restart?(index, interval)
            return false unless tables.all? { |table| read_difference?(table) }
          end
          true
        end

        def unit_count(scan, count)
          horizontal, vertical = count == 1 ? factors(scan, 0) : [1, 1]
          max_h = @sampling.values.map(&:first).max.to_i
          max_v = @sampling.values.map(&:last).max.to_i
          (@width * horizontal).ceildiv(max_h) * (@height * vertical).ceildiv(max_v)
        end

        def factors(scan, index)
          @sampling.fetch(scan.getbyte(1 + (2 * index)).to_i)
        end

        def sample_tables(scan, count)
          count.times.flat_map do |index|
            selector = scan.getbyte(2 + (2 * index)).to_i >> 4
            table = huffman_codes(@buffer.tables[selector].to_s)
            return nil unless table

            horizontal, vertical = factors(scan, index)
            Array.new(count == 1 ? 1 : horizontal * vertical, table)
          end
        end

        def huffman_codes(data)
          codes = {} # : Hash[Integer, Integer]
          code = 1 # A leading bit distinguishes codes of different lengths.
          16.times do |index|
            count = data.getbyte(index).to_i
            code <<= 1
            return nil if code + count >= (1 << (index + 2))

            count.times { |offset| codes[code + offset] = data.getbyte(16 + codes.size).to_i }
            code += count
          end
          codes unless codes.empty?
        end

        def restart?(index, interval)
          return true if interval.zero? || index.zero? || index % interval != 0

          @available = 0
          @buffer.read_marker == 0xd0 + (((index / interval) - 1) % 8)
        end

        def read_difference?(table)
          code = 1
          16.times do
            return false if @available.zero? && !refill?

            @available -= 1
            code = (code << 1) | ((@bits >> @available) & 1)
            size = table[code]
            next unless size

            return size == 16 || (size < 16 && skip_bits?(size))
          end
          false
        end

        def skip_bits?(size)
          while size > @available
            size -= @available
            return false unless refill?
          end
          @available -= size
          true
        end

        def refill?
          byte = @buffer.getbyte
          return false unless byte
          return false if byte == 0xff && @buffer.getbyte != 0

          @bits = byte
          @available = 8
          true
        end
      end
      private_constant :LosslessScan
    end
  end
end
