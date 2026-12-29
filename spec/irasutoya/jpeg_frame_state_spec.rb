# frozen_string_literal: true

RSpec.describe Irasutoya.const_get(:ImageValidator).const_get(:Jpeg).const_get(:FrameState) do
  subject(:state) { described_class.new }

  let(:frame) { [8, 1, 1, 1, 7, 17, 0].pack('CnnC*') }
  let(:scan) { [1, 7, 0, 0, 63, 0].pack('C*') }

  it 'records a scan only after its selectors match an accepted frame' do
    expect(state.accept_scan?(scan)).to be(false)
    expect(state.accept_frame?(0xc0, frame)).to be(true)
    expect(state.accept_scan?(scan.chop)).to be(false)
    expect(state.accept_scan?([2, 7, 0, 8, 0, 0, 63, 0].pack('C*'))).to be(false)
    expect(state.scan_seen?).to be(false)
    expect(state.accept_scan?(scan)).to be(true)
    expect(state.scan_seen?).to be(true)
  end

  it 'applies the latest frame limits before recording a scan' do
    scan.setbyte(2, 0x22)
    expect(state.accept_frame?(0xc1, frame)).to be(true)
    expect(state.accept_scan?(scan)).to be(true)
    expect(state.accept_frame?(0xc0, frame)).to be(true)
    expect(state.accept_scan?(scan)).to be(false)
    expect(state.scan_seen?).to be(false)
    expect(state.accept_frame?(0xc1, frame)).to be(false)
  end

  it 'checks frame size and component count before accepting selectors' do
    expect(state.accept_frame?(0xc0, frame.chop)).to be(false)
    expect(state.accept_frame?(0xc0, [8, 1, 1, 0].pack('CnnC'))).to be(false)
    expect(state.accept_scan?(scan)).to be(false)
  end

  it 'keeps the previous scan state when a later frame has an invalid quantization table selector' do
    expect(state.accept_frame?(0xc0, frame)).to be(true)
    expect(state.accept_scan?(scan)).to be(true)

    frame.setbyte(8, 4)
    expect(state.accept_frame?(0xc1, frame)).to be(false)
    expect(state.scan_seen?).to be(true)
  end

  it 'requires a positive pixel count within the decode budget' do
    [0, 5121, 5120].each do |height|
      segment = [8, height, 8192, 1, 7, 17, 0].pack('CnnC*')
      expect(state.accept_frame?(0xc0, segment)).to eq(height == 5120)
    end
  end

  it 'uses the latest selectors but the first marker and precision for decoding' do
    expect(state.accept_frame?(0xc9, frame)).to be(true)
    expect(state.accept_frame?(0xc1, frame)).to be(false)
    expect(state.accept_scan?(scan)).to be(true)
    expect(state.accept_frame?(0xc1, [12, 1, 1, 1, 8, 17, 0].pack('CnnC*'))).to be(true)
    expect(state.scan_seen?).to be(false)
    expect(state.accept_scan?(scan)).to be(false)
    expect(state.accept_scan?([1, 8, 0, 0, 63, 0].pack('C*'))).to be(true)
    expect(state.decodable?).to be(true)
    expect(state.scalable?).to be(false)
  end

  it 'applies lossless scan limits only to the current frame' do
    lossless_scan = [1, 7, 0, 1, 0, 8].pack('C*')
    expect(state.accept_frame?(0xc0, frame)).to be(true)
    expect(state.accept_scan?(scan)).to be(true)
    expect(state.accept_frame?(0xc3, frame)).to be(true)
    expect(state.accept_scan?(lossless_scan)).to be(false)
    expect(state.scan_seen?).to be(false)
    expect(state.accept_scan?([1, 7, 0, 1, 0, 7].pack('C*'))).to be(true)
    expect(state.accept_frame?(0xc3, [12, 1, 1, 1, 7, 17, 0].pack('CnnC*'))).to be(true)
    expect(state.accept_scan?(lossless_scan)).to be(true)
    expect(state.accept_frame?(0xc0, frame)).to be(true)
    expect(state.accept_scan?(scan)).to be(true)
  end

  it 'skips native decoding for a high-precision first frame' do
    frame.setbyte(0, 12)
    expect(state.accept_frame?(0xc0, frame)).to be(false)
    expect(state.accept_frame?(0xc1, frame)).to be(true)
    expect(state.decodable?).to be(false)
  end
end
