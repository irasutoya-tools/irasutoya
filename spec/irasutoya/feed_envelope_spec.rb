# frozen_string_literal: true

RSpec.describe Irasutoya::Irasuto, 'Blogger feed envelope' do
  let(:error_message) { 'Malformed Blogger response: expected a feed object' }

  ['{}', '{"feed":null}', '{"feed":[]}', '{"feed":"invalid"}', '{"feed":42}', '{"feed":false}'].each do |json|
    context "with #{json}" do
      it 'rejects the malformed recent feed' do
        allow(Irasutoya::ResponseFetcher).to receive(:get).with(/alt=json\z/, any_args).and_return([json, nil])

        expect { described_class.recent }.to raise_error(TypeError, error_message)
      end

      it 'rejects the malformed publication feed' do
        allow(Irasutoya::ResponseFetcher).to receive(:get).with(/alt=json&published-min=/, any_args)
                                                          .and_return([json, nil])

        expect { described_class.each_published_between(from: Date.new(2020, 1, 1), until: Date.new(2020, 2, 1)).to_a }
          .to raise_error(TypeError, error_message)
      end

      it 'rejects the malformed random feed before choosing an index' do
        allow(Irasutoya::ResponseFetcher).to receive(:get).with(/alt=json-in-script\z/, any_args)
                                                          .and_return(["callback(#{json});", nil])
        expect(Random).not_to receive(:rand)

        expect { described_class.random }.to raise_error(TypeError, error_message)
      end
    end
  end
end
