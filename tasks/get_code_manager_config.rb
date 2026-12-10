#!/opt/puppetlabs/puppet/bin/ruby
# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'
require 'puppet'

# Reads the Code Manager settings of the PE Master node group, for
# peadm::migrate to carry across to the new primary (PE-45912), and for
# peadm::util::copy_deploy_key, which uses only r10k_private_key of the
# settings, and the warnings (PE-48752).
# It prints:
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
# decided that the operator may want to know about which node group it read:
# that it read a group that is not named PE Master, which of several groups it
# used and which it did not, and that several groups could be the PE
# Infrastructure group. Node group names and ids only. The same lines go to
# stderr, which Bolt shows only with --stream, so peadm::migrate and
# peadm::util::copy_deploy_key print them.
#
# The PE Master node group is found by where it is and what it has (see
# find_pe_master), and by its name only where that decides between groups or
# where its position can't be used.
#
# On failure, prints {"_error": {...}} and exits 1. Error messages never quote
# class parameters or configuration data. Apart from node group names and ids,
# the only outside text they quote is an HTTP error body and network or
# certificate error messages.
class GetCodeManagerConfig
  CARRIED = ['r10k_remote', 'r10k_private_key', 'r10k_known_hosts', 'r10k_git_provider'].freeze
  PROFILE = 'puppet_enterprise::profile::master'
  PROFILE_SETTING = %r{\A(r10k_|code_manager_)}.freeze
  IGNORED = ['code_manager_auto_configure'].freeze
  CODE_MANAGER_CLASSES = ['puppet_enterprise::master::code_manager', 'puppet_enterprise::master::code_management'].freeze
  GROUPS_PATH = '/classifier-api/v1/groups'
  MAX_BODY = 500
  # All Nodes has this fixed id on every PE install.
  ALL_NODES_ID = '00000000-0000-4000-8000-000000000000'
  PE_MASTER_NAME = 'PE Master'
  INFRA_GROUP_NAME = 'PE Infrastructure'

  def execute!
    pe_master = find_pe_master(groups)

    params = set(set(pe_master['classes'])[PROFILE])
    data = set(pe_master['config_data']).transform_values { |value| set(value) }
    profile_data = data.fetch(PROFILE, {})
    result = {
      '_sensitive' => { 'settings' => profile_data.merge(params).slice(*CARRIED) },
      'not_carried' => not_carried(params, data),
    }
    result['warnings'] = warnings unless warnings.empty?
    puts result.to_json
  rescue StandardError => e
    # Not e.message: some Ruby errors quote the value they failed on, which can
    # be a setting such as an r10k remote with a credential in it. Instead,
    # give the class, the method or constant name a NameError reports, and the
    # first line of this task in the backtrace (or the first line, if none is).
    missing_name = " (#{e.name})" if e.is_a?(NameError) && e.name
    backtrace = e.backtrace || []
    line = backtrace.find { |frame| frame.start_with?(__FILE__) } || backtrace.first
    error!("Unexpected error reading the Code Manager settings from #{url}: #{e.class}#{missing_name} at #{line}")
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
  rescue SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, Net::OpenTimeout, Net::ReadTimeout => e
    error!("Could not reach the classifier at #{url}: #{e.message}")
  end

  def https
    https = Net::HTTP.new(Puppet.settings[:certname], 4433)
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
    settings.reject { |_name, value| value.nil? || (value.respond_to?(:empty?) && value.empty?) }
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
    "https://#{Puppet.settings[:certname]}:4433#{GROUPS_PATH}"
  end

  def error!(msg, kind = 'peadm/classifier-request-failed')
    puts({ '_error' => { 'msg' => msg, 'kind' => kind } }.to_json)
    exit 1
  end
end

# Run the task unless an environment flag has been set, signaling not to. The
# environment flag is used to disable auto-execution and enable Ruby unit
# testing of this task.
unless ENV['RSPEC_UNIT_TEST_MODE']
  Puppet.initialize_settings
  GetCodeManagerConfig.new.execute!
end
