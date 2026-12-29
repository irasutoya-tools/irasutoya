# frozen_string_literal: true

module LosslessJpeg
  def rgb_jpeg_with_scans(selectors)
    pixel = File.binread('spec/files/images/pixel-lossless.jpeg')
    frame = [0xffc3, 17, 8, 2, 2, 3].pack('nnCnnC')
    components = 'RGB'.bytes.map { |id| [id, 0x11, 0].pack('C*') }.join
    huffman_table = pixel.byteslice(33...56)
    scans = selectors.chars.map { |id| pixel.byteslice(56...-2).tap { |scan| scan[5] = id } }
    "\xff\xd8".b + frame + components + huffman_table + scans.join + "\xff\xd9".b
  end
end
