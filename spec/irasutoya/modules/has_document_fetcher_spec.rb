# frozen_string_literal: true

RSpec.describe Irasutoya::Modules::HasDocumentFetcher do
  let(:page_url) { 'https://www.irasutoya.com/page' }

  def fetch_page(url)
    Irasutoya::IrasutoLink.new(title: 'Irasuto', show_url: url).fetch_page_and_parse(url)
  end

  def redirect_to(location)
    response = Net::HTTPFound.new('1.1', '302', 'Found')
    response['Location'] = location
    response['Content-Length'] = '0'
    allow(response).to receive(:read_body)
    response
  end

  %w[
    https://example.com/page
    https://www.irasutoya.com.example.com/page
    https://www.irasutoya.com@example.com/page
    https://user@www.irasutoya.com/page
    https://www.irasutoya.com:8443/page
    ftp://www.irasutoya.com/page
  ].each do |url|
    it "rejects #{url} before opening a connection" do
      expect(Net::HTTP).not_to receive(:new)

      expect { fetch_page(url) }.to raise_error(ArgumentError, 'Untrusted Irasutoya page URL')
    end
  end

  it 'reports only the scheme of an unsupported proxy configured with credentials' do
    proxy = URI('socks5://proxy-user:proxy-password@proxy.example:1080')
    allow_any_instance_of(URI::HTTPS).to receive(:find_proxy).and_return(proxy)

    expect { fetch_page(page_url) }.to raise_error(RuntimeError, 'Unsupported proxy scheme: socks5')
  end

  {
    'a literal colon in the password' => ['alice:a:b', 'alice', 'a:b'],
    'percent escapes in both credentials' => ['al%69ce:p%40ss', 'alice', 'p@ss'],
    'literal plus signs in both credentials' => ['alice+proxy:p+ss', 'alice+proxy', 'p+ss']
  }.each do |description, (userinfo, username, password)|
    it "fetches pages through an HTTP proxy with #{description}" do
      proxy = URI("http://#{userinfo}@proxy.example:8080")
      allow_any_instance_of(URI::HTTPS).to receive(:find_proxy).and_return(proxy)
      http = stub_page('show.html')
      expect(Net::HTTP).to receive(:new)
        .with('www.irasutoya.com', 443, 'proxy.example', 8080, username, password).and_return(http)

      expect(fetch_page(page_url)).to be_a(Nokogiri::HTML::Document)
    end
  end

  it 'parses the buffered response directly using the response URL and charset' do
    stub_page('show.html')
    expect(Nokogiri::HTML).to receive(:parse).with(an_instance_of(StringIO), page_url, 'utf-8').and_call_original

    expect(fetch_page(page_url)).to be_a(Nokogiri::HTML::Document)
  end

  it 'times out a standalone fetch and starts a fresh timer on retry' do
    stub_page('show.html')
    stub_const('Irasutoya::Modules::HasDocumentFetcher::FETCH_TIMEOUT', 0.05)
    allow(Nokogiri::HTML).to receive(:parse) { sleep 0.2 }

    expect { fetch_page(page_url) }.to raise_error(Timeout::Error)
    expect { fetch_page(page_url) }.to raise_error(Timeout::Error)
  end

  it 'follows relative redirects and upgrades trusted HTTP redirect targets to HTTPS' do
    http = stub_page('show.html')
    first_redirect = redirect_to('/next')
    final_redirect = redirect_to('http://www.irasutoya.com:80/final')
    allow(http).to receive(:request_get).with('/page').and_yield(first_redirect).and_return(first_redirect)
    allow(http).to receive(:request_get).with('/next').and_yield(final_redirect).and_return(final_redirect)

    expect(fetch_page(page_url)).to be_a(Nokogiri::HTML::Document)
    expect(http).to have_received(:request_get).with('/final')
    expect(http.use_ssl?).to be(true)
  end

  it 'rejects an off-origin redirect after a trusted redirect' do
    http = stub_page_http
    first_redirect = redirect_to('/next')
    final_redirect = redirect_to('//example.com/page')
    expect(http).to receive(:request_get).with('/page').ordered.and_yield(first_redirect).and_return(first_redirect)
    expect(http).to receive(:request_get).with('/next').ordered.and_yield(final_redirect).and_return(final_redirect)

    expect { fetch_page(page_url) }.to raise_error(ArgumentError, 'Untrusted Irasutoya page URL')
  end

  it 'detects a self-redirect after one request' do
    http = stub_page_http
    redirect = redirect_to('#fragment')
    expect(http).to receive(:request_get).with('/page').once.and_yield(redirect).and_return(redirect)

    expect { fetch_page(page_url) }.to raise_error(IOError, 'Irasutoya page redirect cycle detected')
  end

  it 'detects a cycle across two URLs after two requests' do
    http = stub_page_http
    first_redirect = redirect_to('?page=2')
    final_redirect = redirect_to('http://WWW.IRASUTOYA.COM:80/page#fragment')
    expect(http).to receive(:request_get).with('/page').ordered.and_yield(first_redirect).and_return(first_redirect)
    expect(http).to receive(:request_get).with('/page?page=2').ordered
                                         .and_yield(final_redirect).and_return(final_redirect)

    expect { fetch_page(page_url) }.to raise_error(IOError, 'Irasutoya page redirect cycle detected')
  end

  it 'limits a chain of distinct redirect URLs to eleven requests' do
    http = stub_page_http
    11.times do |index|
      path = index.zero? ? '/page' : "/page/#{index}"
      redirect = redirect_to("/page/#{index + 1}")
      expect(http).to receive(:request_get).with(path).ordered.and_yield(redirect).and_return(redirect)
    end

    expect { fetch_page(page_url) }.to raise_error(IOError, 'Too many Irasutoya page redirects')
  end

  describe '.trusted_request_url' do
    it 'normalizes a trusted HTTP URL to the HTTPS request URL the fetcher would use' do
      expect(described_class.trusted_request_url('http://www.irasutoya.com/search/label/Cats'))
        .to eq('https://www.irasutoya.com/search/label/Cats')
    end

    it 'preserves the query string' do
      expect(described_class.trusted_request_url('http://www.irasutoya.com/search?q=cat'))
        .to eq('https://www.irasutoya.com/search?q=cat')
    end

    it 'normalizes an empty path to the same key as a slash root path' do
      expect(described_class.trusted_request_url('https://www.irasutoya.com'))
        .to eq(described_class.trusted_request_url('https://www.irasutoya.com/'))
    end

    it 'drops the fragment' do
      expect(described_class.trusted_request_url('https://www.irasutoya.com/search#top'))
        .to eq('https://www.irasutoya.com/search')
    end

    it 'returns nil for an untrusted origin' do
      expect(described_class.trusted_request_url('https://example.com/page')).to be_nil
    end

    it 'returns nil for a malformed URL' do
      expect(described_class.trusted_request_url('https://www.irasutoya.com:bad/post.html')).to be_nil
    end
  end
end
