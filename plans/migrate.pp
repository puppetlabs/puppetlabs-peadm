# @summary Migrate a PE installation to new host(s)
#
# Migrates a PE installation to new host(s). The old primary's Code Manager
# settings are carried across to the new primary, with the SSH key and OAuth
# token files they name: the r10k settings of its PE Master node group
# (remote, deploy key, known hosts, git provider), and those its last catalog
# used wherever they are set, such as several control repos (sources) set in
# Hiera data in the control repo. Settings from the catalog that hold a secret
# are named, not carried; for sources and git_repositories, only the entries
# that hold one are left out (unless all do, or the catalog marks the setting
# Sensitive). Without a cached catalog that it can use, it carries the PE
# Master group's settings only, and warns. It also warns about an old catalog,
# about a private key that any user can read or write and a token file that
# any user can write, and about SSH host keys and conf.d Code Manager settings
# that the migration backup does not carry. See
# documentation/migration/migrating.md.
#
# @param old_primary_host
#   The existing PE primary server that will be migrated from
# @param new_primary_host
#   The new server that will become the PE primary server.
#   Bolt must reach it by its certname: give the target that certname as its name, or set its
#   certname var and also add the certname as its alias, spelled exactly as the certname (Bolt names are case-sensitive).
#   The plan checks this before it connects to any host.
# @param upgrade_version
#   Optional version to upgrade to after migration is complete
# @param replica_host
#   Optional new replica server to be added to the cluster
# @param primary_postgresql_host
#   Optional new primary PostgreSQL server to be added to the cluster
# @param replica_postgresql_host
#   Optional new replica PostgreSQL server to be added to the cluster
# @param license_key_file
#   Optional path to a local PE license file (on the Bolt controller) to
#   install on the new primary. The plan fails before anything is changed if
#   the file does not exist or cannot be read, if it is blank, or if both
#   license_key_file and license_key_content are given. If neither parameter
#   is given, the plan copies the old primary's license, read from
#   /etc/puppetlabs/license.key, or from /etc/puppetlabs/suite-license.lic if
#   license.key is missing, unreadable, blank, or its read task fails. (The old
#   primary's license files are not read when a license is supplied.) When a
#   license is found or supplied, it is installed on the new primary as
#   /etc/puppetlabs/license.key. If none is found or readable, migration
#   continues and the new primary is installed without a license key. The plan
#   prints a message beginning 'Warning:' in that case (and another when the
#   migration finishes), which cannot tell a missing file from an unreadable or
#   blank one. If a read task itself fails, the file path and the task's error
#   message are printed too, even when the other file then supplies a license.
# @param license_key_content
#   Same as license_key_file, but takes the license text instead of a file
#   path. Cannot be combined with license_key_file, and must not be blank.
# @param download_mode
#   How the PE installer reaches the new hosts, for both the install and the
#   optional upgrade. 'direct' (default) has each new host download it
#   itself; 'bolthost' downloads it to the Bolt host and uploads it to the
#   new hosts, so they need no internet access.
# @param pe_installer_source
#   Optional URL of the PE installer for the old cluster's PE version, which
#   is the version the new primary is first installed at. Defaults to the
#   standard public source.
# @param upgrade_pe_installer_source
#   Optional URL of the PE installer for upgrade_version. Only used when
#   upgrade_version is set. Defaults to the standard public source.
# @param keep_backup
#   The migration backup holds PE secrets. It is downloaded to the Bolt
#   project's downloads/backup directory and uploaded to /tmp on the new
#   primary, where peadm::restore also unpacks it and removes the unpacked
#   directory itself when it succeeds. When the migration succeeds, the
#   copies on this machine and the new primary are deleted unless this is
#   true. The old primary's copy is always kept, and the plan says where it
#   is. If the migration fails, nothing is deleted.
plan peadm::migrate (
  Peadm::SingleTargetSpec $old_primary_host,
  Peadm::SingleTargetSpec $new_primary_host,
  Optional[String] $upgrade_version = undef,
  Optional[Peadm::SingleTargetSpec] $replica_host = undef,
  Optional[Peadm::SingleTargetSpec] $primary_postgresql_host = undef,
  Optional[Peadm::SingleTargetSpec] $replica_postgresql_host = undef,
  Optional[String] $license_key_file = undef,
  Optional[String] $license_key_content = undef,
  Peadm::Download_mode $download_mode = 'direct',
  Optional[Stdlib::HTTPSUrl] $pe_installer_source = undef,
  Optional[Stdlib::HTTPSUrl] $upgrade_pe_installer_source = undef,
  Boolean $keep_backup = false,
) {
  # Log parameters for debugging. Do not add license_key_file/license_key_content
  # here: this prints values unmasked.
  peadm::log_plan_parameters({
    'old_primary_host' => $old_primary_host,
    'new_primary_host' => $new_primary_host,
    'replica_host' => $replica_host,
    'primary_postgresql_host' => $primary_postgresql_host,
    'replica_postgresql_host' => $replica_postgresql_host,
    'upgrade_version' => $upgrade_version,
    'download_mode' => $download_mode,
    # Log only the tarball name, as peadm::upgrade does: the URL may carry
    # credentials or a signed token. This keeps it out of the console output;
    # Bolt's debug log still records the parameters of the tasks it runs.
    'pe_installer_source' => $pe_installer_source.then |$url| { $url.regsubst(/[?#].*\z/, '').split('/')[-1] },
    'upgrade_pe_installer_source' => $upgrade_pe_installer_source.then |$url| {
      $url.regsubst(/[?#].*\z/, '').split('/')[-1]
    },
    'keep_backup' => $keep_backup,
  })

  # pre-migration checks
  peadm::assert_supported_bolt_version()
  # Resolve any operator-supplied license now, so that passing both
  # license_key_file and license_key_content fails before any host is touched.
  $supplied_license = peadm::file_or_content('license_key', $license_key_file, $license_key_content)
  if ($license_key_file or $license_key_content) and $supplied_license !~ Pattern[/\S/] {
    # file_or_content has already rejected both being given, so only one is set
    if $license_key_file {
      $blank_param = 'license_key_file'
    } else {
      $blank_param = 'license_key_content'
    }
    fail_plan("${blank_param} was given but is empty or blank")
  }
  if $upgrade_version and $upgrade_version != '' and !empty($upgrade_version) {
    $permit_unsafe_versions = false
    peadm::assert_supported_pe_version($upgrade_version, $permit_unsafe_versions)
  }

  $new_hosts = peadm::flatten_compact([
      $new_primary_host,
      $replica_host ? { undef => [], default => [$replica_host] },
      $primary_postgresql_host ? { undef => [], default => [$primary_postgresql_host] },
      $replica_postgresql_host ? { undef => [], default => [$replica_postgresql_host] },
  ].flatten)
  $all_hosts = peadm::flatten_compact([
      $old_primary_host,
      $new_hosts,
  ].flatten)
  # peadm::restore reaches the new primary by its certname, and refuses the
  # migration when Bolt does not resolve that certname to the new primary's
  # target (PE-48713). Check that here, before anything is backed up or
  # installed.
  $new_primary_target = get_target($new_primary_host)
  $new_primary_certname = $new_primary_target.peadm::certname()
  unless peadm::reaches_as($new_primary_certname, $new_primary_target) {
# lint:ignore:strict_indent
    fail_plan(@("MSG"/L), 'peadm/migration-target-mismatch', { 'target' => $new_primary_target.name, 'certname' => $new_primary_certname })
      new_primary_host ${new_primary_target.name} has the certname ${new_primary_certname}, \
      but Bolt does not reach ${new_primary_certname} as that target. \
      peadm::restore reaches the new primary by its certname, so it would refuse the migration after the backup and the PE install. \
      ${peadm::inventory_name_fix($new_primary_certname)} Then run the migration again.
      |- MSG
# lint:endignore
  }

  run_command('hostname', $all_hosts)  # verify can connect to targets

  # verify the cluster we are migrating from is operational and is a supported architecture
  $cluster = run_task('peadm::get_peadm_config', $old_primary_host).first.value
  $error = getvar('cluster.error')
  if $error {
    fail_plan($error)
  }
  $arch = peadm::assert_supported_architecture(
    getvar('cluster.params.primary_host'),
    getvar('cluster.params.replica_host'),
    getvar('cluster.params.primary_postgresql_host'),
    getvar('cluster.params.replica_postgresql_host'),
    getvar('cluster.params.compiler_hosts'),
  )

  $old_primary_platform = run_task('peadm::precheck', $old_primary_host).first['platform']
  $new_primary_platform = run_task('peadm::precheck', $new_primary_host).first['platform']
  out::message("Old primary platform: ${old_primary_platform}")
  out::message("New primary platform: ${new_primary_platform}")

  # Check the installers before the backup, rather than an hour into the
  # migration. Only the first is needed unless upgrade_version is set.
  if $upgrade_pe_installer_source and empty($upgrade_version) {
    out::message('Ignoring upgrade_pe_installer_source: upgrade_version is not set, so there is no upgrade')
  }
  $installers = {
    'pe_installer_source'         => [$pe_installer_source, getvar('cluster.pe_version'), [$new_primary_host]],
    'upgrade_pe_installer_source' => [$upgrade_pe_installer_source, $upgrade_version, $new_hosts],
  }.filter |$param, $installer| { !empty($installer[1]) }

  $installers.each |$param, $installer| {
    [$source, $version, $download_targets] = $installer
    $tarball_name = "puppet-enterprise-${version}-${new_primary_platform}.tar.gz"

    # peadm::install and peadm::upgrade use the URL's file name as the
    # installer's name, and peadm::upgrade takes the version to upgrade to
    # from it, so a mismatch would install the wrong PE or fail mid-way.
    if $source {
      if $source =~ /[?#]/ {
        # lint:ignore:strict_indent
        fail_plan(@("MSG"/L))
          ${param} can't have a query string or fragment (the part after '?' or \
          '#'): PEADM uses the end of the URL as the installer's file name.
          |-MSG
        # lint:endignore
      }
      $source_name = $source.split('/')[-1]
      unless $source_name == $tarball_name {
        # lint:ignore:strict_indent
        fail_plan(@("MSG"/L))
          ${param} must point to ${tarball_name} (PE ${version} for the new \
          primary's platform), but its file name is ${source_name}.
          |-MSG
        # lint:endignore
      }
    }

    run_plan('peadm::util::check_installer_source', $download_targets,
      source        => $source.lest || { "https://s3.amazonaws.com/pe-builds/released/${version}/${tarball_name}" },
      tarball_name  => $tarball_name,
      download_mode => $download_mode,
    )
  }

  # Code Manager settings (PE-45912). The new primary keeps the PE Master node
  # group from its own install, so install it with the old primary's Code
  # Manager settings: the r10k settings of its PE Master group, and those that
  # its last catalog used (the one its agent cached), and copy every SSH key
  # and OAuth token file they name. This is done before the backup, so if it
  # stops the plan, nothing has been backed up or installed. Messages name
  # settings but never print their values (a remote URL can hold a
  # credential). They do print the names of sources left out because they hold
  # a secret (or their positions, when a name is not a plain one), and the host
  # names and key types of SSH host keys. File paths are printed only when the
  # task finds a file that is not one to copy, when a copy, the delete of its
  # local copy or the chown after the install fails, in the warning about
  # files that add_replica may not copy to a replica, and in the task's notes
  # about the catalog, the files to copy, the SSH host keys file and conf.d
  # files. (With replica_host, add_replica prints the path of each file it
  # copies to the replica, or cannot copy.)
  $old_primary_target = get_targets($old_primary_host)[0]
  # For messages: the hosts may be given as one-element lists, which would
  # print with brackets. ($new_primary_certname is set by the check above.)
  $old_primary_name = $old_primary_target.peadm::certname()
  $new_primary_name = $new_primary_certname
  $old_primary_pe_conf = peadm::get_pe_conf($old_primary_target)
  $code_manager_types = {
    'r10k_remote'       => String[1],
    # The plan copies this file as root to the same path on the new primary.
    # The files that settings from the catalog name are checked against the
    # same type.
    'r10k_private_key'  => Peadm::Code_manager_file_path,
    'r10k_known_hosts'  => Array[Hash],
    'r10k_git_provider' => Enum['rugged', 'shellgit'],
  }
  $code_manager_expected = {
    'r10k_remote'       => 'a non-empty string',
    'r10k_private_key'  => "an absolute file path with no '..' segment or control character, that does not end in '/'",
    'r10k_known_hosts'  => 'an array of hashes, each with a name, type and key, all non-empty text',
    'r10k_git_provider' => "'rugged' or 'shellgit'",
  }
  # catalog: also the settings the old primary's last catalog used, wherever
  # they are set (PE-49231 multi-repo, PE-45758). Without a cached catalog it
  # can use, the task notes that and returns the PE Master group's settings
  # only, with catalog undef.
  $code_manager_read = run_task('peadm::get_code_manager_config', $old_primary_target,
    'catalog'       => true,
    '_catch_errors' => true,
  ).first
  # Bolt wraps _sensitive in Sensitive when it parses real task output; unwrap
  # also accepts a plain value.
  $code_manager_output = $code_manager_read['_sensitive'].unwrap
  # Only the settings in Peadm::Code_manager_setting may come from the
  # catalog: pe_conf_data overrides peadm's own pe.conf keys. A file path
  # that is not text is reported below, by setting.
  $code_manager_read_error = if !$code_manager_read.ok {
    $code_manager_read.error.message
  } elsif !($code_manager_output =~ Struct[{
        'settings'         => Hash[Enum[$code_manager_types.keys], Data],
        'catalog_settings' => Hash[Peadm::Code_manager_setting, Data],
        'key_files'        => Hash[Peadm::Code_manager_setting, Array[Data, 1]],
    }]
    and $code_manager_read['not_carried'] =~ Array[String[1]]
    and $code_manager_read['secrets'] =~ Array[String[1]]
    and $code_manager_read['secret_entries'] =~ Hash[Enum[
        'puppet_enterprise::master::code_manager::sources',
        'puppet_enterprise::master::code_management::git_repositories',
    ], Array[String[1], 1]]
    and $code_manager_read['known_hosts_file'] =~ Struct[{
        'entries' => Array[Struct[{ 'hosts' => Array[String[1], 1], 'type' => String[1] }]],
        'hashed'  => Integer[0],
    }]
    # catalog is null (undef) only without a catalog, and then there is
    # nothing from one.
    and 'catalog' in $code_manager_read.value
    and ($code_manager_read['catalog'] =~ String[1] or (
        $code_manager_read['catalog'] =~ Undef
        and empty($code_manager_output['catalog_settings']) and empty($code_manager_output['key_files'])
        and empty($code_manager_read['secrets']) and empty($code_manager_read['secret_entries'])
    ))) {
    'peadm::get_code_manager_config returned output in an unexpected form'
  }
  if $code_manager_read_error {
    $task_error_kind = $code_manager_read.ok ? { true => undef, default => $code_manager_read.error.kind }
    fail_plan(@("MSG"/L), 'peadm/code-manager-settings-unreadable', { 'task_error_kind' => $task_error_kind })
      Could not read or check the Code Manager settings on ${old_primary_name}. \
      Nothing has been changed: fix the cause, then run peadm::migrate again. \
      Error: ${code_manager_read_error}
      |- MSG
  }

  # What the task notes: which node group it read (that it is not named PE
  # Master, which of several it used, or that several groups could be the PE
  # Infrastructure group); why there is no cached catalog it can use (the
  # warning below says what that leaves out); that the group's data for a
  # Code Manager class had no effect because the old primary's catalog has
  # Code Manager off; that the catalog may be out of date (its age, or its
  # environment); a file to copy that any user can read or write; conf.d
  # files with Code Manager settings; and a file or check it could not read
  # or run.
  # The settings below are checked after this, and a failure can name "the PE
  # Master node group", so say which group it was first.
  # Bolt shows a task's stderr only with --stream, so print it here, and again
  # when the migration finishes.
  $code_manager_notes = $code_manager_read['warnings'] ? {
    Array[String[1]] => $code_manager_read['warnings'],
    default          => [],
  }
  $code_manager_notes.each |$note| {
    out::message("Warning: ${note}")
  }

  # settings: the PE Master group's r10k settings. catalog_settings: what the
  # old primary's last catalog used for the others, by Hiera key (the task
  # leaves out those the group carries). key_files: the SSH key and OAuth token
  # files that the catalog's settings name, by setting, including settings, or
  # entries of them, that hold a secret and are not carried.
  $pe_master_settings = $code_manager_output['settings']
  $catalog_settings = $code_manager_output['catalog_settings']
  $catalog_key_files = $code_manager_output['key_files']
  $pe_conf_path = '/etc/puppetlabs/enterprise/conf.d/pe.conf'
  # r10k_known_hosts comes from the PE Master group, or else from the catalog,
  # which has the value the old primary used wherever it was set, or else from
  # the old primary's pe.conf. PE's installer copies r10k_remote,
  # r10k_private_key and r10k_git_provider from pe.conf into the PE Master
  # group, but not r10k_known_hosts (pe_install::install::classification in PE
  # 2025.12), so a primary installed with peadm::install's r10k_known_hosts
  # has it only in pe.conf. pe.conf is the lowest Hiera layer, so the catalog's
  # value wins over it: it differs only when Hiera data overrides pe.conf.
  $known_hosts_key = 'puppet_enterprise::profile::master::r10k_known_hosts'
  # Where r10k_known_hosts comes from, and its value.
  [$known_hosts_source, $known_hosts] = if 'r10k_known_hosts' in $pe_master_settings {
    ['the PE Master node group', $pe_master_settings['r10k_known_hosts']]
  } elsif $known_hosts_key in $catalog_settings {
    ["the old primary's catalog", $catalog_settings[$known_hosts_key]]
  } else {
    [$pe_conf_path, $old_primary_pe_conf[$known_hosts_key]]
  }
  $code_manager_settings = ({ 'r10k_known_hosts' => $known_hosts } + $pe_master_settings).filter |$_setting, $value| {
    !($value =~ Variant[Undef, String[0, 0], Collection[0, 0]])
  }
  # Each known host needs a name, type and key, or PE's install fails on the new
  # primary, after the backup. Other attributes (such as target) are allowed:
  # unlike Peadm::Known_hosts, which peadm::install uses, the old primary may
  # have been installed without peadm.
  $known_hosts_keys = ['name', 'type', 'key']
  $invalid_settings = $code_manager_types.keys.filter |$setting| {
    $setting in $code_manager_settings and !(
      $code_manager_settings[$setting] =~ $code_manager_types[$setting]
      and ($setting != 'r10k_known_hosts' or $code_manager_settings[$setting].all |$host| {
          $known_hosts_keys.all |$attribute| { $host[$attribute] =~ String[1] }
      })
    )
  }
  # The settings for the new primary's pe.conf, by Hiera key. The PE Master
  # group's win over the catalog's, which leaves them out anyway except for
  # r10k_known_hosts, chosen above.
  $code_manager_pe_conf = $catalog_settings + Hash($code_manager_settings.map |$setting, $value| {
      ["puppet_enterprise::profile::master::${setting}", $value]
  })
  $invalid_key_files = $catalog_key_files.filter |$_setting, $paths| {
    !($paths =~ Array[Peadm::Code_manager_file_path])
  }.keys
  unless empty($invalid_settings) and empty($invalid_key_files) {
    $invalid_setting_descriptions = $invalid_settings.map |$setting| {
      $source = $setting ? { 'r10k_known_hosts' => $known_hosts_source, default => 'the PE Master node group' }
      "puppet_enterprise::profile::master::${setting} in ${source} (expected ${code_manager_expected[$setting]})"
    }
    $invalid_key_file_descriptions = $invalid_key_files.map |$setting| {
      "${setting} in the old primary's catalog (expected files named by absolute paths with no '..' segment or control character, that do not end in '/')"
    }
    $invalid_descriptions = ($invalid_setting_descriptions + $invalid_key_file_descriptions).join(', ')
    $from_catalog = !empty($invalid_key_files) or ('r10k_known_hosts' in $invalid_settings and $known_hosts_source =~ /catalog/)
    $catalog_note = $from_catalog ? {
      true    => " A setting from the catalog is fixed where it is set (Hiera data in the control repo, pe.conf, or the PE Master node \
group's configuration data), and then Puppet must run on ${old_primary_name} so that its cached catalog has the change.",
      default => '',
    }
    fail_plan(@("MSG"/L), 'peadm/invalid-code-manager-settings')
      These Code Manager settings on ${old_primary_name} have values of the wrong type: ${invalid_descriptions}. \
      Nothing has been changed: fix them on ${old_primary_name}, then run peadm::migrate again.${catalog_note}
      |- MSG
  }
  # The file r10k reads SSH host keys from (KNOWN_HOSTS_FILE in the task),
  # which the migration backup does not carry. PE writes r10k_known_hosts
  # into it with sshkey, each entry as its name and host_aliases, so those
  # are written again on the new primary: name the host names of each entry
  # that r10k_known_hosts does not cover for the entry's key type, at most 5
  # of an entry and 20 entries. sshkey writes the short key type names as the
  # full ones. Hashed host names cannot be compared, so they are counted.
  $known_hosts_path = '/opt/puppetlabs/server/data/puppetserver/.ssh/known_hosts'
  $key_type_names = {
    'rsa'        => 'ssh-rsa',
    'dsa'        => 'ssh-dss',
    'ed25519'    => 'ssh-ed25519',
    'ecdsa-sk'   => 'sk-ecdsa-sha2-nistp256@openssh.com',
    'ed25519-sk' => 'sk-ssh-ed25519@openssh.com',
  }
  $known_hosts_file = $code_manager_read['known_hosts_file']
  $known_hosts_listed = $known_hosts ? { Array[Hash] => $known_hosts, default => [] }
  $unlisted_entries = $known_hosts_file['entries'].map |$entry| {
    $covered = $known_hosts_listed.filter |$host| {
      ($key_type_names[$host['type']].lest || { $host['type'] }) == $entry['type']
    }.map |$host| {
      $aliases = $host['host_aliases'] ? {
        Array   => $host['host_aliases'],
        String  => [$host['host_aliases']],
        default => [],
      }
      [$host['name']] + $aliases
    }.flatten
    $uncovered = $entry['hosts'].filter |$name| { !($name in $covered) }
    empty($uncovered) ? {
      true    => undef,
      default => $entry + { 'hosts' => $uncovered },
    }
  }.filter |$entry| { $entry =~ NotUndef }
  $unlisted_host_keys = $unlisted_entries.map |$entry| {
    $more_hosts = ($entry['hosts'].length > 5) ? {
      true    => " and ${entry['hosts'].length - 5} more",
      default => '',
    }
    "${entry['hosts'][0, 5].join(',')}${more_hosts} (${entry['type']})"
  }
  $unlisted_shown = ($unlisted_host_keys.length > 20) ? {
    true    => $unlisted_host_keys[0, 20] + ["and ${unlisted_host_keys.length - 20} more"],
    default => $unlisted_host_keys,
  }
  $unlisted_part = empty($unlisted_shown) ? {
    true    => [],
    default => ["SSH host keys that r10k_known_hosts does not list: ${unlisted_shown.join(', ')}"],
  }
  $hashed_part = $known_hosts_file['hashed'] ? {
    0       => [],
    1       => ['1 entry whose host names are hashed, which cannot be checked against r10k_known_hosts'],
    default => ["${known_hosts_file['hashed']} entries whose host names are hashed, which cannot be checked against r10k_known_hosts"],
  }
  $host_key_parts = $unlisted_part + $hashed_part
  # Hashed entries, and a certificate authority's key (its type starts with a
  # marker such as @cert-authority), which sshkey cannot write, are carried
  # only by copying the file.
  $copy_the_file = 'copy the file to the same path on the new primary'
  $host_key_advice = if empty($unlisted_entries) {
    'copy it to the same path on the new primary'
  } elsif $unlisted_entries.any |$entry| { $entry['type'] =~ /\A@/ } {
    "add those hosts to r10k_known_hosts (not a @cert-authority key, which only copying the file carries), or ${copy_the_file}"
  } elsif $known_hosts_file['hashed'] > 0 {
    "add those hosts to r10k_known_hosts, or ${copy_the_file} (only copying it carries the hashed entries)"
  } else {
    "add those hosts to r10k_known_hosts, or ${copy_the_file}"
  }
  $known_hosts_warning = if empty($host_key_parts) {
    undef
  } else {
    @("MSG"/L)
      ${known_hosts_path} on ${old_primary_name} has ${host_key_parts.join('; and ')}. \
      The migration does not carry that file: ${host_key_advice}, before Code Manager deploys there.
      |- MSG
  }
  if $known_hosts_warning {
    out::message("Warning: ${known_hosts_warning}")
  }
  $code_manager_not_carried = $code_manager_read['not_carried']
  $code_manager_not_carried.each |$setting| {
    out::message(@("MSG"/L))
      Warning: ${setting} is set on the old primary but is not carried across. \
      Set it on the new primary after the migration.
      |- MSG
  }
  $code_manager_secrets = $code_manager_read['secrets']
  # When the task leaves out sources or git_repositories whole (every entry
  # holds a secret, or the catalog marks it Sensitive), the warning says what
  # that loses.
  # sources lists the repositories to deploy (without it, Code Manager
  # deploys r10k_remote alone); git_repositories holds Git settings (keys,
  # tokens, proxies) for repositories, matched by their remote.
  # (Heredocs here are assigned to a variable before they are used:
  # puppet-lint's strict_indent, which rake lint turns off, misreads one that
  # is an argument or a hash value.)
  $sources_note = @(NOTE/L)
    so none of the repositories it lists is carried across. \
    Until it is set, Code Manager on the new primary deploys only the repository in r10k_remote, if one is set
    |- NOTE
  $git_repositories_note = @(NOTE/L)
    so the Git settings of none of the repositories it lists are carried across, \
    and Code Manager on the new primary uses the global Git settings for them
    |- NOTE
  $repository_list_notes = {
    'puppet_enterprise::master::code_manager::sources'              => $sources_note,
    'puppet_enterprise::master::code_management::git_repositories' => $git_repositories_note,
  }
  $code_manager_secrets.each |$setting| {
    $not_carried_note = $repository_list_notes[$setting].lest || { 'so it is not carried across' }
    $secret_warning = @("MSG"/L)
      Warning: ${setting} is set on the old primary but holds a secret, ${not_carried_note}. \
      Set it on the new primary after the migration.
      |- MSG
    out::message($secret_warning)
  }
  # The settings carried without their entries that hold a secret, each with
  # labels for those entries (a source's name, or a position counting from
  # 0). Adding them back means setting the whole setting, which then
  # overrides the carried one.
  $code_manager_secret_entries = $code_manager_read['secret_entries']
  $entry_losses = {
    'puppet_enterprise::master::code_manager::sources'              => 'does not deploy them',
    'puppet_enterprise::master::code_management::git_repositories' => 'uses the global Git settings for those repositories',
  }
  $code_manager_secret_entries.each |$setting, $entries| {
    $positions_note = ($entries.any |$label| { $label =~ /\A\[\d+\]\z/ }) ? {
      true    => ' (positions count from 0)',
      default => '',
    }
    $entries_warning = @("MSG"/L)
      Warning: ${setting} is carried across without these entries, which hold a secret: ${entries.join(', ')}${positions_note}. \
      Until you add them, by setting the whole setting on the new primary after the migration, Code Manager there \
      ${entry_losses[$setting]}.
      |- MSG
    out::message($entries_warning)
  }
  # Without a catalog that the task can use (its note says why), only the PE
  # Master group's settings are carried, with r10k_known_hosts from pe.conf.
  $no_catalog_warning = if $code_manager_read['catalog'] =~ Undef {
    @("MSG"/L)
      without the old primary's catalog, only the r10k_remote, r10k_private_key, r10k_known_hosts and \
      r10k_git_provider of its PE Master node group are carried (r10k_known_hosts from its pe.conf, if the group \
      does not set it), and only the r10k_private_key file, if one is set, is copied. Other Code Manager settings are \
      not carried. Those set outside the group, such as in Hiera data in the control repo, are neither carried nor \
      named, and the files they name are not copied: set them on the new primary after the migration (to have them \
      carried, run Puppet on ${old_primary_name} before you run peadm::migrate).
      |- MSG
  }
  if $no_catalog_warning {
    out::message("Warning: ${no_catalog_warning}")
  }
  $catalog_carried = $catalog_settings.keys
  unless empty($catalog_carried) {
    $catalog_message = @("MSG"/L)
      These Code Manager settings are carried from the old primary's last Puppet catalog (${code_manager_read['catalog']}), \
      which has them wherever they are set, such as in Hiera data in the control repo, in pe.conf, or in the PE Master node \
      group's configuration data: ${catalog_carried.join(', ')}. The new primary gets them in its pe.conf, where Hiera data \
      in the control repo and node group configuration data override them.
      |- MSG
    out::message($catalog_message)
  }

  # The private key and OAuth token files: the PE Master group's deploy key, and
  # those that settings from the catalog name, including settings that hold a
  # secret, each once (repositories can share a key). The task has checked
  # each one. Each goes through the Bolt project's downloads directory, like
  # the backup below. Its local copy is deleted whether or not the copy to the
  # new primary works.
  $code_manager_files = ([$code_manager_settings['r10k_private_key']] + $catalog_key_files.values.flatten).filter |$path| {
    $path =~ String[1]
  }.unique
  $code_manager_files.each |$index, $code_manager_file| {
    # If this copy fails, the keys before it are on the new primary already.
    $copied = $code_manager_files[0, $index]
    $copied_note = empty($copied) ? {
      true    => '',
      default => " These Code Manager files were copied to ${new_primary_name} before it: ${copied.join(', ')}.",
    }
    # The local copy keeps the key's own mode (at least 0600), so a key with
    # group or other read bits is private only because the directory is.
    $key_private_error = peadm::private_download_dir('code-manager-key')
    if $key_private_error {
      $private_dir_error = @("MSG"/L)
        Could not copy the Code Manager file ${code_manager_file} from ${old_primary_name} to ${new_primary_name}: \
        could not make the Bolt project's downloads/code-manager-key directory private (${key_private_error}). \
        Nothing has been backed up or installed yet: fix that directory on this machine, then run peadm::migrate again.${copied_note}
        |- MSG
      fail_plan($private_dir_error, 'peadm/deploy-key-copy-failed')
    }
    $key_download = download_file($code_manager_file, 'code-manager-key', $old_primary_target, '_catch_errors' => true).first
    if $key_download.ok {
      # As peadm::install does. The key goes to pe-puppet after the install
      # (see below).
      # stdlib::shell_escape, not shellquote: for a path that has a ' and a !
      # shellquote writes "...\!..." in double quotes, which a shell reads as
      # another path.
      $key_dir_command = "mkdir -p ${stdlib::shell_escape(dirname($code_manager_file))}"
      $key_dir = run_command($key_dir_command, $new_primary_host, '_catch_errors' => true).first
      $key_upload = $key_dir.ok ? {
        true    => upload_file($key_download['path'], $code_manager_file, $new_primary_host, '_catch_errors' => true).first,
        default => $key_dir,
      }
      $key_copy = $key_upload.ok ? {
        true    => run_command("chmod 0600 ${stdlib::shell_escape($code_manager_file)}", $new_primary_host, '_catch_errors' => true).first,
        default => $key_upload,
      }
      # See peadm::delete_local_file for why this is not file::delete.
      $key_local_error = peadm::delete_local_file($key_download['path'])
    } else {
      $key_copy = $key_download
      $key_local_error = undef
    }
    if $key_copy.ok {
      if $key_local_error {
        fail_plan(@("MSG"/L), 'peadm/deploy-key-copy-failed')
          The Code Manager file ${code_manager_file} was copied from ${old_primary_name} to ${new_primary_name}, \
          but its copy ${key_download['path']} on this machine could not be deleted: ${key_local_error}. \
          Nothing has been backed up or installed yet: delete the copy yourself, then run peadm::migrate again.${copied_note}
          |- MSG
      }
    } else {
      # A failed command's error message only gives the exit code; its output
      # says why. Stripping text that is not valid UTF-8 raises, so sanitize
      # it first. Bolt's message for a failed file transfer comes from net-scp
      # as binary text that quotes the path, which Puppet can't join with a
      # UTF-8 path that has a non-ASCII character, so sanitize that too.
      $key_copy_text = $key_copy['merged_output'] ? {
        String  => peadm::sanitize_log_text($key_copy['merged_output'], 1000).strip,
        default => '',
      }
      $key_copy_output = empty($key_copy_text) ? {
        true    => '',
        default => ": ${key_copy_text}",
      }
      $key_copy_error = peadm::sanitize_log_text($key_copy.error.message, 1000)
      $key_local_note = $key_local_error ? {
        String  => " The copy ${key_download['path']} on this machine could not be deleted either (${key_local_error}): delete it yourself.",
        default => '',
      }
      fail_plan(@("MSG"/L), 'peadm/deploy-key-copy-failed')
        Could not copy the Code Manager file ${code_manager_file} from ${old_primary_name} to ${new_primary_name}. \
        Nothing has been backed up or installed yet, but the key or its directory may already be on ${new_primary_name}: \
        fix the cause, then run peadm::migrate again. Error: ${key_copy_error}${key_copy_output}${key_local_note}${copied_note}
        |- MSG
    }
  }

  # add_replica copies the files that the new primary's settings name
  # (PE-48752), so it skips a file that only a setting that is not carried
  # names (one that holds a secret), or that only some entries of a setting
  # carried without its secret entries (git_repositories) name: key_files has
  # the files of every entry of such a setting. Those files are on the new
  # primary already, so list them for the operator to copy to the replica.
  $not_carried_settings = $code_manager_secrets + $code_manager_secret_entries.keys
  $carried_files = [$code_manager_settings['r10k_private_key']] + $catalog_key_files.filter |$setting, $_paths| {
    !($setting in $not_carried_settings)
  }.values.flatten
  $secret_files = $code_manager_files - $carried_files
  $replica_files_warning = if $replica_host and !empty($secret_files) {
    $replica_name = get_targets($replica_host)[0].peadm::certname()
    @("MSG"/L)
      add_replica copies to ${replica_name} only the Code Manager files that settings on ${new_primary_name} name, \
      and these were copied to ${new_primary_name} for settings that migrate does not carry, or carries without some of \
      their entries: ${secret_files.join(', ')}. Once you set those on ${new_primary_name}, copy any of these files that \
      ${replica_name} does not have from ${new_primary_name} to the same paths on ${replica_name}, owned by pe-puppet \
      with mode 0600, before you promote it.
      |- MSG
  }

  $backup_file = run_plan('peadm::backup', $old_primary_host, {
      backup_type => 'migration',
  })

  # Say where the backup is as soon as it exists, so the output has it even if
  # the download fails.
  out::message(@("MSG"/L))
    The migration backup holds PE secrets. It is at ${old_primary_name}:${backup_file['path']}. \
    If the migration fails, nothing is deleted.
    |- MSG

  $download_results = download_file($backup_file['path'], 'backup', $old_primary_host)
  $download_path = $download_results[0]['path']

  $backup_filename = basename($backup_file['path'])
  $remote_backup_path = "/tmp/${backup_filename}"
  # Where peadm::restore unpacks it.
  $remote_backup_directory = "/tmp/${basename($backup_filename, '.tar.gz')}"

  # Say where every copy of the backup is, before the upload and the restore, so
  # the output has it even if either fails. Nothing is deleted then (PE-48753).
  $backup_copies = "${old_primary_name}:${backup_file['path']}, this machine:${download_path}, ${new_primary_name}:${remote_backup_path}"
  $unpacked_copy = "${new_primary_name}:${remote_backup_directory}"
  out::message(@("MSG"/L))
    The migration backup holds PE secrets. Copies: ${backup_copies}. \
    If the migration succeeds, the last two are deleted unless keep_backup is true. \
    peadm::restore unpacks the last one to ${unpacked_copy} and removes that directory itself \
    when it succeeds; if it fails, delete the directory yourself.
    |- MSG

  upload_file($download_path, $remote_backup_path, $new_primary_host)

  $old_primary_password = $old_primary_pe_conf['console_admin_password']
  $old_peadm_config = run_task('peadm::get_peadm_config', $old_primary_target).first.value

  # An operator-supplied license (never blank, checked above) wins; otherwise
  # carry the old primary's license across. Reads use _catch_errors because an
  # unreadable license must not abort the migration. If the read task itself
  # fails (e.g. no python on the old primary) the file path and Bolt's error
  # message are printed. A missing or unreadable file is not a task failure:
  # peadm::read_file returns null content, so it is indistinguishable from no
  # license and is covered by the 'none found or readable' message. So is a
  # readable file that python cannot decode, where the task prints invalid JSON
  # and still exits 0. A blank file counts as no license.
  #
  # The license travels as a plain String, as it does through peadm::install,
  # so Bolt can show it: on the console with -v or --log-level debug, and in
  # bolt-debug.log. Never interpolate it into a message.
  #
  # The 'Could not read' messages below print error.message, which Bolt builds
  # and which, for a failed task, can include the task's own output. The only
  # way peadm::read_file exits non-zero is when it finds no python, and then it
  # prints fixed text, never file contents. Keep it that way.
  $license_key_path = '/etc/puppetlabs/license.key'
  $suite_license_path = '/etc/puppetlabs/suite-license.lic'
  if $supplied_license =~ Pattern[/\S/] {
    $install_license_content = $supplied_license
    $license_source = 'operator-supplied'
  } else {
    $primary_result = run_task('peadm::read_file', $old_primary_target,
      path => $license_key_path,
      _catch_errors => true
    ).first
    unless $primary_result.ok {
      out::message("Could not read ${license_key_path} on the old primary: ${primary_result.error.message}")
    }
    $primary_license = $primary_result['content']
    if $primary_license =~ Pattern[/\S/] {
      $install_license_content = $primary_license
      $license_source = "${license_key_path} on the old primary"
    } else {
      $suite_result = run_task('peadm::read_file', $old_primary_target,
        path => $suite_license_path,
        _catch_errors => true
      ).first
      unless $suite_result.ok {
        out::message("Could not read ${suite_license_path} on the old primary: ${suite_result.error.message}")
      }
      $suite_license = $suite_result['content']
      if $suite_license =~ Pattern[/\S/] {
        $install_license_content = $suite_license
        $license_source = "${suite_license_path} on the old primary"
      } else {
        $install_license_content = undef
        $license_source = 'none found or readable, the new primary will be installed without a license key'
      }
    }
  }
  # $license_source is a fixed string, never the license itself. Keep it that way.
  if $install_license_content {
    out::message("PE license for the new primary: ${license_source}")
  } else {
    out::message("Warning: PE license for the new primary: ${license_source}")
  }

  run_plan('peadm::install', {
      primary_host                => $new_primary_host,
      console_password            => $old_primary_password,
      code_manager_auto_configure => true,
      download_mode               => $download_mode,
      pe_installer_source         => $pe_installer_source,
      version                     => $old_peadm_config['pe_version'],
      license_key_content         => $install_license_content,
      pe_conf_data                => $code_manager_pe_conf,
  })

  # Code Manager runs as pe-puppet, which exists only now that PE is installed.
  # Only when git_private_key is set does PE give pe-puppet the files under
  # /etc/puppetlabs/puppetserver/ssh and that key, so give pe-puppet every file
  # copied. -h: a file that has become a symbolic link is not followed. A
  # failure is not worth stopping for once PE is installed (decision 0001,
  # row 22), so it is a warning, repeated when the migration finishes.
  $key_owner_warning = if !empty($code_manager_files) {
    $escaped_keys = $code_manager_files.map |$key| { stdlib::shell_escape($key) }.join(' ')
    $key_owner = run_command("chown -h pe-puppet:pe-puppet ${escaped_keys}", $new_primary_host, '_catch_errors' => true).first
    if !$key_owner.ok {
      $key_owner_text = $key_owner['merged_output'] ? {
        String  => peadm::sanitize_log_text($key_owner['merged_output'], 1000).strip,
        default => '',
      }
      $key_owner_output = empty($key_owner_text) ? {
        true    => '',
        default => ": ${key_owner_text}",
      }
      @("MSG"/L)
        could not give the Code Manager files on ${new_primary_name} to the pe-puppet user, which Code Manager runs as: \
        ${code_manager_files.join(', ')}. Run 'chown pe-puppet:pe-puppet' on them yourself. \
        Error: ${peadm::sanitize_log_text($key_owner.error.message, 1000)}${key_owner_output}
        |- MSG
    }
  }
  if $key_owner_warning {
    out::message("Warning: ${key_owner_warning}")
  }

  run_plan('peadm::restore', {
      targets          => $new_primary_host,
      restore_type     => 'migration',
      input_file       => $remote_backup_path,
      console_password => $old_primary_password,
  })

  $node_types = {
    'primary_host'             => $old_peadm_config['params']['primary_host'],
    'replica_host'             => $old_peadm_config['params']['replica_host'],
    'primary_postgresql_host'  => $old_peadm_config['params']['primary_postgresql_host'],
    'replica_postgresql_host'  => $old_peadm_config['params']['replica_postgresql_host'],
    'compilers'                => $old_peadm_config['params']['compilers'],
    'legacy_compilers'         => $old_peadm_config['params']['legacy_compilers'],
  }

  $nodes_to_purge = $node_types.reduce([]) |$memo, $entry| {
    $value = $entry[1]

    if empty($value) {
      $memo
    }
    elsif $value =~ Array {
      $memo + $value.filter |$node| { !empty($node) }
    }
    else {
      $memo + [$value]
    }
  }

  out::message("Nodes to purge: ${nodes_to_purge}")

  if !empty($nodes_to_purge) {
    out::message('Purging nodes from old configuration individually')
    $nodes_to_purge.each |$node| {
      out::message("Purging node: ${node}")
      run_command("/opt/puppetlabs/bin/puppet node purge ${stdlib::shell_escape($node)}", $new_primary_host)
    }

    # The new primary builds its file-sync client list from PuppetDB when it
    # runs Puppet, and restore's last run, before this purge, still found the old
    # nodes there. The first Puppet run after the purge also changed its CA
    # infrastructure inventory and client-tools node list, among other settings
    # (seen on a live migration, PE 2025.12.1). Until that run they name the
    # purged nodes, and a `puppet-code deploy --wait` waits on the purged primary
    # until the sync timeout (PE-48756). So run Puppet on the new primary once,
    # straight after the purge.
    #
    # A failed run is a warning, not a failed plan: before PE-48756 the steps
    # below ran with no Puppet run after the purge, so they don't need one, and
    # the wait below fails the plan if a failed run left pe-puppetserver down.
    # Stopping here would skip those steps (adding the database and replica
    # hosts, enabling the agent, the upgrade and the backup cleanup) for lists
    # that the next successful run clears. The warning says how to get that run
    # (documentation/decisions/0001-failures-that-may-end-with-warnings.md, row 21).
    $post_purge_run = run_task('peadm::puppet_runonce', $new_primary_host, '_catch_errors' => true).first
    unless $post_purge_run.ok {
      # The task prints a line of its own (its wait for a run in progress) before
      # Puppet's output, so drop it. The task runs Puppet without colour, so
      # removing colour codes is only a safeguard.
      $post_purge_output = $post_purge_run['_output'] ? {
        String  => $post_purge_run['_output'].regsubst(/\ACheck for and wait up to [^\n]*\n/, '').regsubst(/\e\[[0-9;]*m/, '', 'G'),
        default => '',
      }
      # Puppet prints an error in the middle of a run: what follows is the
      # resources it skipped because of it, and the run time. So show the Error
      # lines, from anywhere in the output, up to 500 characters (501 here, to
      # see whether there are more).
      $post_purge_error_lines = $post_purge_output.split(/\r?\n/).filter |$line| { $line =~ /\A\s*Error: / }
      $post_purge_errors = peadm::sanitize_log_text($post_purge_error_lines.join("\n"), 501)
      # Otherwise show the end of the output. sanitize_log_text keeps the start of
      # its text, so give it only the last 2000 characters (the whole output when
      # it is shorter), which normally leaves at least 500 after line breaks are
      # folded and surrounding blanks stripped (Puppet starts every line with its
      # level).
      $post_purge_tail = peadm::sanitize_log_text($post_purge_output[-2000, 2000], 2000).strip
      $post_purge_detail = if $post_purge_errors.length > 500 {
        "${post_purge_errors[0, 500]}..."
      } elsif !empty($post_purge_errors) {
        $post_purge_errors
      } elsif $post_purge_tail.length > 500 {
        "...${post_purge_tail[-500, 500]}"
      } elsif !empty($post_purge_tail) {
        $post_purge_tail
      } else {
        # Bolt's message can end in a line break, and hold the task's stderr.
        $post_purge_message = peadm::sanitize_log_text($post_purge_run.error.message, 501).strip
        $post_purge_message.length > 500 ? {
          true    => "${post_purge_message[0, 500]}...",
          default => $post_purge_message,
        }
      }
      out::message(@("MSG"/L))
        WARN  The Puppet run on the new primary ${new_primary_name}, after purging the old nodes, failed \
        (${post_purge_detail}). Until a Puppet run there succeeds, its file-sync client list, CA inventory, \
        client-tools node list and other settings may still name the purged nodes, and a \
        'puppet-code deploy --wait' may wait on one. Next: fix the cause shown, then run 'puppet agent -t' \
        on ${new_primary_name}.
        |- MSG
    }
    # A Puppet run on the primary can leave pe-puppetserver restarting, and the
    # steps below call it; restore waits after its own run for the same reason.
    # This checks pe-puppetserver's status (port 8140) only, not PuppetDB, the
    # console or the orchestrator.
    peadm::wait_until_service_ready('all', $new_primary_host)
  } else {
    out::message('No nodes to purge from old configuration')
  }

  # provision a postgresql host if one is provided
  if $primary_postgresql_host {
    run_plan('peadm::add_database', targets => $primary_postgresql_host,
      primary_host => $new_primary_host,
      is_migration => true,
    )
    # provision a replica postgresql host if one is provided
    if $replica_postgresql_host {
      run_plan('peadm::add_database', targets => $replica_postgresql_host,
        primary_host => $new_primary_host,
        is_migration => true,
      )
    }
  }

  # provision a replica if one is provided
  if $replica_host {
    # Say which files add_replica may not copy before it runs, so that a
    # failure there does not lose the warning, and again when the migration
    # finishes.
    if $replica_files_warning {
      out::message("Warning: ${replica_files_warning}")
    }
    run_plan('peadm::add_replica', {
        primary_host => $new_primary_host,
        replica_host => $replica_host,
        replica_postgresql_host => $replica_postgresql_host,
    })
  }

  # ensure puppet agent enabled on the hosts we migrated to
  run_command('/opt/puppetlabs/bin/puppet agent --enable', $new_hosts)

  if $upgrade_version and $upgrade_version != '' and !empty($upgrade_version) {
    run_plan('peadm::upgrade', {
        primary_host                => $new_primary_host,
        version                     => $upgrade_version,
        download_mode               => $download_mode,
        pe_installer_source         => $upgrade_pe_installer_source,
        replica_host                => $replica_host,
        primary_postgresql_host     => $primary_postgresql_host,
        replica_postgresql_host     => $replica_postgresql_host,
    })
  }

  # Say it again now the migration has finished, so it is not lost among the
  # progress output of a long run.
  unless $install_license_content {
    out::message('Warning: migration finished but no license key was installed on the new primary')
  }
  $entries_not_carried = $code_manager_secret_entries.map |$setting, $entries| {
    $positions_note = ($entries.any |$label| { $label =~ /\A\[\d+\]\z/ }) ? {
      true    => ', positions count from 0',
      default => '',
    }
    "${setting} (entries ${entries.join(', ')}${positions_note}; set the whole setting)"
  }
  $not_carried_at_end = ($code_manager_not_carried + $code_manager_secrets + $entries_not_carried).unique
  unless empty($not_carried_at_end) {
    out::message(@("MSG"/L))
      Warning: migration finished, but these Code Manager settings on the old primary were not carried across, or not in full: \
      ${not_carried_at_end.join(', ')}. Set them on the new primary.
      |- MSG
  }
  unless empty($catalog_carried) {
    $catalog_message_at_end = @("MSG"/L)
      Migration finished. These Code Manager settings were carried from the old primary's catalog, \
      and are in the new primary's pe.conf: ${catalog_carried.join(', ')}.
      |- MSG
    out::message($catalog_message_at_end)
  }
  if $no_catalog_warning {
    out::message("Warning: migration finished, but ${no_catalog_warning}")
  }
  if $key_owner_warning {
    out::message("Warning: migration finished, but it ${key_owner_warning}")
  }
  if $known_hosts_warning {
    out::message("Warning: migration finished, but ${known_hosts_warning}")
  }
  if $replica_files_warning {
    out::message("Warning: migration finished, but ${replica_files_warning}")
  }
  unless empty($code_manager_notes) {
    out::message("Warning: migration finished. About the old primary's Code Manager settings: ${code_manager_notes.join(' ')}")
  }

  # The migration has succeeded, so delete the backup copies it made (PE-48753).
  # The old primary's copy is the operator's to keep or delete.
  if $keep_backup {
    out::message(@("MSG"/L))
      Kept the migration backup copies, as keep_backup is true: ${backup_copies}. \
      They hold PE secrets: delete them once you no longer need them.
      |- MSG
  } else {
    # See peadm::delete_local_file for why this is not file::delete. A failure
    # is reported below, after the new primary's copies are deleted and the old
    # primary's is named.
    $local_cleanup_error = peadm::delete_local_file($download_path)
    if $local_cleanup_error {
      $local_cleanup_failure = ["this machine:${download_path} (${local_cleanup_error})"]
    } else {
      out::message("Removed the migration backup copy ${download_path} on this machine.")
      $local_cleanup_failure = []
    }

    $remote_cleanup = run_command(
      "rm -rf ${shellquote($remote_backup_path)} ${shellquote($remote_backup_directory)}",
      $new_primary_host,
      '_catch_errors' => true,
    ).first
    if $remote_cleanup.ok {
      out::message("Removed the migration backup copies ${remote_backup_path} and ${remote_backup_directory} on ${new_primary_name}.")
      $remote_cleanup_failure = []
    } else {
      # A failed command's error message only gives the exit code; its output
      # says why. Stripping text that is not valid UTF-8 raises, so sanitize
      # it first.
      $remote_cleanup_text = $remote_cleanup['merged_output'] ? {
        String  => peadm::sanitize_log_text($remote_cleanup['merged_output'], 1000).strip,
        default => '',
      }
      $remote_cleanup_output = empty($remote_cleanup_text) ? {
        true    => '',
        default => ": ${remote_cleanup_text}",
      }
      $remote_cleanup_failure = [
        "${new_primary_name}:${remote_backup_path} and ${remote_backup_directory} (${remote_cleanup.error.message}${remote_cleanup_output})",
      ]
    }

    out::message(@("MSG"/L))
      The old primary's migration backup is still at ${old_primary_name}:${backup_file['path']}. \
      It holds PE secrets: delete it, or archive it somewhere safe.
      |- MSG

    $cleanup_failures = $local_cleanup_failure + $remote_cleanup_failure
    unless empty($cleanup_failures) {
      fail_plan(@("MSG"/L), 'peadm/backup-cleanup-failed')
        Migration finished, but these migration backup copies could not be deleted: ${cleanup_failures.join('; ')}. \
        They hold PE secrets: delete them yourself.
        |- MSG
    }
  }
}
