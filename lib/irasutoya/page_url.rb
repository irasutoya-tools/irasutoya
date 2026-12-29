# frozen_string_literal: true

require 'uri'

module Irasutoya
  SITE_ORIGIN = URI::HTTPS.build(host: 'www.irasutoya.com').freeze
  private_constant :SITE_ORIGIN

  module PageUrl
    def self.trusted_origin?(uri)
      uri.is_a?(URI::HTTP) && uri.host&.casecmp?(SITE_ORIGIN.host) == true &&
        uri.port == uri.default_port && uri.userinfo.nil?
    end

    def self.request_url(url)
      uri = URI.parse(url)
      return unless uri.is_a?(URI::HTTP) && trusted_origin?(uri)

      "#{SITE_ORIGIN}#{uri.request_uri}"
    rescue URI::Error
      nil
    end

    def self.request_uri!(uri)
      raise ArgumentError, 'Untrusted Irasutoya page URL' unless trusted_origin?(uri)

      URI::HTTPS.build(host: SITE_ORIGIN.host, path: uri.path, query: uri.query)
    end
  end

  private_constant :PageUrl
end
