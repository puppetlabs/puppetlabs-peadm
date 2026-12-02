# @api private
#
# @summary Report where a primary's CA keeps its state: 'database' (the pe-ca
#   database) or 'filesystem'.
#
# The CA is database-backed when puppetserver's bootstrap.cfg loads
# database-storage-service, the same check puppet-backup makes. Unlike
# puppet-backup (PE-47584), this fails rather than assuming 'filesystem' when
# bootstrap.cfg can't be read or the probe prints anything unexpected:
# peadm::backup_ca skips the CA export on 'filesystem', which would quietly
# produce a stale CA backup. (PE-48629)
#
# @param target
#   The primary to check.
# @param bootstrap_cfg
#   puppetserver's bootstrap.cfg. Only the spec tests change it.
#
# @return [Enum['database', 'filesystem']] Where the CA keeps its state.
plan peadm::util::ca_backend(
  Peadm::SingleTargetSpec $target,
  Stdlib::Unixpath        $bootstrap_cfg = '/etc/puppetlabs/puppetserver/bootstrap.cfg',
) {
  # POSIX sh only. grep exits 0 on a match, 1 when no active line loads the
  # service (a commented-out line can't match the anchored pattern), and 2
  # when bootstrap.cfg is missing or unreadable.
  # lint:ignore:strict_indent
  $probe = run_command(@("CMD"/$), $target).first['stdout'].strip
    f=${shellquote($bootstrap_cfg)}
    grep -q '^[[:space:]]*puppetlabs\.services\.ca\.database-storage-service/' "\$f"
    case \$? in
      0) echo database ;;
      1) echo filesystem ;;
      *) echo "Cannot read \$f" >&2; exit 1 ;;
    esac
    | CMD
  # lint:endignore

  unless $probe =~ Enum['database', 'filesystem'] {
    fail_plan(
      "Could not tell whether the CA on ${target} is database- or filesystem-backed: the check printed '${probe}'",
      'peadm/ca-backend-unknown',
    )
  }

  out::message("# CA storage backend: ${probe}")
  return($probe)
}
