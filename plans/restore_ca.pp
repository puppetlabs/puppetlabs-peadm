# @summary Restore a CA backup made with peadm::backup_ca onto a primary
#
# Restores the `certs` scope with `puppet-backup restore`, onto the primary the
# backup came from or onto a different (replacement) primary. When the CA is
# stored in the database, puppet-backup from PE 2025.12.2 and 2026.0.2 on can't
# issue a different primary's own certificate from the restored CA
# (PE-49005). The plan then configures the primary again from the restored CA
# files, puts it back on the database CA with a Puppet run, and records the new
# certificate in the CA database.
#
# The plan first reads /etc/puppetlabs/puppetserver/bootstrap.cfg to tell where
# the CA is stored, and fails before restoring anything if it can't.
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
  # Read the backend before puppet-backup runs: its configure step can rewrite
  # bootstrap.cfg before it fails, so a check afterwards could misreport it.
  # This also decides whether the signer failure below is recovered from; a
  # filesystem-CA backup that hits it on a database-CA primary is recovered
  # too, and the import below then fills the CA database from the restored CA.
  $ca_backend = run_plan('peadm::util::ca_backend', target => $target)

  out::message('# Restoring ca and ssl certificates')
  # lint:ignore:strict_indent
  $certs_restore = run_command(@("CMD"/L), $target, { '_catch_errors' => true })
    /opt/puppetlabs/bin/puppet-backup restore \
      --scope=certs \
      --tempdir=${shellquote($recovery_directory)} \
      --force \
      ${shellquote($file_path)}
    | CMD
  # lint:endignore

  unless $certs_restore.ok {
    # Returns only when it recovered from the CA database signer failure;
    # otherwise it fails the plan, with puppet-backup's output or, when
    # configuring again fails, with peadm/ca-recovery-failed.
    run_plan('peadm::util::recover_certs_restore',
      certs_restore => $certs_restore,
      ca_database   => $ca_backend == 'database',
    )

    # From here the primary has the restored CA and its own new certificate,
    # but bootstrap.cfg may be on the filesystem backend and the CA database
    # doesn't know that certificate. Re-running this plan would repeat the
    # recovery, and puppet-backup may refuse the backup while bootstrap.cfg
    # doesn't load the database service, so each failure says what is left to
    # do by hand.
    $certname = peadm::certname($target)
    # lint:ignore:strict_indent
    $remaining = @("MSG"/L)
      The CA was restored on ${certname}, but the restore is not finished. Fix \
      the reported problem, then on the primary: run `puppet agent -t`, check \
      that /etc/puppetlabs/puppetserver/bootstrap.cfg loads \
      database-storage-service (if not, set the ca_storage_backend \
      classification and run `puppet agent -t` again), restart \
      pe-puppetserver (`systemctl restart pe-puppetserver`) so it loads that \
      bootstrap.cfg, then run `puppetserver ca storage --import`. Don't run \
      peadm::restore_ca again.
      |- MSG
    # lint:endignore

    # A Puppet run applies the classification's CA storage backend and
    # restarts the services.
    $puppet_run = run_task('peadm::puppet_runonce', $target, { '_catch_errors' => true })
    unless $puppet_run.ok {
      $puppet_output = peadm::result_output($puppet_run.first, 600)
      fail_plan("The Puppet run failed: ${puppet_output} ${remaining}", 'peadm/ca-restore-incomplete')
    }
    $ready = run_task('peadm::wait_until_service_ready', $target, {
        'service' => 'all', 'port' => '8140', '_catch_errors' => true,
    })
    unless $ready.ok {
      $ready_output = peadm::result_output($ready.first, 600)
      fail_plan("The PE services did not become ready: ${ready_output} ${remaining}", 'peadm/ca-restore-incomplete')
    }

    $backend_after_puppet = catch_errors() || { run_plan('peadm::util::ca_backend', target => $target) }
    if $backend_after_puppet =~ Error {
      # A failed probe command's reason is in its result, not in the error's
      # message (which only quotes the probe script).
      $probe_results = $backend_after_puppet.details['result_set']
      $probe_problem = $probe_results =~ ResultSet ? {
        true    => peadm::result_output($probe_results.first, 600),
        default => $backend_after_puppet.message,
      }
      fail_plan("Could not check the CA storage backend: ${probe_problem} ${remaining}", 'peadm/ca-restore-incomplete')
    }
    unless $backend_after_puppet == 'database' {
      fail_plan("After a Puppet run the primary is still on the filesystem CA backend. ${remaining}", 'peadm/ca-restore-incomplete')
    }

    # The recovery issued this primary's certificate from the restored CA files,
    # which the CA database restored from the backup doesn't know about: its next
    # serial is the one the primary just got. Re-import the files into the
    # database so the next certificate doesn't reuse it.
    out::message('# Re-importing filesystem CA into the CA database')
    $import = run_command('/opt/puppetlabs/bin/puppetserver ca storage --import', $target, { '_catch_errors' => true })
    unless $import.ok {
      $import_output = peadm::result_output($import.first, 600)
      fail_plan("Importing the CA into the CA database failed: ${import_output} ${remaining}", 'peadm/ca-restore-incomplete')
    }
  }
}
