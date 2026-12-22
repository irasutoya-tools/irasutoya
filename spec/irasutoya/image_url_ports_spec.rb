# frozen_string_literal: true

RSpec.describe Irasutoya::Irasuto do
  let(:post_url) { 'https://www.irasutoya.com/post.html' }
  let(:invalid) { 'https://example.com:65536/image.png' }
  let(:maximum) { 'https://example.com:65535/image.png' }

  it 'keeps listing cards and omits only thumbnails with invalid ports' do
    cards = [invalid, maximum].map do |source|
      <<~HTML
        <div class="box">
          <div class="boxim"><a href="#{post_url}"><script>
            document.write(bp_thumbnail_resize("#{source}", 72));
          </script></a></div>
          <h2><a href="#{post_url}">Illustration</a></h2>
        </div>
      HTML
    end
    stub_html(stub_page_http, cards.join)

    expect(described_class.search(query: 'art').map(&:thumbnail_url)).to eq([nil, maximum])
  end

  it 'skips invalid ports and keeps the remaining images in source order' do
    stub_images(invalid, maximum, '//example.com:65536/other.png', 'https://example.com/last.png')

    expect(described_class.from_url(post_url).image_urls).to eq([maximum, 'https://example.com/last.png'])
  end

  it 'rejects a post when all image ports are out of range' do
    stub_images(invalid, 'https://example.com:0/zero.png', 'http://example.com:99999/other.png')

    expect { described_class.from_url(post_url) }
      .to raise_error(ArgumentError, 'URL does not point to an Irasutoya illustration post')
  end

  def stub_images(*sources)
    stub_html(stub_page_http, <<~HTML)
      <div class="post">
        <div class="title"><h2>Illustration</h2></div>
        <div class="entry">#{sources.map { |src| %(<img src="#{src}">) }.join}</div>
      </div>
    HTML
  end
end
