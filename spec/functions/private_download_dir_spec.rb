# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

# download_file writes to <project>/downloads/<destination>/<target>/,
# creating directories with the default mode and giving the local copy the
# source file's mode (at least 0600). peadm::private_download_dir makes
# <destination> mode 0700 first, so a secret with group or other read bits
# cannot be read by other users of the machine running Bolt.
describe 'peadm::private_download_dir' do
  let(:project_dir) { Dir.mktmpdir('private_download_dir') }
  let(:downloads) { Pathname.new(File.join(project_dir, 'downloads')) }
  # A stand-in for the Bolt project a plan runs in: the function uses its
  # downloads directory, and Puppet's loaders ask whether to load it as a module.
  let(:project) do
    Struct.new(:downloads) {
      def load_as_module?
        false
      end
    }.new(downloads)
  end

  after(:each) { FileUtils.rm_rf(project_dir) }

  def mode_of(path)
    File.stat(path).mode & 0o777
  end

  around(:each) do |example|
    Puppet.override(bolt_project: project) { example.run }
  end

  it 'creates the directory with mode 0700 and returns nothing' do
    is_expected.to run.with_params('code-manager-key').and_return(nil)
    expect(mode_of(downloads + 'code-manager-key')).to eq(0o700)
  end

  # An earlier run (or an older peadm) may have left it with the default mode.
  it 'makes an existing directory mode 0700' do
    FileUtils.mkdir_p(downloads + 'code-manager-key', mode: 0o755)
    File.chmod(0o755, downloads + 'code-manager-key')

    is_expected.to run.with_params('code-manager-key').and_return(nil)
    expect(mode_of(downloads + 'code-manager-key')).to eq(0o700)
  end

  it 'returns the reason, naming the path, when the directory cannot be made' do
    FileUtils.mkdir_p(downloads)
    File.write(downloads + 'code-manager-key', 'a file, not a directory')

    is_expected.to run.with_params('code-manager-key').and_return(a_string_including((downloads + 'code-manager-key').to_s))
  end

  # download_file would refuse an absolute path or a '.' or '..' segment, and
  # strips surrounding blanks. This takes only one plain directory name, so it
  # can only ever touch a directory under downloads/, the one download_file uses.
  ['/etc/puppetlabs', '..', '.', 'a/b', ' code-manager-key', ''].each do |destination|
    it "refuses #{destination.inspect}, which is not one plain directory name" do
      is_expected.to run.with_params(destination).and_raise_error(ArgumentError)
    end
  end

  it 'does not catch errors that are not about the file system' do
    allow(FileUtils).to receive(:mkdir_p).and_raise(ArgumentError, 'a bug')

    is_expected.to run.with_params('code-manager-key').and_raise_error(ArgumentError, 'a bug')
  end
end
