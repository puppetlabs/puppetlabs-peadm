# frozen_string_literal: true

require 'spec_helper'
require_relative '../../tasks/get_code_manager_config'

# The paths of the files that peadm copies as root (see the alias).
describe 'Peadm::Code_manager_file_path' do
  allowed = [
    '/etc/puppetlabs/puppetserver/ssh/id-control_repo.rsa',
    '/etc/puppetlabs/r10k/keys/team.rsa',
    "/etc/puppetlabs/it's!/key",
    '/etc/puppetlabs/ssh/clé.rsa',
    '/keys/..hidden',
  ]
  rejected = [
    '',
    'relative/key.rsa',
    '/',
    '/keys/',
    '/keys/../etc/shadow',
    '/keys/..',
    "/keys/a\nb.rsa",
    "/keys/a#{0x200e.chr(Encoding::UTF_8)}b.rsa",
    # The last character is checked by its own class in the alias.
    "/keys/a.rsa\n",
    "/keys/a.rsa\u2028",
    "/keys/a\u2029b.rsa",
    "/keys/a.rsa\u2029",
    "/keys/a.rsa#{0x200e.chr(Encoding::UTF_8)}",
    "/keys/a.rsa\x00",
    "/keys/a\u2028b.rsa",
    "/keys/a\u0085b.rsa",
    "/keys/a\x7fb.rsa",
  ]

  allowed.each do |path|
    it { is_expected.to allow_value(path) }
  end

  rejected.each do |path|
    it { is_expected.not_to allow_value(path) }
  end

  # The task checks a path before it names it, and the plans check it again
  # (a path that the plans reject, that the task passed, would make the plan
  # drop every file): the two must agree.
  describe 'the task check, safe_path?' do
    let(:task) { GetCodeManagerConfig.new }

    (allowed + rejected).each do |path|
      it "agrees with the alias on #{path.inspect}" do
        expect(task.send(:safe_path?, path)).to eq(allowed.include?(path))
      end
    end
  end
end
