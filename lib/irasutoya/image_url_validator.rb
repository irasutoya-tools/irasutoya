# frozen_string_literal: true

require 'uri'

module Irasutoya
  module ImageUrlValidator
    def self.valid?(uri)
      uri.is_a?(URI::HTTP) && !uri.host.to_s.empty? && (1..65_535).cover?(uri.port)
    end
  end

  private_constant :ImageUrlValidator
end
