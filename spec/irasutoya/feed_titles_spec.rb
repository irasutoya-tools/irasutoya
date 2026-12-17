# frozen_string_literal: true

RSpec.describe Irasutoya::Irasuto, 'feed titles' do
  let(:title) { "\u3000猫のイラスト\u00a0" }

  before do
    entries = ["\u3000", "\u00a0", title].map.with_index do |text, index|
      {
        'title' => { '$t' => text },
        'published' => { '$t' => '2020-01-15T00:00:00Z' },
        'link' => [{ 'rel' => 'alternate', 'href' => "https://www.irasutoya.com/2020/01/post#{index}.html" }]
      }
    end
    allow(described_class).to receive(:summary_feed).and_return({ 'entry' => entries })
  end

  it 'omits Unicode whitespace-only titles and preserves meaningful titles in recent results' do
    expect(described_class.recent.map(&:title)).to eq([title])
  end

  it 'applies the same title check to publication date results' do
    links = described_class.each_published_between(from: Date.new(2020, 1, 1), until: Date.new(2020, 2, 1))

    expect(links.map(&:title)).to eq([title])
  end
end
