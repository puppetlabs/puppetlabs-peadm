# @summary Restore a CA backup made with peadm::backup_ca onto a primary
#
# Restores the `certs` scope with `puppet-backup restore`. That also works
# onto a different primary (a replacement for the one the backup came from):
# on a database-backed CA from PE 2025.12.2 / 2026.0.2, puppet-backup can't
# issue this primary's own certificate from the restored CA there (PE-49005),
# so the plan configures the primary again from the restored CA files, puts it
# back on the database CA with a Puppet run, and records the new certificate in
# the CA database.
#
# @param target
#   The primary to restore the CA onto.
# @param file_path
#   The CA backup archive on the target, as written by peadm::backup_ca.
# @param recovery_directory
#   Scratch directory puppet-backup unpacks the archive into.
plan peadm::restore_ca(
  Peadm::SingleTargetSpec $target,
  String                  $file_path,
  Optional[String]        $recovery_directory = '/tmp/peadm_recovery',
) {
  # Read the backend before puppet-backup runs: a failed restore leaves
  # bootstrap.cfg in whatever state the failure left it.
  $ca_backend = run_plan('peadm::util::ca_backend', target => $target)

  out::message('# Restoring ca and ssl certificates')
  # The result and its Error stay local to the lambda.
  # lint:ignore:strict_indent
  $recovered = with(run_command(@("CMD"/L), $target, { '_catch_errors' => true })) |$certs_restore| {
    /opt/puppetlabs/bin/puppet-backup restore \
      --scope=certs \
      --tempdir=${shellquote($recovery_directory)} \
      --force \
      ${shellquote($file_path)}
    | CMD
    unless $certs_restore.ok {
      # Recovers from the CA database signer failure, or fails the plan with
      # puppet-backup's own output.
      run_plan('peadm::util::recover_certs_restore',
        target        => $target,
        certs_restore => $certs_restore,
        ca_database   => $ca_backend == 'database',
      )
    }
    !$certs_restore.ok
  }
  # lint:endignore

  if $recovered {
    # The recovery configured the primary with the database CA storage service
    # commented out. A Puppet run applies the classification's CA storage
    # backend and restarts the services; wait for them.
    run_task('peadm::puppet_runonce', $target)
    peadm::wait_until_service_ready('all', $target)

    unless run_plan('peadm::util::ca_backend', target => $target) == 'database' {
      # lint:ignore:strict_indent
      fail_plan(@("MSG"/L), 'peadm/ca-backend-not-restored')
        The CA on ${target} was restored, but after a Puppet run the primary is \
        still on the filesystem CA backend. Check its ca_storage_backend \
        classification, run Puppet, then run `puppetserver ca storage --import`.
        |- MSG
      # lint:endignore
    }

    # The recovery issued this primary's certificate from the restored CA files,
    # which the CA database restored from the backup doesn't know about: its next
    # serial is the one the primary just got. Re-import the files into the
    # database so the next certificate doesn't reuse it.
    out::message('# Re-importing filesystem CA into the CA database')
    run_command('/opt/puppetlabs/bin/puppetserver ca storage --import', $target)
  }
}
