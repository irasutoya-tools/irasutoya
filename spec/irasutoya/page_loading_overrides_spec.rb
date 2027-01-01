# frozen_string_literal: true

RSpec.describe 'Page loading overrides' do
  let(:document) { Object.new }
  let(:detail_url) { 'https://www.irasutoya.com/2026/11/post.html' }

  def simulate_fetch_time
    stub_const('Irasutoya::FetchDeadline::DEFAULT_TIMEOUT', 10)
    @now = 0
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { @now }
    allow(Timeout).to receive(:timeout) do |seconds, error, &fetch|
      deadline = @now + seconds
      fetch.call.tap { raise error, 'execution expired' if @now >= deadline }
    end
  end

  shared_examples 'a deadline for the fetch override' do
    it 'raises when the receiver fetch exceeds the page deadline' do
      simulate_fetch_time
      page = Nokogiri::HTML.parse(File.read('spec/files/show.html'))
      allow(receiver).to receive(:fetch_page_and_parse).with(fetch_url) do
        @now += 11
        page
      end

      expect { load_page }.to raise_error(Timeout::Error)
    end
  end

  shared_examples 'list loading with receiver overrides' do
    it 'builds links from the receiver fetch and parser results' do
      allow(receiver).to receive(:fetch_page_and_parse).with(list_url).and_return(document)
      allow(receiver).to receive(:parse_list_page).with(document: document)
                                                  .and_return([{ title: 'Custom link', show_url: detail_url }])

      expect(links).to contain_exactly(
        an_instance_of(Irasutoya::IrasutoLink).and(have_attributes(title: 'Custom link', show_url: detail_url,
                                                                   thumbnail_url: nil))
      )
    end
  end

  shared_examples 'detail loading with receiver overrides' do
    it 'builds an illustration from the receiver fetch and parser results' do
      image_urls = ['https://example.com/image.png']
      allow(receiver).to receive(:fetch_page_and_parse).with(detail_url).and_return(document)
      expected_document = document
      receiver.define_singleton_method(:parse_show_page) do |document:|
        raise 'Unexpected document' unless document.equal?(expected_document)

        { title: 'Custom title', description: 'Custom description', image_urls: image_urls }
      end

      expect(illustration).to be_an_instance_of(Irasutoya::Irasuto)
        .and(have_attributes(url: detail_url, title: 'Custom title', description: 'Custom description',
                             image_urls: image_urls, categories: [], published_on: nil))
    end

    it 'passes the final document URL to URL-aware parser overrides' do
      final_url = 'https://www.irasutoya.com/search/post.html'
      html = <<~HTML
        <div class="post">
          <div class="title"><h2>Cat</h2></div>
          <div class="entry"><img src="cat.png"></div>
          <div class="category"><a rel="tag" href="label/Cats">Cats</a></div>
        </div>
      HTML
      redirected_document = Nokogiri::HTML.parse(html, final_url)
      allow(receiver).to receive(:fetch_page_and_parse).with(detail_url).and_return(redirected_document)
      receiver.define_singleton_method(:parse_show_page) do |document:, url:|
        super(document: document, url: url).merge(description: url)
      end

      expect(illustration).to have_attributes(
        url: detail_url, description: final_url, image_url: 'https://www.irasutoya.com/search/cat.png'
      )
      expect(illustration.categories.map(&:list_url)).to eq(['https://www.irasutoya.com/search/label/Cats'])
    end
  end

  shared_examples 'detail post validation' do
    it 'rejects a page with an image but no title' do
      untitled_page = Nokogiri::HTML.parse('<div class="post entry"><img src="cat.png"></div>')
      allow(receiver).to receive(:fetch_page_and_parse).with(detail_url).and_return(untitled_page)

      expect { illustration }.to raise_error(ArgumentError, 'URL does not point to an Irasutoya illustration post')
    end

    it 'rejects a titled post with only missing or blank image sources' do
      imageless_page = Nokogiri::HTML.parse(File.read('spec/files/show_without_image_sources.html'))
      allow(receiver).to receive(:fetch_page_and_parse).with(detail_url).and_return(imageless_page)

      expect { illustration }.to raise_error(ArgumentError, 'URL does not point to an Irasutoya illustration post')
    end
  end

  describe 'search' do
    let(:receiver) { Class.new(Irasutoya::Irasuto) }
    let(:list_url) { 'https://www.irasutoya.com/search?q=cat' }
    let(:links) { receiver.search(query: 'cat') }

    include_examples 'list loading with receiver overrides'

    context 'with custom listing documents' do
      let(:first_page) { Object.new }
      let(:next_url) { 'https://www.irasutoya.com/search?q=cat&start=7' }

      before do
        allow(receiver).to receive(:fetch_page_and_parse).with(list_url).and_return(first_page)
        allow(receiver).to receive(:fetch_page_and_parse).with(next_url).and_return(document)
        allow(receiver).to receive(:parse_next_page_href).with(document: first_page).and_return('?q=cat&start=7')
        allow(receiver).to receive(:parse_next_page_href).with(document: document).and_return(nil)
        allow(receiver).to receive(:parse_list_page).with(document: first_page)
                                                    .and_return([{ title: 'First link', show_url: detail_url }])
        allow(receiver).to receive(:parse_list_page).with(document: document)
                                                    .and_return([{ title: 'Second link', show_url: detail_url }])
      end

      it 'follows the custom href to the requested search page' do
        expect(receiver.search(query: 'cat', page: 1).map(&:title)).to eq(['Second link'])
      end

      it 'returns no results when the listing ends before the requested search page' do
        expect(receiver.search(query: 'cat', page: 2)).to be_empty
      end

      it 'keeps the first result and raises when the next page exceeds its deadline' do
        simulate_fetch_time
        allow(receiver).to receive(:fetch_page_and_parse).with(next_url) do
          @now += 11
          document
        end

        results = receiver.each_search_result(query: 'cat')
        expect(results.next.title).to eq('First link')
        expect { results.next }.to raise_error(Timeout::Error, 'execution expired')
      end

      it 'enumerates links until the custom parser returns no next href' do
        expect(receiver.each_search_result(query: 'cat').map(&:title)).to eq(['First link', 'Second link'])
      end
    end

    context 'when enumerating links' do
      let(:document) { Nokogiri::HTML.parse('<html></html>') }
      let(:links) { receiver.each_search_result(query: 'cat').to_a }
      let(:fetch_url) { list_url }
      let(:load_page) { links }

      include_examples 'list loading with receiver overrides'
      include_examples 'a deadline for the fetch override'

      it 'gives each page its own deadline and allows pauses between results' do
        simulate_fetch_time
        next_url = 'https://www.irasutoya.com/search?q=cat&start=7'
        first_page = Nokogiri::HTML.parse('<a class="blog-pager-older-link" href="?q=cat&start=7">Next</a>')
        allow(receiver).to receive(:fetch_page_and_parse).with(list_url) do
          @now += 6
          first_page
        end
        allow(receiver).to receive(:fetch_page_and_parse).with(next_url) do
          @now += 6
          document
        end
        allow(receiver).to receive(:parse_list_page).with(document: first_page)
                                                    .and_return([{ title: 'First link', show_url: detail_url }])
        allow(receiver).to receive(:parse_list_page).with(document: document)
                                                    .and_return([{ title: 'Second link', show_url: detail_url }])

        titles = []
        receiver.each_search_result(query: 'cat') do |link|
          titles << link.title
          @now += 11 if titles.one?
        end

        expect(titles).to eq(['First link', 'Second link'])
      end
    end

    it 'uses the receiver fetch override for every search page and parses the requested page' do
      next_url = 'https://www.irasutoya.com/search?q=cat&start=7'
      first_page = Nokogiri::HTML.parse('<a class="blog-pager-older-link" href="?q=cat&start=7">Next</a>')
      allow(receiver).to receive(:fetch_page_and_parse).with(list_url).and_return(first_page)
      allow(receiver).to receive(:fetch_page_and_parse).with(next_url).and_return(document)
      expect(receiver).to receive(:parse_list_page).with(document: document)
                                                   .and_return([{ title: 'Custom link', show_url: detail_url }])

      expect(receiver.search(query: 'cat', page: 1).map(&:show_url)).to eq([detail_url])
    end
  end

  describe 'category discovery' do
    let(:receiver) { Class.new(Irasutoya::Category) }
    let(:fetch_url) { 'https://www.irasutoya.com' }
    let(:load_page) { receiver.all }

    include_examples 'a deadline for the fetch override'

    it 'resolves relative category links against the overridden document URL' do
      html = File.read('spec/files/index_category_links.html')
      document = Nokogiri::HTML.parse(html, "#{fetch_url}/search/index.html")
      allow(receiver).to receive(:fetch_page_and_parse).with(fetch_url).and_return(document)

      expect(load_page.map(&:list_url)).to include("#{fetch_url}/search/label/Dogs")
    end
  end

  describe 'category browsing' do
    let(:receiver) { Class.new(Irasutoya::Category).new(title: 'Cats', list_url: list_url) }
    let(:list_url) { 'https://example.com/categories/cats' }
    let(:links) { receiver.fetch_irasuto_links }

    include_examples 'list loading with receiver overrides'

    context 'when enumerating links' do
      let(:document) { Nokogiri::HTML.parse('<html></html>') }
      let(:links) { receiver.each_irasuto_link.to_a }
      let(:fetch_url) { list_url }
      let(:load_page) { links }

      include_examples 'list loading with receiver overrides'
      include_examples 'a deadline for the fetch override'

      it 'uses the receiver pagination override to follow the next category page' do
        category_url = 'https://www.irasutoya.com/search/label/Cats'
        category = receiver.class.new(title: 'Cats', list_url: category_url)
        next_url = "#{category_url}?page=2"
        next_document = Object.new
        allow(category).to receive(:fetch_page_and_parse).with(category_url).and_return(document)
        allow(category).to receive(:fetch_page_and_parse).with(next_url).and_return(next_document)
        allow(category).to receive(:parse_next_page_href).with(document: document).and_return('?page=2')
        allow(category).to receive(:parse_next_page_href).with(document: next_document).and_return(nil)
        allow(category).to receive(:parse_list_page).with(document: document).and_return([])
        entries = [{ title: 'Second page link', show_url: detail_url }]
        allow(category).to receive(:parse_list_page).with(document: next_document).and_return(entries)

        expect(category.each_irasuto_link.map(&:title)).to eq(['Second page link'])
      end
    end
  end

  describe 'random detail loading' do
    let(:receiver) { Class.new(Irasutoya::Irasuto) }
    let(:detail_url) { 'http://www.irasutoya.com/2014/03/blog-post_5924.html' }
    let(:illustration) { receiver.random }

    before do
      feed_url = 'https://www.irasutoya.com/feeds/posts/summary?start-index=1&max-results=1&alt=json-in-script'
      allow(Irasutoya::ResponseFetcher).to receive(:get).with(feed_url, max_bytes: 1024 * 1024, follow_redirects: false)
                                                        .and_return([File.read('spec/files/posts_summary.jsonp'), nil])
      allow(Random).to receive(:rand).with(22_312).and_return(0)
    end

    include_examples 'detail loading with receiver overrides'
    include_examples 'detail post validation'

    it 'uses the receiver fetch_feed_count override instead of the base class feed count fetch' do
      expected_detail_url = detail_url
      receiver.define_singleton_method(:fetch_feed_count) do
        [1, { 'entry' => [{ 'link' => [{ 'rel' => 'alternate', 'href' => expected_detail_url }] }] }]
      end
      allow(Random).to receive(:rand).with(1).and_return(0)
      expect(Irasutoya::ResponseFetcher).not_to receive(:get)
      allow(receiver).to receive(:fetch_page_and_parse).with(detail_url).and_return(document)
      expected_document = document
      receiver.define_singleton_method(:parse_show_page) do |document:|
        raise 'Unexpected document' unless document.equal?(expected_document)

        { title: 'Custom title', description: 'Custom description', image_urls: ['https://example.com/image.png'] }
      end

      expect(illustration).to have_attributes(url: detail_url, title: 'Custom title',
                                              description: 'Custom description')
    end
  end

  describe 'saved URL loading' do
    let(:receiver) { Class.new(Irasutoya::Irasuto) }
    let(:detail_url) { 'http://www.irasutoya.com/2014/03/blog-post_5924.html' }
    let(:illustration) { receiver.from_url(detail_url) }
    let(:fetch_url) { detail_url }
    let(:load_page) { illustration }

    include_examples 'detail loading with receiver overrides'
    include_examples 'detail post validation'
    include_examples 'a deadline for the fetch override'

    %w[/post.html https://example.com/post.html].each do |url|
      it "rejects #{url} before calling a fetch override" do
        expect(receiver).not_to receive(:fetch_page_and_parse)

        expect { receiver.from_url(url) }.to raise_error(ArgumentError, 'Untrusted Irasutoya page URL')
      end
    end

    it 'rejects malformed input before calling a fetch override' do
      expect(receiver).not_to receive(:fetch_page_and_parse)

      expect { receiver.from_url('https://www.irasutoya.com:bad/post.html') }
        .to raise_error(ArgumentError, 'Invalid Irasutoya page URL')
    end

    it 'resolves relative images against the fetched document URL while retaining the requested URL' do
      final_url = 'https://www.irasutoya.com/2026/11/post.html'
      html = '<div class="post"><div class="title"><h2>Cat</h2></div><div class="entry"><img src="cat.png"></div></div>'
      redirected_document = Nokogiri::HTML.parse(html, final_url)
      allow(receiver).to receive(:fetch_page_and_parse).with(detail_url).and_return(redirected_document)

      expect(receiver.from_url(detail_url)).to have_attributes(
        url: detail_url, image_url: 'https://www.irasutoya.com/2026/11/cat.png'
      )
    end
  end

  describe 'link traversal' do
    let(:detail_url) { 'https://example.com/illustration' }
    let(:receiver) { Class.new(Irasutoya::IrasutoLink).new(title: 'Cat', show_url: detail_url) }
    let(:illustration) { receiver.fetch_irasuto }
    let(:fetch_url) { detail_url }
    let(:load_page) { illustration }

    include_examples 'detail loading with receiver overrides'
    include_examples 'detail post validation'
    include_examples 'a deadline for the fetch override'

    describe 'a document-only parser override that calls super' do
      let(:html) do
        '<div class="post"><div class="title"><h2>Cat</h2></div><div class="entry"><img src="cat.png"></div></div>'
      end

      before do
        fetched_document = Nokogiri::HTML.parse(html, document_url)
        allow(receiver).to receive(:fetch_page_and_parse).with(detail_url).and_return(fetched_document)
        receiver.define_singleton_method(:parse_show_page) { |document:| super(document: document) }
      end

      context 'when the document has a final URL' do
        let(:document_url) { 'https://example.com/archive/post.html' }

        it 'resolves relative images against the final URL' do
          expect(illustration).to have_attributes(
            url: detail_url, title: 'Cat', image_url: 'https://example.com/archive/cat.png'
          )
        end
      end

      context 'when the document has no URL' do
        let(:document_url) { nil }

        it 'resolves relative images against the requested URL' do
          expect(illustration).to have_attributes(
            url: detail_url, title: 'Cat', image_url: 'https://example.com/cat.png'
          )
        end
      end
    end
  end
end
