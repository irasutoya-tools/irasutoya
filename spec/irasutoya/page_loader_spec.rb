# frozen_string_literal: true

require 'open3'
require 'rbconfig'

RSpec.describe Irasutoya.const_get(:PageLoader) do
  it 'follows relative links and stops at an equivalent request without loading HTTP dependencies' do
    script = <<~RUBY
      require 'irasutoya/page_loader'

      loader = Irasutoya.const_get(:PageLoader)
      first = 'https://www.irasutoya.com/search/start'
      links = ['next#top', 'http://www.irasutoya.com/search/start']
      loader.each_list_link(
        first, max_pages: 2,
        fetch: ->(url) { puts url; links.shift },
        parse: ->(document:) { [] },
        next_page_href: ->(document:) { document }
      ) { abort 'Unexpected listing result' }
      abort 'Loaded the HTML fetcher' if defined?(Irasutoya::Modules::HasDocumentFetcher)
      abort 'Loaded the HTTP transport' if Irasutoya.const_defined?(:HTTP_TRANSPORT)
    RUBY

    lib = File.expand_path('../../lib', __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, '-I', lib, '-e', script)
    expect(status).to be_success, output
    expect(output).to eq(<<~URLS)
      https://www.irasutoya.com/search/start
      https://www.irasutoya.com/search/next
    URLS
  end

  it 'passes the document and effective URL to an independent detail parser' do
    hide_const('Irasutoya::Modules::HasShowPageParser')
    requested_url = 'https://www.irasutoya.com/post'
    final_url = 'https://www.irasutoya.com/archive/post'
    page = Nokogiri::HTML.parse('<h1>Cat</h1>', final_url)
    parse = lambda do |document:, url:|
      { title: document.at_css('h1').text, description: url, image_urls: ['https://example.com/cat.png'] }
    end

    illustration = described_class.load_detail(requested_url, fetch: ->(_) { page }, parse: parse)

    expect(illustration).to have_attributes(url: requested_url, title: 'Cat', description: final_url)
  end
end
