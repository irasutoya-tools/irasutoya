# frozen_string_literal: true

require 'date'
require 'irasutoya/modules/dual_level'

module Irasutoya
  module Modules
    module HasShowPageParser
      include Irasutoya::Modules::DualLevel

      def self.parse_detail(parser, document, url)
        previous_context = Thread.current[:irasutoya_detail_page]
        Thread.current[:irasutoya_detail_page] = [document, url]
        accepts_url = parser.parameters.any? do |kind, name|
          kind == :keyrest || (%i[key keyreq].include?(kind) && name == :url)
        end
        return parser.call(document: document) unless accepts_url

        parser.call(document: document, url: url)
      ensure
        Thread.current[:irasutoya_detail_page] = previous_context
      end

      module Methods
        def parse_show_page(document:, url: PrivateMethods.base_url(document))
          post = document.at_css('.post')
          return { title: '', description: '', image_urls: [], categories: [], published_on: nil } unless post

          {
            title: post.at_css('.title h2')&.text.to_s.strip,
            description: post.css('.entry .separator').last&.text.to_s.strip,
            image_urls: PrivateMethods.image_urls_from(post: post, url: url),
            categories: PrivateMethods.categories_from(post: post, url: url),
            published_on: PrivateMethods.published_on_from(post: post)
          }
        end

        private

        def load_detail(url)
          parser = method(:parse_show_page)
          PageLoader.load_detail(
            url,
            fetch: ->(page_url) { fetch_page_and_parse(page_url) },
            parse: ->(document:, url:) { HasShowPageParser.parse_detail(parser, document, url) }
          )
        end
      end

      module PrivateMethods
        class << self
          def base_url(document)
            context = Thread.current[:irasutoya_detail_page]
            return context[1] if context && context[0].equal?(document)

            document.url if document.respond_to?(:url)
          end

          def categories_from(post:, url:)
            categories = post.css('.category a[rel~="tag"][href]').filter_map do |anchor|
              category_from(anchor.text.strip, anchor['href'].strip, url)
            end
            categories.uniq { |category| HasDocumentFetcher.trusted_request_url(category.list_url) }
          end

          def image_urls_from(post:, url:)
            post.css('.entry img').filter_map do |img|
              source = img[:src]&.strip
              next if source.nil? || source.empty? || source.start_with?('#')

              resolve_image_url(source, url)
            end
          end

          def published_on_from(post:)
            text = post.at_css('.entry-post-date')&.text.to_s
            match = text.match(%r{(?<!\d)(\d{4})/(\d{2})/(\d{2})(?!\d)})
            return unless match

            year, month, day = match.captures.map(&:to_i)
            Date.new(year, month, day)
          rescue ArgumentError
            nil
          end

          private

          def category_from(title, href, page_url)
            return if title.empty? || href.empty?

            Category.from_href(page_url, href, title: title)
          end

          def resolve_image_url(source, page_url)
            reference = URI.parse(source)
            resolved = reference.absolute? ? reference : URI.join(page_url.to_s, reference)
            return unless resolved.is_a?(URI::HTTP) && !resolved.host.to_s.empty?
            return if one_pixel_blogger_image?(resolved)

            reference.absolute? ? source : resolved.to_s
          rescue URI::Error
            nil
          end

          def one_pixel_blogger_image?(url)
            url.path.to_s.include?('/s1/') &&
              url.host.to_s.match?(/\A(?:blogger\.googleusercontent\.com|\d+\.bp\.blogspot\.com)\z/i)
          end
        end
      end
    end
  end
end
