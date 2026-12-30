# frozen_string_literal: true

RSpec.describe Irasutoya::Irasuto, 'Blogger feed envelope' do
  let(:error_message) { 'Malformed Blogger response: expected a feed object' }
  let(:request_options) { { max_bytes: 1024 * 1024, follow_redirects: false } }

  malformed_objects = ['{}', '{"feed":null}', '{"feed":[]}', '{"feed":"invalid"}', '{"feed":42}', '{"feed":false}']

  (malformed_objects + ['null', '[{"feed":{}}]', '42']).each do |json|
    context "with #{json}" do
      it 'rejects the malformed recent feed' do
        allow(Irasutoya::ResponseFetcher).to receive(:get).with(/alt=json\z/, **request_options).and_return([json, nil])

        expect { described_class.recent }.to raise_error(TypeError, error_message)
      end

      it 'rejects the malformed publication feed' do
        allow(Irasutoya::ResponseFetcher).to receive(:get).with(/alt=json&published-min=/, **request_options)
                                                          .and_return([json, nil])

        expect { described_class.each_published_between(from: Date.new(2020, 1, 1), until: Date.new(2020, 2, 1)).to_a }
          .to raise_error(TypeError, error_message)
      end

      it 'rejects the malformed random feed before choosing an index' do
        allow(Irasutoya::ResponseFetcher).to receive(:get).with(/alt=json-in-script\z/, **request_options)
                                                          .and_return(["callback(#{json});", nil])
        expect(Random).not_to receive(:rand)

        expect { described_class.random }.to raise_error(TypeError, error_message)
      end
    end
  end

  it 'rejects trailing content after a long run of whitespace' do
    body = "callback({})#{' ' * 32_768}x"
    allow(Irasutoya::ResponseFetcher).to receive(:get).with(/alt=json-in-script\z/, **request_options)
                                                      .and_return([body, nil])

    expect { described_class.random }.to raise_error(TypeError, 'no implicit conversion of nil into String')
  end

  it 'rejects an array-wrapped count without caching it' do
    body = 'callback([{"feed":{"openSearch$totalResults":{"$t":"2"}}}])'
    expect(Irasutoya::ResponseFetcher).to receive(:get).with(/alt=json-in-script\z/, **request_options)
                                                       .twice.and_return(["#{body} ;\n", nil], ["#{body}\n", nil])
    expect(Random).not_to receive(:rand)

    2.times { expect { described_class.random }.to raise_error(TypeError, error_message) }
  end
end
