# @summary Backup puppet primary configuration
#
# @param targets This should be the primary puppetserver for the puppet cluster
# @param backup_type The `recovery`, `custom` and `migration` backup types are supported
# @param backup A hash of custom backup options. With `backup_type=custom` the options you leave out default to the values of the peadm::recovery_opts_all() function
#   (everything on); `recovery` and `migration` ignore it and use peadm::recovery_opts_default() or peadm::migration_opts_default()
# @param output_directory The directory to place the backup in
# @example 
#   bolt plan run peadm::backup -t primary1.example.com
#
plan peadm::backup (
  # This plan should be run on the primary server
  Peadm::SingleTargetSpec     $targets,

  # backup type determines the backup options
  Enum['recovery', 'custom', 'migration']  $backup_type = 'recovery',

  # Which data to backup
  Peadm::Recovery_opts        $backup = {},

  # Where to put the backup folder
  String                      $output_directory = '/tmp',
) {
  peadm::assert_supported_bolt_version()

  $cluster = run_task('peadm::get_peadm_config', $targets).first.value
  $error = getvar('cluster.error')
  if $error {
    fail_plan($error)
  }
  $arch = peadm::assert_supported_architecture(
    getvar('cluster.params.primary_host'),
    getvar('cluster.params.replica_host'),
    getvar('cluster.params.primary_postgresql_host'),
    getvar('cluster.params.replica_postgresql_host'),
    getvar('cluster.params.compiler_hosts'),
  )

  $recovery_opts = $backup_type? {
    'recovery'  => peadm::recovery_opts_default(),
    'migration' => peadm::migration_opts_default(),
    'custom'    => peadm::recovery_opts_all() + $backup,
  }

  $timestamp = Timestamp.new().strftime('%Y-%m-%dT%H%M%SZ')
  $backup_directory = "${output_directory}/pe-backup-${timestamp}"

  $primary_target = getvar('cluster.params.primary_host')
  $puppetdb_postgresql_target = getvar('cluster.params.primary_postgresql_host') ? {
    undef   => getvar('cluster.params.primary_host'),
    default => getvar('cluster.params.primary_postgresql_host'),
  }

  # With a database-backed CA (PE 2026.0+), `puppet-backup --scope=certs` saves
  # only the on-disk CA files (ssl/, puppetserver/ca/ incl. the key passphrase),
  # not the pe-ca database. Restoring that onto a new cluster leaves the old
  # CA files next to the new cluster's own CA database. Dump pe-ca ourselves so
  # the files and the database stay a matching pair. When the `config` scope is
  # also backed up it already contains pe-ca, so skip it then. (PE-47558)
  if getvar('recovery_opts.ca') and !getvar('recovery_opts.config') {
# lint:ignore:strict_indent
    $ca_backend = run_command(@("CMD"/L), $targets).first['stdout'].chomp
      grep -v '^[[:space:]]*#' /etc/puppetlabs/puppetserver/bootstrap.cfg \
        | grep -q '^[[:space:]]*puppetlabs.services.ca.database-storage-service/' \
        && echo database || echo filesystem
      | CMD
# lint:endignore
  } else {
    $ca_backend = 'not-applicable'
  }
  $ca_database_backed = ($ca_backend == 'database')

  # The app databases (hac, patching, ...) that exist for this PE version come
  # from peadm::app_db_opts (the option key is the database name without `pe-`).
  # They live with the primary, like the orchestrator database. Only those
  # selected and present on the primary are dumped: a failing pg_dump would abort
  # the whole backup. When the PE version is unknown there are none. That is
  # warned about when app databases were asked for: peadm::app_db_opts('9999.0.0')
  # lists every app database option, as the newest version has all of them.
  # (PE-47071)
  $app_db_keys = peadm::app_db_opts(getvar('cluster.pe_version')).filter |$key| {
    $recovery_opts[$key] == true
  }

  if $app_db_keys.empty {
    $app_databases = {}
    $app_dbs_requested = peadm::app_db_opts('9999.0.0').any |$key| { $recovery_opts[$key] == true }
    if $app_dbs_requested and (getvar('cluster.pe_version') =~ Undef or getvar('cluster.pe_version') == '') {
      out::message('Warning: the PE version is not known, so the app databases are not backed up')
    }
  } else {
# lint:ignore:strict_indent
    $databases_listing = run_command(@("CMD"/L), $targets).first['stdout']
      su - pe-postgres -s /bin/bash -c "/opt/puppetlabs/server/bin/psql -lqt"
      | CMD
# lint:endignore
    # one line per database: "name | owner | encoding | ..."
    $existing_databases = $databases_listing.split(/\n/).map |$line| {
      regsubst($line, /\|.*$/, '').strip
    }
    $app_db_missing = $app_db_keys.filter |$key| { !("pe-${key}" in $existing_databases) }
    unless $app_db_missing.empty {
      out::message("Warning: not backing up the app databases ${app_db_missing.join(', ')}: they do not exist on the primary")
    }
    $app_databases = Hash(($app_db_keys - $app_db_missing).map |$key| { [$key, $primary_target] })
  }

  $backup_databases = ({
      'orchestrator' => $primary_target,
      'activity'     => $primary_target,
      'rbac'         => $primary_target,
      'puppetdb'     => $puppetdb_postgresql_target,
  } + $app_databases).filter |$key,$_| {
    $recovery_opts[$key] == true
  } + ($ca_database_backed ? {
    true    => { 'ca' => $primary_target },
    default => {},
  })

  # Create backup folders
  apply($targets) {
    file { $backup_directory :
      ensure => 'directory',
      owner  => 'root',
      group  => 'root',
      mode   => '0711',
    }

    # create a backup subdir for peadm configration
    file { "${backup_directory}/peadm":
      ensure => 'directory',
      owner  => 'root',
      group  => 'root',
      mode   => '0711',
    }

    # backup the cluster config
    file { "${backup_directory}/peadm/peadm_config.json":
      content => stdlib::to_json_pretty($cluster),
      owner   => 'root',
      group   => 'root',
      mode    => '0600',
    }

    # backup the recovery options
    file { "${backup_directory}/peadm/recovery_opts.json":
      content => stdlib::to_json_pretty($recovery_opts),
      owner   => 'root',
      group   => 'root',
      mode    => '0600',
    }

    # Create a subdir for each backup type selected
    $recovery_opts.filter |$_,$val| { $val == true }.each |$dir,$_| {
      file { "${backup_directory}/${dir}":
        ensure => 'directory',
        owner  => 'root',
        group  => 'root',
        mode   => '0711',
      }
    }

    if $backup_type == 'recovery' {
      # create a backup subdir for recovery configuration
      file { "${backup_directory}/recovery":
        ensure => 'directory',
        owner  => 'root',
        group  => 'root',
        mode   => '0711',
      }
    }
  }

  if getvar('recovery_opts.classifier') {
    out::message('# Backing up classification')
    run_task('peadm::backup_classification', $targets,
      directory => "${backup_directory}/classifier",
    )
  }

  if $backup_type == 'recovery' {
    out::message('# Backing up ca, certs, code and config for recovery')
# lint:ignore:strict_indent
    run_command(@("CMD"), $targets)
      /opt/puppetlabs/bin/puppet-backup create --dir=${shellquote($backup_directory)}/recovery --scope=certs,code,config
      | CMD
# lint:endignore

    # puppet-backup does not include the secret keys that encrypt data in the databases it
    # backs up, and without them a restore onto a rebuilt primary can't decrypt that data
    out::message('# Backing up service secret keys for recovery')
    $backup_secrets = peadm::secret_key_services().map |$svc| {
      $src = "/etc/puppetlabs/${svc}/conf.d/secrets"
      "if [ -d ${src} ]; then cp -rp ${src} ${shellquote("${backup_directory}/recovery/secrets/${svc}")}; fi"
    }
    run_command("mkdir -p ${shellquote("${backup_directory}/recovery/secrets")} && ${backup_secrets.join(' && ')}", $targets)
  } else {
    if getvar('recovery_opts.ca') {
      # With a database-backed CA, certificates signed after the CA moved into
      # pe-ca (replica, compilers, agents) and the serial counter only advance
      # in the database; $cadir on disk keeps the install-time state. The
      # certs-scope backup below copies $cadir, and restoring it re-issues the
      # new primary's certificate from that stale on-disk serial counter, i.e.
      # with a serial the old CA already issued (and may already have revoked).
      # Export the database's CA material to disk first so the backup is current.
      if $ca_database_backed {
        out::message('# Exporting CA database to disk before backing up certs')
        run_command('/opt/puppetlabs/bin/puppetserver ca storage --export', $targets)
      }
      out::message('# Backing up ca and ssl certificates')
  # lint:ignore:strict_indent
      run_command(@("CMD"), $targets)
        /opt/puppetlabs/bin/puppet-backup create --dir=${shellquote($backup_directory)}/ca --scope=certs
        | CMD
    }

    if getvar('recovery_opts.code') {
      out::message('# Backing up code')
      # run_command("chown pe-postgres ${shellquote($backup_directory)}/code", $targets)
      run_command(@("CMD"), $targets)
        /opt/puppetlabs/bin/puppet-backup create --dir=${shellquote($backup_directory)}/code --scope=code
        | CMD
    }

    if getvar('recovery_opts.config') {
      out::message('# Backing up config')
      run_command("chown pe-postgres ${shellquote($backup_directory)}/config", $targets)
      run_command(@("CMD"), $targets)
        /opt/puppetlabs/bin/puppet-backup create --dir=${shellquote($backup_directory)}/config --scope=config
        | CMD
    }
  }
  # Check if /etc/puppetlabs/console-services/conf.d/secrets/keys.json exists and if so back it up
  if getvar('recovery_opts.rbac') {
    out::message('# Backing up ldap secret key if it exists')
# lint:ignore:140chars
    run_command(@("CMD"/L), $targets)
      test -f /etc/puppetlabs/console-services/conf.d/secrets/keys.json \
        && cp -rp /etc/puppetlabs/console-services/conf.d/secrets ${shellquote($backup_directory)}/rbac/ \
        || echo secret ldap key doesnt exist
      | CMD
# lint:endignore
  }
# lint:ignore:140chars
  # IF backing up orchestrator back up the secrets too /etc/puppetlabs/orchestration-services/conf.d/secrets/
  if getvar('recovery_opts.orchestrator') {
    out::message('# Backing up orchestrator secret keys')
    run_command(@("CMD"), $targets)
      cp -rp /etc/puppetlabs/orchestration-services/conf.d/secrets ${shellquote($backup_directory)}/orchestrator/
      | CMD
  }
# lint:endignore
  # The secret keys of the services whose app databases are dumped go with their
  # dumps: they encrypt data in those databases and puppet-backup does not save
  # them (a recovery backup copies them separately, above).
  $app_db_secrets = peadm::app_db_secret_services().filter |$key,$_| { $key in $app_databases }
  unless $app_db_secrets.empty {
    out::message('# Backing up service secret keys of the app databases')
    $app_secrets_copy = $app_db_secrets.map |$key,$svc| {
      $src = "/etc/puppetlabs/${svc}/conf.d/secrets"
      "if [ -d ${src} ]; then cp -rp ${src} ${shellquote("${backup_directory}/${key}/secrets")}; else echo ${key}; fi"
    }
    $app_secrets_missing = run_command($app_secrets_copy.join(' && '), $targets).first['stdout'].split(/\s+/).filter |$key| { $key in $app_db_secrets }
    unless $app_secrets_missing.empty {
      out::message("Warning: the service secret keys of the app databases ${app_secrets_missing.join(', ')} were not found on the primary, so they are not in the backup")
    }
  }

  $backup_databases.each |$name,$database_target| {
    out::message("# Backing up database pe-${shellquote($name)}")
    run_command(@("CMD"/L), $targets)
      /opt/puppetlabs/server/bin/pg_dump -Fd -Z3 -j4 \
        -f ${shellquote($backup_directory)}/${shellquote($name)}/pe-${shellquote($name)}.dump.d \
        "sslmode=verify-ca \
         host=${shellquote($database_target.peadm::certname())} \
         user=pe-${shellquote($name)} \
         sslcert=/etc/puppetlabs/puppetdb/ssl/${shellquote($primary_target.peadm::certname())}.cert.pem \
         sslkey=/etc/puppetlabs/puppetdb/ssl/${shellquote($primary_target.peadm::certname())}.private_key.pem \
         sslrootcert=/etc/puppetlabs/puppet/ssl/certs/ca.pem \
         dbname=pe-${shellquote($name)}"
      | CMD
  }

  run_command(@("CMD"/L), $targets)
    umask 0077 \
      && cd ${shellquote(dirname($backup_directory))} \
      && tar -czf ${shellquote($backup_directory)}.tar.gz ${shellquote(basename($backup_directory))} \
      && rm -rf ${shellquote($backup_directory)}
    | CMD
# lint:endignore
  return({ 'path' => "${backup_directory}.tar.gz" })
}
