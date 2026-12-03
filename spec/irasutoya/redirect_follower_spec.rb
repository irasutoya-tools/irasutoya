# frozen_string_literal: true

RSpec.describe Irasutoya::RedirectFollower do
  def redirect_to(uri)
    described_class::Redirect.new(uri)
  end

  def page_uri(path)
    URI("https://example.com/#{path}")
  end

  def next_page(uri)
    redirect_to(page_uri(uri.path.delete_prefix('/').to_i + 1))
  end

  it 'returns the first non-redirect result without yielding again' do
    calls = []
    result = described_class.follow(page_uri('start'), 5) do |uri|
      calls << uri
      [:done, uri]
    end

    expect(result).to eq([:done, page_uri('start')])
    expect(calls).to eq([page_uri('start')])
  end

  it 'follows a Redirect to the next URI and yields again with it' do
    calls = []
    result = described_class.follow(page_uri('start'), 5) do |uri|
      calls << uri
      uri.path == '/start' ? redirect_to(page_uri('next')) : [:done, uri]
    end

    expect(result).to eq([:done, page_uri('next')])
    expect(calls).to eq([page_uri('start'), page_uri('next')])
  end

  it 'allows exactly max_redirects redirects before giving up on the final attempt' do
    attempts = 0
    result = described_class.follow(page_uri(0), 3) do |uri|
      attempts += 1
      uri == page_uri(3) ? [:done, uri] : next_page(uri)
    end

    expect(result).to eq([:done, page_uri(3)])
    expect(attempts).to eq(4)
  end

  it 'raises the default message after exceeding max_redirects' do
    expect { described_class.follow(page_uri(0), 2) { |uri| next_page(uri) } }
      .to raise_error(IOError, 'Too many HTTP redirects')
  end

  it 'raises a caller-supplied message after exceeding max_redirects' do
    expect do
      described_class.follow(page_uri(0), 2, too_many_redirects_message: 'Too many Irasutoya page redirects') do |uri|
        next_page(uri)
      end
    end.to raise_error(IOError, 'Too many Irasutoya page redirects')
  end
end
