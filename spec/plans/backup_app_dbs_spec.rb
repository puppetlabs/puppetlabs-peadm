# frozen_string_literal: true

require 'spec_helper'

# PE-47071: migration and custom backups must dump every app database that
# exists for the PE version (derived from peadm::pe_db_names), not only the
# four that used to be hard-coded.
describe 'peadm::backup' do
  include BoltSpec::Plans

  # what the primary's bootstrap.cfg says about the CA storage
  let(:ca_backend) { 'filesystem' }
  let(:pe_version) { '2025.11.0' }
  let(:call_log) { [] }
  # option keys whose service secrets directory is missing on the primary
  let(:secrets_missing) { [] }
  let(:command_targets) { {} }
  # databases `psql -l` reports on the primary
  let(:existing_dbs) do
    ['pe-activity', 'pe-classifier', 'pe-orchestrator', 'pe-rbac', 'pe-inventory', 'pe-hac', 'pe-patching',
     'pe-infra-assistant', 'pe-workflow', 'pe-code-manager', 'postgres', 'template1']
  end
  let(:backup_dir) { '/tmp/pe-backup-1970-01-01T000000Z' }

  before(:each) do
    allow(Puppet::Pops::Time::Timestamp).to receive(:now).and_return(Puppet::Pops::Time::Timestamp.new(0))
    allow_apply
    allow_out_message
    params = { 'primary_host' => 'primary.example.com', 'primary_postgresql_host' => 'postgres' }
    config = { 'params' => params }
    config['pe_version'] = pe_version if pe_version
    allow_task('peadm::get_peadm_config').always_return(config)
    allow_task('peadm::backup_classification')
    allow_any_command.return do |targets:, command:, **|
      call_log << command
      command_targets[command] = targets.map(&:name)
      # report a filesystem-backed CA so the pe-ca handling stays out of the way
      stdout = if command.include?('database-storage-service')
                 ca_backend
               elsif command.include?('; else echo ')
                 secrets_missing.join("\n")
               elsif command.include?('psql -lqt')
                 existing_dbs.map { |db| " #{db.ljust(20)} | pe-postgres | UTF8 | en_US.UTF-8 |" }.join("\n") + "\n"
               else
                 ''
               end
      Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'stdout' => stdout }) })
    end
  end

  def dumped_databases
    call_log.grep(%r{pg_dump}).map { |c| c[%r{dbname=(pe-[a-z-]+)}, 1] }
  end

  context 'with a database-backed CA (PE-47558) and app databases' do
    let(:ca_backend) { 'database' }

    it 'dumps pe-ca once, next to the app databases' do
      only_ca_and_apps = { 'ca' => true, 'config' => false, 'code' => false, 'activity' => false, 'classifier' => false,
                           'orchestrator' => false, 'puppetdb' => false, 'rbac' => false,
                           'code-manager' => false, 'hac' => true, 'infra-assistant' => false, 'inventory' => true,
                           'patching' => false, 'workflow' => true }
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'custom', 'backup' => only_ca_and_apps })).to be_ok
      expect(dumped_databases).to match_array(['pe-ca', 'pe-hac', 'pe-inventory', 'pe-workflow'])
    end
  end

  context 'migration backup' do
    let(:params) { { 'targets' => 'primary', 'backup_type' => 'migration' } }

    it 'warns about nothing on a clean run' do
      expect_out_message.with_params('Warning: not backing up the app databases : they do not exist on the primary').not_be_called
      expect(run_plan('peadm::backup', params)).to be_ok
    end

    it 'dumps every app database that exists on PE 2025.11' do
      expect(run_plan('peadm::backup', params)).to be_ok
      expect(dumped_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb', 'pe-inventory', 'pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow'])
    end

    it 'dumps the app databases from the primary, as the owning pe-<name> user, into <name>/pe-<name>.dump.d' do
      expect(run_plan('peadm::backup', params)).to be_ok
      dump = call_log.find { |c| c.include?('dbname=pe-hac') }
      expect(dump).to include("-f #{backup_dir}/hac/pe-hac.dump.d")
      expect(dump).to include('host=primary')
      expect(dump).to include('user=pe-hac')
    end

    it 'keeps the original four databases (puppetdb on its own host)' do
      expect(run_plan('peadm::backup', params)).to be_ok
      expect(dumped_databases).to include('pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb')
      expect(call_log.find { |c| c.include?('dbname=pe-puppetdb') }).to include('host=postgres')
    end

    it 'looks for the app databases on the primary before dumping them' do
      expect(run_plan('peadm::backup', params)).to be_ok
      probe = call_log.find { |c| c.include?('psql -lqt') }
      expect(probe).to include('pe-postgres')
      # like every other command in the plan, it runs on the plan's target, not on the primary's certname
      expect(command_targets[probe]).to eq(['primary'])
      expect(call_log.index(probe)).to be < call_log.index { |c| c.include?('pg_dump') }
    end

    context 'when an app database does not exist on the primary' do
      # decoys that only contain a selected name must not count as that database
      let(:existing_dbs) { ['pe-activity', 'pe-orchestrator', 'pe-rbac', 'pe-hac', 'pe-patching-old', 'xpe-workflow', 'postgres'] }

      it 'skips it with a warning instead of failing the backup' do
        expect_out_message.with_params('Warning: not backing up the app databases inventory, patching, infra-assistant, workflow: they do not exist on the primary')
        expect(run_plan('peadm::backup', params)).to be_ok
        expect(dumped_databases).to include('pe-hac', 'pe-orchestrator', 'pe-puppetdb')
        expect(dumped_databases).not_to include('pe-workflow', 'pe-patching', 'pe-infra-assistant', 'pe-inventory')
      end
    end

    context 'on PE 2026.0' do
      let(:pe_version) { '2026.0.0' }

      it 'also dumps pe-code-manager' do
        expect(run_plan('peadm::backup', params)).to be_ok
        expect(dumped_databases).to include('pe-code-manager', 'pe-hac')
      end
    end

    context 'on PE 2023.8 (before patching, infra-assistant, workflow and the CA database)' do
      let(:pe_version) { '2023.8.0' }

      it 'dumps only the databases that version has' do
        expect(run_plan('peadm::backup', params)).to be_ok
        expect(dumped_databases).to include('pe-hac', 'pe-inventory')
        expect(dumped_databases).not_to include('pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-ca', 'pe-code-manager')
      end
    end

    context 'when the PE version is not reported' do
      let(:pe_version) { nil }

      it 'dumps only the original four databases, saying why the app databases are left out' do
        expect_out_message.with_params('Warning: the PE version is not known, so the app databases are not dumped separately')
        expect(run_plan('peadm::backup', params)).to be_ok
        expect(dumped_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb'])
        expect(call_log.none? { |c| c.include?('psql -lqt') }).to be true
      end
    end
  end

  context 'custom backup' do
    let(:none) do
      { 'activity' => false, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
        'orchestrator' => false, 'puppetdb' => false, 'rbac' => false,
        'code-manager' => false, 'hac' => false, 'infra-assistant' => false, 'inventory' => false,
        'patching' => false, 'workflow' => false }
    end

    it 'dumps an app database only when its option is selected' do
      params = { 'targets' => 'primary', 'backup_type' => 'custom', 'backup' => none.merge('hac' => true, 'workflow' => true) }
      expect(run_plan('peadm::backup', params)).to be_ok
      expect(dumped_databases).to match_array(['pe-hac', 'pe-workflow'])
    end

    it 'dumps all app databases for the version when nothing is deselected' do
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'custom' })).to be_ok
      expect(dumped_databases).to match_array(['pe-orchestrator', 'pe-activity', 'pe-rbac', 'pe-puppetdb', 'pe-inventory', 'pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow'])
    end

    it 'can leave an app database out' do
      params = { 'targets' => 'primary', 'backup_type' => 'custom', 'backup' => { 'hac' => false } }
      expect(run_plan('peadm::backup', params)).to be_ok
      expect(dumped_databases).not_to include('pe-hac')
      expect(dumped_databases).to include('pe-workflow')
    end
  end

  # An empty pe_build file makes peadm::get_peadm_config report '' as the version: unknown too
  context 'when the PE version is reported as an empty string' do
    let(:pe_version) { '' }

    it 'warns that the version is not known' do
      expect_out_message.with_params('Warning: the PE version is not known, so the app databases are not dumped separately')
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'migration' })).to be_ok
    end
  end

  context 'when the PE version is not a version number' do
    let(:pe_version) { 'garbage' }

    it 'warns that the version is not known' do
      expect_out_message.with_params('Warning: the PE version is not known, so the app databases are not dumped separately')
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'migration' })).to be_ok
    end
  end

  # The "version not known" warning is only about app databases that were asked for
  context 'when the PE version is not reported' do
    let(:pe_version) { nil }
    let(:unknown_version) { 'Warning: the PE version is not known, so the app databases are not dumped separately' }

    it 'does not warn a custom backup that turned every app database off' do
      none = { 'activity' => true, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
               'orchestrator' => false, 'puppetdb' => false, 'rbac' => false, 'code-manager' => false, 'hac' => false,
               'infra-assistant' => false, 'inventory' => false, 'patching' => false, 'workflow' => false }
      expect_out_message.with_params(unknown_version).not_be_called
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'custom', 'backup' => none })).to be_ok
    end

    it 'warns a custom backup that asks only for an app database other than inventory' do
      only_workflow = { 'activity' => false, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
                        'orchestrator' => false, 'puppetdb' => false, 'rbac' => false, 'code-manager' => false, 'hac' => false,
                        'infra-assistant' => false, 'inventory' => false, 'patching' => false, 'workflow' => true }
      expect_out_message.with_params(unknown_version)
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'custom', 'backup' => only_workflow })).to be_ok
    end

    context 'on a known PE version that lacks the app database that was asked for' do
      let(:pe_version) { '2023.7.0' }

      it 'does not claim the version is unknown' do
        only_workflow = { 'activity' => false, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
                          'orchestrator' => false, 'puppetdb' => false, 'rbac' => false, 'code-manager' => false, 'hac' => false,
                          'infra-assistant' => false, 'inventory' => false, 'patching' => false, 'workflow' => true }
        expect_out_message.with_params(unknown_version).not_be_called
        expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'custom', 'backup' => only_workflow })).to be_ok
      end
    end

    it 'does not warn a recovery backup, which leaves the app databases to puppet-backup' do
      expect_out_message.with_params(unknown_version).not_be_called
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'recovery' })).to be_ok
    end
  end

  context 'custom backup that selects an app database while another, unselected one is missing' do
    # everything but pe-workflow exists, so a warning would name exactly workflow
    let(:existing_dbs) do
      ['pe-activity', 'pe-orchestrator', 'pe-rbac', 'pe-inventory', 'pe-hac', 'pe-patching', 'pe-infra-assistant', 'postgres']
    end

    it 'only reports on the selected databases' do
      only_hac = { 'activity' => false, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
                   'orchestrator' => false, 'puppetdb' => false, 'rbac' => false, 'code-manager' => false, 'hac' => true,
                   'infra-assistant' => false, 'inventory' => false, 'patching' => false, 'workflow' => false }
      expect_out_message.with_params('Warning: not backing up the app databases workflow: they do not exist on the primary').not_be_called
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'custom', 'backup' => only_hac })).to be_ok
      expect(dumped_databases).to eq(['pe-hac'])
    end
  end

  # The service secret keys encrypt data in their databases and puppet-backup does
  # not save them, so they travel with the databases they belong to
  context 'service secret keys' do
    def not_found_warning(keys)
      "Warning: the service secret keys of the app databases #{keys} were not found on the primary, so they are not in the backup"
    end

    def secrets_command(service)
      call_log.find { |c| c.include?("/etc/puppetlabs/#{service}/conf.d/secrets") && c.include?('cp -rp') }
    end

    it 'copies the keys of the selected app databases that have them, next to their dumps' do
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'migration' })).to be_ok
      ['infra-assistant', 'patching', 'workflow'].zip(['infra-assistant', 'patching-service', 'workflow-service']).each do |key, service|
        command = secrets_command(service)
        expect(command).not_to be_nil, "no copy of the #{service} keys"
        expect(command).to include("#{backup_dir}/#{key}/secrets")
        expect(command).to include("if [ -d /etc/puppetlabs/#{service}/conf.d/secrets ]")
        # each service's directory is paired with its own key's directory within one fragment
        expect(command).to include("if [ -d /etc/puppetlabs/#{service}/conf.d/secrets ]; then cp -rp /etc/puppetlabs/#{service}/conf.d/secrets #{backup_dir}/#{key}/secrets; else echo #{key}; fi")
      end
    end

    # the keys go into the backup directory, which the tarball step packs and deletes
    it 'copies the keys before the backup directory is packed into the tarball' do
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'migration' })).to be_ok
      tar = call_log.index { |c| c.include?('tar -czf') }
      expect(tar).not_to be_nil
      ['infra-assistant', 'patching-service', 'workflow-service'].each do |service|
        expect(call_log.index(secrets_command(service))).to be < tar
      end
    end

    it 'does not copy the keys of an app database that was not selected' do
      only_workflow = { 'activity' => false, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
                        'orchestrator' => false, 'puppetdb' => false, 'rbac' => false, 'code-manager' => false, 'hac' => false,
                        'infra-assistant' => false, 'inventory' => false, 'patching' => false, 'workflow' => true }
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'custom', 'backup' => only_workflow })).to be_ok
      expect(secrets_command('workflow-service')).not_to be_nil
      expect(secrets_command('patching-service')).to be_nil
      expect(secrets_command('infra-assistant')).to be_nil
    end

    context 'when the service has no secrets directory' do
      let(:secrets_missing) { ['workflow', 'patching'] }

      it 'warns that the keys are not in the backup' do
        expect_out_message.with_params(not_found_warning('workflow, patching'))
        expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'migration' })).to be_ok
      end
    end

    context 'when the command prints something that is not a key' do
      let(:secrets_missing) { ['Last login: today', 'workflow'] }

      it 'names only the real keys in the warning' do
        expect_out_message.with_params(not_found_warning('workflow'))
        expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'migration' })).to be_ok
      end
    end

    it 'does not warn when every keys directory is there' do
      # every warning the plan could produce: any ordered selection of the three service keys
      (0..3).flat_map { |n| ['infra-assistant', 'patching', 'workflow'].permutation(n).map { |keys| keys.join(', ') } }.each do |keys|
        expect_out_message.with_params(not_found_warning(keys)).not_be_called
      end
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'migration' })).to be_ok
    end

    context 'when the database does not exist on the primary' do
      let(:existing_dbs) { ['pe-activity', 'pe-orchestrator', 'pe-rbac', 'pe-hac', 'postgres'] }

      it 'does not copy its keys' do
        expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'migration' })).to be_ok
        expect(secrets_command('workflow-service')).to be_nil
      end
    end

    it 'does not copy any for a recovery backup beyond the ones it already copies' do
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'recovery' })).to be_ok
      expect(call_log.none? { |c| c.match?(%r{#{backup_dir}/(infra-assistant|patching|workflow)/secrets}) }).to be true
    end
  end

  context 'when every selected app database is missing on the primary' do
    let(:existing_dbs) { ['postgres'] }

    it 'dumps nothing for them, copies no keys and warns' do
      only_hac = { 'activity' => false, 'ca' => false, 'classifier' => false, 'code' => false, 'config' => false,
                   'orchestrator' => false, 'puppetdb' => false, 'rbac' => false, 'code-manager' => false, 'hac' => true,
                   'infra-assistant' => false, 'inventory' => false, 'patching' => false, 'workflow' => false }
      expect_out_message.with_params('Warning: not backing up the app databases hac: they do not exist on the primary')
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'custom', 'backup' => only_hac })).to be_ok
      expect(dumped_databases).to eq([])
      expect(call_log.none? { |c| c.include?('conf.d/secrets') }).to be true
    end
  end

  context 'on PE 2026.0 with custom options omitted' do
    let(:pe_version) { '2026.0.0' }

    it 'dumps pe-code-manager (custom defaults every app database to on)' do
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'custom' })).to be_ok
      expect(dumped_databases).to include('pe-code-manager')
    end

    it 'dumps pe-code-manager for a migration backup' do
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'migration' })).to be_ok
      expect(dumped_databases).to include('pe-code-manager')
    end
  end

  context 'recovery backup' do
    it 'leaves the app databases to puppet-backup (config scope)' do
      expect(run_plan('peadm::backup', { 'targets' => 'primary', 'backup_type' => 'recovery' })).to be_ok
      expect(dumped_databases).to eq(['pe-puppetdb'])
    end
  end
end
