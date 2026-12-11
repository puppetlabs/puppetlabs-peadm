# @summary Whether Bolt reaches the given name as the given target
#
# Bolt looks a name up in the inventory case-sensitively, by target name or
# alias, while == on two Strings in the Puppet language ignores case. So this
# compares the Targets: a name that differs from the target's name or alias
# only in case is not the target. Used by peadm::migrate and peadm::restore to
# check that Bolt reaches the new primary by its certname (PE-48713).
#
# @param name
#   The name Bolt must resolve, such as a certname.
# @param target
#   The target the name must resolve to.
function peadm::reaches_as(
  String[1] $name,
  Target    $target,
) >> Boolean {
  get_target($name) == $target
}
