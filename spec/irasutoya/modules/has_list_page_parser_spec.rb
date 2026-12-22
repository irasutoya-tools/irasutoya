# frozen_string_literal: true

require 'open3'
require 'rbconfig'

RSpec.describe Irasutoya::Modules::HasListPageParser do
  it 'parses a listing card without loading PageLoader' do
    script = <<~RUBY
      require 'irasutoya/modules/has_list_page_parser'

      parser = Class.new { include Irasutoya::Modules::HasListPageParser }
      document = Object.new
      def document.css(*) = [self]
      def document.at_css(*) = self
      def document.text = 'Cat'
      def document.[](*) = '/cat'

      cards = parser.parse_list_page(document: document)
      abort cards.inspect unless cards == [{ title: 'Cat', show_url: '/cat', thumbnail_url: nil }]
      abort 'PageLoader loaded' if Irasutoya.const_defined?(:PageLoader, false)
    RUBY

    lib = File.expand_path('../../../lib', __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, '-I', lib, '-e', script)
    expect(status).to be_success, output
  end
end
