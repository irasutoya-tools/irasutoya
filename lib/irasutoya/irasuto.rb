# frozen_string_literal: true

require 'tempfile'
require_relative 'access_acl'
require_relative 'image_validator'

module Irasutoya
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
      destination = resolve_download_destination(path)
      Tempfile.create('.irasuto-image-', File.dirname(destination), binmode: true) do |file|
        bytes = with_fetch_timeout { |deadline| stream_image(url, file, deadline) }
        replace_download(file, destination)
        bytes
      end
    end

    class << self
      def recent(limit: DEFAULT_RECENT_LIMIT)
        unless limit.is_a?(Integer) && limit.between?(1, MAX_RECENT_LIMIT)
          raise ArgumentError, "limit must be an integer between 1 and #{MAX_RECENT_LIMIT}"
        end

        with_fetch_timeout do
          recent_entries(limit).first(limit).filter_map { |entry| recent_link(entry) }
        end
      end

      def random
        with_fetch_timeout do
          entry, count = random_entry
          load_initial_random_post(alternate_url(entry)) || load_refreshed_random_post(count)
        end
      end

      def search(query:, page: 0)
        with_fetch_timeout do
          PageLoader.load_list(
            search_url(query),
            page: page,
            fetch: ->(page_url) { fetch_page_and_parse(page_url) },
            parse: ->(document:) { parse_list_page(document: document) },
            next_page_href: ->(document:) { parse_next_page_href(document: document) }
          )
        end
      end

      def each_search_result(query:, max_pages: PageLoader::DEFAULT_MAX_PAGES, &block)
        return enum_for(:each_search_result, query: query, max_pages: max_pages) unless block

        PageLoader.each_list_link(
          search_url(query),
          fetch: ->(page_url) { fetch_page_and_parse(page_url) },
          parse: ->(document:) { list_page_entries(document: document) },
          next_page_href: ->(document:) { parse_next_page_href(document: document) },
          max_pages: max_pages,
          &block
        )
      end

      private

      def recent_entries(limit)
        url = "https://www.irasutoya.com/feeds/posts/summary?max-results=#{limit}&orderby=published&alt=json"
        body, = ResponseFetcher.get(url, max_bytes: MAX_FEED_BYTES, follow_redirects: false)
        entries = JSON.parse(body).fetch('feed')['entry']
        entries.is_a?(Array) ? entries : []
      end

      def recent_link(entry)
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
        payload = body[/{.+}/m] or raise TypeError, 'no implicit conversion of nil into String'
        JSON.parse(payload).fetch('feed')
      end

      def load_initial_random_post(url)
        load_detail(url) if url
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
        [feed.fetch('entry', []).first, count]
      end

      def fetch_feed_count
        feed = fetch_feed(1)
        count = Integer(feed.dig('openSearch$totalResults', '$t'), 10)
        [count, feed]
      end
    end

    private

    def resolve_download_destination(path)
      destination = File.realdirpath(path)
      regular_download_destination?(destination)
      destination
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

    def replace_download(source, destination)
      existing = open_download_destination(destination)
      if existing
        preserve_download_permissions(source, existing)
      else
        apply_new_download_permissions(source, File.dirname(destination))
      end
      source.close
      File.rename(source.path, destination)
    ensure
      existing&.close
    end

    def apply_new_download_permissions(source, directory)
      # Let the filesystem apply the directory's creation policy to an empty file.
      path = File.join(directory, ".irasuto-mode-#{Random.urandom(16).unpack1('H*')}")
      created = false
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o666) do |probe|
        created = true
        AccessACL.preserve(probe, source, probe.stat.mode & 0o777)
      end
    ensure
      File.unlink(path) if created
    end

    def preserve_download_permissions(source, existing)
      stat = existing.stat
      preserve_download_ownership(source.path, stat)
      AccessACL.preserve(existing, source, stat.mode & 0o777)
    end

    def preserve_download_ownership(path, stat)
      replacement = File.stat(path)
      uid = stat.uid if AccessACL::LINUX && replacement.uid != stat.uid
      gid = stat.gid if replacement.gid != stat.gid
      File.chown(uid, gid, path) if uid || gid
    end

    def open_download_destination(path)
      return unless regular_download_destination?(path)

      File.open(path, File::WRONLY | File::NONBLOCK | File::NOFOLLOW)
    rescue Errno::ENOENT
      nil
    end

    def regular_download_destination?(path)
      return true if File.lstat(path).file?

      raise ArgumentError, 'Image download destination must be a regular file'
    rescue Errno::ENOENT
      false
    end
  end
end
