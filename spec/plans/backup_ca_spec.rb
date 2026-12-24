require 'spec_helper'

describe 'peadm::backup_ca' do
  include BoltSpec::Plans

  let(:params) { { 'target' => 'myserver.example.com' } }
  let(:backup_dir) { '/tmp/pe-backup-1970-01-01T000000Z' }
  let(:make_dir) { "mkdir -m 0711 #{backup_dir}" }
  let(:ca_export) { '/opt/puppetlabs/bin/puppetserver ca storage --export' }
  let(:cleanup) { "rm -rf #{backup_dir}" }
  let(:certs_backup) { "umask 0077 && /opt/puppetlabs/bin/puppet-backup create --dir=#{backup_dir} --name=ca_backup.tgz --scope=certs\n" }

  before(:each) do
    # Fixed timestamp, so the backup directory is always /tmp/pe-backup-1970-01-01T000000Z
    allow(Puppet::Pops::Time::Timestamp).to receive(:now).and_return(Puppet::Pops::Time::Timestamp.new(0))
    allow_out_message
  end

  # Runs the plan with the CA backend check answering `backend`, and returns
  # the plan result and every command run, in order. A command containing
  # `fail_on` returns an error instead, with Bolt's message `fail_msg` and
  # `fail_stderr` as its stderr.
  # The traversal check (PE-49202) answers `access`.
  def run_with_ca_backend(backend, plan_params = params, fail_on: nil, access: 'ok', fail_stderr: '', fail_msg: 'failed')
    call_log = []
    allow_any_command.return do |targets:, command:, **|
      call_log << command
      results = targets.map do |target|
        if Array(fail_on).any? { |f| command.include?(f) }
          Bolt::Result.new(target, value: { 'stdout' => '', 'stderr' => fail_stderr },
                                   error: { 'msg' => fail_msg, 'kind' => 'peadm/test-failure' })
        else
          stdout = if command.include?('database-storage-service')
                     "#{backend}\n"
                   elsif command.include?('runuser -u pe-postgres -- test -x')
                     "#{access}\n"
                   else
                     ''
                   end
          Bolt::Result.new(target, value: { 'stdout' => stdout })
        end
      end
      Bolt::ResultSet.new(results)
    end
    [run_plan('peadm::backup_ca', plan_params), call_log]
  end

  def traversal_check?(command)
    command.include?('runuser -u pe-postgres -- test -x')
  end

  # puppet-backup stages part of a certs backup as pe-postgres, which cannot
  # enter a root-only 0700 directory; mkdir without -p refuses an existing one
  # (PE-48629). The archive (CA private key) is written under umask 0077.
  it 'creates a new 0711 backup directory, then backs up under umask 0077' do
    result, call_log = run_with_ca_backend('filesystem')
    expect(result).to be_ok
    expect(call_log).to include(make_dir, certs_backup)
    expect(call_log.index(make_dir)).to be < call_log.index(certs_backup)
  end

  # The cleanup on failure runs rm -rf on the backup folder. That is safe only
  # because mkdir has no -p, so the folder is always one this run created.
  # Keep it that way.
  it 'never creates the backup folder with mkdir -p, which the cleanup relies on' do
    _, call_log = run_with_ca_backend('database')
    mkdirs = call_log.select { |c| c.start_with?('mkdir') }
    expect(mkdirs).to eq([make_dir])
    expect(mkdirs.first.split).not_to include('-p')
  end

  it 'shell-quotes a custom output_directory and returns the archive path inside it' do
    custom = '/backups/my dir'
    dir = "#{custom}/pe-backup-1970-01-01T000000Z"
    result, call_log = run_with_ca_backend('filesystem', params.merge('output_directory' => custom))
    expect(result).to be_ok
    expect(call_log).to include(%(mkdir -m 0711 "#{dir}"))
    expect(call_log).to include(%(umask 0077 && /opt/puppetlabs/bin/puppet-backup create --dir="#{dir}" --name=ca_backup.tgz --scope=certs\n))
    expect(result.value).to eq('path' => "#{dir}/ca_backup.tgz")
  end

  it 'returns the path of the CA backup archive' do
    result, = run_with_ca_backend('filesystem')
    expect(result.value).to eq('path' => "#{backup_dir}/ca_backup.tgz")
  end

  # With a database-backed CA the on-disk CA files (incl. the serial counter)
  # lag behind the pe-ca database, so they must be exported first.
  it 'exports a database-backed CA to disk before backing up the certs scope' do
    result, call_log = run_with_ca_backend('database')
    expect(result).to be_ok
    expect(call_log).to include(certs_backup)
    expect(call_log.count(ca_export)).to eq(1)
    expect(call_log.index(ca_export)).to be < call_log.index(certs_backup)
  end

  it 'does not export a filesystem-backed CA' do
    result, call_log = run_with_ca_backend('filesystem')
    expect(result).to be_ok
    expect(call_log).to include(certs_backup)
    expect(call_log).not_to include(ca_export)
  end

  it 'stops before backing up when the CA export fails' do
    result, call_log = run_with_ca_backend('database', fail_on: 'ca storage --export')
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('bolt/run-failure')
    expect(call_log).to include(ca_export)
    expect(call_log).not_to include(certs_backup)
  end

  # A failed mkdir (folder already exists, perhaps planted, or output_directory
  # missing) must stop the plan before it touches the CA.
  # The CA backend probe and the traversal check are read-only and run first.
  it 'stops before exporting the CA, and removes nothing, when the backup directory cannot be created' do
    result, call_log = run_with_ca_backend('database', fail_on: 'mkdir -m 0711')
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('bolt/run-failure')
    expect(call_log.last).to eq(make_dir)
    expect(call_log).not_to include(ca_export, certs_backup, cleanup)
  end

  # The plan must not return the path of an archive that was never written,
  # and must not leave its half-made backup folder behind (PE-49202).
  it 'removes the backup folder and fails with the original error when puppet-backup fails' do
    result, call_log = run_with_ca_backend('database', fail_on: 'puppet-backup create')
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('bolt/run-failure')
    expect(result.value.msg).to include('puppet-backup create')
    expect(call_log.last(2)).to eq([certs_backup, cleanup])
  end

  it 'removes the backup folder and fails with the original error when the CA export fails' do
    result, call_log = run_with_ca_backend('database', fail_on: 'ca storage --export')
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('bolt/run-failure')
    expect(result.value.msg).to include('ca storage --export')
    expect(call_log.last(2)).to eq([ca_export, cleanup])
  end

  it 'still fails with the original error when removing the backup folder fails' do
    expect_out_message.with_params("Warning: could not remove #{backup_dir} on myserver.example.com (failed); remove it by hand")
    result, call_log = run_with_ca_backend('database', fail_on: ['puppet-backup create', 'rm -rf'])
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('bolt/run-failure')
    expect(result.value.msg).to include('puppet-backup create')
    expect(call_log.last).to eq(cleanup)
  end

  # Bolt's error message for a failed command only gives the exit code; the
  # operator needs rm's own reason to clean up by hand.
  it "includes rm's output in the warning when removing the backup folder fails" do
    busy = "rm: cannot remove '#{backup_dir}': Device or resource busy"
    expect_out_message.with_params("Warning: could not remove #{backup_dir} on myserver.example.com (#{busy}); remove it by hand")
    result, = run_with_ca_backend('database', fail_on: ['puppet-backup create', 'rm -rf'], fail_stderr: "#{busy}\n")
    expect(result).not_to be_ok
    expect(result.value.msg).to include('puppet-backup create')
  end

  it "drops the trailing full stop from Bolt's error message in the cleanup warning" do
    expect_out_message.with_params("Warning: could not remove #{backup_dir} on myserver.example.com (Connection reset); remove it by hand")
    result, = run_with_ca_backend('database', fail_on: ['puppet-backup create', 'rm -rf'], fail_msg: 'Connection reset.')
    expect(result).not_to be_ok
  end

  it 'removes nothing when the backup succeeds' do
    result, call_log = run_with_ca_backend('database')
    expect(result).to be_ok
    expect(call_log).not_to include(cleanup)
  end

  # On a database-backed CA, puppet-backup stages the pe-ca dump as pe-postgres
  # inside the backup folder, so pe-postgres must be able to traverse
  # output_directory and its parents (not a 0750 or 0700 home directory).
  # Check that before anything is created or exported (PE-49202).
  context 'checking that pe-postgres can traverse output_directory' do
    it 'checks as pe-postgres, before anything is created or exported' do
      result, call_log = run_with_ca_backend('database')
      expect(result).to be_ok
      check = call_log.index { |c| traversal_check?(c) }
      expect(check).not_to be_nil
      expect(call_log[check]).to include(%(runuser -u pe-postgres -- test -x /tmp;))
      expect(check).to be < call_log.index(make_dir)
    end

    it 'fails with a clear error, creating and exporting nothing, when pe-postgres cannot traverse it' do
      result, call_log = run_with_ca_backend('database', params.merge('output_directory' => '/home/alice/x'), access: 'denied')
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/backup-directory-not-traversable')
      expect(result.value.msg).to include('/home/alice/x', 'pe-postgres', '/tmp', '0711')
      expect(call_log.none? { |c| c.start_with?('mkdir') }).to be true
      expect(call_log).not_to include(ca_export)
    end

    it 'leaves a missing output_directory to the mkdir, which fails as before' do
      result, call_log = run_with_ca_backend('database', fail_on: 'mkdir -m 0711', access: 'missing')
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('bolt/run-failure')
      expect(call_log.last).to eq(make_dir)
    end

    # With an external PostgreSQL there is no local pe-postgres user, and
    # puppet-backup does not stage anything as pe-postgres, so there is
    # nothing to check.
    it 'carries on when there is no local pe-postgres user' do
      result, call_log = run_with_ca_backend('database', access: 'nouser')
      expect(result).to be_ok
      check = call_log.find { |c| traversal_check?(c) }
      expect(check).to include('elif ! id pe-postgres >/dev/null 2>&1; then echo nouser;')
      expect(call_log).to include(make_dir, ca_export, certs_backup)
    end

    # runuser, not su: a host that restricts su must not be reported as a
    # directory pe-postgres can't reach. If nothing at all can run as
    # pe-postgres, warn and carry on; a failed backup removes its folder.
    it 'checks that a command can run as pe-postgres before it tests the directory' do
      _, call_log = run_with_ca_backend('database')
      check = call_log.find { |c| traversal_check?(c) }
      expect(check).not_to include('su -s')
      expect(check.index('runuser -u pe-postgres -- true')).to be < check.index('runuser -u pe-postgres -- test -x')
      expect(check).to include('then echo cannot-run;')
    end

    it 'warns and carries on when no command can run as pe-postgres' do
      # expect_out_message matches the exact text only.
      expect_out_message.with_params('Warning: could not run a command as pe-postgres on myserver.example.com, so did not check that it can ' \
                                     'traverse /tmp. If puppet-backup cannot write there as pe-postgres, the backup fails and its folder is removed.')
      result, call_log = run_with_ca_backend('database', access: 'cannot-run')
      expect(result).to be_ok
      expect(call_log).to include(make_dir, ca_export, certs_backup)
    end

    it 'shell-quotes output_directory inside the check' do
      custom = '/backups/my dir'
      result, call_log = run_with_ca_backend('database', params.merge('output_directory' => custom))
      expect(result).to be_ok
      check = call_log.find { |c| traversal_check?(c) }
      expect(check).to include(%(if [ ! -d "#{custom}" ]))
      expect(check).to include(%(runuser -u pe-postgres -- test -x "#{custom}";))
    end

    it 'fails closed when the check prints something unexpected' do
      result, call_log = run_with_ca_backend('database', access: "Welcome\nok")
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/backup-directory-check-failed')
      expect(call_log.none? { |c| c.start_with?('mkdir') }).to be true
    end

    # A check that cannot run at all (connection refused, timeout) must fail
    # with the plan's own message, before anything is created.
    it 'fails with a clear error, creating nothing, when the check cannot run' do
      result, call_log = run_with_ca_backend('database', fail_on: 'runuser -u pe-postgres -- test -x')
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/backup-directory-check-failed')
      expect(result.value.msg).to eq('Could not check whether pe-postgres can traverse /tmp on myserver.example.com: failed')
      expect(call_log.none? { |c| c.start_with?('mkdir') }).to be true
      expect(call_log).not_to include(ca_export)
    end

    # The connection works but the check fails before its echo, e.g. sudo
    # needs a tty: the reason is in stderr, and Bolt's error message only
    # gives the exit code.
    it "gives the check's own output when it fails before printing a result" do
      tty = 'sudo: sorry, you must have a tty to run sudo'
      result, = run_with_ca_backend('database', fail_on: 'runuser -u pe-postgres -- test -x',
                                                fail_stderr: "#{tty}\n", fail_msg: 'The command failed with exit code 1')
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/backup-directory-check-failed')
      expect(result.value.msg).to eq("Could not check whether pe-postgres can traverse /tmp on myserver.example.com: #{tty}")
    end

    # A trailing full stop in Bolt's error message would end up mid-sentence.
    it "drops the trailing full stop from Bolt's error message" do
      result, = run_with_ca_backend('database', fail_on: 'runuser -u pe-postgres -- test -x', fail_msg: 'Connection refused.')
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/backup-directory-check-failed')
      expect(result.value.msg).to eq('Could not check whether pe-postgres can traverse /tmp on myserver.example.com: Connection refused')
    end

    it 'is skipped for a filesystem-backed CA' do
      result, call_log = run_with_ca_backend('filesystem')
      expect(result).to be_ok
      expect(call_log.none? { |c| traversal_check?(c) }).to be true
    end
  end

  # peadm::util::ca_backend fails closed; backup_ca must not fall back to a
  # filesystem backup when the backend can't be determined.
  it 'stops before backing up when the CA backend cannot be determined' do
    result, call_log = run_with_ca_backend("Welcome\ndatabase")
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('peadm/ca-backend-unknown')
    # the probe runs before anything is created (PE-49202)
    expect(call_log.size).to eq(1)
    expect(call_log).not_to include(make_dir, ca_export, certs_backup)
  end

  # A relative path (or a Windows path, which is relative on a Linux primary)
  # would land in the remote shell's working directory.
  ['backups', 'C:/backups'].each do |dir|
    it "rejects output_directory #{dir} before running anything" do
      result, call_log = run_with_ca_backend('filesystem', params.merge('output_directory' => dir))
      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{output_directory})
      expect(call_log).to be_empty
    end
  end
end
