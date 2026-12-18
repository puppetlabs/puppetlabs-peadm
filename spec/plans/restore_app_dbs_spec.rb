# frozen_string_literal: true

require 'spec_helper'

# PE-47071: migration and custom restores must load every app database dump
# that is in the backup and exists for the PE version of the target.
describe 'peadm::restore' do
  include BoltSpec::Plans

  let(:pe_version) { '2025.11.0' }
  let(:unknown_version) do
    'Warning: the PE version of the target could not be determined (/opt/puppetlabs/server/pe_build is missing, empty or not a version), ' \
      'so the app databases are not restored separately'
  end
  # option keys of the app databases whose dump is present in the backup
  let(:dumps_in_backup) { ['hac', 'patching', 'infra-assistant', 'workflow', 'inventory', 'code-manager'] }
  let(:call_log) { [] }
  # option keys whose keys could not be put back (missing from the backup or the target)
  let(:secrets_missing) { [] }
  # contents of /opt/puppetlabs/server/pe_build on the target
  let(:target_pe_build) { '' }
  # databases `psql -l` reports on the target
  let(:existing_dbs) do
    ['pe-activity', 'pe-classifier', 'pe-orchestrator', 'pe-rbac', 'pe-inventory', 'pe-hac', 'pe-patching',
     'pe-infra-assistant', 'pe-workflow', 'pe-code-manager', 'postgres', 'template1']
  end
  let(:recovery_dir) { '/input/file' }
  # PE-47664: the app services the first stop finds running, and those the
  # final check finds not running again
  let(:app_services_active) { [] }
  let(:app_services_not_back) { [] }
  let(:migration_params) do
    { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'migration', 'console_password' => 'Password1' }
  end

  before(:each) do
    allow_apply
    allow_out_message
    config = { 'params' => { 'primary_host' => 'primary', 'primary_postgresql_host' => 'postgres' } }
    config['pe_version'] = pe_version if pe_version
    allow_task('peadm::get_peadm_config').always_return(config)
    allow_task('peadm::get_psql_version').always_return({ 'version' => '17' })
    allow_task('peadm::backup_classification')
    allow_task('peadm::transform_classification_groups')
    allow_task('peadm::restore_classification')
    allow_task('peadm::rbac_token')
    allow_task('peadm::puppet_runonce')
    allow_task('peadm::wait_until_service_ready')
    allow_any_command.return do |targets:, command:, **|
      call_log << command
      default_result(targets, command)
    end
  end

  # What the target answers to a command, unless an example says otherwise.
  def default_result(targets, command)
    # pe-ca restore is out of scope here: no pe-ca dump, so report 'skip'
    stdout = if command.include?('pe-ca.dump.d')
               'skip'
             elsif app_services_stop?(command)
               app_services_active.map { |svc| "active: #{svc}\nStopping #{svc}" }.join("\n")
             elsif command.include?('systemctl is-active --quiet')
               app_services_not_back.join("\n")
             elsif command.include?('; else echo ')
               secrets_missing.join("\n")
             elsif command.include?('/opt/puppetlabs/server/pe_build')
               target_pe_build
             elsif command.include?('psql -lqt')
               existing_dbs.map { |db| " #{db.ljust(20)} | pe-postgres | UTF8 |" }.join("\n") + "\n"
             elsif app_db_probe?(command)
               # the probe for the app database dumps present in the backup
               dumps_in_backup.join("\n")
             else
               ''
             end
    Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'stdout' => stdout }) })
  end

  # PE-47664: the infra-assistant, patching and workflow services load their
  # secret key only when they start. One left running through the restore keeps
  # the key it had before, and cannot read the restored data. The stop of all
  # three runs as one command; workflow-service is just the marker used to find it.
  def app_services_stop?(command)
    command.include?('systemctl stop pe-workflow-service.service')
  end

  # the command that checks which app database dumps are in the backup
  def app_db_probe?(command)
    command.include?('test -d') && command.include?('.dump.d') && !command.include?('pe-ca.dump.d')
  end

  def restored_databases
    call_log.grep(%r{pg_restore}).map { |c| c[%r{dbname=(pe-[a-z-]+)}, 1] }
  end

  context 'migration restore' do
    it 'warns about nothing on a clean run' do
      expect_out_message.with_params('Warning: not restoring the app databases : their dumps are not in the backup').not_be_called
      expect_out_message.with_params('Warning: not restoring the app databases : they do not exist on the target').not_be_called
      expect(run_plan('peadm::restore', migration_params)).to be_ok
    end

    it 'restores every app database that is in the backup and exists for the version' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb', 'pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-inventory'])
    end

    it 'restores from <name>/pe-<name>.dump.d on the primary as the owning user, with pglogical cleanup' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      restore = call_log.find { |c| c.include?('pg_restore') && c.include?('dbname=pe-hac') }
      expect(restore).to include('host=primary')
      expect(restore).to include('user=pe-hac')
      expect(restore).to include("-Fd #{recovery_dir}/hac/pe-hac.dump.d")
      expect(call_log.any? { |c| c.include?("-d 'pe-hac'") && c.include?('DROP EXTENSION IF EXISTS pglogical CASCADE') }).to be true
      # positive control for the "no schema dropped" assertions below
      expect(call_log.any? { |c| c.include?("-d 'pe-hac'") && c.include?('DROP SCHEMA public') }).to be true
    end

    context 'when an app database does not exist on the target' do
      # a decoy that only contains a selected name must not count as that database
      let(:existing_dbs) { ['pe-activity', 'pe-orchestrator', 'pe-rbac', 'pe-inventory', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-hac-old', 'xpe-hac', 'postgres'] }

      it 'skips it with a warning, before any service is stopped' do
        expect_out_message.with_params('Warning: not restoring the app databases hac: they do not exist on the target')
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).not_to include('pe-hac')
        expect(call_log.none? { |c| c.include?("-d 'pe-hac'") && c.include?('DROP SCHEMA public') }).to be true
        expect(restored_databases).to include('pe-workflow', 'pe-patching', 'pe-inventory')
        listing = call_log.index { |c| c.include?('psql -lqt') }
        stop = call_log.index { |c| c.include?('systemctl stop pe-console-services') }
        expect(listing).to be < stop
        expect(call_log.index { |c| app_db_probe?(c) }).to be < stop
      end
    end

    it 'probes the backup for the dump of each selected app database, without failing on a missing one' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      probe = call_log.find { |c| app_db_probe?(c) }
      expect(probe).to include('(test -d /input/file/hac/pe-hac.dump.d && echo hac) || true')
      expect(probe).to include('(test -d /input/file/workflow/pe-workflow.dump.d && echo workflow) || true')
      expect(probe).not_to include('code-manager')
    end

    context 'when the dump probe prints something that is not a key' do
      let(:dumps_in_backup) { ['Last login: today', 'hac'] }

      it 'restores only the real keys' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to include('pe-hac')
        expect(restored_databases).not_to include('pe-patching', 'pe-workflow', 'pe-inventory', 'pe-infra-assistant')
      end
    end

    context 'when none of the app database dumps is in the backup' do
      let(:dumps_in_backup) { [] }

      it 'restores none of them and warns about all of them' do
        expect_out_message.with_params('Warning: not restoring the app databases inventory, hac, patching, infra-assistant, workflow: their dumps are not in the backup')
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb'])
        expect(call_log.none? { |c| c.match?(%r{-d 'pe-(hac|patching|workflow|inventory|infra-assistant)'}) && c.include?('DROP SCHEMA public') }).to be true
      end
    end

    context 'when the backup has only some app database dumps (backups made before this fix)' do
      let(:dumps_in_backup) { ['hac'] }

      it 'warns about the selected app databases it skips' do
        expect_out_message.with_params('Warning: not restoring the app databases inventory, patching, infra-assistant, workflow: their dumps are not in the backup')
        expect(run_plan('peadm::restore', migration_params)).to be_ok
      end

      it 'skips the app databases whose dump is not in the backup' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to include('pe-hac')
        expect(restored_databases).not_to include('pe-patching', 'pe-workflow', 'pe-infra-assistant', 'pe-inventory')
      end
    end

    context 'on PE 2026.0' do
      let(:pe_version) { '2026.0.0' }

      it 'also restores pe-code-manager' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to include('pe-code-manager', 'pe-hac')
      end
    end

    context 'on PE 2025.3 (before workflow)' do
      let(:pe_version) { '2025.3.0' }

      it 'restores only the app databases that version has' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to include('pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-inventory')
        expect(restored_databases).not_to include('pe-workflow', 'pe-code-manager')
      end
    end

    context 'on PE 2023.7 (before hac)' do
      let(:pe_version) { '2023.7.0' }

      it 'restores only inventory of the app databases' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb', 'pe-inventory'])
      end
    end

    # When the target's cluster configuration can't be read, the plan loads the
    # one in the backup, which describes the source cluster. Its PE version says
    # nothing about the databases the target has, so it must not select them.
    context 'when the cluster configuration is loaded from the backup' do
      it 'does not take the PE version from the backup' do
        allow_task('peadm::get_peadm_config').always_return({})
        Tempfile.create(['peadm_config', '.json']) do |file|
          file.write({ 'params' => { 'primary_host' => 'primary', 'primary_postgresql_host' => 'postgres' }, 'pe_version' => '2026.0.0' }.to_json)
          file.flush
          allow_download("#{recovery_dir}/peadm/peadm_config.json").return do |targets, _source, _destination, _params|
            Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'path' => file.path }) })
          end
          expect_out_message.with_params(unknown_version)
          expect(run_plan('peadm::restore', migration_params)).to be_ok
        end
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb'])
        expect(call_log.none? { |c| app_db_probe?(c) }).to be true
      end
    end

    context 'when the cluster configuration is loaded from the backup but the target reports its version' do
      # differs from both the backup (2026.0.0) and the default stubbed config version (2025.11.0),
      # so the expectations below only hold if the target's pe_build was read
      let(:target_pe_build) { "2025.5.0\n" }

      it 'restores the app databases of the target version, not of the backup' do
        allow_task('peadm::get_peadm_config').always_return({})
        Tempfile.create(['peadm_config', '.json']) do |file|
          file.write({ 'params' => { 'primary_host' => 'primary', 'primary_postgresql_host' => 'postgres' }, 'pe_version' => '2026.0.0' }.to_json)
          file.flush
          allow_download("#{recovery_dir}/peadm/peadm_config.json").return do |targets, _source, _destination, _params|
            Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'path' => file.path }) })
          end
          expect(run_plan('peadm::restore', migration_params)).to be_ok
        end
        expect(call_log.any? { |c| c.include?('/opt/puppetlabs/server/pe_build') }).to be true
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb', 'pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-inventory'])
      end

      it 'does not read the target version when the cluster configuration was read' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(call_log.none? { |c| c.include?('/opt/puppetlabs/server/pe_build') }).to be true
      end
    end

    context 'when the PE version is reported as an empty string' do
      let(:pe_version) { '' }

      it 'warns that the version could not be determined and restores no app database' do
        expect_out_message.with_params(unknown_version)
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb'])
      end
    end

    context 'when the PE version is not a version number' do
      let(:pe_version) { 'garbage' }

      it 'warns that the version could not be determined and restores no app database' do
        expect_out_message.with_params(unknown_version)
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb'])
      end
    end

    context 'when the cluster configuration is loaded from the backup but the target pe_build is not a version' do
      let(:target_pe_build) { "banner\n2025.5.0\n" }

      it 'warns that the version could not be determined and restores no app database' do
        allow_task('peadm::get_peadm_config').always_return({})
        Tempfile.create(['peadm_config', '.json']) do |file|
          file.write({ 'params' => { 'primary_host' => 'primary', 'primary_postgresql_host' => 'postgres' }, 'pe_version' => '2026.0.0' }.to_json)
          file.flush
          allow_download("#{recovery_dir}/peadm/peadm_config.json").return do |targets, _source, _destination, _params|
            Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'path' => file.path }) })
          end
          expect_out_message.with_params(unknown_version)
          expect(run_plan('peadm::restore', migration_params)).to be_ok
        end
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb'])
      end
    end

    context 'when the PE version is not reported' do
      let(:pe_version) { nil }

      it 'restores only the original databases and does not probe the backup for app databases, saying why' do
        expect_out_message.with_params(unknown_version)
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb'])
        expect(call_log.none? { |c| app_db_probe?(c) }).to be true
      end
    end
  end

  context 'custom restore' do
    it 'restores an app database only when its option is selected' do
      none = { 'activity' => false, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
               'orchestrator' => false, 'puppetdb' => false, 'rbac' => false,
               'code-manager' => false, 'hac' => false, 'infra-assistant' => false, 'inventory' => false,
               'patching' => false, 'workflow' => false }
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'custom',
                 'restore' => none.merge('workflow' => true) }
      expect(run_plan('peadm::restore', params)).to be_ok
      expect(restored_databases).to eq(['pe-workflow'])
      probe = call_log.find { |c| app_db_probe?(c) }
      expect(probe).to include('workflow/pe-workflow.dump.d')
      expect(probe).not_to include('hac')
    end
  end

  context 'custom restore with only some options given' do
    it 'defaults the omitted options, including the app databases, to on' do
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'custom', 'restore' => { 'hac' => false } }
      expect(run_plan('peadm::restore', params)).to be_ok
      expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb', 'pe-inventory', 'pe-patching', 'pe-infra-assistant', 'pe-workflow'])
    end
  end

  context 'recovery-db restore' do
    it 'restores only puppetdb' do
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'recovery-db' }
      expect(run_plan('peadm::restore', params)).to be_ok
      expect(restored_databases).to eq(['pe-puppetdb'])
    end
  end

  context 'when the PE version is not reported' do
    let(:pe_version) { nil }
    let(:none_but_orchestrator) do
      { 'activity' => false, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
        'orchestrator' => true, 'puppetdb' => false, 'rbac' => false, 'code-manager' => false, 'hac' => false,
        'infra-assistant' => false, 'inventory' => false, 'patching' => false, 'workflow' => false }
    end

    it 'warns a custom restore that asks for app databases' do
      expect_out_message.with_params(unknown_version)
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'custom' }
      expect(run_plan('peadm::restore', params)).to be_ok
    end

    it 'warns a custom restore that asks only for an app database other than inventory' do
      only_workflow = none_but_orchestrator.merge('workflow' => true)
      expect_out_message.with_params(unknown_version)
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'custom', 'restore' => only_workflow }
      expect(run_plan('peadm::restore', params)).to be_ok
    end

    context 'on a known PE version that lacks the app database that was asked for' do
      let(:pe_version) { '2023.7.0' }

      it 'does not claim the version is unknown' do
        expect_out_message.with_params(unknown_version).not_be_called
        params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'custom',
                   'restore' => none_but_orchestrator.merge('workflow' => true) }
        expect(run_plan('peadm::restore', params)).to be_ok
      end
    end

    it 'does not warn a custom restore that turned every app database off' do
      expect_out_message.with_params(unknown_version).not_be_called
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'custom', 'restore' => none_but_orchestrator }
      expect(run_plan('peadm::restore', params)).to be_ok
    end

    ['recovery', 'recovery-db'].each do |type|
      it "does not warn a #{type} restore" do
        expect_out_message.with_params(unknown_version).not_be_called
        expect(run_plan('peadm::restore', { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => type })).to be_ok
      end
    end
  end

  # config loaded from the backup: the target's own pe_build decides, for custom as for migration
  context 'custom restore when the cluster configuration is loaded from the backup' do
    # differs from the backup (2026.0.0) and the default stubbed config version (2025.11.0)
    let(:target_pe_build) { "2025.5.0\n" }

    def restore_with_config_from_backup(type)
      allow_task('peadm::get_peadm_config').always_return({})
      Tempfile.create(['peadm_config', '.json']) do |file|
        file.write({ 'params' => { 'primary_host' => 'primary', 'primary_postgresql_host' => 'postgres' }, 'pe_version' => '2026.0.0' }.to_json)
        file.flush
        allow_download("#{recovery_dir}/peadm/peadm_config.json").return do |targets, _source, _destination, _params|
          Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'path' => file.path }) })
        end
        params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => type }
        expect(run_plan('peadm::restore', params)).to be_ok
      end
    end

    it 'restores the app databases of the target version' do
      restore_with_config_from_backup('custom')
      expect(call_log.any? { |c| c.include?('/opt/puppetlabs/server/pe_build') }).to be true
      expect(restored_databases).to include('pe-hac', 'pe-infra-assistant')
      expect(restored_databases).not_to include('pe-workflow', 'pe-code-manager')
    end

    ['recovery', 'recovery-db'].each do |type|
      it "does not read the target's pe_build for a #{type} restore" do
        restore_with_config_from_backup(type)
        expect(call_log.size).to be > 1
        expect(call_log.none? { |c| c.include?('/opt/puppetlabs/server/pe_build') }).to be true
      end
    end
  end

  context 'on PE 2026.0 with custom options omitted' do
    let(:pe_version) { '2026.0.0' }

    it 'restores pe-code-manager' do
      expect(run_plan('peadm::restore', { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'custom' })).to be_ok
      expect(restored_databases).to include('pe-code-manager')
    end
  end

  # the service secret keys saved with the databases are put back, as for a recovery restore
  context 'service secret keys' do
    def not_restored_warning(keys)
      "Warning: the service secret keys of the app databases #{keys} were not restored " \
        '(missing from the backup or from the target), so their restored data may not be readable'
    end

    def secrets_command(key)
      call_log.find { |c| c.include?("#{recovery_dir}/#{key}/secrets") && c.include?('chown -R --reference') }
    end

    it 'restores the keys that go with the restored app databases' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      expect(secrets_command('workflow')).to include('/etc/puppetlabs/workflow-service/conf.d/secrets')
      expect(secrets_command('patching')).to include('/etc/puppetlabs/patching-service/conf.d/secrets')
      expect(secrets_command('infra-assistant')).to include('/etc/puppetlabs/infra-assistant/conf.d/secrets')
      expect(secrets_command('hac')).to be_nil
    end

    it 'pairs each service directory with its own key directory' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      { 'workflow' => 'workflow-service', 'patching' => 'patching-service' }.each do |key, service|
        dest = "/etc/puppetlabs/#{service}/conf.d/secrets"
        expected = "if [ -d #{recovery_dir}/#{key}/secrets ] && [ -d #{dest} ]; " \
                   "then cp -r --preserve=mode,timestamps #{recovery_dir}/#{key}/secrets/. #{dest}/"
        expect(secrets_command(key)).to include(expected)
      end
    end

    # the copy must put the contents of the backed-up directory into the target directory, keep
    # modes and timestamps, and be skipped (with a warning) when either directory is missing
    it 'copies the contents of the keys directory and only when both directories exist' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      copy = secrets_command('workflow')
      expect(copy).to include("#{recovery_dir}/workflow/secrets/. /etc/puppetlabs/workflow-service/conf.d/secrets/")
      expect(copy).to include('--preserve=mode,timestamps')
      expect(copy).to include('chown -R --reference=/etc/puppetlabs/workflow-service/conf.d/secrets /etc/puppetlabs/workflow-service/conf.d/secrets')
      expect(copy).to include('[ -d /etc/puppetlabs/workflow-service/conf.d/secrets ]')
      expect(copy).to include("[ -d #{recovery_dir}/workflow/secrets ]")
    end

    it 'restores them after the services are stopped and before the databases are restored' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      stop = call_log.index { |c| c.include?('systemctl stop pe-console-services') }
      keys = call_log.index { |c| c.include?("#{recovery_dir}/workflow/secrets") }
      first_restore = call_log.index { |c| c.include?('pg_restore') }
      expect(keys).to be > stop
      expect(keys).to be < first_restore
    end

    it 'stops the services that use these keys before anything is restored, and again before their keys' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      stops = call_log.each_index.select { |i| app_services_stop?(call_log[i]) }
      expect(stops.size).to eq(2)
      expect(call_log[stops.first]).to eq(call_log[stops.last])
      ['infra-assistant', 'patching-service', 'workflow-service'].each do |svc|
        # older PE versions lack some of these services, so only installed units are stopped;
        # the first stop also says which were running
        expect(call_log[stops.first]).to include(
          "if systemctl cat pe-#{svc}.service >/dev/null 2>&1; then if systemctl is-active --quiet pe-#{svc}.service; " \
          "then echo 'active: pe-#{svc}'; fi; echo 'Stopping pe-#{svc}'; " \
          "systemctl stop pe-#{svc}.service || { echo 'Could not stop pe-#{svc}' >&2; exit 1; }; " \
          "else echo 'pe-#{svc} is not installed, so it is not stopped'; fi",
        )
      end
      # the first stop comes before any restore: puppet-backup's config scope restores the app databases on some builds
      expect(stops.first).to be < call_log.index { |c| c.include?('systemctl stop pe-console-services') }
      expect(stops.first).to be < call_log.index { |c| c.include?('pg_restore') }
      # the second, after anything that runs puppet-infrastructure configure and could start them again, comes before their keys
      expect(stops.last).to be > call_log.index { |c| c.include?('systemctl stop pe-console-services') }
      expect(stops.last).to be < call_log.index { |c| c.include?("#{recovery_dir}/workflow/secrets") }
      expect(stops.last).to be < call_log.index { |c| c.include?('pg_restore') }
      expect(stops.last).to be < call_log.index { |c| c.include?('puppet-infrastructure configure --no-recover') }
    end

    context 'when services that were running before the restore are not running at the end' do
      let(:app_services_active) { ['pe-patching-service', 'pe-workflow-service'] }
      let(:app_services_not_back) { ['pe-workflow-service'] }

      it 'checks only those, after the final wait, and warns about the ones not running' do
        expect_out_message.with_params(
          'Warning: these services were running before the restore and are not running now: pe-workflow-service. ' \
          'PE starts them only when they are enabled in its configuration. Enable them there, or start them with ' \
          "'systemctl start' on primary.",
        )
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        check = call_log.find { |c| c.include?('systemctl is-active --quiet') && !app_services_stop?(c) }
        expect(check).to eq('systemctl is-active --quiet pe-patching-service.service || echo pe-patching-service; ' \
                            'systemctl is-active --quiet pe-workflow-service.service || echo pe-workflow-service')
      end
    end

    context 'when none of the services was running before the restore' do
      it 'does not check them at the end' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(call_log.none? { |c| c.include?('systemctl is-active --quiet') && !app_services_stop?(c) }).to be true
      end
    end

    def connection_error(targets)
      Bolt::ResultSet.new(targets.map do |target|
        Bolt::Result.new(target, value: { '_error' => { 'kind' => 'puppetlabs.tasks/connect-error', 'msg' => 'Connection reset by peer', 'details' => {} } })
      end)
    end

    # A failed stop is a command error whose reason is in the script's stderr.
    def failing_stop(targets)
      Bolt::ResultSet.new(targets.map do |target|
        Bolt::Result.new(target, value: {
                           'stdout' => "active: pe-workflow-service\nStopping pe-workflow-service",
                           'stderr' => 'Could not stop pe-workflow-service.',
                           'exit_code' => 3,
                           '_error' => { 'kind' => 'puppetlabs.tasks/command-error', 'msg' => 'The command failed with exit code 3', 'details' => {} },
                         })
      end)
    end

    # Every other command gets the default answer, so the plan would restore
    # the app keys and databases if it carried on past the failure.
    def fail_command(nth_stop: nil, check: false)
      stops = 0
      allow_any_command.return do |targets:, command:, **|
        call_log << command
        if app_services_stop?(command)
          stops += 1
          next yield(targets) if nth_stop == stops
        elsif check && command.include?('systemctl is-active --quiet')
          next yield(targets)
        end
        default_result(targets, command)
      end
    end

    context 'when the check at the end cannot run' do
      let(:app_services_active) { ['pe-workflow-service'] }

      it 'says the check failed and why, instead of claiming the services are not running' do
        fail_command(check: true) { |targets| connection_error(targets) }
        expect_out_message.with_params(
          'Warning: could not check whether these services, which were running before the restore, are running now: ' \
          "pe-workflow-service. Check them with 'systemctl status' on primary. The check failed: Connection reset by peer",
        )
        # not the 'not running now' warning, which would be wrong when the check could not run
        expect_out_message.with_params(
          'Warning: these services were running before the restore and are not running now: pe-workflow-service. ' \
          'PE starts them only when they are enabled in its configuration. Enable them there, or start them with ' \
          "'systemctl start' on primary.",
        ).not_be_called
        expect(run_plan('peadm::restore', migration_params)).to be_ok
      end
    end

    context 'when one of the services fails to stop before anything is restored' do
      it 'fails the plan with the reason, before anything is restored' do
        fail_command(nth_stop: 1) { |targets| failing_stop(targets) }
        expect_task('peadm::restore_classification').not_be_called
        result = run_plan('peadm::restore', migration_params)
        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/app-service-stop-failed')
        expect(result.value.details).to include('target' => 'primary', 'exit_code' => 3)
        expect(result.value.msg).to eq(
          'Stopping the infra-assistant, patching and workflow services failed on primary: ' \
          'active: pe-workflow-service Stopping pe-workflow-service Could not stop pe-workflow-service. ' \
          "Nothing has been restored yet. Fix the cause (if a service did not stop, 'systemctl status' on " \
          "primary says why), then run the restore again. The services this step stopped before the failure (the 'Stopping' " \
          'lines above) stay stopped until then, and the restore starts them again only if PE has them enabled.',
        )
        expect(call_log.count { |c| app_services_stop?(c) }).to eq(1)
        expect(call_log.none? { |c| c.include?('systemctl stop pe-console-services') }).to be true
        expect(call_log.none? { |c| c.include?('puppet-backup restore') }).to be true
        expect(secrets_command('workflow')).to be_nil
        expect(call_log.none? { |c| c.include?('pg_restore') }).to be true
      end
    end

    context 'when the stop before anything is restored cannot run at all' do
      it "fails the plan with Bolt's reason, as there is no output" do
        fail_command(nth_stop: 1) { |targets| connection_error(targets) }
        result = run_plan('peadm::restore', migration_params)
        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/app-service-stop-failed')
        expect(result.value.details).to include('target' => 'primary', 'exit_code' => nil)
        expect(result.value.msg).to start_with('Stopping the infra-assistant, patching and workflow services failed on primary: Connection reset by peer. ')
        expect(call_log.none? { |c| c.include?('pg_restore') }).to be true
      end
    end

    context 'when the stop again before the keys are restored cannot run at all' do
      it "fails the plan with Bolt's reason, as there is no output" do
        fail_command(nth_stop: 2) { |targets| connection_error(targets) }
        result = run_plan('peadm::restore', migration_params)
        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/app-service-stop-failed')
        expect(result.value.details).to include('target' => 'primary', 'exit_code' => nil)
        expect(result.value.msg).to start_with(
          'Stopping the infra-assistant, patching and workflow services again before their keys are restored failed on primary: ' \
          'Connection reset by peer. The restore is incomplete',
        )
      end
    end

    context 'when one of the services fails to stop again before its keys are restored' do
      it 'fails the plan with the reason, before the app keys and databases are restored' do
        fail_command(nth_stop: 2) { |targets| failing_stop(targets) }
        result = run_plan('peadm::restore', migration_params)
        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/app-service-stop-failed')
        expect(result.value.details).to include('target' => 'primary', 'exit_code' => 3)
        expect(result.value.msg).to eq(
          'Stopping the infra-assistant, patching and workflow services again before their keys are restored failed on primary: ' \
          'active: pe-workflow-service Stopping pe-workflow-service Could not stop pe-workflow-service. ' \
          'The restore is incomplete: the PE services it stopped are still stopped, and depending on the restore type ' \
          'and options part of the backup may already have been restored, but the plan has not put back any service ' \
          "secret keys yet. Fix the cause (if a service did not stop, 'systemctl status' on primary says why), start " \
          "the PE services again with 'puppet infrastructure configure --no-recover' and then 'puppet agent -t' there, " \
          'and only then run the restore again, as it uses the console and PuppetDB.',
        )
        expect(call_log.count { |c| app_services_stop?(c) }).to eq(2)
        expect(secrets_command('workflow')).to be_nil
        expect(call_log.none? { |c| c.include?('pg_restore') }).to be true
      end
    end

    it 'restores the keys of only the selected app databases for a custom restore' do
      only_workflow = { 'activity' => false, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
                        'orchestrator' => false, 'puppetdb' => false, 'rbac' => false, 'code-manager' => false, 'hac' => false,
                        'infra-assistant' => false, 'inventory' => false, 'patching' => false, 'workflow' => true }
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'custom', 'restore' => only_workflow }
      expect(run_plan('peadm::restore', params)).to be_ok
      expect(secrets_command('workflow')).not_to be_nil
      expect(secrets_command('patching')).to be_nil
      expect(secrets_command('infra-assistant')).to be_nil
    end

    context 'when the keys cannot be put back' do
      let(:secrets_missing) { ['workflow'] }

      it 'warns that the restored data may not be readable' do
        expect_out_message.with_params(not_restored_warning('workflow'))
        expect(run_plan('peadm::restore', migration_params)).to be_ok
      end
    end

    context 'when the command prints something that is not a key' do
      let(:secrets_missing) { ['Last login: today', 'workflow'] }

      it 'names only the real keys in the warning' do
        expect_out_message.with_params(not_restored_warning('workflow'))
        expect(run_plan('peadm::restore', migration_params)).to be_ok
      end
    end

    it 'does not warn when the keys are put back' do
      # every warning the plan could produce: any ordered selection of the three service keys
      (0..3).flat_map { |n| ['infra-assistant', 'patching', 'workflow'].permutation(n).map { |keys| keys.join(', ') } }.each do |keys|
        expect_out_message.with_params(not_restored_warning(keys)).not_be_called
      end
      expect(run_plan('peadm::restore', migration_params)).to be_ok
    end

    context 'when the database does not exist on the target' do
      let(:existing_dbs) { ['pe-activity', 'pe-orchestrator', 'pe-rbac', 'pe-inventory', 'pe-patching', 'pe-infra-assistant', 'postgres'] }

      it 'does not restore the keys of that database' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(secrets_command('patching')).not_to be_nil
        expect(secrets_command('workflow')).to be_nil
      end
    end

    context 'when the dump of a database is not in the backup' do
      let(:dumps_in_backup) { ['hac', 'patching'] }

      it 'does not restore the keys of that database' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(secrets_command('patching')).not_to be_nil
        expect(secrets_command('workflow')).to be_nil
      end
    end
  end

  context 'recovery restore' do
    it 'leaves the app databases to puppet-backup' do
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'recovery' }
      expect(run_plan('peadm::restore', params)).to be_ok
      expect(restored_databases).to eq(['pe-puppetdb'])
    end

    # PE-47664: a recovery restore also puts back the keys of these services
    it 'stops the services that use the app database keys before the recovery keys are restored' do
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'recovery' }
      expect(run_plan('peadm::restore', params)).to be_ok
      stops = call_log.each_index.select { |i| app_services_stop?(call_log[i]) }
      expect(stops.size).to eq(2)
      # before the puppet-backup restore of certs, code and config, and again before the keys
      expect(stops.first).to be < call_log.index { |c| c.include?('puppet-backup restore') }
      expect(stops.last).to be < call_log.index { |c| c.include?("#{recovery_dir}/recovery/secrets/") }
    end
  end
end
