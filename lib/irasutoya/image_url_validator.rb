# frozen_string_literal: true

require 'uri'

module Irasutoya
  module ImageUrlValidator
    def self.usable?(url)
      url.is_a?(URI::HTTP) && !url.host.to_s.empty? && (1..65_535).cover?(url.port) &&
        !one_pixel_blogger_image?(url)
    end

    def self.one_pixel_blogger_image?(url)
      url.path.to_s.include?('/s1/') &&
        url.host.to_s.match?(/\A(?:blogger\.googleusercontent\.com|\d+\.bp\.blogspot\.com)\z/i)
    end
    private_class_method :one_pixel_blogger_image?
  end

  private_constant :ImageUrlValidator
end
