# frozen_string_literal: true

RSpec.describe 'Listing detail URLs' do
  let(:document) do
    Nokogiri::HTML.parse(File.read('spec/files/list_with_detail_urls.html'),
                         'https://www.irasutoya.com/2018/09/index.html')
  end
  let(:expected_urls) do
    %w[
      http://www.irasutoya.com/2018/09/mouse.html
      https://www.irasutoya.com/2020/01/cat.html#photo
      https://www.irasutoya.com/2020/01/dog.html#photo
      https://www.irasutoya.com/2018/09/bird.html
    ]
  end

  it 'returns only trusted search links resolved against the effective listing URL' do
    allow(Irasutoya::Irasuto).to receive(:fetch_page_and_parse).and_return(document)

    expect(Irasutoya::Irasuto.search(query: 'animals').map(&:show_url)).to eq(expected_urls)
    expect(Irasutoya::Irasuto.each_search_result(query: 'animals').map(&:show_url)).to eq(expected_urls)
  end

  it 'fetches the post for a relative detail link with a fragment' do
    allow(Irasutoya::Irasuto).to receive(:fetch_page_and_parse).and_return(document)
    http = stub_page_http
    stub_html(http, File.read('spec/files/show.html'), path: '/2020/01/cat.html')

    link = Irasutoya::Irasuto.search(query: 'animals').find { |result| result.title == 'Cat' }
    expect(link.fetch_irasuto.url).to eq('https://www.irasutoya.com/2020/01/cat.html#photo')
  end

  it 'returns only trusted category links resolved against the effective listing URL' do
    category = Irasutoya::Category.new(title: 'Animals', list_url: 'https://www.irasutoya.com/search/label/animals')
    allow(category).to receive(:fetch_page_and_parse).and_return(document)

    expect(category.fetch_irasuto_links.map(&:show_url)).to eq(expected_urls)
    expect(category.each_irasuto_link.map(&:show_url)).to eq(expected_urls)
  end
end
