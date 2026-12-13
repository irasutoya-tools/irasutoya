# frozen_string_literal: true

if ENV['COVERAGE']
  require 'simplecov'
  SimpleCov.cover 'lib/**/*.rb'
  SimpleCov.skip 'lib/irasutoya/windows_decoder_library.rb' unless Gem.win_platform?
  SimpleCov.skip 'lib/irasutoya/windows_image_staging.rb' unless Gem.win_platform?
  SimpleCov.skip 'lib/irasutoya/macos_staging_acl.rb' unless RUBY_PLATFORM.include?('darwin')
  SimpleCov.minimum_coverage line: 97.5
  SimpleCov.start
end

require 'bundler/setup'
require 'irasutoya'
require_relative 'support/ordered_list_results'

module PageFixtures
  def stub_page(filename)
    stub_page_http.tap { |http| stub_html(http, File.read("spec/files/#{filename}")) }
  end

  def stub_html(http, html, path: nil, content_type: 'text/html; charset=UTF-8')
    response = Net::HTTPOK.new('1.1', '200', 'OK')
    response['Content-Type'] = content_type
    allow(response).to receive(:body).and_return(html)
    allow(response).to receive(:read_body).and_yield(html)
    request = allow(http).to receive(:request_get)
    request.with(path) if path
    request.and_yield(response).and_return(response)
  end

  def stub_page_http
    http = Net::HTTP.new('www.irasutoya.com', 443, nil)
    allow(http).to receive(:start) do
      allow(http).to receive(:started?).and_return(true)
      http
    end
    allow(http).to receive(:finish)
    allow(Net::HTTP).to receive(:new).with('www.irasutoya.com', 443, any_args).and_return(http)
    http
  end
end

RSpec.configure do |config|
  config.include PageFixtures

  config.before do
    Irasutoya::Irasuto::FEED_COUNT_CACHE.instance_variable_set(:@cache, nil)
    pool = Irasutoya.const_get(:HttpSessionPool).new
    stub_const('Irasutoya::HTTP_TRANSPORT', pool)
  end

  # Enable flags like --only-failures and --next-failure
  config.example_status_persistence_file_path = '.rspec_status'

  # Disable RSpec exposing methods globally on `Module` and `main`
  config.disable_monkey_patching!

  config.expect_with :rspec do |c|
    c.syntax = :expect
  end
end
