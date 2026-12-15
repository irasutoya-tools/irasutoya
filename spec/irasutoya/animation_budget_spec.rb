# frozen_string_literal: true

RSpec.describe Irasutoya.const_get(:ImageValidator).const_get(:AnimationBudget) do
  subject(:budget) { described_class.new }

  it 'starts with no accepted frames' do
    expect(budget.any_frames?).to be(false)
  end

  it 'accepts 1024 small frames and skips validation of the next frame' do
    1024.times { expect(budget.accept_frame?(1) { true }).to be(true) }
    expect(budget.any_frames?).to be(true)
    expect(budget.accept_frame?(1) { raise 'Unexpected validation' }).to be(false)
  end

  it 'allows exactly 41,943,040 pixels across frames and skips oversized frames' do
    expect(budget.accept_frame?(41_943_039) { true }).to be(true)
    expect(budget.accept_frame?(2) { raise 'Unexpected validation' }).to be(false)
    expect(budget.accept_frame?(1) { true }).to be(true)
    expect(budget.accept_frame?(1) { raise 'Unexpected validation' }).to be(false)
  end

  it 'does not charge failed validation against either limit' do
    expect(budget.accept_frame?(41_943_040) { false }).to be(false)
    expect(budget.any_frames?).to be(false)
    1024.times { expect(budget.accept_frame?(40_960) { true }).to be(true) }
  end
end
