# @summary Back up a primary's CA and SSL certificates (puppet-backup's certs
#   scope) to an archive that peadm::restore_ca can restore.
#
# @param target
#   The primary server whose CA is backed up.
# @param output_directory
#   An absolute path to an existing directory on the target. The plan creates a
#   new `pe-backup-<timestamp>` folder inside it, which fails if that folder
#   already exists. On a database-backed CA the pe-postgres user must be able
#   to traverse this directory and its parents; the plan checks this first and
#   fails, without creating anything, if it can't (for example in a home
#   directory). If the backup fails, the plan removes the folder it created.
#
# @return [Hash] The path of the archive on the target, under `path`.
plan peadm::backup_ca(
  Peadm::SingleTargetSpec $target,
  Optional[Stdlib::Unixpath]        $output_directory = '/tmp',
) {
  # lint:ignore:strict_indent

  $timestamp = Timestamp.new().strftime('%Y-%m-%dT%H%M%SZ')
  $backup_directory = "${output_directory}/pe-backup-${timestamp}"

  # Read-only checks first, so a bad output_directory changes nothing.
  $ca_backend = run_plan('peadm::util::ca_backend', target => $target)

  # With a database-backed CA, puppet-backup stages the pe-ca dump as the
  # pe-postgres user inside the backup folder, so pe-postgres must be able to
  # traverse output_directory and its parents. A home directory (0750 on
  # Ubuntu 21.04 and later, 0700 on RHEL-family systems) can't be traversed,
  # and puppet-backup would only fail after the folder exists and the CA is
  # exported. Check it here instead. `test -x` needs search permission on
  # every component of the path. A missing output_directory is left to the
  # mkdir below, which fails as before. puppet-backup stages nothing as
  # pe-postgres with an external PostgreSQL, where there is usually no local
  # pe-postgres user, so the check is skipped when that user does not exist.
  # runuser, not su: it needs no login shell and does not ask PAM to
  # authenticate, so a host that restricts su (pam_wheel, access.conf) is not
  # mistaken for a directory pe-postgres can't reach. If even `true` can't run
  # as pe-postgres, the check is skipped with a warning rather than blocking a
  # backup that may work; a failed backup removes its folder below.
  # (PE-49202)
  if $ca_backend == 'database' {
    $access = with(run_command(@("CMD"/L), $target, '_catch_errors' => true).first) |$check| {
      if [ ! -d ${shellquote($output_directory)} ]; then echo missing; \
      elif ! id pe-postgres >/dev/null 2>&1; then echo nouser; \
      elif ! runuser -u pe-postgres -- true >/dev/null 2>&1; then echo cannot-run; \
      elif runuser -u pe-postgres -- test -x ${shellquote($output_directory)}; then echo ok; else echo denied; fi
      | CMD
      # The check always ends with an echo, so it fails only when Bolt cannot
      # run it on the target (for example the connection fails, or privilege
      # escalation is refused), which is not the cannot-run answer below. Fail
      # with the reason, before anything is created. The reason is put
      # mid-sentence, so drop a trailing full stop.
      unless $check.ok {
        $reason = regsubst(peadm::result_output($check, 600), /\.\z/, '')
        fail_plan(
          "Could not check whether pe-postgres can traverse ${output_directory} on ${target}: ${reason}",
          'peadm/backup-directory-check-failed',
        )
      }
      String($check['stdout']).strip
    }
    case $access {
      'ok', 'missing', 'nouser': {}
      'cannot-run': {
        out::message("Warning: could not run a command as pe-postgres on ${target}, so did not check that it can traverse ${output_directory}. If puppet-backup cannot write there as pe-postgres, the backup fails and its folder is removed.") # lint:ignore:140chars
      }
      'denied': {
        fail_plan(
          "The pe-postgres user cannot traverse ${output_directory} (or one of its parents) on ${target}. On a database-backed CA, puppet-backup writes part of the backup as pe-postgres, so choose an output_directory it can reach, such as /tmp or a root-owned directory with mode 0711 (not a home directory).", # lint:ignore:140chars
          'peadm/backup-directory-not-traversable',
        )
      }
      default: {
        fail_plan(
          "Could not check whether pe-postgres can traverse ${output_directory} on ${target}: the check printed '${access}'",
          'peadm/backup-directory-check-failed',
        )
      }
    }
  }

  # Create the backup folder. With a database-backed CA, puppet-backup stages
  # the pe-ca dump as the pe-postgres user, which cannot enter a root-only
  # (0700) folder, so the folder is 0711, the same mode peadm::backup uses.
  # mkdir without -p fails if the folder already exists, so a folder planted at
  # this predictable path is never reused. It also fails if output_directory
  # does not exist. Nothing has been exported yet, so a bad output_directory
  # changes nothing. (PE-48629)
  run_command("mkdir -m 0711 ${shellquote($backup_directory)}", $target)

  # The plan created that folder (no -p), so if the export or the backup fails
  # it removes it, then fails with the original error. (PE-49202)
  $outcome = catch_errors() || {
    # With a database-backed CA (bootstrap.cfg loads database-storage-service,
    # e.g. PE 2025.12.2, 2026.0.1 and 2026.0.2), the CA files on disk ($cadir:
    # signed certificates, serial) only advance when the CA is exported. The
    # certs scope archives those files; from PE 2025.12.1 and 2026.0.1
    # (PE-47577) it also adds a dump of the pe-ca database. Without an export
    # first, the archived files miss certificates signed since the last export
    # and hold a stale serial. Export first so the archived CA files match the
    # pe-ca database (and its dump, where the archive has one), as peadm::backup
    # does when it backs up `ca` without `config` (e.g. migration backups).
    # (PE-48629)
    if $ca_backend == 'database' {
      out::message('# Exporting CA database to disk before backing up certs')
      run_command('/opt/puppetlabs/bin/puppetserver ca storage --export', $target)
    }

    # The archive holds the CA private key. puppet-backup creates it with the
    # process umask, and the folder is traversable (0711) with a fixed archive
    # name, so umask 0077 keeps the archive readable by root only. (PE-48629)
    out::message('# Backing up ca and ssl certificates')
    run_command(@("CMD"), $target)
      umask 0077 && /opt/puppetlabs/bin/puppet-backup create --dir=${shellquote($backup_directory)} --name=ca_backup.tgz --scope=certs
      | CMD
  }
  if $outcome =~ Error {
    $removed = run_command("rm -rf ${shellquote($backup_directory)}", $target, '_catch_errors' => true)
    unless $removed.ok {
      # Bolt's error message only gives the exit code; rm's output, when there
      # is any, says why. The reason is put mid-sentence, so drop a trailing
      # full stop.
      $reason = regsubst(peadm::result_output($removed.first, 600), /\.\z/, '')
      out::message("Warning: could not remove ${backup_directory} on ${target} (${reason}); remove it by hand")
    }
    fail_plan($outcome)
  }
  # lint:endignore
  return({ 'path' => "${backup_directory}/ca_backup.tgz" })
}
