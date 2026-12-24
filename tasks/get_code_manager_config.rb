#!/opt/puppetlabs/puppet/bin/ruby
# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'
require 'etc'
require 'puppet'
require 'timeout'
require 'zlib'

# Reads the Code Manager settings of the PE Master node group, for
# peadm::migrate to carry across to the new primary (PE-45912); or, with
# files_only (see below), the files they name, for peadm::add_replica to copy
# to a new replica (PE-48752). Prints, without files_only:
#
#   {"_sensitive": {"settings": {...}}, "not_carried": [...], "warnings": [...]}
#
# settings: the CARRIED settings of puppet_enterprise::profile::master, from
# the group's class parameters or, failing that, its configuration data. Bolt
# wraps _sensitive in Sensitive once it has parsed the output. (With --stream,
# Bolt prints the raw output first, values included.)
#
# not_carried: names only, never values, of the other Code Manager settings
# on the group: r10k_* and code_manager_* class parameters and configuration
# data of the profile class, and configuration data of the Code Manager
# classes. code_manager_auto_configure is left out because peadm::migrate
# always turns it on. Empty settings are left out.
#
# warnings: only when there are some, and only on success. What the task
# decided that the operator may want to know: about which node group it read,
# that it read a group that is not named PE Master, which of several groups it
# used and which it did not, and that several groups could be the PE
# Infrastructure group; and, with catalog or files_only, that there is no
# cached catalog it can use (see usable_catalog), that the catalog may be out
# of date (see check_catalog_age and check_catalog_environment), that a file
# to copy can be read or written by any user (see check_file), and that a
# check that only warns could not run (see advisory); with files_only, that
# the catalog could not be read, or used, and that it is older than the PE
# Master group's settings (see usable_catalog, read_catalog and
# check_current), which stop the task with catalog; with catalog only, that
# the group's configuration data for a Code Manager class had no
# effect because the catalog has Code Manager off (see check_current), that
# Puppet Server's conf.d has Code Manager settings outside PE's own files (see
# check_confd), and that a file it checks could not be read. Node group names
# and ids, file paths, class names, environment names, durations, byte
# counts, error classes, system error messages, this task's own source lines
# and this node's certname only, never setting values. The same lines go to stderr, which Bolt shows
# only with --stream, so peadm::migrate and peadm::util::copy_code_manager_files
# print them.
#
# With the catalog parameter true (peadm::migrate only), it also reads the
# values that this node's last catalog used for the two Code Manager classes,
# wherever they were set: Hiera data in the control repo, such as
# node-specific data (PE-45758), pe.conf, or the PE Master group's
# configuration data. It reads the catalog this node's agent cached
# (catalog_path), which only root can read, not the one in PuppetDB: any
# server that PuppetDB lets submit catalogs, such as a compiler, can submit
# one for this node, and PuppetDB leaves out Sensitive values. It adds:
#
#   _sensitive.catalog_settings: the settings to carry from the catalog, by
#     Hiera key (see CATALOG_SETTINGS and from_catalog).
#   _sensitive.key_files: by setting, the files that the carried settings,
#     and those that hold a secret, name: private keys and OAuth token files
#     (see FILE_SETTINGS and FILE_KEYS). Each one, and the PE Master group's
#     r10k_private_key, is checked first (see check_files): the task fails
#     for a file that is not one to copy, and notes one that is copied all
#     the same but that the operator may want to look at.
#   secrets: names only of the settings left out because they hold a secret
#     (see SECRETS, from_catalog and secret?): sources and git_repositories
#     only when they cannot be split (see split_secret_entries), as when
#     every entry holds one or the catalog marks them Sensitive.
#     Their values never reach the output, apart from the files they name.
#   secret_entries: sources and git_repositories carried without their
#     entries that hold a secret, each with labels for those entries: a
#     source's name, or a position counting from 0 (see
#     split_secret_entries). The entries' values never reach the output,
#     apart from the files they name.
#   known_hosts_file: the entries of the SSH host keys file r10k reads,
#     which the migration does not carry, by host names and key type, never
#     the key, and a count of those whose host names are hashed (see
#     KNOWN_HOSTS_FILE and known_hosts_entries). peadm::migrate names those
#     that the r10k_known_hosts it carries does not list.
#   catalog: which catalog was read: its path, when it was cached and how
#     long ago, and the environment it was compiled in; null without one.
#
# When there is no cached catalog that it can use (none; one that is not
# JSON or not a catalog; one that is not this node's; or one without the
# puppet_enterprise::profile::master class), it notes why (see
# usable_catalog), and adds all of the above as if the catalog had no Code
# Manager settings: catalog_settings, key_files, secrets and secret_entries
# are empty, only the PE Master group's r10k_private_key is checked, the SSH
# host keys file and conf.d are still checked, and catalog is null.
# peadm::migrate then carries the PE Master group's settings only, and says
# what that leaves out. A catalog that exists but cannot be read still fails
# the task.
#
# It fails if the cached catalog is older than the PE Master group's
# configuration data for a setting it carries, or has Code Manager on where
# the group has it off, or off where the group has it on (see check_current).
#
# not_carried then also names the catalog's settings that are named rather
# than carried (NOT_CARRIED), and leaves out those the catalog carries, those
# that have PE's default value, and those that hold a secret.
#
# With the files_only parameter true (peadm::util::copy_code_manager_files,
# which peadm::add_replica runs to copy them to a new replica; PE-48752), it
# reads the cached catalog in the same way, and prints instead (see
# files_to_copy):
#
#   {"files": {...}, "not_copied": [...], "catalog": ..., "warnings": [...]}
#
#   files: the private key and OAuth token files to copy, by path, each with
#     what it is ('private key file' or 'OAuth token file', which the plan
#     checks for): the PE Master group's r10k_private_key, and those that the
#     catalog's settings name, carried or not. Each one is checked as above
#     (see check_file), and only those that pass are here, so each path is
#     safe to print.
#   not_copied: the files that are not, by where they are named, and why
#     (and by path, when that is safe to show).
#   catalog: as above.
#
# Not the settings, which the copy does not need. None of its catalog checks
# fail the task then. A catalog that cannot be used, or cannot be read, or an
# unexpected error while reading it, leaves only the PE Master group's
# r10k_private_key; one that is older than the group's settings, or may be
# out of date, is used all the same: it configured this primary's Code
# Manager when it was applied. The notes say what is not copied, and what to
# copy by hand. It does not check the SSH host keys file or conf.d, which the
# copy does not carry. catalog and files_only cannot both be set.
#
# The PE Master node group is found by where it is and what it has (see
# find_pe_master), and by its name only where that decides between groups or
# where its position can't be used.
#
# On failure, prints {"_error": {...}} and exits 1. Error messages never quote
# class parameters, configuration data or file contents. Apart from node
# group names and ids, and the paths of files that settings name (only when a
# path is absolute, with no '..' segment or control character, and does not
# end in '/') and of the files that those, when symbolic links, link to (on
# the same condition), the
# only outside text they quote is an HTTP error body and network, certificate
# or file error messages.
#
# It runs on a primary (the old one, for peadm::migrate) under its agent's
# Ruby, which is 2.5 on PE 2019.8, so it uses no to_h with a block (2.6), no
# filter_map (2.7), and nothing else newer (see
# spec/unit/task/get_code_manager_config_spec.rb).
class GetCodeManagerConfig
  # There is no cached catalog that the task can use. The message says why,
  # without quoting the catalog.
  class CatalogUnavailable < StandardError; end
  private_constant :CatalogUnavailable
  # There is a cached catalog, but it cannot be read. The message is the
  # system's reason.
  class CatalogUnreadable < StandardError; end
  private_constant :CatalogUnreadable

  CARRIED = ['r10k_remote', 'r10k_private_key', 'r10k_known_hosts', 'r10k_git_provider'].freeze
  PROFILE = 'puppet_enterprise::profile::master'
  PROFILE_SETTING = %r{\A(r10k_|code_manager_)}.freeze
  IGNORED = ['code_manager_auto_configure'].freeze
  CODE_MANAGER = 'puppet_enterprise::master::code_manager'
  CODE_MANAGEMENT = 'puppet_enterprise::master::code_management'
  CODE_MANAGER_CLASSES = [CODE_MANAGER, CODE_MANAGEMENT].freeze
  GROUPS_PATH = '/classifier-api/v1/groups'
  CLASSIFIER_PORT = 4433
  CLASSIFIER_ERROR = 'peadm/classifier-request-failed'
  # The kind of the error for a cached catalog that exists but cannot be
  # read, and of an unexpected error while reading one. (Without one that the
  # task can use, it notes that instead; see usable_catalog.)
  CATALOG_ERROR = 'peadm/catalog-unreadable'
  CATALOG_OLD = 'peadm/catalog-out-of-date'
  FILE_ERROR = 'peadm/invalid-key-file'
  NETWORK_ERRORS = [
    SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, Timeout::Error,
    Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error
  ].freeze
  MAX_BODY = 500
  # All Nodes has this fixed id on every PE install.
  ALL_NODES_ID = '00000000-0000-4000-8000-000000000000'
  PE_MASTER_NAME = 'PE Master'
  INFRA_GROUP_NAME = 'PE Infrastructure'

  # The settings carried from the catalog, by class. Only these: the others
  # are host-specific (certname, ports, the data and cache directories), or PE
  # sets them itself (replication, file sync, what code_management passes to
  # code_manager). UNSET marks a setting that is undef by default, which
  # Puppet leaves out of the catalog; one that is there and not empty was set
  # somewhere. Any other value is PE's default (PE 2025.12), and the setting
  # is carried only when its value differs, so that the new primary still gets
  # PE's defaults.
  UNSET = nil

  CATALOG_SETTINGS = {
    CODE_MANAGER => {
      'sources' => UNSET,
      'invalid_branches' => UNSET,
      'environmentdir' => UNSET,
      # Deprecated forms of code_management's git settings.
      'private_key' => UNSET,
      'git_settings' => UNSET,
      'purge_allowlist' => ['.resource_types'],
      'authenticate_webhook' => true,
      'full_deploy' => false,
      'r10k_trace' => false,
      'deploy_pool_size' => 2,
      'deploy_pool_cleanup_interval' => 100,
      'download_pool_size' => 4,
      'timeouts_fetch' => 30,
      'timeouts_deploy' => 600,
      'timeouts_hook' => 30,
      'timeouts_shutdown' => 610,
      'timeouts_wait' => 700,
      'timeouts_sync' => 300,
    }.freeze,
    CODE_MANAGEMENT => {
      # git_repositories and r10k_known_hosts default to [], which is empty.
      'git_repositories' => UNSET,
      'git_private_key' => UNSET,
      'git_oauth_token' => UNSET,
      'git_default_ref' => UNSET,
      'git_proxy' => UNSET,
      'forge_proxy' => UNSET,
      'forge_baseurl' => UNSET,
      'r10k_remote' => UNSET,
      'r10k_proxy' => UNSET,
      'r10k_known_hosts' => UNSET,
      'git_provider' => UNSET,
      'r10k_config_mode' => '0640',
    }.freeze,
  }.freeze

  # Settings of the catalog that are named in not_carried when they are set,
  # never carried: webhooks and a command, which can hold a credential (a
  # webhook URL that is one, or an API key) and may work only on the old
  # primary, and a group that the new primary may not have when PE is
  # installed on it. Defaults as in CATALOG_SETTINGS.
  NOT_CARRIED = {
    CODE_MANAGER => { 'post_environment_hooks' => UNSET }.freeze,
    CODE_MANAGEMENT => { 'r10k_postrun' => UNSET, 'r10k_config_group' => 'pe-puppet' }.freeze,
  }.freeze

  # The code_management settings that puppet_enterprise::profile::master
  # passes down, by the profile's name for them. When the PE Master group
  # carries the profile's setting, the catalog's value is that one, so it is
  # not carried twice. Otherwise it is carried by its code_management name: on
  # the new primary the profile passes undef for it, and Puppet then looks that
  # name up in Hiera, which includes pe.conf. The exception is
  # r10k_known_hosts: the profile passes its default, [], rather than undef, so
  # it is carried as the profile's setting (CARRIED_AS_PROFILE).
  PASSED_DOWN = {
    'r10k_remote' => 'r10k_remote',
    'git_private_key' => 'r10k_private_key',
    'r10k_known_hosts' => 'r10k_known_hosts',
    'git_provider' => 'r10k_git_provider',
    'r10k_proxy' => 'r10k_proxy',
    'r10k_postrun' => 'r10k_postrun',
  }.freeze
  CARRIED_AS_PROFILE = ['r10k_known_hosts'].freeze
  # The settings whose entries are each a repository: a secret in one entry
  # leaves out that entry only (see split_secret_entries). The deprecated
  # git_settings is left out whole, as its own Git settings are not entries.
  ENTRY_SETTINGS = { CODE_MANAGER => 'sources', CODE_MANAGEMENT => 'git_repositories' }.freeze

  # The file r10k reads SSH host keys from, as pe-puppet. PE writes
  # r10k_known_hosts into it (puppet_enterprise::master::code_management);
  # the migration backup does not carry it.
  KNOWN_HOSTS_FILE = '/opt/puppetlabs/server/data/puppetserver/.ssh/known_hosts'
  # Puppet Server's conf.d, which the migration backup does not carry either,
  # and PE's own files for Code Manager's settings in it (PE 2026.0 and later
  # also write code-manager-database.conf, with code-manager.database).
  PUPPETSERVER_CONFD = '/etc/puppetlabs/puppetserver/conf.d'
  PE_CODE_MANAGER_FILES = ['code-manager.conf', 'code-manager-database.conf'].freeze
  # A top-level code-manager key in a HOCON file, at the start of a line:
  # code-manager { ... }, code-manager: ..., or code-manager.sources = ....
  # PE's other code-manager keys are nested and indented, such as
  # webserver.code-manager in webserver.conf.
  CODE_MANAGER_HOCON = %r{^"?code-manager"?\s*(?:[:=\{]|\.)}.freeze
  # How much of the host keys file, or of a conf.d file, is read.
  MAX_SCAN_SIZE = 1024 * 1024
  # The end of a note about one of those files that could not be checked.
  CHECK_IT_YOURSELF = 'Check it yourself: the migration does not carry it.'
  # A source name that is printed as it is: anything else, which could hold a
  # credential or be read as a position, is given by its position.
  PLAIN_SOURCE_NAME = %r{\A[\w.-]{1,29}\z}.freeze

  # Settings that are secrets themselves: the Forge token (code_management
  # passes its own to code_manager, so code_manager's is named only when
  # code_management's is not set), and the deprecated forge_settings, which
  # can hold it.
  SECRETS = {
    CODE_MANAGER => ['forge_settings', 'forge_authorization_token'],
    CODE_MANAGEMENT => ['forge_authorization_token'],
  }.freeze
  # Keys of a secret in the hashes Code Manager reads Git settings from (see
  # git_hashes). Not looked for elsewhere: the keys of sources, for example,
  # are names that the user chose. (oauth-token is the path of a token file.)
  SECRET_KEY = %r{\A(?:authorization[-_]token|password|passphrase)\z}i.freeze
  # The user name and password part of a URL, with or without a scheme, up to
  # the first @, found without parsing the URL. git@host:path gives a user name
  # alone (git), which is not a secret.
  URL_USERINFO = %r{\A\s*(?:[a-z][a-z0-9+.\-]*://)?([^/@\s?#]*)@}i.freeze
  # A URL with a password that has characters a URL may not hold in it, such
  # as / # ? or a space, which URL_USERINFO stops at.
  URL_PASSWORD = %r{\A\s*[a-z][a-z0-9+.\-]*://[^/@\s]*:[^@\n]*@}i.freeze
  # A user name that signals a token: the prefixes of GitHub and GitLab tokens,
  # the fixed names GitHub and GitLab take with a token as the password, and
  # anything of 30 characters or more, which is longer than a user name is.
  TOKEN_USER = %r{\A(?:gh[opsu]_|github_pat_|glpat-|x-access-token\z|x-oauth|oauth2\z)|\A.{30,}\z}i.freeze

  # Settings that name a file, and the keys that name one in the hashes Code
  # Manager reads Git settings from: private keys (:key; SSH keys, and GitHub
  # App keys), and files that hold an OAuth token (:token), which r10k reads.
  FILE_SETTINGS = {
    "#{CODE_MANAGEMENT}::git_private_key" => :key,
    "#{CODE_MANAGEMENT}::git_oauth_token" => :token,
    "#{CODE_MANAGER}::private_key" => :key,
  }.freeze
  FILE_KEYS = {
    'private-key' => :key, 'private_key' => :key, 'github-app-key' => :key, 'github_app_key' => :key,
    'oauth-token' => :token, 'oauth_token' => :token
  }.freeze
  # What each kind of file is called in the output of files_only. The copy
  # plan checks for these (its spec compares them), and each kind must have one.
  FILE_LABELS = { key: 'private key file', token: 'OAuth token file' }.freeze
  MAX_FILE_SIZE = 64 * 1024
  # How read_as_pe_puppet's child ended, other than with 0 (read), and what
  # each means for the file. (Not 1, which Ruby itself exits with on an
  # error.)
  PE_PUPPET_DENIED = 10
  PE_PUPPET_CHANGED = 11
  PE_PUPPET_NOT_RUN = 12
  PE_PUPPET_FAILED = 13
  # The start of a problem for a file that could not be checked, which may
  # be fine.
  UNCHECKED = 'could not check that pe-puppet, which Code Manager runs as, can read it'
  PE_PUPPET_PROBLEMS = {
    PE_PUPPET_DENIED => 'pe-puppet, which Code Manager runs as, cannot read it',
    PE_PUPPET_CHANGED => 'it changed while it was being checked: try again',
    PE_PUPPET_NOT_RUN => "#{UNCHECKED}: the check could not run as pe-puppet (the task must run as root)",
    PE_PUPPET_FAILED => UNCHECKED,
  }.freeze
  # An OAuth token, as r10k checks one (R10K::Git::Rugged::Credentials).
  TOKEN = %r{\A[\w\-.~+/]+\z}.freeze

  # The task's parameters, from what Bolt writes to stdin: a JSON object, or
  # nothing.
  def self.params_from(input)
    return {} if input.to_s.strip.empty?
    params = JSON.parse(input)
    params.is_a?(Hash) ? params : {}
  rescue JSON::ParserError
    puts({ '_error' => { 'msg' => 'The task parameters on stdin are not JSON.', 'kind' => 'peadm/invalid-parameters' } }.to_json)
    exit 1
  end

  # params: the task's parameters. catalog (Boolean) also reads the catalog;
  # files_only (Boolean) reads it for the files to copy to a new replica
  # instead.
  def initialize(params = {})
    @catalog = params['catalog'] == true
    @files_only = params['files_only'] == true
  end

  def execute!
    error!('Set catalog or files_only, not both.', 'peadm/invalid-parameters') if @catalog && @files_only
    pe_master = find_pe_master(groups)

    params = set(set(pe_master['classes'])[PROFILE])
    data = set(pe_master['config_data']).transform_values { |value| set(value) }
    profile_settings = data.fetch(PROFILE, {}).merge(params)
    settings = profile_settings.slice(*CARRIED)
    group_on = profile_settings['code_manager_auto_configure']
    if @files_only
      result = files_to_copy(settings, data, pe_master, group_on)
    else
      result = {
        '_sensitive' => { 'settings' => settings },
        'not_carried' => not_carried(params, data),
      }
      add_catalog(result, settings, data, pe_master, group_on) if @catalog
    end
    result['warnings'] = warnings unless warnings.empty?
    puts result.to_json
  rescue StandardError => e
    # Not e.message: some Ruby errors quote the value they failed on, which can
    # be a setting such as an r10k remote with a credential in it. Instead,
    # give the class, the method or constant name a NameError reports, and the
    # first line of this task in the backtrace (or the first line, if none is).
    # What the task was reading (read_catalog and the methods that call it set
    # it), or the classifier.
    source, kind = @step || [url, CLASSIFIER_ERROR]
    error!("Unexpected error reading the Code Manager settings from #{source}: #{error_where(e)}", kind)
  end

  # An unexpected error, without e.message: its class, the method or constant
  # name a NameError reports, and the first line of this task in the
  # backtrace (or the first line, if none is).
  def error_where(e)
    missing_name = " (#{e.name})" if e.is_a?(NameError) && e.name
    backtrace = e.backtrace || []
    line = backtrace.find { |frame| frame.start_with?(__FILE__) } || backtrace.first
    "#{e.class}#{missing_name} at #{line}"
  end

  def groups
    response = request_groups
    # A non-2xx body is an error page, from the classifier or a proxy in front
    # of it, never node group data, so it is safe to show.
    error!("Classifier returned HTTP #{response.code} for #{url}: #{truncate(response.body)}") unless response.is_a?(Net::HTTPSuccess)
    node_groups(response)
  end

  # The parsed list of node groups. Errors give the response's type and size,
  # not its content: the body holds every node group's class parameters and
  # configuration data, and the parser's message quotes it.
  def node_groups(response)
    parsed = JSON.parse(response.body)
    return parsed if parsed.is_a?(Array) && parsed.all?(Hash)
    got = parsed.is_a?(Array) ? "a list holding a #{parsed.find { |group| !group.is_a?(Hash) }.class}" : "a #{parsed.class}"
    error!("Classifier returned JSON that is not a list of node groups for #{url} (got #{got}).")
  rescue JSON::ParserError
    content_type = response.content_type ? "Content-Type #{response.content_type}" : 'no Content-Type'
    error!("Classifier returned a response that is not JSON for #{url} (#{content_type}, #{response.body.to_s.bytesize} bytes).")
  end

  def request_groups
    https.get(GROUPS_PATH)
  rescue *NETWORK_ERRORS => e
    error!("Could not reach the classifier at #{url}: #{e.message}")
  end

  def https
    https = Net::HTTP.new(certname, CLASSIFIER_PORT)
    https.use_ssl = true
    https.cert = OpenSSL::X509::Certificate.new(File.read(Puppet.settings[:hostcert]))
    https.key = OpenSSL::PKey::RSA.new(File.read(Puppet.settings[:hostprivkey]))
    https.verify_mode = OpenSSL::SSL::VERIFY_PEER
    https.ca_file = Puppet.settings[:localcacert]
    https
  rescue SystemCallError, OpenSSL::X509::CertificateError, OpenSSL::PKey::PKeyError => e
    error!("Could not load this node's certificate or key to call the classifier: #{e.message}", 'peadm/certificate-error')
  end

  private

  # Adds what the catalog says to the result (see the top of this file).
  # data: the PE Master group's configuration data; pe_master: the group;
  # group_on: the group's code_manager_auto_configure, if it sets it.
  # @step names what is being read, for an unexpected error.
  def add_catalog(result, settings, data, pe_master, group_on)
    catalog, found = read_catalog(settings, data, group_on)
    @step = ['the files the settings name', FILE_ERROR]
    refs = named_files(found, settings, pe_master)
    check_files(refs)
    @step = nil
    result['_sensitive']['catalog_settings'] = found[:carried]
    files = refs.reject { |setting, _where, _path, _kind| setting == "#{PROFILE}::r10k_private_key" }
    result['_sensitive']['key_files'] = files.each_with_object({}) { |(setting, _where, path), paths| (paths[setting] ||= []) << path }
    result['secrets'] = found[:secrets].keys.sort
    result['secret_entries'] = found[:secret_entries]
    host_keys = advisory('the SSH host keys file', "Check #{KNOWN_HOSTS_FILE} yourself: the migration does not carry it.") { known_hosts_entries(read_known_hosts) }
    result['known_hosts_file'] = host_keys || { 'entries' => [], 'hashed' => 0 }
    advisory("Puppet Server's conf.d for Code Manager settings", "Check #{PUPPETSERVER_CONFD} yourself: the migration does not carry it.") { check_confd }
    result['catalog'] = catalog && catalog[:about]
    result['not_carried'] = (result['not_carried'] - found[:accounted] - result['secrets'] + found[:named]).uniq
  end

  # The output for files_only (see the top of this file): the files to copy
  # to a new replica, those that are not copied, and which catalog was read.
  # Not the settings: the copy does not need them, and Bolt prints a task's
  # raw output with --stream.
  def files_to_copy(settings, data, pe_master, group_on)
    catalog, found = read_catalog(settings, data, group_on)
    @step = ['the files the settings name', FILE_ERROR]
    files, problems = sort_files(named_files(found, settings, pe_master))
    @step = nil
    { 'files' => files, 'not_copied' => problems, 'catalog' => catalog && catalog[:about] }
  end

  # The cached catalog, checked, or nil (see usable_catalog), and what
  # from_catalog finds in it. @step names what is being read, for an
  # unexpected error. With files_only, an unexpected error is a note, and the
  # files that the PE Master group names are still copied.
  def read_catalog(settings, data, group_on)
    @step = [catalog_path, CATALOG_ERROR]
    catalog = usable_catalog
    return [nil, no_findings] unless catalog
    check_current(catalog, data, group_on)
    advisory("the catalog's age", "If you changed Code Manager settings since its last Puppet run, #{if_changed}.") { check_catalog_age(catalog) }
    advisory("the catalog's environment", "If you keep Code Manager settings in Hiera data in an environment other than the catalog's, #{if_changed}.") do
      check_catalog_environment(catalog)
    end
    [catalog, from_catalog(catalog[:classes], catalog[:sensitive], settings)]
  rescue StandardError => e
    raise unless @files_only
    # Not e.message, which can quote a value (see execute!).
    catalog_not_read("could not be used (#{error_where(e)})")
    [nil, no_findings]
  end

  # The files that the settings name, as file_refs gives them: those of the
  # catalog's settings, carried or not, and the PE Master group's
  # r10k_private_key. A setting carried without its entries that hold a
  # secret still names the files of all of its entries, by their places in
  # the whole setting.
  def named_files(found, settings, pe_master)
    refs = file_refs(found[:carried].merge(found[:secrets].compact).merge(found[:split]))
    if settings.key?('r10k_private_key')
      refs << ["#{PROFILE}::r10k_private_key", "#{PROFILE}::r10k_private_key in the PE Master node group #{label(pe_master)}", settings['r10k_private_key'], :key]
    end
    refs
  end

  # The cached catalog (see catalog_classes), or nil, with a note that says
  # why, when there is none that the task can use. peadm::migrate then carries
  # the PE Master group's settings only, and says what that leaves out,
  # rather than stop a migration that may not need the catalog, such as one
  # that has its Code Manager settings in the group's r10k settings only. A
  # catalog that cannot be read fails the task, since running Puppet would
  # not fix that, except with files_only: the new replica is already
  # provisioned, so the copy goes on with what it has.
  def usable_catalog
    catalog_classes
  rescue CatalogUnreadable => e
    error!("Could not read the catalog cached at #{catalog_path}: #{e.message}.", CATALOG_ERROR) unless @files_only
    catalog_not_read("could not be read (#{e.message})")
    nil
  rescue CatalogUnavailable => e
    catalog_not_read(e.message)
    nil
  end

  # Notes that the cached catalog was not used, and why (never quoting it).
  def catalog_not_read(why)
    note("The catalog that this node's agent cached, #{catalog_path}, #{why}, #{not_read}")
  end

  # The end of the note that the catalog was not read.
  def not_read
    return 'so the Code Manager settings that it used were not read.' unless @files_only
    "so the Code Manager settings that it used were not read, and of the files that they name only the PE Master node group's " \
      'r10k_private_key, if it has one, is copied to the new replica. Copy any other private key or OAuth token file that Code Manager ' \
      "settings on #{certname} name (such as git_private_key) #{to_replica}."
  end

  # Where a file goes when the operator copies it to the new replica.
  def to_replica
    "from #{certname} to the new replica yourself, to the same path, owned by pe-puppet with mode 0600"
  end

  # The end of a note about Code Manager settings that the catalog may not
  # have: which ones (settings), and how to have them carried (to_carry), or,
  # with files_only, that the files they name are not copied.
  def missed(settings, to_carry)
    return "#{settings} were not read, so the files that they name are not copied: copy those #{to_replica}." if @files_only
    "#{settings} are not carried: set them on the new primary after the migration (to have them carried, #{to_carry})."
  end

  # What to do about Code Manager settings changed since the catalog was
  # compiled, when the task could not check whether it was.
  def if_changed
    return "copy the files that they name #{to_replica}" if @files_only
    'set them on the new primary after the migration'
  end

  # What from_catalog finds in a catalog with no Code Manager settings, and
  # what read_catalog returns without a catalog. A new Hash each time: from_catalog
  # fills it in.
  def no_findings
    { carried: {}, accounted: [], named: [], secrets: {}, secret_entries: {}, split: {} }
  end

  # Fails if the cached catalog is older than the PE Master group's settings
  # (with files_only, notes it instead).
  # The group's configuration data outranks Hiera data in the control repo
  # and pe.conf, so where it sets one of the settings the catalog has, the
  # catalog used its value, unless it was compiled before the data changed.
  # Settings that the profile passes down are left out, since the profile's
  # own value wins over the data. group_on, the group's
  # code_manager_auto_configure, must also match the catalog's when both are
  # Booleans.
  #
  # When the catalog has Code Manager off, a class it does not have (PE then
  # leaves out code_manager) is not compared: no Puppet run adds it while
  # Code Manager stays off. not_carried names that class's data, and a note
  # says why. If the group turned Code Manager on after the catalog was
  # compiled, the check fails on code_manager_auto_configure instead. If
  # Code Manager was turned on in Hiera data or pe.conf, a catalog compiled
  # before that is not caught.
  def check_current(catalog, data, group_on)
    catalog_on = catalog[:code_manager_on]
    skipped = (catalog_on == false) ? CODE_MANAGER_CLASSES - catalog[:present] : []
    old = CATALOG_SETTINGS.flat_map do |klass, defaults|
      next [] if skipped.include?(klass)
      set_in_data = data.fetch(klass, {})
      names = defaults.keys.select { |name| !passed_down(klass, name) && set_in_data.key?(name) && catalog[:classes][klass][name] != set_in_data[name] }
      names.map { |name| "#{klass}::#{name}" }
    end
    both_boolean = [group_on, catalog_on].all? { |on| [true, false].include?(on) }
    old.unshift("#{PROFILE}::code_manager_auto_configure") if both_boolean && group_on != catalog_on
    unless old.empty?
      older = "The catalog cached at #{catalog_path} is older than the PE Master node group's settings, which have other values for: #{old.join(', ')}."
      error!("#{older} Run Puppet on #{certname}, then try again.", CATALOG_OLD) unless @files_only
      note("#{older} #{missed('Code Manager settings changed since then', nil)}")
    end
    # The rest is about what the migration carries.
    return if @files_only
    unused = skipped.reject { |klass| data.fetch(klass, {}).empty? }
    return if unused.empty?
    note("The catalog cached at #{catalog_path} has Code Manager off, so the PE Master node group's configuration data for " \
         "#{unused.join(', ')} had no effect on #{certname}. It is listed as not carried across, not checked against the " \
         'catalog: set it on the new primary only if you want it, since the migration turns Code Manager on.')
  end

  # These two note when the catalog may not have Code Manager settings
  # changed since it was compiled. Neither stops the migration or the copy, as
  # the catalog may still be the one wanted; peadm::migrate prints their notes
  # again when the migration finishes, so their advice holds then too.
  #
  # When the catalog is older than twice the agent's run interval, the agent
  # may be disabled, failing, or set to noop (which does not cache its
  # catalog). A run interval of 0, which Puppet takes as running
  # continuously, is not checked.
  def check_catalog_age(catalog)
    interval = agent_setting(:runinterval).to_i
    age = now - catalog[:cached_at]
    return unless interval > 0 && age > 2 * interval
    note("The catalog cached at #{catalog_path} is #{duration(age)} old, more than twice the agent's run interval (#{duration(interval)}) " \
         "on #{certname}, so its agent may be disabled, failing or in noop mode. " \
         "#{missed('Code Manager settings changed since then', "run Puppet on #{certname} before running peadm::migrate")}")
  end

  # When the catalog was compiled in an environment other than the one the
  # agent is set to. Where the classifier sets the environment, the agent's
  # own is not used, so this note is then expected.
  def check_catalog_environment(catalog)
    environment = printable(agent_setting(:environment))
    return if environment.empty? || environment == catalog[:environment]
    note("The catalog cached at #{catalog_path} was compiled in the environment '#{catalog[:environment]}', but the agent on #{certname} " \
         "is set to '#{environment}' (expected where the classifier sets its environment). " \
         "#{missed("Code Manager settings in Hiera data in '#{environment}' only", "run Puppet on #{certname} in that environment before running peadm::migrate")}")
  end

  # A time in seconds, in whole minutes, hours or days.
  def duration(seconds)
    minutes = [seconds, 0].max.to_i / 60
    return plural(minutes, 'minute') if minutes < 120
    return plural(minutes / 60, 'hour') if minutes < 48 * 60
    plural(minutes / (24 * 60), 'day')
  end

  def plural(count, unit)
    "#{count} #{unit}#{'s' unless count == 1}"
  end

  # A setting of the agent's section of puppet.conf, such as its run
  # interval or environment.
  # Nil, with a note, when the setting is not valid.
  def agent_setting(name)
    Puppet.settings.values(nil, :agent).interpolate(name)
  rescue Puppet::Settings::SettingsError => e
    # Not e.message, which can quote the setting's value.
    note("The agent's #{name} setting on #{certname} is not valid (#{e.class}), so the catalog was not checked against it. If you changed " \
         "Code Manager settings since its last Puppet run, #{if_changed}.")
    nil
  end

  # Runs a check that only warns. An unexpected error in it is a note too,
  # naming the check, the error (see error_where) and what to do instead
  # (otherwise), and the check gives nil.
  def advisory(what, otherwise)
    yield
  rescue StandardError => e
    note("Could not check #{what} on #{certname} (#{error_where(e)}). #{otherwise}")
    nil
  end

  # The current time, for the age of the catalog (stubbed in the specs).
  def now
    Time.now
  end

  # The text of KNOWN_HOSTS_FILE, or nil if there is none, or it cannot be
  # read, is not a regular file or is too large to check (with a note).
  def read_known_hosts
    bytes = read_bytes(KNOWN_HOSTS_FILE, MAX_SCAN_SIZE + 1)
    if bytes.nil?
      note("#{KNOWN_HOSTS_FILE} on #{certname} is not a regular file, so its SSH host keys were not checked. #{CHECK_IT_YOURSELF}")
      return nil
    end
    if bytes.bytesize > MAX_SCAN_SIZE
      note("#{KNOWN_HOSTS_FILE} on #{certname} is larger than #{MAX_SCAN_SIZE} bytes, so its SSH host keys were not checked. #{CHECK_IT_YOURSELF}")
      return nil
    end
    utf8(bytes)
  rescue Errno::ENOENT
    nil
  rescue Errno::ELOOP
    note("#{KNOWN_HOSTS_FILE} on #{certname} is a symbolic link, which is not followed, so its SSH host keys were not checked. #{CHECK_IT_YOURSELF}")
    nil
  rescue SystemCallError => e
    # Not e.message, which quotes the path as it is.
    note("Could not read #{KNOWN_HOSTS_FILE} on #{certname} to check its SSH host keys: #{SystemCallError.new(nil, e.errno).message}. " \
         "#{CHECK_IT_YOURSELF}")
    nil
  end

  # The host keys file's entries, as host names and key type, never the key:
  # {"entries": [{"hosts": [...], "type": ...}], "hashed": n}, where n counts
  # the entries whose host names are hashed, which cannot be read. Comments,
  # @revoked keys and lines without a key are left out, and another marker,
  # such as @cert-authority, goes before the key type. Names are shown as
  # text only.
  def known_hosts_entries(text)
    found = { 'entries' => [], 'hashed' => 0 }
    utf8(text).each_line do |line|
      fields = line.split
      next if fields.empty? || fields.first.start_with?('#') || fields.first == '@revoked'
      marker = fields.shift if fields.first.start_with?('@')
      next if fields.size < 3
      if fields.first.start_with?('|')
        found['hashed'] += 1
        next
      end
      hosts = fields.first.split(',').reject(&:empty?).map { |host| printable(host) }
      # A certificate authority's key (@cert-authority) keeps its marker: sshkey
      # cannot write one, so it never matches r10k_known_hosts.
      type = marker ? "#{printable(marker)} #{printable(fields[1])}" : printable(fields[1])
      found['entries'] << { 'hosts' => hosts, 'type' => type } unless hosts.empty?
    end
    found
  end

  # Notes the files in Puppet Server's conf.d, other than PE's own, that set
  # Code Manager settings (CODE_MANAGER_HOCON), by path only.
  def check_confd
    paths = confd_files.select { |_path, text| text.match?(CODE_MANAGER_HOCON) }.keys.map { |path| printable(path) }
    return if paths.empty?
    note("These files in #{PUPPETSERVER_CONFD} on #{certname} set Code Manager settings outside the files PE manages for Code " \
         "Manager (#{PE_CODE_MANAGER_FILES.join(' and ')}): #{paths.join(', ')}. The migration does not carry them, and this check does " \
         'not print the settings in them: copy them to the new primary, or move their settings into Hiera data or the PE Master node group.')
  end

  # The text of each .conf file in PUPPETSERVER_CONFD other than PE's own
  # Code Manager files, by path, as far as MAX_SCAN_SIZE, with a note for
  # each that is not a regular file or cannot be read. (Puppet Server also
  # reads other kinds of file there, which are not checked.)
  def confd_files
    paths = Dir.glob(File.join(PUPPETSERVER_CONFD, '*.conf')).sort - PE_CODE_MANAGER_FILES.map { |file| File.join(PUPPETSERVER_CONFD, file) }
    paths.each_with_object({}) do |path, files|
      text = read_confd_file(path)
      files[path] = text if text
    end
  end

  def read_confd_file(path)
    bytes = read_bytes(path, MAX_SCAN_SIZE + 1)
    if bytes.nil?
      note("#{printable(path)} on #{certname} is not a regular file, so it was not checked for Code Manager settings. #{CHECK_IT_YOURSELF}")
      return nil
    end
    if bytes.bytesize > MAX_SCAN_SIZE
      note("#{printable(path)} on #{certname} is larger than #{MAX_SCAN_SIZE} bytes; only the start of it was checked for Code Manager settings.")
      bytes = bytes.byteslice(0, MAX_SCAN_SIZE)
    end
    utf8(bytes)
  rescue Errno::ELOOP
    note("#{printable(path)} on #{certname} is a symbolic link, which is not followed, so it was not checked for Code Manager settings. " \
         "#{CHECK_IT_YOURSELF}")
    nil
  rescue SystemCallError => e
    note("Could not read #{printable(path)} on #{certname} to check it for Code Manager settings: #{SystemCallError.new(nil, e.errno).message}. " \
         "#{CHECK_IT_YOURSELF}")
    nil
  end

  # Up to limit bytes of a file, or nil when it is not a regular file. It is
  # read as root, so the file itself is not followed if it is a symbolic
  # link (ELOOP), and a FIFO or device is not waited on. (A directory in its
  # path can still be one.)
  def read_bytes(path, limit)
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
      return nil unless file.stat.file?
      file.read(limit).to_s
    end
  end

  # Text that can be split and matched, whatever its bytes: a copy (what a
  # read gives at end of file, nil.to_s, can be frozen), as UTF-8, with
  # invalid bytes replaced.
  def utf8(bytes)
    bytes.to_s.dup.force_encoding(Encoding::UTF_8).scrub('?')
  end

  # Sorts the catalog's settings. classes: the parameters of the two Code
  # Manager classes, by class; sensitive: the names of those that are
  # Sensitive, by class; settings: what the PE Master group carries. Returns,
  # in a Hash:
  #   carried: the settings to carry, by Hiera key;
  #   accounted: the names that not_carried leaves out: the catalog's settings
  #     that are carried, have PE's default value, are carried by the PE
  #     Master group, or hold a secret, with the profile's names for those it
  #     passes down, and the profile's names of the NOT_CARRIED settings,
  #     which are named by their own;
  #   named: the NOT_CARRIED settings that are set to other than the default;
  #   secrets: the settings left out whole because they hold a secret, by
  #     name, with the value of those from CATALOG_SETTINGS (for the files
  #     they name);
  #   secret_entries: the ENTRY_SETTINGS carried without some of their
  #     entries, each with labels for the entries left out;
  #   split: those settings' whole values (for the files they name).
  def from_catalog(classes, sensitive, settings)
    found = no_findings
    SECRETS.each do |klass, names|
      names.each { |name| found[:secrets]["#{klass}::#{name}"] = nil unless unset?(classes[klass][name]) }
    end
    found[:secrets].delete("#{CODE_MANAGER}::forge_authorization_token") if found[:secrets].key?("#{CODE_MANAGEMENT}::forge_authorization_token")
    NOT_CARRIED.each do |klass, defaults|
      defaults.each do |name, default|
        value = classes[klass][name]
        next if unset?(value) || value == default
        found[:named] << "#{klass}::#{name}"
        profile_name = passed_down(klass, name)
        found[:accounted] << "#{PROFILE}::#{profile_name}" if profile_name
      end
    end
    CATALOG_SETTINGS.each do |klass, defaults|
      defaults.each do |name, default|
        value = classes[klass][name]
        next if unset?(value)
        key = "#{klass}::#{name}"
        profile_name = passed_down(klass, name)
        found[:accounted] << key
        found[:accounted] << "#{PROFILE}::#{profile_name}" if profile_name
        # PE's default, or the PE Master group carries it as the profile's setting.
        next if value == default || (profile_name && settings.key?(profile_name))
        marked_sensitive = sensitive[klass].include?(name)
        if marked_sensitive || secret?(name, value)
          # A setting the catalog marks Sensitive is left out whole: its value
          # is in the catalog in plain text, and none of it is to be carried.
          kept, labels = split_secret_entries(klass, name, value) unless marked_sensitive
          if kept
            found[:carried][key] = kept
            found[:secret_entries][key] = labels
            found[:split][key] = value
          else
            found[:secrets][key] = value
          end
        else
          carried_key = CARRIED_AS_PROFILE.include?(name) ? "#{PROFILE}::#{name}" : key
          found[:carried][carried_key] = value
        end
      end
    end
    found
  end

  # For a setting of ENTRY_SETTINGS that holds a secret, its entries that do
  # not, and labels for those that do: a source's name when it is a plain one
  # (PLAIN_SOURCE_NAME, and not like a token), or else its position, and a
  # git_repositories entry's position. Positions count from 0 in the old
  # primary's whole setting, such as [1] for the second entry. Each entry is
  # judged as secret? judges the whole setting. Returns [kept, labels], or nil
  # (so that the whole setting is named) for any other setting, for a value
  # that is a Sensitive one as a whole (a __ptype) or is neither a Hash nor an
  # Array, and when every entry holds a secret, or none does.
  def split_secret_entries(klass, name, value)
    return nil unless ENTRY_SETTINGS[klass] == name
    case value
    when Hash
      return nil if value.key?('__ptype')
      left_out = value.keys.select { |source| secret?(name, { source => value[source] }) }
      kept = value.reject { |source, _entry| left_out.include?(source) }
      labels = left_out.map { |source| source_label(source, value.keys.index(source)) }
    when Array
      left_out = value.each_index.select { |index| secret?(name, [value[index]]) }
      kept = value.reject.with_index { |_entry, index| left_out.include?(index) }
      labels = left_out.map { |index| "[#{index}]" }
    else
      return nil
    end
    [kept, labels] unless kept.empty? || left_out.empty?
  end

  def source_label(source, index)
    text = source.to_s
    (text.match?(PLAIN_SOURCE_NAME) && !text.match?(TOKEN_USER)) ? text : "[#{index}]"
  end

  # The profile's name for a code_management setting it passes down, or nil.
  def passed_down(klass, name)
    PASSED_DOWN[name] if klass == CODE_MANAGEMENT
  end

  def unset?(value)
    value.nil? || (value.respond_to?(:empty?) && value.empty?)
  end

  # Whether a setting from CATALOG_SETTINGS holds a secret: a URL with a
  # credential in it, or a Sensitive value, anywhere in it; or a password or
  # token (SECRET_KEY) in the hashes Code Manager reads Git settings from.
  def secret?(name, value)
    credential?(value) || git_hashes(name, value).any? do |_label, hash|
      hash.any? { |key, item| key.to_s.match?(SECRET_KEY) && !unset?(item) }
    end
  end

  # The hashes Code Manager reads Git settings from, in a setting, as
  # [label, hash]: the entries of git_repositories, and the deprecated
  # git_settings and its repositories. Credential and file keys are looked
  # for only in these. The label says which hash, such as [2] for the third
  # entry, and holds nothing from it.
  def git_hashes(name, value)
    case name
    when 'git_repositories' then entries(value, '')
    when 'git_settings' then value.is_a?(Hash) ? [['', value]] + entries(value['repositories'], ' repositories') : []
    else []
    end
  end

  def entries(list, prefix)
    Array(list).each_with_index.select { |entry, _index| entry.is_a?(Hash) }.map { |entry, index| ["#{prefix}[#{index}]", entry] }
  end

  # A URL with a credential anywhere in the value, a hash's keys included (a
  # source can be named by its remote), or a value that is not plain data
  # (Puppet writes a Sensitive value inside a hash as rich data, a hash with
  # a __ptype key).
  def credential?(value)
    case value
    when Hash then value.key?('__ptype') || value.any? { |key, item| credential?(key.to_s) || credential?(item) }
    when Array then value.any? { |item| credential?(item) }
    when String then credential_url?(value)
    else false
    end
  end

  # A URL with a password, or with a user name that is a token. Not
  # git@host:path, ssh://git@host/..., or https://user@host/..., where the
  # user name is not a secret.
  def credential_url?(text)
    return true if text.match?(URL_PASSWORD)
    userinfo = text[URL_USERINFO, 1]
    return false if userinfo.nil? || userinfo.empty?
    userinfo.include?(':') || userinfo.match?(TOKEN_USER)
  end

  # The files the settings name, as [setting, where, path, kind], each path
  # once per setting: the setting's value (FILE_SETTINGS), or the FILE_KEYS of
  # the hashes Code Manager reads Git settings from. where names the setting,
  # and the entry and key in it.
  def file_refs(settings)
    settings.flat_map do |key, value|
      refs = if FILE_SETTINGS.key?(key)
               [[key, value, FILE_SETTINGS[key]]]
             else
               git_hashes(key.split('::').last, value).flat_map do |label, hash|
                 FILE_KEYS.map { |file_key, kind| ["#{key}#{label} #{file_key}", hash[file_key], kind] unless unset?(hash[file_key]) }.compact
               end
             end
      refs.uniq { |_where, path, _kind| path }.map { |where, path, kind| [key, where, path, kind] }
    end
  end

  # Fails, listing every file that is not one for peadm::migrate to copy, as
  # root, to the same path on the new primary (see sort_files).
  def check_files(refs)
    _files, problems = sort_files(refs)
    return if problems.empty?
    unchecked = ''
    unchecked = ' A file that could not be checked may be fine: fix the cause, then try again.' if problems.any? { |problem| problem.include?(UNCHECKED) }
    error!("These files that Code Manager settings name on #{certname} are not ones to copy: #{problems.join('; ')}. Fix each file, or the " \
           'setting that names it, then try again. A setting from the catalog is fixed where it is set (Hiera data in the control repo, ' \
           "pe.conf, or the PE Master node group's configuration data), and then Puppet must run on #{certname} so that its cached catalog " \
           "has the change (deploy the control repo first if the setting is in Hiera data there).#{unchecked}", FILE_ERROR)
  end

  # Checks each file (see check_file). Returns the files to copy, by path,
  # each with what it is, and a problem for each file that is not one to copy:
  # where it is named, its path when that is safe to show, and why. A path
  # that one setting names as a key and another as a token is copied only if
  # it passes both checks. Notes, once each, the files to copy that any user
  # can read or write (see mode_note).
  def sort_files(refs)
    files = {}
    problems = []
    failed = []
    mode_notes = {}
    refs.each do |_setting, where, path, kind|
      what = FILE_LABELS.fetch(kind)
      unless safe_path?(path)
        problems << "the #{what} named by #{where}, which is not an absolute path with no '..' segment or control character, that does not end in '/' (its value is not printed)"
        next
      end
      checked = check_file(path, kind)
      if checked[:problem]
        problems << "the #{what} #{path} named by #{where}: #{checked[:problem]}"
        failed << path
        next
      end
      files[path] ||= what
      next if checked[:note].nil?
      mode_notes[path] ||= "The #{what} #{path} named by #{where} on #{certname} #{checked[:note]}. It is copied all the same, #{copied_as}."
    end
    files = files.reject { |path, _what| failed.include?(path) }
    mode_notes.each { |path, text| note(text) if files.key?(path) }
    [files, problems]
  end

  # How a file to copy is copied, for a note about it.
  def copied_as
    return 'to a regular file with mode 0600 at the same path on the new replica, owned by pe-puppet' if @files_only
    'to a regular file with mode 0600 at the same path on the new primary, which the migration gives to pe-puppet after the install'
  end

  # An absolute path, in valid UTF-8, with no '..' segment or control,
  # format, line or paragraph separator character, that does not end in '/':
  # the check of Peadm::Code_manager_file_path, which peadm::migrate and
  # peadm::util::copy_code_manager_files make again
  # (spec/type_aliases/code_manager_file_path_spec.rb compares them).
  def safe_path?(path)
    path.is_a?(String) && path.valid_encoding? && path.start_with?('/') && !path.end_with?('/') && !path.split('/').include?('..') &&
      !path.match?(%r{[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]})
  end

  # Checks a file at a safe_path? for sort_files. Returns { problem: why it
  # is not one to copy }, or { note: what the operator may want to know about
  # one to copy, or nil }. What is read is never quoted.
  #
  # A file to copy is not a symbolic link: it is copied by its path later, and
  # with Bolt's run-as that copies a link itself (the problem names the file
  # it links to, to name in the setting instead, when that is safe to show).
  # It is a regular file, not empty (as files in /proc look), of at most
  # MAX_FILE_SIZE bytes, that pe-puppet, which Code Manager runs
  # as, can read (see read_as_pe_puppet). A private key must begin one on its
  # first line. A token file must hold one token, in the characters r10k
  # allows in one, and its mode must not let others read it: an OAuth token
  # file never needs that, and a system file of one line, such as
  # /etc/hostname, looks like one. These checks keep a setting that names a
  # system file by mistake, such as an SSH host key, from replacing it on the
  # new primary or replica; they do not stop a user who can write the file's
  # directory from swapping it before it is copied. A private key that
  # others can read or write, or a token file that others can write, is
  # copied all the same, with a note: before PE-49231, peadm::migrate copied
  # the PE Master group's deploy key without any check.
  def check_file(path, kind)
    stat = File.lstat(path)
    return { problem: symlink_problem(path) } if stat.symlink?
    return { problem: 'it is not a regular file' } unless stat.file?
    return { problem: 'it is empty' } if stat.zero?
    return { problem: "it is larger than #{MAX_FILE_SIZE} bytes" } if stat.size > MAX_FILE_SIZE
    return { problem: 'any user can read it' } if kind == :token && stat.mode.anybits?(0o004)
    content, problem = read_as_pe_puppet(path, stat)
    problem ||= content_problem(content, kind)
    return { problem: problem } if problem
    { note: mode_note(stat) }
  rescue SystemCallError => e
    # Not e.message, which quotes the path as it is.
    { problem: SystemCallError.new(nil, e.errno).message }
  end

  # Why a file that is a symbolic link is not one to copy: what it links to,
  # to name in the setting instead, when that is safe to show.
  def symlink_problem(path)
    target = File.realpath(path)
    shown = (target.valid_encoding? && safe_path?(target)) ? target : 'a file whose path is not printed'
    "it is a symbolic link to #{shown}: name that file in the setting instead"
  rescue SystemCallError
    'it is a symbolic link to a file that does not exist'
  end

  # What the operator may want to know about a file's mode, or nil: that
  # others can read it, write it, or both.
  def mode_note(stat)
    case stat.mode & 0o006
    when 0o006 then 'can be read and written by any user'
    when 0o004 then 'can be read by any user'
    when 0o002 then 'can be written by any user'
    end
  end

  # Why a file's content is not a private key or a token file's, or nil.
  # content is binary: any bytes can be matched.
  def content_problem(content, kind)
    if kind == :token
      return nil if content.strip.match?(TOKEN)
      return 'it does not hold one token (one line of text with no spaces)'
    end
    first_line = content.lines.first.to_s
    return nil if first_line.start_with?('-----BEGIN ') && first_line.include?('PRIVATE KEY-----')
    'its first line is not a -----BEGIN ... PRIVATE KEY----- line'
  end

  # The start of a file (at most MAX_FILE_SIZE bytes, binary) as pe-puppet
  # reads it, as [content, nil], or [nil, problem]. It is read as pe-puppet,
  # in a child process that sends it back through a pipe, so that ACLs and the
  # directories above it count, and so that this check never opens, as root,
  # a path that another user can change. stat: what File.lstat gave for the
  # file, which the child checks it opened.
  def read_as_pe_puppet(path, stat)
    user = pe_puppet_user
    return [nil, "#{PE_PUPPET_PROBLEMS[PE_PUPPET_FAILED]}: there is no pe-puppet user"] unless user
    reader, writer = IO.pipe
    reader.binmode
    pid = Process.fork do
      reader.close
      status = read_in_child(user, path, stat, writer)
    ensure
      # exit!, so that the child runs none of the task's own exit handling.
      exit!(status || PE_PUPPET_FAILED)
    end
    writer.close
    content = reader.read
    exit_status = Process.wait2(pid)[1]
    pid = nil
    return [content, nil] if exit_status.success?
    [nil, PE_PUPPET_PROBLEMS.fetch(exit_status.exitstatus, PE_PUPPET_PROBLEMS[PE_PUPPET_FAILED])]
  rescue SystemCallError, NotImplementedError => e
    [nil, "#{PE_PUPPET_PROBLEMS[PE_PUPPET_FAILED]} (#{e.class})"]
  ensure
    [reader, writer].each { |io| io.close if io && !io.closed? }
    Process.wait(pid) if pid
  end

  def pe_puppet_user
    Etc.getpwnam('pe-puppet')
  rescue ArgumentError
    nil
  end

  # In read_as_pe_puppet's child: becomes pe-puppet, opens the file without
  # following a symbolic link (NONBLOCK: a FIFO does not make it wait),
  # checks that it is still the file that stat is for, and writes its start
  # to writer. Returns the child's exit status (see PE_PUPPET_PROBLEMS).
  def read_in_child(user, path, stat, writer)
    begin
      Process.initgroups('pe-puppet', user.gid)
      Process::GID.change_privilege(user.gid)
      Process::UID.change_privilege(user.uid)
    rescue StandardError
      return PE_PUPPET_NOT_RUN
    end
    # Not root (a pe-puppet user with uid 0 would read as root).
    return PE_PUPPET_NOT_RUN if Process.euid.zero? || Process.euid != user.uid
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK | File::NOCTTY) do |file|
      opened = file.stat
      return PE_PUPPET_CHANGED unless opened.file? && opened.dev == stat.dev && opened.ino == stat.ino
      writer.write(file.read(MAX_FILE_SIZE).to_s)
    end
    0
  rescue Errno::EACCES, Errno::EPERM
    PE_PUPPET_DENIED
  rescue Errno::ELOOP, Errno::ENOENT
    # A symbolic link put in its place (NOFOLLOW), or the file removed, since the lstat.
    PE_PUPPET_CHANGED
  rescue StandardError
    PE_PUPPET_FAILED
  end

  # This node's last catalog, as its agent cached it.
  def catalog_path
    File.join(Puppet.settings[:client_datadir], 'catalog', "#{certname}.json")
  end

  # What the cached catalog says about Code Manager, in a Hash:
  #   classes: the parameters of the two Code Manager classes, by class (none
  #     for a class it does not have);
  #   sensitive: the names of those that are Sensitive, by class;
  #   present: which of the two classes it has;
  #   code_manager_on: the profile's code_manager_auto_configure (nil if the
  #     catalog does not have it);
  #   cached_at: when it was cached;
  #   environment: the environment it was compiled in, as text only;
  #   about: which catalog it is (its path, when it was cached and how long
  #     ago, and its environment).
  # Raises CatalogUnavailable if there is no catalog for this node with the
  # profile class, so that usable_catalog notes that rather than silently
  # reading no settings. Its message says why, and never quotes the catalog.
  # Raises CatalogUnreadable if there is one that cannot be read.
  def catalog_classes
    catalog = parse_catalog(File.read(catalog_path))
    resources = catalog.is_a?(Hash) ? catalog['resources'] : nil
    raise CatalogUnavailable, 'is not a Puppet catalog (it has no list of resources)' unless resources.is_a?(Array) && resources.all?(Hash)
    raise CatalogUnavailable, "is not for #{certname}" unless catalog['name'] == certname
    classes = {}
    resources.each { |resource| classes[resource['title'].to_s.downcase] = resource if resource['type'] == 'Class' }
    raise CatalogUnavailable, "has no #{PROFILE} class" unless classes.key?(PROFILE)
    found = Hash[CODE_MANAGER_CLASSES.map { |klass| [klass, classes[klass] || {}] }]
    cached_at = File.mtime(catalog_path)
    environment = printable(catalog['environment'])
    about = "#{catalog_path}, cached #{cached_at.utc.strftime('%Y-%m-%dT%H:%M:%SZ')} (#{duration(now - cached_at)} ago), " \
            "compiled in the environment '#{environment}'"
    {
      classes: found.transform_values { |resource| set(resource['parameters']) },
      sensitive: found.transform_values { |resource| Array(resource['sensitive_parameters']).map(&:to_s) },
      present: CODE_MANAGER_CLASSES.select { |klass| classes.key?(klass) },
      code_manager_on: set(classes[PROFILE]['parameters'])['code_manager_auto_configure'],
      cached_at: cached_at,
      environment: environment,
      about: about,
    }
  rescue Errno::ENOENT
    raise CatalogUnavailable, 'does not exist'
  rescue SystemCallError => e
    # Not a missing catalog, which running Puppet would replace. Not
    # e.message, which quotes the path as it is.
    raise CatalogUnreadable, SystemCallError.new(nil, e.errno).message
  end

  # The cached catalog's text, parsed as UTF-8, which Puppet writes, whatever
  # this process's locale is.
  def parse_catalog(text)
    JSON.parse(text.dup.force_encoding(Encoding::UTF_8))
  rescue JSON::ParserError, EncodingError
    raise CatalogUnavailable, 'is not JSON'
  end

  # Finds the PE Master node group. Customers rename built-in node groups
  # (PE-47659 was a renamed PE Infrastructure group), so its name is not all
  # that is looked at. When the PE Infrastructure group can be identified (see
  # find_infra_group), PE Master is one of its direct children: one that has the
  # profile class (so a renamed group is found), or is named PE Master (so a
  # PE Master group that has no profile class is). Compiler groups that have
  # the profile class are below PE Master, not direct children. If several
  # qualify, the task chooses only a group that is both named PE Master and has
  # the class, and only if exactly one is, and names the others; in any other
  # case it fails, since a group made to be taken for PE Master (the name, or
  # the class) must not be chosen quietly. When the PE Infrastructure group
  # can't be identified, only a group named PE Master is looked for. Fails
  # when none qualifies, or when several do and can't be told apart. Messages
  # name node groups by name and id, and never quote their class parameters or
  # data.
  def find_pe_master(groups)
    infra = find_infra_group(groups)
    candidates = groups.select do |group|
      if infra
        group['parent'] == infra['id'] && (profile_class?(group) || group['name'] == PE_MASTER_NAME)
      else
        group['name'] == PE_MASTER_NAME
      end
    end
    pe_master_missing!(groups, infra) if candidates.empty?
    return pe_master_used(candidates.first) if candidates.size == 1

    chosen = candidates.select { |group| group['name'] == PE_MASTER_NAME && profile_class?(group) }
    pe_master_ambiguous!(candidates, infra) unless infra && chosen.size == 1

    note "Using #{label(chosen.first)} as the PE Master node group; also directly under the PE Infrastructure group with the #{PROFILE} " \
         "class or named '#{PE_MASTER_NAME}', and not used: #{labels(candidates - chosen)}."
    chosen.first
  end

  def pe_master_used(group)
    unless group['name'] == PE_MASTER_NAME
      note "The Code Manager settings are read from the node group #{label(group)}, which is directly under the PE Infrastructure group " \
           "and has the #{PROFILE} class, not from a node group named '#{PE_MASTER_NAME}'."
    end
    group
  end

  def pe_master_missing!(groups, infra)
    if infra
      elsewhere = groups.select { |group| group['name'] == PE_MASTER_NAME }
      ignored = elsewhere.empty? ? '' : " A node group named '#{PE_MASTER_NAME}' that is not directly under it was not used: #{labels(elsewhere)}."
      error!("The classifier at #{url} has no node group directly under the PE Infrastructure group #{label(infra)} that is named " \
             "'#{PE_MASTER_NAME}' or has the #{PROFILE} class.#{ignored}", 'peadm/pe-master-group-missing')
    end
    error!("The classifier at #{url} has no '#{PE_MASTER_NAME}' node group. The PE Infrastructure group could not be identified (#{@infra_problem}), " \
           "so only a node group named '#{PE_MASTER_NAME}' was looked for. Check that the PE Infrastructure group is directly under All Nodes and " \
           'has the puppet_enterprise class.', 'peadm/pe-master-group-missing')
  end

  def pe_master_ambiguous!(candidates, infra)
    unless infra
      error!("The classifier at #{url} has more than one node group named '#{PE_MASTER_NAME}': " \
             "#{candidates.map { |group| printable(group['id']) }.join(', ')}. Rename the ones that are not the PE Master group. The PE " \
             "Infrastructure group could not be identified (#{@infra_problem}), so only a node group named '#{PE_MASTER_NAME}' was looked for.",
             'peadm/pe-master-group-ambiguous')
    end
    error!("The classifier at #{url} has more than one possible PE Master node group: #{labels(candidates)}. Each is directly under the PE " \
           "Infrastructure group and has the #{PROFILE} class or is named '#{PE_MASTER_NAME}'. The task chooses one only when exactly one of " \
           "them is both named '#{PE_MASTER_NAME}' and has the #{PROFILE} class. Rename the groups that are not the PE Master group and, if " \
           "they should not have the #{PROFILE} class, remove it from them.", 'peadm/pe-master-group-ambiguous')
  end

  # The PE Infrastructure group: directly under All Nodes (which is its own
  # parent, and is not it), with the puppet_enterprise class and an id. If
  # several match and exactly one has the default name, that one. Nil if it
  # can't be told, in which case only a group named PE Master is looked for,
  # and @infra_problem says why.
  def find_infra_group(groups)
    candidates = groups.select do |group|
      group['parent'] == ALL_NODES_ID && group['id'] && group['id'] != ALL_NODES_ID && includes_class?(group, 'puppet_enterprise')
    end
    return candidates.first if candidates.size == 1

    if candidates.empty?
      @infra_problem = 'no node group directly under All Nodes has the puppet_enterprise class and an id'
      return nil
    end

    named = candidates.select { |group| group['name'] == INFRA_GROUP_NAME }
    if named.size == 1
      note "Using #{label(named.first)} as the PE Infrastructure node group; also directly under All Nodes with the puppet_enterprise " \
           "class, and not used: #{labels(candidates - named)}."
      return named.first
    end

    why = named.empty? ? "none is named '#{INFRA_GROUP_NAME}'" : "several are named '#{INFRA_GROUP_NAME}'"
    @infra_problem = "several node groups directly under All Nodes have the puppet_enterprise class and #{why}: #{labels(candidates)}"
    note "Could not identify the PE Infrastructure node group: #{@infra_problem}. Only a node group named '#{PE_MASTER_NAME}' is looked for."
    nil
  end

  def profile_class?(group)
    includes_class?(group, PROFILE)
  end

  def includes_class?(group, class_name)
    group['classes'].is_a?(Hash) && group['classes'].key?(class_name)
  end

  # What the operator may want to know: in the output's `warnings` (when the
  # task goes on to succeed) and on stderr (which Bolt shows only with
  # --stream).
  def note(message)
    warnings << message
    warn message
  end

  def warnings
    @warnings ||= []
  end

  # Node group names and ids are free text. What is shown is text only (the
  # class of anything else, never its contents), with control and format
  # characters (escape sequences, line and bidirectional controls) replaced
  # by spaces, and at most 100 characters.
  def printable(value)
    text = if value.nil?
             ''
           elsif value.is_a?(String)
             value.scrub('?')
           else
             "<#{value.class}>"
           end
    text.gsub(%r{[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]}, ' ')[0, 100]
  end

  def label(group)
    id = group['id'].nil? ? 'no id' : printable(group['id'])
    "'#{printable(group['name'])}' (#{id})"
  end

  # At most five groups are listed.
  def labels(groups)
    listed = groups.first(5).map { |group| label(group) }.join(', ')
    (groups.size > 5) ? "#{listed} and #{groups.size - 5} more" : listed
  end

  # The settings of a class that are set: a Hash without nil or empty values.
  # Anything else (no class, or data that is not a Hash) counts as no settings.
  def set(settings)
    return {} unless settings.is_a?(Hash)
    settings.reject { |_name, value| unset?(value) }
  end

  def not_carried(params, data)
    profile = (params.keys + data.fetch(PROFILE, {}).keys).uniq.grep(PROFILE_SETTING) - CARRIED - IGNORED
    code_manager = CODE_MANAGER_CLASSES.flat_map { |klass| data.fetch(klass, {}).keys.map { |key| "#{klass}::#{key}" } }
    code_manager + profile.map { |key| "#{PROFILE}::#{key}" }
  end

  def truncate(body)
    body = body.to_s
    (body.length > MAX_BODY) ? "#{body[0, MAX_BODY]}..." : body
  end

  def url
    "https://#{certname}:#{CLASSIFIER_PORT}#{GROUPS_PATH}"
  end

  def certname
    Puppet.settings[:certname]
  end

  def error!(msg, kind = CLASSIFIER_ERROR)
    puts({ '_error' => { 'msg' => msg, 'kind' => kind } }.to_json)
    exit 1
  end
end

# Run the task unless an environment flag has been set, signaling not to. The
# environment flag is used to disable auto-execution and enable Ruby unit
# testing of this task.
unless ENV['RSPEC_UNIT_TEST_MODE']
  Puppet.initialize_settings
  GetCodeManagerConfig.new(GetCodeManagerConfig.params_from($stdin.read)).execute!
end
