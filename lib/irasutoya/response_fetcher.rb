# frozen_string_literal: true

module Irasutoya
  class ResponseTooLargeError < StandardError; end

  module ResponseFetcher
    MAX_REDIRECTS = 64

    def self.get(url, max_bytes:, follow_redirects: true)
      fetch(url, follow_redirects) { |http, reply| read_body(http, reply, max_bytes) }
    end

    def self.stream(url, max_bytes:, &)
      bytes, = fetch(url, true) do |http, reply|
        raise Net::HTTPError.new('206 Partial Content', reply) if reply.code == '206'

        HTTP_TRANSPORT.stream_body(http, reply, max_bytes, &)
      end
      bytes
    end

    def self.read_body(http, response, max_bytes)
      HTTP_TRANSPORT.read_body(http, response, max_bytes)
    end

    def self.fetch(url, follow_redirects, &)
      uri = URI.parse(url)
      raise ArgumentError, 'Expected an HTTP or HTTPS URL' unless uri.is_a?(URI::HTTP)

      RedirectFollower.follow(uri, MAX_REDIRECTS) do |current|
        result = request(current, follow_redirects, &)
        result.is_a?(Array) ? result : RedirectFollower::Redirect.new(redirect_uri(current, result))
      end
    end
    private_class_method :fetch

    def self.request(uri, follow_redirects)
      body = nil
      response = HTTP_TRANSPORT.request(uri) do |http, reply|
        return redirect_location(reply) if follow_redirects && RedirectFollower::REDIRECT_CODES.include?(reply.code)

        reply.value
        body = yield http, reply
      end
      [body || raise(IOError, 'HTTP response body was not read'), response['content-type']]
    end
    private_class_method :request

    def self.redirect_location(reply)
      location = reply['location']
      return location unless location.nil? || location.strip.empty?

      raise IOError, "HTTP redirect (#{reply.code}) with missing or blank Location header"
    end
    private_class_method :redirect_location

    # Allows any HTTP(S) host but rejects an https -> http scheme downgrade. HttpDocument applies
    # a stricter, trusted-host-only policy instead; see Modules::HasDocumentFetcher::HttpDocument.
    def self.redirect_uri(uri, location)
      target = uri + location
      return target if target.is_a?(URI::HTTP) && (uri.scheme == 'http' || target.scheme == 'https')

      raise IOError, "HTTP redirect to unsupported scheme: #{target.scheme}"
    end
    private_class_method :redirect_uri
  end
end
