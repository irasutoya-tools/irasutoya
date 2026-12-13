# frozen_string_literal: true

require_relative 'image_validator'

module Irasutoya
  autoload :ImageStaging, 'irasutoya/image_staging'
  autoload :WindowsImageStaging, 'irasutoya/windows_image_staging'

  class Irasuto
    include Modules::HasDocumentFetcher
    include Modules::HasListPageParser
    include Modules::HasShowPageParser

    MAX_FEED_BYTES = 1024 * 1024
    DEFAULT_RECENT_LIMIT = 10
    MAX_RECENT_LIMIT = 100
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
      url = @image_urls.fetch(index) { raise ArgumentError, "No image at index #{index}" }
      destination = File.realdirpath(path)
      return download_windows_image(url, destination) if Gem.win_platform?

      ImageStaging.publish(destination) do |file|
        with_fetch_timeout { |deadline| stream_image(url, file, deadline) }
      end
    end

    class << self
      def recent(limit: DEFAULT_RECENT_LIMIT)
        unless limit.is_a?(Integer) && limit.between?(1, MAX_RECENT_LIMIT)
          raise ArgumentError, "limit must be an integer between 1 and #{MAX_RECENT_LIMIT}"
        end

        with_fetch_timeout do
          feed_entries(summary_feed(limit)).first(limit).filter_map { |entry| feed_link(entry) }
        end
      end

      def each_published_between(from:, until:, max_pages: PageLoader::DEFAULT_MAX_PAGES, &block)
        # Ruby accepts the keyword but reserves its name in expressions.
        end_date = binding.local_variable_get(:until)
        unless block
          # rubocop:disable-next Lint/ToEnumArguments
          return enum_for(:each_published_between, from: from, until: end_date, max_pages: max_pages)
        end

        unless max_pages.is_a?(Integer) && max_pages.positive?
          raise ArgumentError, 'max_pages must be a positive integer'
        end

        each_publication_link(publication_window(from, end_date), max_pages, &block)
      end

      def random
        with_fetch_timeout do
          entry, count = random_entry
          load_initial_random_post(alternate_url(entry)) || load_refreshed_random_post(count)
        end
      end

      def search(query:, page: 0)
        with_fetch_timeout do
          PageLoader.load_list(search_url(query), page: page, **listing_callbacks)
        end
      end

      def each_search_result(query:, max_pages: PageLoader::DEFAULT_MAX_PAGES, &block)
        return enum_for(:each_search_result, query: query, max_pages: max_pages) unless block

        PageLoader.each_list_link(search_url(query), max_pages: max_pages, **listing_callbacks(lazy: true), &block)
      end

      private

      def summary_feed(limit, pagination = '')
        url = "https://www.irasutoya.com/feeds/posts/summary?max-results=#{limit}&orderby=published&alt=json"
        body, = ResponseFetcher.get(url + pagination, max_bytes: MAX_FEED_BYTES, follow_redirects: false)
        decode_feed(body)
      end

      def decode_feed(json)
        payload = JSON.parse(json)
        feed = payload['feed'] if payload.is_a?(Hash)
        return feed if feed.is_a?(Hash)

        raise TypeError, 'Malformed Blogger response: expected a feed object'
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
        unless [first_date, end_date].all? { |date| calendar_date?(date) } && first_date < end_date
          raise ArgumentError, 'from and until must be Dates with from before until'
        end

        japan_midnight(first_date)...japan_midnight(end_date)
      end

      def calendar_date?(date)
        date.is_a?(Date) && !date.is_a?(DateTime) # steep:ignore DeprecatedReference
      end

      def japan_midnight(date)
        DateTime.iso8601("#{date}T00:00:00+09:00").to_time # steep:ignore DeprecatedReference
      end

      def publication_feed(window, index)
        # DateTime preserves the calendar used to construct historical bounds.
        query = URI.encode_www_form(
          'published-min' => window.begin.getlocal('+00:00').to_datetime.iso8601,
          'published-max' => window.end.getlocal('+00:00').to_datetime.iso8601,
          'start-index' => index
        )
        with_fetch_timeout { summary_feed(MAX_RECENT_LIMIT, "&#{query}") }
      end

      def publication_link(entry, window)
        published = entry['published'] if entry.is_a?(Hash)
        timestamp = published['$t'] if published.is_a?(Hash)
        return unless timestamp.is_a?(String)

        # Preserve strict RFC 3339 parsing, including rejection of invalid calendar dates.
        published_at = DateTime.rfc3339(timestamp).to_time # steep:ignore DeprecatedReference
        return unless window.cover?(published_at)

        feed_link(entry)
      rescue ArgumentError
        nil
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
        return unless title.is_a?(String) && !title.strip.empty?

        url = alternate_url(entry, require_post_path: true)
        IrasutoLink.new(title: title, show_url: url) if url
      end

      def search_url(query)
        "https://www.irasutoya.com/search?q=#{CGI.escape query}"
      end

      def validate_input_url(url)
        uri = URI.parse(url)
        return if Modules::HasDocumentFetcher.trusted_page_origin?(uri)

        raise ArgumentError, 'Untrusted Irasutoya page URL'
      rescue URI::Error
        raise ArgumentError, 'Invalid Irasutoya page URL'
      end

      def fetch_feed(index)
        url = "https://www.irasutoya.com/feeds/posts/summary?start-index=#{index}&max-results=1&alt=json-in-script"
        body, = ResponseFetcher.get(url, max_bytes: MAX_FEED_BYTES, follow_redirects: false)
        decode_feed(jsonp_payload(body))
      end

      def jsonp_payload(body)
        opening = body.index('{')
        closing = body.rindex('}')
        payload = body[opening..closing] if opening && closing && opening < closing
        return payload if payload

        raise TypeError, 'no implicit conversion of nil into String'
      end

      def load_initial_random_post(url)
        load_detail(url) if url
      rescue PageLoader::InvalidDetailPageError
        nil
      rescue OpenURI::HTTPError => e
        raise unless %w[404 410].include?(e.io.status.first)

        nil
      end

      def load_refreshed_random_post(stale_count)
        entry, = random_entry(stale_count: stale_count)
        url = alternate_url(entry) or raise 'Illustration feed has no usable post URL'
        load_detail(url)
      end

      def load_detail(url)
        PageLoader.load_detail(
          url,
          fetch: ->(page_url) { fetch_page_and_parse(page_url) },
          parse: method(:parse_show_page)
        )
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
        count = Integer(feed.dig('openSearch$totalResults', '$t'), 10)
        [count, feed]
      end
    end

    private

    def download_windows_image(url, destination)
      check_windows_destination(destination)
      WindowsImageStaging.publish(destination) do |file|
        bytes = with_fetch_timeout { |deadline| stream_image(url, file, deadline) }
        check_windows_destination(destination)
        bytes
      end
    end

    def check_windows_destination(path)
      return if File.lstat(path).file?

      raise ArgumentError, 'Image download destination must be a regular file'
    rescue Errno::ENOENT
      nil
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
