# frozen_string_literal: true

RSpec.describe Irasutoya::Irasuto, 'feed post URLs' do
  let(:origin) { 'https://www.irasutoya.com' }
  let(:expected_urls) { ["#{origin}/2020/12/latest.html", "#{origin}/2020/01/first.html"] }

  before do
    paths = %w[
      /2020/12/latest.html
      /2020/13/post.html
      /2020/00/post.html
      /2020/1/post.html
      /020/01/post.html
      /2020/01/nested/post.html
      /2020/01/.html
      /2020/01/post.html/extra
      /2020/01/first.html
    ]
    entries = paths.map do |path|
      {
        'title' => { '$t' => 'Illustration' },
        'published' => { '$t' => '2020-06-15T00:00:00Z' },
        'link' => [{ 'rel' => 'alternate', 'href' => "#{origin}#{path}" }]
      }
    end
    stub_html(stub_page_http, JSON.generate(feed: { entry: entries }), content_type: 'application/json')
  end

  it 'keeps only dated post paths with a valid two-digit month in recent results' do
    expect(described_class.recent.map(&:show_url)).to eq(expected_urls)
  end

  it 'filters malformed post paths from publication date results in feed order' do
    links = described_class.each_published_between(from: Date.new(2020, 1, 1), until: Date.new(2021, 1, 1))

    expect(links.map(&:show_url)).to eq(expected_urls)
  end
end
