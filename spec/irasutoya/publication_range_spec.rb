# frozen_string_literal: true

RSpec.describe Irasutoya::Irasuto, '.each_published_between' do
  let(:bounds) { { from: Date.new(2020, 1, 1), until: Date.new(2020, 2, 1) } }

  def stub_feed(http, page, index:)
    query = 'max-results=100&orderby=published&alt=json' \
            '&published-min=2019-12-31T15%3A00%3A00%2B00%3A00&published-max=2020-01-31T15%3A00%3A00%2B00%3A00'
    path = "/feeds/posts/summary?#{query}&start-index=#{index}"
    stub_html(http, File.read("spec/files/publication_feed_#{page}.json"), path: path, content_type: 'application/json')
  end

  it 'yields trusted links in feed order across pages within the Japan-local date boundaries' do
    http = stub_page_http
    stub_feed(http, 'first', index: 1)
    stub_feed(http, 'last', index: 5)
    links = []

    described_class.each_published_between(**bounds) { |link| links << link }

    expect(links).to all(be_an(Irasutoya::IrasutoLink))
    expect(links.map(&:title)).to eq(['Newest illustration', 'Older illustration', 'Inclusive start'])
    expect(http).to have_received(:request_get).twice
  end

  it 'fetches nothing until enumeration and stops on the first page when enough links are found' do
    http = stub_page_http
    stub_feed(http, 'first', index: 1)
    links = described_class.each_published_between(**bounds, max_pages: 1)

    expect(links).to be_an(Enumerator)
    expect(http).not_to have_received(:request_get)
    expect(links.take(1).map(&:title)).to eq(['Newest illustration'])
    expect(http).to have_received(:request_get).once
  end

  it 'stops on the second page even when the feed advertises more pages' do
    http = stub_page_http
    stub_feed(http, 'first', index: 1)
    stub_feed(http, 'first', index: 5)

    links = described_class.each_published_between(**bounds, max_pages: 2).take(2)

    expect(links.map(&:title)).to eq(['Newest illustration', 'Newest illustration'])
    expect(http).to have_received(:request_get).twice
  end

  it 'builds only the first link when taking one result from a full feed page' do
    entry = {
      'title' => { '$t' => 'First illustration' },
      'published' => { '$t' => '2020-01-15T00:00:00Z' },
      'link' => [{ 'rel' => 'alternate', 'href' => 'https://www.irasutoya.com/2020/01/post.html' }]
    }
    feed = { 'entry' => Array.new(100) { entry.dup }, 'link' => [{ 'rel' => 'next' }] }
    allow(described_class).to receive(:summary_feed).and_return(feed)
    allow(described_class).to receive(:feed_link).and_call_original

    expect(described_class.each_published_between(**bounds).take(1).map(&:title)).to eq(['First illustration'])
    expect(described_class).to have_received(:feed_link).once
    expect(described_class).to have_received(:summary_feed).once
  end

  it 'yields nothing for an empty window' do
    http = stub_page_http
    stub_feed(http, 'empty', index: 1)

    expect(described_class.each_published_between(**bounds).to_a).to be_empty
    expect(http).to have_received(:request_get).once
  end

  it 'preserves the calendar dates in historical feed query bounds' do
    query = 'max-results=100&orderby=published&alt=json&published-min=1499-12-31T15%3A00%3A00%2B00%3A00' \
            '&published-max=1500-01-01T15%3A00%3A00%2B00%3A00&start-index=1'
    http = stub_page_http
    path = "/feeds/posts/summary?#{query}"
    stub_html(http, '{"feed":{}}', path: path, content_type: 'application/json')

    expect(described_class.each_published_between(from: Date.new(1500, 1, 1), until: Date.new(1500, 1, 2)).to_a)
      .to be_empty
  end

  it 'raises when traversal needs a page beyond the limit' do
    http = stub_page_http
    stub_feed(http, 'first', index: 1)

    expect { described_class.each_published_between(**bounds, max_pages: 1).to_a }
      .to raise_error(Irasutoya::PageLimitExceededError)
    expect(http).to have_received(:request_get).once
  end

  %i[from until].each do |bound|
    it "rejects DateTime for #{bound} when traversal begins" do
      expect(Irasutoya::ResponseFetcher).not_to receive(:get)
      timestamp = DateTime.parse("#{bounds.fetch(bound)}T00:30:00+09:00")
      links = described_class.each_published_between(**bounds.merge(bound => timestamp))

      expect { links.to_a }.to raise_error(ArgumentError)
    end
  end

  it 'rejects invalid dates and page limits before any requests' do
    expect(Irasutoya::ResponseFetcher).not_to receive(:get)

    [{ from: '2020-01-01' }, { until: bounds[:from] },
     { until: Date.new(2019, 12, 31) }, { max_pages: 0 }, { max_pages: 1.5 }].each do |invalid|
      expect { described_class.each_published_between(**bounds.merge(invalid)).to_a }.to raise_error(ArgumentError)
    end
  end
end
