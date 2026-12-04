# frozen_string_literal: true

module Irasutoya
  module ImageValidator
    class NativeDecoder
      def initialize(path)
        @path = path
        @mutex = Mutex.new
        @available = nil
      end

      def available?
        available = @available
        return available unless available.nil?

        @mutex.synchronize do
          cached = @available
          cached.nil? ? (@available = load_decoder) : cached
        end
      end

      private

      def load_decoder
        require @path
        true
      rescue LoadError
        false
      end
    end
    private_constant :NativeDecoder
  end
end
