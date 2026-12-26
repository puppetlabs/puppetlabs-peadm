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
    # A JSON parse error quotes the text it could not parse, and pe.conf can
    # hold credentials, so parse with a default (parsejson then returns it
    # instead of raising) and fail without showing the content. Only a JSON
    # object can be merged; null, an array or a string can't.
    $not_json = 'peadm: pe.conf is not JSON'
    $pe_conf = $content.parsejson($not_json)
    unless $pe_conf =~ Hash {
      fail_plan(
        "${path} on ${result.target.peadm::certname()} is not a JSON object, so it cannot be updated. Check the file on that node; it is not shown here because it can hold credentials.", # lint:ignore:140chars
        'peadm/pe-conf-invalid',
        { 'path' => $path, 'target' => $result.target.peadm::certname() },
      )
    }
    $sanitized = $pe_conf + {
      'puppet_enterprise::puppet_master_host' => $primary_target.peadm::certname(),
      'puppet_enterprise::puppetdb_database_host'      => $result.target.peadm::certname(),
    }

    # Return the result of file_content_upload. There is only one target
    peadm::file_content_upload(stdlib::to_json_pretty($sanitized), $path, $result.target)[0]
  }
}
