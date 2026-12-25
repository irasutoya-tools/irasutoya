# frozen_string_literal: true

require 'open3'
require 'rbconfig'

RSpec.describe Irasutoya.const_get(:PageLoader) do
  it 'runs an injected fetch without loading the HTML fetcher or HTTP transport' do
    script = <<~RUBY
      require 'irasutoya/page_loader'

      loader = Irasutoya.const_get(:PageLoader)
      puts loader.fetch_document('example', fetch: ->(url) { url })
      abort 'Loaded the HTML fetcher' if defined?(Irasutoya::Modules::HasDocumentFetcher)
      abort 'Loaded the HTTP transport' if Irasutoya.const_defined?(:HTTP_TRANSPORT)
    RUBY

    lib = File.expand_path('../../lib', __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, '-I', lib, '-e', script)
    expect(status).to be_success, output
    expect(output).to eq("example\n")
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
