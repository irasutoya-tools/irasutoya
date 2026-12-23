# frozen_string_literal: true

require 'open3'
require 'tmpdir'
require 'yaml'

RSpec.describe 'Contributor decoder setup' do
  let(:guide) { File.read(File.expand_path('../CONTRIBUTING.md', __dir__)) }
  let(:workflow) { YAML.safe_load_file(File.expand_path('../.github/workflows/test.yml', __dir__)) }
  let(:steps) { workflow.dig('jobs', 'test', 'steps') }

  { 'TurboJPEG' => 'package', 'libwebp' => 'archive' }.each do |decoder, variable|
    context "with the #{decoder} download" do
      let(:commands) { guide.scan(/^```sh\n(.*?)^```/m).flatten.find { |block| block.include?("#{variable}=") } }

      it 'uses the SHA-256 checksum pinned in CI' do
        setup = steps.filter_map { |step| step['run'] }.find { |run| run.include?("#{variable}=") }
        checksum = setup[/[a-f0-9]{64}  \$#{variable}" \| sha256sum --check/]
        expect(checksum).not_to be_nil
        expect(commands).to include(checksum)
      end

      it 'stops before extraction or compilation when the download is corrupt' do
        skip 'Ubuntu setup requires GNU sha256sum' unless RUBY_PLATFORM.include?('linux')

        Dir.mktmpdir do |directory|
          output, status = Open3.capture2e({ 'TMPDIR' => directory }, 'bash', '-c', stubs + commands)
          expect(status).not_to be_success
          expect(output).to include('FAILED')
          expect(output).not_to include('unexpected command')
        end
      end
    end
  end

  it 'verifies cached TurboJPEG packages before extraction without downloading them again' do
    skip 'Ubuntu setup requires GNU sha256sum' unless RUBY_PLATFORM.include?('linux')

    setup = steps.find { |step| step['name'] == 'Set up TurboJPEG' }.fetch('run')
    Dir.mktmpdir do |directory|
      File.write(File.join(directory, 'libjpeg-turbo.deb'), 'corrupt')
      script = stubs + "curl() { echo 'unexpected download'; }\n" + setup
      output, status = Open3.capture2e({ 'RUNNER_TEMP' => directory }, 'bash', '-e', '-c', script)
      expect(status).not_to be_success
      expect(output).to include('FAILED')
      expect(output).not_to include('unexpected')
    end
  end

  let(:stubs) do
    <<~'BASH'
      export LC_ALL=C
      curl() { echo corrupt > "${!#}"; }
      dpkg-deb() { echo 'unexpected command'; }
      sudo() { echo 'unexpected command'; }
      tar() { echo 'unexpected command'; }
      cmake() { echo 'unexpected command'; }
    BASH
  end
end
