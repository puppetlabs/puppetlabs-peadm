# @api private
plan peadm::util::sanitize_pg_pe_conf (
  TargetSpec              $targets,
  Peadm::SingleTargetSpec $primary_host,
) {
  $primary_target = get_target($primary_host)

  $path = '/etc/puppetlabs/enterprise/conf.d/pe.conf'
  # Ensure the pe.conf file on PostgreSQL nodes sets
  # puppet_enterprise::puppet_master_host and
  # puppet_enterprise::puppetdb_database_host
  run_task('peadm::read_file', $targets,
    path => $path,
  ).map |$result| {
    # pe.conf can hold credentials, so this plan never prints it. Bolt itself
    # still records the task's raw result: in its info-level logs (including
    # bolt-debug.log), and on the console with --verbose or --stream.
    $certname = $result.target.peadm::certname()
    out::message("Sanitizing pe.conf on ${certname}")
    $content = peadm::read_file_content(
      $result,
      $path,
      'Check that this node is a PE-PostgreSQL server with Puppet Enterprise installed.',
    )
    # A JSON parse error can quote the text it could not parse, so parse with
    # a default (parsejson returns it instead of raising, and also for JSON
    # null or false) and fail without showing the content. Only a JSON object
    # can be merged; anything else (null, a boolean, an array, a string, a
    # number) can't. The default is only a marker that is not a Hash; it is
    # never shown.
    $not_json = 'peadm: pe.conf is not JSON'
    $pe_conf = $content.parsejson($not_json)
    unless $pe_conf =~ Hash {
      fail_plan(
        "${path} on ${certname} is not a JSON object, so it cannot be updated. Check the file on that node; it is not shown here because it can hold credentials.", # lint:ignore:140chars
        'peadm/pe-conf-invalid',
        { 'path' => $path, 'target' => $certname },
      )
    }
    $sanitized = $pe_conf + {
      'puppet_enterprise::puppet_master_host' => $primary_target.peadm::certname(),
      'puppet_enterprise::puppetdb_database_host'      => $certname,
    }

    # Return the result of file_content_upload. There is only one target
    peadm::file_content_upload(stdlib::to_json_pretty($sanitized), $path, $result.target)[0]
  }
}
