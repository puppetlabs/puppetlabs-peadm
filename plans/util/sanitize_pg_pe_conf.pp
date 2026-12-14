# @api private
plan peadm::util::sanitize_pg_pe_conf (
  TargetSpec              $targets,
  Peadm::SingleTargetSpec $primary_host,
) {
  $primary_target = get_target($primary_host)

  $path = '/etc/puppetlabs/enterprise/conf.d/pe.conf'
  # Ensure the pe.conf file on PostgreSQL nodes has the needed values for
  # puppet_primary_host and database_host
  run_task('peadm::read_file', $targets,
    path => $path,
  ).map |$result| {
    # Log the node only: pe.conf can hold credentials.
    out::message("Sanitizing pe.conf on ${result.target.peadm::certname()}")
    $content = peadm::read_file_content(
      $result,
      $path,
      'Check that this node is a PE-PostgreSQL server with Puppet Enterprise installed.',
    )
    $sanitized = $content.parsejson() + {
      'puppet_enterprise::puppet_master_host' => $primary_target.peadm::certname(),
      'puppet_enterprise::puppetdb_database_host'      => $result.target.peadm::certname(),
    }

    # Return the result of file_content_upload. There is only one target
    peadm::file_content_upload(stdlib::to_json_pretty($sanitized), $path, $result.target)[0]
  }
}
