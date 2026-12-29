# frozen_string_literal: true

RSpec.describe Irasutoya.const_get(:PageUrl) do
  describe '.request_url' do
    it 'normalizes a trusted HTTP URL to the HTTPS request URL the fetcher would use' do
      expect(described_class.request_url('http://www.irasutoya.com/search/label/Cats'))
        .to eq('https://www.irasutoya.com/search/label/Cats')
    end

    it 'preserves the query string' do
      expect(described_class.request_url('http://www.irasutoya.com/search?q=cat'))
        .to eq('https://www.irasutoya.com/search?q=cat')
    end

    it 'normalizes an empty path to the same key as a slash root path' do
      expect(described_class.request_url('https://www.irasutoya.com'))
        .to eq(described_class.request_url('https://www.irasutoya.com/'))
    end

    it 'drops the fragment' do
      expect(described_class.request_url('https://www.irasutoya.com/search#top'))
        .to eq('https://www.irasutoya.com/search')
    end

    it 'returns nil for an untrusted origin' do
      expect(described_class.request_url('https://example.com/page')).to be_nil
    end

    it 'returns nil for a malformed URL' do
      expect(described_class.request_url('https://www.irasutoya.com:bad/post.html')).to be_nil
    end
  end
end
