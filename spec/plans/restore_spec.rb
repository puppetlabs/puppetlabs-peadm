# frozen_string_literal: true

# rubocop:disable Layout/LineLength

require 'spec_helper'

describe 'peadm::restore' do
  include BoltSpec::Plans

  backup_dir = '/input/file'
  backup_tarball = "#{backup_dir}.tar.gz"

  # PE-47664: the services that load their secret key only at startup are stopped
  # (where installed) before their keys and databases are restored
  def app_services_stop_command
    ['infra-assistant', 'patching-service', 'workflow-service'].map { |svc|
      "if systemctl cat pe-#{svc}.service >/dev/null 2>&1; " \
        "then if systemctl is-active --quiet pe-#{svc}.service; then echo 'active: pe-#{svc}'; fi; " \
        "echo 'Stopping pe-#{svc}'; systemctl stop pe-#{svc}.service || { echo 'Could not stop pe-#{svc}' >&2; exit 1; }; " \
        "else echo 'pe-#{svc} is not installed, so it is not stopped'; fi"
    }.join(' && ')
  end

  def recovery_secrets_command
    copies = ['console-services', 'orchestration-services', 'infra-assistant', 'patching-service', 'workflow-service'].map do |svc|
      src = "/input/file/recovery/secrets/#{svc}"
      dest = "/etc/puppetlabs/#{svc}/conf.d/secrets"
      "if [ -d #{src} ] && [ -d #{dest} ]; then cp -r --preserve=mode,timestamps #{src}/. #{dest}/ && chown -R --reference=#{dest} #{dest}; fi"
    end
    copies.join(' && ')
  end

  let(:recovery_params) do
    {
      'targets'      => 'primary',
      'input_file'   => backup_tarball,
      'restore_type' => 'recovery'
    }
  end
  let(:recovery_db_params) do
    {
      'targets'      => 'primary',
      'input_file'   => backup_tarball,
      'restore_type' => 'recovery-db'
    }
  end
  let(:classifier_only_params) do
    {
      'targets' => 'primary',
      'input_file'   => backup_tarball,
      'restore_type' => 'custom',
      'restore' => {
        'activity'     => false,
        'ca'           => false,
        'classifier'   => true,
        'code'         => false,
        'config'       => false,
        'orchestrator' => false,
        'puppetdb'     => false,
        'rbac'         => false,
      }
    }
  end

  let(:cluster) { { 'params' => { 'primary_host' => 'primary', 'primary_postgresql_host' => 'postgres' } } }

  # PostgreSQL server major version of the restore target. 17 (PE 2025.11)
  # exercises the public-schema owner/USAGE re-grant; override for older PE.
  let(:psql_version) { '17' }

  before(:each) do |example|
    allow_apply

    # Tests tagged `fails_on_params: true` fail the plan before it reads the
    # cluster configuration, so it never prints it.
    unless example.metadata[:fails_on_params]
      # Normalize whitespace around `=>` so the expected string matches the plan's
      # single-spaced hash rendering on every Ruby: Ruby 3.4's Hash#to_s already
      # spaces `=>`, older Rubies do not — collapse both to a single ` => `.
      expect_out_message.with_params('cluster: ' + cluster.to_s.delete('"').gsub(%r{\s*=>\s*}, ' => '))
    end
    # Tests tagged `cluster_error: true` exercise the guard that fail_plan()s
    # before this point in the plan is ever reached, so the ldap-secret
    # message never fires there. Without this exclusion, expect_out_message
    # would register an unmet expectation and mask the assertions those tests
    # actually care about. Most of the PE-48713 examples also use it: they stop at
    # the migration target check, or at the plan's first classification task,
    # both before that message. Tests tagged `stops_at_certs_restore: true` fail the
    # plan at the certs restore, which also comes before that message, and
    # tests tagged `fails_on_params: true` stop even earlier.
    unless example.metadata[:cluster_error] || example.metadata[:stops_at_certs_restore] || example.metadata[:fails_on_params]
      expect_out_message.with_params('# Restoring ldap secret key if it exists')
    end
    allow_task('peadm::puppet_runonce')
    allow_task('peadm::get_psql_version').always_return({ 'version' => psql_version })
    allow_task('peadm::wait_until_service_ready')
  end

  # only run for tests that have the :valid_cluster tag
  before(:each, valid_cluster: true) do
    expect_task('peadm::get_peadm_config').always_return(cluster)
  end

  it 'runs with recovery params', valid_cluster: true do
    expect_out_message.with_params('# Restoring database pe-puppetdb')
    expect_out_message.with_params('# Restoring ca, certs, code and config for recovery')

    expect_command("umask 0077   && cd /input   && tar -xzf /input/file.tar.gz\n")
    expect_command("/opt/puppetlabs/bin/puppet-backup restore   --scope=certs,code,config   --tempdir=/input/file   --force   /input/file/recovery/pe_backup-*tgz\n")
    expect_command("systemctl stop pe-console-services pe-nginx pxp-agent pe-puppetserver                pe-orchestration-services puppet pe-puppetdb\n")
    expect_command(app_services_stop_command).be_called_times(2)
    expect_command("test -f /input/file/rbac/secrets/keys.json   && cp -rp /input/file/rbac/secrets/keys.json /etc/puppetlabs/console-services/conf.d/secrets/   || echo secret ldap key doesnt exist\n")
    expect_command(recovery_secrets_command)
    expect_command("su - pe-postgres -s /bin/bash -c   \"/opt/puppetlabs/server/bin/psql      --tuples-only      -d 'pe-puppetdb'      -c 'DROP SCHEMA IF EXISTS pglogical CASCADE;'\"\n").be_called_times(2)
    expect_command("su - pe-postgres -s /bin/bash -c   \"/opt/puppetlabs/server/bin/psql      -d 'pe-puppetdb'      -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public; ALTER SCHEMA public OWNER TO pg_database_owner; GRANT USAGE ON SCHEMA public TO PUBLIC;'\"\n")
    expect_command('su - pe-postgres -s /bin/bash -c   "/opt/puppetlabs/server/bin/psql      -d \'pe-puppetdb\'      -c \'ALTER USER \\"pe-puppetdb\\" WITH SUPERUSER;\'"' + "\n")
    expect_command('/opt/puppetlabs/server/bin/pg_restore   -j 4   -d "sslmode=verify-ca       host=postgres       sslcert=/etc/puppetlabs/puppetdb/ssl/primary.cert.pem       sslkey=/etc/puppetlabs/puppetdb/ssl/primary.private_key.pem       sslrootcert=/etc/puppetlabs/puppet/ssl/certs/ca.pem       dbname=pe-puppetdb       user=pe-puppetdb"   -Fd /input/file/puppetdb/pe-puppetdb.dump.d' + "\n")
    expect_command('su - pe-postgres -s /bin/bash -c   "/opt/puppetlabs/server/bin/psql      -d \'pe-puppetdb\'      -c \'ALTER USER \\"pe-puppetdb\\" WITH NOSUPERUSER;\'"' + "\n")
    expect_command('su - pe-postgres -s /bin/bash -c   "/opt/puppetlabs/server/bin/psql      -d \'pe-puppetdb\'      -c \'DROP EXTENSION IF EXISTS pglogical CASCADE;\'"' + "\n")
    expect_command("/opt/puppetlabs/bin/puppet-infrastructure configure --no-recover\n")

    expect(run_plan('peadm::restore', recovery_params)).to be_ok
  end

  # PE-44867 regression guard: pg_database_owner does not exist before
  # PostgreSQL 14, so the owner/USAGE re-grant must be skipped on older PE
  # targets (where CREATE SCHEMA public still auto-grants USAGE anyway).
  context 'against a PostgreSQL < 14 target' do
    let(:psql_version) { '11' }

    it 'recreates public without the owner/USAGE re-grant', valid_cluster: true do
      expect_out_message.with_params('# Restoring database pe-puppetdb')
      expect_out_message.with_params('# Restoring ca, certs, code and config for recovery')

      # No allow_any_command: every command is enumerated, so emitting the
      # pg_database_owner variant here (instead of the plain DROP/CREATE below)
      # would surface as an unexpected command and fail the test.
      expect_command("umask 0077   && cd /input   && tar -xzf /input/file.tar.gz\n")
      expect_command("/opt/puppetlabs/bin/puppet-backup restore   --scope=certs,code,config   --tempdir=/input/file   --force   /input/file/recovery/pe_backup-*tgz\n")
      expect_command("systemctl stop pe-console-services pe-nginx pxp-agent pe-puppetserver                pe-orchestration-services puppet pe-puppetdb\n")
      expect_command(app_services_stop_command).be_called_times(2)
      expect_command("test -f /input/file/rbac/secrets/keys.json   && cp -rp /input/file/rbac/secrets/keys.json /etc/puppetlabs/console-services/conf.d/secrets/   || echo secret ldap key doesnt exist\n")
      expect_command(recovery_secrets_command)
      expect_command("su - pe-postgres -s /bin/bash -c   \"/opt/puppetlabs/server/bin/psql      --tuples-only      -d 'pe-puppetdb'      -c 'DROP SCHEMA IF EXISTS pglogical CASCADE;'\"\n").be_called_times(2)
      # PostgreSQL < 14: plain DROP/CREATE, with no ALTER OWNER / GRANT USAGE.
      expect_command("su - pe-postgres -s /bin/bash -c   \"/opt/puppetlabs/server/bin/psql      -d 'pe-puppetdb'      -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;'\"\n")
      expect_command('su - pe-postgres -s /bin/bash -c   "/opt/puppetlabs/server/bin/psql      -d \'pe-puppetdb\'      -c \'ALTER USER \\"pe-puppetdb\\" WITH SUPERUSER;\'"' + "\n")
      expect_command('/opt/puppetlabs/server/bin/pg_restore   -j 4   -d "sslmode=verify-ca       host=postgres       sslcert=/etc/puppetlabs/puppetdb/ssl/primary.cert.pem       sslkey=/etc/puppetlabs/puppetdb/ssl/primary.private_key.pem       sslrootcert=/etc/puppetlabs/puppet/ssl/certs/ca.pem       dbname=pe-puppetdb       user=pe-puppetdb"   -Fd /input/file/puppetdb/pe-puppetdb.dump.d' + "\n")
      expect_command('su - pe-postgres -s /bin/bash -c   "/opt/puppetlabs/server/bin/psql      -d \'pe-puppetdb\'      -c \'ALTER USER \\"pe-puppetdb\\" WITH NOSUPERUSER;\'"' + "\n")
      expect_command('su - pe-postgres -s /bin/bash -c   "/opt/puppetlabs/server/bin/psql      -d \'pe-puppetdb\'      -c \'DROP EXTENSION IF EXISTS pglogical CASCADE;\'"' + "\n")
      expect_command("/opt/puppetlabs/bin/puppet-infrastructure configure --no-recover\n")

      expect(run_plan('peadm::restore', recovery_params)).to be_ok
    end
  end

  it 'runs with default recovery', valid_cluster: true do
    allow_any_command

    expect_out_message.with_params('# Restoring database pe-puppetdb')
    expect_out_message.with_params('# Restoring ca, certs, code and config for recovery')

    expect(run_plan('peadm::restore', { 'targets' => 'primary', 'input_file' => backup_tarball })).to be_ok
  end

  it 'runs with recovery-db params', valid_cluster: true do
    allow_any_command

    expect_out_message.with_params('# Restoring primary database for recovery')
    expect_out_message.with_params('# Restoring database pe-puppetdb')

    # restore.pp ~365-367: recovery-db is the only restore_type that runs an
    # extra puppet_runonce against the puppetdb postgresql targets (in
    # addition to the unconditional one against $primary_target at ~363).
    # Deleting that `if $restore_type == 'recovery-db'` block, or the task
    # call inside it, would leave this expectation unmet.
    expect_task('peadm::puppet_runonce').with_targets(['postgres'])

    expect(run_plan('peadm::restore', recovery_db_params)).to be_ok
  end

  it 'runs with classifier-only params', valid_cluster: true do
    allow_any_command

    expect_task('peadm::restore_classification').with_params({
                                                               'classification_file' => "#{backup_dir}/classifier/classification_backup.json"
                                                             })

    expect(run_plan('peadm::restore', classifier_only_params)).to be_ok
  end

  it 'runs with recovery params, no valid cluster', valid_cluster: false do
    allow_any_command

    # simulate a failure to get the cluster configuration
    expect_task('peadm::get_peadm_config').always_return({})
    expect_out_message.with_params('Failed to get cluster configuration, loading from backup...')

    # download mocked to return the path to the file fixtures/peadm_config.json
    expect_download("#{backup_dir}/peadm/peadm_config.json").return do |targets, _source, _destination, _params|
      results = targets.map do |target|
        Bolt::Result.new(target, value: { 'path' => File.expand_path(File.join(fixtures, 'peadm_config.json')) })
      end

      Bolt::ResultSet.new(results)
    end
    expect(run_plan('peadm::restore', recovery_params)).to be_ok
  end

  # Cluster-error guard (restore.pp ~52-55): if peadm::get_peadm_config (or the
  # peadm_config.json fallback) reports an 'error' key, the plan must abort via
  # fail_plan() immediately, before any restore action is attempted. If this
  # guard were deleted or inverted, the plan would fall through to
  # peadm::assert_supported_architecture() and beyond, eventually hitting an
  # unmocked run_command/run_task (only the initial tar extraction is stubbed
  # here) -- so this example fails either via an unhandled
  # UnexpectedInvocation, or because `result` never becomes a failure.
  context 'when the cluster configuration reports an error' do
    let(:cluster) do
      {
        'params' => { 'primary_host' => 'primary', 'primary_postgresql_host' => 'postgres' },
        'error'  => 'could not determine cluster topology',
      }
    end

    it 'fails fast via fail_plan and performs no restore actions', valid_cluster: true, cluster_error: true do
      # Only the tar extraction (which runs before the cluster config is even
      # loaded) is mocked. Anything the plan attempts after the guard would be
      # an unexpected, unmocked call.
      expect_command("umask 0077   && cd /input   && tar -xzf /input/file.tar.gz\n")

      result = run_plan('peadm::restore', recovery_params)

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('bolt/plan-failure')
      expect(result.value.msg).to eq('could not determine cluster topology')
    end
  end

  context 'restore_type => migration' do
    let(:migration_params) do
      {
        'targets'          => 'primary',
        'input_file'       => backup_tarball,
        'restore_type'     => 'migration',
        # restore_type=migration requires a non-blank console_password: the
        # plan fails up front without one (see the fails_on_params examples).
        'console_password' => 'Password1',
      }
    end

    # Migration is the only restore_type that exports/imports puppetdb via the
    # puppet-db archive API (restore.pp ~181-189 export, ~327-360 import); the
    # existing recovery/recovery-db tests never exercise either command.
    # Mutation target: dropping the `and $restore_type == 'migration'` guard
    # on either `if`, or reordering the export to run after shutdown instead
    # of before it, would surface here as a missing/extra/misordered command.
    it 'exports puppetdb before shutdown and imports it after a successful rbac token fetch', valid_cluster: true do
      # expect_command on the export/import text alone (as this test used
      # to do) proves both commands ran, but not in what order relative to
      # each other or to the shutdown step -- moving the export after
      # shutdown, or the import before a successful token fetch, would
      # still pass. Record every command/task call into one shared,
      # ordered log instead, and assert relative position.
      call_log = []
      allow_any_command.return do |targets:, command:, **|
        call_log << command
        # The PE-47558 ca-database-restore check (restore.pp) shells out to
        # probe for a pe-ca dump and a database-backed CA; this fixture's
        # backup has neither, so report 'skip' to keep this test's existing
        # scope (puppetdb export/import ordering), not the ca-restore path.
        if command.include?('pe-ca.dump.d')
          Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'stdout' => 'skip' }) })
        else
          Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: {}) })
        end
      end
      allow_task('peadm::backup_classification')
      allow_task('peadm::transform_classification_groups')
      allow_task('peadm::restore_classification')
      allow_task('peadm::rbac_token').return do |targets:, **|
        call_log << 'rbac_token'
        Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: {}) })
      end

      export_command = "/opt/puppetlabs/bin/puppet-db export   --cert=$(/opt/puppetlabs/bin/puppet config print hostcert)   --key=$(/opt/puppetlabs/bin/puppet config print hostprivkey)   /input/file/puppetdb-archive.bin\n"
      import_command = "/opt/puppetlabs/bin/puppet-db import --cert=$(/opt/puppetlabs/bin/puppet config print hostcert) --key=$(/opt/puppetlabs/bin/puppet config print hostprivkey) /input/file/puppetdb-archive.bin\n"

      expect(run_plan('peadm::restore', migration_params)).to be_ok

      expect(call_log).to include(export_command, import_command, 'rbac_token')
      # the core services' shutdown, not the earlier stop of the app services (PE-47664)
      shutdown_index = call_log.index { |c| c.include?('systemctl stop pe-console-services') }
      expect(shutdown_index).not_to be_nil

      expect(call_log.index(export_command)).to be < shutdown_index
      expect(call_log.index('rbac_token')).to be < call_log.index(import_command)
      expect(call_log).not_to include('/opt/puppetlabs/bin/puppetserver ca storage --import')
    end

    # With a database-backed CA the pe-ca database is restored before the
    # certs scope. The agent must be stopped before pe-puppetserver (an
    # in-progress run restarts it and cancels the stop job), pglogical must
    # be dropped from the restored pe-ca database, and the
    # certificates issued afterwards from the restored CA files (the new
    # primary's host cert) must be synced into the database at the end, or
    # the CA reuses their serials.
    it 'stops the agent first and syncs the CA into the database on a pe-ca restore', valid_cluster: true do
      call_log = []
      allow_any_command.return do |targets:, command:, **|
        call_log << command
        stdout = command.include?('pe-ca.dump.d') ? 'restore' : ''
        Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'stdout' => stdout }) })
      end
      allow_task('peadm::backup_classification')
      allow_task('peadm::transform_classification_groups')
      allow_task('peadm::restore_classification')
      allow_task('peadm::rbac_token')

      expect(run_plan('peadm::restore', migration_params)).to be_ok

      ca_import = '/opt/puppetlabs/bin/puppetserver ca storage --import'
      expect(call_log).to include("systemctl stop puppet.service && systemctl stop pe-puppetserver\n")
      pe_ca_restore = call_log.index { |c| c.include?('pg_restore') && c.include?('dbname=pe-ca') }
      drop_pglogical = call_log.index { |c| c.include?("-d 'pe-ca'") && c.include?('DROP SCHEMA IF EXISTS pglogical CASCADE') }
      drop_extension = call_log.index { |c| c.include?("-d 'pe-ca'") && c.include?('DROP EXTENSION IF EXISTS pglogical CASCADE') }
      expect(pe_ca_restore).not_to be_nil
      expect(drop_pglogical).to be > pe_ca_restore
      expect(drop_extension).to be > pe_ca_restore
      expect(call_log.count(ca_import)).to eq(1)
      expect(call_log.index(ca_import)).to be > call_log.index("/opt/puppetlabs/bin/puppet-infrastructure configure --no-recover\n")
    end

    # PE-48630: from puppetserver-ca 2.8.9 (PE 2025.12.2 / 2026.0.2) the certs
    # restore's final configure run can't sign this primary's certificate
    # through the CA database after the backup's CA is on disk. The plan
    # re-runs that configure with the database CA service commented out of
    # bootstrap.cfg, but only for that error and only on a pe-ca restore.
    context 'when the certs restore fails' do
      let(:certs_restore_command) { "/opt/puppetlabs/bin/puppet-backup restore   --scope=certs   --tempdir=/input/file   --force   /input/file/ca/pe_backup-*tgz\n" }
      let(:signer_error) do
        "Error: Configuring PE completed but with failures.\n" \
          "Exec[generate node cert]/returns: Cannot sign offline with the CA database's signer: psql failed: psql: error: " \
          'connection to server at "primary" (10.0.0.1), port 5432 failed: SSL error: certificate verify failed'
      end
      let(:other_error) { 'Error: Unable to restore the backup: archive is corrupt' }
      let(:recovery_marker) { 'puppet-infrastructure configure   --detailed-exitcodes --no-noop --no-recover' }

      # error_in: where puppet-backup's output carries the error text. The
      # configure run's resource errors reach stdout, puppet-backup's own
      # summary reaches stderr; the plan must match either.
      def stub_commands(call_log, ca_restore_check:, certs_restore_error:, error_in: 'stderr', recovery_fails: false)
        allow_any_command.return do |targets:, command:, **|
          call_log << command
          results = targets.map do |target|
            if command == certs_restore_command
              Bolt::Result.new(target, value: { 'stdout' => '', 'stderr' => '', error_in => certs_restore_error, 'exit_code' => 1 },
                                       error: { 'msg' => 'The command failed with exit code 1',
                                                'kind' => 'puppetlabs.tasks/command-error', 'details' => { 'exit_code' => 1 } })
            elsif recovery_fails && command.include?(recovery_marker)
              Bolt::Result.new(target, value: { 'stdout' => '', 'stderr' => 'Error: configure failed', 'exit_code' => 1 },
                                       error: { 'msg' => 'The command failed with exit code 1',
                                                'kind' => 'puppetlabs.tasks/command-error', 'details' => { 'exit_code' => 1 } })
            else
              Bolt::Result.new(target, value: { 'stdout' => command.include?('pe-ca.dump.d') ? ca_restore_check : '' })
            end
          end
          Bolt::ResultSet.new(results)
        end
        allow_task('peadm::backup_classification')
        allow_task('peadm::transform_classification_groups')
        allow_task('peadm::restore_classification')
        allow_task('peadm::rbac_token')
      end

      ['stderr', 'stdout'].each do |stream|
        it "configures again from the restored CA files when the CA database cannot sign (error on #{stream})", valid_cluster: true do
          call_log = []
          stub_commands(call_log, ca_restore_check: 'restore', certs_restore_error: signer_error, error_in: stream)

          expect(run_plan('peadm::restore', migration_params)).to be_ok

          expect(call_log.count { |c| c.include?(recovery_marker) }).to eq(1)
          recovery = call_log.index { |c| c.include?(recovery_marker) }
          expect(call_log[recovery]).to include('# peadm-restore:', 'database-storage-service', '/etc/puppetlabs/puppetserver/bootstrap.cfg')
          expect(call_log[recovery]).to include('/opt/puppetlabs/bin/puppet agent --enable')
          expect(call_log[recovery]).to include("grep -q '^# peadm-restore: '", 'puppet config print hostcert')
          # Every failure exit tries to put bootstrap.cfg back; only success clears it.
          expect(call_log[recovery]).to include('trap put_bootstrap_back EXIT', 'mv -f "$bootstrap.peadm-restore" "$bootstrap"', 'trap - EXIT')
          expect(call_log[recovery]).to include('--pe-environment "$(/opt/puppetlabs/bin/puppet config print environment)"')
          expect(recovery).to be > call_log.index(certs_restore_command)
          expect(recovery).to be < call_log.index('/opt/puppetlabs/bin/puppetserver ca storage --import')
        end
      end

      it 'fails the plan when configuring again fails', valid_cluster: true, stops_at_certs_restore: true do
        call_log = []
        stub_commands(call_log, ca_restore_check: 'restore', certs_restore_error: signer_error, recovery_fails: true)

        result = run_plan('peadm::restore', migration_params)

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/ca-recovery-failed')
        expect(result.value.msg).to include('Error: configure failed')
        expect(call_log.count { |c| c.include?(recovery_marker) }).to eq(1)
        expect(call_log).not_to include('/opt/puppetlabs/bin/puppetserver ca storage --import')
      end

      it "fails the plan with puppet-backup's output for any other certs restore failure", valid_cluster: true, stops_at_certs_restore: true do
        call_log = []
        stub_commands(call_log, ca_restore_check: 'restore', certs_restore_error: other_error)

        result = run_plan('peadm::restore', migration_params)

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('puppetlabs.tasks/command-error')
        # Bolt's own message is only "exit code 1"; the plan must carry
        # puppet-backup's output so the operator sees why it failed.
        expect(result.value.msg).to eq('Restoring the ca and ssl certificates failed on primary: Error: Unable to restore the backup: archive is corrupt')
        expect(result.value.details).to include('exit_code' => 1)
        expect(call_log).not_to include(a_string_including(recovery_marker))
        expect(call_log).not_to include('/opt/puppetlabs/bin/puppetserver ca storage --import')
      end

      it 'reports only the end of a long puppet-backup output', valid_cluster: true, stops_at_certs_restore: true do
        call_log = []
        long_error = ('x' * 1000) + ' the actual reason'
        stub_commands(call_log, ca_restore_check: 'restore', certs_restore_error: long_error)

        result = run_plan('peadm::restore', migration_params)

        expect(result).not_to be_ok
        detail = result.value.msg.delete_prefix('Restoring the ca and ssl certificates failed on primary: ')
        expect(detail).to start_with('...')
        expect(detail).to end_with(' the actual reason')
        expect(detail.length).to eq(603)
      end

      it 'does not try to recover when the CA is not restored into the database', valid_cluster: true, stops_at_certs_restore: true do
        call_log = []
        stub_commands(call_log, ca_restore_check: 'skip', certs_restore_error: signer_error)

        result = run_plan('peadm::restore', migration_params)

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('puppetlabs.tasks/command-error')
        expect(result.value.msg).to include("Cannot sign offline with the CA database's signer")
        expect(call_log).not_to include(a_string_including(recovery_marker))
      end
    end

    # PE-47009: a permanent failure (wrong console_password) is tagged with
    # the peadm/rbac-auth-failure kind by the task and must not be retried.
    it 'fails fast without retrying on a permanent rbac auth failure', valid_cluster: true do
      allow_any_command
      allow_task('peadm::backup_classification')
      allow_task('peadm::transform_classification_groups')
      allow_task('peadm::restore_classification')
      expect_task('peadm::rbac_token')
        .error_with({ 'msg' => 'Error requesting token, bad password', 'kind' => 'peadm/rbac-auth-failure' })
        .be_called_times(1)

      result = run_plan('peadm::restore', migration_params)

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('bolt/plan-failure')
      expect(result.value.msg).to eq('Failed to obtain RBAC token, permanent failure (not retrying): Error requesting token, bad password')
    end

    # The permanent-failure check must also act on a later attempt, not just
    # the first. The message goes through peadm::sanitize_log_text, so
    # newlines are flattened in the final failure message.
    it 'stops retrying as soon as a permanent failure follows transient ones', valid_cluster: true do
      # rubocop:disable RSpec/AnyInstance
      allow_any_instance_of(Object).to receive(:sleep)
      # rubocop:enable RSpec/AnyInstance

      allow_any_command
      allow_task('peadm::backup_classification')
      allow_task('peadm::transform_classification_groups')
      allow_task('peadm::restore_classification')
      attempts = 0
      expect_task('peadm::rbac_token').be_called_times(3).return do |targets:, **|
        attempts += 1
        kind = (attempts < 3) ? 'puppetlabs.tasks/task-error' : 'peadm/rbac-auth-failure'
        Bolt::ResultSet.new(targets.map { |t| Bolt::Result.new(t, error: { 'msg' => "attempt #{attempts}\nline two", 'kind' => kind }) })
      end

      result = run_plan('peadm::restore', migration_params)

      expect(result).not_to be_ok
      expect(result.value.msg).to eq('Failed to obtain RBAC token, permanent failure (not retrying): attempt 3 line two')
    end

    # A permanent failure on the very last attempt ends the loop by reduce
    # exhaustion rather than the short-circuit, and must still be reported as
    # permanent.
    it 'reports a permanent failure on the final attempt as permanent', valid_cluster: true do
      # rubocop:disable RSpec/AnyInstance
      allow_any_instance_of(Object).to receive(:sleep)
      # rubocop:enable RSpec/AnyInstance

      allow_any_command
      allow_task('peadm::backup_classification')
      allow_task('peadm::transform_classification_groups')
      allow_task('peadm::restore_classification')
      attempts = 0
      expect_task('peadm::rbac_token').be_called_times(5).return do |targets:, **|
        attempts += 1
        kind = (attempts < 5) ? 'puppetlabs.tasks/task-error' : 'peadm/rbac-auth-failure'
        Bolt::ResultSet.new(targets.map { |t| Bolt::Result.new(t, error: { 'msg' => "attempt #{attempts}", 'kind' => kind }) })
      end

      result = run_plan('peadm::restore', migration_params)

      expect(result).not_to be_ok
      expect(result.value.msg).to eq('Failed to obtain RBAC token, permanent failure (not retrying): attempt 5')
    end

    # On a transient rbac_token failure ($rbac_token_result retry loop in
    # restore.pp) the plan retries up to $rbac_token_max_attempts (5) times,
    # sleeping 15s between attempts via ctrl::sleep, then fail_plan()s with the
    # last error once attempts are exhausted. Mutation targets: an off-by-one in
    # the `range(1, $rbac_token_max_attempts)` bound (this test's
    # be_called_times(5) pins the exact retry count), the loop silently
    # swallowing the failure instead of calling fail_plan (this test's
    # `.not_to be_ok` / message assertions), or dropping the sanitize_log_text
    # call (the newline in the stubbed message must come out flattened).
    it 'gives up and fails the plan after exhausting rbac_token retries', valid_cluster: true do
      # ctrl::sleep calls Kernel#sleep for real; stub it out so the retry
      # backoff doesn't make this example take ~60 real seconds. There's no
      # single instance to target -- it executes inside Puppet's plan
      # evaluation -- so any_instance_of is the only option here.
      # rubocop:disable RSpec/AnyInstance
      allow_any_instance_of(Object).to receive(:sleep)
      # rubocop:enable RSpec/AnyInstance

      allow_any_command
      allow_task('peadm::backup_classification')
      allow_task('peadm::transform_classification_groups')
      allow_task('peadm::restore_classification')
      expect_task('peadm::rbac_token')
        .error_with({ 'msg' => "rbac-service\nunavailable", 'kind' => 'bolt/rbac-error' })
        .be_called_times(5)

      result = run_plan('peadm::restore', migration_params)

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('bolt/plan-failure')
      expect(result.value.msg).to eq('Failed to obtain RBAC token after 5 attempts: rbac-service unavailable')
    end

    # A migration restore puts the backup on a NEW primary. The cluster
    # configuration names the hosts every later step runs on, so it must name
    # the target as the primary: one loaded from the backup (when
    # peadm::get_peadm_config fails on the target or returns no cluster
    # parameters) normally names the OLD primary, and a stale one read from
    # the target can name another host (PE-48713).
    context 'when the cluster configuration names a host as the primary' do
      let(:old_primary_config) { File.expand_path(File.join(fixtures, 'peadm_config_old_primary.json')) }

      # Answers every run_command with success and returns the names of the
      # hosts the commands ran on. Tasks are not recorded: an unexpected task
      # fails the example on its own, except the few the top-level before(:each)
      # allows on any target, which the plan runs only near its end.
      def record_command_hosts
        hosts = []
        allow_any_command.return do |targets:, **|
          hosts.concat(targets.map(&:name))
          Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'stdout' => '' }) })
        end
        hosts
      end

      def stub_backup_config(path)
        expect_out_message.with_params('Failed to get cluster configuration, loading from backup...')
        expect_out_message.with_params('Cluster configuration loaded from backup')
        expect_download('/input/file/peadm/peadm_config.json').return do |targets, _source, _destination, _params|
          Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'path' => path }) })
        end
      end

      context 'loaded from the backup because get_peadm_config failed or returned no cluster parameters' do
        let(:cluster) { JSON.parse(File.read(old_primary_config)) }

        before(:each) { stub_backup_config(old_primary_config) }

        it 'fails with a clear message before running anything on the old primary', cluster_error: true do
          expect_task('peadm::get_peadm_config').always_return({})
          hosts = record_command_hosts

          result = run_plan('peadm::restore', migration_params)

          expect(result).not_to be_ok
          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to eq(
            'restore_type=migration: the cluster configuration loaded from the backup, because peadm::get_peadm_config did not return one ' \
            'from primary (it returned no cluster parameters), names old-primary as the primary, not the target primary. ' \
            'The restore stopped before it ran anything on another host. ' \
            'The backup /input/file.tar.gz and its unpacked copy /input/file on primary hold PE secrets; ' \
            'delete them if you do not run the restore again. ' \
            'Make sure the target is a working primary (installed with peadm::install, or converted with peadm::convert) ' \
            'whose peadm::get_peadm_config names it as the primary. ' \
            'The inventory target must have primary as its name, or as its certname var with primary also set as its alias, ' \
            'spelled exactly so (Bolt names are case-sensitive), so that Bolt reaches it by that name. ' \
            'With peadm::migrate, pass that target as new_primary_host.',
          )
          expect(result.value.details).to include('config_primary' => 'old-primary', 'target' => 'primary', 'certname' => 'primary', 'config_source' => 'backup')
          expect(hosts.uniq).to eq(['primary'])
        end

        it 'says why get_peadm_config failed when the task failed', cluster_error: true do
          expect_task('peadm::get_peadm_config').error_with('kind' => 'puppetlabs.tasks/task-error', 'msg' => 'Connection refused - connect(2) for "primary" port 4433')
          hosts = record_command_hosts

          result = run_plan('peadm::restore', migration_params)

          expect(result).not_to be_ok
          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to include('did not return one from primary (Connection refused - connect(2) for "primary" port 4433), names old-primary')
          expect(hosts.uniq).to eq(['primary'])
        end

        it 'says why get_peadm_config failed when the task reported an error', cluster_error: true do
          expect_task('peadm::get_peadm_config').always_return({ 'error' => 'This is not a peadm-compatible cluster. Use peadm::convert first.' })
          hosts = record_command_hosts

          result = run_plan('peadm::restore', migration_params)

          expect(result).not_to be_ok
          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to include('did not return one from primary (This is not a peadm-compatible cluster. Use peadm::convert first.), names old-primary')
          expect(hosts.uniq).to eq(['primary'])
        end

        it 'says what get_peadm_config printed when it was not JSON', cluster_error: true do
          expect_task('peadm::get_peadm_config').always_return({ '_output' => "warning: something\nnot json" })
          hosts = record_command_hosts

          result = run_plan('peadm::restore', migration_params)

          expect(result).not_to be_ok
          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to include('did not return one from primary (warning: something not json), names old-primary')
          expect(hosts.uniq).to eq(['primary'])
        end

        # A failed task carries both; its error message says more.
        it 'prefers the task error over its output', cluster_error: true do
          expect_task('peadm::get_peadm_config').always_return({ '_error' => { 'msg' => 'the real reason' }, '_output' => 'noise' })
          record_command_hosts

          result = run_plan('peadm::restore', migration_params)

          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to include('did not return one from primary (the real reason), names old-primary')
        end

        # The fallback is meant for recovery, where the target is the primary
        # the backup was taken from, so recovery is not checked.
        it 'does not check a recovery restore' do
          expect_task('peadm::get_peadm_config').always_return({})
          hosts = record_command_hosts

          expect(run_plan('peadm::restore', recovery_params)).to be_ok
          expect(hosts).to include('old-primary')
        end

        it 'does not check a recovery-db restore' do
          expect_task('peadm::get_peadm_config').always_return({})
          hosts = record_command_hosts

          expect(run_plan('peadm::restore', recovery_db_params)).to be_ok
          expect(hosts).to include('old-primary')
        end

        it 'does not check a custom restore', cluster_error: true do
          expect_task('peadm::get_peadm_config').always_return({})
          hosts = record_command_hosts
          # The classifier-only custom restore goes on to restore the
          # classification (on the primary the backup names); stop it there.
          expect_task('peadm::restore_classification').error_with('kind' => 'test/stop-here', 'msg' => 'stop here')

          result = run_plan('peadm::restore', classifier_only_params)

          expect(result.value.kind).to eq('bolt/run-failure')
          expect(result.value.msg).to include('peadm::restore_classification')
          expect(hosts).to include('old-primary')
        end
      end

      # A primary rebuilt under the same certname: the backup's configuration
      # names the target, so the migration restore goes on with it.
      context 'loaded from the backup, naming the target' do
        let(:cluster) { JSON.parse(File.read(File.join(fixtures, 'peadm_config.json'))) }

        before(:each) { stub_backup_config(File.expand_path(File.join(fixtures, 'peadm_config.json'))) }

        it 'carries on past the check', cluster_error: true do
          expect_task('peadm::get_peadm_config').always_return({})
          record_command_hosts
          # The first task after the check (migration restores the
          # classification); stop the plan there.
          expect_task('peadm::backup_classification').error_with('kind' => 'test/stop-here', 'msg' => 'stop here')

          result = run_plan('peadm::restore', migration_params)

          expect(result.value.kind).to eq('bolt/run-failure')
          expect(result.value.msg).to include('peadm::backup_classification')
        end
      end

      context 'read from the target (a stale configuration)' do
        let(:cluster) { { 'params' => { 'primary_host' => 'old-primary', 'primary_postgresql_host' => 'postgres' } } }

        it 'fails before running anything on the old primary', valid_cluster: true, cluster_error: true do
          hosts = record_command_hosts

          result = run_plan('peadm::restore', migration_params)

          expect(result).not_to be_ok
          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to include('the cluster configuration read from primary names old-primary as the primary, not the target primary.')
          expect(result.value.msg).to include("If old-primary is the target's PE certname, correct the target's certname var in the inventory instead.")
          expect(result.value.details).to include('config_source' => 'target')
          expect(hosts.uniq).to eq(['primary'])
        end
      end

      context 'without a primary_host' do
        let(:cluster) { { 'params' => { 'primary_postgresql_host' => 'postgres' } } }

        it 'fails before running anything else', valid_cluster: true, cluster_error: true do
          hosts = record_command_hosts

          result = run_plan('peadm::restore', migration_params)

          expect(result).not_to be_ok
          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to include('names no host as the primary, not the target primary.')
          expect(hosts.uniq).to eq(['primary'])
        end
      end

      # Bolt resolves the name to the target, but the configuration records
      # certnames, and the target's certname is primary.example.com: this
      # configuration names a different host as the primary.
      context 'by the Bolt name of a target whose certname differs' do
        let(:cluster) { { 'params' => { 'primary_host' => 'primary', 'primary_postgresql_host' => 'postgres' } } }
        let(:inventory_data) do
          { 'targets' => [{ 'name' => 'primary', 'vars' => { 'certname' => 'primary.example.com' } }] }
        end

        it 'fails because the name is not the certname', valid_cluster: true, cluster_error: true do
          hosts = record_command_hosts

          result = run_plan('peadm::restore', migration_params)

          expect(result).not_to be_ok
          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to include('names primary as the primary, not the target primary.example.com.')
          expect(result.value.details).to include('config_primary' => 'primary', 'target' => 'primary', 'certname' => 'primary.example.com')
          expect(hosts.uniq).to eq(['primary'])
        end
      end

      # Bolt looks names up case-sensitively: the configuration's lowercase
      # certname is not the inventory's mixed-case target.
      context 'by a certname that differs from the inventory name only in case' do
        let(:cluster) { { 'params' => { 'primary_host' => 'primary.example.com', 'primary_postgresql_host' => 'postgres' } } }
        let(:inventory_data) { { 'targets' => [{ 'name' => 'Primary.example.com' }] } }

        it 'fails because Bolt does not reach that name as the target', valid_cluster: true, cluster_error: true do
          hosts = record_command_hosts

          result = run_plan('peadm::restore', migration_params.merge('targets' => 'Primary.example.com'))

          expect(result).not_to be_ok
          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to include('but Bolt does not reach primary.example.com as the target Primary.example.com. The restore stopped')
          # The advice names the spelling the configuration uses.
          expect(result.value.msg).to include('must have primary.example.com as its name')
          expect(hosts.uniq).to eq(['Primary.example.com'])
        end
      end

      # The later steps reach the primary by the name in the configuration, so
      # that name must be the target's certname (its name, or its certname var)
      # and Bolt must resolve it to the target.
      context 'by an FQDN the target is not given by' do
        let(:cluster) { { 'params' => { 'primary_host' => 'primary.example.com', 'primary_postgresql_host' => 'postgres' } } }

        it 'fails and says to give the target by its certname', valid_cluster: true, cluster_error: true do
          hosts = record_command_hosts

          result = run_plan('peadm::restore', migration_params)

          expect(result).not_to be_ok
          expect(result.value.kind).to eq('peadm/migration-target-mismatch')
          expect(result.value.msg).to include('names primary.example.com as the primary, not the target primary.', 'as its name, or as its certname var')
          expect(hosts.uniq).to eq(['primary'])
        end

        # The certname matches, but the later steps would reach
        # primary.example.com as a separate target, not the inventory's primary.
        context 'that is only the certname var of the target' do
          let(:inventory_data) do
            { 'targets' => [{ 'name' => 'primary', 'vars' => { 'certname' => 'primary.example.com' } }] }
          end

          it 'fails and says Bolt does not reach that name as the target', valid_cluster: true, cluster_error: true do
            hosts = record_command_hosts

            result = run_plan('peadm::restore', migration_params)

            expect(result).not_to be_ok
            expect(result.value.kind).to eq('peadm/migration-target-mismatch')
            expect(result.value.msg).to include(
              "names primary.example.com as the primary, which matches the target's certname primary.example.com, but Bolt does not reach " \
              'primary.example.com as the target primary. The restore stopped',
            )
            # Only the inventory advice applies: the configuration does name the target.
            expect(result.value.msg).not_to include('working primary')
            expect(result.value.msg).to include('must have primary.example.com as its name, or as its certname var with primary.example.com also set as its alias')
            expect(hosts.uniq).to eq(['primary'])
          end
        end

        context 'that is the certname var and an alias of the target' do
          let(:inventory_data) do
            { 'targets' => [{ 'name' => 'primary', 'alias' => ['primary.example.com'], 'vars' => { 'certname' => 'primary.example.com' } }] }
          end

          it 'carries on past the check, on the inventory target', valid_cluster: true, cluster_error: true do
            hosts = record_command_hosts
            # The first task after the check; stop the plan there.
            expect_task('peadm::backup_classification').error_with('kind' => 'test/stop-here', 'msg' => 'stop here')

            result = run_plan('peadm::restore', migration_params)

            expect(result.value.kind).to eq('bolt/run-failure')
            expect(result.value.msg).to include('peadm::backup_classification')
            # The alias resolves to the inventory target, not to a new target named primary.example.com.
            expect(hosts.uniq).to eq(['primary'])
          end
        end
      end
    end

    # A migration restore needs console_password for the peadm::rbac_token
    # step near its end, after it has stopped services and restored the
    # databases, so a missing or blank password must fail the plan before it
    # touches the target.
    [nil, '', "  \n"].each do |password|
      it "fails before changing anything when console_password is #{password.inspect}", fails_on_params: true do
        params = migration_params.merge('console_password' => password).compact
        expect_command("umask 0077   && cd /input   && tar -xzf /input/file.tar.gz\n").not_be_called
        expect_task('peadm::get_peadm_config').not_be_called

        result = run_plan('peadm::restore', params)

        expect(result).not_to be_ok
        expect(result.value.kind).to eq('peadm/missing-console-password')
        expect(result.value.msg).to include('console_password', 'restore_type=migration')
      end
    end
  end

  # XL topology: primary_postgresql_host and replica_postgresql_host are
  # distinct hosts (restore.pp ~79-88). Every other test in this file only
  # sets primary_postgresql_host, so $puppetdb_postgresql_targets always
  # happens to equal [$primary_target] and would never catch a mutation that
  # dropped/short-circuited the replica branch of the ternary. Here both are
  # set, so the puppetdb restore commands must run against both hosts.
  context 'with a primary and a separate replica PostgreSQL host (XL topology)' do
    let(:cluster) do
      {
        'params' => {
          # peadm::assert_supported_architecture only recognizes a separate
          # replica_postgresql_host as part of the "Extra Large with DR"
          # architecture, which also requires replica_host to be set.
          'primary_host'            => 'primary',
          'replica_host'            => 'replica',
          'primary_postgresql_host' => 'postgres',
          'replica_postgresql_host' => 'postgres-replica',
        },
      }
    end

    it 'restores puppetdb against both the primary and replica PostgreSQL hosts', valid_cluster: true do
      allow_any_command
      expect_task('peadm::get_psql_version')
        .with_targets(['postgres', 'postgres-replica'])
        .always_return({ 'version' => psql_version })

      # If $puppetdb_postgresql_targets only ever resolved to the primary
      # host, this command would be issued against ['postgres'] alone and
      # this target-scoped expectation would go unmatched (unmet expectation,
      # not merely a false negative), failing the example.
      expect_command("su - pe-postgres -s /bin/bash -c   \"/opt/puppetlabs/server/bin/psql      --tuples-only      -d 'pe-puppetdb'      -c 'DROP SCHEMA IF EXISTS pglogical CASCADE;'\"\n")
        .with_targets(['postgres', 'postgres-replica'])
        .be_called_times(2)

      expect(run_plan('peadm::restore', recovery_db_params)).to be_ok
    end
  end

  # Custom-restore ca/code/config are three independent `if`s (restore.pp
  # ~143, 155, 166). The existing classifier-only test sets all three false,
  # so none of the three run_command bodies has ever executed in this file.
  # Each of the following isolates exactly one flag and asserts that its
  # run_command fires while the other two's do not, catching a mutation that
  # merges two branches, or drops/inverts one of the three `if` guards.
  context 'custom restore with a single ca/code/config flag set' do
    let(:isolated_restore_flag) do
      ->(flag) do
        {
          'targets'      => 'primary',
          'input_file'   => backup_tarball,
          'restore_type' => 'custom',
          'restore'      => {
            'activity'     => false,
            'ca'           => false,
            'classifier'   => false,
            'code'         => false,
            'config'       => false,
            'orchestrator' => false,
            'puppetdb'     => false,
            'rbac'         => false,
          }.merge(flag => true),
        }
      end
    end
    let(:ca_command) { "/opt/puppetlabs/bin/puppet-backup restore   --scope=certs   --tempdir=/input/file   --force   /input/file/ca/pe_backup-*tgz\n" }
    let(:code_command) { "/opt/puppetlabs/bin/puppet-backup restore   --scope=code   --tempdir=/input/file   --force   /input/file/code/pe_backup-*tgz\n" }
    let(:config_command) { "/opt/puppetlabs/bin/puppet-backup restore   --scope=config   --tempdir=/input/file   --force   /input/file/config/pe_backup-*tgz\n" }

    before(:each) do
      expect_command("umask 0077   && cd /input   && tar -xzf /input/file.tar.gz\n")
      expect_command("systemctl stop pe-console-services pe-nginx pxp-agent pe-puppetserver                pe-orchestration-services puppet pe-puppetdb\n")
      expect_command(app_services_stop_command).be_called_times(2)
      expect_command("test -f /input/file/rbac/secrets/keys.json   && cp -rp /input/file/rbac/secrets/keys.json /etc/puppetlabs/console-services/conf.d/secrets/   || echo secret ldap key doesnt exist\n")
      expect_command("/opt/puppetlabs/bin/puppet-infrastructure configure --no-recover\n")
    end

    it 'restores only ca/certs when recovery_opts.ca is the only flag set', valid_cluster: true do
      # PE-47558: with ca => true and config => false, restore.pp probes for a
      # pe-ca dump + database-backed CA before the certs restore. This
      # fixture's backup has neither, so report 'skip' -- this test covers the
      # pre-existing ca/code/config isolation, not the new ca-database path.
      expect_command("test -d /input/file/ca/pe-ca.dump.d   && grep -v '^[[:space:]]*#' /etc/puppetlabs/puppetserver/bootstrap.cfg     | grep -q '^[[:space:]]*puppetlabs.services.ca.database-storage-service/'   && echo restore || echo skip\n")
        .always_return('stdout' => 'skip')
      expect_command(ca_command)
      expect_command(code_command).not_be_called
      expect_command(config_command).not_be_called

      expect(run_plan('peadm::restore', isolated_restore_flag.call('ca'))).to be_ok
    end

    it 'restores only code when recovery_opts.code is the only flag set', valid_cluster: true do
      expect_command(ca_command).not_be_called
      expect_command(code_command)
      expect_command(config_command).not_be_called

      expect(run_plan('peadm::restore', isolated_restore_flag.call('code'))).to be_ok
    end

    it 'restores only config when recovery_opts.config is the only flag set', valid_cluster: true do
      expect_command(ca_command).not_be_called
      expect_command(code_command).not_be_called
      expect_command(config_command)

      expect(run_plan('peadm::restore', isolated_restore_flag.call('config'))).to be_ok
    end
  end

  # Orchestrator secret-key copy (restore.pp ~206-211) is gated on
  # recovery_opts.orchestrator and has never been exercised: the existing
  # classifier-only test sets orchestrator => false. Mutation target: deleting
  # the `if getvar('recovery_opts.orchestrator')` guard (so secrets are never
  # copied), or breaking the cp source/destination paths.
  context 'custom restore with only the orchestrator flag set' do
    let(:orchestrator_only_params) do
      {
        'targets'      => 'primary',
        'input_file'   => backup_tarball,
        'restore_type' => 'custom',
        'restore'      => {
          'activity'     => false,
          'ca'           => false,
          'classifier'   => false,
          'code'         => false,
          'config'       => false,
          'orchestrator' => true,
          'puppetdb'     => false,
          'rbac'         => false,
        },
      }
    end

    it 'copies orchestrator secret keys into place', valid_cluster: true do
      allow_any_command

      expect_command("cp -rp /input/file/orchestrator/secrets/* /etc/puppetlabs/orchestration-services/conf.d/secrets/ \n")

      expect(run_plan('peadm::restore', orchestrator_only_params)).to be_ok
    end
  end
end
