# @summary App database options whose data is encrypted with a service's secret keys, mapped to that service
#
# `puppet-backup` does not save these keys, so backup and restore copy the keys of
# a service together with the dump of its database. The services are the ones
# `peadm::secret_key_services` lists that have an app database. The keys of
# `console-services` and `orchestration-services` go with the `rbac` and
# `orchestrator` options instead.
#
# @return A hash of recovery option name => service name
function peadm::app_db_secret_services () >> Hash[String, String] {
  {
    'infra-assistant' => 'infra-assistant',
    'patching'        => 'patching-service',
    'workflow'        => 'workflow-service',
  }
}
