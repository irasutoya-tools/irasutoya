# frozen_string_literal: true

require 'tempfile'
require 'zlib'

module Irasutoya
  class Irasuto
    include Modules::HasDocumentFetcher
    include Modules::HasListPageParser
    include Modules::HasShowPageParser

    MAX_FEED_BYTES = 1024 * 1024
    MAX_IMAGE_BYTES = 10 * 1024 * 1024
    MAX_PNG_SCANLINE_BYTES = 80 * 1024 * 1024
    MAX_NATIVE_DECODE_PIXELS = 40 * 1024 * 1024
    MAX_WEBP_CANVAS_PIXELS = 0xffff_ffff
    PNG_CHANNELS = { 0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4 }.freeze
    PNG_BIT_DEPTHS = {
      0 => [1, 2, 4, 8, 16].freeze, 2 => [8, 16].freeze, 3 => [1, 2, 4, 8].freeze,
      4 => [8, 16].freeze, 6 => [8, 16].freeze
    }.freeze
    # Each Adam7 pass specifies the starting column and row, then the column and row strides.
    # @type var adam7_passes: Array[[Integer, Integer, Integer, Integer]]
    adam7_passes = [
      [0, 0, 8, 8], [4, 0, 8, 8], [0, 4, 4, 8], [2, 0, 4, 4],
      [0, 2, 2, 4], [1, 0, 2, 2], [0, 1, 1, 2]
    ]
    PNG_ADAM7_PASSES = adam7_passes.each(&:freeze).freeze
    private_constant :MAX_PNG_SCANLINE_BYTES, :MAX_NATIVE_DECODE_PIXELS, :MAX_WEBP_CANVAS_PIXELS,
                     :PNG_CHANNELS, :PNG_BIT_DEPTHS, :PNG_ADAM7_PASSES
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

    def resolve_download_destination(path)
      destination = File.realdirpath(path)
      regular_download_destination?(destination)
      destination
    end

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

      return jpeg_valid?(file) if header.start_with?("\xff\xd8\xff".b)
      return gif_valid?(file) if header.match?(/\AGIF8[79]a/n)
      return false unless header.start_with?("\x89PNG\r\n\x1a\n".b)

      png_valid?(file, header, bytes - 12)
    end

    def png_valid?(file, header, end_offset)
      return false unless header.end_with?("\x00\x00\x00\x0dIHDR".b)

      file.seek(end_offset)
      return false unless file.read(12) == "\x00\x00\x00\x00IEND\xae\x42\x60\x82".b

      file.seek(16)
      ihdr = read_png_chunk_payload(file, 13, 'IHDR')
      return false unless ihdr

      passes = png_scanline_layout(ihdr)
      return false if passes.empty?

      png_data_chunks_valid?(file, end_offset, passes, ihdr)
    end

    def png_scanline_layout(ihdr)
      fields = ihdr.unpack('NNCCCCC') # : [Integer, Integer, Integer, Integer, Integer, Integer, Integer]
      width, height, depth, color, compression, filter, interlace = fields
      return [] unless [width, height].all? { |dimension| dimension.between?(1, 0x7fff_ffff) }
      return [] unless [compression, filter] == [0, 0] && [0, 1].include?(interlace)
      return [] unless PNG_BIT_DEPTHS.fetch(color, []).include?(depth)

      bits_per_pixel = depth * PNG_CHANNELS.fetch(color)
      return [[png_scanline_stride(width, bits_per_pixel), height, width]] if interlace.zero?

      png_adam7_layout(width, height, bits_per_pixel)
    end

    def png_adam7_layout(width, height, bits_per_pixel)
      PNG_ADAM7_PASSES.filter_map do |x, y, dx, dy|
        columns = (width - x + dx - 1) / dx
        rows = (height - y + dy - 1) / dy
        [png_scanline_stride(columns, bits_per_pixel), rows, columns] if columns.positive? && rows.positive?
      end
    end

    def png_scanline_stride(columns, bits_per_pixel)
      1 + (((columns * bits_per_pixel) + 7) / 8)
    end

    def png_data_chunks_valid?(file, end_offset, passes, ihdr)
      first_idat, palette_entries = read_png_first_idat(file, end_offset, ihdr)
      return false unless first_idat
      return false if ihdr.getbyte(9) == 3 && !palette_entries

      indexed_rows = png_indexed_rows(ihdr, passes, palette_entries)
      png_scanlines_valid?(file, end_offset, first_idat, passes, indexed_rows)
    end

    def png_scanlines_valid?(file, end_offset, first_idat, passes, indexed_rows)
      size = passes.sum { |stride, rows, _columns| stride * rows }
      return false if size > MAX_PNG_SCANLINE_BYTES

      png_inflate_valid?(file, end_offset, first_idat, size) do |chunk, total_out|
        total_out <= size && png_filters_valid?(chunk, total_out - chunk.bytesize, passes) &&
          (!indexed_rows || indexed_rows.valid_chunk?(chunk))
      end
    end

    def png_inflate_valid?(file, end_offset, first_idat, size)
      inflater = Zlib::Inflate.new
      valid_chunks = read_png_data_chunks?(file, end_offset, first_idat) do |data|
        next if inflater.finished?

        inflater.inflate(data) { |chunk| return false unless yield(chunk, inflater.total_out) }
      end
      valid_chunks && inflater.finished? && inflater.total_out == size
    rescue Zlib::Error
      false
    ensure
      inflater&.close
    end

    def png_indexed_rows(ihdr, passes, palette_entries)
      depth = ihdr.getbyte(8).to_i
      return unless ihdr.getbyte(9) == 3 && palette_entries && palette_entries < (1 << depth)

      PngIndexedRows.new(passes, depth, palette_entries)
    end

    def png_filters_valid?(decoded, offset, passes)
      pass_start = -offset
      passes.all? do |stride, rows, _columns|
        pass_end = pass_start + (stride * rows)
        valid = png_pass_filters_valid?(decoded, pass_start, pass_end, stride)
        pass_start = pass_end
        valid
      end
    end

    def png_pass_filters_valid?(decoded, pass_start, pass_end, stride)
      # Offsets are relative to the current output chunk.
      first_filter = pass_start.negative? ? pass_start % stride : pass_start
      last_byte = [pass_end, decoded.bytesize].min.to_i - 1
      first_filter.step(last_byte, stride).all? { |position| decoded.getbyte(position)&.between?(0, 4) }
    end

    def read_png_first_idat(file, end_offset, ihdr)
      palette_entries = nil # : Integer?
      while file.pos < end_offset
        type, data = read_png_data_chunk(file, end_offset)
        return unless data
        return [data, palette_entries] if type == 'IDAT'

        next unless type == 'PLTE'

        return if palette_entries || !png_palette_size_valid?(data.bytesize, ihdr)

        palette_entries = data.bytesize / 3
      end
      nil
    end

    def read_png_data_chunks?(file, end_offset, first_idat, &)
      yield first_idat
      read_png_remaining_data_chunks?(file, end_offset, &)
    end

    def read_png_remaining_data_chunks?(file, end_offset)
      idat_end = file.pos
      while (offset = file.pos) < end_offset
        type, data = read_png_data_chunk(file, end_offset)
        return false if !data || type == 'PLTE'
        next unless type == 'IDAT'
        return false unless idat_end == offset

        yield data
        idat_end = file.pos
      end
      true
    end

    def png_palette_size_valid?(size, ihdr)
      color = ihdr.getbyte(9)
      return false unless [2, 3, 6].include?(color)

      max_entries = color == 3 ? 1 << ihdr.getbyte(8).to_i : 256
      size.between?(3, max_entries * 3) && (size % 3).zero?
    end

    def read_png_data_chunk(file, end_offset)
      header = file.read(8).to_s
      length = header.unpack1('N')
      type = header.byteslice(4, 4)
      return unless length.is_a?(Integer)
      return unless type&.match?(/\A(?:[a-z][A-Za-z]{3}|PLTE|IDAT)\z/n)
      return if file.pos + length + 4 > end_offset

      data = read_png_chunk_payload(file, length, type)
      [type, data] if data
    end

    def read_png_chunk_payload(file, length, type)
      data = file.read(length).to_s
      expected_crc = file.read(4).to_s.unpack1('N')
      data if data.bytesize == length && Zlib.crc32(data, Zlib.crc32(type)) == expected_crc
    end

    def webp_valid?(file, header, bytes)
      return false unless header.byteslice(4, 4) == [bytes - 8].pack('V')

      file.seek(12)
      return webp_chunks_valid?(file, bytes) unless header.end_with?('VP8X')

      webp_extended_valid?(file, bytes)
    end

    def webp_extended_valid?(file, bytes)
      chunk = read_webp_chunk(file, bytes)
      return false unless chunk && chunk[1] == 10

      extended = file.read(10).to_s
      canvas = webp_dimensions(extended, 4)
      return false if canvas[0] * canvas[1] > MAX_WEBP_CANVAS_PIXELS

      return webp_animation_valid?(file, bytes, canvas) if extended.getbyte(0).to_i.anybits?(2)

      webp_chunks_valid?(file, bytes, dimensions: canvas)
    end

    def webp_chunks_valid?(file, end_offset, dimensions: nil)
      has_image = false
      while file.pos < end_offset
        image = webp_chunk_result(file, end_offset, dimensions)
        return false if image == false || (has_image && image == true)

        has_image ||= image == true
      end
      has_image
    end

    def webp_chunk_result(file, end_offset, dimensions)
      chunk = read_webp_chunk(file, end_offset)
      return false unless chunk

      type, length, payload_end = chunk
      return webp_alpha_frame_valid?(file, length, end_offset, dimensions) if type == 'ALPH'

      image = webp_image_chunk?(file, type, length, dimensions)
      file.seek(payload_end + (length % 2))
      image
    end

    def webp_alpha_frame_valid?(file, length, end_offset, dimensions)
      return false if length <= 1

      alpha = file.read(length).to_s
      file.seek(length % 2, IO::SEEK_CUR)
      frame = read_webp_reconstruction_chunk(file, end_offset)
      return false unless frame && frame[0] == 'VP8 '

      _, frame_length, frame_end = frame
      valid = webp_vp8_valid?(file, frame_length, alpha: alpha, dimensions: dimensions)
      file.seek(frame_end + (frame_length % 2))
      valid
    end

    def read_webp_reconstruction_chunk(file, end_offset)
      while (chunk = read_webp_chunk(file, end_offset))
        type, length, payload_end = chunk
        return chunk if ['VP8X', 'ICCP', 'ANIM', 'ANMF', 'ALPH', 'VP8 ', 'VP8L'].include?(type)

        file.seek(payload_end + (length % 2))
      end
      nil
    end

    def webp_image_chunk?(file, type, length, dimensions)
      case type
      when 'VP8 ' then webp_vp8_valid?(file, length, dimensions: dimensions)
      when 'VP8L' then webp_vp8l_valid?(file, length, dimensions)
      when 'VP8X', 'ANIM', 'ANMF' then false
      end
    end

    def webp_vp8_valid?(file, length, alpha: nil, dimensions: nil)
      return false if length <= 10

      payload = file.read(length).to_s
      return false unless payload.byteslice(3, 3) == "\x9d\x01\x2a".b

      return false unless webp_vp8_frame_tag_valid?(payload.unpack1('V').to_i, length - 10)

      width, height = webp_vp8_dimensions(payload)
      return false if dimensions && dimensions != [width, height]

      chunks = webp_chunk('VP8 ', payload)
      chunks = webp_alpha_chunks(width, height, alpha) + chunks if alpha
      webp_image_data_valid?(chunks, width, height)
    end

    def webp_vp8_dimensions(payload)
      [payload.unpack1('v', offset: 6).to_i & 0x3fff, payload.unpack1('v', offset: 8).to_i & 0x3fff]
    end

    def webp_vp8_frame_tag_valid?(frame_tag, payload_size)
      return false unless (frame_tag & 0x11) == 0x10 && ((frame_tag >> 1) & 7) <= 3

      ((frame_tag & 0xffffff) >> 5).between?(1, payload_size - 1)
    end

    def webp_vp8l_valid?(file, length, dimensions)
      return false if length <= 5

      payload = file.read(length).to_s
      flags = webp_vp8l_flags(payload)
      return false unless flags

      width = (flags & 0x3fff) + 1
      height = ((flags >> 14) & 0x3fff) + 1
      return false if dimensions && dimensions != [width, height]

      webp_image_data_valid?(webp_chunk('VP8L', payload), width, height)
    end

    def webp_alpha_chunks(width, height, alpha)
      canvas = [width - 1, height - 1].map { |dimension| [dimension].pack('V').byteslice(0, 3) }.join
      webp_chunk('VP8X', "\x10\0\0\0#{canvas}") + webp_chunk('ALPH', alpha)
    end

    def webp_chunk(type, payload)
      length = payload.bytesize
      "#{type}#{[length].pack('V')}#{payload}#{"\0" if length.odd?}"
    end

    def webp_image_data_valid?(chunks, width, height)
      return false unless (width * height).between?(1, MAX_NATIVE_DECODE_PIXELS)

      return true unless load_webp_decoder

      WebPDecoder.valid?("RIFF#{[4 + chunks.bytesize].pack('V')}WEBP#{chunks}", width, height)
    end

    def load_webp_decoder
      require 'irasutoya/webp_decoder'
      true
    rescue LoadError
      false
    end

    def webp_vp8l_flags(payload)
      signature, flags = payload.unpack('CV')
      return unless signature == 0x2f && flags.is_a?(Integer) && (flags >> 29).zero?

      flags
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

    def webp_animation_valid?(file, end_offset, canvas)
      has_control = false
      has_frame = false
      while file.pos < end_offset
        result = webp_animation_chunk(file, end_offset, canvas, has_control)
        return false unless result
        return false if has_control && result == :control

        has_control ||= result == :control
        has_frame ||= result == :frame
      end
      has_frame
    end

    def webp_animation_chunk(file, end_offset, canvas, has_control)
      chunk = read_webp_chunk(file, end_offset)
      return unless chunk

      _, length, payload_end = chunk
      result = webp_animation_chunk_type(file, chunk, canvas, has_control)
      file.seek(payload_end + (length % 2))
      result
    end

    def webp_animation_chunk_type(file, chunk, canvas, has_control)
      type, length, payload_end = chunk
      return :control if type == 'ANIM' && length == 6
      return :frame if type == 'ANMF' && has_control && webp_frame_valid?(file, length, payload_end, canvas)
      return if ['ANIM', 'ANMF', 'VP8X', 'ALPH', 'VP8 ', 'VP8L'].include?(type)

      :metadata
    end

    def webp_frame_valid?(file, length, payload_end, canvas)
      return false if length <= 16

      frame = file.read(16).to_s
      x = webp_uint24(frame, 0) * 2
      y = webp_uint24(frame, 3) * 2
      width, height = webp_dimensions(frame, 6)
      return false if x + width > canvas[0] || y + height > canvas[1]

      webp_chunks_valid?(file, payload_end, dimensions: [width, height])
    end

    def webp_dimensions(data, offset)
      [webp_uint24(data, offset) + 1, webp_uint24(data, offset + 3) + 1]
    end

    def webp_uint24(data, offset)
      data.byteslice(offset, 3).to_s.ljust(4, "\0").unpack1('V').to_i
    end

    def jpeg_valid?(file)
      file.seek(2)
      frame = read_jpeg_frame(file)
      return false unless frame && jpeg_scans_valid?(file)

      marker, precision = frame
      return true unless precision == 8 && [0xc0, 0xc1, 0xc2, 0xc9, 0xca].include?(marker)

      jpeg_decode_valid?(file, marker)
    end

    def jpeg_decode_valid?(file, marker)
      begin
        require 'irasutoya/jpeg_decoder'
      rescue LoadError
        return true
      end

      file.rewind
      JPEGDecoder.valid?(file.read.to_s, scalable: [0xc0, 0xc1, 0xc2].include?(marker))
    end

    def read_jpeg_frame(file)
      while (marker = read_jpeg_marker(file))
        return if marker == 0xda

        segment = read_jpeg_segment(file, marker)
        return unless segment
        return jpeg_frame_valid?(segment) ? [marker, segment.getbyte(0).to_i] : nil if jpeg_frame_marker?(marker)
      end
      nil
    end

    def jpeg_scans_valid?(file)
      # @type var marker: Integer?
      marker = read_jpeg_marker(file)
      has_scan = false
      while marker && marker != 0xd9
        segment = read_jpeg_segment(file, marker)
        return false unless segment

        has_scan = true if marker == 0xda
        marker = jpeg_segment_following_marker(file, marker, segment)
      end
      has_scan && marker == 0xd9 && file.eof?
    end

    def jpeg_segment_following_marker(file, marker, segment)
      return nil if jpeg_frame_marker?(marker) && !jpeg_frame_valid?(segment)
      return read_jpeg_marker(file) unless marker == 0xda

      read_jpeg_scan(file) if jpeg_scan_header_valid?(segment)
    end

    def read_jpeg_marker(file)
      jpeg_marker_code(file) if file.getbyte == 0xff
    end

    def jpeg_marker_code(file)
      # @type var marker: Integer?
      marker = file.getbyte
      marker = file.getbyte while marker == 0xff
      marker
    end

    def read_jpeg_segment(file, marker)
      return ''.b if marker == 0x01 # TEM is a standalone marker.
      return unless (0xc0..0xcf).cover?(marker) || (0xda..0xfe).cover?(marker)

      length = file.read(2).to_s.unpack1('n')
      return unless length.is_a?(Integer) && length >= 2

      segment = file.read(length - 2).to_s
      segment if segment.bytesize == length - 2
    end

    def jpeg_frame_marker?(marker)
      (0xc0..0xcf).cover?(marker) && ![0xc4, 0xc8, 0xcc].include?(marker)
    end

    def jpeg_frame_valid?(segment)
      return false if segment.bytesize < 6

      components = segment.getbyte(5).to_i
      height = segment.unpack1('@1n').to_i
      width = segment.unpack1('@3n').to_i

      (width * height).between?(1, MAX_NATIVE_DECODE_PIXELS) &&
        components.positive? && segment.bytesize == 6 + (3 * components)
    end

    def jpeg_scan_header_valid?(segment)
      components = segment.getbyte(0)
      !!(components&.positive? && segment.bytesize == 4 + (2 * components))
    end

    def read_jpeg_scan(file)
      has_data = false
      while (byte = file.getbyte)
        if byte == 0xff
          marker = jpeg_marker_code(file)
          next if (0xd0..0xd7).cover?(marker)
          return has_data ? marker : nil unless marker&.zero?
        end
        has_data = true
      end
      nil
    end

    def gif_valid?(file)
      file.seek(6)
      screen = file.read(7).to_s
      return false unless screen.bytesize == 7

      width, height = screen.unpack('v2')
      flags = screen.getbyte(4)
      global_entries = gif_color_table_entries(file, flags.to_i)
      return false unless global_entries

      gif_blocks_valid?(file, width.to_i, height.to_i, global_entries)
    end

    def gif_blocks_valid?(file, screen_width, screen_height, global_entries) # rubocop:disable Metrics/MethodLength
      has_image = false
      loop do
        case file.getbyte
        when 0x21 then return false unless gif_extension_valid?(file)
        when 0x2c
          return false unless gif_image_valid?(file, screen_width, screen_height, global_entries)

          has_image = true
        when 0x3b then return has_image && file.eof?
        else return false
        end
      end
    end

    def gif_extension_valid?(file)
      !!(file.getbyte && gif_sub_blocks_valid?(file))
    end

    def gif_image_valid?(file, screen_width, screen_height, global_entries)
      descriptor = file.read(9).to_s
      flags = descriptor.getbyte(8)
      return false unless flags

      local_entries = gif_color_table_entries(file, flags)
      return false unless local_entries

      palette_entries = local_entries.nonzero? || global_entries

      pixel_count = gif_frame_pixel_count(descriptor, screen_width, screen_height)
      pixel_count.positive? && gif_image_data_valid?(file, pixel_count, palette_entries)
    end

    def gif_frame_pixel_count(descriptor, screen_width, screen_height)
      left = descriptor.unpack1('v').to_i
      top = descriptor.unpack1('@2v').to_i
      width = descriptor.unpack1('@4v').to_i
      height = descriptor.unpack1('@6v').to_i
      return 0 if left + width > screen_width || top + height > screen_height

      width * height
    end

    def gif_image_data_valid?(file, pixel_count, palette_entries)
      code_size = file.getbyte
      return false unless code_size && (2..8).cover?(code_size)

      data = ''.b
      gif_sub_blocks_valid?(file) { |block| data << block } &&
        GifLzwValidator.new(data, code_size, pixel_count, palette_entries).valid?
    end

    def gif_color_table_entries(file, flags)
      return 0 if flags.nobits?(0x80)

      entries = 2 << (flags & 7)
      size = 3 * entries
      entries if file.read(size).to_s.bytesize == size
    end

    def gif_sub_blocks_valid?(file)
      while (size = file.getbyte)
        return true if size.zero?

        block = file.read(size).to_s
        return false unless block.bytesize == size

        yield block if block_given?
      end
      false
    end

    def replace_download(source, destination)
      mode = existing_file_mode(destination) || (0o666 & ~File.umask)
      File.chmod(mode, source)
      File.rename(source, destination)
    end

    def existing_file_mode(path)
      return unless regular_download_destination?(path)

      File.open(path, File::WRONLY | File::NONBLOCK | File::NOFOLLOW) { |file| file.stat.mode & 0o777 }
    rescue Errno::ENOENT
      nil
    end

    def regular_download_destination?(path)
      return true if File.lstat(path).file?

      raise ArgumentError, 'Image download destination must be a regular file'
    rescue Errno::ENOENT
      false
    end

    class PngIndexedRows
      def initialize(passes, depth, palette_entries)
        @passes = passes.dup
        @depth = depth
        @palette_entries = palette_entries
        @samples_per_byte = 8 / depth
        @mask = (1 << depth) - 1
        start_pass
      end

      def valid_chunk?(chunk)
        chunk.each_byte.all? { |byte| consume_byte?(byte) }
      end

      private

      def start_pass
        @stride, @rows, @columns = @passes.shift || [0, 0, 0]
        @previous = ''.b
        @offset = 0
      end

      def consume_byte?(byte)
        return start_row?(byte) if @offset.zero?

        position = @offset - 1
        decoded = unfilter(byte, position)
        valid = samples_valid?(decoded, position)
        @offset += 1
        next_row if @offset == @stride
        valid
      end

      def start_row?(filter)
        @filter = filter
        @left = @upper_left = 0
        @offset = 1
        true
      end

      def unfilter(byte, position)
        above = @previous.getbyte(position).to_i
        decoded = (byte + predictor(above)) & 255
        # Reuse the previous row as it is consumed, retaining the original upper-left byte.
        @previous.setbyte(position, decoded) if position < @previous.bytesize
        @previous << decoded if position == @previous.bytesize
        @left = decoded
        @upper_left = above
        decoded
      end

      def samples_valid?(byte, position)
        count = [@samples_per_byte, @columns - (position * @samples_per_byte)].min.to_i
        count.times.all? { |sample| ((byte >> (8 - ((sample + 1) * @depth))) & @mask) < @palette_entries }
      end

      def next_row
        @offset = 0
        @rows -= 1
        start_pass if @rows.zero?
      end

      def predictor(above)
        case @filter
        when 1 then @left
        when 2 then above
        when 3 then (@left + above) / 2
        when 4 then paeth(above)
        else 0
        end
      end

      def paeth(above)
        estimate = @left + above - @upper_left
        [@left, above, @upper_left].min_by { |candidate| (estimate - candidate).abs }.to_i
      end
    end
    private_constant :PngIndexedRows

    class GifLzwValidator
      def initialize(data, minimum_width, pixel_count, palette_entries)
        @data = data
        @minimum_width = minimum_width
        @remaining_pixels = pixel_count
        @palette_entries = palette_entries
        @clear_code = 1 << minimum_width
        @end_code = @clear_code + 1
        @lengths = Array.new(@end_code + 1, 1)
        @bit_offset = 0
        reset_dictionary
      end

      def valid?
        while (code = read_code)
          return @remaining_pixels.zero? if code == @end_code

          if code == @clear_code
            reset_dictionary
          else
            return false unless consume_code?(code)
          end
        end
        false
      end

      private

      def reset_dictionary
        @width = @minimum_width + 1
        @next_code = @end_code + 1
        @previous_length = 0
      end

      def read_code
        end_offset = @bit_offset + @width
        return if end_offset > @data.bytesize * 8

        byte, shift = @bit_offset.divmod(8)
        @bit_offset = end_offset
        (read_bits(byte) >> shift) & ((1 << @width) - 1)
      end

      def read_bits(byte)
        @data.getbyte(byte).to_i | (@data.getbyte(byte + 1).to_i << 8) | (@data.getbyte(byte + 2).to_i << 16)
      end

      def consume_code?(code)
        length = code_length(code)
        return false unless length && length <= @remaining_pixels

        @remaining_pixels -= length
        add_entry if @previous_length.positive? && @next_code < 4096
        @previous_length = length
        true
      end

      # Dictionary entries only combine previously validated pixels.
      def code_length(code)
        return if code < @clear_code && code >= @palette_entries

        return @lengths.fetch(code) if code < @next_code
        return @previous_length + 1 if code == @next_code && @previous_length.positive?

        nil
      end

      def add_entry
        @lengths[@next_code] = @previous_length + 1
        @next_code += 1
        @width += 1 if @width < 12 && @next_code == 1 << @width
      end
    end
    private_constant :GifLzwValidator
  end
end
