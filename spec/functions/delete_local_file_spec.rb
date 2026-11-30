# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

# Bolt's file::delete raises a plain Errno error, which a plan's catch_errors
# does not catch (it only rescues Bolt errors). peadm::delete_local_file
# returns the failure as text instead, so a plan can report it and carry on.
describe 'peadm::delete_local_file' do
  let(:dir) { Dir.mktmpdir('delete_local_file') }
  let(:file) { File.join(dir, 'secret.tar.gz').tap { |path| File.write(path, 'secret') } }

  after(:each) { FileUtils.rm_rf(dir) }

  it 'deletes the file and returns nothing' do
    is_expected.to run.with_params(file).and_return(nil)
    expect(File).not_to exist(file)
  end

  it 'returns nothing when the file is already gone' do
    is_expected.to run.with_params(File.join(dir, 'missing')).and_return(nil)
  end

  it 'returns the reason, naming the path, when the file cannot be deleted' do
    allow(File).to receive(:delete).and_call_original
    allow(File).to receive(:delete).with(file).and_raise(Errno::EACCES, file)

    is_expected.to run.with_params(file).and_return("Permission denied - #{file}")
    expect(File).to exist(file)
  end

  it 'returns the reason, not an error, for a path that is a directory' do
    is_expected.to run.with_params(dir).and_return(a_string_including(dir))
    expect(File).to exist(dir)
  end

  it 'does not catch errors that are not about the file system' do
    allow(File).to receive(:delete).and_call_original
    allow(File).to receive(:delete).with(file).and_raise(ArgumentError, 'a bug')

    is_expected.to run.with_params(file).and_raise_error(ArgumentError, 'a bug')
  end
end
