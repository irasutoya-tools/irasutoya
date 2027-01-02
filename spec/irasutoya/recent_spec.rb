# frozen_string_literal: true

RSpec.describe Irasutoya::Irasuto, '.recent' do
  def stub_feed(filename, limit:)
    http = stub_page_http
    path = "/feeds/posts/summary?max-results=#{limit}&orderby=published&alt=json"
    stub_html(http, File.read("spec/files/#{filename}"), path: path, content_type: 'application/json')
    http
  end

  it 'selects post links after listing links and preserves publication order with one feed request' do
    http = stub_feed('recent_posts.json', limit: 10)

    links = described_class.recent

    expect(links).to all(be_an(Irasutoya::IrasutoLink))
    expect(links.map(&:title)).to eq(['Newest illustration', 'Older illustration'])
    expect(links.first).to have_attributes(
      show_url: 'https://www.irasutoya.com/2014/03/blog-post_5924.html',
      thumbnail_url: nil
    )
    expect(http).to have_received(:request_get).once
  end

  it 'requests the specified limit and caps the results if the feed returns extra entries' do
    stub_feed('recent_posts.json', limit: 1)

    expect(described_class.recent(limit: 1).map(&:title)).to eq(['Newest illustration'])
  end

  it 'returns an empty array for an empty feed and accepts the maximum limit' do
    stub_feed('recent_posts_empty.json', limit: 100)

    expect(described_class.recent(limit: 100)).to eq([])
  end

  it 'returns no links when the feed entry is not an array' do
    stub_html(stub_page_http, '{"feed":{"entry":{"title":{"$t":"Unexpected object"}}}}',
              path: '/feeds/posts/summary?max-results=10&orderby=published&alt=json', content_type: 'application/json')

    expect(described_class.recent).to eq([])
  end

  it 'raises a JSON parsing error for a truncated feed' do
    stub_html(stub_page_http, '{"feed":{"entry":[',
              path: '/feeds/posts/summary?max-results=10&orderby=published&alt=json', content_type: 'application/json')

    expect { described_class.recent }.to raise_error(JSON::ParserError)
  end

  it 'skips malformed entries and entries without a trusted alternate post URL' do
    stub_feed('recent_posts_malformed_entries.json', limit: 10)

    url = 'http://www.irasutoya.com/2026/12/post.html'
    expect(described_class.recent).to match([have_attributes(title: 'Usable illustration', show_url: url)])
  end

  it 'skips non-string alternate URLs and keeps looking for a usable link in the same entry' do
    url = 'https://www.irasutoya.com/2026/12/post.html'
    invalid_links = [nil, 42, [url], { '$t' => url }].map { |href| { rel: 'alternate', href: href } }
    entries = [
      { title: { '$t' => 'Invalid links only' }, link: invalid_links },
      { title: { '$t' => 'Usable illustration' }, link: invalid_links + [{ rel: 'alternate', href: url }] }
    ]
    stub_html(stub_page_http, JSON.generate(feed: { entry: entries }), content_type: 'application/json')

    expect(described_class.recent).to match([have_attributes(title: 'Usable illustration', show_url: url)])
  end

  it 'loads details through the returned link on demand' do
    http = stub_feed('recent_posts.json', limit: 1)
    stub_html(http, File.read('spec/files/show.html'), path: '/2014/03/blog-post_5924.html')

    link = described_class.recent(limit: 1).first

    expect(http).to have_received(:request_get).once
    expect(link.fetch_irasuto).to have_attributes(url: link.show_url)
    expect(http).to have_received(:request_get).with('/2014/03/blog-post_5924.html').once
  end

  it 'rejects invalid limits before fetching the feed' do
    expect(Irasutoya::ResponseFetcher).not_to receive(:get)

    [nil, '1', 1.0, -1, 0, 101].each do |limit|
      expect { described_class.recent(limit: limit) }.to raise_error(ArgumentError, /limit/)
    end
  end
end
