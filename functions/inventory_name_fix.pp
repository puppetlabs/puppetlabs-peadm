# @summary The inventory change that lets Bolt reach a target by a given name
#
# The remediation sentence that peadm::migrate and peadm::restore print when
# Bolt does not reach the new primary by its certname (see
# peadm::reaches_as). Each plan adds what to do next. (PE-48713)
#
# @param name
#   The name Bolt must reach the target by, spelled as it must be in the inventory.
function peadm::inventory_name_fix(
  String[1] $name,
) >> String {
  # lint:ignore:strict_indent
  @("FIX"/L)
    The inventory target must have ${name} as its name, or as its certname var with ${name} also set as its alias, \
    spelled exactly so (Bolt names are case-sensitive), so that Bolt reaches it by that name.
    |- FIX
  # lint:endignore
}
