# @summary Recovery option names of the app databases that exist for a PE version
#
# Backup and restore handle these databases generically: one `pg_dump` /
# `pg_restore` per database, named `pe-<option>`. The list is derived from
# `peadm::pe_db_names`, the version-gated source of truth for the PE databases,
# so there is no second list of databases to keep in sync. A database added
# there still needs an option of the same name in `Peadm::Recovery_opts` and in
# the `peadm::recovery_opts_*` and `peadm::migration_opts_default` functions,
# which the spec for this function checks.
#
# The databases with their own handling are left out: `activity`, `classifier`,
# `orchestrator`, `rbac` and `ca` have their own recovery options (`classifier`
# goes through the classification API and `ca` has its own handling), and
# `puppetdb` is not in `peadm::pe_db_names`. The option name is the database
# name without the `pe-` prefix, which is why some are hyphenated.
#
# @param pe_ver The PE version of the cluster, or undef when it is unknown
# @return The recovery option names, e.g. `['inventory', 'hac', 'patching']`. Empty when the version is unknown.
function peadm::app_db_opts (
  Optional[String] $pe_ver = undef,
) >> Array[String] {
  if $pe_ver =~ Undef {
    return([])
  }

  $handled_elsewhere = [
    'pe-activity',
    'pe-classifier',
    'pe-orchestrator',
    'pe-rbac',
    'pe-ca',
  ]

  (peadm::pe_db_names($pe_ver) - $handled_elsewhere).map |$db| {
    regsubst($db, /^pe-/, '')
  }
}
