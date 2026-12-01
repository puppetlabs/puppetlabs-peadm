require 'spec_helper'
require 'tmpdir'

describe 'peadm::add_replica' do
  include BoltSpec::Plans

  # The deploy key copy (PE-48752) has its own spec,
  # spec/plans/util/copy_deploy_key_spec.rb; examples that test it here expect
  # the plan explicitly.
  def allow_standard_non_returning_calls
    allow_apply
    allow_any_task
    allow_any_command
    allow_any_out_message
    allow_plan('peadm::util::copy_deploy_key')
  end

  describe 'basic functionality' do
    let(:code_manager_enabled) { { 'code_manager_enabled' => true } }
    let(:params) { { 'primary_host' => 'primary', 'replica_host' => 'replica' } }
    let(:cfg) { { 'params' => { 'primary_host' => 'primary' } } }
    let(:certdata) do
      {
        'certificate-exists' => true,
        'certname'           => 'primary',
        'extensions'         => { '1.3.6.1.4.1.34380.1.1.9813' => 'A' },
        'dns-alt-names'      => []
      }
    end
    let(:certstatus) do
      {
        'certificate-status' => 'valid',
        'reason'             => 'Expires - 2099-01-01 00:00:00 UTC'
      }
    end

    it 'runs successfully when the primary does not have alt-names' do
      allow_standard_non_returning_calls
      expect_task('peadm::code_manager_enabled').always_return(code_manager_enabled)
      expect_task('peadm::get_peadm_config').always_return(cfg)
      expect_task('peadm::cert_data').always_return(certdata).be_called_times(4)
      expect_task('peadm::cert_valid_status').always_return(certstatus)
      expect_task('package').always_return({ 'status' => 'uninstalled' })
      expect_task('peadm::agent_install')
        .with_params({ 'server'        => 'primary',
                       'install_flags' => [
                         'main:dns_alt_names=replica',
                         '--puppet-service-ensure', 'stopped',
                         'main:certname=replica'
                       ] })
      expect_plan('peadm::util::copy_file').be_called_times(5)

      expect_out_verbose.with_params('Current config is...')
      expect_out_verbose.with_params('Updating classification to...')
      expect(run_plan('peadm::add_replica', params)).to be_ok
    end

    it 'runs successfully when the primary has alt-names' do
      allow_standard_non_returning_calls
      expect_task('peadm::code_manager_enabled').always_return(code_manager_enabled)
      expect_task('peadm::get_peadm_config').always_return(cfg)
      expect_task('peadm::cert_data').always_return(certdata.merge({ 'dns-alt-names' => ['primary', 'alt'] })).be_called_times(4)
      expect_task('peadm::cert_valid_status').always_return(certstatus)
      expect_task('package').always_return({ 'status' => 'uninstalled' })
      expect_task('peadm::agent_install')
        .with_params({ 'server'        => 'primary',
                       'install_flags' => [
                         'main:dns_alt_names=replica,alt',
                         '--puppet-service-ensure', 'stopped',
                         'main:certname=replica'
                       ] })
      expect_plan('peadm::util::copy_file').be_called_times(5)

      expect_out_verbose.with_params('Current config is...')
      expect_out_verbose.with_params('Updating classification to...')
      expect(run_plan('peadm::add_replica', params)).to be_ok
    end

    it 'fails when code manager not enabled' do
      allow_standard_non_returning_calls
      expect_task('peadm::code_manager_enabled').always_return({ 'code_manager_enabled' => false })

      result = run_plan('peadm::add_replica', params)
      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{Code Manager must be enabled})
    end

    it 'fails and surfaces the error when provision_replica fails' do
      allow_standard_non_returning_calls
      expect_task('peadm::code_manager_enabled').always_return(code_manager_enabled)
      expect_task('peadm::get_peadm_config').always_return(cfg)
      expect_task('peadm::cert_data').always_return(certdata).be_called_times(4)
      expect_task('peadm::cert_valid_status').always_return(certstatus)
      expect_task('package').always_return({ 'status' => 'uninstalled' })
      expect_plan('peadm::util::copy_file').be_called_times(5)
      expect_task('peadm::provision_replica')
        .error_with('msg' => 'The provided token has expired.',
                    'kind' => 'puppetlabs.rbac/token-expired')
        .be_called_times(1)

      expect_out_verbose.with_params('Current config is...')
      expect_out_verbose.with_params('Updating classification to...')
      result = run_plan('peadm::add_replica', params)
      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{peadm::provision_replica failed})
      # the real underlying task error must be surfaced, not masked
      expect(result.value.msg).to match(%r{The provided token has expired\.})
      # a token/authorization-shaped error should still get the RBAC hint
      expect(result.value.msg).to match(%r{RBAC token})
    end

    it 'does not append the RBAC token hint when the failure is unrelated to auth' do
      allow_standard_non_returning_calls
      expect_task('peadm::code_manager_enabled').always_return(code_manager_enabled)
      expect_task('peadm::get_peadm_config').always_return(cfg)
      expect_task('peadm::cert_data').always_return(certdata).be_called_times(4)
      expect_task('peadm::cert_valid_status').always_return(certstatus)
      expect_task('package').always_return({ 'status' => 'uninstalled' })
      expect_plan('peadm::util::copy_file').be_called_times(5)
      # A non-transient, non-auth failure: no retry should be attempted, and
      # the RBAC hint would be misleading noise here.
      expect_task('peadm::provision_replica')
        .error_with('msg' => 'pg_basebackup: error: could not connect to server',
                    'kind' => 'puppetlabs.tasks/task-error')
        .be_called_times(1)

      expect_out_verbose.with_params('Current config is...')
      expect_out_verbose.with_params('Updating classification to...')
      result = run_plan('peadm::add_replica', params)
      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{pg_basebackup})
      expect(result.value.msg).not_to match(%r{RBAC token})
    end

    # The enable step's own error message used to be unreachable: a misplaced
    # heredoc flag made the plan fail with "Resource type not found: L" instead.
    it 'fails and surfaces the error when the replica is provisioned but cannot be enabled' do
      allow_standard_non_returning_calls
      expect_task('peadm::code_manager_enabled').always_return(code_manager_enabled)
      expect_task('peadm::get_peadm_config').always_return(cfg)
      expect_task('peadm::cert_data').always_return(certdata).be_called_times(4)
      expect_task('peadm::cert_valid_status').always_return(certstatus)
      expect_task('package').always_return({ 'status' => 'uninstalled' })
      expect_plan('peadm::util::copy_file').be_called_times(5)
      expect_task('peadm::provision_replica').be_called_times(2).return do |targets:, params:, **_kwargs|
        Bolt::ResultSet.new(targets.map do |target|
          if params['action'] == 'enable'
            Bolt::Result.new(target, error: { 'msg' => 'These services are not running', 'kind' => 'puppetlabs.tasks/task-error' })
          else
            Bolt::Result.new(target, value: {})
          end
        end)
      end

      expect_out_verbose.with_params('Current config is...')
      expect_out_verbose.with_params('Updating classification to...')
      result = run_plan('peadm::add_replica', params)
      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{peadm::provision_replica \(enable\) failed; the replica was provisioned but not enabled})
      expect(result.value.msg).to match(%r{These services are not running})
    end

    it 'retries provision_replica once and succeeds after a transient orchestrator connection-closed error' do
      allow_standard_non_returning_calls
      expect_task('peadm::code_manager_enabled').always_return(code_manager_enabled)
      expect_task('peadm::get_peadm_config').always_return(cfg)
      expect_task('peadm::cert_data').always_return(certdata).be_called_times(4)
      expect_task('peadm::cert_valid_status').always_return(certstatus)
      expect_task('package').always_return({ 'status' => 'uninstalled' })
      expect_plan('peadm::util::copy_file').be_called_times(5)

      # provision/enable are now separate calls to the same task (action:
      # 'provision' then 'enable'); only the provision call is retried here.
      provision_attempts = 0
      expect_task('peadm::provision_replica').be_called_times(3).return do |targets:, params:, **_kwargs|
        action = params['action']
        results = targets.map do |target|
          if action == 'provision'
            provision_attempts += 1
            if provision_attempts == 1
              Bolt::Result.new(target,
                                error: { 'msg' => 'The task failed with exit code 1', 'kind' => 'bolt/error' },
                                message: '[Error]: An error has occurred while running orchestrated job. ' \
                                         'The orchestration service returned an error response. (status 500: ' \
                                         '{"msg":"org.apache.http.ConnectionClosedException: Connection closed ' \
                                         'unexpectedly","kind":"puppetlabs.orchestrator/unknown-error"})')
            else
              Bolt::Result.new(target, value: {})
            end
          else
            Bolt::Result.new(target, value: {})
          end
        end
        Bolt::ResultSet.new(results)
      end

      expect_out_verbose.with_params('Current config is...')
      expect_out_verbose.with_params('Updating classification to...')
      expect(run_plan('peadm::add_replica', params)).to be_ok
      expect(provision_attempts).to eq(2)
    end

    it 'gives up after exhausting retries when the transient orchestrator error persists' do
      allow_standard_non_returning_calls
      expect_task('peadm::code_manager_enabled').always_return(code_manager_enabled)
      expect_task('peadm::get_peadm_config').always_return(cfg)
      expect_task('peadm::cert_data').always_return(certdata).be_called_times(4)
      expect_task('peadm::cert_valid_status').always_return(certstatus)
      expect_task('package').always_return({ 'status' => 'uninstalled' })
      expect_plan('peadm::util::copy_file').be_called_times(5)

      attempts = 0
      expect_task('peadm::provision_replica').be_called_times(3).return do |targets:, **_kwargs|
        attempts += 1
        results = targets.map do |target|
          Bolt::Result.new(target,
                            error: { 'msg' => 'The task failed with exit code 1', 'kind' => 'bolt/error' },
                            message: '[Error]: An error has occurred while running orchestrated job. ' \
                                     'The orchestration service returned an error response. (status 500: ' \
                                     '{"msg":"org.apache.http.ConnectionClosedException: Connection closed ' \
                                     'unexpectedly","kind":"puppetlabs.orchestrator/unknown-error"})')
        end
        Bolt::ResultSet.new(results)
      end

      expect_out_verbose.with_params('Current config is...')
      expect_out_verbose.with_params('Updating classification to...')
      result = run_plan('peadm::add_replica', params)
      expect(result).not_to be_ok
      expect(attempts).to eq(3)
      expect(result.value.msg).to match(%r{ConnectionClosedException})
      expect(result.value.msg).not_to match(%r{RBAC token})
    end
  end

  # PE-48202: replacing a replica that is still running. PE's
  # `puppet infrastructure forget` can't drop the primary's pglogical
  # replication slots while the old replica holds them open, so it fails
  # part-way and leaves the old replica pinned in PE HA Replica next to the
  # new one. The plan stops the old replica first when it can reach it.
  describe 'replacing a configured replica' do
    let(:params) { { 'primary_host' => 'primary', 'replica_host' => 'replica' } }
    let(:old_replica) { 'old-replica.example.com' }
    let(:cfg) { { 'params' => { 'primary_host' => 'primary', 'replica_host' => old_replica } } }
    let(:certdata) do
      {
        'certificate-exists' => true,
        'certname'           => 'primary',
        'extensions'         => { '1.3.6.1.4.1.34380.1.1.9813' => 'A' },
        'dns-alt-names'      => []
      }
    end
    # pxp-agent too: forgetting another node makes PE run Puppet on every
    # infrastructure node through the orchestrator, which would restart the
    # old replica's pe-postgresql and reopen the replication slots.
    let(:stop_command) { "systemctl stop puppet.service pxp-agent.service 'pe-*'" }

    # Records every command as [target names, command] in run order. Commands
    # in `failing` return a failed result with `failure_output` on stderr.
    def stub_plan(call_log, failing: [], failure_output: 'Error: boom', any_message: true)
      allow_apply
      allow_any_task
      # BoltSpec's catch-all out::message stub takes every call, so a test that
      # expects a specific message must not install it.
      allow_any_out_message if any_message
      allow_any_out_verbose
      allow_task('peadm::code_manager_enabled').always_return({ 'code_manager_enabled' => true })
      allow_task('peadm::get_peadm_config').always_return(cfg)
      allow_task('peadm::cert_data').always_return(certdata)
      allow_task('peadm::cert_valid_status').always_return({ 'certificate-status' => 'valid', 'reason' => 'ok' })
      allow_task('package').always_return({ 'status' => 'uninstalled' })
      allow_plan('peadm::util::copy_deploy_key')
      allow_any_command.return do |targets:, command:, **|
        call_log << [targets.map(&:name), command]
        results = targets.map do |target|
          if failing.any? { |f| command.include?(f) }
            Bolt::Result.new(target, value: { 'stdout' => '', 'stderr' => failure_output, 'exit_code' => 1 },
                                     error: { 'msg' => 'The command failed with exit code 1',
                                              'kind' => 'puppetlabs.tasks/command-error', 'details' => { 'exit_code' => 1 } })
          else
            Bolt::Result.new(target, value: { 'stdout' => '' })
          end
        end
        Bolt::ResultSet.new(results)
      end
    end

    def index_of(call_log, command, target = nil)
      call_log.index { |names, cmd| cmd.include?(command) && (target.nil? || names.include?(target)) }
    end

    it 'stops the old replica before forgetting it' do
      call_log = []
      stub_plan(call_log)

      expect(run_plan('peadm::add_replica', params)).to be_ok

      stop = index_of(call_log, stop_command, old_replica)
      # A Puppet run already in progress (e.g. started by the orchestrator)
      # would start the services again after they were stopped, so the agent
      # is disabled and any run in progress waited for, first.
      script = call_log[stop][1]
      disable = script.index('/opt/puppetlabs/bin/puppet agent --disable')
      wait = script.index('agent_catalog_run_lockfile')
      expect(disable).not_to be_nil
      expect(wait).not_to be_nil
      expect(disable).to be < wait
      expect(wait).to be < script.index(stop_command)
      # Shell variables reach the shell literally (heredoc escaping), and only a
      # live Puppet process named in the lockfile is waited for or ended.
      expect(script).to include('--section agent', 'kill -0 "$pid"', %q(tr '\\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'puppet agent'), 'while running && [ "$n" -lt 120 ]')
      forget = index_of(call_log, "puppet infrastructure forget #{old_replica}", 'primary')
      forget_new = index_of(call_log, 'puppet infrastructure forget replica', 'primary')
      expect(stop).not_to be_nil
      expect(forget).not_to be_nil
      expect(stop).to be < forget
      # The old replica first, straight after stopping it: nothing in between
      # may restart its services.
      expect(forget).to be < forget_new
      expect(forget).to eq(stop + 1)
    end

    context 'when the inventory names the old replica by another name' do
      let(:inventory_data) do
        { 'targets' => [{ 'name' => '10.0.0.9', 'vars' => { 'certname' => old_replica } }] }
      end

      it 'stops it through the inventory target with that certname' do
        call_log = []
        stub_plan(call_log)

        expect(run_plan('peadm::add_replica', params)).to be_ok

        expect(index_of(call_log, stop_command, '10.0.0.9')).not_to be_nil
        expect(index_of(call_log, stop_command, old_replica)).to be_nil
      end
    end

    it 'carries on and forgets it when the old replica cannot be reached' do
      call_log = []
      expect_out_message.with_params("Couldn't stop the services on the previous replica #{old_replica}; continuing as if it were down.")
      stub_plan(call_log, failing: [stop_command], any_message: false)

      expect(run_plan('peadm::add_replica', params)).to be_ok

      expect(index_of(call_log, "puppet infrastructure forget #{old_replica}", 'primary')).not_to be_nil
    end

    it 'warns with the output when forgetting the old replica fails' do
      call_log = []
      expect_out_message.with_params(
        "WARN  Couldn't forget the previous replica #{old_replica} " \
        '(ERROR: replication slot "pgl_pe_rbac_x" is active for PID 42). Its old certificate may not have been revoked. ' \
        "Next: run 'puppet infrastructure forget #{old_replica}' on the primary, then check 'puppetserver ca list --all'.",
      )
      stub_plan(call_log, failing: ["puppet infrastructure forget #{old_replica}"],
                          failure_output: 'ERROR: replication slot "pgl_pe_rbac_x" is active for PID 42',
                          any_message: false)

      expect(run_plan('peadm::add_replica', params)).to be_ok
    end

    it 'keeps the end of a long forget output, without colour codes, in the warning' do
      call_log = []
      reason = 'ERROR: replication slot "pgl_pe_rbac_x" is active for PID 42'
      long_output = "\e[0;32mInfo: #{'x' * 600}\e[0m #{reason}"
      kept = ('x' * 600 + ' ' + reason)[-500, 500]
      expect_out_message.with_params(
        "WARN  Couldn't forget the previous replica #{old_replica} (...#{kept}). Its old certificate may not have been revoked. " \
        "Next: run 'puppet infrastructure forget #{old_replica}' on the primary, then check 'puppetserver ca list --all'.",
      )
      stub_plan(call_log, failing: ["puppet infrastructure forget #{old_replica}"], failure_output: long_output, any_message: false)

      expect(run_plan('peadm::add_replica', params)).to be_ok
    end

    context 'when the configured replica is the primary' do
      let(:cfg) { { 'params' => { 'primary_host' => 'primary', 'replica_host' => 'primary' } } }

      it "doesn't stop the primary's services" do
        call_log = []
        stub_plan(call_log)

        expect(run_plan('peadm::add_replica', params)).to be_ok

        expect(index_of(call_log, stop_command)).to be_nil
      end
    end

    context 'when no replica is configured yet' do
      let(:cfg) { { 'params' => { 'primary_host' => 'primary', 'replica_host' => nil } } }

      it 'stops nothing' do
        call_log = []
        stub_plan(call_log)

        expect(run_plan('peadm::add_replica', params)).to be_ok

        expect(index_of(call_log, stop_command)).to be_nil
      end
    end

    context 'when the configured replica is the new replica host' do
      let(:cfg) { { 'params' => { 'primary_host' => 'primary', 'replica_host' => 'replica' } } }

      it 'does not stop the new replica' do
        call_log = []
        stub_plan(call_log)

        expect(run_plan('peadm::add_replica', params)).to be_ok

        expect(index_of(call_log, stop_command)).to be_nil
      end
    end

    context 'when the new replica is named by IP in the inventory' do
      let(:params) { { 'primary_host' => 'primary', 'replica_host' => '10.0.0.7' } }
      let(:inventory_data) do
        { 'targets' => [{ 'name' => '10.0.0.7', 'vars' => { 'certname' => 'new-replica.example.com' } }] }
      end

      it 'forgets the new replica host by its certname' do
        call_log = []
        stub_plan(call_log)

        expect(run_plan('peadm::add_replica', params)).to be_ok

        expect(index_of(call_log, 'puppet infrastructure forget new-replica.example.com', 'primary')).not_to be_nil
        expect(index_of(call_log, 'puppet infrastructure forget 10.0.0.7')).to be_nil
      end
    end
  end

  # peadm::install writes the Code Manager deploy key to the replica, so
  # add_replica copies it too (PE-48752): from the primary once the replica is
  # provisioned, enabled and has its Puppet service started. The copy itself is
  # covered in spec/plans/util/copy_deploy_key_spec.rb.
  describe 'copying the Code Manager deploy key' do
    let(:params) { { 'primary_host' => 'primary', 'replica_host' => 'replica' } }
    let(:cfg) { { 'params' => { 'primary_host' => 'primary' } } }
    let(:certdata) do
      {
        'certificate-exists' => true,
        'certname'           => 'primary',
        'extensions'         => { '1.3.6.1.4.1.34380.1.1.9813' => 'A' },
        'dns-alt-names'      => []
      }
    end
    let(:key_path) { '/etc/puppetlabs/puppetserver/ssh/id-control_repo.rsa' }
    let(:download_dir) { Dir.mktmpdir('pe48752') }
    let(:local_key) { File.join(download_dir, 'id-control_repo.rsa').tap { |path| File.write(path, 'KEY') } }

    after(:each) { FileUtils.rm_rf(download_dir) }

    # BoltSpec compares out::message stubs with ==, so use a matcher object that
    # "equals" any message containing all the given texts.
    def message_containing(*texts)
      matcher = Object.new
      matcher.define_singleton_method(:to_str) { "message-containing-#{texts.join('+')}" }
      matcher.define_singleton_method(:==) { |message| texts.all? { |text| message.to_s.include?(text) } }
      matcher
    end

    def command_result(target, command, stdout: '', stderr: '', exit_code: 0)
      Bolt::Result.for_command(target, { 'stdout' => stdout, 'stderr' => stderr, 'merged_output' => stdout + stderr, 'exit_code' => exit_code },
                               'command', command, [])
    end

    # Everything add_replica needs to finish. `events` records, in run order,
    # each provision_replica action and each command. `responses` maps a
    # command to command_result arguments (stat prints the key's owner, group
    # and mode on the primary).
    def stub_replica_flow(events, responses = {})
      allow_apply
      allow_any_task
      allow_any_out_message
      allow_any_out_verbose
      allow_task('peadm::code_manager_enabled').always_return({ 'code_manager_enabled' => true })
      allow_task('peadm::get_peadm_config').always_return(cfg)
      allow_task('peadm::cert_data').always_return(certdata)
      allow_task('peadm::cert_valid_status').always_return({ 'certificate-status' => 'valid', 'reason' => 'ok' })
      allow_task('package').always_return({ 'status' => 'uninstalled' })
      allow_plan('peadm::util::copy_file')
      allow_task('peadm::provision_replica').return do |targets:, params:, **_kwargs|
        events << "provision_replica #{params['action']}"
        Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: {}) })
      end
      allow_any_command.return do |targets:, command:, **_kwargs|
        events << command
        Bolt::ResultSet.new(targets.map { |target| command_result(target, command, **responses.fetch(command, {})) })
      end
    end

    def stub_code_manager_settings!(settings)
      output = {
        '_sensitive' => Puppet::Pops::Types::PSensitiveType::Sensitive.new({ 'settings' => settings }),
        'not_carried' => [],
      }
      allow_task('peadm::get_code_manager_config').with_targets(['primary']).always_return(output)
    end

    it 'copies the key from the primary to the replica after the replica is provisioned, enabled and has its Puppet service started' do
      events = []
      stub_replica_flow(events)
      expect_plan('peadm::util::copy_deploy_key').be_called_times(1).return do |params:, **_kwargs|
        events << 'copy_deploy_key'
        expect(Array(params['source_host']).map(&:name)).to eq(['primary'])
        expect(Array(params['target_host']).map(&:name)).to eq(['replica'])
        Bolt::PlanResult.new(nil, 'success')
      end

      result = run_plan('peadm::add_replica', params)

      expect(result).to be_ok
      expect(result.value).to match(%r{\AAdded replica })
      # modify_certificate (run by component_install) starts the Puppet service
      # again, earlier on, when it was running, so compare with the last start.
      expect(events.last).to eq('copy_deploy_key')
      expect(events.index('provision_replica provision')).to be < events.index('provision_replica enable')
      expect(events.index('provision_replica enable')).to be < events.rindex('systemctl start puppet.service')
    end

    it 'does not copy the key when the replica could not be provisioned' do
      stub_replica_flow([])
      allow_task('peadm::provision_replica').error_with('kind' => 'puppetlabs.tasks/task-error', 'msg' => 'pg_basebackup: error: could not connect to server')
      expect_plan('peadm::util::copy_deploy_key').not_be_called
      expect_task('peadm::get_code_manager_config').not_be_called

      # For this reason, not an earlier failure that would pass the example by itself.
      result = run_plan('peadm::add_replica', params)
      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{peadm::provision_replica failed; the replica was not provisioned.*pg_basebackup}m)
    end

    it 'does not copy the key when the replica could not be enabled' do
      stub_replica_flow([])
      allow_task('peadm::provision_replica').return do |targets:, params:, **_kwargs|
        Bolt::ResultSet.new(targets.map do |target|
          if params['action'] == 'enable'
            Bolt::Result.new(target, error: { 'msg' => 'These services are not running', 'kind' => 'puppetlabs.tasks/task-error' })
          else
            Bolt::Result.new(target, value: {})
          end
        end)
      end
      expect_plan('peadm::util::copy_deploy_key').not_be_called

      result = run_plan('peadm::add_replica', params)
      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{the replica was provisioned but not enabled.*These services are not running}m)
    end

    # Extra large: the replica's PostgreSQL host is a separate host.
    it 'copies the key when the replica has its own PostgreSQL host' do
      stub_replica_flow([])
      expect_plan('peadm::util::copy_deploy_key').be_called_times(1)

      expect(run_plan('peadm::add_replica', params.merge('replica_postgresql_host' => 'replica-pg'))).to be_ok
    end

    context 'with the real copy' do
      it 'puts the key on the replica at the same path, with the primary\'s owner, group and mode' do
        events = []
        stub_replica_flow(events, "stat -L -c '%U %G %a' #{key_path}" => { stdout: "pe-puppet pe-puppet 400\n" })
        stub_code_manager_settings!('r10k_private_key' => key_path)
        expect_download(key_path).with_targets(['primary']).return do |targets:, **_kwargs|
          Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'path' => local_key }) })
        end
        expect_upload(local_key).with_destination(key_path).with_targets(['replica'])
        expect_out_message.with_params(message_containing("Copied the Code Manager deploy key #{key_path} from primary to replica"))

        expect(run_plan('peadm::add_replica', params)).to be_ok
        expect(events).to include("chown pe-puppet:pe-puppet #{key_path} && chmod 400 #{key_path}")
        expect(File.exist?(local_key)).to be(false)
      end

      it 'skips the copy, and finishes as it did before, when the primary has no deploy key' do
        events = []
        stub_replica_flow(events)
        stub_code_manager_settings!('r10k_remote' => 'https://git.example.com/control.git')
        expect_download(key_path).not_be_called
        expect_out_message.with_params(message_containing('No Code Manager deploy key (r10k_private_key) is set in the PE Master node group on primary, so none is copied to replica.'))
        expect_out_message.with_params(message_containing('WARN')).not_be_called

        result = run_plan('peadm::add_replica', params)

        expect(result).to be_ok
        expect(result.value).to match(%r{\AAdded replica })
        expect(events.grep(%r{\A(test -f|stat|mkdir|chown)})).to be_empty
      end

      # The replica is provisioned and enabled by now: a failed copy must not fail the
      # plan, or a rerun would provision the replica again to fix a file copy.
      it 'finishes with a warning, not a failure, when the key cannot be copied' do
        events = []
        stub_replica_flow(events, "stat -L -c '%U %G %a' #{key_path}" => { stderr: 'stat: Permission denied', exit_code: 1 })
        stub_code_manager_settings!('r10k_private_key' => key_path)
        expect_out_message.with_params(message_containing("WARN  Couldn't copy the Code Manager deploy key #{key_path} from primary to replica",
                                                          'Permission denied'))

        result = run_plan('peadm::add_replica', params)

        expect(result).to be_ok
        expect(result.value).to match(%r{\AAdded replica })
      end
    end
  end
end
