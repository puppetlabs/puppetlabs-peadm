# @summary Code Manager settings that peadm::get_code_manager_config may carry from a catalog, by Hiera key
#
# peadm::migrate passes the settings that the task carries from the old
# primary catalog to peadm::install as pe_conf_data, which overrides peadm own
# pe.conf keys, so no other key may come in this way. These are the task
# CATALOG_SETTINGS, with r10k_known_hosts under the profile name it is carried
# by (CARRIED_AS_PROFILE); spec/type_aliases/code_manager_setting_spec.rb checks
# that they match.
type Peadm::Code_manager_setting = Enum[
  'puppet_enterprise::master::code_management::forge_baseurl',
  'puppet_enterprise::master::code_management::forge_proxy',
  'puppet_enterprise::master::code_management::git_default_ref',
  'puppet_enterprise::master::code_management::git_oauth_token',
  'puppet_enterprise::master::code_management::git_private_key',
  'puppet_enterprise::master::code_management::git_provider',
  'puppet_enterprise::master::code_management::git_proxy',
  'puppet_enterprise::master::code_management::git_repositories',
  'puppet_enterprise::master::code_management::r10k_config_mode',
  'puppet_enterprise::master::code_management::r10k_proxy',
  'puppet_enterprise::master::code_management::r10k_remote',
  'puppet_enterprise::master::code_manager::authenticate_webhook',
  'puppet_enterprise::master::code_manager::deploy_pool_cleanup_interval',
  'puppet_enterprise::master::code_manager::deploy_pool_size',
  'puppet_enterprise::master::code_manager::download_pool_size',
  'puppet_enterprise::master::code_manager::environmentdir',
  'puppet_enterprise::master::code_manager::full_deploy',
  'puppet_enterprise::master::code_manager::git_settings',
  'puppet_enterprise::master::code_manager::invalid_branches',
  'puppet_enterprise::master::code_manager::private_key',
  'puppet_enterprise::master::code_manager::purge_allowlist',
  'puppet_enterprise::master::code_manager::r10k_trace',
  'puppet_enterprise::master::code_manager::sources',
  'puppet_enterprise::master::code_manager::timeouts_deploy',
  'puppet_enterprise::master::code_manager::timeouts_fetch',
  'puppet_enterprise::master::code_manager::timeouts_hook',
  'puppet_enterprise::master::code_manager::timeouts_shutdown',
  'puppet_enterprise::master::code_manager::timeouts_sync',
  'puppet_enterprise::master::code_manager::timeouts_wait',
  'puppet_enterprise::profile::master::r10k_known_hosts'
]
