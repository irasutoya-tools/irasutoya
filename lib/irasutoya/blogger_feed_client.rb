# frozen_string_literal: true

require 'json'
require 'uri'

module Irasutoya
  module BloggerFeedClient
    SUMMARY_URL = 'https://www.irasutoya.com/feeds/posts/summary'
    MAX_FEED_BYTES = 1024 * 1024

    class << self
      def get(query)
        url = "#{SUMMARY_URL}?#{URI.encode_www_form(query)}"
        body, = ResponseFetcher.get(url, max_bytes: MAX_FEED_BYTES, follow_redirects: false)
        decode_feed(query['alt'] == 'json-in-script' ? jsonp_payload(body) : body)
      end

      private

      def decode_feed(json)
        payload = JSON.parse(json)
        feed = payload['feed'] if payload.is_a?(Hash)
        return feed if feed.is_a?(Hash)

        raise TypeError, 'Malformed Blogger response: expected a feed object'
      end

      def jsonp_payload(body)
        opening = body.index('{')
        closing = body.rindex('}')
        payload = body[opening..closing] if opening && closing && opening < closing
        return payload if payload

        raise TypeError, 'no implicit conversion of nil into String'
      end
    end
  end

  private_constant :BloggerFeedClient
end
