# frozen_string_literal: true

require 'ffi'

module Irasutoya
  module DecoderLibrary
    BLOCKING = true

    def self.bind(target, names:, windows_names:, exports:)
      if Gem.win_platform?
        require_relative 'windows_decoder_library'
        WindowsDecoderLibrary.bind(target, windows_names, exports)
      else
        target.ffi_lib(names)
        exports.each do |method, (symbol, arguments, result)|
          target.attach_function(method, symbol, arguments, result, blocking: BLOCKING)
        end
      end
    end
  end
  private_constant :DecoderLibrary
end
