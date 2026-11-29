# frozen_string_literal: true

module Irasutoya
  # Shared HTTP redirect loop with cycle detection and a hop limit. ResponseFetcher and HttpDocument each run
  # their own request and resolve a Location header under their own trust policy: ResponseFetcher
  # only rejects an https -> http scheme downgrade, while HttpDocument also restricts the target to
  # a single trusted host. A block yields a Redirect to continue the loop at a new URI, or returns
  # any other value to stop and hand it back as the result.
  module RedirectFollower
    REDIRECT_CODES = %w[301 302 303 307 308].freeze

    class Redirect
      attr_reader :uri

      def initialize(uri)
        @uri = uri
      end
    end

    def self.follow(uri, max_redirects, too_many_redirects_message: 'Too many HTTP redirects',
                    cycle_message: 'HTTP redirect cycle detected')
      visited = Set.new
      (max_redirects + 1).times do
        raise IOError, cycle_message unless visited.add?(request_identity(uri))

        case result = yield(uri)
        when Redirect then uri = result.uri
        else
          return result
        end
      end
      raise IOError, too_many_redirects_message
    end

    def self.request_identity(uri)
      [uri.scheme, uri.hostname&.downcase, uri.port, uri.request_uri]
    end
    private_class_method :request_identity
  end
end
