# frozen_string_literal: true

require 'spec_helper'
require 'shellwords'
require 'tmpdir'

# migrate.pp is a top-level orchestrator: it decides *which* of
# peadm::backup/install/restore/add_database/add_replica/upgrade to call and
# *with what params*, based on its own guard conditions and a $node_types
# reduction over the old cluster's config. These specs focus on those
# decision points rather than the mechanics of any individual sub-plan
# (those are covered by their own spec files).
describe 'peadm::migrate' do
  include BoltSpec::Plans

  # What the task reports, besides settings, when the catalog leaves nothing out
  # and the old primary has no SSH host keys file.
  NO_CATALOG_FINDINGS = { 'secret_entries' => {}, 'known_hosts_file' => { 'entries' => [], 'hashed' => 0 } }.freeze
  # What peadm::get_code_manager_config says about the catalog it read.
  CACHED_CATALOG = "/opt/puppetlabs/puppet/cache/client_data/catalog/old_primary.json, cached 2026-12-04T05:30:00Z, compiled in the environment 'production'"

  let(:old_primary_host) { 'old_primary' }
  let(:pe_version) { '2019.8.12' }
  # $cluster: populated from the FIRST run_task('peadm::get_peadm_config', ...)
  # call (migrate.pp lines ~53-64), used only for the pre-flight
  # assert_supported_architecture()/cluster.error checks. Kept as a minimally
  # valid "standard" architecture (primary only) everywhere except the
  # cluster-error test, so that check never fails by accident.
  let(:cluster_data) { { 'pe_version' => pe_version, 'params' => { 'primary_host' => old_primary_host } } }

  # $old_peadm_config: populated from the SECOND run_task('peadm::get_peadm_config',
  # ...) call, used to build $node_types / drive the
  # $nodes_to_purge reduction. Deliberately mocked as a
  # payload *separate* from cluster_data (see stub_get_peadm_config! below)
  # so the purge tests can freely set primary/replica/pg hosts to empty
  # without breaking the unrelated architecture assertion on $cluster.
  let(:old_pe_conf_params) do
    {
      'primary_host' => old_primary_host,
      'replica_host' => nil,
      'primary_postgresql_host' => nil,
      'replica_postgresql_host' => nil,
      'compilers' => nil,
      'legacy_compilers' => nil,
    }
  end
  let(:old_pe_conf) { { 'pe_version' => pe_version, 'params' => old_pe_conf_params } }
  let(:license_path) { '/etc/puppetlabs/license.key' }
  let(:suite_license_path) { '/etc/puppetlabs/suite-license.lic' }
  let(:new_primary_host) { 'new_primary' }
  let(:backup_path) { '/tmp/mock-backup.tar.gz' }
  # A throwaway stand-in for the backup Bolt downloads from the old primary. It
  # is a real file because upload_file() insists the source file exists
  # (Puppet::FileSystem.exist?) before handing off to the mock executor. The
  # plan deletes it after a successful migration.
  let(:download_dir) { Dir.mktmpdir('pe48753') }
  let(:downloaded_backup_path) { File.join(download_dir, 'mock-backup.tar.gz').tap { |path| File.write(path, 'backup') } }

  after(:each) { FileUtils.rm_rf(download_dir) }

  # peadm::get_peadm_config is called twice on (effectively) the same
  # certname: once for $cluster, once for $old_peadm_config. return_for_targets
  # can't tell those two calls apart (same target name both times), so we
  # key the response off call order instead.
  def stub_get_peadm_config!
    call_count = 0
    allow_task('peadm::get_peadm_config').return do |targets:, **_kwargs|
      call_count += 1
      data = (call_count == 1) ? cluster_data : old_pe_conf
      Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: data) })
    end
  end

  def stub_precheck!
    allow_task('peadm::precheck').always_return({ 'platform' => 'el-9-x86_64' })
  end

  def stub_pe_conf_read!(content = '{}')
    allow_task('peadm::read_file')
      .with_params('path' => '/etc/puppetlabs/enterprise/conf.d/pe.conf')
      .always_return({ 'content' => content })
  end

  # The old primary's PE Master Code Manager settings, as
  # peadm::get_code_manager_config reports them. None by default: the old
  # primary had no Code Manager remote. _sensitive is wrapped in Sensitive as
  # real Bolt does when it parses task output (BoltSpec's stub would otherwise
  # hand the plan a plain Hash).
  # catalog: what the task read from the old primary's catalog (see
  # stub_code_manager_catalog!); nothing by default.
  def stub_code_manager_config!(settings = {}, not_carried = [], warnings = nil, catalog = {})
    catalog = NO_CATALOG_FINDINGS.merge('catalog_settings' => {}, 'key_files' => {}, 'secrets' => []).merge(catalog)
    output = {
      '_sensitive' => Puppet::Pops::Types::PSensitiveType::Sensitive.new({ 'settings' => settings }.merge(catalog.slice('catalog_settings', 'key_files'))),
      'not_carried' => not_carried,
      'catalog' => CACHED_CATALOG,
    }.merge(catalog.slice('secrets', 'secret_entries', 'known_hosts_file'))
    # Only when the task has something to say, such as which node group it read.
    output['warnings'] = warnings unless warnings.nil?
    allow_task('peadm::get_code_manager_config').with_targets([old_primary_host]).always_return(output)
  end

  # With what the task also read from the old primary's catalog (PE-49231
  # multi-repo): the settings it carries, the key files they name, the names
  # of settings that hold a secret, the entries left out of settings carried
  # without them, and the SSH host keys file's entries.
  def stub_code_manager_catalog!(settings = {}, not_carried = [], catalog_settings:, key_files: {}, secrets: [], secret_entries: {},
                                 known_hosts_file: NO_CATALOG_FINDINGS['known_hosts_file'])
    stub_code_manager_config!(settings, not_carried, nil, 'catalog_settings' => catalog_settings, 'key_files' => key_files, 'secrets' => secrets,
                                                          'secret_entries' => secret_entries, 'known_hosts_file' => known_hosts_file)
  end

  # Stub the old primary's license file(s). A nil content mirrors the
  # real peadm::read_file task, which returns content => null (plus an
  # error) for a missing or unreadable file instead of failing.
  def stub_license_files!(license_key: nil, suite_license: nil)
    {
      license_path => license_key,
      suite_license_path => suite_license,
    }.each do |path, content|
      allow_task('peadm::read_file')
        .with_targets([old_primary_host])
        .with_params('path' => path, '_catch_errors' => true)
        .always_return({ 'content' => content })
    end
  end

  def stub_backup_download_upload!
    allow_plan('peadm::backup').always_return({ 'path' => backup_path })

    allow_download(backup_path).return do |targets:, **_kwargs|
      Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'path' => downloaded_backup_path }) })
    end

    allow_any_upload
  end

  # Everything migrate.pp needs to reach the end of the plan, with commands
  # left wide open (allow_any_command). Individual tests layer expect_plan/
  # expect_command/expect_out_message assertions on top of this.
  def stub_full_flow!
    allow_out_message
    allow_any_command
    stub_precheck!
    stub_pe_conf_read!
    stub_license_files!
    stub_backup_download_upload!
    stub_get_peadm_config!
    allow_plan('peadm::util::check_installer_source')
    stub_code_manager_config!
    allow_task('peadm::puppet_runonce').always_return({})
    allow_task('peadm::wait_until_service_ready').always_return({})
    allow_plan('peadm::install').always_return({})
    allow_plan('peadm::restore').always_return({})
    allow_plan('peadm::add_database').always_return({})
    allow_plan('peadm::add_replica').always_return({})
    allow_plan('peadm::upgrade').always_return({})
  end

  # Same as stub_full_flow!, but leaves `hostname`/`puppet agent --enable`/
  # backup cleanup/purge commands to be asserted explicitly instead of
  # blanket-allowed, for the nodes_to_purge tests where the whole point is
  # which commands get run.
  def stub_full_flow_without_commands!
    allow_out_message
    allow_command('hostname')
    allow_command('/opt/puppetlabs/bin/puppet agent --enable')
    allow_command('rm -rf /tmp/mock-backup.tar.gz /tmp/mock-backup')
    stub_precheck!
    stub_pe_conf_read!
    stub_license_files!
    stub_backup_download_upload!
    stub_get_peadm_config!
    allow_plan('peadm::util::check_installer_source')
    stub_code_manager_config!
    allow_task('peadm::puppet_runonce').always_return({})
    allow_task('peadm::wait_until_service_ready').always_return({})
    allow_plan('peadm::install').always_return({})
    allow_plan('peadm::restore').always_return({})
    allow_plan('peadm::add_database').always_return({})
    allow_plan('peadm::add_replica').always_return({})
    allow_plan('peadm::upgrade').always_return({})
  end

  # BoltSpec compares out::message stubs with ==, so use a matcher object
  # that "equals" any message containing all the given texts. The license
  # block's positive control checks it. Give every text one expectation needs
  # to a single matcher: BoltSpec tries the latest stub first, so a second
  # expectation for the same message takes it over and the earlier one then
  # fails as never called.
  def message_containing(*texts)
    matcher = Object.new
    matcher.define_singleton_method(:to_str) { "message-containing-#{texts.join('+')}" }
    matcher.define_singleton_method(:==) { |message| texts.all? { |text| message.to_s.include?(text) } }
    matcher
  end

  # A failed command as Bolt reports it: the error message only gives the exit
  # code, and the command's own output is in the result's value.
  def expect_failing_command(command, stderr)
    expect_command(command).return do |targets:, **_kwargs|
      Bolt::ResultSet.new(targets.map do |t|
        Bolt::Result.for_command(t, { 'stdout' => '', 'stderr' => stderr, 'merged_output' => stderr, 'exit_code' => 1 },
                                 'command', command, [])
      end)
    end
  end

  def base_params
    { 'old_primary_host' => old_primary_host, 'new_primary_host' => new_primary_host }
  end

  # --------------------------------------------------------------------
  # 1. cluster.error -> fail_plan (lines ~53-57), same guard pattern as
  #    restore.pp / convert_compiler_to_legacy.pp.
  #
  # Deliberately does NOT call stub_full_flow!: only enough is mocked to
  # reach the guard (out::message + the `hostname` connectivity check). If
  # the guard were dropped or checked the wrong key, the plan would barrel
  # on into peadm::precheck, which is *not* mocked here, so the test would
  # fail loudly via UnexpectedInvocation instead of silently passing.
  # --------------------------------------------------------------------
  describe 'cluster validation' do
    it 'fails fast via fail_plan with the task-reported message when the old cluster is invalid' do
      allow_out_message
      allow_command('hostname')
      expect_task('peadm::get_peadm_config')
        .with_targets([old_primary_host])
        .always_return({ 'error' => 'This is not a peadm-compatible cluster. Use peadm::convert first.' })

      result = run_plan('peadm::migrate', base_params)

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('bolt/plan-failure')
      expect(result.value.msg).to eq('This is not a peadm-compatible cluster. Use peadm::convert first.')
    end
  end

  # peadm::restore reaches the new primary by its certname and refuses a
  # migration when Bolt does not resolve that certname to the new primary's
  # target (PE-48713). Check it before anything is backed up or installed.
  describe 'new primary target check' do
    context 'when new_primary_host has a certname var that Bolt does not resolve to it' do
      let(:inventory_data) do
        { 'targets' => [{ 'name' => new_primary_host, 'vars' => { 'certname' => 'new.example.com' } }] }
      end

      it 'fails before it connects to any host' do
        allow_out_message
        expect_command('hostname').not_be_called
        expect_task('peadm::get_peadm_config').not_be_called

        result = run_plan('peadm::migrate', base_params)

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/migration-target-mismatch')
        expect(result.value.msg).to include(
          'new_primary_host new_primary has the certname new.example.com, but Bolt does not reach new.example.com as that target.',
        )
        expect(result.value.msg).to end_with(
          'The inventory target must have new.example.com as its name, or as its certname var with new.example.com also set as its alias, ' \
          'spelled exactly so (Bolt names are case-sensitive), so that Bolt reaches it by that name. Then run the migration again.',
        )
      end
    end

    # Bolt looks names up case-sensitively, so the lowercase certname is not
    # the mixed-case inventory target.
    context 'when the certname differs from the inventory name only in case' do
      let(:inventory_data) do
        { 'targets' => [{ 'name' => 'New.example.com', 'vars' => { 'certname' => 'new.example.com' } }] }
      end

      it 'fails before it connects to any host' do
        allow_out_message
        expect_command('hostname').not_be_called

        result = run_plan('peadm::migrate', base_params.merge('new_primary_host' => 'New.example.com'))

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/migration-target-mismatch')
        expect(result.value.details).to include('target' => 'New.example.com', 'certname' => 'new.example.com')
      end
    end

    context 'when that certname is also an alias of new_primary_host' do
      let(:inventory_data) do
        { 'targets' => [{ 'name' => new_primary_host, 'alias' => ['new.example.com'], 'vars' => { 'certname' => 'new.example.com' } }] }
      end

      it 'carries on' do
        stub_full_flow!
        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end
    end
  end

  # --------------------------------------------------------------------
  # 2. upgrade_version gates both assert_supported_pe_version (top of the
  #    plan, lines ~35-38) and the final run_plan('peadm::upgrade', ...)
  #    call (lines ~164-173).
  # --------------------------------------------------------------------
  describe 'upgrade_version gating' do
    # Exercises the top-of-plan guard in isolation: an unsupported version
    # must blow up in assert_supported_pe_version() before the plan ever
    # gets as far as the `hostname` connectivity check (nothing beyond
    # allow_out_message is mocked, so any further progress would surface
    # as an UnexpectedInvocation).
    it 'fails fast when upgrade_version is set to an unsupported PE version' do
      allow_out_message

      result = run_plan('peadm::migrate', base_params.merge('upgrade_version' => '1.0.0'))

      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{does not support PE 1\.0\.0})
    end

    # A mutation that flips `$upgrade_version and $upgrade_version != '' and
    # !empty($upgrade_version)` to always-true (or drops the guard) would
    # call peadm::upgrade with an undef/blank version; catch that by
    # asserting zero calls when the param is left at its default.
    it 'never calls peadm::upgrade when upgrade_version is not given' do
      stub_full_flow!
      expect_plan('peadm::upgrade').not_be_called

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    # Same guard, exercised via the explicit blank-string branch of the
    # condition (`$upgrade_version != ''`) rather than the undef default.
    it 'never calls peadm::upgrade when upgrade_version is an empty string' do
      stub_full_flow!
      expect_plan('peadm::upgrade').not_be_called

      expect(run_plan('peadm::migrate', base_params.merge('upgrade_version' => ''))).to be_ok
    end

    # A mutation that hardcodes/loses the version when forwarding to
    # peadm::upgrade would still leave this test's plan-level "was it
    # called at all" assertion green with a weaker check; asserting the
    # forwarded value equals the input exactly catches that.
    it 'runs assert_supported_pe_version and forwards upgrade_version unchanged to peadm::upgrade when set' do
      stub_full_flow!
      expect_plan('peadm::upgrade').return do |params:, **_kwargs|
        expect(params['version']).to eq('2023.8.10')
        expect(params['primary_host']).to eq(new_primary_host)
        Bolt::PlanResult.new({}, 'success')
      end

      expect(run_plan('peadm::migrate', base_params.merge('upgrade_version' => '2023.8.10'))).to be_ok
    end
  end

  # --------------------------------------------------------------------
  # 2b. download_mode and installer sources (PE-47661). The new primary is
  #     installed at the old cluster's version and only later upgraded to
  #     upgrade_version, so install and upgrade each get their own source.
  # --------------------------------------------------------------------
  describe 'installer download options' do
    let(:install_source) { 'https://deploy:install-secret@mirror.example.com/pe/puppet-enterprise-2019.8.12-el-9-x86_64.tar.gz' }
    let(:upgrade_source) { 'https://deploy:upgrade-secret@mirror.example.com/pe/puppet-enterprise-2023.8.10-el-9-x86_64.tar.gz' }
    let(:upgrade_params) { base_params.merge('upgrade_version' => '2023.8.10') }

    def expect_download_options(plan, mode:, source:)
      expect_plan(plan).be_called_times(1).return do |params:, **_kwargs|
        expect(params['download_mode']).to eq(mode)
        expect(params['pe_installer_source']).to eq(source)
        Bolt::PlanResult.new({}, 'success')
      end
    end

    # direct was hardcoded before download_mode existed; keeping it as the
    # default means existing migrate runs behave exactly as before.
    it 'defaults to direct with no custom source for both install and upgrade' do
      stub_full_flow!
      expect_download_options('peadm::install', mode: 'direct', source: nil)
      expect_download_options('peadm::upgrade', mode: 'direct', source: nil)

      expect(run_plan('peadm::migrate', upgrade_params)).to be_ok
    end

    it 'passes download_mode=bolthost through to both install and upgrade' do
      stub_full_flow!
      expect_download_options('peadm::install', mode: 'bolthost', source: nil)
      expect_download_options('peadm::upgrade', mode: 'bolthost', source: nil)

      expect(run_plan('peadm::migrate', upgrade_params.merge('download_mode' => 'bolthost'))).to be_ok
    end

    it 'sends pe_installer_source to install and upgrade_pe_installer_source to upgrade' do
      stub_full_flow!
      expect_download_options('peadm::install', mode: 'direct', source: install_source)
      expect_download_options('peadm::upgrade', mode: 'direct', source: upgrade_source)

      params = upgrade_params.merge('pe_installer_source' => install_source, 'upgrade_pe_installer_source' => upgrade_source)
      expect(run_plan('peadm::migrate', params)).to be_ok
    end

    it 'rejects a download_mode that is not direct or bolthost' do
      result = run_plan('peadm::migrate', base_params.merge('download_mode' => 'ftp'))

      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{parameter 'download_mode' expects a match for Peadm::Download_mode})
    end

    # Installer URLs can carry credentials, so migrate logs only the tarball
    # name. peadm::upgrade logs its own source the same way (stubbed here).
    it 'logs only the tarball name of each installer source' do
      stub_full_flow!
      expect_out_message.with_params("Parameter 'pe_installer_source': [puppet-enterprise-2019.8.12-el-9-x86_64.tar.gz]")
      expect_out_message.with_params("Parameter 'upgrade_pe_installer_source': [puppet-enterprise-2023.8.10-el-9-x86_64.tar.gz]")
      expect_out_message.with_params("Parameter 'download_mode': [direct]")

      params = upgrade_params.merge('pe_installer_source' => install_source, 'upgrade_pe_installer_source' => upgrade_source)
      expect(run_plan('peadm::migrate', params)).to be_ok
    end

    # A signed token after '?' must not be logged either, even though the
    # plan then rejects the URL.
    it 'drops the query string from the logged tarball name' do
      allow_out_message
      allow_any_command
      stub_precheck!
      stub_get_peadm_config!
      expect_out_message.with_params("Parameter 'pe_installer_source': [puppet-enterprise-2019.8.12-el-9-x86_64.tar.gz]")

      result = run_plan('peadm::migrate', base_params.merge('pe_installer_source' => "#{install_source}?X-Amz-Signature=a/b"))
      expect(result).not_to be_ok
    end
  end

  # --------------------------------------------------------------------
  # 2c. Installer checks before the backup (PE-47661): a wrong or
  #     unreachable installer must fail the plan before anything changes.
  # --------------------------------------------------------------------
  describe 'installer checks before the backup' do
    let(:mirror) { 'https://mirror.example.com/pe' }
    let(:install_name) { 'puppet-enterprise-2019.8.12-el-9-x86_64.tar.gz' }
    let(:upgrade_name) { 'puppet-enterprise-2023.8.10-el-9-x86_64.tar.gz' }
    let(:upgrade_params) { base_params.merge('upgrade_version' => '2023.8.10') }

    def stub_until_backup!
      allow_out_message
      allow_any_command
      stub_precheck!
      stub_get_peadm_config!
      expect_plan('peadm::backup').not_be_called
    end

    def expect_check(name, source, targets, mode: 'direct')
      expect_plan('peadm::util::check_installer_source').with_params(
        'targets' => targets, 'source' => source, 'tarball_name' => name, 'download_mode' => mode,
      )
    end

    it 'checks the default installer for the old version, then the upgrade installer' do
      stub_full_flow!
      expect_check(install_name, "https://s3.amazonaws.com/pe-builds/released/2019.8.12/#{install_name}", [new_primary_host])
      expect_check(upgrade_name, "https://s3.amazonaws.com/pe-builds/released/2023.8.10/#{upgrade_name}", [new_primary_host])

      expect(run_plan('peadm::migrate', upgrade_params)).to be_ok
    end

    # peadm::upgrade downloads the upgrade installer on every new host in direct
    # mode, so each of them must be checked, not only the primary.
    it 'checks the upgrade installer on every new host' do
      stub_full_flow!
      expect_check(install_name, "https://s3.amazonaws.com/pe-builds/released/2019.8.12/#{install_name}", [new_primary_host])
      expect_check(
        upgrade_name,
        "https://s3.amazonaws.com/pe-builds/released/2023.8.10/#{upgrade_name}",
        [new_primary_host, 'new_replica', 'new_pg_primary', 'new_pg_replica'],
      )

      params = upgrade_params.merge('replica_host' => 'new_replica', 'primary_postgresql_host' => 'new_pg_primary',
                                    'replica_postgresql_host' => 'new_pg_replica')
      expect(run_plan('peadm::migrate', params)).to be_ok
    end

    it 'checks a custom installer source in bolthost mode' do
      stub_full_flow!
      expect_check(install_name, "#{mirror}/#{install_name}", [new_primary_host], mode: 'bolthost')

      params = base_params.merge('pe_installer_source' => "#{mirror}/#{install_name}", 'download_mode' => 'bolthost')
      expect(run_plan('peadm::migrate', params)).to be_ok
    end

    it 'checks only the install installer, with a note, when upgrade_version is not set' do
      stub_full_flow!
      expect_check(install_name, "https://s3.amazonaws.com/pe-builds/released/2019.8.12/#{install_name}", [new_primary_host])
      expect_out_message.with_params('Ignoring upgrade_pe_installer_source: upgrade_version is not set, so there is no upgrade')

      expect(run_plan('peadm::migrate', base_params.merge('upgrade_pe_installer_source' => "#{mirror}/#{upgrade_name}"))).to be_ok
    end

    it 'fails before the backup when the installer sources are swapped' do
      stub_until_backup!

      params = upgrade_params.merge('pe_installer_source' => "#{mirror}/#{upgrade_name}", 'upgrade_pe_installer_source' => "#{mirror}/#{install_name}")
      result = run_plan('peadm::migrate', params)

      expect(result).not_to be_ok
      expect(result.value.msg).to eq(
        "pe_installer_source must point to #{install_name} (PE 2019.8.12 for the new primary's platform), but its file name is #{upgrade_name}.",
      )
    end

    it "fails before the backup when the upgrade installer doesn't match upgrade_version" do
      stub_until_backup!
      allow_plan('peadm::util::check_installer_source')

      wrong_name = 'puppet-enterprise-2023.8.9-el-9-x86_64.tar.gz'
      result = run_plan('peadm::migrate', upgrade_params.merge('upgrade_pe_installer_source' => "#{mirror}/#{wrong_name}"))

      expect(result).not_to be_ok
      expect(result.value.msg).to start_with("upgrade_pe_installer_source must point to #{upgrade_name}")
    end

    it 'fails before the backup when an installer URL has a query string' do
      stub_until_backup!

      result = run_plan('peadm::migrate', base_params.merge('pe_installer_source' => "#{mirror}/#{install_name}?token=secret"))

      expect(result).not_to be_ok
      expect(result.value.msg).to start_with("pe_installer_source can't have a query string or fragment")
      expect(result.value.msg).not_to include('secret')
    end

    it "doesn't take the backup when an installer can't be downloaded" do
      stub_until_backup!
      expect_plan('peadm::util::check_installer_source').error_with('kind' => 'bolt/plan-failure', 'msg' => "Can't download the PE installer")

      result = run_plan('peadm::migrate', base_params)

      expect(result).not_to be_ok
      expect(result.value.msg).to eq("Can't download the PE installer")
    end
  end

  # --------------------------------------------------------------------
  # PE-49209: the final `puppet agent --enable` must use the full path;
  # /opt/puppetlabs/bin is not on the non-interactive sudo secure_path on
  # el-9, so a bare `puppet` exits 127.
  # --------------------------------------------------------------------
  describe 'enabling the agent on the new hosts' do
    it 'runs puppet agent --enable by full path on the new primary' do
      stub_full_flow!
      expect_command('/opt/puppetlabs/bin/puppet agent --enable').with_targets([new_primary_host])

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'runs it by full path on every new host (replica and postgresql hosts included)' do
      stub_full_flow!
      all_new = [new_primary_host, 'new_replica', 'new_pg_primary', 'new_pg_replica']
      expect_command('/opt/puppetlabs/bin/puppet agent --enable').with_targets(all_new)

      params = base_params.merge('replica_host' => 'new_replica',
                                 'primary_postgresql_host' => 'new_pg_primary',
                                 'replica_postgresql_host' => 'new_pg_replica')
      expect(run_plan('peadm::migrate', params)).to be_ok
    end
  end

  # --------------------------------------------------------------------
  # 3. $nodes_to_purge reduction (lines ~102-123) and the purge/no-purge
  #    branch that follows it (lines ~127-135).
  # --------------------------------------------------------------------
  describe 'nodes_to_purge' do
    # A mutation that pushes the Array itself (`$memo + [$value]`) instead
    # of flattening it (`$memo + $value.filter { ... }`) would purge a
    # single malformed "node" (Ruby's stringified array) instead of two
    # real hostnames; asserting both individual purge commands run catches
    # that.
    context 'when a node_type value is an Array (e.g. legacy_compilers)' do
      let(:old_pe_conf_params) do
        {
          'primary_host' => nil,
          'replica_host' => nil,
          'primary_postgresql_host' => nil,
          'replica_postgresql_host' => nil,
          'compilers' => nil,
          'legacy_compilers' => ['legacy1', 'legacy2'],
        }
      end

      it 'purges every element of the array individually' do
        stub_full_flow_without_commands!
        expect_out_message.with_params('Purging nodes from old configuration individually')
        expect_command('/opt/puppetlabs/bin/puppet node purge legacy1')
        expect_command('/opt/puppetlabs/bin/puppet node purge legacy2')

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end
    end

    # A mutation that wraps the scalar branch in an extra array
    # (`$memo + [[$value]]`) or otherwise mishandles the non-Array `else`
    # would either purge a malformed node or purge nothing; asserting
    # exactly one purge command for the exact hostname catches both.
    context 'when a node_type value is a scalar hostname' do
      let(:old_pe_conf_params) do
        {
          'primary_host' => old_primary_host,
          'replica_host' => nil,
          'primary_postgresql_host' => nil,
          'replica_postgresql_host' => nil,
          'compilers' => nil,
          'legacy_compilers' => nil,
        }
      end

      it 'purges the scalar value as a single node' do
        stub_full_flow_without_commands!
        expect_out_message.with_params('Purging nodes from old configuration individually')
        expect_command("/opt/puppetlabs/bin/puppet node purge #{old_primary_host}")

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end
    end

    # A mutation that inverts `if !empty($nodes_to_purge)` (or always takes
    # the purge branch) would either skip a real purge or run
    # `puppet node purge` with no/garbage arguments here; since no purge
    # command is stubbed at all in this test, either mistake surfaces as
    # an UnexpectedInvocation, and the message assertion pins down the
    # intended "nothing to purge" branch.
    context 'when every node_type value is empty' do
      let(:old_pe_conf_params) do
        {
          'primary_host' => nil,
          'replica_host' => nil,
          'primary_postgresql_host' => nil,
          'replica_postgresql_host' => nil,
          'compilers' => nil,
          'legacy_compilers' => nil,
        }
      end

      it 'takes the "nothing to purge" path and issues zero purge commands' do
        stub_full_flow_without_commands!
        expect_out_message.with_params('No nodes to purge from old configuration')
        expect_out_message.with_params('Purging nodes from old configuration individually').not_be_called

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'does not run Puppet on the new primary, or wait for it' do
        stub_full_flow_without_commands!
        expect_task('peadm::puppet_runonce').not_be_called
        expect_task('peadm::wait_until_service_ready').not_be_called

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end
    end

    # Purged nodes stay in the new primary's file-sync client list, CA
    # inventory and client-tools node list until it runs Puppet again, and the
    # first `puppet-code deploy --wait` waits on them (PE-48756). So the plan
    # runs Puppet on the new primary once, straight after the last purge, then
    # waits for its pe-puppetserver before it adds any database or replica host.
    context 'when there are nodes to purge' do
      let(:old_pe_conf_params) { super().merge('legacy_compilers' => ['legacy1', 'legacy2']) }
      let(:purged_nodes) { [old_primary_host, 'legacy1', 'legacy2'] }
      # puppet_runonce prints this line (with a dot for each second it waits for
      # a run in progress) before Puppet's own output.
      let(:preamble) { "Check for and wait up to 5 minutes for in-progress run to complete..\n" }
      let(:warning_start) { 'WARN  The Puppet run on the new primary new_primary, after purging the old nodes, failed (' }
      let(:warning_middle) { '). Until a Puppet run there succeeds' }

      def purge_command(node)
        "/opt/puppetlabs/bin/puppet node purge #{Shellwords.escape(node)}"
      end

      # puppet_runonce's result as Bolt builds it from the task's stdout: a
      # failed task's output is in the result's value, and Bolt's own message
      # only gives the exit code.
      def runonce_result(targets, output, exit_code)
        Bolt::ResultSet.new(targets.map do |target|
          Bolt::Result.for_task(target, preamble + output, '', exit_code, 'peadm::puppet_runonce', [])
        end)
      end

      def stub_failed_run!(output)
        expect_task('peadm::puppet_runonce').with_targets([new_primary_host]).be_called_times(1).return do |targets:, **_kwargs|
          runonce_result(targets, output, 1)
        end
      end

      # Texts that must not be in the warning. Call it after the example's own
      # expect_out_message: BoltSpec tries the latest stub first, so these see
      # the warning before that expectation does.
      def refuse_in_warning(*texts)
        texts.each { |text| expect_out_message.with_params(message_containing('WARN  The Puppet run', text)).not_be_called }
      end

      def stub_purges!
        stub_full_flow_without_commands!
        purged_nodes.each { |node| allow_command(purge_command(node)) }
      end

      it 'runs Puppet on the new primary once after the last purge, then waits for its pe-puppetserver, before any database or replica is added' do
        stub_full_flow_without_commands!
        events = []
        purged_nodes.each do |node|
          expect_command(purge_command(node)).return do |targets:, **_kwargs|
            events << "purge #{node}"
            Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target) })
          end
        end
        # with_params would also have to list the tasks' defaulted parameters, so
        # check the ones that matter in the return blocks.
        expect_task('peadm::puppet_runonce').with_targets([new_primary_host]).be_called_times(1).return do |targets:, params:, **_kwargs|
          events << "puppet_runonce catch_errors=#{params['_catch_errors']} noop=#{params['noop'].inspect}"
          runonce_result(targets, "Notice: Applied catalog in 12.34 seconds\n", 0)
        end
        expect_task('peadm::wait_until_service_ready').with_targets([new_primary_host]).be_called_times(1).return do |targets:, params:, **_kwargs|
          events << "wait_until_service_ready #{params['service']}:#{params['port']}"
          Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: {}) })
        end
        expect_plan('peadm::add_database').be_called_times(1).return do |**_kwargs|
          events << 'add_database'
          Bolt::PlanResult.new({}, 'success')
        end
        expect_plan('peadm::add_replica').be_called_times(1).return do |**_kwargs|
          events << 'add_replica'
          Bolt::PlanResult.new({}, 'success')
        end
        # A run that succeeded prints no warning.
        expect_out_message.with_params(message_containing('after purging the old nodes, failed')).not_be_called

        params = base_params.merge('primary_postgresql_host' => 'new_pg_primary', 'replica_host' => 'new_replica')
        expect(run_plan('peadm::migrate', params)).to be_ok
        expect(events).to eq(purged_nodes.map { |node| "purge #{node}" } +
                             ['puppet_runonce catch_errors=true noop=nil', 'wait_until_service_ready all:8140', 'add_database', 'add_replica'])
      end

      context 'when a node name has shell metacharacters' do
        let(:old_pe_conf_params) { super().merge('legacy_compilers' => ['legacy1; touch /tmp/pwned']) }

        it 'quotes it in the purge command' do
          stub_full_flow_without_commands!
          expect_command("/opt/puppetlabs/bin/puppet node purge #{old_primary_host}")
          expect_command('/opt/puppetlabs/bin/puppet node purge legacy1\;\ touch\ /tmp/pwned')

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end
      end

      # The steps after the run ran in this same state, with no Puppet run after
      # the purge, before PE-48756, and stopping here would skip them. So a failed
      # run is a warning that says what to do, and the plan still waits for the
      # services and carries on.
      it 'carries on with a warning that says what to do when the Puppet run fails' do
        stub_purges!
        stub_failed_run!("Error: Failed to apply catalog: boom\n")
        expect_out_message.with_params(message_containing(
                                         "#{warning_start}Error: Failed to apply catalog: boom#{warning_middle}",
                                         "and a 'puppet-code deploy --wait' may wait on one.",
                                         "Next: fix the cause shown, then run 'puppet agent -t' on new_primary.",
                                       ))
        expect_task('peadm::wait_until_service_ready').with_targets([new_primary_host]).be_called_times(1)
        expect_plan('peadm::add_replica').be_called_times(1)

        expect(run_plan('peadm::migrate', base_params.merge('replica_host' => 'new_replica'))).to be_ok
      end

      # The run can leave pe-puppetserver restarting. If it doesn't come back,
      # the new primary isn't working, so the plan fails there instead of adding
      # hosts to it.
      it 'fails, and adds no host, when pe-puppetserver on the new primary is not ready after the run' do
        stub_purges!
        wait = expect_task('peadm::wait_until_service_ready').with_targets([new_primary_host])
        wait.error_with('kind' => 'puppetlabs.tasks/task-error', 'msg' => 'Timed out waiting for service')
        expect_plan('peadm::add_replica').not_be_called

        result = run_plan('peadm::migrate', base_params.merge('replica_host' => 'new_replica'))

        expect(result).not_to be_ok
        expect(result.value.msg).to include("run_task 'peadm::wait_until_service_ready' failed")
      end

      # A real failed run is long. Puppet prints the error in the middle; after
      # it come the resources it skipped because of it (here more than 2000
      # characters of them) and the run time. The warning has to carry the
      # error, wherever it is in the output. The task runs Puppet without
      # colour, so the colour codes here only check the safeguard.
      it 'shows the Error lines of a long failed run, wherever they are, not the lines after them' do
        stub_purges!
        skipped = (1..30).map { |n| "Warning: /Stage[main]/Profile::Foo/Service[qux#{n}]: Skipping because of failed dependencies" }
        expect(skipped.join("\n").length).to be > 2000
        stub_failed_run!(([
          "Info: Using environment 'production'",
          'Notice: padding ' * 80,
          "\e[0;31mError: /Stage[main]/Profile::Foo/Exec[bar]: Failed to call refresh: 'bar --baz' returned 1 instead of one of [0]\e[0m",
        ] + skipped + ['Notice: Applied catalog in 41.07 seconds']).join("\n"))
        expect_out_message.with_params(message_containing(
                                         "#{warning_start}Error: /Stage[main]/Profile::Foo/Exec[bar]: Failed to call refresh: " \
                                         "'bar --baz' returned 1 instead of one of [0]#{warning_middle}",
                                       ))
        refuse_in_warning("\e", 'Skipping because of failed dependencies', 'Applied catalog', 'Using environment', 'Check for and wait')

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'shows the end of the output, capped, when a failed run printed no Error line' do
        stub_purges!
        stub_failed_run!((['Info: header at the start'] + (1..40).map { |n| "Notice: padding line #{n}" } +
                          ["\e[0;33mWarning: the last thing that happened\e[0m"]).join("\n"))
        expect_out_message.with_params(message_containing("#{warning_start}...", "Warning: the last thing that happened#{warning_middle}"))
        refuse_in_warning("\e", 'header at the start', 'Check for and wait')

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      # What the warning shows is one line: the Error lines (all of them, up to
      # 500 characters), else the end of the output (up to 500 characters).
      it 'shows every Error line of a failed run, on one line' do
        stub_purges!
        stub_failed_run!("Error: first problem\nNotice: between\nError: second problem\nNotice: Applied catalog in 1 seconds")
        expect_out_message.with_params(message_containing("#{warning_start}Error: first problem Error: second problem#{warning_middle}"))
        refuse_in_warning("\n")

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'caps the Error lines it shows at 500 characters, and says it did' do
        stub_purges!
        stub_failed_run!("Error: #{'x' * 700}\nNotice: Applied catalog in 1 seconds")
        expect_out_message.with_params(message_containing("#{warning_start}Error: #{'x' * 493}...#{warning_middle}"))

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      # A disabled agent prints only this notice and exits 1, with no Error line
      # (Puppet 8, lib/puppet/agent.rb).
      it "shows the whole of a short failed run that printed no Error line, on one line, without the task's own first line" do
        stub_purges!
        stub_failed_run!("Notice: Skipping run of Puppet configuration client; administratively disabled (Reason: 'upgrade');\n" \
                         "Use 'puppet agent --enable' to re-enable.\n")
        expect_out_message.with_params(message_containing("#{warning_start}Notice: Skipping run of Puppet configuration client; " \
                                                          "administratively disabled (Reason: 'upgrade'); Use 'puppet agent --enable' to re-enable." \
                                                          "#{warning_middle}"))
        refuse_in_warning("\n", 'Check for and wait')

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      # Only lines that start with "Error:" are Puppet's errors. A command's
      # output that contains "Error:" comes in a Notice.
      it 'does not take a Notice that quotes "Error:" for an Error line' do
        stub_purges!
        stub_failed_run!("Notice: /Stage[main]/Foo/Exec[x]/returns: Error: from the command\nNotice: Applied catalog in 2 seconds\n")
        expect_out_message.with_params(message_containing("#{warning_start}Notice: /Stage[main]/Foo/Exec[x]/returns: Error: from the command " \
                                                          "Notice: Applied catalog in 2 seconds#{warning_middle}"))

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      # The real end of the output, even when it is far longer (more than 1 MiB
      # here) than what is shown.
      it 'shows the last 500 characters of a long failed run that printed no Error line' do
        stub_purges!
        stub_failed_run!("Notice: #{'b' * 1_100_000} END")
        expect_out_message.with_params(message_containing("#{warning_start}...#{'b' * 496} END#{warning_middle}"))

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'warns with the error message when the failed run printed only blank output' do
        stub_purges!
        stub_failed_run!("  \n")
        expect_out_message.with_params(message_containing("#{warning_start}The task failed with exit code 1#{warning_middle}"))

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      # With nothing on stdout (for example when the task could not start),
      # Bolt's message holds the task's stderr after a line break.
      it "shows Bolt's error message on one line, capped, when the failed run has no output" do
        stub_purges!
        message = "The task failed with exit code 126 and no stdout, but stderr contained:\nsudo: #{'y' * 700}"
        expect_task('peadm::puppet_runonce').with_targets([new_primary_host]).error_with('kind' => 'puppetlabs.tasks/task-error', 'msg' => message)
        expect_out_message.with_params(message_containing("#{warning_start}#{message.tr("\n", ' ')[0, 500]}...#{warning_middle}"))
        refuse_in_warning("\n")

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it "shows Bolt's error message without the line break it ends with" do
        stub_purges!
        message = "The task failed with exit code 126 and no stdout, but stderr contained:\nbash: /tmp/x/puppet_runonce.sh: Permission denied\n"
        expect_task('peadm::puppet_runonce').with_targets([new_primary_host]).error_with('kind' => 'puppetlabs.tasks/task-error', 'msg' => message)
        expect_out_message.with_params(message_containing("#{warning_start}The task failed with exit code 126 and no stdout, but stderr contained: " \
                                                          "bash: /tmp/x/puppet_runonce.sh: Permission denied#{warning_middle}"))

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end
    end
  end

  # --------------------------------------------------------------------
  # 4. $primary_postgresql_host / $replica_postgresql_host gate
  #    peadm::add_database (lines ~138-150). The replica_postgresql_host
  #    call is nested *inside* the primary_postgresql_host branch, so it
  #    must never fire on its own.
  # --------------------------------------------------------------------
  describe 'add_database' do
    it 'calls add_database once for primary_postgresql_host when only that is set' do
      stub_full_flow!
      expect_plan('peadm::add_database').be_called_times(1).return do |params:, **_kwargs|
        expect(params['targets']).to eq('new_pg_primary')
        expect(params['primary_host']).to eq(new_primary_host)
        expect(params['is_migration']).to eq(true)
        Bolt::PlanResult.new({}, 'success')
      end

      params = base_params.merge('primary_postgresql_host' => 'new_pg_primary')
      expect(run_plan('peadm::migrate', params)).to be_ok
    end

    it 'calls add_database twice, primary then replica, when both are set' do
      stub_full_flow!
      call_targets = []
      expect_plan('peadm::add_database').be_called_times(2).return do |params:, **_kwargs|
        call_targets << params['targets']
        expect(params['primary_host']).to eq(new_primary_host)
        expect(params['is_migration']).to eq(true)
        Bolt::PlanResult.new({}, 'success')
      end

      params = base_params.merge(
        'primary_postgresql_host' => 'new_pg_primary',
        'replica_postgresql_host' => 'new_pg_replica',
      )
      expect(run_plan('peadm::migrate', params)).to be_ok
      expect(call_targets).to eq(['new_pg_primary', 'new_pg_replica'])
    end

    # This is the mutation-critical case: if the nested
    # `if $replica_postgresql_host { ... }` were flattened into a sibling
    # `if`, this call would incorrectly trigger add_database even though
    # primary_postgresql_host was never set.
    it 'never calls add_database when only replica_postgresql_host is set without primary_postgresql_host' do
      stub_full_flow!
      expect_plan('peadm::add_database').not_be_called

      params = base_params.merge('replica_postgresql_host' => 'new_pg_replica')
      expect(run_plan('peadm::migrate', params)).to be_ok
    end
  end

  # --------------------------------------------------------------------
  # 5. $replica_host gates peadm::add_replica (lines ~153-159), forwarding
  #    $replica_postgresql_host (possibly unset) alongside it.
  # --------------------------------------------------------------------
  describe 'add_replica' do
    it 'calls add_replica with the replica host and replica_postgresql_host forwarded when both are set' do
      stub_full_flow!
      expect_plan('peadm::add_replica').be_called_times(1).return do |params:, **_kwargs|
        expect(params['primary_host']).to eq(new_primary_host)
        expect(params['replica_host']).to eq('new_replica')
        expect(params['replica_postgresql_host']).to eq('new_pg_replica')
        Bolt::PlanResult.new({}, 'success')
      end

      params = base_params.merge('replica_host' => 'new_replica', 'replica_postgresql_host' => 'new_pg_replica')
      expect(run_plan('peadm::migrate', params)).to be_ok
    end

    it 'calls add_replica with replica_postgresql_host left unset when not provided' do
      stub_full_flow!
      expect_plan('peadm::add_replica').be_called_times(1).return do |params:, **_kwargs|
        expect(params['replica_host']).to eq('new_replica')
        expect(params['replica_postgresql_host']).to be_nil
        Bolt::PlanResult.new({}, 'success')
      end

      params = base_params.merge('replica_host' => 'new_replica')
      expect(run_plan('peadm::migrate', params)).to be_ok
    end

    it 'never calls add_replica when replica_host is not set' do
      stub_full_flow!
      expect_plan('peadm::add_replica').not_be_called

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end
  end

  # --------------------------------------------------------------------
  # 6. License handling. migrate.pp must hand peadm::install a license so
  #    the new primary isn't left unlicensed: an operator-supplied one wins,
  #    otherwise the old primary's is copied across, and a missing license
  #    is not an error.
  # --------------------------------------------------------------------
  describe 'license' do
    let(:install_error_msg) { 'No Python version 2 or 3 interpreter found.' }

    def expect_install_license(content:)
      expect_plan('peadm::install').be_called_times(1).return do |params:, **_kwargs|
        expect(params['license_key_content']).to eq(content)
        # migrate resolves the license itself and only ever hands install content
        expect(params).not_to have_key('license_key_file')
        Bolt::PlanResult.new({}, 'success')
      end
    end

    def expect_no_old_primary_license_read
      [license_path, suite_license_path].each do |path|
        expect_task('peadm::read_file').with_params('path' => path, '_catch_errors' => true).not_be_called
      end
    end

    def expect_license_message(source, prefix: '')
      expect_out_message.with_params("#{prefix}PE license for the new primary: #{source}")
    end

    # The no-license outcome is repeated once the migration has finished, so it
    # is not lost among the progress output of a long migration. BoltSpec cannot
    # assert message order, so only the message itself is checked.
    def expect_unlicensed_reminder
      expect_out_message.with_params('Warning: migration finished but no license key was installed on the new primary')
    end

    def stub_license_read_failure!
      [license_path, suite_license_path].each do |path|
        allow_task('peadm::read_file')
          .with_targets([old_primary_host])
          .with_params('path' => path, '_catch_errors' => true)
          .error_with({ 'msg' => install_error_msg, 'kind' => 'puppetlabs.tasks/task-error' })
      end
    end

    # Positive control for message_containing: without it, a change in how
    # BoltSpec compares messages could make every not_be_called below pass
    # vacuously.
    it 'has a leak matcher that flags messages containing the text and only those' do
      matcher = message_containing('SECRET')
      leaking = 'x SECRET y'
      harmless = 'x harmless y'
      # String#== defers to the matcher's own == for a to_str object, which is
      # the comparison BoltSpec makes between a message and a stub's params.
      expect(leaking == matcher).to be(true)
      expect(harmless == matcher).to be(false)
      # With several texts, a message matches only when it contains all of them.
      both = message_containing('A', 'B')
      with_both = 'x A y B'
      with_one = 'x A y'
      expect(with_both == both).to be(true)
      expect(with_one == both).to be(false)
    end

    it 'copies the license from the old primary when none is given' do
      stub_full_flow!
      stub_license_files!(license_key: 'OLD-PRIMARY-LICENSE')
      expect_install_license(content: 'OLD-PRIMARY-LICENSE')
      expect_license_message('/etc/puppetlabs/license.key on the old primary')

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'falls back to suite-license.lic when license.key is absent on the old primary' do
      stub_full_flow!
      stub_license_files!(suite_license: 'OLD-SUITE-LICENSE')
      expect_install_license(content: 'OLD-SUITE-LICENSE')
      expect_license_message('/etc/puppetlabs/suite-license.lic on the old primary')

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'carries on with no license when the old primary has none' do
      stub_full_flow!
      stub_license_files!
      expect_install_license(content: nil)
      expect_license_message('none found or readable, the new primary will be installed without a license key', prefix: 'Warning: ')
      expect_unlicensed_reminder

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'does not print the unlicensed reminder when a license was carried over' do
      stub_full_flow!
      stub_license_files!(license_key: 'OLD-PRIMARY-LICENSE')
      expect_install_license(content: 'OLD-PRIMARY-LICENSE')
      expect_out_message.with_params('Warning: migration finished but no license key was installed on the new primary').not_be_called

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'passes license_key_content through and does not read the old primary when given' do
      stub_full_flow!
      expect_no_old_primary_license_read
      expect_install_license(content: 'NEW-LICENSE')
      expect_license_message('operator-supplied')

      params = base_params.merge('license_key_content' => 'NEW-LICENSE')
      expect(run_plan('peadm::migrate', params)).to be_ok
    end

    it 'passes the contents of license_key_file to install and does not read the old primary' do
      stub_full_flow!
      expect_no_old_primary_license_read
      expect_install_license(content: "FILE-LICENSE\n")
      expect_license_message('operator-supplied')

      Tempfile.create('license.key') do |f|
        f.write("FILE-LICENSE\n")
        f.flush
        params = base_params.merge('license_key_file' => f.path)
        expect(run_plan('peadm::migrate', params)).to be_ok
      end
    end

    it 'fails before touching any host when both license_key_file and license_key_content are given' do
      allow_out_message
      expect_command('hostname').not_be_called

      params = base_params.merge('license_key_file' => '/path/to/license.key', 'license_key_content' => 'X')
      result = run_plan('peadm::migrate', params)

      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{either one or neither of license_key_file and license_key_content})
    end

    # An operator who supplies a license expects that license, not a silent
    # substitution of the old primary's, so an empty value is an error.
    it 'fails before touching any host when license_key_content is given but empty' do
      allow_out_message
      expect_command('hostname').not_be_called

      result = run_plan('peadm::migrate', base_params.merge('license_key_content' => ''))

      expect(result).not_to be_ok
      expect(result.value.msg).to eq('license_key_content was given but is empty or blank')
    end

    it 'fails before touching any host when license_key_content is only whitespace' do
      allow_out_message
      expect_command('hostname').not_be_called

      result = run_plan('peadm::migrate', base_params.merge('license_key_content' => " \n"))

      expect(result).not_to be_ok
      expect(result.value.msg).to eq('license_key_content was given but is empty or blank')
    end

    it 'fails before touching any host when license_key_file does not exist' do
      allow_out_message
      expect_command('hostname').not_be_called

      result = run_plan('peadm::migrate', base_params.merge('license_key_file' => '/nonexistent/license.key'))

      expect(result).not_to be_ok
      expect(result.value.msg).to match(%r{/nonexistent/license\.key})
    end

    it 'fails before touching any host when license_key_file is given but empty' do
      allow_out_message
      expect_command('hostname').not_be_called

      Tempfile.create('license.key') do |f|
        result = run_plan('peadm::migrate', base_params.merge('license_key_file' => f.path))

        expect(result).not_to be_ok
        expect(result.value.msg).to eq('license_key_file was given but is empty or blank')
      end
    end

    it 'fails before touching any host when license_key_file contains only whitespace' do
      allow_out_message
      expect_command('hostname').not_be_called

      Tempfile.create('license.key') do |f|
        f.write("  \n")
        f.flush
        result = run_plan('peadm::migrate', base_params.merge('license_key_file' => f.path))

        expect(result).not_to be_ok
        expect(result.value.msg).to eq('license_key_file was given but is empty or blank')
      end
    end

    it 'treats an empty license.key as missing and falls back to suite-license.lic' do
      stub_full_flow!
      stub_license_files!(license_key: '', suite_license: 'OLD-SUITE-LICENSE')
      expect_install_license(content: 'OLD-SUITE-LICENSE')

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'treats a whitespace-only license.key as missing and falls back to suite-license.lic' do
      stub_full_flow!
      stub_license_files!(license_key: " \n", suite_license: 'OLD-SUITE-LICENSE')
      expect_install_license(content: 'OLD-SUITE-LICENSE')

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'treats a whitespace-only suite-license.lic as missing' do
      stub_full_flow!
      stub_license_files!(license_key: '', suite_license: " \n")
      expect_install_license(content: nil)
      expect_license_message('none found or readable, the new primary will be installed without a license key', prefix: 'Warning: ')

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'passes no license when both old-primary license files are empty' do
      stub_full_flow!
      stub_license_files!(license_key: '', suite_license: '')
      expect_install_license(content: nil)

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    # peadm::read_file exits non-zero when the target has no python at all;
    # that must not abort a migration over an optional license, but the
    # operator must be told the read failed rather than that no license exists.
    it 'carries on with no license and reports the failure when reading the old primary license fails' do
      stub_full_flow!
      stub_license_read_failure!
      expect_install_license(content: nil)
      expect_out_message.with_params("Could not read #{license_path} on the old primary: #{install_error_msg}")
      expect_out_message.with_params("Could not read #{suite_license_path} on the old primary: #{install_error_msg}")
      expect_license_message('none found or readable, the new primary will be installed without a license key', prefix: 'Warning: ')
      expect_unlicensed_reminder

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    # A task failure on license.key must not stop the suite-license.lic fallback.
    it 'falls back to suite-license.lic when reading license.key fails' do
      stub_full_flow!
      allow_task('peadm::read_file')
        .with_targets([old_primary_host])
        .with_params('path' => license_path, '_catch_errors' => true)
        .error_with({ 'msg' => install_error_msg, 'kind' => 'puppetlabs.tasks/task-error' })
      allow_task('peadm::read_file')
        .with_targets([old_primary_host])
        .with_params('path' => suite_license_path, '_catch_errors' => true)
        .always_return({ 'content' => 'OLD-SUITE-LICENSE' })
      expect_install_license(content: 'OLD-SUITE-LICENSE')
      expect_out_message.with_params("Could not read #{license_path} on the old primary: #{install_error_msg}")
      expect_license_message('/etc/puppetlabs/suite-license.lic on the old primary')

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'never writes the license to plan output when copying it from the old primary' do
      stub_full_flow!
      stub_license_files!(license_key: 'OLD-PRIMARY-LICENSE')
      expect_install_license(content: 'OLD-PRIMARY-LICENSE')
      expect_out_message.with_params(message_containing('OLD-PRIMARY-LICENSE')).not_be_called

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    # A task that succeeds but returns something that is not license text must
    # be treated as "no license", not passed on to install.
    it 'treats a non-string content result from the old primary as no license' do
      stub_full_flow!
      stub_license_files!(license_key: 12_345, suite_license: 12_345)
      expect_install_license(content: nil)
      expect_license_message('none found or readable, the new primary will be installed without a license key', prefix: 'Warning: ')

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'fails before touching any host when license_key_file is a directory' do
      allow_out_message
      expect_command('hostname').not_be_called

      Dir.mktmpdir('license-dir') do |dir|
        result = run_plan('peadm::migrate', base_params.merge('license_key_file' => dir))

        expect(result).not_to be_ok
        expect(result.value.msg).to include(dir)
      end
    end

    # Guards peadm::log_plan_parameters for the file parameter too: it would only
    # log a path, but the license params are kept out of that hash on purpose.
    it 'never writes the license_key_file path to plan output' do
      stub_full_flow!
      expect_install_license(content: "FILE-LICENSE\n")

      Tempfile.create('license-marker-path.key') do |f|
        f.write("FILE-LICENSE\n")
        f.flush
        expect_out_message.with_params(message_containing(File.basename(f.path))).not_be_called

        expect(run_plan('peadm::migrate', base_params.merge('license_key_file' => f.path))).to be_ok
      end
    end

    # Guards peadm::log_plan_parameters, which prints values unmasked: adding
    # the license params to the hash migrate logs would show up here.
    it 'never writes an operator-supplied license to plan output' do
      stub_full_flow!
      expect_install_license(content: 'NEW-LICENSE')
      expect_out_message.with_params(message_containing('NEW-LICENSE')).not_be_called

      params = base_params.merge('license_key_content' => 'NEW-LICENSE')
      expect(run_plan('peadm::migrate', params)).to be_ok
    end
  end

  # --------------------------------------------------------------------
  # 7. Code Manager settings (PE-45912). The old PE Master node group is replaced
  #    by the new install's, so migrate must install the new primary with the
  #    old r10k remote, deploy key path, known hosts and git provider, and
  #    copy the deploy key file across, or `puppet code deploy` fails after
  #    the migration. Anything that stops it doing so stops the plan before
  #    the backup.
  # --------------------------------------------------------------------
  describe 'Code Manager settings' do
    let(:key_path) { '/etc/puppetlabs/puppetserver/ssh/id-control_repo.rsa' }
    let(:remote) { 'git@github.com:example/control-repo.git' }
    let(:known_hosts) { [{ 'name' => 'github.com', 'type' => 'ssh-ed25519', 'key' => 'AAAAC3Nza' }] }
    let(:prefix) { 'puppet_enterprise::profile::master::' }

    def expect_install_pe_conf_data(expected)
      expect_plan('peadm::install').be_called_times(1).return do |params:, **_kwargs|
        expect(params['pe_conf_data']).to eq(expected)
        # migrate always turns Code Manager on, with or without an r10k remote.
        expect(params['code_manager_auto_configure']).to eq(true)
        Bolt::PlanResult.new({}, 'success')
      end
    end

    def expect_nothing_changed
      expect_plan('peadm::backup').not_be_called
      expect_plan('peadm::install').not_be_called
    end

    # A stand-in for the key file Bolt downloads from the old primary, in a
    # temporary directory: upload_file needs a real local file, and the plan
    # deletes it afterwards.
    def with_downloaded_key(path = key_path)
      dir = Dir.mktmpdir('pe45912')
      local_key = File.join(dir, File.basename(path))
      File.write(local_key, 'not a real key')
      # Into the directory peadm::private_download_dir made private.
      allow_download(path).with_targets([old_primary_host]).with_destination(Bolt::Project.default_project.downloads + 'code-manager-key')
                          .return do |targets:, **_kwargs|
        Bolt::ResultSet.new(targets.map { |t| Bolt::Result.new(t, value: { 'path' => local_key }) })
      end
      yield local_key
    ensure
      FileUtils.remove_entry(dir)
    end

    it "installs the new primary with the old PE Master's r10k settings, without printing them" do
      stub_full_flow!
      remote = 'https://user:SECRET@git.example.com/control.git'
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_known_hosts' => known_hosts, 'r10k_git_provider' => 'shellgit')
      expect_out_message.with_params(message_containing('SECRET')).not_be_called
      expect_install_pe_conf_data(
        "#{prefix}r10k_remote" => remote,
        "#{prefix}r10k_known_hosts" => known_hosts,
        "#{prefix}r10k_git_provider" => 'shellgit',
      )

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it "takes r10k_known_hosts, and only that setting, from the old primary's pe.conf" do
      stub_full_flow!
      stub_pe_conf_read!({
        "#{prefix}r10k_remote" => 'https://stale.example.com/control.git',
        "#{prefix}r10k_git_provider" => 'shellgit',
        "#{prefix}r10k_known_hosts" => known_hosts,
      }.to_json)
      expect_install_pe_conf_data("#{prefix}r10k_known_hosts" => known_hosts)

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it "prefers PE Master's r10k_known_hosts to pe.conf's" do
      stub_full_flow!
      stub_pe_conf_read!({ "#{prefix}r10k_known_hosts" => [{ 'name' => 'old.example.com', 'type' => 'ssh-rsa', 'key' => 'OLD' }] }.to_json)
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_known_hosts' => known_hosts)
      expect_install_pe_conf_data("#{prefix}r10k_remote" => remote, "#{prefix}r10k_known_hosts" => known_hosts)

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'ignores empty settings' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => '', 'r10k_known_hosts' => [])
      expect_install_pe_conf_data({})

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    # The plan reads the old pe.conf before the backup, and get_peadm_config's
    # result is named $old_peadm_config: the password and version must reach
    # install and restore.
    it "still passes the old primary's console password and PE version to install and restore" do
      stub_full_flow!
      stub_pe_conf_read!({ 'console_admin_password' => 'OLD-PW' }.to_json)
      expect_plan('peadm::install').be_called_times(1).return do |params:, **_kwargs|
        expect(params['console_password']).to eq('OLD-PW')
        expect(params['version']).to eq(pe_version)
        Bolt::PlanResult.new({}, 'success')
      end
      expect_plan('peadm::restore').be_called_times(1).return do |params:, **_kwargs|
        expect(params['console_password']).to eq('OLD-PW')
        Bolt::PlanResult.new({}, 'success')
      end

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'adds no Code Manager settings, and warns about none, when the old primary had no remote' do
      stub_full_flow!
      expect_install_pe_conf_data({})
      expect_out_message.with_params(message_containing('not carried across')).not_be_called
      expect_download(key_path).not_be_called

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'copies the deploy key to the same path on the new primary, then deletes the local copy' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      expect_install_pe_conf_data("#{prefix}r10k_remote" => remote, "#{prefix}r10k_private_key" => key_path)

      with_downloaded_key do |local_key|
        expect_command('mkdir -p /etc/puppetlabs/puppetserver/ssh').with_targets([new_primary_host])
        expect_upload(local_key).with_destination(key_path).with_targets([new_primary_host])
        expect_command("chmod 0600 #{key_path}").with_targets([new_primary_host])

        expect(run_plan('peadm::migrate', base_params)).to be_ok
        expect(File.exist?(local_key)).to be(false)
      end
    end

    it 'stops before the backup when the deploy key cannot be downloaded' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      allow_download(key_path).error_with('msg' => 'No such file or directory', 'kind' => 'bolt/file-transfer-error')
      expect_command("chmod 0600 #{key_path}").not_be_called
      expect_nothing_changed

      result = run_plan('peadm::migrate', base_params)

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
      expect(result.value.msg).to eq(
        "Could not copy the Code Manager file #{key_path} from #{old_primary_host} to #{new_primary_host}. " \
        "Nothing has been backed up or installed yet, but the key or its directory may already be on #{new_primary_host}: " \
        'fix the cause, then run peadm::migrate again. Error: No such file or directory',
      )
    end

    it 'deletes the local copy and stops before the backup when the upload fails' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      expect_nothing_changed

      with_downloaded_key do |local_key|
        expect_upload(local_key).error_with('msg' => 'Permission denied', 'kind' => 'bolt/file-transfer-error')
        expect_command("chmod 0600 #{key_path}").not_be_called

        result = run_plan('peadm::migrate', base_params)

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
        expect(result.value.msg).to end_with('Error: Permission denied')
        expect(File.exist?(local_key)).to be(false)
      end
    end

    it 'deletes the local copy and stops before the backup when the key directory cannot be made' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      expect_nothing_changed

      with_downloaded_key do |local_key|
        expect_failing_command('mkdir -p /etc/puppetlabs/puppetserver/ssh',
                               "mkdir: cannot create directory '/etc/puppetlabs': Read-only file system\n")
        expect_upload(local_key).not_be_called
        expect_command("chmod 0600 #{key_path}").not_be_called

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
        expect(result.value.msg).to end_with(
          "Error: The command failed with exit code 1: mkdir: cannot create directory '/etc/puppetlabs': Read-only file system",
        )
        expect(File.exist?(local_key)).to be(false)
      end
    end

    # The local copy gets the key's own mode, at least 0600; the directory it is
    # in is made 0700 first, so a key with group or other read bits stays private.
    it "stops before the backup, downloading nothing, when the Bolt project's downloads directory cannot be made private" do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      expect_nothing_changed
      private_dir = Bolt::Project.default_project.downloads + 'code-manager-key'
      allow(FileUtils).to receive(:mkdir_p).and_call_original
      allow(FileUtils).to receive(:mkdir_p).with(private_dir, any_args).and_raise(Errno::EACCES, private_dir.to_s)
      expect_download(key_path).not_be_called

      result = run_plan('peadm::migrate', base_params)

      expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
      expect(result.value.msg).to include("could not make the Bolt project's downloads/code-manager-key directory private",
                                          'Permission denied', 'Nothing has been backed up or installed yet')
    end

    it "makes the Bolt project's downloads/code-manager-key directory private before it downloads the key" do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      private_dir = Bolt::Project.default_project.downloads + 'code-manager-key'
      FileUtils.mkdir_p(private_dir)
      File.chmod(0o755, private_dir)

      with_downloaded_key do |_local_key|
        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end
      expect(File.stat(private_dir).mode & 0o777).to eq(0o700)
    end

    # A message in another locale, or a name from a legacy passwd entry, may not
    # be valid UTF-8. Stripping it raises, which would replace the plan's own
    # failure message with an ArgumentError.
    it 'fails with its own message when the failed command printed text that is not valid UTF-8' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      expect_nothing_changed

      with_downloaded_key do |local_key|
        expect_upload(local_key).with_destination(key_path)
        expect_failing_command("chmod 0600 #{key_path}", "chmod: caf\xE9\n")

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
        expect(result.value.msg).to end_with('Error: The command failed with exit code 1: chmod: caf?')
      end
    end

    # net-scp's error message is binary (ASCII-8BIT) text, and scp quotes the
    # path in it. Puppet can't put that next to a UTF-8 path that has a
    # non-ASCII character, so the message is sanitized first.
    it 'fails with its own message when the upload fails with a binary error message for a path with a non-ASCII character' do
      stub_full_flow!
      path = "/etc/puppetlabs/puppetserver/ssh/cl\u00e9.rsa"
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => path)
      expect_nothing_changed

      with_downloaded_key(path) do |local_key|
        allow_upload(local_key).error_with('kind' => 'puppetlabs.tasks/upload-error',
                                           'msg' => "SCP did not finish successfully (1): scp: #{path}: Read-only file system".b)

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
        expect(result.value.msg).to include("Could not copy the Code Manager file #{path}", 'Read-only file system')
      end
    end

    it 'ends the message with the error when the failed command printed only blank output' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      expect_nothing_changed

      with_downloaded_key do |local_key|
        expect_upload(local_key).with_destination(key_path)
        expect_failing_command("chmod 0600 #{key_path}", "\n")

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
        expect(result.value.msg).to end_with('Error: The command failed with exit code 1')
      end
    end

    it 'deletes the local copy and stops before the backup when the key mode cannot be set' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      expect_nothing_changed

      with_downloaded_key do |local_key|
        expect_upload(local_key).with_destination(key_path)
        expect_failing_command("chmod 0600 #{key_path}", "chmod: changing permissions of '#{key_path}': Operation not permitted\n")

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
        expect(result.value.msg).to end_with(
          "Error: The command failed with exit code 1: chmod: changing permissions of '#{key_path}': Operation not permitted",
        )
        expect(File.exist?(local_key)).to be(false)
      end
    end

    # file::delete raises a plain Errno error, which catch_errors does not catch,
    # so the plan must not use it: a failed delete of the local copy has to give
    # the documented error, not a raw bolt/pal-error.
    it 'stops before the backup, naming the local copy, when it cannot be deleted after the key is copied' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      expect_nothing_changed

      with_downloaded_key do |local_key|
        allow(File).to receive(:delete).and_call_original
        allow(File).to receive(:delete).with(local_key).and_raise(Errno::EACCES, local_key)
        expect_command("chmod 0600 #{key_path}").with_targets([new_primary_host])

        result = run_plan('peadm::migrate', base_params)

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
        expect(result.value.msg).to eq(
          "The Code Manager file #{key_path} was copied from #{old_primary_host} to #{new_primary_host}, but its copy " \
          "#{local_key} on this machine could not be deleted: Permission denied - #{local_key}. Nothing has been backed up or " \
          'installed yet: delete the copy yourself, then run peadm::migrate again.',
        )
        expect(File.exist?(local_key)).to be(true)
      end
    end

    it 'reports both problems when the key cannot be copied and its local copy cannot be deleted' do
      stub_full_flow!
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => key_path)
      expect_nothing_changed

      with_downloaded_key do |local_key|
        allow(File).to receive(:delete).and_call_original
        allow(File).to receive(:delete).with(local_key).and_raise(Errno::EACCES, local_key)
        expect_upload(local_key).error_with('msg' => 'Permission denied', 'kind' => 'bolt/file-transfer-error')

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
        expect(result.value.msg).to include('Error: Permission denied')
        expect(result.value.msg).to end_with(
          "The copy #{local_key} on this machine could not be deleted either (Permission denied - #{local_key}): delete it yourself.",
        )
      end
    end

    # Escaped with stdlib::shell_escape. shellquote wraps a path that has both a '
    # and a ! in double quotes with a \!, which a shell reads as another path.
    it 'escapes a deploy key path that needs it in the commands, and uploads to the path as is' do
      stub_full_flow!
      odd_path = "/etc/puppetlabs/puppetserver/ssh dir/it's!.rsa"
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_private_key' => odd_path)
      expect_install_pe_conf_data("#{prefix}r10k_remote" => remote, "#{prefix}r10k_private_key" => odd_path)

      with_downloaded_key(odd_path) do |local_key|
        expect_command('mkdir -p /etc/puppetlabs/puppetserver/ssh\\ dir').with_targets([new_primary_host])
        expect_upload(local_key).with_destination(odd_path).with_targets([new_primary_host])
        expect_command("chmod 0600 /etc/puppetlabs/puppetserver/ssh\\ dir/it\\'s\\!.rsa").with_targets([new_primary_host])

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end
    end

    {
      'a relative deploy key path' => ['r10k_private_key', 'id-control_repo.rsa'],
      'a deploy key path ending in /' => ['r10k_private_key', '/etc/puppetlabs/puppetserver/ssh/'],
      "a deploy key path with a '..' segment" => ['r10k_private_key', '/etc/puppetlabs/puppetserver/ssh/../key.rsa'],
      # These would change how the messages that print the path look.
      'a deploy key path with a tab' => ['r10k_private_key', "/etc/puppetlabs/puppetserver/ssh/id\trsa"],
      'a deploy key path with an escape sequence' => ['r10k_private_key', "/etc/\e[2Kpuppetlabs/id_rsa"],
      'a deploy key path with a right-to-left override' => ['r10k_private_key', "/etc/puppetlabs/puppetserver/ssh/id\u202Ersa"],
      'known hosts given as lines of text' => ['r10k_known_hosts', ['github.com ssh-ed25519 AAAAC3Nza']],
      'a known host without a key' => ['r10k_known_hosts', [{ 'name' => 'github.com', 'type' => 'ssh-ed25519' }]],
      'a known host without a type' => ['r10k_known_hosts', [{ 'name' => 'github.com', 'key' => 'AAAAC3Nza' }]],
      'a known host without a name' => ['r10k_known_hosts', [{ 'type' => 'ssh-ed25519', 'key' => 'AAAAC3Nza' }]],
      'a known host with an empty key' => ['r10k_known_hosts', [{ 'name' => 'github.com', 'type' => 'ssh-ed25519', 'key' => '' }]],
      'a known host whose key is not text' => ['r10k_known_hosts', [{ 'name' => 'github.com', 'type' => 'ssh-ed25519', 'key' => 7 }]],
      'one good and one malformed known host' => ['r10k_known_hosts', [
        { 'name' => 'github.com', 'type' => 'ssh-ed25519', 'key' => 'AAAAC3Nza' }, { 'name' => 'gitlab.com' }
      ]],
    }.each do |description, (setting, value)|
      it "stops before the backup for #{description}" do
        stub_full_flow!
        stub_code_manager_config!('r10k_remote' => remote, setting => value)
        expect_nothing_changed

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/invalid-code-manager-settings')
        expect(result.value.msg).to include("#{prefix}#{setting} in the PE Master node group")
      end
    end

    it 'stops before the backup, naming but not printing them, when settings have the wrong type' do
      stub_full_flow!
      stub_pe_conf_read!({ "#{prefix}r10k_known_hosts" => 'SECRET.example.com ssh-rsa AAAA' }.to_json)
      stub_code_manager_config!(
        'r10k_remote' => remote,
        'r10k_private_key' => '/etc/puppetlabs/../SECRET.rsa',
        'r10k_git_provider' => 'SECRET',
      )
      expect_download(key_path).not_be_called
      expect_nothing_changed

      result = run_plan('peadm::migrate', base_params)

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/invalid-code-manager-settings')
      expect(result.value.msg).to eq(
        "These Code Manager settings on #{old_primary_host} have values of the wrong type: " \
        "#{prefix}r10k_private_key in the PE Master node group (expected an absolute file path with no '..' segment or control character, that does not end in '/'), " \
        "#{prefix}r10k_known_hosts in /etc/puppetlabs/enterprise/conf.d/pe.conf (expected an array of hashes, each with a name, type and key, all non-empty text), " \
        "#{prefix}r10k_git_provider in the PE Master node group (expected 'rugged' or 'shellgit'). " \
        "Nothing has been changed: fix them on #{old_primary_host}, then run peadm::migrate again.",
      )
    end

    it 'accepts r10k_known_hosts entries with attributes peadm itself does not use' do
      stub_full_flow!
      hosts = [{ 'name' => 'github.com', 'type' => 'ssh-ed25519', 'key' => 'AAAAC3Nza', 'target' => '/root/.ssh/known_hosts' }]
      stub_code_manager_config!('r10k_remote' => remote, 'r10k_known_hosts' => hosts)
      expect_install_pe_conf_data("#{prefix}r10k_remote" => remote, "#{prefix}r10k_known_hosts" => hosts)

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'stops before the backup when the task returns output in an unexpected form' do
      stub_full_flow!
      allow_task('peadm::get_code_manager_config')
        .with_targets([old_primary_host])
        .always_return({ '_sensitive' => { 'settings' => { 'r10k_unknown' => 'x' } }, 'not_carried' => [] })
      expect_nothing_changed

      result = run_plan('peadm::migrate', base_params)

      expect(result.value.kind).to eq('peadm/code-manager-settings-unreadable')
      expect(result.value.msg).to end_with('Error: peadm::get_code_manager_config returned output in an unexpected form')
    end

    it 'names, without printing, settings it does not carry across, now and when the migration finishes' do
      stub_full_flow!
      not_carried = ["#{prefix}r10k_proxy", 'puppet_enterprise::master::code_manager::sources']
      stub_code_manager_config!({ 'r10k_remote' => remote }, not_carried)
      expect_install_pe_conf_data("#{prefix}r10k_remote" => remote)
      not_carried.each do |setting|
        expect_out_message.with_params(
          "Warning: #{setting} is set on the old primary but is not carried across. " \
          'Set it on the new primary after the migration.',
        )
      end
      expect_out_message.with_params(
        'Warning: migration finished, but these Code Manager settings on the old primary were not carried across, or not in full: ' \
        "#{not_carried.join(', ')}. Set them on the new primary.",
      )

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    # The task finds the PE Master node group by where it is, so it says when it
    # read a group that is not named PE Master, or had to choose between several.
    # Bolt shows a task's stderr only with --stream, so the plan prints it.
    describe 'what the task says about the node group it read' do
      let(:renamed_note) { "The Code Manager settings are read from the node group 'Primary Servers' (master), not from a node group named 'PE Master'." }
      let(:chosen_note) { "Using 'PE Master' (named) as the PE Master node group; not used: 'Backup Master' (other)." }

      [1, 2].each do |count|
        it "prints #{count} note#{'s' if count > 1} when the task says #{count}, now and when the migration finishes" do
          stub_full_flow!
          notes = [renamed_note, chosen_note].first(count)
          stub_code_manager_config!({ 'r10k_remote' => remote }, [], notes)
          expect_install_pe_conf_data("#{prefix}r10k_remote" => remote)
          notes.each { |note| expect_out_message.with_params("Warning: #{note}") }
          expect_out_message.with_params("Warning: migration finished. About the old primary's Code Manager settings: #{notes.join(' ')}")

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end
      end

      # The note says which group was read. It matters most when a value in
      # that group is wrong, so it comes before the settings are checked.
      it 'prints the notes before it stops for settings of the wrong type, which name the PE Master node group' do
        stub_full_flow!
        stub_code_manager_config!({ 'r10k_remote' => remote, 'r10k_git_provider' => 'bogus' }, [], [renamed_note])
        expect_nothing_changed
        expect_out_message.with_params("Warning: #{renamed_note}")

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/invalid-code-manager-settings')
      end

      it 'prints nothing about the node group when the task has nothing to say' do
        stub_full_flow!
        stub_code_manager_config!({ 'r10k_remote' => remote })
        expect_install_pe_conf_data("#{prefix}r10k_remote" => remote)
        expect_out_message.with_params(message_containing('PE Master node group')).not_be_called

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      # Only a list of non-empty text is printed. warnings is outside _sensitive, so
      # anything else is dropped whole rather than printed, with its contents.
      [
        ['text instead of a list', 'not a list'],
        ['an empty list', []],
        ['a list with an empty string', ['a note', '']],
        ['a list with a Hash that holds a credential', ['a note', { 'r10k_remote' => 'https://user:SECRET@git.example.com/x.git' }]],
      ].each do |what, warnings|
        it "prints nothing when warnings is #{what}, and carries on" do
          stub_full_flow!
          stub_code_manager_config!({ 'r10k_remote' => remote }, [], warnings)
          expect_install_pe_conf_data("#{prefix}r10k_remote" => remote)
          ['PE Master node group', 'a note', 'SECRET'].each do |text|
            expect_out_message.with_params(message_containing(text)).not_be_called
          end

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end
      end
    end

    it 'stops before the backup, keeping the task error kind, when the old Code Manager settings cannot be read' do
      stub_full_flow!
      allow_task('peadm::get_code_manager_config')
        .error_with('msg' => 'Classifier returned HTTP 503', 'kind' => 'peadm/classifier-request-failed')
      expect_nothing_changed

      result = run_plan('peadm::migrate', base_params)

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/code-manager-settings-unreadable')
      expect(result.value.details).to include('task_error_kind' => 'peadm/classifier-request-failed')
      expect(result.value.msg).to eq(
        "Could not read or check the Code Manager settings on #{old_primary_host}. " \
        'Nothing has been changed: fix the cause, then run peadm::migrate again. ' \
        'Error: Classifier returned HTTP 503',
      )
    end

    # CI passes each host as a one-element list, which SingleTargetSpec allows.
    it 'names the old primary by certname when the hosts are given as lists' do
      stub_full_flow!
      allow_task('peadm::get_code_manager_config')
        .error_with('msg' => 'Classifier returned HTTP 503', 'kind' => 'peadm/classifier-request-failed')

      result = run_plan('peadm::migrate', 'old_primary_host' => [old_primary_host], 'new_primary_host' => [new_primary_host])

      expect(result.value.msg).to start_with(
        "Could not read or check the Code Manager settings on #{old_primary_host}. ",
      )
    end

    # PE-49231 multi-repo: settings set outside the PE Master node group, such
    # as node-specific Hiera in the control repo (PE-45758), are read from the
    # old primary's last catalog.
    describe "from the old primary's catalog" do
      let(:cm) { 'puppet_enterprise::master::code_manager' }
      let(:cmg) { 'puppet_enterprise::master::code_management' }
      let(:sources) do
        {
          'control' => { 'remote' => 'git@git.example.com:control-repo.git', 'prefix' => false },
          'keys' => { 'remote' => 'git@git.example.com:keys.git', 'prefix' => true },
        }
      end
      let(:carried_message) do
        "These Code Manager settings are carried from the old primary's last Puppet catalog (#{CACHED_CATALOG}), which has them wherever " \
          "they are set, such as in Hiera data in the control repo, in pe.conf, or in the PE Master node group's configuration data: %s. " \
          'The new primary gets them in its pe.conf, where Hiera data in the control repo and node group configuration data override them.'
      end

      it 'asks the task to read the catalog' do
        stub_full_flow!
        expect_task('peadm::get_code_manager_config').with_targets([old_primary_host]).with_params('catalog' => true, '_catch_errors' => true)
                                                     .always_return('_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} },
                                                                    'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG,
                                                                    **NO_CATALOG_FINDINGS)

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'installs the new primary with them and the PE Master group settings, without printing their values' do
        stub_full_flow!
        stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: { "#{cm}::sources" => sources, "#{cm}::deploy_pool_size" => 3 })
        expect_out_message.with_params(message_containing('git.example.com')).not_be_called
        expect_install_pe_conf_data(
          "#{cm}::sources" => sources,
          "#{cm}::deploy_pool_size" => 3,
          "#{prefix}r10k_remote" => remote,
        )

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      # pe.conf is the lowest Hiera layer: the catalog's value differs from it
      # only when Hiera data overrides it.
      it "takes r10k_known_hosts from the catalog over the old primary's pe.conf" do
        stub_full_flow!
        stub_pe_conf_read!({ "#{prefix}r10k_known_hosts" => [{ 'name' => 'old.example.com', 'type' => 'ssh-rsa', 'key' => 'OLD' }] }.to_json)
        stub_code_manager_catalog!({}, catalog_settings: { "#{prefix}r10k_known_hosts" => known_hosts })
        expect_install_pe_conf_data("#{prefix}r10k_known_hosts" => known_hosts)

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it "stops before the backup when the catalog's r10k_known_hosts is malformed, naming where it came from" do
        stub_full_flow!
        stub_code_manager_catalog!({}, catalog_settings: { "#{prefix}r10k_known_hosts" => [{ 'name' => 'github.com', 'type' => 'ssh-ed25519' }] })
        expect_nothing_changed

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/invalid-code-manager-settings')
        expect(result.value.msg).to include("#{prefix}r10k_known_hosts in the old primary's catalog (expected an array of hashes")
      end

      it 'names the settings it carries from the catalog, before the backup and when the migration finishes' do
        stub_full_flow!
        stub_code_manager_catalog!({}, catalog_settings: {
                                     "#{cm}::sources" => sources,
                                     "#{cmg}::git_private_key" => key_path,
                                     "#{prefix}r10k_known_hosts" => known_hosts,
                                   })
        names = "#{cm}::sources, #{cmg}::git_private_key, #{prefix}r10k_known_hosts"
        expect_out_message.with_params(carried_message % names)
        expect_out_message.with_params(
          "Migration finished. These Code Manager settings were carried from the old primary's catalog, and are in the new primary's pe.conf: #{names}.",
        )
        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      # With no cached catalog that it can use (the agent's
      # cache cleared, say), the task notes why and returns the PE Master
      # group's settings only, with catalog undef. The migration carries on
      # with them, copies the group's deploy key, and says what is left out.
      it "carries the PE Master group's settings and deploy key, and says what is left out, when there is no catalog to read" do
        stub_full_flow!
        note = "The catalog that this node's agent cached, /opt/puppetlabs/puppet/cache/client_data/catalog/old_primary.json, does not exist, so " \
               'the Code Manager settings that it used were not read.'
        allow_task('peadm::get_code_manager_config').with_targets([old_primary_host]).always_return(
          '_sensitive' => Puppet::Pops::Types::PSensitiveType::Sensitive.new('settings' => { 'r10k_remote' => remote, 'r10k_private_key' => key_path },
                                                                             'catalog_settings' => {}, 'key_files' => {}),
          'not_carried' => [], 'secrets' => [], 'catalog' => nil, 'warnings' => [note], **NO_CATALOG_FINDINGS
        )
        expect_install_pe_conf_data("#{prefix}r10k_remote" => remote, "#{prefix}r10k_private_key" => key_path)
        left_out = 'without the old primary\'s catalog, only the r10k_remote, r10k_private_key, r10k_known_hosts and r10k_git_provider of its ' \
                   'PE Master node group are carried (r10k_known_hosts from its pe.conf, if the group does not set it), and only the ' \
                   'r10k_private_key file, if one is set, is copied. Other Code Manager settings are not carried. Those set outside the group, ' \
                   'such as in Hiera data in the control repo, are neither carried nor named, and the files they name are not copied: set them ' \
                   'on the new primary after the migration (to have them carried, run Puppet on old_primary before you run peadm::migrate).'
        expect_out_message.with_params("Warning: #{note}")
        expect_out_message.with_params("Warning: #{left_out}")
        expect_out_message.with_params("Warning: migration finished, but #{left_out}")
        expect_out_message.with_params("Warning: migration finished. About the old primary's Code Manager settings: #{note}")
        expect_out_message.with_params(message_containing('carried from the old primary')).not_be_called

        with_downloaded_key do |local_key|
          expect_upload(local_key).with_destination(key_path).with_targets([new_primary_host])

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end
      end

      it 'says nothing about a missing catalog when there is one' do
        stub_full_flow!
        stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: {})
        expect_out_message.with_params(message_containing("without the old primary's catalog")).not_be_called

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'says nothing about the catalog when nothing is carried from it' do
        stub_full_flow!
        stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: {})
        expect_install_pe_conf_data("#{prefix}r10k_remote" => remote)
        expect_out_message.with_params(message_containing('catalog')).not_be_called

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'copies every key file the settings name to the same path on the new primary, once each' do
        stub_full_flow!
        other_key = '/etc/puppetlabs/puppetserver/ssh/keys-repo.rsa'
        stub_code_manager_catalog!(
          { 'r10k_remote' => remote, 'r10k_private_key' => key_path },
          catalog_settings: { "#{cmg}::git_repositories" => [{ 'remote' => 'r', 'private-key' => other_key }] },
          key_files: { "#{cmg}::git_repositories" => [other_key, key_path] },
        )

        with_downloaded_key do |local_key|
          with_downloaded_key(other_key) do |other_local_key|
            expect_command('mkdir -p /etc/puppetlabs/puppetserver/ssh').with_targets([new_primary_host]).be_called_times(2)
            expect_upload(local_key).with_destination(key_path).with_targets([new_primary_host]).be_called_times(1)
            expect_upload(other_local_key).with_destination(other_key).with_targets([new_primary_host]).be_called_times(1)
            expect_command("chmod 0600 #{key_path}").with_targets([new_primary_host]).be_called_times(1)
            expect_command("chmod 0600 #{other_key}").with_targets([new_primary_host]).be_called_times(1)

            expect(run_plan('peadm::migrate', base_params)).to be_ok
            expect(File.exist?(local_key)).to be(false)
            expect(File.exist?(other_local_key)).to be(false)
          end
        end
      end

      it 'stops before the backup, naming the keys already copied, when a later key cannot be copied' do
        stub_full_flow!
        other_key = '/srv/keys/b.rsa'
        third_key = '/srv/keys/c.rsa'
        stub_code_manager_catalog!({ 'r10k_private_key' => key_path }, catalog_settings: {},
                                                                       key_files: { "#{cmg}::git_repositories" => [other_key, third_key] })
        expect_nothing_changed
        expect_download(third_key).not_be_called

        with_downloaded_key do
          with_downloaded_key(other_key) do |other_local_key|
            expect_failing_command('mkdir -p /srv/keys', 'mkdir: cannot create directory: Read-only file system')

            result = run_plan('peadm::migrate', base_params)

            expect(result.value.kind).to eq('peadm/deploy-key-copy-failed')
            expect(result.value.msg).to start_with("Could not copy the Code Manager file #{other_key} from")
            expect(result.value.msg).to end_with("These Code Manager files were copied to #{new_primary_host} before it: #{key_path}.")
            # Its local copy is deleted, as for a single key.
            expect(File.exist?(other_local_key)).to be(false)
          end
        end
      end

      it 'stops before the backup, naming but not printing it, when a key file the catalog names is not an absolute path' do
        stub_full_flow!
        stub_code_manager_catalog!({}, catalog_settings: {},
                                       key_files: { "#{cmg}::git_repositories" => ['/etc/puppetlabs/puppetserver/ssh/a.rsa', 'SECRET.rsa'] })
        expect_download('SECRET.rsa').not_be_called
        expect_nothing_changed

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/invalid-code-manager-settings')
        expect(result.value.msg).to eq(
          "These Code Manager settings on #{old_primary_host} have values of the wrong type: " \
          "#{cmg}::git_repositories in the old primary's catalog (expected files named by absolute paths with no '..' segment " \
          "or control character, that do not end in '/'). " \
          "Nothing has been changed: fix them on #{old_primary_host}, then run peadm::migrate again. A setting from the catalog is fixed " \
          "where it is set (Hiera data in the control repo, pe.conf, or the PE Master node group's configuration data), and then Puppet " \
          "must run on #{old_primary_host} so that its cached catalog has the change.",
        )
      end

      it 'stops before the backup, naming the setting, when a key path from the catalog is not text' do
        stub_full_flow!
        stub_code_manager_catalog!({}, catalog_settings: {}, key_files: { "#{cmg}::git_repositories" => [7] })
        expect_nothing_changed

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/invalid-code-manager-settings')
        expect(result.value.msg).to include("#{cmg}::git_repositories in the old primary's catalog")
      end

      # Only when git_private_key is set does PE give pe-puppet the files under
      # /etc/puppetlabs/puppetserver/ssh and that key, and pe-puppet exists only
      # once PE is installed.
      it 'gives every key it copied to pe-puppet after the install' do
        stub_full_flow!
        other_key = "/srv/git keys/it's.rsa"
        stub_code_manager_catalog!({ 'r10k_private_key' => key_path }, catalog_settings: {},
                                                                       key_files: { "#{cmg}::git_repositories" => [other_key] })
        installed = false
        expect_plan('peadm::install').be_called_times(1).return do |**_kwargs|
          installed = true
          Bolt::PlanResult.new({}, 'success')
        end
        expect_command("chown -h pe-puppet:pe-puppet #{key_path} /srv/git\\ keys/it\\'s.rsa").with_targets([new_primary_host]).be_called_times(1)
                                                                                             .return do |targets:, **_kwargs|
          expect(installed).to be(true)
          Bolt::ResultSet.new(targets.map { |t| Bolt::Result.for_command(t, { 'stdout' => '', 'stderr' => '', 'exit_code' => 0 }, 'command', 'chown', []) })
        end

        with_downloaded_key do
          with_downloaded_key(other_key) do
            expect(run_plan('peadm::migrate', base_params)).to be_ok
          end
        end
      end

      it 'warns, naming the keys, and carries on when it cannot give them to pe-puppet, and says so again at the end' do
        stub_full_flow!
        stub_code_manager_catalog!({ 'r10k_private_key' => key_path }, catalog_settings: {})
        expect_failing_command("chown -h pe-puppet:pe-puppet #{key_path}", 'chown: invalid user')
        warning = "could not give the Code Manager files on #{new_primary_host} to the pe-puppet user, which Code Manager runs as: " \
                  "#{key_path}. Run 'chown pe-puppet:pe-puppet' on them yourself. Error: The command failed with exit code 1: chown: invalid user"
        expect_out_message.with_params("Warning: #{warning}")
        expect_out_message.with_params("Warning: migration finished, but it #{warning}")

        with_downloaded_key do
          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end
      end

      # add_replica copies the files that the new primary's settings name
      # (PE-48752), so the warning names only those that a setting that holds
      # a secret names: it is not carried, so the new primary may not name them.
      it 'says which files add_replica may not copy to the replica, before it runs and when the migration finishes' do
        stub_full_flow!
        other_key = '/srv/keys/b.rsa'
        stub_code_manager_catalog!({ 'r10k_private_key' => key_path }, catalog_settings: {}, secrets: ["#{cmg}::git_repositories"],
                                                                       key_files: { "#{cmg}::git_repositories" => [other_key, key_path] })
        warning = "add_replica copies to new_replica only the Code Manager files that settings on #{new_primary_host} name, and these were copied " \
                  "to #{new_primary_host} for settings that migrate does not carry, or carries without some of their entries: " \
                  "#{other_key}. Once you set those on #{new_primary_host}, copy any of these files that new_replica does not have from #{new_primary_host} to the same " \
                  'paths on new_replica, owned by pe-puppet with mode 0600, before you promote it.'
        expect_out_message.with_params("Warning: #{warning}")
        expect_out_message.with_params("Warning: migration finished, but #{warning}")

        with_downloaded_key do
          with_downloaded_key(other_key) do
            expect(run_plan('peadm::migrate', base_params.merge('replica_host' => 'new_replica'))).to be_ok
          end
        end
      end

      it 'has said which files add_replica may not copy when add_replica fails' do
        stub_full_flow!
        other_key = '/srv/keys/b.rsa'
        stub_code_manager_catalog!({ 'r10k_private_key' => key_path }, catalog_settings: {}, secret_entries: { "#{cmg}::git_repositories" => ['[1]'] },
                                                                       key_files: { "#{cmg}::git_repositories" => [other_key] })
        expect_plan('peadm::add_replica').error_with('msg' => 'provision failed', 'kind' => 'peadm/test')
        expect_out_message.with_params(message_containing("these were copied to #{new_primary_host} for settings", other_key)).be_called_times(1)

        with_downloaded_key do
          with_downloaded_key(other_key) do
            expect(run_plan('peadm::migrate', base_params.merge('replica_host' => 'new_replica'))).not_to be_ok
          end
        end
      end

      it 'says nothing about files add_replica may not copy when carried settings name every file' do
        stub_full_flow!
        other_key = '/srv/keys/b.rsa'
        stub_code_manager_catalog!({ 'r10k_private_key' => key_path }, catalog_settings: { "#{cmg}::git_repositories" => [] },
                                                                       key_files: { "#{cmg}::git_repositories" => [other_key] })
        expect_plan('peadm::add_replica').be_called_times(1)
        expect_out_message.with_params(message_containing('add_replica copies to')).not_be_called

        with_downloaded_key do
          with_downloaded_key(other_key) do
            expect(run_plan('peadm::migrate', base_params.merge('replica_host' => 'new_replica'))).to be_ok
          end
        end
      end

      # git_private_key is carried (and so on the new primary's pe.conf), so add_replica
      # copies the file it names, though a secret git_repositories entry names it too.
      it 'says nothing about a file that a carried setting names as well as a setting that holds a secret' do
        stub_full_flow!
        shared_key = '/srv/keys/shared.rsa'
        stub_code_manager_catalog!({ 'r10k_private_key' => key_path }, catalog_settings: { "#{cmg}::git_private_key" => shared_key },
                                                                       secrets: ["#{cmg}::git_repositories"],
                                                                       key_files: { "#{cmg}::git_private_key" => [shared_key], "#{cmg}::git_repositories" => [shared_key] })
        expect_out_message.with_params(message_containing('add_replica copies to')).not_be_called

        with_downloaded_key do
          with_downloaded_key(shared_key) do
            expect(run_plan('peadm::migrate', base_params.merge('replica_host' => 'new_replica'))).to be_ok
          end
        end
      end

      it 'names a file once when two settings that hold a secret name it' do
        stub_full_flow!
        shared_key = '/srv/keys/shared.rsa'
        stub_code_manager_catalog!({ 'r10k_private_key' => key_path }, catalog_settings: {},
                                                                       secrets: ["#{cmg}::git_repositories", "#{cmg}::git_oauth_token"],
                                                                       key_files: { "#{cmg}::git_repositories" => [shared_key], "#{cmg}::git_oauth_token" => [shared_key] })
        expect_out_message.with_params(message_containing("or carries without some of their entries: #{shared_key}. Once you set")).be_called_times(2)

        with_downloaded_key do
          with_downloaded_key(shared_key) do
            expect(run_plan('peadm::migrate', base_params.merge('replica_host' => 'new_replica'))).to be_ok
          end
        end
      end

      it 'says nothing about files add_replica may not copy without a replica' do
        stub_full_flow!
        other_key = '/srv/keys/b.rsa'
        stub_code_manager_catalog!({ 'r10k_private_key' => key_path }, catalog_settings: {}, secrets: ["#{cmg}::git_repositories"],
                                                                       key_files: { "#{cmg}::git_repositories" => [other_key] })
        expect_out_message.with_params(message_containing('add_replica copies to')).not_be_called

        with_downloaded_key do
          with_downloaded_key(other_key) do
            expect(run_plan('peadm::migrate', base_params)).to be_ok
          end
        end
      end

      it 'runs no chown when it copied no file' do
        stub_full_flow!
        stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: { "#{cm}::sources" => sources })
        expect_command('chown -h pe-puppet:pe-puppet ').not_be_called

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it "uses the PE Master group's r10k_known_hosts over the catalog's, and checks only that one" do
        stub_full_flow!
        stub_code_manager_catalog!({ 'r10k_known_hosts' => known_hosts },
                                   catalog_settings: { "#{prefix}r10k_known_hosts" => [{ 'name' => 'github.com', 'type' => 'ssh-ed25519' }] })
        expect_install_pe_conf_data("#{prefix}r10k_known_hosts" => known_hosts)

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'warns about settings that hold a secret, now and when the migration finishes, with the ones not carried, once each' do
        stub_full_flow!
        secrets = ["#{cmg}::forge_authorization_token", "#{cm}::forge_settings"]
        stub_code_manager_catalog!({ 'r10k_remote' => remote }, ["#{prefix}code_manager_certname", secrets.last], catalog_settings: {}, secrets: secrets)
        secrets.each do |setting|
          expect_out_message.with_params(
            "Warning: #{setting} is set on the old primary but holds a secret, so it is not carried across. " \
            'Set it on the new primary after the migration.',
          )
        end
        expect_out_message.with_params(
          'Warning: migration finished, but these Code Manager settings on the old primary were not carried across, or not in full: ' \
          "#{prefix}code_manager_certname, #{secrets.last}, #{secrets.first}. Set them on the new primary.",
        )

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      # The task names the whole setting when every entry holds a secret, or
      # the catalog marks it Sensitive.
      it 'says what is lost when the whole of sources or git_repositories holds a secret' do
        stub_full_flow!
        stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: {}, secrets: ["#{cm}::sources", "#{cmg}::git_repositories"])
        expect_out_message.with_params(
          "Warning: #{cm}::sources is set on the old primary but holds a secret, so none of the repositories it lists is " \
          'carried across. Until it is set, Code Manager on the new primary deploys only the repository in r10k_remote, ' \
          'if one is set. Set it on the new primary after the migration.',
        )
        expect_out_message.with_params(
          "Warning: #{cmg}::git_repositories is set on the old primary but holds a secret, so the Git settings of none of the " \
          'repositories it lists are carried across, and Code Manager on the new primary uses the global Git settings for them. ' \
          'Set it on the new primary after the migration.',
        )

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'warns about the entries left out of a setting carried without them, now and when the migration finishes' do
        stub_full_flow!
        stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: { "#{cm}::sources" => sources, "#{cmg}::git_repositories" => [{}] },
                                   secret_entries: { "#{cm}::sources" => ['private', 'vendor'], "#{cmg}::git_repositories" => ['[1]'] })
        expect_install_pe_conf_data("#{prefix}r10k_remote" => remote, "#{cm}::sources" => sources, "#{cmg}::git_repositories" => [{}])
        expect_out_message.with_params(
          "Warning: #{cm}::sources is carried across without these entries, which hold a secret: private, vendor. " \
          'Until you add them, by setting the whole setting on the new primary after the migration, Code Manager there does not deploy them.',
        )
        expect_out_message.with_params(
          "Warning: #{cmg}::git_repositories is carried across without these entries, which hold a secret: [1] (positions count from 0). " \
          'Until you add them, by setting the whole setting on the new primary after the migration, Code Manager there uses the global ' \
          'Git settings for those repositories.',
        )
        expect_out_message.with_params(
          'Warning: migration finished, but these Code Manager settings on the old primary were not carried across, or not in full: ' \
          "#{cm}::sources (entries private, vendor; set the whole setting), " \
          "#{cmg}::git_repositories (entries [1], positions count from 0; set the whole setting). Set them on the new primary.",
        )

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      it 'says that positions count from 0 when some of the labels are positions' do
        stub_full_flow!
        stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: { "#{cm}::sources" => sources },
                                   secret_entries: { "#{cm}::sources" => ['vendor', '[2]'] })
        expect_out_message.with_params(message_containing('which hold a secret: vendor, [2] (positions count from 0). '))

        expect(run_plan('peadm::migrate', base_params)).to be_ok
      end

      describe 'the SSH host keys file' do
        let(:file) { '/opt/puppetlabs/server/data/puppetserver/.ssh/known_hosts' }
        let(:entries) do
          [
            # PE wrote this one from r10k_known_hosts (name github.com, with an alias).
            { 'hosts' => ['github.com', '140.82.112.3'], 'type' => 'ssh-ed25519' },
            # Added by hand: another host, and github.com with another key type.
            { 'hosts' => ['gitlab.example.com'], 'type' => 'ssh-rsa' },
            { 'hosts' => ['github.com'], 'type' => 'ssh-rsa' },
          ]
        end
        # The r10k_known_hosts that PE wrote the first entry from.
        let(:listed) { [known_hosts.first.merge('host_aliases' => ['140.82.112.3'])] }

        it 'warns about the entries that r10k_known_hosts does not list, now and when the migration finishes' do
          stub_full_flow!
          stub_code_manager_catalog!({ 'r10k_remote' => remote, 'r10k_known_hosts' => listed }, catalog_settings: {},
                                     known_hosts_file: { 'entries' => entries, 'hashed' => 2 })
          warning = "#{file} on old_primary has SSH host keys that r10k_known_hosts does not list: gitlab.example.com (ssh-rsa), " \
                    'github.com (ssh-rsa); and 2 entries whose host names are hashed, which cannot be checked against r10k_known_hosts. ' \
                    'The migration does not carry that file: add those hosts to r10k_known_hosts, or copy the file to the same path on ' \
                    'the new primary (only copying it carries the hashed entries), before Code Manager deploys there.'
          expect_out_message.with_params("Warning: #{warning}")
          expect_out_message.with_params("Warning: migration finished, but #{warning}")

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end

        it 'says nothing when r10k_known_hosts lists every entry' do
          stub_full_flow!
          stub_code_manager_catalog!({ 'r10k_remote' => remote, 'r10k_known_hosts' => listed }, catalog_settings: {},
                                     known_hosts_file: { 'entries' => [entries.first], 'hashed' => 0 })
          expect_out_message.with_params(message_containing('SSH host keys')).not_be_called

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end

        # PE writes r10k_known_hosts through sshkey, which writes these short
        # key type names as the full ones.
        it 'takes the short key type names in r10k_known_hosts as the full ones' do
          stub_full_flow!
          short = [{ 'name' => 'github.com', 'type' => 'rsa', 'key' => 'AAAAB3Nza' }, { 'name' => 'gitlab.example.com', 'type' => 'ed25519', 'key' => 'AAAAC3Nza' }]
          stub_code_manager_catalog!({ 'r10k_remote' => remote, 'r10k_known_hosts' => short }, catalog_settings: {},
                                     known_hosts_file: { 'entries' => [{ 'hosts' => ['github.com'], 'type' => 'ssh-rsa' },
                                                                       { 'hosts' => ['gitlab.example.com'], 'type' => 'ssh-ed25519' }], 'hashed' => 0 })
          expect_out_message.with_params(message_containing('SSH host keys')).not_be_called

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end

        # sshkey writes an entry's name and host_aliases only, so another host
        # name on the same line would be lost.
        it 'names the host names of an entry that r10k_known_hosts does not cover' do
          stub_full_flow!
          by_address = [{ 'name' => '140.82.112.3', 'type' => 'ssh-ed25519', 'key' => 'AAAAC3Nza' }]
          stub_code_manager_catalog!({ 'r10k_remote' => remote, 'r10k_known_hosts' => by_address }, catalog_settings: {},
                                     known_hosts_file: { 'entries' => [entries.first], 'hashed' => 0 })
          expect_out_message.with_params(message_containing('r10k_known_hosts does not list: github.com (ssh-ed25519). ')).be_called_times(2)

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end

        it 'takes the host_aliases of r10k_known_hosts entries as listed' do
          stub_full_flow!
          aliased = [
            { 'name' => 'github.com', 'type' => 'ssh-ed25519', 'key' => 'AAAAC3Nza', 'host_aliases' => ['140.82.112.3'] },
            { 'name' => 'gitlab.example.com', 'type' => 'rsa', 'key' => 'AAAAB3Nza', 'host_aliases' => '10.0.0.5' },
          ]
          stub_code_manager_catalog!({ 'r10k_remote' => remote, 'r10k_known_hosts' => aliased }, catalog_settings: {},
                                     known_hosts_file: { 'entries' => [entries.first, { 'hosts' => ['gitlab.example.com', '10.0.0.5'], 'type' => 'ssh-rsa' }],
                                                         'hashed' => 0 })
          expect_out_message.with_params(message_containing('SSH host keys')).not_be_called

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end

        it 'warns about every entry when r10k_known_hosts is not set anywhere' do
          stub_full_flow!
          stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: {}, known_hosts_file: { 'entries' => [entries[1]], 'hashed' => 0 })
          expect_out_message.with_params(message_containing('r10k_known_hosts does not list: gitlab.example.com (ssh-rsa). ')).be_called_times(2)

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end

        it 'names at most 5 host names of an entry' do
          stub_full_flow!
          aliases = { 'hosts' => (1..8).map { |n| "h#{n}.example.com" }, 'type' => 'ssh-rsa' }
          stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: {}, known_hosts_file: { 'entries' => [aliases], 'hashed' => 0 })
          listed = (1..5).map { |n| "h#{n}.example.com" }.join(',')
          expect_out_message.with_params(message_containing("does not list: #{listed} and 3 more (ssh-rsa). ")).be_called_times(2)

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end

        it 'says that only copying the file carries a certificate authority key' do
          stub_full_flow!
          ca = { 'hosts' => ['*.example.com'], 'type' => '@cert-authority ssh-rsa' }
          stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: {}, known_hosts_file: { 'entries' => [ca], 'hashed' => 0 })
          expect_out_message.with_params(message_containing(
            'does not list: *.example.com (@cert-authority ssh-rsa). The migration does not carry that file: add those hosts to ' \
            'r10k_known_hosts (not a @cert-authority key, which only copying the file carries), or copy the file',
          )).be_called_times(2)

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end

        it 'names at most 20 entries' do
          stub_full_flow!
          many = (0..24).map { |n| { 'hosts' => ["h#{n}.example.com"], 'type' => 'ssh-rsa' } }
          stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: {}, known_hosts_file: { 'entries' => many, 'hashed' => 0 })
          listed = (0..19).map { |n| "h#{n}.example.com (ssh-rsa)" }.join(', ')
          expect_out_message.with_params(message_containing("does not list: #{listed}, and 5 more. ")).be_called_times(2)

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end

        it 'compares the entries with the r10k_known_hosts it carries, from wherever it comes' do
          stub_full_flow!
          stub_code_manager_catalog!({ 'r10k_remote' => remote }, catalog_settings: { "#{prefix}r10k_known_hosts" => listed },
                                     known_hosts_file: { 'entries' => [entries.first], 'hashed' => 1 })
          # Now and when the migration finishes.
          expect_out_message.with_params(message_containing('has 1 entry whose host names are hashed, which cannot be checked against r10k_known_hosts. ' \
                                                            'The migration does not carry that file: copy it to the same path on the new primary'))
                            .be_called_times(2)

          expect(run_plan('peadm::migrate', base_params)).to be_ok
        end
      end

      [
        ['no catalog_settings', { '_sensitive' => { 'settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG }],
        ['no secrets', { '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'catalog' => CACHED_CATALOG }],
        # The catalog key is required. It is null only without a cached catalog,
        # and then nothing comes from one.
        ['no catalog', { '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [] }],
        ['a null catalog with settings from it', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => { 'puppet_enterprise::master::code_manager::deploy_pool_size' => 3 }, 'key_files' => {} },
          'not_carried' => [], 'secrets' => [], 'catalog' => nil
        }],
        ['a null catalog with key files from it', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => { 'puppet_enterprise::master::code_management::git_private_key' => ['/k.rsa'] } },
          'not_carried' => [], 'secrets' => [], 'catalog' => nil
        }],
        ['a null catalog with secrets from it', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [],
          'secrets' => ['puppet_enterprise::master::code_management::forge_authorization_token'], 'catalog' => nil
        }],
        ['a null catalog with entries left out of a setting from it', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [],
          'secret_entries' => { 'puppet_enterprise::master::code_manager::sources' => ['[0]'] }, 'catalog' => nil
        }],
        ['link_targets, which the task does not return', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {}, 'link_targets' => {} },
          'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['a catalog that is not text', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [], 'catalog' => 42
        }],
        ['an empty catalog', { '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [], 'catalog' => '' }],
        ['a secret in catalog_settings', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => { 'puppet_enterprise::master::code_management::forge_authorization_token' => 'x' }, 'key_files' => {} },
          'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['key files for a setting outside the list', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => { 'puppet_enterprise::profile::master::r10k_private_key' => ['/k.rsa'] } },
          'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['an empty list of key files', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => { 'puppet_enterprise::master::code_management::git_private_key' => [] } },
          'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['a setting the task never carries', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => { 'puppet_enterprise::puppet_master_host' => 'x' }, 'key_files' => {} },
          'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['a profile::master setting other than r10k_known_hosts', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => { 'puppet_enterprise::profile::master::code_manager_auto_configure' => false }, 'key_files' => {} },
          'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['a setting named like a Code Manager one but longer', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => { 'puppet_enterprise::master::code_manager::sources::x' => {} }, 'key_files' => {} },
          'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['a hook that is never carried', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => { 'puppet_enterprise::master::code_management::r10k_postrun' => ['x'] }, 'key_files' => {} },
          'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['no key_files', { '_sensitive' => { 'settings' => {}, 'catalog_settings' => {} }, 'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG }],
        ['a setting outside the puppet_enterprise classes', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => { 'stdlib::x' => 1 }, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['key files that are not lists of paths', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => { 'puppet_enterprise::master::code_management::git_private_key' => '/k.rsa' } },
          'not_carried' => [], 'secrets' => [], 'catalog' => CACHED_CATALOG
        }],
        ['secrets that are not setting names', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [''],
          'catalog' => CACHED_CATALOG
        }],
        ['entries left out that are not listed by setting', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [],
          'secret_entries' => { 'puppet_enterprise::master::code_manager::sources' => [] }, 'catalog' => CACHED_CATALOG
        }],
        ['entries left out of a setting the task never carries', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [],
          'secret_entries' => { 'puppet_enterprise::master::code_manager::post_environment_hooks' => ['[0]'] }, 'catalog' => CACHED_CATALOG
        }],
        ['entries left out of a setting the task carries but never splits', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [],
          'secret_entries' => { 'puppet_enterprise::master::code_manager::timeouts_deploy' => ['[0]'] }, 'catalog' => CACHED_CATALOG
        }],
        ['an SSH host keys entry with an empty host name', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [],
          'known_hosts_file' => { 'entries' => [{ 'hosts' => [''], 'type' => 'ssh-rsa' }], 'hashed' => 0 }, 'catalog' => CACHED_CATALOG
        }],
        ['a negative count of hashed SSH host keys', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [],
          'known_hosts_file' => { 'entries' => [], 'hashed' => -1 }, 'catalog' => CACHED_CATALOG
        }],
        ['SSH host keys without their key type', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [],
          'known_hosts_file' => { 'entries' => [{ 'hosts' => ['github.com'] }], 'hashed' => 0 }, 'catalog' => CACHED_CATALOG
        }],
        ['no count of hashed SSH host keys', {
          '_sensitive' => { 'settings' => {}, 'catalog_settings' => {}, 'key_files' => {} }, 'not_carried' => [], 'secrets' => [],
          'known_hosts_file' => { 'entries' => [] }, 'catalog' => CACHED_CATALOG
        }],
      ].each do |what, output|
        it "stops before the backup when the task returns #{what}" do
          stub_full_flow!
          # Each row has one defect; what it does not give is fine.
          output = NO_CATALOG_FINDINGS.merge(output)
          allow_task('peadm::get_code_manager_config').with_targets([old_primary_host]).always_return(output)
          expect_nothing_changed

          result = run_plan('peadm::migrate', base_params)

          expect(result.value.kind).to eq('peadm/code-manager-settings-unreadable')
          expect(result.value.msg).to end_with('Error: peadm::get_code_manager_config returned output in an unexpected form')
        end
      end
    end
  end

  # --------------------------------------------------------------------
  # 8. Migration backup copies (PE-48753). The backup holds PE secrets; it is
  #    downloaded to this machine and uploaded to the new primary's /tmp,
  #    where peadm::restore also unpacks it.
  # --------------------------------------------------------------------
  describe 'migration backup copies' do
    let(:remote_cleanup) { 'rm -rf /tmp/mock-backup.tar.gz /tmp/mock-backup' }

    it 'says where each copy is, and where restore unpacks the last one, before the backup is uploaded' do
      stub_full_flow!
      expect_out_message.with_params(message_containing(
        "The migration backup holds PE secrets. Copies: #{old_primary_host}:#{backup_path}, " \
        "this machine:#{downloaded_backup_path}, #{new_primary_host}:/tmp/mock-backup.tar.gz. " \
        'If the migration succeeds, the last two are deleted unless keep_backup is true. ' \
        "peadm::restore unpacks the last one to #{new_primary_host}:/tmp/mock-backup and removes that directory itself " \
        'when it succeeds; if it fails, delete the directory yourself.',
      ))

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    it 'has said where the backup is when it cannot be downloaded, and deletes nothing' do
      stub_full_flow!
      expect_out_message.with_params(message_containing("It is at #{old_primary_host}:#{backup_path}. If the migration fails, nothing is deleted."))
      allow_download(backup_path).error_with('msg' => 'No space left on device', 'kind' => 'bolt/file-transfer-error')
      expect_upload(downloaded_backup_path).not_be_called
      expect_command(remote_cleanup).not_be_called

      result = run_plan('peadm::migrate', base_params)

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('bolt/run-failure')
    end

    it 'has already said where the copies are when the upload fails, and deletes nothing' do
      stub_full_flow!
      expect_out_message.with_params(message_containing("Copies: #{old_primary_host}:#{backup_path}, this machine:#{downloaded_backup_path}"))
      expect_upload(downloaded_backup_path).error_with('msg' => 'No space left on device', 'kind' => 'bolt/file-transfer-error')
      expect_command(remote_cleanup).not_be_called

      result = run_plan('peadm::migrate', base_params)

      expect(result).not_to be_ok
      expect(File).to exist(downloaded_backup_path)
    end

    # CI passes each host as a one-element list, which SingleTargetSpec allows.
    it 'names the hosts by certname when they are given as lists' do
      stub_full_flow!
      expect_out_message.with_params(message_containing(
        "Copies: #{old_primary_host}:#{backup_path}, this machine:#{downloaded_backup_path}, #{new_primary_host}:/tmp/mock-backup.tar.gz.",
      ))
      expect_out_message.with_params(
        "Removed the migration backup copies /tmp/mock-backup.tar.gz and /tmp/mock-backup on #{new_primary_host}.",
      )
      expect_out_message.with_params(message_containing("is still at #{old_primary_host}:#{backup_path}."))

      expect(run_plan('peadm::migrate', 'old_primary_host' => [old_primary_host], 'new_primary_host' => [new_primary_host])).to be_ok
    end

    it 'deletes the copies on this machine and the new primary after a successful migration' do
      stub_full_flow!
      expect_command(remote_cleanup).with_targets([new_primary_host])
      expect_out_message.with_params("Removed the migration backup copy #{downloaded_backup_path} on this machine.")
      expect_out_message.with_params(
        "Removed the migration backup copies /tmp/mock-backup.tar.gz and /tmp/mock-backup on #{new_primary_host}.",
      )
      expect_out_message.with_params(message_containing(
        "The old primary's migration backup is still at #{old_primary_host}:#{backup_path}. It holds PE secrets",
      ))

      expect(run_plan('peadm::migrate', base_params)).to be_ok
      expect(File).not_to exist(downloaded_backup_path)
    end

    it 'keeps every copy, and lists them, when keep_backup is true' do
      stub_full_flow!
      expect_command(remote_cleanup).not_be_called
      expect_out_message.with_params(message_containing(
        "Kept the migration backup copies, as keep_backup is true: #{old_primary_host}:#{backup_path}, " \
        "this machine:#{downloaded_backup_path}, #{new_primary_host}:/tmp/mock-backup.tar.gz. They hold PE secrets",
      ))

      expect(run_plan('peadm::migrate', base_params.merge('keep_backup' => true))).to be_ok
      expect(File).to exist(downloaded_backup_path)
    end

    it 'deletes nothing when the migration fails' do
      stub_full_flow!
      allow_plan('peadm::restore').error_with('msg' => 'restore failed', 'kind' => 'peadm/test')
      expect_command(remote_cleanup).not_be_called

      expect(run_plan('peadm::migrate', base_params)).not_to be_ok
      expect(File).to exist(downloaded_backup_path)
    end

    # The copies are only deleted once the whole migration has succeeded, so a
    # failure in any later step must leave them for a retry.
    {
      'peadm::upgrade' => { 'upgrade_version' => '2023.8.10' },
      'peadm::add_replica' => { 'replica_host' => 'new_replica' },
      'peadm::add_database' => { 'primary_postgresql_host' => 'new_pg_primary' },
    }.each do |failing_plan, extra_params|
      it "deletes nothing when #{failing_plan} fails" do
        stub_full_flow!
        allow_plan(failing_plan).error_with('msg' => "#{failing_plan} failed", 'kind' => 'peadm/test')
        expect_command(remote_cleanup).not_be_called

        result = run_plan('peadm::migrate', base_params.merge(extra_params))

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/test')
        expect(File).to exist(downloaded_backup_path)
      end
    end

    it 'fails with its own message when the failed cleanup printed text that is not valid UTF-8' do
      stub_full_flow!
      expect_failing_command(remote_cleanup, "rm: caf\xE9\n")

      result = run_plan('peadm::migrate', base_params)

      expect(result.value.kind).to eq('peadm/backup-cleanup-failed')
      expect(result.value.msg).to include('(The command failed with exit code 1: rm: caf?)')
    end

    it 'gives the output of a failed cleanup on the new primary' do
      stub_full_flow!
      expect_failing_command(remote_cleanup, "rm: cannot remove '/tmp/mock-backup': Device or resource busy\n")

      result = run_plan('peadm::migrate', base_params)

      expect(result.value.kind).to eq('peadm/backup-cleanup-failed')
      expect(result.value.msg).to include(
        "#{new_primary_host}:/tmp/mock-backup.tar.gz and /tmp/mock-backup " \
        "(The command failed with exit code 1: rm: cannot remove '/tmp/mock-backup': Device or resource busy)",
      )
    end

    it 'fails, naming what is left, when a copy on the new primary cannot be deleted' do
      stub_full_flow!
      expect_command(remote_cleanup).with_targets([new_primary_host]).error_with(
        'msg' => 'The command failed with exit code 1', 'kind' => 'puppetlabs.tasks/command-error',
      )

      result = run_plan('peadm::migrate', base_params)

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/backup-cleanup-failed')
      expect(result.value.msg).to include(
        "Migration finished, but these migration backup copies could not be deleted: #{new_primary_host}:/tmp/mock-backup.tar.gz " \
        'and /tmp/mock-backup (The command failed with exit code 1). They hold PE secrets: delete them yourself.',
      )
      expect(File).not_to exist(downloaded_backup_path)
    end

    # The old primary's copy is the operator's to keep. With allow_any_command in
    # stub_full_flow!, a plan that ran the cleanup there would otherwise pass.
    it 'never runs the cleanup on the old primary, so its copy of the backup is kept' do
      stub_full_flow!
      expect_command(remote_cleanup).with_targets([old_primary_host]).not_be_called
      expect_command(remote_cleanup).with_targets([new_primary_host])

      expect(run_plan('peadm::migrate', base_params)).to be_ok
    end

    # file::delete raises a plain Errno error, which catch_errors does not catch.
    # A failed delete here must not end the plan with a raw bolt/pal-error before
    # the copies on the new primary are deleted and the old primary's is reported.
    context 'when the copy on this machine cannot be deleted' do
      before(:each) do
        allow(File).to receive(:delete).and_call_original
        allow(File).to receive(:delete).with(downloaded_backup_path).and_raise(Errno::EACCES, downloaded_backup_path)
      end

      it 'still deletes the copies on the new primary and names the old primary\'s copy, then fails naming what is left' do
        stub_full_flow!
        expect_command(remote_cleanup).with_targets([new_primary_host])
        expect_out_message.with_params(
          "Removed the migration backup copies /tmp/mock-backup.tar.gz and /tmp/mock-backup on #{new_primary_host}.",
        )
        expect_out_message.with_params(message_containing("is still at #{old_primary_host}:#{backup_path}."))

        result = run_plan('peadm::migrate', base_params)

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/backup-cleanup-failed')
        expect(result.value.msg).to include(
          "could not be deleted: this machine:#{downloaded_backup_path} (Permission denied - #{downloaded_backup_path}). " \
          'They hold PE secrets: delete them yourself.',
        )
        expect(File).to exist(downloaded_backup_path)
      end

      it 'names the copies on both machines when the new primary\'s cannot be deleted either' do
        stub_full_flow!
        expect_command(remote_cleanup).with_targets([new_primary_host]).error_with(
          'msg' => 'The command failed with exit code 1', 'kind' => 'puppetlabs.tasks/command-error',
        )
        expect_out_message.with_params(message_containing("is still at #{old_primary_host}:#{backup_path}."))

        result = run_plan('peadm::migrate', base_params)

        expect(result.value.kind).to eq('peadm/backup-cleanup-failed')
        expect(result.value.msg).to include(
          "this machine:#{downloaded_backup_path} (Permission denied - #{downloaded_backup_path}); " \
          "#{new_primary_host}:/tmp/mock-backup.tar.gz and /tmp/mock-backup (The command failed with exit code 1)",
        )
      end
    end
  end
end
