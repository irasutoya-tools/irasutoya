# frozen_string_literal: true

require 'stringio'
require 'timeout'
require 'irasutoya/modules/dual_level'

module Irasutoya
  module Modules
    module HasDocumentFetcher
      include Irasutoya::Modules::DualLevel

      TRUSTED_HOST = 'www.irasutoya.com'
      FETCH_TIMEOUT = 10
      MAX_HTML_BYTES = 4 * 1024 * 1024

      def self.trusted_page_origin?(uri)
        uri.is_a?(URI::HTTP) && uri.host&.casecmp?(TRUSTED_HOST) == true &&
          uri.port == uri.default_port && uri.userinfo.nil?
      end

      def self.trusted_request_url(url)
        uri = URI.parse(url)
        return unless uri.is_a?(URI::HTTP) && trusted_page_origin?(uri)

        "https://#{TRUSTED_HOST}#{uri.request_uri}"
      rescue URI::Error
        nil
      end

      def self.with_fetch_timeout
        # Thread#[] keeps the active deadline local to the current fiber.
        active_deadline = Thread.current[:irasutoya_fetch_deadline]
        return yield active_deadline if active_deadline

        begin
          Thread.current[:irasutoya_fetch_deadline] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + FETCH_TIMEOUT
          Timeout.timeout(FETCH_TIMEOUT, FetchDeadlineExceeded) { yield Thread.current[:irasutoya_fetch_deadline] }
        rescue FetchDeadlineExceeded => e
          raise Timeout::Error, e.message
        ensure
          Thread.current[:irasutoya_fetch_deadline] = nil
        end
      end

      module Methods
        def fetch_page_and_parse(url, uri: nil)
          with_fetch_timeout do
            HTTP_DOCUMENT.open(uri || URI.parse(url)) do |page|
              Nokogiri::HTML.parse(page, page.base_uri.to_s, page.charset { nil })
            end
          end
        end

        private

        def with_fetch_timeout(&)
          HasDocumentFetcher.with_fetch_timeout(&)
        end
      end

      class HttpDocument
        MAX_REDIRECTS = 10
        MAX_DIAGNOSTIC_BYTES = 8 * 1024
        DIAGNOSTIC_TIMEOUT = 0.1

        class DiagnosticDeadlineExceeded < FetchDeadlineExceeded; end
        private_constant :DiagnosticDeadlineExceeded

        def open(uri, &)
          RedirectFollower.follow(
            trusted_page_uri(uri), MAX_REDIRECTS,
            too_many_redirects_message: 'Too many Irasutoya page redirects',
            cycle_message: 'Irasutoya page redirect cycle detected'
          ) do |current|
            fetch_page(current, &)
          end
        end

        private

        def fetch_page(uri, &block)
          response = request(uri)
          body = RedirectFollower::REDIRECT_CODES.include?(response.code) ? '' : response.body.to_s.dup
          document = response_document(uri, response, body)
          return block.call(document) if response.is_a?(Net::HTTPSuccess)

          target = redirect(uri, response, document)
          document.close
          RedirectFollower::Redirect.new(trusted_page_uri(target))
        end

        def request(uri)
          # @type var error: OpenURI::HTTPError?
          error = nil
          response = HTTP_TRANSPORT.request(uri) do |http, reply|
            next error = http_error(uri, http, reply) if http_error_response?(reply)

            if RedirectFollower::REDIRECT_CODES.include?(reply.code)
              next HTTP_TRANSPORT.complete_empty_response(reply) { return reply }
            end

            reply.body = HTTP_TRANSPORT.read_body(http, reply, MAX_HTML_BYTES)
          end
          raise error if error

          response
        end

        def http_error_response?(response)
          response.code == '206' ||
            (!response.is_a?(Net::HTTPSuccess) && !RedirectFollower::REDIRECT_CODES.include?(response.code))
        end

        def http_error(uri, http, response)
          document = response_document(uri, response, ''.b)
          error = OpenURI::HTTPError.new(document.status.join(' '), document)
          body = diagnostic_body(http, response)
          # Leaving the response block by raising prevents Net::HTTP from draining the unread body.
          raise error unless body

          document.write(body)
          document.rewind
          error
        end

        def diagnostic_body(http, response)
          return empty_diagnostic_body(response) if %w[404 410].include?(response.code)
          return if response.code == '206' || response.content_length.to_i > MAX_DIAGNOSTIC_BYTES

          Timeout.timeout(DIAGNOSTIC_TIMEOUT, DiagnosticDeadlineExceeded) do
            HTTP_TRANSPORT.read_body(http, response, MAX_DIAGNOSTIC_BYTES)
          end
        rescue DiagnosticDeadlineExceeded, Timeout::Error, ResponseTooLargeError, IOError, SystemCallError,
               Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, OpenSSL::SSL::SSLError, Zlib::Error
          nil
        end

        def empty_diagnostic_body(response)
          HTTP_TRANSPORT.complete_empty_response(response) { return nil }
          ''.b
        end

        def trusted_page_uri(uri)
          raise ArgumentError, 'Untrusted Irasutoya page URL' unless HasDocumentFetcher.trusted_page_origin?(uri)

          URI::HTTPS.build(host: TRUSTED_HOST, path: uri.path, query: uri.query)
        end

        def redirect(uri, response, document)
          status = document.status.join(' ')
          location = response['location']
          raise URI::InvalidURIError if location.nil? || location.strip.empty?

          uri.merge(location)
        rescue URI::InvalidURIError
          raise OpenURI::HTTPError.new("#{status} (Invalid Location URI)", document)
        end

        def response_document(uri, response, body)
          # @type var document: untyped
          document = StringIO.new(body)
          document.tap do
            OpenURI::Meta.init(document)
            document.base_uri = uri
            document.status = [response.code, response.message]
            response.to_hash.each { |name, values| document.meta_add_field2(name, values) }
          end
        end
      end

      HTTP_DOCUMENT = HttpDocument.new

      private_constant :HttpDocument, :HTTP_DOCUMENT
    end
  end
end
