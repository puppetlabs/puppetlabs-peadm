# @api private
#
# @summary Handle a failed `puppet-backup restore --scope=certs` on a primary:
#   recover from the CA database signer failure, or fail the plan.
#
# From puppetserver-ca 2.8.9 (PE 2025.12.2 / 2026.0.2), `puppetserver ca
# generate --ca-client` on a database-backed CA signs through the CA database
# with psql (sslmode=verify-full, sslrootcert=ssl/certs/ca.pem). The certs
# restore's last step, `puppet-infrastructure configure`, uses it to issue this
# primary's host certificate after it has already put the backup's CA on disk,
# while PostgreSQL still presents this host's certificate from the CA being
# replaced (a restore onto another primary). The TLS check fails and no host
# certificate is issued. puppet-backup's own pre-checks refuse a database-CA
# backup unless bootstrap.cfg names the database service, so that can't be
# changed beforehand. Instead, re-run that last step with the database CA
# storage service commented out of bootstrap.cfg: the host certificate is then
# signed from the restored CA files, as before 2.8.9. puppet-backup leaves the
# agent disabled when it fails, so enable it first. If any step of the script
# fails, it tries to put bootstrap.cfg back as it was when the recovery started,
# and says on stderr if it couldn't (the original is then left as
# bootstrap.cfg.peadm-restore). The original loaded the database service
# (otherwise the script stops before changing it), so once it is back a re-run
# still detects the database CA.
#
# That configure run writes bootstrap.cfg from this primary's settings, which
# can put it on the filesystem backend, and the CA database doesn't know about
# the new host certificate. So after a recovery the caller must run Puppet on
# the primary (the classification puts it back on the database backend) and
# then `puppetserver ca storage --import`, or the CA reuses the new
# certificate's serial.
#
# TODO: remove once puppetserver-ca can sign offline during a restore onto a
# host whose PostgreSQL certificate is from another CA (PE-49201). Added for
# PE-48630 (peadm::restore) and PE-49005 (peadm::restore_ca).
#
# @param certs_restore
#   The failed result of `puppet-backup restore --scope=certs` on the primary,
#   run with `_catch_errors`. The recovery runs on that primary.
# @param ca_database
#   Whether this primary's CA is database-backed and the caller will put it
#   back on the database CA and run `puppetserver ca storage --import`
#   afterwards. Only then is the signer failure recovered from; otherwise every
#   failure fails the plan.
#
# @return [Undef] Only when it recovered. Otherwise it fails the plan: with
#   puppet-backup's output when it didn't try to recover, or with kind
#   `peadm/ca-recovery-failed` and the recovery's output when that failed.
plan peadm::util::recover_certs_restore(
  ResultSet $certs_restore,
  Boolean   $ca_database,
) {
  # Match on all of puppet-backup's output (the signer error comes before many
  # lines of skipped resources); report its end.
  $result = $certs_restore.first
  $target = $result.target
  $output = peadm::result_output($result)
  $detail = peadm::result_output($result, 600)

  unless $ca_database and $output =~ /Cannot sign offline with the CA database's signer/ {
    fail_plan(
      "Restoring the ca and ssl certificates failed on ${target.peadm::certname()}: ${detail}",
      $result.error.kind,
      { 'exit_code' => $result.value['exit_code'] },
    )
  }

  out::message('# The certs restore could not sign through the CA database; configuring again with the restored CA files')
  out::message("puppet-backup reported: ${detail}")
  # lint:ignore:strict_indent
  $recovery = run_command(@("CMD"/L$), $target, { '_catch_errors' => true }).first
    set -eu
    bootstrap=/etc/puppetlabs/puppetserver/bootstrap.cfg
    /opt/puppetlabs/bin/puppet agent --enable
    # A copy that failed part-way would look like the original later on.
    cp -p "\$bootstrap" "\$bootstrap.peadm-restore" || {
      rm -f "\$bootstrap.peadm-restore"
      echo "Could not back up \$bootstrap" >&2
      exit 1
    }
    # Any failure from here on tries to put bootstrap.cfg back as it was, and
    # says so if it couldn't.
    put_bootstrap_back() {
      if mv -f "\$bootstrap.peadm-restore" "\$bootstrap"; then
        echo "\$bootstrap was put back" >&2
      else
        echo "Could not put \$bootstrap back; the original is \$bootstrap.peadm-restore" >&2
      fi
    }
    trap put_bootstrap_back EXIT
    # So does a signal: SIGPIPE when the connection drops (Bolt runs commands
    # without a terminal, so there is no hang-up), or HUP, INT or TERM.
    trap 'exit 1' HUP INT TERM PIPE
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
    trap - EXIT HUP INT TERM PIPE
    rm -f "\$bootstrap.peadm-restore"
    | CMD
  # lint:endignore

  # Bolt's own message is only "The command failed with exit code N"; the
  # script says on stderr why it stopped. Whether the primary can simply be
  # restored again depends on the caller and on how far the script got, so
  # say what to check rather than what to run next.
  unless $recovery.ok {
    $certname = $target.peadm::certname()
    $exit_code = $recovery.value['exit_code']
    # The script removes its copy of bootstrap.cfg once it has put the
    # original back or finished, so once it has stopped, a copy left there is
    # the original.
    $copy = '/etc/puppetlabs/puppetserver/bootstrap.cfg.peadm-restore'
    # No exit code (a failed or dropped connection, or the shell killed by a
    # signal it doesn't trap): the plan can't tell whether the script never
    # started, is still running or stopped, so it points at the documented
    # checks. The brackets stop pgrep matching the operator's own command.
    # lint:ignore:strict_indent
    $next_steps = $exit_code ? {
      undef   => @("STEPS"/L),
        Bolt got no exit code for the step, so its outcome on ${certname} is \
        unknown. Wait until `pgrep -f '[p]eadm-restore|[p]uppet-infrastructure'` \
        prints nothing on ${certname}, then check ${copy} and the host \
        certificate as described under "If configuring again fails" in \
        documentation/backup_restore_ca.md.
        |- STEPS
      default => @("STEPS"/L),
        The step exited ${exit_code}. Before going any further, check ${copy} \
        and the host certificate on ${certname} as described under "If \
        configuring again fails" in documentation/backup_restore_ca.md: if \
        that file is there, the original bootstrap.cfg was not put back, so \
        move it back over bootstrap.cfg.
        |- STEPS
    }
    $recovery_output = regsubst(peadm::result_output($recovery, 600), /\.\z/, '')
    fail_plan(@("MSG"/L), 'peadm/ca-recovery-failed', { 'exit_code' => $exit_code, 'target' => $certname })
      Configuring ${certname} again from the restored CA files failed: \
      ${recovery_output}. ${next_steps}
      |- MSG
    # lint:endignore
  }
}
