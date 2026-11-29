# frozen_string_literal: true

require 'tempfile'

module Irasutoya
  class Irasuto
    include Modules::HasDocumentFetcher
    include Modules::HasListPageParser
    include Modules::HasShowPageParser

    MAX_FEED_BYTES = 1024 * 1024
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
      Tempfile.create('.irasuto-image-', File.dirname(destination), binmode: true) do |file|
        bytes = with_fetch_timeout { stream_image(url, file) }
        replace_download(file.path, destination)
        bytes
      end
    end

    class << self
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
            parse: ->(document:) { parse_list_page(document: document) }
          )
        end
      end

      def each_search_result(query:, max_pages: PageLoader::DEFAULT_MAX_PAGES, &block)
        return enum_for(:each_search_result, query: query, max_pages: max_pages) unless block

        PageLoader.each_list_link(
          search_url(query),
          fetch: ->(page_url) { fetch_page_and_parse(page_url) },
          parse: ->(document:) { list_page_entries(document: document) },
          max_pages: max_pages,
          &block
        )
      end

      private

      def search_url(query)
        "https://www.irasutoya.com/search?q=#{CGI.escape query}"
      end

      def validate_input_url(url)
        URI.parse(url)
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

      def alternate_url(entry)
        links = entry&.[]('link')
        return nil unless links.is_a?(Array)

        link = links.find do |candidate|
          candidate.is_a?(Hash) && candidate['rel'] == 'alternate' && trusted_feed_url?(candidate['href'])
        end
        link&.fetch('href')
      end

      def trusted_feed_url?(url)
        return false unless url.is_a?(String)

        Modules::HasDocumentFetcher.trusted_page_origin?(URI.parse(url))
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

    def stream_image(url, file)
      bytes = ResponseFetcher.stream(url, max_bytes: MAX_IMAGE_BYTES) { |chunk| file.write(chunk) }
      raise IOError, 'Image response body is empty' if bytes.zero?
      raise IOError, 'Image response body is not a supported image' unless supported_image?(file, bytes)

      file.close
      bytes
    end

    def supported_image?(file, bytes)
      return false if bytes < 16

      file.rewind
      header = file.read(16).to_s
      return webp_valid?(file, header, bytes) if header.match?(/\ARIFF....WEBPVP8[ LX]/mn)

      file.seek(-12, IO::SEEK_END)
      trailer = file.read(12).to_s
      return png_valid?(file, header, trailer, bytes - 12) if header.start_with?("\x89PNG\r\n\x1a\n".b)

      image_format_valid?(header, trailer)
    end

    def png_valid?(file, header, trailer, end_offset)
      return false unless header.end_with?("\x00\x00\x00\x0dIHDR".b)
      return false unless trailer == "\x00\x00\x00\x00IEND\xae\x42\x60\x82".b

      file.seek(33) # PNG signature and complete IHDR chunk
      png_data_chunks_valid?(file, end_offset)
    end

    def png_data_chunks_valid?(file, end_offset)
      idat_end = image_data_bytes = 0
      while (offset = file.pos) < end_offset
        chunk = read_png_data_chunk(file, end_offset)
        return false unless chunk
        next unless chunk[1] == 'IDAT'
        return false unless idat_end.zero? || idat_end == offset

        idat_end = file.pos
        image_data_bytes += chunk[0]
      end
      image_data_bytes.positive?
    end

    def read_png_data_chunk(file, end_offset)
      header = file.read(8).to_s
      length = header.unpack1('N')
      type = header.byteslice(4, 4)
      return unless length.is_a?(Integer) && type&.match?(/\A[A-Za-z]{4}\z/n)
      return if %w[IHDR IEND].include?(type)
      return if file.pos + length + 4 > end_offset

      file.seek(length + 4, IO::SEEK_CUR)
      [length, type]
    end

    def webp_valid?(file, header, bytes)
      return false unless header.byteslice(4, 4) == [bytes - 8].pack('V')

      file.seek(12)
      webp_chunks_valid?(file, bytes, allow_frames: true)
    end

    def webp_chunks_valid?(file, end_offset, allow_frames:)
      has_image = false
      while file.pos < end_offset
        type, length, payload_end = read_webp_chunk(file, end_offset)
        return false unless type && length && payload_end

        image = webp_image_chunk?(file, type, length, payload_end, allow_frames)
        return false if image == false

        has_image ||= image == true
        file.seek(payload_end + (length % 2))
      end
      has_image
    end

    def webp_image_chunk?(file, type, length, payload_end, allow_frames)
      case type
      when 'VP8 ' then length > 10
      when 'VP8L' then length > 5
      when 'VP8X' then length == 10 ? nil : false
      when 'ANMF' then allow_frames && webp_frame_valid?(file, length, payload_end)
      end
    end

    def read_webp_chunk(file, end_offset)
      return if end_offset - file.pos < 8

      header = file.read(8).to_s
      type = header.byteslice(0, 4)
      length = header.unpack1('@4V')
      return unless type && length.is_a?(Integer)

      payload_end = file.pos + length
      return if payload_end + (length % 2) > end_offset

      [type, length, payload_end]
    end

    def webp_frame_valid?(file, length, payload_end)
      return false if length <= 16

      file.seek(16, IO::SEEK_CUR)
      webp_chunks_valid?(file, payload_end, allow_frames: false)
    end

    def image_format_valid?(header, trailer)
      case header
      when /\A\xff\xd8\xff/n then trailer.end_with?("\xff\xd9".b)
      when /\AGIF8[79]a/n then trailer.end_with?(';')
      else false
      end
    end

    def replace_download(source, destination)
      mode = existing_file_mode(destination) || (0o666 & ~File.umask)
      File.chmod(mode, source)
      File.rename(source, destination)
    end

    def existing_file_mode(path)
      stat = File.lstat(path)
      return unless stat.file?

      File.open(path, File::WRONLY | File::NONBLOCK | File::NOFOLLOW) { |file| file.stat.mode & 0o777 }
    rescue Errno::ENOENT
      nil
    end
  end
end
