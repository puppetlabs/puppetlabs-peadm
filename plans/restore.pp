# @summary Restore puppet primary configuration
#
# @param targets This should be the primary puppetserver for the puppet cluster
# @param restore_type Choose from `recovery`, `recovery-db`, `custom` and `migration`.
#   `migration` restores onto a new primary: the plan fails if the cluster configuration does not name the target (its certname) as the primary,
#   or names it by a name Bolt does not resolve to the target.
# @param restore A hash of custom restore options. With `restore_type=custom` the options you leave out default to the values of the peadm::recovery_opts_all() function
#   (everything on); `recovery` and `migration` ignore it and use peadm::recovery_opts_default() or peadm::migration_opts_default(), and `recovery-db` restores only puppetdb
# @param input_file The file containing the backup to restore from
# @param console_password
#   The console admin password of the primary the backup was taken from.
#   Required when restore_type is `migration`: that restore puts the backed-up
#   RBAC database in place and then requests an RBAC token with this password.
#   The other restore types don't use it.
# @example 
#   bolt plan run peadm::restore -t primary1.example.com input_file=/tmp/peadm-backup.tar.gz
#
plan peadm::restore (
  # This plan should be run on the primary server
  Peadm::SingleTargetSpec $targets,

  # restore type determines the restore options
  Enum['recovery', 'recovery-db', 'custom', 'migration'] $restore_type = 'recovery',

  # Which data to restore
  Peadm::Recovery_opts $restore = {},

  # Path to the recovery tarball
  Pattern[/.*\.tar\.gz$/] $input_file,

  # Console admin password of the backed-up primary (required for migration)
  Optional[String] $console_password = undef,
) {
  peadm::assert_supported_bolt_version()

  # A migration restore always restores PuppetDB (peadm::migration_opts_default),
  # so it requests an RBAC token with console_password near the end of the run,
  # after the classification, certificates and databases have been replaced.
  # Check the password before changing anything on the target.
  if $restore_type == 'migration' and $console_password !~ Pattern[/\S/] {
    fail_plan(
      "console_password is required with restore_type=migration: pass the backed-up primary's console admin password, which the restore uses to request an RBAC token",
      'peadm/missing-console-password',
    )
  }

  $recovery_directory = "${dirname($input_file)}/${basename($input_file, '.tar.gz')}"
# lint:ignore:strict_indent
  run_command(@("CMD"/L), $targets)
    umask 0077 \
      && cd ${shellquote(dirname($recovery_directory))} \
      && tar -xzf ${shellquote($input_file)}
    | CMD
# lint:endignore

  # try to load the cluster configuration by running peadm::get_peadm_config, but allow for errors to happen
  $_cluster = run_task('peadm::get_peadm_config', $targets, { '_catch_errors' => true }).first.value

  $cluster_from_backup = ($_cluster == undef or getvar('_cluster.params') == undef)

  if $cluster_from_backup {
    # failed to get cluster config, load from backup
    out::message('Failed to get cluster configuration, loading from backup...')
    $result = download_file("${recovery_directory}/peadm/peadm_config.json", 'peadm_config.json', $targets).first.value
    $cluster = loadjson(getvar('result.path'))
    out::message('Cluster configuration loaded from backup')
  } else {
    $cluster = $_cluster
  }

  out::message("cluster: ${cluster}")

  $error = getvar('cluster.error')
  if $error {
    fail_plan($error)
  }

  # A migration restore runs on a new primary, but the later steps run on the
  # hosts the cluster configuration names, reaching the primary by its name
  # there. A configuration loaded from the backup (when peadm::get_peadm_config
  # fails on the target or returns no cluster parameters) normally names the
  # old primary, and a stale one on the target can name another host. Before
  # anything runs on the configured primary, refuse a configuration whose
  # primary is not the target's certname (its certname var, or its name) or is
  # a name Bolt does not resolve to the target. Only the primary is checked:
  # the other hosts the configuration names are used as they are. The other
  # restore types are expected to restore onto the primary the backup was taken
  # from, which is what the fallback is for. (PE-48713)
  if $restore_type == 'migration' {
    $migration_target = get_target($targets)
    $target_certname = $migration_target.peadm::certname()
    $config_primary = getvar('cluster.params.primary_host')
    $names_target = $config_primary == $target_certname
    # Compare the Targets: Bolt resolves names case-sensitively, while == on Strings ignores case.
    unless $names_target and get_target($config_primary) == $migration_target {
      if $cluster_from_backup {
        $config_failure = peadm::sanitize_log_text(
          pick(getvar('_cluster._error.msg'), getvar('_cluster.error'), getvar('_cluster._output'), 'it returned no cluster parameters'),
          300,
        )
        $config_text = "loaded from the backup, because peadm::get_peadm_config did not return one from ${target_certname} (${config_failure}),"
        $config_origin = 'backup'
      } else {
        $config_text = "read from ${target_certname}"
        $config_origin = 'target'
      }
# lint:ignore:strict_indent
      # In the names-target case, the spelling the configuration uses is the one Bolt must find.
      $fix_name = $names_target ? {
        true    => $config_primary,
        default => $target_certname,
      }
      $inventory_fix = @("FIX"/L)
        The inventory target must have ${fix_name} as its name, or as its certname var with ${fix_name} also set as its alias, \
        spelled exactly so (Bolt names are case-sensitive), so that Bolt reaches it by that name \
        (with peadm::migrate, pass that target as new_primary_host).
        |- FIX
# lint:endignore
      if $names_target {
        $mismatch_text = "names ${config_primary} as the primary, which matches the target's certname ${target_certname}, but Bolt does not reach ${config_primary} as the target ${migration_target.name}."
        $remedy = $inventory_fix
      } else {
        $mismatch_text = "names ${pick($config_primary, 'no host')} as the primary, not the target ${target_certname}."
        # Read from the target, the configuration names the target's real PE
        # certname, so a wrong certname var in the inventory is a likely cause.
        $certname_var_hint = $cluster_from_backup ? {
          true    => '',
          default => " If ${pick($config_primary, 'no host')} is the target's PE certname, correct the target's certname var in the inventory instead.",
        }
        $remedy = "Make sure the target is a working primary (installed with peadm::install, or converted with peadm::convert) whose peadm::get_peadm_config names it as the primary.${certname_var_hint} ${inventory_fix}"
      }
# lint:ignore:strict_indent
      fail_plan(@("MSG"/L), 'peadm/migration-target-mismatch', { 'config_primary' => $config_primary, 'target' => $migration_target.name, 'certname' => $target_certname, 'config_source' => $config_origin })
        restore_type=migration: the cluster configuration ${config_text} ${mismatch_text} \
        The restore stopped before it ran anything on another host. \
        The backup ${input_file} and its unpacked copy ${recovery_directory} on ${migration_target.name} hold PE secrets; \
        delete them if you do not run the restore again. \
        ${remedy}
        |- MSG
# lint:endignore
    }
  }

  $arch = peadm::assert_supported_architecture(
    getvar('cluster.params.primary_host'),
    getvar('cluster.params.replica_host'),
    getvar('cluster.params.primary_postgresql_host'),
    getvar('cluster.params.replica_postgresql_host'),
    getvar('cluster.params.compiler_hosts'),
  )

  $recovery_opts = $restore_type? {
    'recovery'     => peadm::recovery_opts_default(),
    'recovery-db'  => { 'puppetdb' => true, },
    'migration'    => peadm::migration_opts_default(),
    'custom'       => peadm::recovery_opts_all() + $restore,
  }

  $primary_target   = peadm::get_targets(getvar('cluster.params.primary_host'), 1)
  $replica_target   = peadm::get_targets(getvar('cluster.params.replica_host'), 1)
  $compiler_targets = peadm::get_targets(getvar('cluster.params.compiler_hosts'))

  # The PE version of the target, which decides which app databases it has. The
  # cluster configuration read from the target has it. A cluster configuration
  # loaded from the backup describes the source cluster, so its version is not
  # used: read the target's own version instead (the file peadm::get_peadm_config
  # reads). Only the restore types that handle app databases need it.
  if $cluster_from_backup and $restore_type in ['migration', 'custom'] {
    $target_pe_build = run_command('cat /opt/puppetlabs/server/pe_build 2>/dev/null || true', $primary_target).first['stdout'].strip
    $target_pe_version = $target_pe_build ? {
      ''      => undef,
      default => $target_pe_build,
    }
  } elsif $cluster_from_backup {
    $target_pe_version = undef
  } else {
    $target_pe_version = getvar('cluster.pe_version')
  }

  # Determine the array of targets to which the PuppetDB PostgreSQL database
  # should be restored to. This could be as simple as just the primary server,
  # or it could be two separate PostgreSQL servers.
  $puppetdb_postgresql_targets = peadm::flatten_compact([
      getvar('cluster.params.primary_postgresql_host') ? {
        undef   => $primary_target,
        default => peadm::get_targets(getvar('cluster.params.primary_postgresql_host'), 1),
      },
      getvar('cluster.params.replica_postgresql_host') ? {
        undef   => $replica_target,
        default => peadm::get_targets(getvar('cluster.params.replica_postgresql_host'), 1),
      },
  ])

  $puppetdb_targets = peadm::flatten_compact([
      $primary_target,
      $replica_target,
      $compiler_targets,
  ])

  # Map of recovery option name to array of database hosts to restore the
  # relevant .dump content to.
  #
  # With a database-backed CA the certs-scope restore only puts the old CA
  # files (ssl/, puppetserver/ca/ incl. the key passphrase) on disk. If peadm::backup
  # also dumped the pe-ca database, restore it too, so the files and database
  # are a matching pair. Needs the dump in the backup and a database-backed CA
  # on this primary. (PE-47558)
  if getvar('recovery_opts.ca') and !getvar('recovery_opts.config') {
# lint:ignore:strict_indent
    $ca_restore_check = run_command(@("CMD"/L), $primary_target).first['stdout'].chomp
      test -d ${shellquote($recovery_directory)}/ca/pe-ca.dump.d \
        && grep -v '^[[:space:]]*#' /etc/puppetlabs/puppetserver/bootstrap.cfg \
          | grep -q '^[[:space:]]*puppetlabs.services.ca.database-storage-service/' \
        && echo restore || echo skip
      | CMD
# lint:endignore
  } else {
    $ca_restore_check = 'skip'
  }

  # The app databases (hac, patching, ...) that exist for the PE version of the
  # target and are selected in recovery_opts (names from peadm::app_db_opts).
  # When the target's PE version is unknown there are none. That is warned about
  # when app databases were asked for: peadm::app_db_opts('9999.0.0') lists every
  # app database option, as the newest version has all of them.
  $selected_app_dbs = peadm::app_db_opts($target_pe_version).filter |$key| {
    $recovery_opts[$key] == true
  }

  # Only restore an app database whose dump is in the backup (backups made
  # before PE-47071 have none) and which exists on the target. Both are checked
  # here, before any service is stopped, because the restore loop below drops
  # schemas and fails on a missing database. The probe and the listing are skipped
  # when none are selected: the probe would have no command to run, and the
  # listing would go unused.
  if $selected_app_dbs.empty {
    $app_dbs_to_restore = []
    $app_dbs_requested = peadm::app_db_opts('9999.0.0').any |$key| { $recovery_opts[$key] == true }
    if $app_dbs_requested and !peadm::pe_version_known($target_pe_version) {
      out::message('Warning: the PE version of the target could not be determined (/opt/puppetlabs/server/pe_build is missing, empty or not a version), so the app databases are not restored separately')
    }
  } else {
# lint:ignore:strict_indent
    $app_db_probe = $selected_app_dbs.map |$key| {
      "(test -d ${shellquote($recovery_directory)}/${key}/pe-${key}.dump.d && echo ${key}) || true"
    }.join('; ')
    # tokens that are not a selected key (such as an empty one) are dropped
    $app_dbs_in_backup = run_command($app_db_probe, $primary_target).first['stdout'].split(/\s+/).filter |$key| {
      $key in $selected_app_dbs
    }
    $app_dbs_not_in_backup = $selected_app_dbs - $app_dbs_in_backup
    unless $app_dbs_not_in_backup.empty {
      out::message("Warning: not restoring the app databases ${app_dbs_not_in_backup.join(', ')}: their dumps are not in the backup")
    }

    $target_databases_listing = run_command(@("CMD"/L), $primary_target).first['stdout']
      su - pe-postgres -s /bin/bash -c "/opt/puppetlabs/server/bin/psql -lqt"
      | CMD
# lint:endignore
    # one line per database: "name | owner | encoding | ..."
    $target_databases = $target_databases_listing.split(/\n/).map |$line| {
      regsubst($line, /\|.*$/, '').strip
    }
    $app_dbs_not_on_target = $app_dbs_in_backup.filter |$key| { !("pe-${key}" in $target_databases) }
    unless $app_dbs_not_on_target.empty {
      out::message("Warning: not restoring the app databases ${app_dbs_not_on_target.join(', ')}: they do not exist on the target")
    }
    $app_dbs_to_restore = $app_dbs_in_backup - $app_dbs_not_on_target
  }

  $restore_databases = ({
      'orchestrator' => [$primary_target],
      'activity'     => [$primary_target],
      'rbac'         => [$primary_target],
      'puppetdb'     => $puppetdb_postgresql_targets,
  } + Hash($app_dbs_to_restore.map |$key| { [$key, [$primary_target]] })).filter |$key,$_| {
    $recovery_opts[$key] == true
  }

  if getvar('recovery_opts.classifier') {
    if $restore_type == 'migration' {
      out::message('# Migrating classification')
      run_task('peadm::backup_classification', $primary_target,
        directory => $recovery_directory
      )

      run_task('peadm::transform_classification_groups', $primary_target,
        source_directory  => "${recovery_directory}/classifier",
        working_directory => $recovery_directory
      )

      run_task('peadm::restore_classification', $primary_target,
        classification_file => "${recovery_directory}/transformed_classification.json",
      )
    } else {
      run_task('peadm::restore_classification', $primary_target,
        classification_file => "${recovery_directory}/classifier/classification_backup.json",
      )
    }
  }

  if $restore_type == 'recovery' {
    out::message('# Restoring ca, certs, code and config for recovery')
  # lint:ignore:strict_indent
      run_command(@("CMD"/L), $primary_target)
        /opt/puppetlabs/bin/puppet-backup restore \
          --scope=certs,code,config \
          --tempdir=${shellquote($recovery_directory)} \
          --force \
          ${shellquote($recovery_directory)}/recovery/pe_backup-*tgz
        | CMD
  # lint:endignore
  } elsif $restore_type == 'recovery-db' {
    out::message('# Restoring primary database for recovery')
  } else {
    if $ca_restore_check == 'restore' {
      # Restore the pe-ca database BEFORE the certs scope. The certs restore ends
      # with a configure run that needs the CA files on disk and the CA database
      # to be the same CA, otherwise it fails with "The CRL issued by ... is
      # missing" (PE-47558).
      out::message('# Restoring database pe-ca (before certs)')
      # Stop the agent first: a background agent run (e.g. left over from
      # peadm::install) restarts pe-puppetserver and cancels the stop job
      # ("Job for pe-puppetserver.service canceled").
      run_command(@("CMD"/L), $primary_target)
        systemctl stop puppet.service && systemctl stop pe-puppetserver
        | CMD
# lint:ignore:140chars
      run_command(@("CMD"/L), $primary_target)
        su - pe-postgres -s /bin/bash -c \
          "/opt/puppetlabs/server/bin/psql -d 'pe-ca' \
             -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public; ALTER SCHEMA public OWNER TO pg_database_owner; GRANT USAGE ON SCHEMA public TO PUBLIC; ALTER USER \"pe-ca\" WITH SUPERUSER;'"
        | CMD
# lint:endignore
      run_command(@("CMD"/L), $primary_target)
        /opt/puppetlabs/server/bin/pg_restore \
          -j 4 \
          -d "sslmode=verify-ca \
              host=${shellquote($primary_target.peadm::certname())} \
              sslcert=/etc/puppetlabs/puppetdb/ssl/${shellquote($primary_target.peadm::certname())}.cert.pem \
              sslkey=/etc/puppetlabs/puppetdb/ssl/${shellquote($primary_target.peadm::certname())}.private_key.pem \
              sslrootcert=/etc/puppetlabs/puppet/ssl/certs/ca.pem \
              dbname=pe-ca \
              user=pe-ca" \
          -Fd ${shellquote($recovery_directory)}/ca/pe-ca.dump.d
        | CMD
      run_command(@("CMD"/L), $primary_target)
        su - pe-postgres -s /bin/bash -c \
          "/opt/puppetlabs/server/bin/psql -d 'pe-ca' -c 'ALTER USER \"pe-ca\" WITH NOSUPERUSER;'"
        | CMD
      # A pe-ca dump from a cluster with a replica carries the pglogical schema
      # and extension. Drop them as done for the other restored databases,
      # otherwise the CA migration service fails to initialise the database
      # ("current database is not configured as pglogical node").
      run_command(@("CMD"/L), $primary_target)
        su - pe-postgres -s /bin/bash -c \
          "/opt/puppetlabs/server/bin/psql -d 'pe-ca' \
             -c 'DROP SCHEMA IF EXISTS pglogical CASCADE;' \
             -c 'DROP EXTENSION IF EXISTS pglogical CASCADE;'"
        | CMD
    }

    if getvar('recovery_opts.ca') {
      out::message('# Restoring ca and ssl certificates')
  # lint:ignore:strict_indent
      # The result and its Error stay local to the lambda: apply() below passes
      # every plan variable to the catalog, and an Error value can't be
      # serialized into it.
      with(run_command(@("CMD"/L), $primary_target, { '_catch_errors' => true })) |$certs_restore| {
        /opt/puppetlabs/bin/puppet-backup restore \
          --scope=certs \
          --tempdir=${shellquote($recovery_directory)} \
          --force \
          ${shellquote($recovery_directory)}/ca/pe_backup-*tgz
        | CMD
        unless $certs_restore.ok {
          # Bolt's error message is only "The command failed with exit code N";
          # the reason is in puppet-backup's own output. Make it a single valid
          # UTF-8 line without colour codes, so it can be matched and reported.
          $certs_restore_output = regsubst(peadm::sanitize_log_text(
            "${certs_restore.first.value['stdout']} ${certs_restore.first.value['stderr']}", 1048576
          ), /\e\[[0-9;]*m/, '', 'G').strip
          $certs_restore_detail = $certs_restore_output.length > 600 ? {
            true    => "...${certs_restore_output[-600, 600]}",
            default => $certs_restore_output,
          }

          # From puppetserver-ca 2.8.9 (PE 2025.12.2 / 2026.0.2), `puppetserver ca
          # generate --ca-client` on a database-backed CA signs through the CA
          # database with psql (sslmode=verify-full, sslrootcert=ssl/certs/ca.pem).
          # The certs restore's last step, `puppet-infrastructure configure`, uses
          # it to issue this primary's host certificate after it has already put
          # the backup's CA on disk, while PostgreSQL still presents this host's
          # certificate from the CA being replaced (a restore onto a new primary).
          # The TLS check fails and no host certificate is issued. puppet-backup's
          # own pre-checks refuse a database-CA backup unless bootstrap.cfg names
          # the database service, so that can't be changed beforehand. Instead,
          # re-run that last step with the database CA storage service commented
          # out of bootstrap.cfg: the host certificate is then signed from the
          # restored CA files, as before 2.8.9. puppet-backup leaves the agent
          # disabled when it fails, so enable it first.
          #
          # That configure run (and the `configure --no-recover` below) writes
          # bootstrap.cfg for the filesystem backend, because the database
          # backend setting isn't in user_data.conf yet. The puppet_runonce below
          # applies the classification's ca_storage_backend and puts it back on
          # the database backend, and the `ca storage --import` after it records
          # the new certificate in the CA database. If any step of the script
          # fails, bootstrap.cfg is put back as it was, so a re-run still
          # detects the database CA.
          #
          # TODO PE-48630: remove once puppetserver-ca can sign offline during a
          # restore onto a host whose PostgreSQL certificate is from another CA.
          if $ca_restore_check == 'restore' and $certs_restore_output =~ /Cannot sign offline with the CA database's signer/ {
            out::message('# The certs restore could not sign through the CA database; configuring again with the restored CA files')
            out::message("puppet-backup reported: ${certs_restore_detail}")
            run_command(@("CMD"/L$), $primary_target)
              set -eu
              bootstrap=/etc/puppetlabs/puppetserver/bootstrap.cfg
              /opt/puppetlabs/bin/puppet agent --enable
              cp -p "\$bootstrap" "\$bootstrap.peadm-restore"
              # Any failure from here on puts bootstrap.cfg back as it was.
              trap 'mv -f "\$bootstrap.peadm-restore" "\$bootstrap"; echo "\$bootstrap was put back" >&2' EXIT
              sed -i 's|^\([[:space:]]*puppetlabs\.services\.ca\.database-storage-service/\)|# peadm-restore: \1|' "\$bootstrap"
              if ! grep -q '^# peadm-restore: ' "\$bootstrap"; then
                echo "Could not comment the database CA storage service out of \$bootstrap" >&2
                exit 1
              fi
              rc=0
              /opt/puppetlabs/bin/puppet-infrastructure configure \
                --detailed-exitcodes --no-noop --no-recover \
                --pe-environment "\$(/opt/puppetlabs/bin/puppet config print environment)" || rc=\$?
              if [ "\$rc" -ne 0 ] && [ "\$rc" -ne 2 ]; then
                echo "puppet-infrastructure configure exited \$rc" >&2
                exit "\$rc"
              fi
              hostcert="\$(/opt/puppetlabs/bin/puppet config print hostcert)"
              if [ ! -s "\$hostcert" ]; then
                echo "puppet-infrastructure configure succeeded but issued no host certificate (\$hostcert)" >&2
                exit 1
              fi
              trap - EXIT
              rm -f "\$bootstrap.peadm-restore"
              | CMD
          } else {
            fail_plan(
              "Restoring the ca and ssl certificates failed on ${primary_target.peadm::certname()}: ${certs_restore_detail}",
              $certs_restore.first.error.kind,
              { 'exit_code' => $certs_restore.first.value['exit_code'] },
            )
          }
        }
      }
    }

    if getvar('recovery_opts.code') {
      out::message('# Restoring code')
      run_command(@("CMD"/L), $primary_target)
        /opt/puppetlabs/bin/puppet-backup restore \
          --scope=code \
          --tempdir=${shellquote($recovery_directory)} \
          --force \
          ${shellquote($recovery_directory)}/code/pe_backup-*tgz
        | CMD
    }

    if getvar('recovery_opts.config') {
      out::message('# Restoring config')
      run_command(@("CMD"/L), $primary_target)
        /opt/puppetlabs/bin/puppet-backup restore \
          --scope=config \
          --tempdir=${shellquote($recovery_directory)} \
          --force \
          ${shellquote($recovery_directory)}/config/pe_backup-*tgz
        | CMD
    }
  }
  # Use PuppetDB's /pdb/admin/v1/archive API to SAVE data currently in PuppetDB.
  # Otherwise we'll completely lose it if/when we restore.
  # TODO: consider adding a heuristic to skip when innappropriate due to size
  #       or other factors.
  if getvar('recovery_opts.puppetdb') and $restore_type == 'migration' {
    out::message('# Exporting puppetdb')
    run_command(@("CMD"/L), $primary_target)
      /opt/puppetlabs/bin/puppet-db export \
        --cert=$(/opt/puppetlabs/bin/puppet config print hostcert) \
        --key=$(/opt/puppetlabs/bin/puppet config print hostprivkey) \
        ${shellquote($recovery_directory)}/puppetdb-archive.bin
      | CMD
  }

  ## shutdown services
  run_command(@("CMD"/L), $primary_target)
    systemctl stop pe-console-services pe-nginx pxp-agent pe-puppetserver \
                   pe-orchestration-services puppet pe-puppetdb
    | CMD

  # Restore secrets/keys.json if it exists
  out::message('# Restoring ldap secret key if it exists')
  run_command(@("CMD"/L), $primary_target)
    test -f ${shellquote($recovery_directory)}/rbac/secrets/keys.json \
      && cp -rp ${shellquote($recovery_directory)}/rbac/secrets/keys.json /etc/puppetlabs/console-services/conf.d/secrets/ \
      || echo secret ldap key doesnt exist
    | CMD
# lint:ignore:140chars
  # IF restoring orchestrator restore the secrets to /etc/puppetlabs/orchestration-services/conf.d/secrets/
  if getvar('recovery_opts.orchestrator') {
    out::message('# Restoring orchestrator secret keys')
    run_command(@("CMD"/L), $primary_target)
      cp -rp ${shellquote($recovery_directory)}/orchestrator/secrets/* /etc/puppetlabs/orchestration-services/conf.d/secrets/ 
      | CMD
  }
# lint:endignore

  # Restore the service secret keys saved by a recovery backup, if present (older backups
  # don't have them). Ownership is taken from the existing secrets directory because the
  # service users' uids can differ on a rebuilt primary.
  if $restore_type == 'recovery' {
    out::message('# Restoring service secret keys for recovery')
    $restore_secrets = peadm::secret_key_services().map |$svc| {
      $src = "${recovery_directory}/recovery/secrets/${svc}"
      $dest = "/etc/puppetlabs/${svc}/conf.d/secrets"
      $copy = "cp -r --preserve=mode,timestamps ${shellquote($src)}/. ${dest}/ && chown -R --reference=${dest} ${dest}"
      "if [ -d ${shellquote($src)} ] && [ -d ${dest} ]; then ${copy}; fi"
    }
    run_command($restore_secrets.join(' && '), $primary_target)
  }

  # Put back the secret keys that go with the restored app databases, as for a
  # recovery restore: without them the restored data can't be decrypted. Ownership
  # is taken from the existing secrets directory, as in the recovery case above.
  $app_db_secrets = peadm::app_db_secret_services().filter |$key,$_| { $key in $app_dbs_to_restore }
  unless $app_db_secrets.empty {
    out::message('# Restoring service secret keys of the app databases')
    $restore_app_secrets = $app_db_secrets.map |$key,$svc| {
      $src = "${recovery_directory}/${key}/secrets"
      $dest = "/etc/puppetlabs/${svc}/conf.d/secrets"
      $copy = "cp -r --preserve=mode,timestamps ${shellquote($src)}/. ${dest}/ && chown -R --reference=${dest} ${dest}"
      "if [ -d ${shellquote($src)} ] && [ -d ${dest} ]; then ${copy}; else echo ${key}; fi"
    }
    $app_secrets_missing = run_command($restore_app_secrets.join(' && '), $primary_target).first['stdout'].split(/\s+/).filter |$key| { $key in $app_db_secrets }
    unless $app_secrets_missing.empty {
      out::message("Warning: the service secret keys of the app databases ${app_secrets_missing.join(', ')} were not restored (missing from the backup or from the target), so their restored data may not be readable")
    }
  }

  #$database_to_restore.each |Integer $index, Boolean $value | {
  $restore_databases.each |$name,$database_targets| {
    out::message("# Restoring database pe-${name}")
    $dbname = "pe-${shellquote($name)}"

    # Drop pglogical extensions and schema if present
    run_command(@("CMD"/L), $database_targets)
      su - pe-postgres -s /bin/bash -c \
        "/opt/puppetlabs/server/bin/psql \
           --tuples-only \
           -d '${dbname}' \
           -c 'DROP SCHEMA IF EXISTS pglogical CASCADE;'"
      | CMD

    # Recreate the public schema. On PostgreSQL 15+ (PE 2025.11) a freshly
    # created public schema no longer carries the historic implicit
    # `GRANT USAGE ... TO PUBLIC` (removed in the CVE-2018-1058 hardening), so
    # re-establish the native owner and USAGE grant explicitly. Without this,
    # runtime users such as pe-rbac-write lose USAGE on public, unqualified
    # name resolution silently fails (e.g. RBAC init `relation "salt" does not
    # exist`), and peadm::rbac_token returns HTTP 500. See PE-44867.
    #
    # `pg_database_owner` only exists on PostgreSQL 14+, so gate the extra
    # statements on the server major version of the host(s) this database is
    # being restored to. On older PE lines (PostgreSQL 11, the last major PE
    # shipped before 14) the role does not exist and `CREATE SCHEMA public`
    # still auto-grants USAGE, so running these statements would break restore.
    #
    # The gate is `>= 14` rather than `>= 15` (where the implicit grant was
    # actually removed) because on PG 14 both extra statements are harmless:
    # `pg_database_owner` exists, and `GRANT USAGE ... TO PUBLIC` is a no-op
    # since `CREATE SCHEMA public` still auto-grants it there. Keying on 14 —
    # the version that introduced the role — keeps the condition simple.
    $psql_version = run_task('peadm::get_psql_version', $database_targets).first.value['version']
# lint:ignore:140chars
    $public_schema_sql = (versioncmp(String($psql_version), '14') >= 0) ? {
      true    => 'DROP SCHEMA public CASCADE; CREATE SCHEMA public; ALTER SCHEMA public OWNER TO pg_database_owner; GRANT USAGE ON SCHEMA public TO PUBLIC;',
      default => 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;',
    }
# lint:endignore
    run_command(@("CMD"/L), $database_targets)
      su - pe-postgres -s /bin/bash -c \
        "/opt/puppetlabs/server/bin/psql \
           -d '${dbname}' \
           -c '${public_schema_sql}'"
      | CMD

    # To allow db user to restore the database grant temporary privileges
    run_command(@("CMD"/L), $database_targets)
      su - pe-postgres -s /bin/bash -c \
        "/opt/puppetlabs/server/bin/psql \
           -d '${dbname}' \
           -c 'ALTER USER \"${dbname}\" WITH SUPERUSER;'"
      | CMD

    # Restore database. If there are multiple database restore targets, perform
    # the restore(s) in parallel.
    parallelize($database_targets) |$database_target| {
      run_command(@("CMD"/L), $primary_target)
        /opt/puppetlabs/server/bin/pg_restore \
          -j 4 \
          -d "sslmode=verify-ca \
              host=${shellquote($database_target.peadm::certname())} \
              sslcert=/etc/puppetlabs/puppetdb/ssl/${shellquote($primary_target.peadm::certname())}.cert.pem \
              sslkey=/etc/puppetlabs/puppetdb/ssl/${shellquote($primary_target.peadm::certname())}.private_key.pem \
              sslrootcert=/etc/puppetlabs/puppet/ssl/certs/ca.pem \
              dbname=${dbname} \
              user=${dbname}" \
          -Fd ${recovery_directory}/${name}/${dbname}.dump.d
        | CMD
    }

    # Remove db user privileges post restore
    run_command(@("CMD"/L), $database_targets)
      su - pe-postgres -s /bin/bash -c \
        "/opt/puppetlabs/server/bin/psql \
           -d '${dbname}' \
           -c 'ALTER USER \"${dbname}\" WITH NOSUPERUSER;'"
      | CMD

    # Drop pglogical extension and schema (again) if present after db restore
    run_command(@("CMD"/L), $database_targets)
      su - pe-postgres -s /bin/bash -c \
        "/opt/puppetlabs/server/bin/psql \
           --tuples-only \
           -d '${dbname}' \
           -c 'DROP SCHEMA IF EXISTS pglogical CASCADE;'"
      | CMD

    run_command(@("CMD"/L), $database_targets)
      su - pe-postgres -s /bin/bash -c \
        "/opt/puppetlabs/server/bin/psql \
           -d '${dbname}' \
           -c 'DROP EXTENSION IF EXISTS pglogical CASCADE;'"
      | CMD
  }

  # Use `puppet infra` to ensure correct file permissions, restart services,
  # etc. Make sure not to try and get config data from the classifier, which
  # isn't yet up and running.
  run_command(@("CMD"/L), $primary_target)
    /opt/puppetlabs/bin/puppet-infrastructure configure --no-recover
    | CMD

  # If we have replicas reinitalise them
  run_command(@("CMD"/L), $replica_target)
    /opt/puppetlabs/bin/puppet-infra reinitialize replica -y
    | CMD

  # Use PuppetDB's /pdb/admin/v1/archive API to MERGE previously saved data
  # into the restored database.
  # TODO: consider adding a heuristic to skip when innappropriate due to size
  #       or other factors.
  if getvar('recovery_opts.puppetdb') and $restore_type == 'migration' {
    # Ensure there is a valid token on the new primary host. The
    # `puppet-infrastructure configure` run above restarts rbac-service, which
    # can briefly return a 500 ("uncaught server error") before it is fully
    # ready. Retry the token request to ride out that warm-up window instead of
    # failing the whole restore on a transient error. Permanent failures (HTTP
    # 400/401, unless the body is labelled a server error; see
    # RbacToken::PERMANENT_STATUS_CODES) fail fast instead. Keep the kind below
    # in sync with RbacToken::AUTH_FAILURE_KIND in tasks/rbac_token.rb.
    $rbac_auth_failure_kind = 'peadm/rbac-auth-failure'
    $rbac_token_max_attempts = 5
    $rbac_token_result = range(1, $rbac_token_max_attempts).reduce(undef) |$memo, $attempt| {
      # Permanent failures (see RbacToken#permanent_failure?) are returned as-is
      # instead of retried.
      if $memo =~ NotUndef and ($memo.ok or $memo.first.error.kind == $rbac_auth_failure_kind) {
        $memo
      } else {
        if $attempt > 1 {
          out::message("rbac_token not ready; retrying (attempt ${attempt}) after 15s...")
          ctrl::sleep(15)
        }
        run_task('peadm::rbac_token', $primary_target,
          _catch_errors  => true,
          password       => $console_password,
          token_lifetime => '1y',
        )
      }
    }
    unless $rbac_token_result.ok {
      # Sanitized like subplans::install does: rbac-api's response body is
      # external content that may contain newlines or invalid UTF-8.
      $rbac_token_error = peadm::sanitize_log_text($rbac_token_result.first.error.message, 200)
      if $rbac_token_result.first.error.kind == $rbac_auth_failure_kind {
        fail_plan("Failed to obtain RBAC token, permanent failure (not retrying): ${rbac_token_error}")
      }
      fail_plan("Failed to obtain RBAC token after ${rbac_token_max_attempts} attempts: ${rbac_token_error}")
    }
    run_command(@("CMD"/L), $primary_target)
      /opt/puppetlabs/bin/puppet-db import \
      --cert=$(/opt/puppetlabs/bin/puppet config print hostcert) \
      --key=$(/opt/puppetlabs/bin/puppet config print hostprivkey) \
      ${shellquote($recovery_directory)}/puppetdb-archive.bin
      | CMD
# lint:endignore
  }

# Run Puppet to pick up last remaining config tweaks
  run_task('peadm::puppet_runonce', $primary_target)

  if $restore_type == 'recovery-db' {
    run_task('peadm::puppet_runonce', $puppetdb_postgresql_targets)
  }

  # The services stopped earlier (pe-console-services, pe-nginx, pxp-agent,
  # pe-puppetserver, pe-orchestration-services, puppet, pe-puppetdb) only
  # come back up because they're Puppet-managed resources in the catalog
  # applied by the puppet_runonce above. That task returning doesn't mean
  # those services have finished initializing (puppetserver's JVM startup,
  # puppetdb startup, etc. all take real time beyond "systemd reports
  # started"). Without this wait, a caller that proceeds immediately (e.g.
  # peadm::migrate's add_replica/provision_replica call) can hit every PE
  # service reporting "not running".
  peadm::wait_until_service_ready('all', $primary_target)

  # The certs-scope restore re-issues this primary's certificate through the
  # filesystem CA (bumping $cadir/serial), but the database-backed CA restored
  # above from the pe-ca dump never learns about it: its next serial still
  # equals the serial the primary just got. The next certificate the running
  # CA signs (e.g. the replica in peadm::migrate's add_replica) then reuses
  # that serial, and revoking it (ca clean / node purge) also revokes the
  # primary's own certificate. Re-import the filesystem CA into the database
  # so both agree on issued certificates and the next serial.
  if $ca_restore_check == 'restore' {
    out::message('# Re-importing filesystem CA into the CA database')
    run_command('/opt/puppetlabs/bin/puppetserver ca storage --import', $primary_target)
  }

  apply($primary_target) {
    file { $recovery_directory :
      ensure => 'absent',
      force  => true,
    }
  }

  return('success')
}
