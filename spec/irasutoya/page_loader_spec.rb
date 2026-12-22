# frozen_string_literal: true

RSpec.describe Irasutoya.const_get(:PageLoader) do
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
