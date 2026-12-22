# frozen_string_literal: true

require 'open3'
require 'rbconfig'

RSpec.describe 'Traversal limits' do
  let(:category) { Irasutoya::Category.new(title: 'Cats', list_url: 'https://www.irasutoya.com/search/label/cat') }

  it 'validates page limits only when enumeration starts and before any requests' do
    expect(Irasutoya::ResponseFetcher).not_to receive(:get)

    [nil, 0, -1, 1.5].each do |limit|
      results = [
        Irasutoya::Irasuto.each_search_result(query: 'cat', max_pages: limit),
        category.each_irasuto_link(max_pages: limit),
        Irasutoya::Irasuto.each_published_between(from: Date.new(2020), until: Date.new(2021), max_pages: limit)
      ]
      results.each do |links|
        expect { links.next }.to raise_error(ArgumentError, 'max_pages must be a positive integer')
      end
    end
  end

  it 'limits both search and category listings to 100 pages by default' do
    [Irasutoya::Irasuto, category].each do |source|
      page = 1
      expect(source).to receive(:fetch_page_and_parse).exactly(100).times do
        page += 1
        Nokogiri::HTML.parse(%(<a class="blog-pager-older-link" href="?page=#{page}">Next</a>))
      end
    end

    expect { Irasutoya::Irasuto.each_search_result(query: 'cat').next }
      .to raise_error(Irasutoya::PageLimitExceededError, /100 pages/)
    expect { category.each_irasuto_link.next }.to raise_error(Irasutoya::PageLimitExceededError, /100 pages/)
  end

  it 'enforces the default feed limit without loading the HTML page loader' do
    script = <<~RUBY
      require 'irasutoya/modules'
      require 'irasutoya/feed_count_cache'
      require 'irasutoya/irasuto'

      pages = 0
      Irasutoya::Irasuto.define_singleton_method(:summary_feed) do |*|
        abort 'Exceeded 100 feed requests' if pages == 100
        pages += 1
        { 'entry' => [{}], 'link' => [{ 'rel' => 'next' }] }
      end

      links = Irasutoya::Irasuto.each_published_between(from: Date.new(2020), until: Date.new(2021))
      abort 'Expected a lazy enumerator' unless links.is_a?(Enumerator) && pages.zero?
      begin
        links.next
      rescue Irasutoya::PageLimitExceededError
        p pages
      end
      abort 'PageLoader loaded' if Irasutoya.const_defined?(:PageLoader, false)
    RUBY

    lib = File.expand_path('../../lib', __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, '-I', lib, '-e', script)
    expect(status.success?).to be(true), output
    expect(output.chomp).to eq('100')
  end
end
