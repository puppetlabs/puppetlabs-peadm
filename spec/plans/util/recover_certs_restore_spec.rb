require 'spec_helper'
require 'English'
require 'open3'
require 'tmpdir'
require 'fileutils'

describe 'peadm::util::recover_certs_restore' do
  include BoltSpec::Plans

  let(:dir) { Dir.mktmpdir('peadm-recover-certs') }
  let(:bootstrap) { "#{dir}/bootstrap.cfg" }
  let(:service_line) { "puppetlabs.services.ca.database-storage-service/database-storage-service\n" }
  let(:original_bootstrap) { "puppetlabs.services.ca.certificate-authority-service/certificate-authority-service\n#{service_line}" }
  # What the stub configure writes on success, as a real one does.
  let(:configured_bootstrap) { "puppetlabs.services.ca.certificate-authority-service/certificate-authority-service\n# written by configure\n" }
  let(:signer_error) do
    "Exec[generate node cert]/returns: Cannot sign offline with the CA database's signer: psql failed\n"
  end

  # dash (Debian/Ubuntu /bin/sh, CI and macOS) skips the EXIT trap when a
  # signal kills the shell, so the signal examples need it; bash (RHEL
  # /bin/sh) runs the trap anyway, so they would pass without the signal trap.
  let(:shell) { File.exist?('/bin/dash') ? '/bin/dash' : '/bin/sh' }

  after(:each) { FileUtils.remove_entry(dir) }

  def failed_restore(output)
    Bolt::ResultSet.new([Bolt::Result.new(inventory.get_target('primary'), value: { 'stdout' => output, 'stderr' => '', 'exit_code' => 1 },
                                                                         error: { 'msg' => 'The command failed with exit code 1',
                                                                                  'kind' => 'puppetlabs.tasks/command-error', 'details' => { 'exit_code' => 1 } })])
  end

  # Runs the plan with a failed certs restore and returns the plan result and
  # the recovery script it ran (nil if none).
  # With recovery_error:, the recovery script fails with that text on stderr;
  # with connection_error:, Bolt loses the connection while running it.
  def run_recovery(output: signer_error, ca_database: true, recovery_error: nil, connection_error: nil)
    allow_out_message
    script = nil
    allow_any_command.return do |targets:, command:, **|
      script = command
      Bolt::ResultSet.new(targets.map do |t|
        if connection_error
          Bolt::Result.from_exception(t, Bolt::Node::ConnectError.new(connection_error, 'CONNECT_ERROR'))
        elsif recovery_error
          Bolt::Result.new(t, value: { 'stdout' => '', 'stderr' => recovery_error, 'exit_code' => 1 },
                              error: { 'msg' => 'The command failed with exit code 1',
                                       'kind' => 'puppetlabs.tasks/command-error', 'details' => { 'exit_code' => 1 } })
        else
          Bolt::Result.new(t, value: { 'stdout' => '' })
        end
      end)
    end
    result = run_plan('peadm::util::recover_certs_restore', 'certs_restore' => failed_restore(output), 'ca_database' => ca_database)
    [result, script]
  end

  # Runs the recovery script for real under `shell`, with bootstrap.cfg and
  # the PE commands pointed into a temporary directory. The stub
  # puppet-infrastructure records the bootstrap.cfg it saw, then exits `rc`
  # after issuing a host certificate (unless cert: false) and, on success,
  # rewriting bootstrap.cfg. With sleep:, it waits that long first and the
  # script is sent `signal`.
  def run_script(script, rc: 2, cert: true, sleep: nil, signal: nil, bootstrap_content: original_bootstrap, mv_fails: false, cp_fails: false)
    File.write(bootstrap, bootstrap_content)
    bin = "#{dir}/bin"
    FileUtils.mkdir_p(bin)
    File.write("#{bin}/puppet", <<~SH)
      #!/bin/sh
      case "$*" in
        'agent --enable') echo enabled >> "#{dir}/log" ;;
        'config print environment') echo production ;;
        'config print hostcert') echo "#{dir}/hostcert.pem" ;;
      esac
    SH
    File.write("#{bin}/puppet-infrastructure", <<~SH)
      #!/bin/sh
      /bin/cp "#{bootstrap}" "#{dir}/bootstrap.seen"
      #{"sleep #{sleep}" if sleep}
      #{"echo cert > '#{dir}/hostcert.pem'" if cert}
      #{"printf '%s' '#{configured_bootstrap}' > '#{bootstrap}'" if [0, 2].include?(rc)}
      exit #{rc}
    SH
    # The script uses GNU sed -i; on macOS run BSD sed's equivalent.
    File.write("#{bin}/sed", <<~SH)
      #!/bin/sh
      if [ "$1" = -i ] && [ "$(uname)" = Darwin ]; then shift; exec /usr/bin/sed -i '' "$@"; fi
      exec /usr/bin/sed "$@"
    SH
    File.write("#{bin}/mv", "#!/bin/sh\nexit 1\n") if mv_fails
    # A copy that fails part-way, e.g. on a full disk.
    # Writes to its last argument, the destination, whatever options come first.
    File.write("#{bin}/cp", "#!/bin/sh\nfor last; do :; done\nprintf partial > \"$last\"\nexit 1\n") if cp_fails
    Dir.glob("#{bin}/*").each { |f| File.chmod(0o755, f) }
    local = script.gsub('/etc/puppetlabs/puppetserver/bootstrap.cfg', bootstrap).gsub('/opt/puppetlabs/bin/', "#{bin}/")
    env = { 'PATH' => "#{bin}:/usr/bin:/bin" }
    if signal
      pid = Process.spawn(env, shell, '-c', local, err: File::NULL)
      # Wait for configure to start; fail rather than hang if the script exits
      # before it gets there.
      deadline = Time.now + 10
      until File.exist?("#{dir}/bootstrap.seen")
        if Process.wait(pid, Process::WNOHANG) || Time.now > deadline
          Process.kill('KILL', pid) unless $CHILD_STATUS&.pid == pid
          raise 'the recovery script did not reach puppet-infrastructure configure'
        end
        sleep 0.1
      end
      Process.kill(signal, pid)
      Process.wait(pid)
      $CHILD_STATUS.exitstatus
    else
      _out, err, status = Open3.capture3(env, shell, '-c', local)
      File.write("#{dir}/stderr", err)
      status.exitstatus
    end
  end

  it 'fails with the output, and runs nothing, for any other error' do
    result, script = run_recovery(output: 'Error: archive is corrupt')
    expect(result).not_to be_ok
    expect(result.value.msg).to eq('Restoring the ca and ssl certificates failed on primary: Error: archive is corrupt')
    expect(script).to be_nil
  end

  # The reported end of a long output would miss the error; it comes first.
  it 'reports the first error ahead of the end of a long output' do
    output = "Error: Unable to restore the backup: archive is corrupt\n" + ("Notice: Skipping because of failed dependencies\n" * 40)
    result, = run_recovery(output: output)
    expect(result.value.msg).to start_with('Restoring the ca and ssl certificates failed on primary: Error: Unable to restore the backup: archive is corrupt ...')
    expect(result.value.msg).to end_with('Notice: Skipping because of failed dependencies')
  end

  # A first error longer than 300 characters is cut there, not skipped in
  # favour of a later one.
  it 'cuts a long first error rather than reporting a later one first' do
    long_error = "Error: Could not evaluate #{'x' * 400}"
    output = "Notice: Applying #{long_error}\nNotice: Skipping\nError: Failed to apply catalog\n" +
             ("Notice: Skipping because of failed dependencies\n" * 40)
    result, = run_recovery(output: output)
    expect(result.value.msg).to start_with("Restoring the ca and ssl certificates failed on primary: #{long_error[0, 307]} ...")
  end

  # An error already in the reported end isn't repeated in front of it.
  it 'does not repeat an error that is already in the end of the output' do
    output = ("Notice: Applying\n" * 60) + 'Error: Unable to restore the backup: archive is corrupt'
    result, = run_recovery(output: output)
    detail = result.value.msg.delete_prefix('Restoring the ca and ssl certificates failed on primary: ')
    expect(detail).to start_with('...')
    expect(detail.scan('Error: Unable to restore').size).to eq(1)
  end

  it 'does not recover without a database CA' do
    result, script = run_recovery(ca_database: false)
    expect(result).not_to be_ok
    expect(script).to be_nil
  end

  # On a real primary the signer error comes before many lines of skipped
  # resources, past the 600 characters the plan reports.
  it 'matches the signer error anywhere in a long output' do
    result, script = run_recovery(output: signer_error + ("Notice: Skipping because of failed dependencies\n" * 40))
    expect(result).to be_ok
    expect(script).not_to be_nil
  end

  # The plan's error carries why the script stopped (its stderr), not Bolt's
  # generic "The command failed with exit code N", and says what to check on
  # the primary rather than promising that a re-run works.
  it "fails with the recovery script's output when configuring again fails" do
    result, script = run_recovery(recovery_error: 'puppet-infrastructure configure exited 1')
    expect(script).not_to be_nil
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('peadm/ca-recovery-failed')
    expect(result.value.msg).to start_with('Configuring primary again from the restored CA files failed: puppet-infrastructure configure exited 1. The step exited 1.')
    # The certificate may have been issued before the step failed, so the
    # message points at the documented checks, not only at the copy.
    expect(result.value.msg).to end_with('Before going any further, check /etc/puppetlabs/puppetserver/bootstrap.cfg.peadm-restore ' \
                                         'and the host certificate on primary as described under "If configuring again fails" in ' \
                                         'documentation/backup_restore_ca.md: if that file is there, the original bootstrap.cfg was not ' \
                                         'put back, so move it back over bootstrap.cfg.')
    expect(result.value.details).to include('exit_code' => 1, 'target' => 'primary')
  end

  # A failed or dropped connection gives no output and no exit code: the plan
  # can't tell whether the script ran, is still running or finished, so it
  # points at the documented checks instead of guessing.
  it "reports Bolt's error, and that the step's outcome is unknown, when there is no exit code" do
    result, = run_recovery(connection_error: 'Failed to connect to primary: connection refused.')
    expect(result.value.kind).to eq('peadm/ca-recovery-failed')
    # One period between the reason and what follows, even when the reason ends in one.
    expect(result.value.msg).not_to include('..')
    expect(result.value.msg).to eq('Configuring primary again from the restored CA files failed: Failed to connect to primary: connection refused. ' \
                                   'Bolt got no exit code for the step, so its outcome on primary is unknown. ' \
                                   "Wait until `pgrep -f '[p]eadm-restore|[p]uppet-infrastructure'` prints nothing on primary, then check " \
                                   '/etc/puppetlabs/puppetserver/bootstrap.cfg.peadm-restore and the host certificate as described under ' \
                                   '"If configuring again fails" in documentation/backup_restore_ca.md.')
    expect(result.value.details).to include('exit_code' => nil, 'target' => 'primary')
  end

  # The message points at the doc's section by its heading.
  # Read from the plan's own messages, so renaming the section or changing
  # the command in one place but not the other fails here.
  it 'points at a section, and a pgrep command, the documentation has' do
    doc = File.read(File.expand_path('../../../documentation/backup_restore_ca.md', __dir__))
    [{ recovery_error: 'configure exited 1' }, { connection_error: 'connection refused' }].each do |failure|
      heading = run_recovery(**failure).first.value.msg[%r{under "([^"]+)" in documentation/backup_restore_ca\.md}, 1]
      expect(heading).not_to be_nil
      expect(doc).to include("#### #{heading}\n")
    end
    command = run_recovery(connection_error: 'connection refused').first.value.msg[%r{`(pgrep [^`]+)`}, 1]
    expect(command).not_to be_nil
    expect(doc).to include("`#{command}`")
  end

  context 'the recovery script' do
    let(:script) { run_recovery.last }

    [2, 0].each do |rc|
      it "configures with the database CA service commented out and keeps the result when configure exits #{rc}" do
        expect(run_script(script, rc: rc)).to eq(0)
        expect(File.read("#{dir}/bootstrap.seen")).to include("# peadm-restore: #{service_line}")
        expect(File.read("#{dir}/log")).to include('enabled')
        # configure's bootstrap.cfg stays; the Puppet run afterwards fixes it.
        expect(File.read(bootstrap)).to eq(configured_bootstrap)
        expect(File.exist?("#{bootstrap}.peadm-restore")).to be false
      end
    end

    it 'puts bootstrap.cfg back when configure fails' do
      expect(run_script(script, rc: 1)).to eq(1)
      expect(File.read(bootstrap)).to eq(original_bootstrap)
      expect(File.exist?("#{bootstrap}.peadm-restore")).to be false
    end

    it 'says bootstrap.cfg was put back only when it was' do
      expect(run_script(script, rc: 1)).to eq(1)
      expect(File.read("#{dir}/stderr")).to include("#{bootstrap} was put back")
      expect(File.read("#{dir}/stderr")).not_to include('Could not put')
      expect(run_script(script, rc: 1, mv_fails: true)).to eq(1)
      expect(File.read("#{dir}/stderr")).to include("Could not put #{bootstrap} back; the original is #{bootstrap}.peadm-restore")
      expect(File.read("#{dir}/stderr")).not_to include('was put back')
      # The copy the message points the operator at is the original.
      expect(File.read("#{bootstrap}.peadm-restore")).to eq(original_bootstrap)
    end

    # A partial copy must not be left behind: it would look like the original.
    it 'removes a failed copy, and changes nothing, when it cannot back up bootstrap.cfg' do
      expect(run_script(script, cp_fails: true)).to eq(1)
      expect(File.read(bootstrap)).to eq(original_bootstrap)
      expect(File.exist?("#{bootstrap}.peadm-restore")).to be false
      expect(File.exist?("#{dir}/bootstrap.seen")).to be false
      expect(File.read("#{dir}/stderr")).to include("Could not back up #{bootstrap}")
      # No trap is set yet, so nothing claims a copy to put back.
      expect(File.read("#{dir}/stderr")).not_to include('Could not put')
    end

    it 'puts bootstrap.cfg back and fails when configure issues no host certificate' do
      expect(run_script(script, rc: 2, cert: false)).to eq(1)
      expect(File.read(bootstrap)).to eq(original_bootstrap)
    end

    # PIPE is what a dropped Bolt connection delivers (no tty, so no HUP).
    ['TERM', 'HUP', 'INT', 'PIPE'].each do |signal|
      it "puts bootstrap.cfg back when it is sent #{signal}" do
        skip 'needs /bin/dash: under bash this passes even without the signal trap' unless File.exist?('/bin/dash')
        expect(run_script(script, sleep: 2, signal: signal)).not_to eq(0)
        expect(File.read(bootstrap)).to eq(original_bootstrap)
        expect(File.exist?("#{bootstrap}.peadm-restore")).to be false
      end
    end

    it 'fails, leaving bootstrap.cfg as it was, when it does not load the database CA service' do
      content = "puppetlabs.services.ca.certificate-authority-service/certificate-authority-service\n"
      expect(run_script(script, bootstrap_content: content)).to eq(1)
      expect(File.read(bootstrap)).to eq(content)
      expect(File.exist?("#{dir}/bootstrap.seen")).to be false
    end
  end
end
