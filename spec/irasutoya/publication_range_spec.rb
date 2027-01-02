# frozen_string_literal: true

RSpec.describe Irasutoya::Irasuto, '.each_published_between' do
  let(:bounds) { { from: Date.new(2020, 1, 1), until: Date.new(2020, 2, 1) } }

  def stub_feed(http, page, index:)
    query = 'max-results=100&orderby=published&alt=json' \
            '&published-min=2019-12-31T15%3A00%3A00%2B00%3A00&published-max=2020-01-31T15%3A00%3A00%2B00%3A00'
    path = "/feeds/posts/summary?#{query}&start-index=#{index}"
    stub_html(http, File.read("spec/files/publication_feed_#{page}.json"), path: path, content_type: 'application/json')
  end

  def publication_entries(timestamps)
    timestamps.map.with_index do |timestamp, index|
      {
        'title' => { '$t' => timestamp },
        'published' => { '$t' => timestamp },
        'link' => [{ 'rel' => 'alternate', 'href' => "https://www.irasutoya.com/2020/01/post#{index}.html" }]
      }
    end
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

  it 'yields the first page before propagating a JSON parse error from the next page' do
    http = stub_page_http
    stub_feed(http, 'first', index: 1)
    stub_html(http, '{"feed":', path: /&start-index=5\z/, content_type: 'application/json')
    titles = []

    expect do
      described_class.each_published_between(**bounds) { |link| titles << link.title }
    end.to raise_error(JSON::ParserError)

    expect(titles).to eq(['Newest illustration'])
    expect(http).to have_received(:request_get).twice
  end

  it 'advances past every entry on a page with no usable publication dates' do
    http = stub_page_http
    stub_feed(http, 'malformed', index: 1)
    stub_feed(http, 'last', index: 4)

    links = described_class.each_published_between(**bounds, max_pages: 2)

    expect(links.map(&:title)).to eq(['Older illustration', 'Inclusive start'])
    expect(http).to have_received(:request_get).twice
  end

  it 'requests 100 entries per page even when recent has a lower limit' do
    stub_const('Irasutoya::Irasuto::MAX_RECENT_LIMIT', 50)
    http = stub_page_http
    stub_feed(http, 'first', index: 1)
    stub_feed(http, 'last', index: 5)

    expect { described_class.recent(limit: 51) }.to raise_error(ArgumentError)
    expect(described_class.each_published_between(**bounds).count).to eq(3)
  end

  it 'skips invalid clock times and offsets while preserving feed order' do
    first = '2019-12-31T10:00:00-05:00'
    last = '2020-02-01T00:59:59.999+10:00'
    timestamps = [
      first, '2020-01-01T24:00:00Z', '2020-01-01T00:00:00+99:00',
      '2020-01-01T00:00:00+09:60', '2020-01-01T00:00:00-24:00', last
    ]
    allow(described_class).to receive(:summary_feed).and_return({ 'entry' => publication_entries(timestamps) })

    expect(described_class.each_published_between(**bounds).map(&:title)).to eq([first, last])
  end

  it 'skips impossible leap seconds in feed order but counts them for pagination' do
    first = '2020-01-15T12:35:00+09:00'
    last = '2020-01-15T12:34:59+09:00'
    timestamps = [first, '2020-01-15T12:34:60+09:00', '2020-01-15T23:59:60Z', '2020-01-31T23:59:60.5+09:00', last]
    feed = { entry: publication_entries(timestamps), link: [{ rel: 'next' }] }
    http = stub_page_http
    stub_html(http, JSON.generate(feed: feed), path: /&start-index=1\z/, content_type: 'application/json')
    stub_feed(http, 'last', index: 6)

    links = described_class.each_published_between(**bounds, max_pages: 2)

    expect(links.map(&:title)).to eq([first, last, 'Older illustration', 'Inclusive start'])
  end

  it 'accepts a UTC leap second expressed on the following day in Japan' do
    timestamp = '2017-01-01T08:59:60+09:00'
    entries = publication_entries(['2017-01-01T08:59:60+08:00', timestamp, '2017-01-01T08:59:60+08:30'])
    stub_html(stub_page_http, JSON.generate(feed: { entry: entries }), content_type: 'application/json')

    links = described_class.each_published_between(from: Date.new(2017, 1, 1), until: Date.new(2017, 1, 2))

    expect(links.map(&:title)).to eq([timestamp])
  end

  it 'skips a nonexistent leap day and continues yielding valid entries in feed order' do
    first = '2020-02-29T12:00:00Z'
    last = '2019-02-28T12:00:00Z'
    entries = publication_entries([first, '2019-02-29T12:00:00Z', last])
    stub_html(stub_page_http, JSON.generate(feed: { entry: entries }), content_type: 'application/json')

    links = described_class.each_published_between(from: Date.new(2019, 2, 1), until: Date.new(2020, 3, 1))

    expect(links.map(&:title)).to eq([first, last])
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

  it 'stops on an empty page even when the feed advertises a next page' do
    http = stub_page_http
    feed = { 'entry' => [], 'link' => [{ 'rel' => 'next' }] }
    stub_html(http, JSON.generate(feed: feed), content_type: 'application/json')

    expect(described_class.each_published_between(**bounds, max_pages: 1).to_a).to be_empty
    expect(http).to have_received(:request_get).once
  end

  it 'yields the final page when its links contain malformed entries and no next relation' do
    http = stub_page_http
    timestamp = '2020-01-15T00:00:00Z'
    feed = { 'entry' => publication_entries([timestamp]), 'link' => [nil, {}, { 'rel' => 'previous' }] }
    stub_html(http, JSON.generate(feed: feed), content_type: 'application/json')

    expect(described_class.each_published_between(**bounds, max_pages: 1).map(&:title)).to eq([timestamp])
    expect(http).to have_received(:request_get).once
  end

  it 'expresses historical Julian bounds as Gregorian UTC timestamps' do
    query = '&published-min=1500-01-09T15%3A00%3A00%2B00%3A00' \
            '&published-max=1500-01-10T15%3A00%3A00%2B00%3A00&start-index=1'
    http = stub_page_http
    path = "/feeds/posts/summary?max-results=100&orderby=published&alt=json#{query}"
    stub_html(http, '{"feed":{}}', path: path, content_type: 'application/json')

    expect(described_class.each_published_between(from: Date.new(1500, 1, 1), until: Date.new(1500, 1, 2)).to_a)
      .to be_empty
    expect(http).to have_received(:request_get).with(path).once
  end

  it 'includes the Gregorian start and excludes the Julian end thirteen days later' do
    pagination = {
      'published-min' => '2019-12-31T15:00:00+00:00',
      'published-max' => '2020-01-13T15:00:00+00:00',
      'start-index' => 1
    }
    timestamps = ['2020-01-13T15:00:00Z', '2019-12-31T15:00:00Z', '2019-12-31T14:59:59Z']
    entries = publication_entries(timestamps)
    expect(described_class).to receive(:summary_feed).with(100, pagination).and_return({ 'entry' => entries })

    from = Date.new(2020, 1, 1, Date::GREGORIAN)
    end_date = Date.new(2020, 1, 1, Date::JULIAN)
    expect(described_class.each_published_between(from: from, until: end_date).map(&:title))
      .to eq(['2019-12-31T15:00:00Z'])
  end

  it 'traverses proleptic Gregorian dates in the calendar reform gap' do
    pagination = {
      'published-min' => '1582-10-09T15:00:00+00:00',
      'published-max' => '1582-10-10T15:00:00+00:00',
      'start-index' => 1
    }
    entry = {
      'title' => { '$t' => 'Historical entry' },
      'published' => { '$t' => '1582-10-10T00:00:00Z' },
      'link' => [{ 'rel' => 'alternate', 'href' => 'https://www.irasutoya.com/1582/10/post.html' }]
    }
    expect(described_class).to receive(:summary_feed).with(100, pagination).and_return({ 'entry' => [entry] })

    from = Date.new(1582, 10, 10, Date::GREGORIAN)
    expect(described_class.each_published_between(from: from, until: from + 1).map(&:title)).to eq(['Historical entry'])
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

  it 'rejects different fractions of the same day when traversal begins' do
    expect(described_class).not_to receive(:summary_feed)
    from = bounds[:from]
    links = described_class.each_published_between(from: from, until: from + Rational(1, 2))

    expect { links.to_a }.to raise_error(ArgumentError)
  end

  it 'rejects invalid dates and page limits before any requests' do
    expect(Irasutoya::ResponseFetcher).not_to receive(:get)

    [{ from: '2020-01-01' }, { until: bounds[:from] },
     { until: Date.new(2019, 12, 31) }, { max_pages: 0 }, { max_pages: 1.5 }].each do |invalid|
      expect { described_class.each_published_between(**bounds.merge(invalid)).to_a }.to raise_error(ArgumentError)
    end
  end
end
