# frozen_string_literal: true

require 'irasutoya/image_url_validator'
require 'irasutoya/modules/dual_level'
require 'irasutoya/title_validator'

module Irasutoya
  module Modules
    module HasListPageParser
      include Irasutoya::Modules::DualLevel

      module Methods
        def parse_list_page(document:)
          list_page_cards(document: document).to_a
        end

        def parse_next_page_href(document:)
          document.at_css('a.blog-pager-older-link[href]')&.[]('href')
        end

        private

        def listing_callbacks(lazy: false)
          {
            fetch: ->(url) { fetch_page_and_parse(url) },
            parse: ->(document:) { lazy ? list_page_entries(document: document) : parse_list_page(document: document) },
            next_page_href: ->(document:) { parse_next_page_href(document: document) }
          }
        end

        def list_page_entries(document:)
          return parse_list_page(document: document) unless method(:parse_list_page).owner == Methods

          list_page_cards(document: document)
        end

        def list_page_cards(document:)
          document.css('.box').lazy.filter_map { |box| PrivateMethods.parse_card(box: box) }
        end
      end

      module PrivateMethods
        class << self
          def parse_card(box:)
            title_link, destination_link = card_links(box: box)
            title = title_link&.text
            show_url = destination_link&.[]('href')
            return if TitleValidator.blank?(title.to_s) || show_url.to_s.strip.empty?

            { title: title, show_url: show_url, thumbnail_url: thumbnail_url_from(box: box) }
          end

          def thumbnail_url_from(box:)
            script = box.at_css('.boxim a script')
            thumbnail_call = %r{\bdocument\.write\(\s*bp_thumbnail_resize\(\s*(["'])((?i:https?)://[^"'\s\\]+)\1\s*,}
            url = script&.text&.[](thumbnail_call, 2)
            url if url && ImageUrlValidator.usable?(URI.parse(url))
          rescue URI::InvalidURIError
            nil
          end

          private

          def card_links(box:)
            heading_link = box.at_css('.boxmeta h2 a')
            return [heading_link, heading_link] if heading_link

            anchors = box.css('a')
            [anchors[1], anchors.first]
          end
        end
      end
    end
  end
end
