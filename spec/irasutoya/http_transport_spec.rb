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
