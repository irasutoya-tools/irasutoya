# frozen_string_literal: true

require 'timeout'

module Irasutoya
  # Net::HTTP retries Timeout::Error, so translate the deadline at the fetch boundary.
  class FetchDeadlineExceeded < StandardError; end

  module FetchDeadline
    DEFAULT_TIMEOUT = 10

    def self.with_timeout(seconds = DEFAULT_TIMEOUT)
      # Thread#[] keeps the active deadline local to the current fiber.
      active_deadline = Thread.current[:irasutoya_fetch_deadline]
      return yield active_deadline if active_deadline

      begin
        Thread.current[:irasutoya_fetch_deadline] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        Timeout.timeout(seconds, FetchDeadlineExceeded) { yield Thread.current[:irasutoya_fetch_deadline] }
      rescue FetchDeadlineExceeded => e
        raise Timeout::Error, e.message
      ensure
        Thread.current[:irasutoya_fetch_deadline] = nil
      end
    end
  end

  private_constant :FetchDeadlineExceeded, :FetchDeadline
end
