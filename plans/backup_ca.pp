# @summary Back up a primary's CA and SSL certificates (puppet-backup's certs
#   scope) to an archive that peadm::restore_ca can restore.
#
# @param target
#   The primary server whose CA is backed up.
# @param output_directory
#   An absolute path to an existing directory on the target. The plan creates a
#   new `pe-backup-<timestamp>` folder inside it, which fails if that folder
#   already exists. On a database-backed CA the pe-postgres user must be able
#   to traverse this directory and its parents.
#
# @return [Hash] The path of the archive on the target, under `path`.
plan peadm::backup_ca(
  Peadm::SingleTargetSpec $target,
  Optional[Stdlib::Unixpath]        $output_directory = '/tmp',
) {
  # lint:ignore:strict_indent

  $timestamp = Timestamp.new().strftime('%Y-%m-%dT%H%M%SZ')
  $backup_directory = "${output_directory}/pe-backup-${timestamp}"

  # Create the backup folder. With a database-backed CA, puppet-backup stages
  # the pe-ca dump as the pe-postgres user, which cannot enter a root-only
  # (0700) folder, so the folder is 0711, the same mode peadm::backup uses.
  # mkdir without -p fails if the folder already exists, so a folder planted at
  # this predictable path is never reused. It also fails if output_directory
  # does not exist. This runs before the CA export, so a bad output_directory
  # changes nothing. (PE-48629)
  run_command("mkdir -m 0711 ${shellquote($backup_directory)}", $target)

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
  $ca_backend = run_plan('peadm::util::ca_backend', target => $target)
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
  # lint:endignore
  return({ 'path' => "${backup_directory}/ca_backup.tgz" })
}
