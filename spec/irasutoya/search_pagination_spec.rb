# frozen_string_literal: true

RSpec.describe Irasutoya::Irasuto do
  let(:page_http) { stub_page_http }
  let(:query) { '猫' }
  let(:search_url) { "https://www.irasutoya.com/search?q=#{CGI.escape(query)}" }
  let(:next_href) { '/search?q=%E7%8C%AB&updated-max=2018-09-01T12:00:00%2B09:00&start=7&by-date=false' }
  let(:next_url) { "https://www.irasutoya.com#{next_href}" }
  let(:search_uri) { URI.parse(search_url) }
  let(:first_page_uri) { search_uri }
  let(:next_uri) { URI.parse(next_url) }
  let(:first_results) { (1..7).map { |index| "/2018/09/cat-#{index}.html" } }
  let(:next_results) { %w[/2018/09/blog-post_34.html https://www.irasutoya.com/2018/09/cat-9.html] }
  let(:thumbnail_url) { 'https://1.bp.blogspot.com/example/s72-c/cat.png' }

  before do
    stub_search_page(first_page_uri, first_results, next_href)
    stub_search_page(next_uri, next_results)
  end

  it 'returns all seven results on the default page without fetching the next page' do
    expected_urls = first_results.map { |path| "https://www.irasutoya.com#{path}" }
    expect(described_class.search(query: query).map(&:show_url)).to eq(expected_urls)
    expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    expect(page_http).not_to have_received(:request_get).with(next_uri.request_uri)
  end

  context 'when the search term contains spaces and reserved characters' do
    let(:query) { 'C++ &start=7 #100%' }
    let(:search_url) { 'https://www.irasutoya.com/search?q=C%2B%2B+%26start%3D7+%23100%25' }

    it 'sends the entire term as one query value for a single page' do
      expect(described_class.search(query: query).size).to eq(first_results.size)
      expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    end

    it 'sends the entire term as one query value when enumeration starts' do
      expect(described_class.each_search_result(query: query).first.show_url).to end_with(first_results.first)
      expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    end
  end

  it 'rejects a partial listing before reading its body or yielding results' do
    response = Net::HTTPPartialContent.new('1.1', '206', 'Partial Content')
    response['Content-Length'] = '10'
    allow(page_http).to receive(:request_get).with(search_uri.request_uri).and_yield(response)
    expect(response).not_to receive(:read_body)
    expect(Nokogiri::HTML).not_to receive(:parse)

    results = described_class.each_search_result(query: query)
    expect { results.next }.to raise_error(OpenURI::HTTPError, '206 Partial Content') do |error|
      expect(error.io.status).to eq(['206', 'Partial Content'])
      expect(error.io.read).to eq('')
    end
  end

  it 'follows a padded older link and returns links with thumbnails from the second page' do
    stub_search_page(first_page_uri, first_results, "  #{next_href}  ")
    links = described_class.search(query: query, page: 1)

    expect(links.map(&:show_url)).to eq(%w[
                                          https://www.irasutoya.com/2018/09/blog-post_34.html https://www.irasutoya.com/2018/09/cat-9.html
                                        ])
    expect(links.map(&:thumbnail_url)).to eq([thumbnail_url, thumbnail_url])
    expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
  end

  it 'fetches the detail page from a root-relative search result' do
    detail_uri = URI.parse('https://www.irasutoya.com/2018/09/cat-1.html')
    stub_html(page_http, File.read('spec/files/show.html'), path: detail_uri.request_uri)

    expect(described_class.search(query: query).first.fetch_irasuto).to have_attributes(
      url: detail_uri.to_s, title: '太った少年のイラスト（肥満）'
    )
    expect(page_http).to have_received(:request_get).with(detail_uri.request_uri).once
  end

  it 'fetches the detail page from an absolute search result' do
    detail_uri = URI.parse('https://www.irasutoya.com/2018/09/cat-9.html')
    stub_html(page_http, File.read('spec/files/show.html'), path: detail_uri.request_uri)

    expect(described_class.search(query: query, page: 1).last.fetch_irasuto).to have_attributes(
      url: detail_uri.to_s, title: '太った少年のイラスト（肥満）'
    )
  end

  it 'returns an empty array beyond the last page' do
    expect(described_class.search(query: query, page: 2)).to eq([])
    expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
  end

  context 'when the older link points off-origin' do
    before do
      stub_search_page(search_uri, first_results, '  https://example.com/search?q=cat  ')
    end

    it 'returns an empty array for the next page' do
      expect(described_class.search(query: query, page: 1)).to eq([])
      expect(page_http).to have_received(:request_get).once
    end

    it 'yields the current results and finishes enumeration' do
      expected_urls = first_results.map { |path| URI.join(search_url, path).to_s }

      expect(described_class.each_search_result(query: query).map(&:show_url)).to eq(expected_urls)
      expect(page_http).to have_received(:request_get).once
    end
  end

  it 'follows an absolute older link on the trusted origin' do
    stub_search_page(search_uri, first_results, next_url)
    expected_urls = next_results.map { |path| URI.join(next_url, path).to_s }

    expect(described_class.search(query: query, page: 1).map(&:show_url)).to eq(expected_urls)
    expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
  end

  it 'starts one deadline for each page fetched during lazy iteration' do
    allow(Timeout).to receive(:timeout).and_call_original

    expect(described_class.each_search_result(query: query).to_a.size).to eq(first_results.size + next_results.size)
    expect(Timeout).to have_received(:timeout).with(10, Irasutoya.const_get(:FetchDeadlineExceeded)).twice
  end

  it 'stops after one fetch when the older-results link points to the current page over HTTP' do
    stub_search_page(search_uri, first_results, "http://www.irasutoya.com#{search_uri.request_uri}")

    expect(described_class.search(query: query, page: 1)).to eq([])
    expect(page_http).to have_received(:request_get).once
  end

  it 'advances to the next page when the older-results link uses HTTP with a distinct query' do
    stub_search_page(search_uri, first_results, "http://www.irasutoya.com#{next_href}")
    expected_urls = next_results.map { |path| URI.join(next_url, path).to_s }

    expect(described_class.search(query: query, page: 1).map(&:show_url)).to eq(expected_urls)
    expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
  end

  context 'when the older link only adds a fragment' do
    before do
      stub_search_page(search_uri, first_results, '#older')
    end

    it 'returns no results for the next page after one request' do
      expect(described_class.search(query: query, page: 1)).to eq([])
      expect(page_http).to have_received(:request_get).once
    end

    it 'yields only the current page after one request' do
      expected_urls = first_results.map { |path| URI.join(search_url, path).to_s }

      expect(described_class.each_search_result(query: query).map(&:show_url)).to eq(expected_urls)
      expect(page_http).to have_received(:request_get).once
    end
  end

  it 'fetches the older page with its new query and without the fragment' do
    stub_search_page(search_uri, first_results, "#{next_href}#older")
    allow(described_class).to receive(:fetch_page_and_parse).and_call_original
    expected_urls = next_results.map { |path| URI.join(next_url, path).to_s }

    expect(described_class.search(query: query, page: 1).map(&:show_url)).to eq(expected_urls)
    expect(described_class).to have_received(:fetch_page_and_parse).with(next_url).once
    expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
  end

  it 'returns an empty array without another request when the older link is malformed' do
    stub_search_page(search_uri, first_results, '  https://[bad]/search  ')

    expect(described_class.search(query: query, page: 1)).to eq([])
    expect(page_http).to have_received(:request_get).once
  end

  it 'propagates URI errors raised while fetching a valid older link' do
    allow(page_http).to receive(:request_get).with(next_uri.request_uri).and_raise(URI::InvalidURIError)

    expect { described_class.search(query: query, page: 1) }.to raise_error(URI::InvalidURIError)
  end

  it 'yields the current page and stops enumeration when the older link is malformed' do
    stub_search_page(search_uri, first_results, 'https://[bad]/search')
    expected_urls = first_results.map { |path| URI.join(search_url, path).to_s }

    expect(described_class.each_search_result(query: query).map(&:show_url)).to eq(expected_urls)
    expect(page_http).to have_received(:request_get).once
  end

  it 'raises at the page limit even when no listing yields a result' do
    stub_search_page(search_uri, [], next_href)
    stub_search_page(next_uri, [], '/search?q=cat&start=14')

    results = described_class.each_search_result(query: query, max_pages: 2)
    expect { results.take(1) }.to raise_error(Irasutoya::PageLimitExceededError, /2 pages/)
    expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
    expect(page_http).to have_received(:request_get).twice
  end

  it 'requires a positive integer page limit before fetching' do
    [nil, 0, -1, 1.5].each do |limit|
      expect { described_class.each_search_result(query: query, max_pages: limit).next }.to raise_error(ArgumentError)
    end
    expect(page_http).not_to have_received(:request_get)
  end

  it 'fetches nothing until enumeration starts and stops at a page boundary' do
    results = described_class.each_search_result(query: query)

    expect(results).to be_an(Enumerator)
    expect(page_http).not_to have_received(:request_get)
    expect(results.take(7)).to all(be_a(Irasutoya::IrasutoLink))
    expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    expect(page_http).not_to have_received(:request_get).with(next_uri.request_uri)
  end

  it 'extracts fields and constructs a link only for the first card when taking one result' do
    allow(Nokogiri::HTML).to receive(:parse).and_wrap_original do |parse, *args|
      document = parse.call(*args)
      boxes = document.css('.box')
      first_box, *remaining_boxes = boxes.to_a
      allow(document).to receive(:css).and_call_original
      allow(document).to receive(:css).with('.box').and_return(boxes)
      allow(first_box).to receive(:css).and_call_original
      expect(first_box).to receive(:css).with('a').once.and_call_original
      remaining_boxes.each { |box| expect(box).not_to receive(:css) }
      document
    end
    expect(Irasutoya::IrasutoLink).to receive(:new).once.and_call_original

    first_result = have_attributes(
      title: 'Cat',
      show_url: URI.join(search_url, first_results.first).to_s,
      thumbnail_url: thumbnail_url
    )
    expect(described_class.each_search_result(query: query, max_pages: 1).take(1)).to match([first_result])
    expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    expect(page_http).not_to have_received(:request_get).with(next_uri.request_uri)
  end

  it 'enumerates results in order across a padded older link with one request per page' do
    stub_search_page(first_page_uri, first_results, "  #{next_href}  ")
    expected_urls = (first_results + next_results).map { |path| URI.join(search_url, path).to_s }
    links = described_class.each_search_result(query: query, max_pages: 2).to_a

    expect(links.map(&:show_url)).to eq(expected_urls)
    expect(links.map(&:thumbnail_url)).to eq([thumbnail_url] * expected_urls.size)
    expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
  end

  it 'stops pagination when the older link contains only whitespace' do
    stub_search_page(search_uri, first_results, " \t ")

    expect(described_class.search(query: query, page: 1)).to eq([])
    expect(page_http).to have_received(:request_get).once
  end

  it 'stops enumeration when older links form a cycle' do
    stub_search_page(next_uri, next_results, search_url)
    expected_urls = (first_results + next_results).map { |path| URI.join(search_url, path).to_s }

    results = described_class.each_search_result(query: query).take(expected_urls.size + 1)

    expect(results.map(&:show_url)).to eq(expected_urls)
    expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
  end

  it 'returns no results after one fetch when the older link points to itself' do
    stub_search_page(search_uri, first_results, search_uri.request_uri)

    expect(described_class.search(query: query, page: 100)).to eq([])
    expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
  end

  it 'returns no results after two fetches when older links form a cycle' do
    stub_search_page(next_uri, next_results, search_url)

    expect(described_class.search(query: query, page: 100)).to eq([])
    expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
  end

  it 'does not refetch the redirected page when its relative older link points to itself' do
    redirected_uri = URI.join(search_url, '/archive/results?q=cat')
    redirect = Net::HTTPFound.new('1.1', '302', 'Found')
    redirect['Location'] = redirected_uri.to_s
    redirect['Content-Length'] = '0'
    allow(redirect).to receive(:read_body)
    allow(page_http).to receive(:request_get).with(search_uri.request_uri).and_yield(redirect).and_return(redirect)
    stub_search_page(redirected_uri, first_results, 'results?q=cat')

    expect(described_class.search(query: query, page: 1)).to eq([])
    expect(page_http).to have_received(:request_get).with(search_uri.request_uri).once
    expect(page_http).to have_received(:request_get).with(redirected_uri.request_uri).once
  end

  context 'when the older page redirects to the first page' do
    let(:query) { 'cat' }
    let(:next_href) { '/alias' }

    before do
      stub_search_redirect(next_uri, search_uri)
    end

    it 'returns no results for the requested page' do
      expect(described_class.search(query: query, page: 1)).to eq([])
      expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
    end

    it 'stops enumeration before yielding the redirected results again' do
      expected_urls = first_results.map { |path| URI.join(search_url, path).to_s }
      results = described_class.each_search_result(query: query).take(expected_urls.size + 1)

      expect(results.map(&:show_url)).to eq(expected_urls)
      expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
    end
  end

  context 'when the older page redirects to an unvisited page' do
    let(:redirected_uri) { URI.join(search_url, '/archive/cats/index.html') }
    let(:next_results) { ['cat-8.html'] }
    let(:expected_url) { URI.join(redirected_uri, next_results.first).to_s }

    before do
      stub_search_redirect(next_uri, redirected_uri)
      stub_search_page(redirected_uri, next_results)
    end

    it 'returns the results at the redirect destination for the requested page' do
      expect(described_class.search(query: query, page: 1).map(&:show_url)).to eq([expected_url])
    end

    it 'yields the results at the redirect destination after the first page' do
      expected_urls = first_results.map { |path| URI.join(search_url, path).to_s }

      expect(described_class.each_search_result(query: query).map(&:show_url)).to eq(expected_urls + [expected_url])
    end
  end

  context 'when the search redirects to another directory' do
    let(:first_page_uri) { URI.join(search_url, '/archive/cats/index.html') }
    let(:next_href) { 'older.html' }
    let(:next_url) { 'https://www.irasutoya.com/archive/cats/older.html' }
    let(:next_results) { %w[cat-8.html https://www.irasutoya.com/2018/09/cat-9.html] }

    before do
      stub_search_redirect(search_uri, first_page_uri)
    end

    it 'fetches the older page relative to the redirected page and returns its results' do
      expected_urls = %w[
        https://www.irasutoya.com/archive/cats/cat-8.html
        https://www.irasutoya.com/2018/09/cat-9.html
      ]
      expect(described_class.search(query: query, page: 1).map(&:show_url)).to eq(expected_urls)
      expect(page_http).to have_received(:request_get).with(first_page_uri.request_uri).once
      expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
    end

    it 'resolves pagination and detail links from the effective URLs during enumeration' do
      results = described_class.each_search_result(query: query).drop(first_results.size)

      expect(results.map(&:show_url)).to eq(%w[
                                              https://www.irasutoya.com/archive/cats/cat-8.html https://www.irasutoya.com/2018/09/cat-9.html
                                            ])
      expect(page_http).to have_received(:request_get).with(first_page_uri.request_uri).once
      expect(page_http).to have_received(:request_get).with(next_uri.request_uri).once
    end
  end

  def stub_search_redirect(uri, destination)
    redirect = Net::HTTPFound.new('1.1', '302', 'Found')
    redirect['Location'] = destination.request_uri
    redirect['Content-Length'] = '0'
    allow(redirect).to receive(:read_body)
    allow(page_http).to receive(:request_get).with(uri.request_uri).and_yield(redirect).and_return(redirect)
  end

  def stub_search_page(uri, paths, older_href = nil)
    results = paths.map do |path|
      <<~HTML
        <div class="box">
          <div class="boxim">
            <a href="#{path}"><script>document.write(bp_thumbnail_resize("#{thumbnail_url}", 72));</script></a>
          </div>
          <a href="#{path}">Cat</a>
        </div>
      HTML
    end
    pager = %(<a class="blog-pager-older-link" href="#{CGI.escapeHTML(older_href)}">Next</a>) if older_href
    stub_html(page_http, "<html><body>#{results.join}#{pager}</body></html>", path: uri.request_uri)
  end
end
