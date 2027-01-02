# frozen_string_literal: true

require 'time'
require_relative 'blogger_feed_client'
require_relative 'fetch_deadline'
require_relative 'image_validator'
require_relative 'title_validator'
require_relative 'traversal_limit'

module Irasutoya
  autoload :ImageStaging, 'irasutoya/image_staging'
  autoload :WindowsImageStaging, 'irasutoya/windows_image_staging'

  class Irasuto
    include Modules::HasDocumentFetcher
    include Modules::HasListPageParser
    include Modules::HasShowPageParser

    DEFAULT_RECENT_LIMIT = 10
    MAX_RECENT_LIMIT = 100
    PUBLICATION_PAGE_SIZE = 100
    # DateTime.rfc3339 can normalize out-of-range hours and offsets.
    PUBLICATION_TIME = /
      [T ] (?:[01]\d|2[0-3]):[0-5]\d:(?:[0-5]\d|(?<leap_second>60)) (?:\.\d+)?
      (?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d) \z
    /ix
    MAX_IMAGE_BYTES = 10 * 1024 * 1024
    FEED_COUNT_TTL = 300
    # Deliberately process-wide shared state: every Irasuto subclass inherits this one
    # cache instance, so a count refresh and its TTL are shared across the whole class
    # hierarchy rather than kept separately per subclass. The block below is only a
    # structural fallback for FeedCountCache's required initializer; every real call
    # (see `random_entry`) passes its own `fetch:` lambda built at call time, so a
    # subclass's `fetch_feed_count` override is what actually runs a refresh, even
    # though the resulting count and in-flight refresh are shared with every subclass.
    FEED_COUNT_CACHE = FeedCountCache.new(ttl: FEED_COUNT_TTL) { fetch_feed_count }

    attr_reader :url, :title, :description, :published_on

    def self.from_url(url)
      validate_input_url(url)
      load_detail(url)
    end

    # rubocop:disable-next Metrics/ParameterLists
    def initialize(url:, title:, description:, image_urls:, categories: [], published_on: nil)
      @url = url
      @title = title
      @description = description
      @image_urls = image_urls.dup
      @categories = categories.dup
      @published_on = published_on
    end

    def categories
      @categories.dup
    end

    def image_urls
      @image_urls.dup
    end

    def image_url
      @image_urls.first
    end

    def postthumb_image_url
      image_url if has_multiple_images
    end

    def has_multiple_images # rubocop:disable Naming/PredicateMethod, Naming/PredicatePrefix
      @image_urls.size > 1
    end

    def download_image(path, index: 0)
      url = image_url_at(index)
      destination = File.realdirpath(path)
      staging = Gem.win_platform? ? WindowsImageStaging : ImageStaging
      staging.publish(destination) do |file|
        FetchDeadline.with_timeout { |deadline| stream_image(url, file, deadline) }
      end
    end

    class << self
      def recent(limit: DEFAULT_RECENT_LIMIT)
        unless limit.is_a?(Integer) && limit.between?(1, MAX_RECENT_LIMIT)
          raise ArgumentError, "limit must be an integer between 1 and #{MAX_RECENT_LIMIT}"
        end

        FetchDeadline.with_timeout do
          feed_entries(summary_feed(limit)).first(limit).filter_map { |entry| feed_link(entry) }
        end
      end

      def each_published_between(from:, until:, max_pages: TraversalLimit::DEFAULT_MAX_PAGES, &block)
        # Ruby accepts the keyword but reserves its name in expressions.
        end_date = binding.local_variable_get(:until)
        unless block
          # rubocop:disable-next Lint/ToEnumArguments
          return enum_for(:each_published_between, from: from, until: end_date, max_pages: max_pages)
        end

        TraversalLimit.validate!(max_pages)
        each_publication_link(publication_window(from, end_date), max_pages, &block)
      end

      def random
        FetchDeadline.with_timeout do
          entry, count = random_entry
          load_initial_random_post(alternate_url(entry)) || load_refreshed_random_post(count)
        end
      end

      def search(query:, page: 0)
        FetchDeadline.with_timeout do
          PageLoader.load_list(search_url(query), page: page, **listing_callbacks)
        end
      end

      def each_search_result(query:, max_pages: TraversalLimit::DEFAULT_MAX_PAGES, &block)
        return enum_for(:each_search_result, query: query, max_pages: max_pages) unless block

        PageLoader.each_list_link(search_url(query), max_pages: max_pages, **listing_callbacks(lazy: true), &block)
      end

      private

      def summary_feed(limit, pagination = {})
        query = { 'max-results' => limit, 'orderby' => 'published', 'alt' => 'json' }
        BloggerFeedClient.get(query.merge(pagination))
      end

      def each_publication_link(window, max_pages, &block)
        index = 1
        max_pages.times do
          feed = publication_feed(window, index)
          entries = feed_entries(feed)
          yield_publication_links(entries, window, &block)
          return if entries.empty? || !next_feed_page?(feed)

          index += entries.size
        end
        raise PageLimitExceededError, "Feed traversal exceeded the limit of #{max_pages} pages"
      end

      def yield_publication_links(entries, window)
        entries.each do |entry|
          link = publication_link(entry, window)
          yield link if link
        end
      end

      def publication_window(first_date, end_date)
        if calendar_date?(first_date) && calendar_date?(end_date)
          window = japan_midnight(first_date)...japan_midnight(end_date)
          return window if window.begin < window.end
        end

        raise ArgumentError, 'from and until must be Dates with from before until'
      end

      def calendar_date?(date)
        date.is_a?(Date) && !date.is_a?(DateTime) # steep:ignore DeprecatedReference
      end

      def japan_midnight(date)
        gregorian_date = date.gregorian
        Time.new(gregorian_date.year, gregorian_date.month, gregorian_date.day, 0, 0, 0, '+09:00')
      end

      def publication_feed(window, index)
        pagination = {
          'published-min' => window.begin.getlocal('+00:00').iso8601,
          'published-max' => window.end.getlocal('+00:00').iso8601,
          'start-index' => index
        }
        FetchDeadline.with_timeout { summary_feed(PUBLICATION_PAGE_SIZE, pagination) }
      end

      def publication_link(entry, window)
        published = entry['published'] if entry.is_a?(Hash)
        timestamp = published['$t'] if published.is_a?(Hash)
        published_at = publication_time(timestamp) if timestamp.is_a?(String)
        return unless published_at && window.cover?(published_at)

        feed_link(entry)
      end

      def publication_time(timestamp)
        match = PUBLICATION_TIME.match(timestamp)
        return unless match

        # Keep leap seconds in their original minute when checking the publication window.
        value = match[:leap_second] ? timestamp.sub(':60', ':59') : timestamp
        time = DateTime.rfc3339(value, Date::GREGORIAN).to_time # steep:ignore DeprecatedReference
        return if match[:leap_second] && !utc_month_end?(time)

        time
      rescue ArgumentError
        nil
      end

      def utc_month_end?(time)
        following_second = (time + 1).utc
        following_second.day == 1 && following_second.hour.zero? && following_second.min.zero?
      end

      def next_feed_page?(feed)
        links = feed['link']
        links.is_a?(Array) && links.any? { |link| link.is_a?(Hash) && link['rel'] == 'next' }
      end

      def feed_entries(feed)
        entries = feed['entry']
        entries.is_a?(Array) ? entries : []
      end

      def feed_link(entry)
        return unless entry.is_a?(Hash) && entry['title'].is_a?(Hash)

        title = entry['title']['$t']
        return unless title.is_a?(String) && !TitleValidator.blank?(title)

        url = alternate_url(entry, require_post_path: true)
        IrasutoLink.new(title: title, show_url: url) if url
      end

      def search_url(query)
        "#{SITE_ORIGIN}/search?q=#{CGI.escape query}"
      end

      def validate_input_url(url)
        uri = URI.parse(url)
        return if Modules::HasDocumentFetcher.trusted_page_origin?(uri)

        raise ArgumentError, 'Untrusted Irasutoya page URL'
      rescue URI::Error
        raise ArgumentError, 'Invalid Irasutoya page URL', cause: nil
      end

      def fetch_feed(index)
        BloggerFeedClient.get('start-index' => index, 'max-results' => 1, 'alt' => 'json-in-script')
      end

      def load_initial_random_post(url)
        load_detail(url) if url
      rescue PageLoader::InvalidDetailPageError
        nil
      rescue OpenURI::HTTPError => e
        raise unless Modules::HasDocumentFetcher.missing_post_status?(e.io.status.first)

        nil
      end

      def load_refreshed_random_post(stale_count)
        entry, = random_entry(stale_count: stale_count)
        url = alternate_url(entry) or raise 'Illustration feed has no usable post URL'
        load_detail(url)
      end

      def alternate_url(entry, require_post_path: false)
        links = entry&.[]('link')
        return nil unless links.is_a?(Array)

        link = links.find do |candidate|
          next unless candidate.is_a?(Hash) && candidate['rel'] == 'alternate'

          trusted_feed_url?(candidate['href'], require_post_path: require_post_path)
        end
        link&.fetch('href')
      end

      def trusted_feed_url?(url, require_post_path:)
        return false unless url.is_a?(String)

        uri = URI.parse(url)
        return false unless Modules::HasDocumentFetcher.trusted_page_origin?(uri)

        path = uri.path.to_s
        return %r{\A/[0-9]{4}/(?:0[1-9]|1[0-2])/[^/]+\.html\z}.match?(path) if require_post_path

        !%r{\A(?:/?|/search(?:/.*)?)\z}.match?(path)
      rescue URI::Error
        false
      end

      def random_entry(stale_count: nil)
        count, first_feed = FEED_COUNT_CACHE.fetch(stale_count: stale_count, fetch: -> { fetch_feed_count })
        raise 'Illustration feed has no entries' if count.zero?

        index = Random.rand(count) + 1
        feed = index == 1 && first_feed ? first_feed : fetch_feed(index)
        entry = feed_entries(feed).first
        [entry.is_a?(Hash) ? entry : nil, count]
      end

      def fetch_feed_count
        feed = fetch_feed(1)
        value = feed.dig('openSearch$totalResults', '$t')
        unless value.is_a?(String) && /\A[0-9]+\z/.match?(value)
          raise ArgumentError, "invalid value for Integer(): #{value.inspect}"
        end

        [Integer(value, 10), feed]
      end
    end

    private

    def image_url_at(index)
      @image_urls.fetch(index)
    rescue IndexError, RangeError
      raise ArgumentError, "No image at index #{index}"
    end

    def stream_image(url, file, deadline)
      bytes = ResponseFetcher.stream(url, max_bytes: MAX_IMAGE_BYTES, deadline: deadline) do |chunk|
        file.write(chunk)
      end
      raise IOError, 'Image response body is empty' if bytes.zero?
      raise IOError, 'Image response body is not a supported image' unless ImageValidator.valid?(file, bytes)

      file.flush
      bytes
    end
  end
end
