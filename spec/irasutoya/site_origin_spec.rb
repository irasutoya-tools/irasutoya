# frozen_string_literal: true

RSpec.describe 'Irasutoya site origin' do
  it 'uses the trusted page origin for category, search and feed requests' do
    stub_const('Irasutoya::SITE_ORIGIN', URI('https://example.test'))
    http = stub_page_http(host: 'example.test')
    search_path = '/search?q=cat+%26+dog'
    feed_path = '/feeds/posts/summary?max-results=10&orderby=published&alt=json'
    stub_html(http, '<html></html>', path: '/')
    stub_html(http, '<html></html>', path: search_path)
    stub_html(http, '{"feed":{}}', path: feed_path, content_type: 'application/json')

    Irasutoya::Category.all
    Irasutoya::Irasuto.search(query: 'cat & dog')
    Irasutoya::Irasuto.recent

    ['/', search_path, feed_path].each do |path|
      expect(http).to have_received(:request_get).with(path).once
    end
  end
end
