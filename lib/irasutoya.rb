# frozen_string_literal: true

require 'irasutoya/http_transport'
require 'irasutoya/redirect_follower'
require 'irasutoya/modules'
require 'irasutoya/response_fetcher'
require 'irasutoya/page_loader'

require 'irasutoya/category'
require 'irasutoya/feed_count_cache'
require 'irasutoya/irasuto'
require 'irasutoya/irasuto_link'
require 'irasutoya/version'
require 'uri'
require 'cgi'
require 'json'
require 'open-uri'
require 'net/http'
require 'nokogiri'

module Irasutoya
  SITE_ORIGIN = URI::HTTPS.build(host: 'www.irasutoya.com').freeze
  private_constant :SITE_ORIGIN
end
