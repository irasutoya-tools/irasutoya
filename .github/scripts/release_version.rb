# frozen_string_literal: true

module ReleaseVersion
  def self.stable?(version)
    /\A(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/.match?(version)
  end
end
