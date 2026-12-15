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
  end

  def backend_probe?(command)
    command.include?('database-storage-service') && command.include?('echo database')
  end

  def failed(target, stdout: '', stderr: '')
    Bolt::Result.new(target, value: { 'stdout' => stdout, 'stderr' => stderr, 'exit_code' => 1 },
                             error: { 'msg' => 'The command failed with exit code 1',
                                      'kind' => 'puppetlabs.tasks/command-error', 'details' => { 'exit_code' => 1 } })
  end

  # As Bolt reports a failed task: a generic message, with the task's output
  # (if any) in _output.
  def task_failure(target, output = nil)
    value = output ? { '_output' => output } : {}
    Bolt::Result.new(target, value: value, error: { 'msg' => "The task failed with exit code 1#{' and no output' unless output}",
                                                    'kind' => 'puppetlabs.tasks/task-error', 'details' => { 'exit_code' => 1 } })
  end

  # Runs the plan and returns the plan result and every step run, in order:
  # commands as their text, and the Puppet run and service wait as :runonce and
  # :wait.
  #
  # The CA backend check answers `backend` until the recovery has configured
  # the primary (which leaves bootstrap.cfg on the filesystem backend, as on a
  # real primary), then `filesystem` until the Puppet run, then
  # `after_puppet`. `restore_error` makes puppet-backup fail with that text on
  # `error_in`; `fail` names a later step to fail (:recovery, :runonce, :wait,
  # :probe, :import).
  def run_with(backend: 'database', after_puppet: 'database', restore_error: nil, error_in: 'stderr', fail: nil, plan_params: params,
               puppet_output: "Info: Applying\nError: Could not retrieve catalog")
    call_log = []
    state = :before
    allow_task('peadm::puppet_runonce').return do |targets:, **|
      call_log << :runonce
      state = :after_puppet if state == :recovered
      Bolt::ResultSet.new(targets.map { |t| (fail == :runonce) ? task_failure(t, puppet_output) : Bolt::Result.new(t, value: {}) })
    end
    allow_task('peadm::wait_until_service_ready').return do |targets:, **|
      call_log << :wait
      Bolt::ResultSet.new(targets.map { |t| (fail == :wait) ? task_failure(t) : Bolt::Result.new(t, value: {}) })
    end
    allow_any_command.return do |targets:, command:, **|
      call_log << command
      results = targets.map do |target|
        if backend_probe?(command) && fail == :probe && state == :after_puppet
          failed(target, stderr: 'Cannot read /etc/puppetlabs/puppetserver/bootstrap.cfg')
        elsif backend_probe?(command)
          answer = { before: backend, recovered: 'filesystem', after_puppet: after_puppet }[state]
          Bolt::Result.new(target, value: { 'stdout' => "#{answer}\n" })
        elsif restore_error && command.start_with?('/opt/puppetlabs/bin/puppet-backup restore')
          (error_in == 'stdout') ? failed(target, stdout: restore_error) : failed(target, stderr: restore_error)
        elsif command.include?(recovery_marker)
          next failed(target, stderr: 'Error: configure failed') if fail == :recovery
          state = :recovered
          Bolt::Result.new(target, value: { 'stdout' => '' })
        elsif command == ca_import && fail == :import
          failed(target, stderr: 'Error: could not import the CA')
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
      result, call_log = run_with(backend: backend)
      expect(result).to be_ok
      expect(call_log).to include(certs_restore_command)
      expect(call_log).not_to include(:runonce, :wait, ca_import, a_string_including(recovery_marker))
    end
  end

  it 'shell-quotes file_path and recovery_directory' do
    _, call_log = run_with(plan_params: params.merge('file_path' => '/backups/my ca.tgz', 'recovery_directory' => '/tmp/my dir'))
    expect(call_log).to include(%(/opt/puppetlabs/bin/puppet-backup restore   --scope=certs   --tempdir="/tmp/my dir"   --force   "/backups/my ca.tgz"\n))
  end

  # puppet-backup's configure step can rewrite bootstrap.cfg before it fails,
  # so the backend is read before it runs.
  it 'checks the CA backend before restoring anything' do
    _, call_log = run_with
    expect(call_log.index { |c| c.is_a?(String) && backend_probe?(c) }).to be < call_log.index(certs_restore_command)
  end

  it 'stops before restoring anything when the CA backend cannot be determined' do
    result, call_log = run_with(backend: "Welcome\ndatabase")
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
    def step_order(call_log)
      recovery = call_log.index { |c| c.is_a?(String) && c.include?(recovery_marker) }
      probe_after = call_log.each_index.find { |i| i > recovery && call_log[i].is_a?(String) && backend_probe?(call_log[i]) }
      [recovery, call_log.index(:runonce), call_log.index(:wait), probe_after, call_log.index(ca_import)]
    end

    ['stderr', 'stdout'].each do |stream|
      it "configures again from the restored CA files, runs Puppet, then re-imports the CA (error on #{stream})" do
        result, call_log = run_with(restore_error: signer_error, error_in: stream)
        expect(result).to be_ok

        expect(call_log.count { |c| c.is_a?(String) && c.include?(recovery_marker) }).to eq(1)
        recovery = call_log.index { |c| c.is_a?(String) && c.include?(recovery_marker) }
        expect(call_log[recovery]).to include('# peadm-restore:', 'database-storage-service', '/etc/puppetlabs/puppetserver/bootstrap.cfg')
        expect(call_log[recovery]).to include('/opt/puppetlabs/bin/puppet agent --enable')
        # Every failure exit puts bootstrap.cfg back; only success clears it.
        expect(call_log[recovery]).to include("trap 'mv -f \"$bootstrap.peadm-restore\" \"$bootstrap\"", 'trap - EXIT')
        expect(recovery).to be > call_log.index(certs_restore_command)
        expect(call_log.count(:runonce)).to eq(1)
        expect(call_log.count(ca_import)).to eq(1)
      end
    end

    # The recovery leaves bootstrap.cfg on the filesystem backend; only the
    # Puppet run puts it back, so the check and the import must come after it.
    it 'runs Puppet and waits for the services before checking the backend and importing' do
      _, call_log = run_with(restore_error: signer_error)
      order = step_order(call_log)
      expect(order).to all(be_an(Integer))
      expect(order).to eq(order.sort)
    end

    it "reports puppet-backup's output when recovering" do
      expect_out_message.with_params("puppet-backup reported: #{signer_error.tr("\n", ' ')}")
      run_with(restore_error: signer_error)
    end

    it 'fails without importing when the configure-again step fails' do
      result, call_log = run_with(restore_error: signer_error, fail: :recovery)
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/ca-recovery-failed')
      expect(result.value.msg).to start_with('Configuring myserver.example.com again from the restored CA files failed: Error: configure failed.')
      expect(call_log).not_to include(:runonce, ca_import)
    end

    # After the recovery, re-running restore_ca can't finish the job, so each
    # later failure says what is left to do by hand.
    {
      # Puppet's own output, not Bolt's generic "The task failed with exit code 1".
      runonce: 'The Puppet run failed: Info: Applying Error: Could not retrieve catalog',
      wait: 'The PE services did not become ready: The task failed with exit code 1 and no output',
      probe: 'Could not check the CA storage backend: Cannot read /etc/puppetlabs/puppetserver/bootstrap.cfg',
      import: 'Importing the CA into the CA database failed: Error: could not import the CA',
    }.each do |step, message|
      it "says what is left to do when the #{step} step fails" do
        result, call_log = run_with(restore_error: signer_error, fail: step)
        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/ca-restore-incomplete')
        expect(result.value.msg).to start_with(message)
        expect(result.value.msg).to include('myserver.example.com', 'puppet agent -t', 'puppetserver ca storage --import', "Don't run peadm::restore_ca again")
        expect(call_log).not_to include(ca_import) unless step == :import
      end
    end

    it 'fails without importing when the primary stays on the filesystem CA after the Puppet run' do
      result, call_log = run_with(after_puppet: 'filesystem', restore_error: signer_error)
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/ca-restore-incomplete')
      expect(result.value.msg).to start_with('After a Puppet run the primary is still on the filesystem CA backend.')
      expect(call_log).not_to include(ca_import)
    end

    # A failed Puppet run reports its error before many lines of skipped
    # resources; the message shows it ahead of the end of the output.
    it 'reports the first error of a long failed Puppet run' do
      long = "Info: Applying\nError: /Stage[main]/Foo/Service[pe-puppetserver]: Failed to start\n" +
             ("Warning: Skipping because of failed dependencies\n" * 40)
      result, = run_with(restore_error: signer_error, fail: :runonce, puppet_output: long)
      expect(result.value.msg).to start_with('The Puppet run failed: Error: /Stage[main]/Foo/Service[pe-puppetserver]: Failed to start ...')
    end

    # A probe that prints something unexpected fails without a result set.
    it 'reports why the backend could not be checked after the Puppet run' do
      result, call_log = run_with(after_puppet: "Welcome\ndatabase", restore_error: signer_error)
      expect(result.value.kind).to eq('peadm/ca-restore-incomplete')
      expect(result.value.msg).to start_with('Could not check the CA storage backend: Could not tell whether the CA')
      expect(call_log).not_to include(ca_import)
    end
  end

  it "fails with puppet-backup's output, not just its exit code, for any other failure" do
    result, call_log = run_with(restore_error: other_error)
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('puppetlabs.tasks/command-error')
    expect(result.value.msg).to eq('Restoring the ca and ssl certificates failed on myserver.example.com: Error: Unable to restore the backup: archive is corrupt')
    expect(result.value.details).to include('exit_code' => 1)
    expect(call_log).not_to include(a_string_including(recovery_marker), ca_import)
  end

  # A connection failure has no command output; Bolt's error carries the reason.
  it 'reports the connection error when puppet-backup produced no output' do
    allow_any_command.return do |targets:, command:, **|
      results = targets.map do |t|
        if command.start_with?('/opt/puppetlabs/bin/puppet-backup')
          Bolt::Result.new(t, error: { 'msg' => 'Timed out waiting for the command', 'kind' => 'puppetlabs.tasks/connect-error', 'details' => {} })
        else
          Bolt::Result.new(t, value: { 'stdout' => "database\n" })
        end
      end
      Bolt::ResultSet.new(results)
    end
    result = run_plan('peadm::restore_ca', params)
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('puppetlabs.tasks/connect-error')
    expect(result.value.msg).to eq('Restoring the ca and ssl certificates failed on myserver.example.com: Timed out waiting for the command')
  end

  # puppet-backup colours its output; the plan matches and reports it without
  # the colour codes.
  it 'strips colour codes from the output it matches and reports' do
    coloured = "\e[1;31m#{signer_error}\e[0m"
    expect_out_message.with_params("puppet-backup reported: #{signer_error.tr("\n", ' ')}")
    result, call_log = run_with(restore_error: coloured)
    expect(result).to be_ok
    expect(call_log.count { |c| c.is_a?(String) && c.include?(recovery_marker) }).to eq(1)
  end

  # Without a database CA on this primary there is no CA database to sign
  # through, so this can't be the CA database signer failure.
  it 'does not try to recover on a filesystem-CA primary' do
    result, call_log = run_with(backend: 'filesystem', restore_error: signer_error)
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('puppetlabs.tasks/command-error')
    expect(result.value.msg).to include("Cannot sign offline with the CA database's signer")
    expect(call_log).not_to include(a_string_including(recovery_marker))
  end
end
