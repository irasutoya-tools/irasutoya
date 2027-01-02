# frozen_string_literal: true

RSpec.describe Irasutoya.const_get(:ImageValidator).const_get(:Jpeg).const_get(:FrameState) do
  subject(:state) { described_class.new }

  let(:frame) { [8, 1, 1, 1, 7, 17, 0].pack('CnnC*') }
  let(:scan) { [1, 7, 0, 0, 63, 0].pack('C*') }

  def define_tables(id = 0)
    define_table(id)
    define_table(0x10 | id)
  end

  def define_table(selector)
    payload = [selector, 1].pack('CCx16')
    buffer = Irasutoya.const_get(:ImageValidator).const_get(:Jpeg).const_get(:ScanBuffer).new(StringIO.new(payload))
    state.tables.read(buffer, payload.bytesize)
  end

  [
    # Marker, process, accepts without tables, decodable, scalable
    [0xc0, :sequential, false, true, true],
    [0xc1, :sequential, false, true, true],
    [0xc2, :progressive, false, true, true],
    [0xc3, :lossless, false, false, false],
    [0xc5, :sequential, false, false, false],
    [0xc6, :progressive, false, false, false],
    [0xc7, :lossless, false, false, false],
    [0xc9, :sequential, true, true, false],
    [0xca, :progressive, true, true, false],
    [0xcb, :lossless, true, false, false],
    [0xcd, :sequential, true, false, false],
    [0xce, :progressive, true, false, false],
    [0xcf, :lossless, true, false, false]
  ].each do |marker, process, without_tables, decodable, scalable|
    it "checks scans and decoder support for SOF#{marker - 0xc0}" do
      initial_dc = [1, 7, 0, 0, 0, 0].pack('C*')
      header = case process
               when :sequential then scan
               when :progressive then initial_dc
               when :lossless then [1, 7, 0, 1, 0, 0].pack('C*')
               end
      expect(state.accept_frame?(marker, frame)).to be(true)
      expect(state.decodable?).to be(decodable)
      expect(state.scalable?).to be(scalable)
      expect(state.accept_scan?(header)).to be(without_tables)
      define_table(0)
      expect(state.accept_scan?(header)).to be(without_tables || process != :sequential)
      define_table(0x10)
      expect(state.accept_scan?(header)).to be(true)
      expect(state.accept_scan?(scan)).to be(process != :progressive)
      expect(state.accept_scan?(initial_dc)).to be(process != :sequential)
    end

    it "checks sample precision for SOF#{marker - 0xc0}" do
      [2, 12, 16, 17].each do |precision|
        frame.setbyte(0, precision)
        valid = process == :lossless ? precision <= 16 : marker != 0xc0 && precision == 12
        expect(described_class.new.accept_frame?(marker, frame)).to be(valid)
      end
    end
  end

  it 'records a scan only after its selectors match an accepted frame' do
    expect(state.accept_scan?(scan)).to be(false)
    expect(state.accept_frame?(0xc0, frame)).to be(true)
    expect(state.accept_scan?(scan)).to be(false)
    expect(state.scan_seen?).to be(false)
    define_tables
    expect(state.accept_scan?(scan.chop)).to be(false)
    expect(state.accept_scan?([2, 7, 0, 8, 0, 0, 63, 0].pack('C*'))).to be(false)
    expect(state.scan_seen?).to be(false)
    expect(state.accept_scan?(scan)).to be(true)
    expect(state.scan_seen?).to be(true)
  end

  it 'rejects empty, zero-component, truncated and oversized scan headers' do
    expect(state.accept_frame?(0xc9, frame)).to be(true)
    ['', [0, 0, 63, 0].pack('C*'), scan.chop, scan + "\0", [2, 7, 0, 0, 63, 0].pack('C*')].each do |header|
      expect(state.accept_scan?(header)).to be(false)
    end
    expect(state.scan_seen?).to be(false)
  end

  it 'checks both table selectors for each component of a sequential scan' do
    frame = [8, 1, 1, 2, 7, 17, 0, 8, 17, 0].pack('CnnC*')
    header = [2, 8, 0x01, 7, 0x10, 0, 63, 0].pack('C*')
    expect(state.accept_frame?(0xc0, frame)).to be(true)
    define_tables
    define_table(0x11)
    expect(state.accept_scan?(header)).to be(false)
    define_table(1)
    expect(state.accept_scan?(header)).to be(true)
  end

  it 'requires a DC table only for the initial progressive DC scan' do
    expect(state.accept_frame?(0xc2, frame)).to be(true)
    expect(state.accept_scan?([1, 7, 0, 0, 0, 1].pack('C*'))).to be(false)
    define_table(0)
    expect(state.accept_scan?([1, 7, 0, 0, 0, 1].pack('C*'))).to be(true)
    expect(state.accept_scan?([1, 7, 0x10, 0, 0, 0x10].pack('C*'))).to be(true)
  end

  it 'requires only the selected AC table for progressive AC refinement' do
    expect(state.accept_frame?(0xc2, frame)).to be(true)
    define_table(0x10)
    expect(state.accept_scan?([1, 7, 0, 1, 63, 1].pack('C*'))).to be(true)
    header = [1, 7, 0x12, 1, 63, 0x10].pack('C*')
    expect(state.accept_scan?(header)).to be(false)
    define_table(0x12)
    expect(state.accept_scan?(header)).to be(true)
  end

  it 'checks every component before recording a refinement and resets levels for each frame' do
    components = [8, 1, 1, 2, 7, 17, 0, 8, 17, 0].pack('CnnC*')
    refinement = [2, 7, 0, 8, 0, 0, 0, 0x21].pack('C*')
    expect(state.accept_frame?(0xca, components)).to be(true)
    expect(state.accept_scan?([1, 7, 0, 0, 0, 2].pack('C*'))).to be(true)
    expect(state.accept_scan?(refinement)).to be(false)
    expect(state.accept_scan?([1, 8, 0, 0, 0, 2].pack('C*'))).to be(true)
    expect(state.accept_scan?(refinement)).to be(true)
    expect(state.accept_frame?(0xca, components)).to be(true)
    expect(state.accept_scan?([1, 7, 0, 0, 0, 0x10].pack('C*'))).to be(false)
  end

  it 'requires a defined DC table and a zero AC selector for lossless scans' do
    expect(state.accept_frame?(0xc3, frame)).to be(true)
    header = [1, 7, 0x30, 1, 0, 0].pack('C*')
    expect(state.accept_scan?(header)).to be(false)
    define_table(3)
    expect(state.accept_scan?(header)).to be(true)
    header.setbyte(2, 0x31)
    expect(state.accept_scan?(header)).to be(false)
  end

  it 'applies the latest frame limits before recording a scan' do
    define_tables(2)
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
    define_tables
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
    latest_scan = [1, 8, 0, 0, 63, 0].pack('C*')
    expect(state.accept_scan?(latest_scan)).to be(false)
    define_tables
    expect(state.accept_scan?(scan)).to be(false)
    expect(state.accept_scan?(latest_scan)).to be(true)
    expect(state.decodable?).to be(true)
    expect(state.scalable?).to be(false)
  end

  it 'skips native decoding for a high-precision first frame' do
    frame.setbyte(0, 12)
    expect(state.accept_frame?(0xc0, frame)).to be(false)
    expect(state.accept_frame?(0xc1, frame)).to be(true)
    expect(state.decodable?).to be(false)
  end
end
