require 'spec_helper'

describe 'peadm::restore_ca' do
  include BoltSpec::Plans

  let(:params) do
    {
      'target' => 'myserver.example.com',
      'file_path' => '/tmp/backup_ca.tgz'
    }
  end
  let(:certs_restore_command) do
    "/opt/puppetlabs/bin/puppet-backup restore   --scope=certs   --tempdir=/tmp/peadm_recovery   --force   /tmp/backup_ca.tgz\n"
  end
  let(:signer_error) do
    "Error: Configuring PE completed but with failures.\n" \
      "Exec[generate node cert]/returns: Cannot sign offline with the CA database's signer: psql failed: psql: error: " \
      'connection to server at "myserver" (10.0.0.1), port 5432 failed: SSL error: certificate verify failed'
  end
  let(:other_error) { 'Error: Unable to restore the backup: archive is corrupt' }
  let(:recovery_marker) { 'puppet-infrastructure configure   --detailed-exitcodes --no-noop --no-recover' }
  let(:ca_import) { '/opt/puppetlabs/bin/puppetserver ca storage --import' }

  before(:each) do
    allow_out_message
    allow_task('peadm::puppet_runonce')
    allow_task('peadm::wait_until_service_ready')
  end

  def backend_probe?(command)
    command.include?('database-storage-service') && command.include?('echo database')
  end

  def failed(target, stdout: '', stderr: '')
    Bolt::Result.new(target, value: { 'stdout' => stdout, 'stderr' => stderr, 'exit_code' => 1 },
                             error: { 'msg' => 'The command failed with exit code 1',
                                      'kind' => 'puppetlabs.tasks/command-error', 'details' => { 'exit_code' => 1 } })
  end

  # Runs the plan with the CA backend check answering `backends` in turn (the
  # last answer repeats), and returns the plan result and every command run, in
  # order. `restore_error` makes puppet-backup fail with that text on
  # `error_in`; `recovery_fails` makes the configure-again step fail.
  def run_with(backends: ['database'], restore_error: nil, error_in: 'stderr', recovery_fails: false, plan_params: params)
    call_log = []
    answers = backends.dup
    allow_any_command.return do |targets:, command:, **|
      call_log << command
      results = targets.map do |target|
        if backend_probe?(command)
          answer = (answers.length > 1) ? answers.shift : answers.first
          Bolt::Result.new(target, value: { 'stdout' => "#{answer}\n" })
        elsif restore_error && command.start_with?('/opt/puppetlabs/bin/puppet-backup restore')
          (error_in == 'stdout') ? failed(target, stdout: restore_error) : failed(target, stderr: restore_error)
        elsif recovery_fails && command.include?(recovery_marker)
          failed(target, stderr: 'Error: configure failed')
        else
          Bolt::Result.new(target, value: { 'stdout' => '' })
        end
      end
      Bolt::ResultSet.new(results)
    end
    [run_plan('peadm::restore_ca', plan_params), call_log]
  end

  ['filesystem', 'database'].each do |backend|
    it "restores the certs with puppet-backup and does nothing else when that works (#{backend} CA)" do
      expect_task('peadm::puppet_runonce').not_be_called
      result, call_log = run_with(backends: [backend])
      expect(result).to be_ok
      expect(call_log).to include(certs_restore_command)
      expect(call_log).not_to include(a_string_including(recovery_marker))
      expect(call_log).not_to include(ca_import)
    end
  end

  it 'shell-quotes file_path and recovery_directory' do
    _, call_log = run_with(plan_params: params.merge('file_path' => '/backups/my ca.tgz', 'recovery_directory' => '/tmp/my dir'))
    expect(call_log).to include(%(/opt/puppetlabs/bin/puppet-backup restore   --scope=certs   --tempdir="/tmp/my dir"   --force   "/backups/my ca.tgz"\n))
  end

  # The backend is read before puppet-backup runs: after a failed restore,
  # bootstrap.cfg is in whatever state the failure left it.
  it 'checks the CA backend before restoring anything' do
    _, call_log = run_with
    expect(call_log.index { |c| backend_probe?(c) }).to be < call_log.index(certs_restore_command)
  end

  it 'stops before restoring anything when the CA backend cannot be determined' do
    result, call_log = run_with(backends: ["Welcome\ndatabase"])
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('peadm/ca-backend-unknown')
    expect(call_log).not_to include(certs_restore_command)
  end

  # PE-49005: from puppetserver-ca 2.8.9 (PE 2025.12.2 / 2026.0.2) the certs
  # restore's last step can't issue this primary's certificate through the CA
  # database once another primary's CA is on disk. Like peadm::restore
  # (PE-48630), configure again from the restored CA files, put the primary
  # back on the database CA, and record the new certificate there.
  context 'restoring a database-CA backup onto a different database-CA primary' do
    ['stderr', 'stdout'].each do |stream|
      it "configures again from the restored CA files, then re-imports the CA into the database (error on #{stream})" do
        expect_task('peadm::puppet_runonce').with_targets(['myserver.example.com']).be_called_times(1)
        expect_task('peadm::wait_until_service_ready').with_targets(['myserver.example.com']).be_called_times(1)
        result, call_log = run_with(restore_error: signer_error, error_in: stream)
        expect(result).to be_ok

        expect(call_log.count { |c| c.include?(recovery_marker) }).to eq(1)
        recovery = call_log.index { |c| c.include?(recovery_marker) }
        expect(call_log[recovery]).to include('# peadm-restore:', 'database-storage-service', '/etc/puppetlabs/puppetserver/bootstrap.cfg')
        expect(call_log[recovery]).to include('/opt/puppetlabs/bin/puppet agent --enable')
        # Every failure exit puts bootstrap.cfg back; only success clears it.
        expect(call_log[recovery]).to include("trap 'mv -f \"$bootstrap.peadm-restore\" \"$bootstrap\"", 'trap - EXIT')
        expect(recovery).to be > call_log.index(certs_restore_command)
        expect(call_log.count(ca_import)).to eq(1)
        expect(call_log.index(ca_import)).to be > recovery
      end
    end

    it 'checks the primary is back on the database CA before re-importing' do
      _, call_log = run_with(restore_error: signer_error)
      recovery = call_log.index { |c| c.include?(recovery_marker) }
      second_probe = call_log.each_index.select { |i| backend_probe?(call_log[i]) }.find { |i| i > recovery }
      expect(second_probe).not_to be_nil
      expect(second_probe).to be < call_log.index(ca_import)
    end

    it 'fails with a clear error, and does not re-import, when the primary stays on the filesystem CA' do
      result, call_log = run_with(backends: ['database', 'filesystem'], restore_error: signer_error)
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/ca-backend-not-restored')
      expect(result.value.msg).to include('myserver.example.com', 'filesystem')
      expect(call_log).not_to include(ca_import)
    end

    it 'fails the plan when configuring again fails' do
      expect_task('peadm::puppet_runonce').not_be_called
      result, call_log = run_with(restore_error: signer_error, recovery_fails: true)
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('bolt/run-failure')
      expect(call_log).not_to include(ca_import)
    end
  end

  it "fails with puppet-backup's output, not just its exit code, for any other failure" do
    result, call_log = run_with(restore_error: other_error)
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('puppetlabs.tasks/command-error')
    expect(result.value.msg).to eq('Restoring the ca and ssl certificates failed on myserver.example.com: Error: Unable to restore the backup: archive is corrupt')
    expect(result.value.details).to include('exit_code' => 1)
    expect(call_log).not_to include(a_string_including(recovery_marker))
    expect(call_log).not_to include(ca_import)
  end

  # Without a database CA on this primary there is no CA database to sign
  # through, so the signer error can't be the PE-48630 case.
  it 'does not try to recover on a filesystem-CA primary' do
    result, call_log = run_with(backends: ['filesystem'], restore_error: signer_error)
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('puppetlabs.tasks/command-error')
    expect(result.value.msg).to include("Cannot sign offline with the CA database's signer")
    expect(call_log).not_to include(a_string_including(recovery_marker))
  end
end
