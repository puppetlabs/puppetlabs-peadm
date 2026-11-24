# frozen_string_literal: true

require 'spec_helper'

# PE-47071: migration and custom restores must load every app database dump
# that is in the backup and exists for the PE version of the target.
describe 'peadm::restore' do
  include BoltSpec::Plans

  let(:pe_version) { '2025.11.0' }
  # option keys of the app databases whose dump is present in the backup
  let(:dumps_in_backup) { ['hac', 'patching', 'infra-assistant', 'workflow', 'inventory', 'code-manager'] }
  let(:call_log) { [] }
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
               elsif command.include?('.dump.d && echo ')
                 # the probe for the app database dumps present in the backup
                 dumps_in_backup.join("\n")
               else
                 ''
               end
      Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'stdout' => stdout }) })
    end
  end

  def restored_databases
    call_log.grep(%r{pg_restore}).map { |c| c[%r{dbname=(pe-[a-z-]+)}, 1] }
  end

  context 'migration restore' do
    it 'restores every app database that is in the backup and exists for the version' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      expect(restored_databases).to include('pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-inventory')
      expect(restored_databases).not_to include('pe-code-manager')
    end

    it 'restores from <name>/pe-<name>.dump.d on the primary as the owning user, with pglogical cleanup' do
      expect(run_plan('peadm::restore', migration_params)).to be_ok
      restore = call_log.find { |c| c.include?('pg_restore') && c.include?('dbname=pe-hac') }
      expect(restore).to include('host=primary')
      expect(restore).to include('user=pe-hac')
      expect(restore).to include("-Fd #{recovery_dir}/hac/pe-hac.dump.d")
      expect(call_log.any? { |c| c.include?("-d 'pe-hac'") && c.include?('DROP EXTENSION IF EXISTS pglogical CASCADE') }).to be true
    end

    context 'when the backup has only some app database dumps (backups made before this fix)' do
      let(:dumps_in_backup) { ['hac'] }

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

    context 'when the PE version is not reported' do
      let(:pe_version) { nil }

      it 'restores only the original databases and does not probe the backup for app databases' do
        expect(run_plan('peadm::restore', migration_params)).to be_ok
        expect(restored_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb'])
        expect(call_log.none? { |c| c.include?('.dump.d && echo ') }).to be true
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
