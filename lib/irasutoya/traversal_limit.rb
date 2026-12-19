# frozen_string_literal: true

module Irasutoya
  class PageLimitExceededError < StandardError; end

  module TraversalLimit
    DEFAULT_MAX_PAGES = 100

    def self.validate!(max_pages)
      raise ArgumentError, 'max_pages must be a positive integer' unless max_pages.is_a?(Integer) && max_pages.positive?
    end
  end

  private_constant :TraversalLimit
end
