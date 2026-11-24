# frozen_string_literal: true

require 'spec_helper'

# PE-47071: migration and custom restores must load every app database dump
# that is in the backup and exists for the PE version of the target.
describe 'peadm::restore' do
  include BoltSpec::Plans

  let(:pe_version) { '2025.11.0' }
  let(:unknown_version) do
    'Warning: the PE version of the target is unknown (its cluster configuration and ' \
      '/opt/puppetlabs/server/pe_build could not be read), so the app databases are not restored'
  end
  # option keys of the app databases whose dump is present in the backup
  let(:dumps_in_backup) { ['hac', 'patching', 'infra-assistant', 'workflow', 'inventory', 'code-manager'] }
  let(:call_log) { [] }
  # contents of /opt/puppetlabs/server/pe_build on the target
  let(:target_pe_build) { '' }
  # databases `psql -l` reports on the target
  let(:existing_dbs) do
    ['pe-activity', 'pe-classifier', 'pe-orchestrator', 'pe-rbac', 'pe-inventory', 'pe-hac', 'pe-patching',
     'pe-infra-assistant', 'pe-workflow', 'pe-code-manager', 'postgres', 'template1']
  end
  let(:recovery_dir) { '/input/file' }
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
      # pe-ca restore is out of scope here: no pe-ca dump, so report 'skip'
      stdout = if command.include?('pe-ca.dump.d')
                 'skip'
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
  end

  # the command that checks which app database dumps are in the backup
  def app_db_probe?(command)
    command.include?('test -d') && command.include?('.dump.d') && !command.include?('pe-ca.dump.d')
  end

  def restored_databases
    call_log.grep(%r{pg_restore}).map { |c| c[%r{dbname=(pe-[a-z-]+)}, 1] }
  end

  context 'migration restore' do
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
    end

    context 'when an app database does not exist on the target' do
      let(:existing_dbs) { ['pe-activity', 'pe-orchestrator', 'pe-rbac', 'pe-inventory', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'postgres'] }

      it 'skips it with a warning, before any service is stopped' do
        expect_out_message.with_params('Warning: not restoring the app databases hac: they do not exist on the target')
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).not_to include('pe-hac')
        expect(restored_databases).to include('pe-workflow', 'pe-patching', 'pe-inventory')
        listing = call_log.index { |c| c.include?('psql -lqt') }
        expect(listing).to be < call_log.index { |c| c.include?('systemctl stop pe-console-services') }
      end
    end

    it 'probes the backup for the dump of each selected app database, without failing on a missing one' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      probe = call_log.find { |c| app_db_probe?(c) }
      expect(probe).to include('(test -d /input/file/hac/pe-hac.dump.d && echo hac) || true')
      expect(probe).to include('(test -d /input/file/workflow/pe-workflow.dump.d && echo workflow) || true')
      expect(probe).not_to include('code-manager')
    end

    context 'when none of the app database dumps is in the backup' do
      let(:dumps_in_backup) { [] }

      it 'restores none of them and warns about all of them' do
        expect_out_message.with_params('Warning: not restoring the app databases inventory, hac, patching, infra-assistant, workflow: their dumps are not in the backup')
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb'])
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
      let(:target_pe_build) { "2025.11.0\n" }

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
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb', 'pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-inventory'])
      end

      it 'does not read the target version when the cluster configuration was read' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(call_log.none? { |c| c.include?('/opt/puppetlabs/server/pe_build') }).to be true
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

  context 'recovery restore' do
    it 'leaves the app databases to puppet-backup' do
      params = { 'targets' => 'primary', 'input_file' => '/input/file.tar.gz', 'restore_type' => 'recovery' }
      expect(run_plan('peadm::restore', params)).to be_ok
      expect(restored_databases).to eq(['pe-puppetdb'])
    end
  end
end
