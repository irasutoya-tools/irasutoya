# frozen_string_literal: true

require 'open3'

RSpec.describe 'Standalone HTTP transport' do
  it 'raises the public size error without loading ResponseFetcher' do
    script = <<~'RUBY'
      require 'irasutoya/http_transport'

      http = Object.new
      def http.finish = nil
      response = Object.new
      def response.decode_content = false
      def response.chunked? = false
      def response.read_body = yield 'ab'

      begin
        Irasutoya.const_get(:HTTP_TRANSPORT).read_body(http, response, 1)
        abort 'Expected a response size error'
      rescue Irasutoya::ResponseTooLargeError
        abort 'ResponseFetcher was loaded' if defined?(Irasutoya::ResponseFetcher)
      end
    RUBY

    lib = File.expand_path('../../lib', __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, '-I', lib, '-e', script)
    expect(status.success?).to be(true), output
  end
end

RSpec.describe Irasutoya::HttpResponseBody do
  let(:transport) { Irasutoya.const_get(:HTTP_TRANSPORT) }
  let(:http) { instance_spy(Net::HTTP) }
  let(:response) { Net::HTTPOK.new('1.1', '200', 'OK') }
  let(:first) { Zlib.gzip('a') }
  let(:second) { Zlib.gzip(payload) }
  let(:encoded_size) { first.bytesize + second.bytesize }
  let(:delivered) { ''.b }

  before do
    response.decode_content = true
    response['content-encoding'] = 'gzip'
    response['content-length'] = encoded_size.to_s
    allow(response).to receive(:read_body).and_yield(first).and_yield(second)
  end

  shared_examples 'a bounded response stream' do
    it 'accepts the exact limit and returns the decoded byte count' do
      expect(stream(limit)).to eq(payload.bytesize + 1)
      expect(delivered).to eq("a#{payload}")
      expect(response['content-length']).to eq(delivered.bytesize.to_s)
      expect(http).not_to have_received(:finish)
    end

    it 'closes the connection without delivering the chunk that exceeds the limit' do
      expect { stream(limit - 1) }
        .to raise_error(Irasutoya::ResponseTooLargeError, "HTTP response exceeds the #{limit - 1}-byte limit")
      expect(http).to have_received(:finish).once
      expect(delivered).to eq('a')
    end
  end

  context 'when the encoded body is larger' do
    let(:payload) { 'b' }
    let(:limit) { encoded_size }

    include_examples 'a bounded response stream'
  end

  context 'when the decoded body is larger' do
    let(:payload) { 'b' * 128 }
    let(:limit) { payload.bytesize + 1 }

    include_examples 'a bounded response stream'
  end

  def stream(max_bytes)
    transport.stream_body(http, response, max_bytes) { |chunk| delivered << chunk }
  end
end
