# frozen_string_literal: true

require 'zlib'

RSpec.describe Irasutoya::HttpResponseBody do
  let(:transport) { Irasutoya.const_get(:HTTP_TRANSPORT) }
  let(:http) { instance_spy(Net::HTTP) }
  let(:response) { Net::HTTPOK.new('1.1', '200', 'OK') }

  { 'gzip' => Zlib.method(:gzip), 'deflate' => Zlib.method(:deflate) }.each do |encoding, compressor|
    context "with #{encoding} encoding" do
      let(:encoded) { compressor.call('hello') }

      before do
        response.decode_content = true
        response['content-encoding'] = encoding
        response['content-length'] = encoded.bytesize.to_s
        allow(response).to receive(:read_body).and_yield(encoded)
      end

      it 'updates the headers after decoding a complete stream' do
        expect(transport.read_body(http, response, 100)).to eq('hello')
        expect(response.decode_content).to be(false)
        expect(response['content-encoding']).to be_nil
        expect(response['content-length']).to eq('5')
        expect(http).not_to have_received(:finish)
      end

      it 'leaves an absent content length unset' do
        response.delete('content-length')
        transport.read_body(http, response, 100)
        expect(response['content-length']).to be_nil
      end

      it 'closes the connection on malformed input' do
        allow(response).to receive(:read_body).and_yield('oops')
        expect { transport.read_body(http, response, 100) }.to raise_error(Zlib::DataError)
        expect(http).to have_received(:finish).once
      end

      it 'closes the connection and preserves the headers on an incomplete stream' do
        truncated = encoded.byteslice(0...-1)
        response['content-length'] = truncated.bytesize.to_s
        allow(response).to receive(:read_body).and_yield(truncated)
        expect { transport.read_body(http, response, 100) }.to raise_error(Zlib::BufError)
        expect(http).to have_received(:finish).once
        expect(response['content-encoding']).to eq(encoding)
        expect(response['content-length']).to eq(truncated.bytesize.to_s)
      end
    end
  end
end
