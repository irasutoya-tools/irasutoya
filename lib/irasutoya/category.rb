# frozen_string_literal: true

require_relative 'traversal_limit'

module Irasutoya
  class Category
    include Modules::HasDocumentFetcher
    include Modules::HasListPageParser

    attr_reader :list_url, :title

    def initialize(title:, list_url:)
      @title = title
      @list_url = list_url
    end

    class << self
      def all
        homepage_url = SITE_ORIGIN.to_s
        document = PageLoader.fetch_document(homepage_url, fetch: ->(page_url) { fetch_page_and_parse(page_url) })
        page_url = PageLoader.effective_url(document, homepage_url)
        categories = category_hrefs(document).filter_map { |href| from_href(page_url, href) }
        categories.uniq { |category| Modules::HasDocumentFetcher.trusted_request_url(category.list_url) }
      end

      def from_href(page_url, href, title: nil)
        href = normalize_href(href.to_s)
        return unless href

        url = URI.join(page_url.to_s, href)
        return unless Modules::HasDocumentFetcher.trusted_page_origin?(url)

        label = url.path.to_s[%r{\A/search/label/([^/]+)\z}, 1]
        return unless label

        title ||= decode_label(label)
        new(title: title, list_url: url.to_s) if title
      rescue URI::Error
        nil
      end

      private

      def normalize_href(href)
        return unless href.encoding.ascii_compatible? && href.valid_encoding?
        return if href.include?("\0")

        href = href.strip
        href unless href.empty?
      end

      def decode_label(label)
        title = URI.decode_uri_component(label, Encoding::UTF_8)
        title if title.valid_encoding?
      end

      def category_hrefs(document)
        widget = document.css('#sidebar-wrapper .widget').find { |item| item.search('h2').text == '詳細カテゴリー' }
        return [] unless widget

        widget.css('a').filter_map { |anchor| anchor['href'] }
      end
    end

    def fetch_irasuto_links
      PageLoader.load_list(list_url, **listing_callbacks)
    end

    def each_irasuto_link(max_pages: TraversalLimit::DEFAULT_MAX_PAGES, &block)
      return enum_for(:each_irasuto_link, max_pages: max_pages) unless block

      PageLoader.each_list_link(list_url, max_pages: max_pages, **listing_callbacks(lazy: true), &block)
    end
  end
end
