# @summary Whether a PE version string can be used to decide which databases exist
#
# Backup and restore choose the app databases by PE version. A version that is
# missing (undef), empty (an empty `pe_build` file) or not of the form
# `X.Y.Z[suffix]` cannot be used for that, and is treated as unknown: the plans
# then warn instead of silently skipping the app databases. A CI or release
# candidate suffix (`2026.1.0-rc3-44-g4f2ca9f`) is fine.
#
# @param pe_ver The PE version string, or undef
# @return `true` when the version starts with `X.Y.Z`
function peadm::pe_version_known (
  Optional[String] $pe_ver = undef,
) >> Boolean {
  $pe_ver =~ String and $pe_ver =~ /\A\d+\.\d+\.\d+/
}
