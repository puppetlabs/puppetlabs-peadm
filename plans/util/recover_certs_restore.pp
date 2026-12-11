# @api private
#
# @summary Handle a failed `puppet-backup restore --scope=certs` on a primary:
#   recover from the CA database signer failure, or fail with puppet-backup's
#   own output.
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
# fails, bootstrap.cfg is put back as it was, so a re-run still detects the
# database CA.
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
#   Whether the caller restores a database-backed CA here and will put the
#   primary back on the database CA and re-import it afterwards. Only then is
#   the signer failure recovered from; otherwise every failure fails the plan.
#
# @return [Undef] Only when it recovered; otherwise it fails the plan.
plan peadm::util::recover_certs_restore(
  ResultSet $certs_restore,
  Boolean   $ca_database,
) {
  # Bolt's error message is only "The command failed with exit code N"; the
  # reason is in puppet-backup's own output. Make it a single valid UTF-8 line
  # without colour codes, so it can be matched and reported.
  $result = $certs_restore.first
  $target = $result.target
  $raw_output = peadm::sanitize_log_text("${result.value['stdout']} ${result.value['stderr']}", 1048576)
  $output = regsubst($raw_output, /\e\[[0-9;]*m/, '', 'G').strip
  # A connection failure has no command output; its reason is in the error.
  if $output.empty {
    $detail = $result.error.message
  } elsif $output.length > 600 {
    $detail = "...${output[-600, 600]}"
  } else {
    $detail = $output
  }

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
  run_command(@("CMD"/L$), $target)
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
  # lint:endignore
}
