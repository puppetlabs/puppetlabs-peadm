# @summary Recovery option names of the app databases that exist for a PE version
#
# Backup and restore handle these databases generically: one `pg_dump` /
# `pg_restore` per database, named `pe-<option>`. The list is derived from
# `peadm::pe_db_names`, the version-gated source of truth for the PE databases,
# so there is no second list of app databases to keep in sync. A database added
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
# A CI or release candidate build has a suffix after the version
# (`2026.1.0-rc3-44-g4f2ca9f`). A semantic version range never matches a
# pre-release, so the suffix is dropped and the build is treated as the release
# it leads up to: its databases are those of that release.
#
# @param pe_ver The PE version of the cluster, or undef when it is unknown (an empty or unparseable string counts as unknown, see `peadm::pe_version_known`)
# @return The recovery option names, e.g. `['inventory', 'hac', 'patching']`. Empty when the version is unknown.
function peadm::app_db_opts (
  Optional[String] $pe_ver = undef,
) >> Array[String] {
  if !peadm::pe_version_known($pe_ver) {
    return([])
  }

  $handled_elsewhere = [
    'pe-activity',
    'pe-classifier',
    'pe-orchestrator',
    'pe-rbac',
    'pe-ca',
  ]

  $release = regsubst($pe_ver, /\A(\d+\.\d+\.\d+)(?m:.*)\z/, '\1')

  (peadm::pe_db_names($release) - $handled_elsewhere).map |$db| {
    regsubst($db, /^pe-/, '')
  }
}
