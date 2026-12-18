# frozen_string_literal: true

module Irasutoya
  module TitleValidator
    def self.blank?(title)
      title.match?(/\A[[:space:]\x00]*\z/)
    end
  end

  private_constant :TitleValidator
end
