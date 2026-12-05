# frozen_string_literal: true

require 'zlib'

RSpec.describe Irasutoya.const_get(:GzipResponse) do
  it 'feeds a bounded amount of compressed input per member as the chunk grows' do
    member = Zlib.gzip('x')

    [128, 768].each do |count|
      chunk = member * count
      inflater = Zlib::Inflate.new(Zlib::MAX_WBITS + 16)
      submitted_bytes = 0
      allow(inflater).to receive(:inflate).and_wrap_original do |inflate, input, &block|
        submitted_bytes += input.bytesize
        inflate.call(input, &block)
      end

      decoded = ''.b
      described_class.send(:inflate_members, inflater, chunk) { |output| decoded << output }

      expect(decoded).to eq('x' * count)
      expect(submitted_bytes).to be <= chunk.bytesize * 2
    ensure
      inflater&.close
    end
  end
end
