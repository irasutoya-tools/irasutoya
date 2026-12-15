# frozen_string_literal: true

module Irasutoya
  module ImageValidator
    class AnimationBudget
      MAX_FRAMES = 1024
      MAX_TOTAL_FRAME_PIXELS = 40 * 1024 * 1024
      private_constant :MAX_FRAMES, :MAX_TOTAL_FRAME_PIXELS

      def initialize
        @frames = 0
        @remaining_pixels = MAX_TOTAL_FRAME_PIXELS
      end

      def accept_frame?(pixels)
        return false if @frames >= MAX_FRAMES || !pixels.between?(1, @remaining_pixels)
        return false unless yield

        @frames += 1
        @remaining_pixels -= pixels
        true
      end

      def any_frames?
        @frames.positive?
      end
    end
    private_constant :AnimationBudget
  end
end
