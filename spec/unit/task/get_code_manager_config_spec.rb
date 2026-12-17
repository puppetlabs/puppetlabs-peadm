# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../tasks/get_code_manager_config'

# PE-45912: peadm::migrate reads the old primary's Code Manager settings with
# this task, so it can install the new primary with the same settings.
describe GetCodeManagerConfig do
  # A plain `let`, not `subject`: examples stub methods on this object, which
  # RuboCop's RSpec/SubjectStub cop disallows on the example group's subject.
  let(:task) { described_class.new }

  let(:https_dbl) { instance_double(Net::HTTP) }
  let(:url) { 'https://primary.example.com:4433/classifier-api/v1/groups' }

  let(:known_hosts) do
    [{ 'name' => 'github.com', 'type' => 'ssh-ed25519', 'key' => 'AAAAC3Nza' }]
  end

  let(:carried) do
    {
      'r10k_remote' => 'git@github.com:example/control-repo.git',
      'r10k_private_key' => '/etc/puppetlabs/puppetserver/ssh/id-control_repo.rsa',
      'r10k_known_hosts' => known_hosts,
      'r10k_git_provider' => 'rugged',
    }
  end

  def pe_master(classes: {}, config_data: nil)
    group = { 'name' => 'PE Master', 'classes' => classes }
    group['config_data'] = config_data if config_data
    [{ 'name' => 'PE Infrastructure', 'classes' => {} }, group]
  end

  def profile(params)
    { 'puppet_enterprise::profile::master' => params }
  end

  # A real Net::HTTPResponse subclass, so the task's is_a?(Net::HTTPSuccess)
  # check sees the true class; only the body is stubbed.
  def stub_response(klass, body, content_type: nil)
    response = klass.new('1.1', (klass == Net::HTTPOK) ? '200' : '503', 'status')
    response['Content-Type'] = content_type if content_type
    allow(response).to receive(:body).and_return(body)
    allow(https_dbl).to receive(:get).with('/classifier-api/v1/groups').and_return(response)
  end

  def stub_groups(groups)
    stub_response(Net::HTTPOK, groups.to_json)
  end

  # Runs the task and returns every line it printed to stdout, and its exit
  # status (nil when it did not exit).
  def run_task
    output = []
    allow(STDOUT).to receive(:puts) { |s| output << s }
    status = nil
    begin
      task.execute!
    rescue SystemExit => e
      status = e.status
    end
    [output, status]
  end

  # Returns the error message, for further checks.
  def expect_error(msg_parts, kind)
    output, status = run_task
    expect(status).to eq(1)
    expect(output.size).to eq(1)
    error = JSON.parse(output.first)['_error']
    expect(error['kind']).to eq(kind)
    expect(error['msg']).to include(*msg_parts)
    error['msg']
  end

  before(:each) do
    allow(Puppet).to receive(:settings).and_return(certname: 'primary.example.com',
                                                    client_datadir: '/opt/puppetlabs/puppet/cache/client_data',
                                                    hostcert: '/etc/puppetlabs/puppet/ssl/certs/primary.pem',
                                                    hostprivkey: '/etc/puppetlabs/puppet/ssl/private_keys/primary.pem',
                                                    localcacert: '/etc/puppetlabs/puppet/ssl/certs/ca.pem')
    allow(File).to receive(:read).and_return('dummy-pem-contents')
    allow(OpenSSL::X509::Certificate).to receive(:new).and_return(instance_double(OpenSSL::X509::Certificate))
    allow(OpenSSL::PKey::RSA).to receive(:new).and_return(instance_double(OpenSSL::PKey::RSA))
    allow(Net::HTTP).to receive(:new).with('primary.example.com', 4433).and_return(https_dbl)
    allow(https_dbl).to receive(:use_ssl=)
    allow(https_dbl).to receive(:cert=)
    allow(https_dbl).to receive(:key=)
    allow(https_dbl).to receive(:verify_mode=)
    allow(https_dbl).to receive(:ca_file=)
  end

  it 'returns the carried settings under _sensitive, and names only for the others' do
    stub_groups(pe_master(classes: profile(carried.merge(
      'r10k_proxy' => 'http://user:SECRET@proxy.example.com:3128',
      'r10k_postrun' => ['/bin/notify-SECRET'],
      'code_manager_auto_configure' => true,
      'code_manager_certname' => 'SECRET.example.com',
      'r10k_trace' => false,
      'replication_mode' => 'none',
      'java_args' => { 'Xmx' => '2g' },
    ))))

    output, status = run_task

    expect(status).to be_nil
    expect(output.size).to eq(1)
    expect(JSON.parse(output.first)).to eq(
      '_sensitive' => { 'settings' => carried },
      'not_carried' => [
        'puppet_enterprise::profile::master::r10k_proxy',
        'puppet_enterprise::profile::master::r10k_postrun',
        'puppet_enterprise::profile::master::code_manager_certname',
        'puppet_enterprise::profile::master::r10k_trace',
      ],
    )
    expect(output.first).not_to include('SECRET')
  end

  it "carries settings from PE Master's configuration data for the profile class, class parameters first" do
    stub_groups(pe_master(
      classes: profile('r10k_remote' => 'https://class.example.com/control.git'),
      config_data: {
        'puppet_enterprise::profile::master' => {
          'r10k_remote' => 'https://data.example.com/control.git',
          'r10k_private_key' => '/etc/puppetlabs/puppetserver/ssh/data.rsa',
        },
      },
    ))

    output, = run_task

    expect(JSON.parse(output.first)).to eq(
      '_sensitive' => {
        'settings' => {
          'r10k_remote' => 'https://class.example.com/control.git',
          'r10k_private_key' => '/etc/puppetlabs/puppetserver/ssh/data.rsa',
        },
      },
      'not_carried' => [],
    )
  end

  it 'does not name settings that are empty' do
    stub_groups(pe_master(classes: profile('r10k_postrun' => [], 'r10k_proxy' => '')))

    output, = run_task

    expect(JSON.parse(output.first)['not_carried']).to eq([])
  end

  it 'leaves out settings that are not set or are null' do
    stub_groups(pe_master(classes: profile('r10k_remote' => 'https://git.example.com/control.git', 'r10k_proxy' => nil)))

    output, = run_task

    expect(JSON.parse(output.first)).to eq(
      '_sensitive' => { 'settings' => { 'r10k_remote' => 'https://git.example.com/control.git' } },
      'not_carried' => [],
    )
  end

  it "names Code Manager entries in PE Master's configuration data, without their values" do
    stub_groups(pe_master(
      classes: profile(carried),
      config_data: {
        'puppet_enterprise::master::code_manager' => { 'sources' => { 'a' => { 'remote' => 'SECRET' } } },
        'puppet_enterprise::master::code_management' => { 'git_private_key' => '/SECRET' },
        'puppet_enterprise::profile::master' => {
          'r10k_proxy' => 'SECRET',
          'code_manager_certname' => 'SECRET',
          'code_manager_auto_configure' => true,
          'java_args' => {},
        },
        'puppet_enterprise::profile::console' => { 'r10k_unrelated' => 'x' },
        'puppet_enterprise::master::code_manager_unrelated' => 'not a hash',
      },
    ))

    output, = run_task

    expect(JSON.parse(output.first)['not_carried']).to eq([
                                                            'puppet_enterprise::master::code_manager::sources',
                                                            'puppet_enterprise::master::code_management::git_private_key',
                                                            'puppet_enterprise::profile::master::r10k_proxy',
                                                            'puppet_enterprise::profile::master::code_manager_certname',
                                                          ])
    expect(output.first).not_to include('SECRET')
  end

  it 'returns no settings when PE Master has no puppet_enterprise::profile::master class' do
    stub_groups(pe_master)

    output, = run_task

    expect(JSON.parse(output.first)).to eq('_sensitive' => { 'settings' => {} }, 'not_carried' => [])
  end

  it 'fails when there is no PE Master group' do
    stub_groups([{ 'name' => 'PE Infrastructure', 'classes' => {} }])

    expect_error(["The classifier at #{url} has no 'PE Master' node group."], 'peadm/pe-master-group-missing')
  end

  # Customers rename built-in node groups (PE-47659 was a renamed PE
  # Infrastructure group). When the PE Infrastructure group can be identified
  # (directly under All Nodes, with the puppet_enterprise class and an id), the
  # PE Master group is one of its direct children: one that has the
  # puppet_enterprise::profile::master class, or is named PE Master. Compiler
  # groups that have the class are below PE Master, not direct children. When it
  # cannot be identified, only a group named PE Master is looked for. What the
  # task decided that the operator may want to know goes in `warnings` (and on
  # stderr), as names and ids only.
  describe 'finding the PE Master group by where it is' do
    let(:all_nodes) { '00000000-0000-4000-8000-000000000000' }
    let(:secret_profile) { profile('r10k_remote' => 'https://user:SECRET@git.example.com/x.git') }
    let(:profile_class) { 'puppet_enterprise::profile::master' }

    def infra(name: 'PE Infrastructure', id: 'infra')
      { 'id' => id, 'name' => name, 'parent' => all_nodes, 'classes' => { 'puppet_enterprise' => {} } }
    end

    def master(name: 'PE Master', id: 'master', classes: profile(carried), parent: 'infra')
      { 'id' => id, 'name' => name, 'parent' => parent, 'classes' => classes }
    end

    def compiler_group
      { 'id' => 'compilers', 'name' => 'PE Compiler', 'parent' => 'master', 'classes' => profile('puppetdb_host' => ['x']) }
    end

    def carried_settings
      { '_sensitive' => { 'settings' => carried }, 'not_carried' => [] }
    end

    # The task's stdout lines, exit status and everything it wrote to stderr.
    def run_task_and_stderr
      original = $stderr
      $stderr = StringIO.new
      output, status = run_task
      [output, status, $stderr.string]
    ensure
      $stderr = original
    end

    def renamed_note(name, id)
      "The Code Manager settings are read from the node group '#{name}' (#{id}), which is directly under the PE Infrastructure group " \
        "and has the #{profile_class} class, not from a node group named 'PE Master'."
    end

    # Runs the task, expects settings and exactly this note, in `warnings` and on stderr.
    def expect_carried_settings_with(note)
      output, status, stderr = run_task_and_stderr

      expect(status).to be_nil
      expect(JSON.parse(output.first)).to eq(carried_settings.merge('warnings' => [note]))
      expect(stderr).to eq("#{note}\n")
    end

    context 'when the PE Infrastructure group is identified' do
      it 'reads a PE Master group with the usual name, and says nothing' do
        stub_groups([infra, master, compiler_group])

        output, status, stderr = run_task_and_stderr

        expect(status).to be_nil
        expect(JSON.parse(output.first)).to eq(carried_settings)
        expect(stderr).to be_empty
      end

      it 'reads a PE Master group that has been renamed, and says which group it read' do
        stub_groups([infra, master(name: 'Primary Servers'), compiler_group])

        expect_carried_settings_with(renamed_note('Primary Servers', 'master'))
      end

      it 'reads a renamed PE Master group when the PE Infrastructure group has been renamed too' do
        stub_groups([infra(name: 'Our Infrastructure'), master(name: 'Primary Servers'), compiler_group])

        expect_carried_settings_with(renamed_note('Primary Servers', 'master'))
      end

      # The name PE Master may be taken by another group, once the real one is
      # renamed. The real one is the one that is under PE Infrastructure.
      it 'does not mistake a group that took the name PE Master elsewhere for the renamed one' do
        decoy = master(id: 'decoy', parent: all_nodes, classes: secret_profile)
        stub_groups([infra, master(name: 'Primary Servers'), decoy])

        expect_carried_settings_with(renamed_note('Primary Servers', 'master'))
      end

      it 'reads a PE Master group that has no profile class' do
        stub_groups([infra, master(classes: {})])

        output, status, stderr = run_task_and_stderr

        expect(status).to be_nil
        expect(JSON.parse(output.first)).to eq('_sensitive' => { 'settings' => {} }, 'not_carried' => [])
        expect(stderr).to be_empty
      end

      it 'does not count a group below PE Master that has the puppet_enterprise class as a PE Infrastructure group' do
        nested = { 'id' => 'nested', 'name' => 'Nested', 'parent' => 'master', 'classes' => { 'puppet_enterprise' => {} } }
        stub_groups([infra(name: 'Our Infrastructure'), master(name: 'Primary Servers'), nested])

        expect_carried_settings_with(renamed_note('Primary Servers', 'master'))
      end

      # All Nodes is its own parent in the classifier. It is not a PE Infrastructure group, whatever classes it has.
      it 'does not count All Nodes itself as a PE Infrastructure group' do
        root = { 'id' => all_nodes, 'name' => 'All Nodes', 'parent' => all_nodes, 'classes' => { 'puppet_enterprise' => {} } }
        stub_groups([root, infra(name: 'Our Infrastructure'), master(name: 'Primary Servers')])

        expect_carried_settings_with(renamed_note('Primary Servers', 'master'))
      end

      it 'does not count a group whose classes are not a Hash, as the PE Infrastructure group or as PE Master' do
        no_classes = { 'id' => 'plain', 'name' => 'Plain', 'parent' => all_nodes, 'classes' => nil }
        stub_groups([no_classes, infra, master(name: 'Primary Servers', classes: [profile_class])])

        expect_error(["has no node group directly under the PE Infrastructure group 'PE Infrastructure' (infra) that is named 'PE Master' or has the " \
                      "#{profile_class} class."], 'peadm/pe-master-group-missing')
      end

      it 'fails, saying what it looked for, when nothing under the PE Infrastructure group qualifies, without any group data' do
        # config_data is not what the lookup goes by: this group does not qualify.
        other = { 'id' => 'other', 'name' => 'Something Else', 'parent' => 'infra', 'classes' => {},
                  'config_data' => { profile_class => { 'r10k_remote' => 'https://user:SECRET@git.example.com/x.git' } } }
        stub_groups([infra, other])

        msg = expect_error(["The classifier at #{url} has no node group directly under the PE Infrastructure group 'PE Infrastructure' (infra) " \
                            "that is named 'PE Master' or has the #{profile_class} class."], 'peadm/pe-master-group-missing')
        expect(msg).not_to include('SECRET')
      end

      # The only place a group named PE Master is not used is when it is not where PE Master is.
      it 'names a group called PE Master that is not under the PE Infrastructure group, saying it was not used' do
        elsewhere = { 'id' => 'elsewhere', 'name' => 'PE Master', 'parent' => all_nodes, 'classes' => secret_profile }
        stub_groups([infra, elsewhere])

        msg = expect_error(["has no node group directly under the PE Infrastructure group 'PE Infrastructure' (infra)",
                            "A node group named 'PE Master' that is not directly under it was not used: 'PE Master' (elsewhere)."],
                           'peadm/pe-master-group-missing')
        expect(msg).not_to include('SECRET')
      end

      # Several groups under PE Infrastructure qualify. The task chooses only a
      # group that is both named PE Master and has the class (what PE creates),
      # and only if there is exactly one; the others are named. Anything else
      # could be a group made to be taken for PE Master, so it stops.
      context 'when several of its children qualify' do
        let(:other) { master(name: 'Backup Master', id: 'other', classes: secret_profile) }
        let(:third) { master(name: 'Third Master', id: 'third', classes: secret_profile) }
        let(:note) do
          "Using 'PE Master' (master) as the PE Master node group; also directly under the PE Infrastructure group with the #{profile_class} " \
            "class or named 'PE Master', and not used: 'Backup Master' (other), 'Third Master' (third)."
        end

        [[:before, 'first'], [:after, 'last']].each do |where, label|
          it "uses the one named PE Master that has the class, when it is #{label} in the list, and names the others, without their data" do
            others = [other, third]
            stub_groups([infra] + ((where == :before) ? [master] + others : others + [master]))

            output, status, stderr = run_task_and_stderr

            expect(status).to be_nil
            expect(JSON.parse(output.first)).to eq(carried_settings.merge('warnings' => [note]))
            expect(stderr).to eq("#{note}\n")
            expect(stderr + output.first).not_to include('SECRET')
          end
        end

        # S3: the one named PE Master that has the class wins, even over a renamed
        # group that has it, so the name PE Master has to stay with the real group.
        it 'uses the one named PE Master that has the class over a renamed group that has it, and says which it did not use' do
          stub_groups([infra, master(name: 'Primary Servers', id: 'real'), master(classes: secret_profile, id: 'named')])

          output, status, stderr = run_task_and_stderr

          expect(status).to be_nil
          expect(stderr).to include("Using 'PE Master' (named)").and include("not used: 'Primary Servers' (real)")
          expect(JSON.parse(output.first)['warnings']).to eq([stderr.chomp])
        end

        # A group that has the class must not outrank a PE Master group that has none...
        it 'fails when the one named PE Master has no class and another group has it, without their data' do
          stub_groups([infra, master(classes: {}), other])

          msg = expect_error(["has more than one possible PE Master node group: 'PE Master' (master), 'Backup Master' (other).",
                              "exactly one of them is both named 'PE Master' and has the #{profile_class} class"],
                             'peadm/pe-master-group-ambiguous')
          expect(msg).not_to include('SECRET')
        end

        # ...and a group that took the name PE Master, without the class, must not take the place of a renamed one that has it.
        it 'fails when the one named PE Master has no class, and a renamed group has it' do
          stub_groups([infra, master(name: 'Primary Servers', id: 'real'), master(classes: {}, id: 'named')])

          expect_error(["has more than one possible PE Master node group: 'Primary Servers' (real), 'PE Master' (named)."], 'peadm/pe-master-group-ambiguous')
        end

        it 'fails, naming them, when none of them is named PE Master, without their data' do
          stub_groups([infra, master(name: 'Primary A', classes: secret_profile), master(name: 'Primary B', id: 'other', classes: secret_profile)])

          msg = expect_error(["The classifier at #{url} has more than one possible PE Master node group: 'Primary A' (master), 'Primary B' (other).",
                              "Rename the groups that are not the PE Master group and, if they should not have the #{profile_class} class, remove it from them."],
                             'peadm/pe-master-group-ambiguous')
          expect(msg).not_to include('SECRET')
        end

        it 'fails when more than one of them is named PE Master and has the class' do
          stub_groups([infra, master, master(id: 'master2', classes: secret_profile)])

          msg = expect_error(["has more than one possible PE Master node group: 'PE Master' (master), 'PE Master' (master2)."], 'peadm/pe-master-group-ambiguous')
          expect(msg).not_to include('SECRET')
        end

        it 'lists at most five of them' do
          groups = (1..8).map { |n| master(name: "Group #{n}", id: "g#{n}") }
          stub_groups([infra] + groups)

          msg = expect_error(['has more than one possible PE Master node group:'], 'peadm/pe-master-group-ambiguous')
          expect(msg).to include("'Group 5' (g5) and 3 more.")
          expect(msg).not_to include('Group 6')
        end
      end

      # Node group names are free text: what is printed is one line, without
      # control or format characters (escape sequences, line and bidirectional
      # controls), of at most 100 characters, and never the data of a name that
      # is not text.
      describe 'how a group name is shown' do
        {
          'control characters'              => ["A\nB\e[31mC", "'A B [31mC'"],
          'line and bidirectional controls' => ["A\u2028B\u202EC", "'A B C'"],
          'more than 100 characters'        => ['x' * 5000, "'#{'x' * 100}'"],
          'a Hash instead of text'          => [{ 'r10k_remote' => 'https://user:SECRET@git.example.com/x.git' }, "'<Hash>'"],
          'no name'                         => [nil, "''"],
        }.each do |what, (name, shown)|
          it "shows a name with #{what} as #{shown}, in a note, an error, warnings and stderr" do
            stub_groups([infra, master(name: name, id: 'real')])
            output, status, stderr = run_task_and_stderr

            expect(status).to be_nil
            note = "The Code Manager settings are read from the node group #{shown} (real), which is directly under the PE Infrastructure group " \
                   "and has the #{profile_class} class, not from a node group named 'PE Master'."
            expect(stderr).to eq("#{note}\n")
            expect(JSON.parse(output.first)['warnings']).to eq([note])
            expect(stderr + output.first).not_to include('SECRET')

            stub_groups([infra, master(name: name, id: 'real'), master(name: 'Other', id: 'other')])
            msg = expect_error(["more than one possible PE Master node group: #{shown} (real), 'Other' (other)."], 'peadm/pe-master-group-ambiguous')
            expect(msg).not_to include('SECRET')
          end
        end

        # to_json refuses such bytes, so the response is built by hand.
        it 'shows a name with bytes that are not UTF-8 with a ? in their place' do
          body = [infra, master(name: 'Pri-BAD-mary', id: 'real')].to_json.b.sub('-BAD-', "\xFF".b).force_encoding('UTF-8')
          stub_response(Net::HTTPOK, body)

          output, status, stderr = run_task_and_stderr

          expect(status).to be_nil
          expect(stderr).to include("the node group 'Pri?mary' (real)")
          expect(JSON.parse(output.first)['warnings'].first).to include("'Pri?mary' (real)")
        end

        it 'shows a group with no id as (no id)' do
          stub_groups([infra, master(name: 'A', id: nil), master(name: 'B', id: 'b')])

          expect_error(["more than one possible PE Master node group: 'A' (no id), 'B' (b)."], 'peadm/pe-master-group-ambiguous')
        end
      end
    end

    context 'when several groups under All Nodes have the puppet_enterprise class' do
      let(:other_infra) { { 'id' => 'other-infra', 'name' => 'Other Group', 'parent' => all_nodes, 'classes' => { 'puppet_enterprise' => {} } } }

      it 'uses the one named PE Infrastructure, and says so' do
        stub_groups([other_infra, infra, master])

        expect_carried_settings_with("Using 'PE Infrastructure' (infra) as the PE Infrastructure node group; also directly under All Nodes with the " \
                                     "puppet_enterprise class, and not used: 'Other Group' (other-infra).")
      end

      context 'and none is named PE Infrastructure' do
        let(:reason) do
          'several node groups directly under All Nodes have the puppet_enterprise class and none is named \'PE Infrastructure\': ' \
            "'Other Group' (other-infra), 'Our Infrastructure' (infra)"
        end

        it 'still reads the group named PE Master, and says it could not tell which is the PE Infrastructure group' do
          stub_groups([other_infra, infra(name: 'Our Infrastructure'), master])

          expect_carried_settings_with("Could not identify the PE Infrastructure node group: #{reason}. Only a node group named 'PE Master' is looked for.")
        end

        it 'fails, saying why, when the PE Master group has been renamed' do
          stub_groups([other_infra, infra(name: 'Our Infrastructure'), master(name: 'Primary Servers')])

          expect_error(["The classifier at #{url} has no 'PE Master' node group.", "The PE Infrastructure group could not be identified (#{reason})"],
                       'peadm/pe-master-group-missing')
        end
      end

      it 'says several are named PE Infrastructure when that is why it cannot choose' do
        twin = other_infra.merge('name' => 'PE Infrastructure')
        stub_groups([twin, infra, master])

        output, status, stderr = run_task_and_stderr

        expect(status).to be_nil
        expect(JSON.parse(output.first)['_sensitive']).to eq('settings' => carried)
        expect(stderr).to include("and several are named 'PE Infrastructure': 'PE Infrastructure' (other-infra), 'PE Infrastructure' (infra)")
      end
    end

    # Without a PE Infrastructure group to look under, only a group named PE
    # Master is looked for, as when that was all that was looked for.
    context 'when the PE Infrastructure group cannot be identified' do
      it 'reads the group named PE Master, without saying anything when no group has the class under All Nodes' do
        stub_groups([{ 'id' => 'plain', 'name' => 'Some Group', 'parent' => all_nodes, 'classes' => {} }, master])

        output, status, stderr = run_task_and_stderr

        expect(status).to be_nil
        expect(JSON.parse(output.first)).to eq(carried_settings)
        expect(stderr).to be_empty
      end

      it 'does not take a group under All Nodes without the puppet_enterprise class for it' do
        not_infra = { 'id' => 'infra', 'name' => 'Custom Group', 'parent' => all_nodes, 'classes' => {} }
        stub_groups([not_infra, master(name: 'Primary Servers')])

        expect_error(["The classifier at #{url} has no 'PE Master' node group.",
                      'The PE Infrastructure group could not be identified (no node group directly under All Nodes has the puppet_enterprise class and an id)'],
                     'peadm/pe-master-group-missing')
      end

      it 'does not take a group without an id for it' do
        no_id = { 'name' => 'PE Infrastructure', 'parent' => all_nodes, 'classes' => { 'puppet_enterprise' => {} } }
        decoy = { 'id' => 'decoy', 'name' => 'Decoy', 'classes' => secret_profile }
        stub_groups([no_id, decoy])

        msg = expect_error(["The classifier at #{url} has no 'PE Master' node group."], 'peadm/pe-master-group-missing')
        expect(msg).not_to include('SECRET')
      end

      # Without a PE Infrastructure group there is nothing to tell them apart by, not even a class.
      it 'fails, saying why it could not be identified, when several groups are named PE Master and only one has the class' do
        with_secret = { 'id' => 'b', 'name' => 'PE Master', 'classes' => {}, 'config_data' => secret_profile }
        stub_groups([{ 'id' => 'a', 'name' => 'PE Master', 'classes' => profile(carried) }, with_secret])

        msg = expect_error(["The classifier at #{url} has more than one node group named 'PE Master': a, b.",
                            'The PE Infrastructure group could not be identified (no node group directly under All Nodes has the puppet_enterprise class and an id)'],
                           'peadm/pe-master-group-ambiguous')
        expect(msg).not_to include('SECRET')
      end
    end
  end

  it 'fails with only the _error JSON on stdout when the classifier returns an error' do
    stub_response(Net::HTTPServiceUnavailable, 'classifier is down')

    expect_error(["Classifier returned HTTP 503 for #{url}: classifier is down"], 'peadm/classifier-request-failed')
  end

  it 'cuts a long error body short' do
    stub_response(Net::HTTPServiceUnavailable, 'x' * 2000)

    output, = run_task

    msg = JSON.parse(output.first)['_error']['msg']
    expect(msg).to end_with("#{'x' * 500}...")
    expect(msg.length).to be < 700
  end

  [
    [{ 'r10k_remote' => 'https://user:SECRET@git.example.com/control.git' }, 'got a Hash'],
    [['https://user:SECRET@git.example.com/control.git'], 'got a list holding a String'],
  ].each do |body, got|
    it "fails, without the body, when the classifier returns JSON that is not a list of node groups (#{body.class})" do
      stub_response(Net::HTTPOK, body.to_json)

      msg = expect_error(["Classifier returned JSON that is not a list of node groups for #{url} (#{got})."], 'peadm/classifier-request-failed')
      expect(msg).not_to include('SECRET')
    end
  end

  it 'treats PE Master configuration data that is not a Hash as no data' do
    stub_groups(pe_master(classes: profile(carried), config_data: 'https://user:SECRET@git.example.com/control.git'))

    output, status = run_task

    expect(status).to be_nil
    expect(JSON.parse(output.first)).to eq('_sensitive' => { 'settings' => carried }, 'not_carried' => [])
  end

  it 'treats PE Master classes that are not a Hash as no classes' do
    stub_groups([{ 'name' => 'PE Master', 'classes' => ['puppet_enterprise::profile::master'] }])

    output, status = run_task

    expect(status).to be_nil
    expect(JSON.parse(output.first)).to eq('_sensitive' => { 'settings' => {} }, 'not_carried' => [])
  end

  # A forced error, so the check does not depend on which Ruby errors quote values.
  it 'reports an unexpected error by class and task line, without its message' do
    stub_groups(pe_master(classes: profile(carried)))
    allow(task).to receive(:not_carried).and_raise(ArgumentError, 'https://user:SECRET@git.example.com/control.git')

    msg = expect_error(['Unexpected error reading the Code Manager settings', 'ArgumentError at '], 'peadm/classifier-request-failed')
    expect(msg).to match(%r{ at \S*tasks/get_code_manager_config\.rb:\d+})
    expect(msg).not_to include('SECRET')
  end

  it 'names the missing method of an unexpected NoMethodError, without its message' do
    stub_groups(pe_master(classes: profile(carried)))
    allow(task).to receive(:not_carried)
      .and_raise(NoMethodError.new('undefined method for "https://user:SECRET@git.example.com/control.git"', :transform_values))

    msg = expect_error(['NoMethodError (transform_values) at '], 'peadm/classifier-request-failed')
    expect(msg).to match(%r{ at \S*tasks/get_code_manager_config\.rb:\d+})
    expect(msg).not_to include('SECRET')
  end

  it 'leaves out an empty name of an unexpected NameError' do
    stub_groups(pe_master(classes: profile(carried)))
    allow(task).to receive(:not_carried).and_raise(NameError, 'SECRET')

    msg = expect_error(['NameError at '], 'peadm/classifier-request-failed')
    expect(msg).not_to include('()', 'SECRET')
  end

  # The parser's message quotes the body, which can hold an r10k remote with a
  # credential in it, so the error gives only its type and size.
  it 'fails, without the body, when the classifier returns a body that is not JSON' do
    stub_response(Net::HTTPOK, '[{"r10k_remote": https://user:SECRET@git.example.com/control.git}]', content_type: 'text/html')

    msg = expect_error(["Classifier returned a response that is not JSON for #{url} (Content-Type text/html, 66 bytes)."],
                       'peadm/classifier-request-failed')
    expect(msg).not_to include('SECRET')
  end

  it 'says when a body that is not JSON has no Content-Type' do
    stub_response(Net::HTTPOK, '<html>proxy page</html>')

    expect_error(["Classifier returned a response that is not JSON for #{url} (no Content-Type, 23 bytes)."], 'peadm/classifier-request-failed')
  end

  [
    [Errno::ECONNREFUSED, 'connect(2) for primary.example.com port 4433', 'Connection refused'],
    [SocketError, 'getaddrinfo: Name or service not known', 'getaddrinfo'],
    [Net::OpenTimeout, 'execution expired', 'execution expired'],
    [OpenSSL::SSL::SSLError, 'certificate verify failed', 'certificate verify failed'],
  ].each do |error_class, message, expected|
    it "fails with the _error JSON when the classifier cannot be reached (#{error_class})" do
      allow(https_dbl).to receive(:get).and_raise(error_class, message)

      expect_error(["Could not reach the classifier at #{url}", expected], 'peadm/classifier-request-failed')
    end
  end

  it 'reports a missing certificate file as a certificate error, not a network one' do
    allow(File).to receive(:read).with('/etc/puppetlabs/puppet/ssl/certs/primary.pem')
                                 .and_raise(Errno::ENOENT, '/etc/puppetlabs/puppet/ssl/certs/primary.pem')

    expect_error(["Could not load this node's certificate or key", 'No such file or directory'], 'peadm/certificate-error')
  end

  it 'verifies the classifier certificate' do
    stub_groups(pe_master)
    expect(https_dbl).to receive(:verify_mode=).with(OpenSSL::SSL::VERIFY_PEER)

    run_task
  end

  # The task runs under the old primary's agent Ruby: 2.5 on PE 2019.8.
  it 'uses no Ruby method newer than 2.5' do
    # IO.binread: File.read is stubbed for these examples.
    source = IO.binread(File.join(__dir__, '../../../tasks/get_code_manager_config.rb'))
    expect(source).not_to match(%r{\.filter_map\b|\.to_h\s*(\{|do\b)|\.tally\b|\.then\b|\bdef \w+[?!]?(\(.*\))? =})
  end

  it 'runs with the parameters Bolt writes to stdin' do
    # IO.binread: File.read is stubbed for these examples.
    source = IO.binread(File.join(__dir__, '../../../tasks/get_code_manager_config.rb'))
    expect(source).to match(%r{^\s*GetCodeManagerConfig\.new\(GetCodeManagerConfig\.params_from\(\$stdin\.read\)\)\.execute!$})
  end

  describe 'the catalog parameter' do
    let(:catalog_path) { '/opt/puppetlabs/puppet/cache/client_data/catalog/primary.example.com.json' }

    it 'reads no catalog, and adds nothing to the output, without catalog' do
      stub_groups(pe_master(classes: profile(carried)))
      expect(File).not_to receive(:read).with(catalog_path)

      output, = run_task

      expect(JSON.parse(output.first)).to eq('_sensitive' => { 'settings' => carried }, 'not_carried' => [])
    end

    ['{"catalog":false}', '{"catalog":"true"}', '{"_task":"peadm::get_code_manager_config"}', ''].each do |input|
      it "reads no catalog for #{input.inspect}" do
        stub_groups(pe_master)
        expect(File).not_to receive(:read).with(catalog_path)
        task = described_class.new(described_class.params_from(input))
        allow(STDOUT).to receive(:puts)

        task.execute!
      end
    end

    it 'reads the catalog for {"catalog":true}' do
      stub_groups(pe_master)
      expect(File).to receive(:read).with(catalog_path).and_raise(Errno::ENOENT, catalog_path)
      task = described_class.new(described_class.params_from('{"catalog":true,"_task":"peadm::get_code_manager_config"}'))
      allow(task).to receive_messages(read_known_hosts: nil, confd_files: {})
      allow(task).to receive(:warn)
      output = []
      allow(STDOUT).to receive(:puts) { |text| output << text }

      task.execute!

      expect(JSON.parse(output.first)).to include('catalog' => nil)
    end

    it 'fails with the _error JSON when stdin is not JSON' do
      output = []
      allow(STDOUT).to receive(:puts) { |text| output << text }

      expect { described_class.params_from('{catalog: true') }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
      expect(JSON.parse(output.first)['_error']['kind']).to eq('peadm/invalid-parameters')
    end

    it 'reads a JSON object, and anything else as no parameters' do
      expect(described_class.params_from('{"catalog":true}')).to eq('catalog' => true)
      expect(described_class.params_from('[1]')).to eq({})
      expect(described_class.params_from("  \n")).to eq({})
    end
  end

  # The constants describe PE's classes; these are the ways they depend on one
  # another.
  describe 'the setting lists' do
    let(:catalog_names) { described_class::CATALOG_SETTINGS.transform_values(&:keys) }

    it 'passes down only code_management settings it carries or names' do
      code_management = catalog_names[described_class::CODE_MANAGEMENT] + described_class::NOT_CARRIED[described_class::CODE_MANAGEMENT].keys
      expect(described_class::PASSED_DOWN.keys - code_management).to eq([])
      expect(described_class::CARRIED_AS_PROFILE - described_class::PASSED_DOWN.keys).to eq([])
    end

    it 'never carries a setting it names as a secret or as not carried' do
      [described_class::SECRETS, described_class::NOT_CARRIED.transform_values(&:keys)].each do |names|
        names.each { |klass, settings| expect(catalog_names[klass] & settings).to eq([]) }
      end
    end

    it 'names file settings that it carries' do
      carried = catalog_names.flat_map { |klass, names| names.map { |name| "#{klass}::#{name}" } }
      expect(described_class::FILE_SETTINGS.keys - carried).to eq([])
    end
  end

  # PE-49231 multi-repo: the Code Manager settings can be set outside the PE
  # Master node group, such as in node-specific Hiera in the control repo
  # (PE-45758), so with catalog: true the task also reads the values the old
  # primary's last catalog used, from the catalog its agent cached.
  describe 'with catalog: true' do
    let(:task) { described_class.new('catalog' => true) }
    let(:catalog_path) { '/opt/puppetlabs/puppet/cache/client_data/catalog/primary.example.com.json' }
    let(:code_manager) { 'puppet_enterprise::master::code_manager' }
    let(:code_management) { 'puppet_enterprise::master::code_management' }
    let(:profile_name) { 'puppet_enterprise::profile::master' }

    let(:sources) do
      {
        'control' => { 'remote' => 'git@git.example.com:control-repo.git', 'prefix' => false, 'ignore_branch_prefixes' => ['cm_ai'] },
        'keys' => { 'remote' => 'ssh://git@git.example.com/keys.git', 'prefix' => true },
      }
    end

    # What a PE 2025.12.2 primary's catalog has for the two classes when nothing
    # is set: the parameters that have a default, and those PE passes down.
    # Puppet leaves out the ones that are undef.
    let(:code_manager_params) do
      {
        'certname' => 'primary.example.com', 'webserver_ssl_host' => '0.0.0.0', 'webserver_ssl_port' => 8170,
        'datadir' => '/opt/puppetlabs/server/data/code-manager/', 'cachedir' => '/opt/puppetlabs/server/data/code-manager/cache',
        'authenticate_webhook' => true, 'full_deploy' => false, 'r10k_trace' => false,
        'deploy_pool_size' => 2, 'deploy_pool_cleanup_interval' => 100, 'download_pool_size' => 4,
        'timeouts_fetch' => 30, 'timeouts_deploy' => 600, 'timeouts_hook' => 30, 'timeouts_shutdown' => 610,
        'timeouts_wait' => 700, 'timeouts_sync' => 300, 'purge_allowlist' => ['.resource_types'],
        'puppet_master_port' => 8140, 'git_settings_from_code_mgmt' => { 'private-key' => '/SECRET-PASSED-DOWN.rsa' },
        'remote' => 'git@git.example.com:SECRET-PASSED-DOWN.git',
      }
    end
    let(:code_management_params) do
      {
        'certname' => 'primary.example.com', 'code_manager_certname' => 'primary.example.com', 'primary_certname' => 'primary.example.com',
        'code_manager_auto_configure' => true, 'file_sync_enabled' => true, 'replication_mode' => 'none', 'provisioned_replicas' => [],
        'puppetserver_codedir' => '/etc/puppetlabs/puppetserver/code', 'ssl_listen_port' => 8140,
        'git_repositories' => [], 'r10k_known_hosts' => [], 'r10k_config_mode' => '0640', 'r10k_config_group' => 'pe-puppet',
        'file_sync_copy_method' => 'shell-cp', 'file_sync_versioned_sync_pool' => 2, 'cert_data_discard_history' => true,
      }
    end

    def title(klass)
      klass.split('::').map(&:capitalize).join('::')
    end

    # The old primary's cached catalog: the profile class, and the two Code
    # Manager classes with these settings on top of what PE always has.
    # sensitive: the names of Sensitive parameters, by class (:cm or :cmg).
    # profile: the profile class's parameters (a PE catalog always has
    # code_manager_auto_configure, a Boolean with a default).
    def stub_catalog(cm: {}, cmg: {}, profile: { 'code_manager_auto_configure' => true }, profile_class: true, code_manager_class: true, name: 'primary.example.com', sensitive: {})
      resources = [
        { 'type' => 'File', 'title' => '/etc/puppetlabs/r10k/r10k.yaml', 'parameters' => { 'content' => 'SECRET' }, 'sensitive_parameters' => ['content'] },
        { 'type' => 'Class', 'title' => title(code_management), 'parameters' => code_management_params.merge(cmg), 'sensitive_parameters' => sensitive[:cmg] },
      ]
      if code_manager_class
        resources << { 'type' => 'Class', 'title' => title(code_manager), 'parameters' => code_manager_params.merge(cm), 'sensitive_parameters' => sensitive[:cm] }
      end
      resources << { 'type' => 'Class', 'title' => title(profile_name), 'parameters' => profile } if profile_class
      resources.each { |resource| resource.delete('sensitive_parameters') if resource['sensitive_parameters'].nil? }
      allow(File).to receive(:read).with(catalog_path).and_return({ 'name' => name, 'environment' => 'production', 'resources' => resources }.to_json)
      allow(File).to receive(:mtime).with(catalog_path).and_return(Time.utc(2026, 12, 4, 5, 30, 0))
    end

    # A catalog compiled with Code Manager off: the profile and code_management
    # have code_manager_auto_configure false, and there is no code_manager.
    def stub_catalog_code_manager_off(cmg: {})
      stub_catalog(code_manager_class: false, profile: { 'code_manager_auto_configure' => false },
                   cmg: { 'code_manager_auto_configure' => false }.merge(cmg))
    end

    def result
      output, status = run_task
      expect(status).to be_nil
      expect(output.size).to eq(1)
      JSON.parse(output.first)
    end

    before(:each) do
      # The files are not on this machine; 'checking the files' tests the check.
      stub_groups(pe_master)
      # Ten minutes after the catalog was cached (see stub_catalog), with the
      # agent's default run interval and environment, no SSH host keys file and
      # nothing in Puppet Server's conf.d. The examples that test these change
      # them.
      allow(task).to receive_messages(now: Time.utc(2026, 12, 4, 5, 40, 0), read_known_hosts: nil, confd_files: {})
      allow(task).to receive(:check_file).and_return(note: nil)
      allow(task).to receive(:agent_setting).with(:runinterval).and_return(1800)
      allow(task).to receive(:agent_setting).with(:environment).and_return('production')
    end

    it 'carries settings set outside the PE Master group, keyed by class, and names the files they use' do
      stub_catalog(
        cm: { 'sources' => sources, 'deploy_pool_size' => 3 },
        cmg: { 'git_private_key' => '/etc/puppetlabs/puppetserver/ssh/id-control_repo.rsa', 'r10k_known_hosts' => known_hosts },
      )

      expect(result).to eq(
        '_sensitive' => {
          'settings' => {},
          'catalog_settings' => {
            "#{code_manager}::sources" => sources,
            "#{code_manager}::deploy_pool_size" => 3,
            "#{code_management}::git_private_key" => '/etc/puppetlabs/puppetserver/ssh/id-control_repo.rsa',
            # profile::master always passes its own value (default []) down, so
            # this one has to be set on the profile.
            "#{profile_name}::r10k_known_hosts" => known_hosts,
          },
          'key_files' => { "#{code_management}::git_private_key" => ['/etc/puppetlabs/puppetserver/ssh/id-control_repo.rsa'] },
        },
        'not_carried' => [],
        'secrets' => [],
        'secret_entries' => {},
        'known_hosts_file' => { 'entries' => [], 'hashed' => 0 },
        'catalog' => "#{catalog_path}, cached 2026-12-04T05:30:00Z (10 minutes ago), compiled in the environment 'production'",
      )
    end

    it 'reads the catalog that the agent cached for this node, not PuppetDB' do
      stub_catalog(cm: { 'sources' => sources })
      expect(Net::HTTP).not_to receive(:new).with('primary.example.com', 8081)

      expect(result['_sensitive']['catalog_settings']).to eq("#{code_manager}::sources" => sources)
    end

    # The task may run with a locale that is not UTF-8 (LANG=C under Bolt).
    it 'parses the catalog as UTF-8, whatever the locale' do
      stub_catalog(cm: { 'sources' => { 'contrôle' => { 'remote' => 'git@git.example.com:c.git' } } })
      text = File.read(catalog_path).dup.force_encoding(Encoding::US_ASCII)
      allow(File).to receive(:read).with(catalog_path).and_return(text)
      allow(JSON).to receive(:parse).and_call_original
      expect(JSON).to receive(:parse).with(satisfy { |json| json.include?('"resources"') && json.encoding == Encoding::UTF_8 }).and_call_original

      output = result
      expect(output).not_to have_key('warnings')
      expect(output['_sensitive']['catalog_settings']).to eq("#{code_manager}::sources" => { 'contrôle' => { 'remote' => 'git@git.example.com:c.git' } })
    end

    it 'carries nothing when only what PE always has is in the catalog' do
      stub_catalog

      expect(result['_sensitive']).to eq('settings' => {}, 'catalog_settings' => {}, 'key_files' => {})
    end

    it 'reads a catalog without code_manager, as when Code Manager is off' do
      stub_catalog_code_manager_off(cmg: { 'git_proxy' => 'http://proxy.example.com:3128' })

      expect(result['_sensitive']['catalog_settings']).to eq("#{code_management}::git_proxy" => 'http://proxy.example.com:3128')
    end

    # The PE Master group can keep configuration data for code_manager after
    # Code Manager is turned off. No Puppet run adds the class while it stays
    # off, so the data is named rather than compared.
    it "does not compare the PE Master group's configuration data for code_manager when the catalog has Code Manager off, and names it" do
      stub_groups(pe_master(config_data: { code_manager => { 'deploy_pool_size' => 4, 'sources' => sources } }))
      stub_catalog_code_manager_off

      output = result
      expect(output['_sensitive']['catalog_settings']).to eq({})
      expect(output['not_carried']).to eq(["#{code_manager}::deploy_pool_size", "#{code_manager}::sources"])
      # migrate turns Code Manager on, so say why that data is named.
      expect(output['warnings']).to eq([
                                         "The catalog cached at #{catalog_path} has Code Manager off, so the PE Master node group's " \
                                         "configuration data for #{code_manager} had no effect on primary.example.com. It is listed as not " \
                                         'carried across, not checked against the catalog: set it on the new primary only if you want it, ' \
                                         'since the migration turns Code Manager on.',
                                       ])
    end

    it 'says nothing about configuration data when the catalog has Code Manager off and the group has none for code_manager' do
      stub_catalog_code_manager_off

      expect(result).not_to have_key('warnings')
    end

    it 'succeeds when the PE Master group and the catalog both have Code Manager on' do
      stub_groups(pe_master(classes: profile('code_manager_auto_configure' => true),
                            config_data: { code_manager => { 'deploy_pool_size' => 4 } }))
      stub_catalog(cm: { 'deploy_pool_size' => 4 })

      expect(result['_sensitive']['catalog_settings']).to eq("#{code_manager}::deploy_pool_size" => 4)
    end

    it 'still compares the configuration data for code_management when the catalog has Code Manager off' do
      stub_groups(pe_master(config_data: {
                              code_manager => { 'deploy_pool_size' => 4 },
                              code_management => { 'git_proxy' => 'http://gitproxy.example.com:3128' },
                            }))
      stub_catalog_code_manager_off

      msg = expect_error(["values for: #{code_management}::git_proxy. Run Puppet on primary.example.com"], 'peadm/catalog-out-of-date')
      expect(msg).not_to include("#{code_manager}::")
    end

    # Code Manager was turned on in the group after the catalog was compiled:
    # the next Puppet run adds code_manager, with settings the catalog lacks.
    it 'fails when the PE Master group turns Code Manager on and the catalog has it off' do
      stub_groups(pe_master(classes: profile('code_manager_auto_configure' => true),
                            config_data: { code_manager => { 'deploy_pool_size' => 4 } }))
      stub_catalog_code_manager_off

      expect_error(["have other values for: #{profile_name}::code_manager_auto_configure. Run Puppet on primary.example.com"],
                   'peadm/catalog-out-of-date')
    end

    it "fails when the PE Master group's configuration data turns Code Manager off and the catalog has it on" do
      stub_groups(pe_master(config_data: { profile_name => { 'code_manager_auto_configure' => false } }))
      stub_catalog(profile: { 'code_manager_auto_configure' => true })

      expect_error(["have other values for: #{profile_name}::code_manager_auto_configure."], 'peadm/catalog-out-of-date')
    end

    # Only a catalog that has Code Manager off explains a missing code_manager.
    it 'compares the configuration data for code_manager when the catalog lacks the class but does not have Code Manager off' do
      stub_groups(pe_master(config_data: { code_manager => { 'deploy_pool_size' => 4 } }))
      stub_catalog(code_manager_class: false, profile: { 'code_manager_auto_configure' => true })

      expect_error(["have other values for: #{code_manager}::deploy_pool_size."], 'peadm/catalog-out-of-date')
    end

    it 'compares the configuration data for code_manager when the catalog does not say whether Code Manager is on' do
      stub_groups(pe_master(config_data: { code_manager => { 'deploy_pool_size' => 4 } }))
      stub_catalog(code_manager_class: false, profile: {})

      expect_error(["have other values for: #{code_manager}::deploy_pool_size."], 'peadm/catalog-out-of-date')
    end

    it "leaves out empty settings and settings that equal PE's default, and carries ones that differ" do
      stub_catalog(
        cm: { 'sources' => {}, 'invalid_branches' => '', 'post_environment_hooks' => [], 'timeouts_sync' => 300,
              'purge_allowlist' => ['.resource_types', '.git'], 'full_deploy' => true },
        cmg: { 'git_repositories' => [], 'r10k_config_mode' => '0600' },
      )

      expect(result['_sensitive']['catalog_settings']).to eq(
        "#{code_manager}::purge_allowlist" => ['.resource_types', '.git'],
        "#{code_manager}::full_deploy" => true,
        "#{code_management}::r10k_config_mode" => '0600',
      )
    end

    it 'leaves out settings that are host-specific or that PE sets itself' do
      stub_catalog(cm: { 'certname' => 'old.example.com', 'datadir' => '/srv/cm/', 'webserver_ssl_port' => 9999 },
                   cmg: { 'replication_mode' => 'source', 'provisioned_replicas' => ['replica.example.com'], 'environmentpath' => '/srv/envs' })

      expect(result['_sensitive']['catalog_settings']).to eq({})
    end

    it 'skips what the PE Master group already carries, which the profile passes down, even with a credential in it' do
      remote = 'https://user:SECRET@git.example.com/control.git'
      stub_groups(pe_master(classes: profile(carried.merge('r10k_remote' => remote))))
      stub_catalog(cmg: {
                     'r10k_remote' => remote, 'git_private_key' => carried['r10k_private_key'],
                     'r10k_known_hosts' => known_hosts, 'git_provider' => 'rugged'
                   })

      expect(result).to eq(
        '_sensitive' => { 'settings' => carried.merge('r10k_remote' => remote), 'catalog_settings' => {}, 'key_files' => {} },
        'not_carried' => [],
        'secrets' => [],
        'secret_entries' => {},
        'known_hosts_file' => { 'entries' => [], 'hashed' => 0 },
        'catalog' => "#{catalog_path}, cached 2026-12-04T05:30:00Z (10 minutes ago), compiled in the environment 'production'",
      )
    end

    it 'carries what the profile passes down as code_management settings when the PE Master group does not set them' do
      stub_catalog(cmg: { 'r10k_remote' => 'git@git.example.com:control.git', 'git_provider' => 'shellgit',
                          'r10k_proxy' => 'http://proxy.example.com:3128' })

      expect(result['_sensitive']['catalog_settings']).to eq(
        "#{code_management}::r10k_remote" => 'git@git.example.com:control.git',
        "#{code_management}::git_provider" => 'shellgit',
        "#{code_management}::r10k_proxy" => 'http://proxy.example.com:3128',
      )
    end

    it 'no longer names settings on the PE Master group that the catalog carries, and keeps the others' do
      stub_groups(pe_master(
        classes: profile('r10k_proxy' => 'http://proxy.example.com:3128', 'code_manager_certname' => 'cm.example.com'),
        config_data: { code_manager => { 'sources' => sources, 'timeouts_sync' => 300, 'certname' => 'cm.example.com' } },
      ))
      stub_catalog(cm: { 'sources' => sources }, cmg: { 'r10k_proxy' => 'http://proxy.example.com:3128' })

      expect(result['not_carried']).to eq([
                                            "#{code_manager}::certname",
                                            "#{profile_name}::code_manager_certname",
                                          ])
    end

    # The group's configuration data outranks Hiera data and pe.conf, so a
    # catalog with another value was compiled before the data changed.
    it "fails when the catalog is older than the PE Master group's configuration data, naming the settings" do
      stub_groups(pe_master(config_data: {
                              code_manager => { 'timeouts_sync' => 900, 'sources' => sources },
                              code_management => { 'git_proxy' => 'http://gitproxy.example.com:3128' },
                            }))
      stub_catalog(cm: { 'timeouts_sync' => 450, 'sources' => sources })

      expect_error(["The catalog cached at #{catalog_path} is older than the PE Master node group's settings, which have other " \
                    "values for: #{code_manager}::timeouts_sync, #{code_management}::git_proxy. Run Puppet on primary.example.com, then try again."],
                   'peadm/catalog-out-of-date')
    end

    it 'does not compare what the profile passes down, which wins over configuration data' do
      stub_groups(pe_master(config_data: { code_management => { 'r10k_remote' => 'git@data.example.com:c.git' } }))
      stub_catalog(cmg: { 'r10k_remote' => 'git@profile.example.com:c.git' })

      expect(result['_sensitive']['catalog_settings']).to eq("#{code_management}::r10k_remote" => 'git@profile.example.com:c.git')
    end

    # Webhooks and a command can hold a credential and may only work on the old
    # primary; a group may not exist on the new one when PE is installed.
    it 'names, and does not carry, post_environment_hooks, r10k_postrun and r10k_config_group, once each' do
      stub_groups(pe_master(classes: profile('r10k_postrun' => ['/usr/local/bin/notify']),
                            config_data: { code_management => { 'r10k_config_group' => 'git-admins' } }))
      stub_catalog(cm: { 'post_environment_hooks' => [{ 'url' => 'https://hooks.example.com/SECRET' }] },
                   cmg: { 'r10k_postrun' => ['/usr/local/bin/notify'], 'r10k_config_group' => 'git-admins' })

      output, = run_task

      parsed = JSON.parse(output.first)
      expect(parsed['_sensitive']['catalog_settings']).to eq({})
      # The PE Master group's r10k_postrun is named once, by the catalog's name.
      expect(parsed['not_carried']).to eq([
                                            "#{code_management}::r10k_config_group",
                                            "#{code_manager}::post_environment_hooks",
                                            "#{code_management}::r10k_postrun",
                                          ])
      expect(output.first).not_to include('SECRET')
    end

    it 'names the private key and OAuth token files of every setting it carries, only where Code Manager reads them' do
      stub_catalog(
        cm: {
          'private_key' => '/keys/deprecated.rsa',
          'git_settings' => { 'private-key' => '/keys/git_settings.rsa', 'oauth_token' => '/tokens/settings',
                              'repositories' => [{ 'remote' => 'r1', 'private-key' => '/keys/r1.rsa' }] },
          # A source named like a file key is a name, not a file.
          'sources' => { 'private_key' => { 'remote' => 'git@a.example.com:a.git' } },
        },
        cmg: {
          'git_private_key' => '/keys/global.rsa',
          'git_oauth_token' => '/tokens/global',
          'git_repositories' => [
            { 'remote' => 'git@a.example.com:a.git', 'private-key' => '/keys/a.rsa' },
            { 'remote' => 'git@b.example.com:b.git', 'private_key' => '/keys/b.rsa' },
            { 'remote' => 'https://c.example.com/c.git', 'oauth-token' => '/tokens/c' },
            { 'remote' => 'https://d.example.com/d.git', 'github-app-key' => '/keys/app.pem', 'github-app-id' => '123' },
            { 'remote' => 'https://e.example.com/e.git' },
          ],
        },
      )

      expect(result['_sensitive']['key_files']).to eq(
        "#{code_manager}::private_key" => ['/keys/deprecated.rsa'],
        "#{code_manager}::git_settings" => ['/keys/git_settings.rsa', '/tokens/settings', '/keys/r1.rsa'],
        "#{code_management}::git_private_key" => ['/keys/global.rsa'],
        "#{code_management}::git_oauth_token" => ['/tokens/global'],
        "#{code_management}::git_repositories" => ['/keys/a.rsa', '/keys/b.rsa', '/tokens/c', '/keys/app.pem'],
      )
      expect(result['secrets']).to eq([])
      expect(result['_sensitive']['catalog_settings'].keys).to include("#{code_management}::git_oauth_token", "#{code_management}::git_repositories")
    end

    it 'checks private keys and OAuth token files as their kind' do
      stub_catalog(cmg: { 'git_private_key' => '/keys/global.rsa', 'git_oauth_token' => '/tokens/global' })
      expect(task).to receive(:check_file).with('/keys/global.rsa', :key).and_return(note: nil)
      expect(task).to receive(:check_file).with('/tokens/global', :token).and_return(note: nil)

      result
    end

    describe 'settings that hold a secret' do
      it 'names them, never carries them, and never prints their values' do
        stub_catalog(
          cm: {
            'git_settings' => { 'password' => 'SECRET-1' },
            'forge_settings' => { 'authorization-token' => 'SECRET-2' },
          },
          cmg: {
            'forge_authorization_token' => 'SECRET-4',
            'git_repositories' => [{ 'remote' => 'https://a.example.com/a.git', 'authorization_token' => 'SECRET-5' }],
          },
          sensitive: { cm: ['forge_settings'], cmg: ['forge_authorization_token'] },
        )

        output, = run_task

        parsed = JSON.parse(output.first)
        # Sorted: code_management comes before code_manager.
        expect(parsed['secrets']).to eq([
                                          "#{code_management}::forge_authorization_token",
                                          "#{code_management}::git_repositories",
                                          "#{code_manager}::forge_settings",
                                          "#{code_manager}::git_settings",
                                        ])
        expect(parsed['_sensitive']['catalog_settings']).to eq({})
        expect(output.first).not_to include('SECRET')
      end

      # code_management passes its own Forge token to code_manager.
      it "names code_manager's Forge token only when code_management's is not set" do
        stub_catalog(cm: { 'forge_authorization_token' => 'SECRET' }, sensitive: { cm: ['forge_authorization_token'] })

        expect(result['secrets']).to eq(["#{code_manager}::forge_authorization_token"])
      end

      it "names only code_management's Forge token when both are set" do
        stub_catalog(cm: { 'forge_authorization_token' => 'SECRET' }, cmg: { 'forge_authorization_token' => 'SECRET' },
                     sensitive: { cm: ['forge_authorization_token'], cmg: ['forge_authorization_token'] })

        expect(result['secrets']).to eq(["#{code_management}::forge_authorization_token"])
      end

      {
        'a password in a git_repositories entry' => ['git_repositories', [{ 'remote' => 'https://a.example.com/a.git', 'password' => 'SECRET' }]],
        'a passphrase in a git_repositories entry' => ['git_repositories', [{ 'remote' => 'git@a.example.com:a.git', 'Passphrase' => 'SECRET' }]],
        'an authorization-token in a git_repositories entry' => ['git_repositories', [{ 'remote' => 'git@a.example.com:a.git', 'authorization-token' => 'SECRET' }]],
        'a GitLab token as the user name of a source remote' => ['sources', { 'control' => { 'remote' => 'https://glpat-SECRET12345678ab@gitlab.example.com/c.git' } }],
        'a password in a repository of the deprecated git_settings' => [
          'git_settings', { 'repositories' => [{ 'remote' => 'https://a.example.com/a.git', 'password' => 'SECRET' }] }
        ],
        'a password in a git_repositories remote' => ['git_repositories', [{ 'remote' => 'https://user:SECRET@a.example.com/a.git' }]],
        'a password in an ssh remote' => ['git_repositories', [{ 'remote' => 'ssh://git:SECRET@git.example.com/a.git' }]],
        'a token as the user name of an https source remote' => ['sources', { 'control' => { 'remote' => 'https://ghp_SECRET@git.example.com/c.git' } }],
        'a long token as the user name of an http proxy' => ['r10k_proxy', "http://#{'SECRET' * 8}@proxy.example.com:3128"],
        'a proxy with a password' => ['r10k_proxy', 'http://user:SECRET@proxy.example.com:3128'],
        'a proxy with a password and no scheme' => ['git_proxy', 'svc:SECRET@proxy.example.com:3128'],
        'a password that a URL may not hold' => ['git_proxy', 'http://svc:SE^CR{E}T@proxy.example.com:3128'],
        'a password with an @ in it' => ['sources', { 'control' => { 'remote' => 'https://oauth2:SEC@RET@gitlab.example.com/c.git' } }],
        'a password with a / in it' => ['git_proxy', 'https://u:SE/CRET@proxy.example.com:3128'],
        'a password with a # in it' => ['git_proxy', 'https://u:SE#CRET@proxy.example.com:3128'],
        'a password with a ? in it' => ['git_proxy', 'https://u:SE?CRET@proxy.example.com:3128'],
        'a password with a space in it' => ['git_proxy', 'https://u:SE CRET@proxy.example.com:3128'],
        'a Forge URL with a password' => ['forge_baseurl', 'https://svc:SECRET@artifactory.example.com/forge'],
        'a Sensitive value inside a hash' => ['sources', { 'control' => { 'remote' => { '__ptype' => 'Sensitive', '__pvalue' => 'SECRET' } } }],
      }.each do |what, (name, value)|
        it "finds #{what}" do
          klass = ['sources', 'git_settings'].include?(name) ? code_manager : code_management
          stub_catalog((klass == code_manager) ? :cm : :cmg => { name => value })

          output, = run_task

          parsed = JSON.parse(output.first)
          expect(parsed['secrets']).to eq(["#{klass}::#{name}"])
          expect(parsed['_sensitive']['catalog_settings']).to eq({})
          expect(output.first).not_to include('SECRET')
        end
      end

      it 'finds a setting that the catalog marks Sensitive' do
        stub_catalog(cm: { 'sources' => sources }, sensitive: { cm: ['sources'] })

        expect(result['secrets']).to eq(["#{code_manager}::sources"])
      end

      it 'carries sources and entries whose names only look like secrets, and remotes with no credential' do
        named = {
          'hiera_secrets' => { 'remote' => 'git@git.example.com:secrets.git', 'prefix' => true },
          'password' => { 'remote' => 'ssh://git@git.example.com/password.git' },
          'token' => { 'remote' => 'https://git.example.com/token.git' },
          'bitbucket' => { 'remote' => 'https://myuser@bitbucket.org/team/control.git' },
        }
        repositories = [{ 'remote' => 'git@a.example.com:a.git', 'token_file_hint' => 'x', 'old_password_hint' => 'y' }]
        stub_catalog(cm: { 'sources' => named }, cmg: { 'git_repositories' => repositories })

        expect(result['secrets']).to eq([])
        expect(result['_sensitive']['catalog_settings']).to eq("#{code_manager}::sources" => named, "#{code_management}::git_repositories" => repositories)
      end

      it 'still names the files of a setting left out whole, so that they are copied' do
        repositories = [
          { 'remote' => 'https://a.example.com/a.git', 'password' => 'SECRET' },
          { 'remote' => 'git@b.example.com:b.git', 'private-key' => '/keys/b.rsa', 'passphrase' => 'SECRET' },
        ]
        stub_catalog(cmg: { 'git_repositories' => repositories })

        output = result
        expect(output['secrets']).to eq(["#{code_management}::git_repositories"])
        expect(output['_sensitive']['key_files']).to eq("#{code_management}::git_repositories" => ['/keys/b.rsa'])
      end

      it "names a secret in the PE Master group's configuration data once, as a secret" do
        stub_groups(pe_master(config_data: { code_management => { 'forge_authorization_token' => 'SECRET' } }))
        stub_catalog(cmg: { 'forge_authorization_token' => 'SECRET' }, sensitive: { cmg: ['forge_authorization_token'] })

        expect(result['not_carried']).to eq([])
        expect(result['secrets']).to eq(["#{code_management}::forge_authorization_token"])
      end
    end

    # A secret in one entry leaves out that entry only.
    describe 'a secret in one entry of sources or git_repositories' do
      it 'carries the sources that hold no secret, and names the others' do
        stub_catalog(cm: { 'sources' => sources.merge('private' => { 'remote' => 'https://ghp_SECRET@git.example.com/private.git' }) })

        output, = run_task

        parsed = JSON.parse(output.first)
        expect(parsed['_sensitive']['catalog_settings']).to eq("#{code_manager}::sources" => sources)
        expect(parsed['secret_entries']).to eq("#{code_manager}::sources" => ['private'])
        expect(parsed['secrets']).to eq([])
        expect(parsed['not_carried']).to eq([])
        expect(output.first).not_to include('SECRET')
      end

      it 'carries the git_repositories entries that hold no secret, names the others by position, and still names their files' do
        repositories = [
          { 'remote' => 'git@a.example.com:a.git', 'private-key' => '/keys/a.rsa' },
          { 'remote' => 'https://b.example.com/b.git', 'password' => 'SECRET', 'private-key' => '/keys/b.rsa' },
          { 'remote' => 'git@c.example.com:c.git' },
        ]
        stub_catalog(cmg: { 'git_repositories' => repositories })

        output, = run_task

        parsed = JSON.parse(output.first)
        expect(parsed['_sensitive']['catalog_settings']).to eq("#{code_management}::git_repositories" => [repositories[0], repositories[2]])
        expect(parsed['secret_entries']).to eq("#{code_management}::git_repositories" => ['[1]'])
        expect(parsed['_sensitive']['key_files']).to eq("#{code_management}::git_repositories" => ['/keys/a.rsa', '/keys/b.rsa'])
        expect(output.first).not_to include('SECRET')
      end

      it 'names the whole setting when every entry holds a secret' do
        stub_catalog(cm: { 'sources' => { 'a' => { 'remote' => 'https://ghp_SECRET@x.example.com/a.git' },
                                          'b' => { 'remote' => 'https://u:SECRET@x.example.com/b.git' } } })

        output = result
        expect(output['secrets']).to eq(["#{code_manager}::sources"])
        expect(output['secret_entries']).to eq({})
        expect(output['_sensitive']['catalog_settings']).to eq({})
      end

      it 'keeps the deprecated git_settings whole' do
        git_settings = { 'repositories' => [{ 'remote' => 'git@a.example.com:a.git' }, { 'remote' => 'https://b.example.com/b.git', 'password' => 'SECRET' }] }
        stub_catalog(cm: { 'git_settings' => git_settings })

        output = result
        expect(output['secrets']).to eq(["#{code_manager}::git_settings"])
        expect(output['secret_entries']).to eq({})
      end

      # Only a plain name (letters, digits, _, . and -, up to 29) is printed.
      it 'gives a source by its position when its name is not a plain name' do
        secret = { 'remote' => 'https://ghp_SECRET@git.example.com/p.git' }
        stub_catalog(cm: { 'sources' => sources.merge("pri\e[2Jvate" => secret, '[0]' => secret, 'a, b' => secret, 'team-a_1.x' => secret) })

        expect(result['secret_entries']).to eq("#{code_manager}::sources" => ['[2]', '[3]', '[4]', 'team-a_1.x'])
      end

      it 'gives a source by its position when its name is a short URL with a credential' do
        stub_catalog(cm: { 'sources' => sources.merge('https://u:SECRET@g.example/r' => { 'remote' => 'git@g.example:r.git' }) })

        output, = run_task

        expect(JSON.parse(output.first)['secret_entries']).to eq("#{code_manager}::sources" => ['[2]'])
        expect(output.first).not_to include('SECRET')
      end

      # A name is printed, so one that could be a credential, or is empty, is
      # given by its position instead, counting from 0.
      it 'gives a source by its position when its name looks like a credential or is empty' do
        stub_catalog(cm: { 'sources' => sources.merge(
          'https://x-access-token:SECRET@github.com/o/r.git' => { 'remote' => 'https://x-access-token:SECRET@github.com/o/r.git' },
          '' => { 'remote' => 'https://ghp_SECRET@git.example.com/e.git' },
        ) })

        output, = run_task

        expect(JSON.parse(output.first)['secret_entries']).to eq("#{code_manager}::sources" => ['[2]', '[3]'])
        expect(output.first).not_to include('SECRET')
      end

      it 'leaves out a source whose name holds a credential, naming it by its position' do
        stub_catalog(cm: { 'sources' => sources.merge('https://x-access-token:SECRET@github.com/o/r.git' => { 'remote' => 'git@github.com:o/r.git' }) })

        output, = run_task

        parsed = JSON.parse(output.first)
        expect(parsed['_sensitive']['catalog_settings']).to eq("#{code_manager}::sources" => sources)
        expect(parsed['secret_entries']).to eq("#{code_manager}::sources" => ['[2]'])
        expect(output.first).not_to include('SECRET')
      end

      it 'gives a source by its position when its name looks like a token' do
        stub_catalog(cm: { 'sources' => sources.merge('ghp_SECRET0123456789' => { 'remote' => 'https://ghp_SECRET@git.example.com/p.git' }) })

        expect(result['secret_entries']).to eq("#{code_manager}::sources" => ['[2]'])
      end

      it 'leaves out the whole setting when the catalog marks it Sensitive, even if only some entries hold a secret' do
        stub_catalog(cm: { 'sources' => sources.merge('private' => { 'remote' => 'https://ghp_SECRET@git.example.com/p.git' }) },
                     sensitive: { cm: ['sources'] })

        output = result
        expect(output['secrets']).to eq(["#{code_manager}::sources"])
        expect(output['secret_entries']).to eq({})
        expect(output['_sensitive']['catalog_settings']).to eq({})
      end

      it 'leaves out the whole setting when its value is a Sensitive one' do
        stub_catalog(cm: { 'sources' => { '__ptype' => 'Sensitive', '__pvalue' => 'SECRET' } })

        output = result
        expect(output['secrets']).to eq(["#{code_manager}::sources"])
        expect(output['_sensitive']['catalog_settings']).to eq({})
      end
    end

    # The migration backup leaves out Puppet Server's configuration, so this
    # file, which r10k reads host keys from, is not carried. PE writes
    # r10k_known_hosts into it; peadm::migrate warns about the other entries.
    describe 'the SSH host keys file' do
      it "lists each entry's host names and key type, never its key, and counts hashed entries" do
        allow(task).to receive(:read_known_hosts).and_return(<<~HOSTS)
          # A comment

          github.com,140.82.112.3 ssh-ed25519 AAAAC3NzaKEY1
          @cert-authority *.example.com ssh-rsa AAAAB3NzaKEY2
          @revoked old.example.com ssh-rsa AAAAB3NzaKEY3
          |1|c2FsdA==|aGFzaA== ssh-rsa AAAAB3NzaKEY4
          [git.example.com]:2222 ecdsa-sha2-nistp256 AAAAE2VjZKEY5
          incomplete.example.com ssh-rsa
        HOSTS
        stub_catalog

        output, = run_task

        expect(JSON.parse(output.first)['known_hosts_file']).to eq(
          'entries' => [
            { 'hosts' => ['github.com', '140.82.112.3'], 'type' => 'ssh-ed25519' },
            { 'hosts' => ['*.example.com'], 'type' => '@cert-authority ssh-rsa' },
            { 'hosts' => ['[git.example.com]:2222'], 'type' => 'ecdsa-sha2-nistp256' },
          ],
          'hashed' => 1,
        )
        expect(output.first).not_to include('KEY')
      end

      it 'shows host names and key types as text only, whatever the bytes' do
        allow(task).to receive(:read_known_hosts).and_return("caf\xE9.example.com,git\e[2J.example.com ssh\e[2J-rsa AAAAB3Nza\n".b)
        stub_catalog

        expect(result['known_hosts_file']['entries']).to eq([{ 'hosts' => ['caf?.example.com', 'git [2J.example.com'], 'type' => 'ssh [2J-rsa' }])
      end

      it 'leaves out empty host names, and entries with none' do
        allow(task).to receive(:read_known_hosts).and_return(",github.com,,140.82.112.3 ssh-rsa AAAAB3Nza\n, ssh-rsa AAAAB3Nza\n")
        stub_catalog

        expect(result['known_hosts_file']['entries']).to eq([{ 'hosts' => ['github.com', '140.82.112.3'], 'type' => 'ssh-rsa' }])
      end

      describe 'reading it' do
        let(:dir) { Dir.mktmpdir('pe49231-known-hosts') }
        let(:path) { File.join(dir, 'known_hosts') }

        before(:each) do
          allow(task).to receive(:read_known_hosts).and_call_original
          stub_const("#{described_class}::KNOWN_HOSTS_FILE", path)
        end
        after(:each) { FileUtils.rm_rf(dir) }

        it 'reads the file' do
          File.write(path, "github.com ssh-ed25519 AAAAC3Nza\n")

          expect(task.send(:read_known_hosts)).to eq("github.com ssh-ed25519 AAAAC3Nza\n")
        end

        it 'reads nothing, and says nothing, when there is no file' do
          expect(task.send(:read_known_hosts)).to be_nil
          expect(task.send(:warnings)).to eq([])
        end

        it 'reads nothing, and says so, when the file is too large to check' do
          stub_const("#{described_class}::MAX_SCAN_SIZE", 10)
          File.write(path, "github.com ssh-ed25519 AAAAC3Nza\n")

          expect(task.send(:read_known_hosts)).to be_nil
          expect(task.send(:warnings)).to eq(["#{path} on primary.example.com is larger than 10 bytes, so its SSH host keys were not checked. " \
                                              'Check it yourself: the migration does not carry it.'])
        end

        it 'reads an empty file' do
          File.write(path, '')

          expect(task.send(:read_known_hosts)).to eq('')
        end

        it 'reads nothing, and says so, when it is not a regular file' do
          Dir.mkdir(path)

          expect(task.send(:read_known_hosts)).to be_nil
          expect(task.send(:warnings)).to eq(["#{path} on primary.example.com is not a regular file, so its SSH host keys were not checked. " \
                                              'Check it yourself: the migration does not carry it.'])
        end

        # The file is in pe-puppet's home directory; it is read as root.
        it 'does not follow a symbolic link, and says why' do
          File.write(File.join(dir, 'root-only'), "secret-host ssh-rsa AAAAB3Nza\n")
          File.symlink(File.join(dir, 'root-only'), path)

          expect(task.send(:read_known_hosts)).to be_nil
          expect(task.send(:warnings)).to eq(["#{path} on primary.example.com is a symbolic link, which is not followed, so its SSH host keys " \
                                              'were not checked. Check it yourself: the migration does not carry it.'])
        end

        it 'does not wait on a FIFO' do
          File.mkfifo(path)

          expect(Timeout.timeout(5) { task.send(:read_known_hosts) }).to be_nil
          expect(task.send(:warnings)).to eq(["#{path} on primary.example.com is not a regular file, so its SSH host keys were not checked. " \
                                              'Check it yourself: the migration does not carry it.'])
        end

        it 'measures the size limit in bytes as read, not as text' do
          stub_const("#{described_class}::MAX_SCAN_SIZE", 10)
          # 11 bytes read; as text, the broken characters would be 10.
          File.binwrite(path, "a ssh-rs\xE3\x81\xE3\x81\n".b)

          expect(task.send(:read_known_hosts)).to be_nil
          expect(task.send(:warnings)).to eq(["#{path} on primary.example.com is larger than 10 bytes, so its SSH host keys were not checked. " \
                                              'Check it yourself: the migration does not carry it.'])
        end
      end
    end

    # The migration backup leaves out Puppet Server's configuration, so a
    # conf.d file that sets Code Manager settings outside PE's own is lost.
    describe "Code Manager settings in Puppet Server's conf.d" do
      let(:confd) { '/etc/puppetlabs/puppetserver/conf.d' }

      it "names, by path only, the files other than PE's own that set Code Manager settings" do
        allow(task).to receive(:confd_files).and_return(
          "#{confd}/web-routes.conf" => %(web-router-service: {\n    "puppetlabs.code-manager.services/code-manager-service": "/code-manager"\n}\n),
          "#{confd}/webserver.conf" => %(webserver: {\n    code-manager: {\n        ssl-port: 8170\n    }\n}\n),
          "#{confd}/zz-code-manager.conf" => %(code-manager: {\n  sources: { control: { remote: "https://SECRET@git.example.com/c.git" } }\n}\n),
          "#{confd}/zz-extra.conf" => %(# Extra repositories\n"code-manager".sources.extra.remote = "git@git.example.com:extra.git"\n),
          "#{confd}/zz-object.conf" => %(code-manager {\n  private-key: "/etc/keys/x.rsa"\n}\n),
          "#{confd}/zz\eodd.conf" => %(code-manager = { sources: {} }\n),
        )
        stub_catalog

        output, = run_task

        expect(JSON.parse(output.first)['warnings']).to eq([
                                                             "These files in #{confd} on primary.example.com set Code Manager settings outside the " \
                                                             'files PE manages for Code Manager (code-manager.conf and code-manager-database.conf): ' \
                                                             "#{confd}/zz-code-manager.conf, #{confd}/zz-extra.conf, #{confd}/zz-object.conf, #{confd}/zz odd.conf. " \
                                                             'The migration does not carry them, and this check does not print the settings in them: copy them ' \
                                                             'to the new primary, or move their settings into Hiera data or the PE Master node group.',
                                                           ])
        expect(output.first).not_to include('SECRET')
      end

      describe 'reading them' do
        let(:dir) { Dir.mktmpdir('pe49231-confd') }

        before(:each) do
          allow(task).to receive(:confd_files).and_call_original
          stub_const("#{described_class}::PUPPETSERVER_CONFD", dir)
        end
        after(:each) { FileUtils.rm_rf(dir) }

        # PE 2026.0 and later also write code-manager-database.conf, with
        # code-manager.database settings.
        it "reads the .conf files other than PE's own Code Manager files" do
          File.write(File.join(dir, 'code-manager.conf'), 'code-manager: {}')
          File.write(File.join(dir, 'code-manager-database.conf'), "code-manager: {\n    database: {}\n}\n")
          File.write(File.join(dir, 'zz-cm.conf'), 'code-manager.sources = {}')
          File.write(File.join(dir, 'notes.txt'), 'code-manager.sources = {}')

          expect(task.send(:confd_files)).to eq(File.join(dir, 'zz-cm.conf') => 'code-manager.sources = {}')
        end

        it 'reads an empty file, and one that is not UTF-8' do
          File.write(File.join(dir, 'empty.conf'), '')
          File.binwrite(File.join(dir, 'latin1.conf'), "# caf\xE9\ncode-manager.sources = {}\n".b)

          expect(task.send(:confd_files)).to eq(File.join(dir, 'empty.conf') => '', File.join(dir, 'latin1.conf') => "# caf?\ncode-manager.sources = {}\n")
        end

        it 'skips what is not a regular file, and says so' do
          Dir.mkdir(File.join(dir, 'odd.conf'))

          expect(task.send(:confd_files)).to eq({})
          expect(task.send(:warnings)).to eq(["#{File.join(dir, 'odd.conf')} on primary.example.com is not a regular file, so it was not checked for Code Manager " \
                                              'settings. Check it yourself: the migration does not carry it.'])
        end

        it 'does not follow a symbolic link, and says why' do
          File.write(File.join(dir, 'target'), 'code-manager.sources = {}')
          File.symlink(File.join(dir, 'target'), File.join(dir, 'link.conf'))

          expect(task.send(:confd_files)).to eq({})
          expect(task.send(:warnings)).to eq(["#{File.join(dir, 'link.conf')} on primary.example.com is a symbolic link, which is not followed, " \
                                              'so it was not checked for Code Manager settings. Check it yourself: the migration does not carry it.'])
        end

        it 'checks the other files when one cannot be read, and says why' do
          File.write(File.join(dir, 'a.conf'), 'code-manager.sources = {}')
          File.write(File.join(dir, 'b.conf'), 'code-manager.sources = {}')
          allow(File).to receive(:open).and_call_original
          allow(File).to receive(:open).with(File.join(dir, 'a.conf'), anything).and_raise(Errno::EACCES)

          expect(task.send(:confd_files)).to eq(File.join(dir, 'b.conf') => 'code-manager.sources = {}')
          expect(task.send(:warnings)).to eq(["Could not read #{File.join(dir, 'a.conf')} on primary.example.com to check it for Code Manager settings: " \
                                              'Permission denied. Check it yourself: the migration does not carry it.'])
        end

        it 'does not wait on a FIFO' do
          File.mkfifo(File.join(dir, 'pipe.conf'))

          expect(Timeout.timeout(5) { task.send(:confd_files) }).to eq({})
          expect(task.send(:warnings)).to eq(["#{File.join(dir, 'pipe.conf')} on primary.example.com is not a regular file, so it was not checked " \
                                              'for Code Manager settings. Check it yourself: the migration does not carry it.'])
        end

        it 'checks the start of a file that is too large, and says so' do
          stub_const("#{described_class}::MAX_SCAN_SIZE", 10)
          File.write(File.join(dir, 'big.conf'), "# 123456789\ncode-manager.sources = {}\n")

          expect(task.send(:confd_files)).to eq(File.join(dir, 'big.conf') => '# 12345678')
          expect(task.send(:warnings)).to eq(["#{File.join(dir, 'big.conf')} on primary.example.com is larger than 10 bytes; only the start of it " \
                                              'was checked for Code Manager settings.'])
        end
      end
    end

    # These checks only warn, so an unexpected error in one is a note too.
    describe 'a check that only warns' do
      it 'carries on, with a note, when it fails unexpectedly' do
        allow(task).to receive(:read_known_hosts).and_raise(FrozenError, 'SECRET')
        allow(task).to receive(:confd_files).and_raise(RuntimeError, 'SECRET')
        allow(task).to receive(:agent_setting).with(:runinterval).and_raise(NoMethodError, 'SECRET')
        stub_catalog(cm: { 'sources' => sources })

        output, status = run_task

        expect(status).to be_nil
        parsed = JSON.parse(output.first)
        expect(parsed['_sensitive']['catalog_settings']).to eq("#{code_manager}::sources" => sources)
        expect(parsed['known_hosts_file']).to eq('entries' => [], 'hashed' => 0)
        frame = %r{ at [^ ]*get_code_manager_config(_spec)?\.rb:\d+:in [^)]*\)}
        expect(parsed['warnings'].size).to eq(3)
        expect(parsed['warnings'][0]).to match(%r{\ACould not check the catalog's age on primary\.example\.com \(NoMethodError#{frame}\. If you changed })
        expect(parsed['warnings'][1]).to match(%r{\ACould not check the SSH host keys file on primary\.example\.com \(FrozenError#{frame}\. Check })
        expect(parsed['warnings'][2]).to match(%r{\ACould not check Puppet Server's conf\.d for Code Manager settings on primary\.example\.com \(RuntimeError#{frame}\. Check })
        expect(output.first).not_to include('SECRET')
      end
    end

    describe "the catalog's age and environment" do
      it "says when the catalog is older than twice the agent's run interval" do
        allow(task).to receive(:now).and_return(Time.utc(2026, 12, 7, 5, 30, 0))
        stub_catalog

        output = result
        expect(output['catalog']).to eq("#{catalog_path}, cached 2026-12-04T05:30:00Z (3 days ago), compiled in the environment 'production'")
        expect(output['warnings']).to eq([
                                           "The catalog cached at #{catalog_path} is 3 days old, more than twice the agent's run interval (30 minutes) " \
                                           'on primary.example.com, so its agent may be disabled, failing or in noop mode. Code Manager settings changed since ' \
                                           'then are not carried: set them on the new primary after the migration (to have them carried, run ' \
                                           'Puppet on primary.example.com before running peadm::migrate).',
                                         ])
      end

      [[45, false], [60, false], [61, true]].each do |minutes, warned|
        it "#{warned ? 'says' : 'says nothing'} when the catalog is #{minutes} minutes old and the run interval is 30 minutes" do
          allow(task).to receive(:now).and_return(Time.utc(2026, 12, 4, 5, 30, 0) + (minutes * 60))
          stub_catalog

          expect(result.key?('warnings')).to eq(warned)
        end
      end

      # Puppet takes a run interval of 0 as running continuously.
      it 'says nothing about its age when the run interval is 0' do
        allow(task).to receive(:now).and_return(Time.utc(2026, 12, 7, 5, 30, 0))
        allow(task).to receive(:agent_setting).with(:runinterval).and_return(0)
        stub_catalog

        expect(result).not_to have_key('warnings')
      end

      it "says when the catalog was compiled in an environment other than the agent's" do
        allow(task).to receive(:agent_setting).with(:environment).and_return('feature_cm')
        stub_catalog

        expect(result['warnings']).to eq([
                                           "The catalog cached at #{catalog_path} was compiled in the environment 'production', but the agent " \
                                           "on primary.example.com is set to 'feature_cm' (expected where the classifier sets its environment). " \
                                           "Code Manager settings in Hiera data in 'feature_cm' only are not carried: set them on the new primary " \
                                           'after the migration (to have them carried, run Puppet on primary.example.com in that environment before ' \
                                           'running peadm::migrate).',
                                         ])
      end

      it "says nothing about the environment when the agent's setting could not be read" do
        allow(task).to receive(:agent_setting).with(:environment).and_return(nil)
        stub_catalog

        expect(result).not_to have_key('warnings')
      end

      describe "reading the agent's settings" do
        let(:settings) { instance_double(Puppet::Settings) }
        let(:values) { instance_double(Puppet::Settings::ChainedValues) }

        before(:each) do
          allow(task).to receive(:agent_setting).and_call_original
          allow(Puppet).to receive(:settings).and_return(settings)
          allow(settings).to receive(:[]).with(:certname).and_return('primary.example.com')
          allow(settings).to receive(:values).with(nil, :agent).and_return(values)
        end

        it "reads them from the agent's section of puppet.conf" do
          allow(values).to receive(:interpolate).with(:runinterval).and_return(7200)

          expect(task.send(:agent_setting, :runinterval)).to eq(7200)
        end

        it 'reads nothing, and says so, when a setting is not valid' do
          allow(values).to receive(:interpolate).with(:runinterval).and_raise(Puppet::Settings::ValidationError, 'not a duration: SECRET')

          expect(task.send(:agent_setting, :runinterval)).to be_nil
          expect(task.send(:warnings)).to eq(["The agent's runinterval setting on primary.example.com is not valid " \
                                              '(Puppet::Settings::ValidationError), so the catalog was not checked against it. If you changed Code ' \
                                              'Manager settings since its last Puppet run, set them on the new primary after the migration.'])
        end
      end

      [[90, '1 minute ago'], [119 * 60, '119 minutes ago'], [3 * 3600, '3 hours ago'], [47 * 3600, '47 hours ago'], [49 * 3600, '2 days ago']].each do |seconds, said|
        it "gives an age of #{seconds} seconds as #{said}" do
          allow(task).to receive(:now).and_return(Time.utc(2026, 12, 4, 5, 30, 0) + seconds)
          allow(task).to receive(:agent_setting).with(:runinterval).and_return(0)
          stub_catalog

          expect(result['catalog']).to include("(#{said})")
        end
      end
    end

    describe 'checking the files' do
      # Without symbolic links in it (on macOS, /var is one), so that only the
      # examples' own links are found.
      let(:dir) { File.realpath(Dir.mktmpdir('pe45912-files')) }
      # Files are written 0600, as keys and tokens are kept.
      let(:key) { write(File.join(dir, 'id.rsa'), "-----BEGIN OPENSSH PRIVATE KEY-----\nSECRET\n-----END OPENSSH PRIVATE KEY-----\n") }

      def write(path, content, mode = 0o600)
        File.write(path, content)
        File.chmod(mode, path)
        path
      end

      # What the task notes about a file that it copies all the same.
      def mode_note(what, path, where, notes)
        "The #{what} #{path} named by #{where} on primary.example.com #{notes}. It is copied all the same, to a regular file with mode 0600 " \
          'at the same path on the new primary, which the migration gives to pe-puppet after the install.'
      end

      def link_problem(target)
        "it is a symbolic link to #{target}: name that file in the setting instead."
      end

      before(:each) do
        allow(task).to receive(:check_file).and_call_original
        # read_as_pe_puppet needs root to become pe-puppet, so it is stubbed to read as this user (see 'read_as_pe_puppet').
        # Binary, as the pipe is read. (File.read is stubbed for the certificate files.)
        allow(task).to receive(:read_as_pe_puppet) { |path, _stat| [File.binread(path), nil] }
      end
      after(:each) { FileUtils.rm_rf(dir) }

      it 'accepts a private key and a token file' do
        token = write(File.join(dir, 'token'), "ghp_SECRET-x.y~z+/\n")
        stub_catalog(cmg: { 'git_private_key' => key, 'git_oauth_token' => token })

        output = result
        expect(output['_sensitive']['key_files']).to eq("#{code_management}::git_private_key" => [key], "#{code_management}::git_oauth_token" => [token])
        expect(output).not_to have_key('warnings')
      end

      it 'accepts a path with an empty segment' do
        key
        stub_catalog(cmg: { 'git_private_key' => "#{dir}//id.rsa" })

        expect(result).not_to have_key('warnings')
      end

      {
        'a directory' => [->(dir) { dir }, 'it is not a regular file.'],
        'a missing file' => [->(dir) { File.join(dir, 'missing.rsa') }, 'No such file or directory.'],
        'a symbolic link to a missing file' => [->(dir) { File.join(dir, 'link.rsa').tap { |path| File.symlink(File.join(dir, 'missing.rsa'), path) } },
                                                'it is a symbolic link to a file that does not exist.'],
        'an empty file, as files in /proc look' => [->(dir) { File.join(dir, 'empty').tap { |path| File.write(path, '', perm: 0o600) } }, 'it is empty.'],
        'a file that is not a private key' => [->(dir) { File.join(dir, 'shadow').tap { |path| File.write(path, "root:SECRET:19000::::::\n", perm: 0o600) } },
                                               'its first line is not a -----BEGIN ... PRIVATE KEY----- line.'],
        'a certificate' => [->(dir) { File.join(dir, 'ca.pem').tap { |path| File.write(path, "-----BEGIN CERTIFICATE-----\nSECRET\n", perm: 0o600) } },
                            'its first line is not a -----BEGIN ... PRIVATE KEY----- line.'],
        'a comment that names a key' => [->(dir) { File.join(dir, 'note').tap { |path| File.write(path, "# not -----BEGIN RSA PRIVATE KEY-----\n", perm: 0o600) } },
                                         'its first line is not a -----BEGIN ... PRIVATE KEY----- line.'],
        'a file that is too big for a key' => [->(dir) { File.join(dir, 'big').tap { |path| File.write(path, "-----BEGIN RSA PRIVATE KEY-----\n#{'A' * 70_000}", perm: 0o600) } },
                                               'it is larger than 65536 bytes.'],
      }.each do |what, (path_for, problem)|
        it "fails, naming the setting and the path but not the contents, for #{what}" do
          key # the first entry names it
          path = path_for.call(dir)
          stub_catalog(cmg: { 'git_repositories' => [{ 'remote' => 'git@a.example.com:a.git', 'private-key' => key }, { 'remote' => 'r', 'private-key' => path }] })

          msg = expect_error(["These files that Code Manager settings name on primary.example.com are not ones to copy: the private key file #{path} " \
                              "named by #{code_management}::git_repositories[1] private-key: #{problem} "], 'peadm/invalid-key-file')
          expect(msg).not_to include('SECRET', "#{dir}/id.rsa:")
          expect(msg).to include('then Puppet must run on primary.example.com')
        end
      end

      # migrate copies the file by its path later, and with Bolt's run-as that
      # copies a link itself.
      it 'fails for a symbolic link, naming the file it links to' do
        link = File.join(dir, 'link.rsa').tap { |path| File.symlink(key, path) }
        stub_catalog(cmg: { 'git_private_key' => link })

        expect_error(["the private key file #{link} named by #{code_management}::git_private_key: #{link_problem(key)}"], 'peadm/invalid-key-file')
      end

      # As before PE-49231, when such a directory was not checked at all.
      it 'accepts a path through a symbolic link to a directory, which pe-puppet reads through too' do
        linked_dir = File.join(dir, 'ssh').tap { |path| File.symlink(dir, path) }
        key
        stub_catalog(cmg: { 'git_private_key' => File.join(linked_dir, 'id.rsa') })

        expect(result).not_to have_key('warnings')
      end

      it 'does not print the file a symbolic link leads to when its path has a control character' do
        odd = File.join(dir, "odd\eSECRET").tap { |path| Dir.mkdir(path) }
        write(File.join(odd, 'id.rsa'), "-----BEGIN OPENSSH PRIVATE KEY-----\n")
        link = File.join(dir, 'link.rsa').tap { |path| File.symlink(File.join(odd, 'id.rsa'), path) }
        stub_catalog(cmg: { 'git_private_key' => link })

        msg = expect_error(["named by #{code_management}::git_private_key: #{link_problem('a file whose path is not printed')}"], 'peadm/invalid-key-file')
        expect(msg).not_to include('SECRET')
      end

      it 'does not print the file a symbolic link links to when its path is not valid text' do
        link = File.join(dir, 'link.rsa').tap { |path| File.symlink(key, path) }
        allow(File).to receive(:realpath).with(link).and_return("/keys/\xFFSECRET".dup.force_encoding(Encoding::UTF_8))
        stub_catalog(cmg: { 'git_private_key' => link })

        msg = expect_error(["named by #{code_management}::git_private_key: #{link_problem('a file whose path is not printed')}"], 'peadm/invalid-key-file')
        expect(msg).not_to include('SECRET')
      end

      # Such as an SSH host key named by mistake.
      it 'fails for a file that pe-puppet cannot read' do
        allow(task).to receive(:read_as_pe_puppet).with(key, anything).and_return([nil, 'pe-puppet, which Code Manager runs as, cannot read it'])
        stub_catalog(cmg: { 'git_private_key' => key })

        expect_error(["the private key file #{key} named by #{code_management}::git_private_key: pe-puppet, which Code Manager runs as, cannot read it."],
                     'peadm/invalid-key-file')
      end

      it 'says that a file that could not be checked may be fine' do
        allow(task).to receive(:read_as_pe_puppet).with(key, anything)
                                                  .and_return([nil, 'could not check that pe-puppet, which Code Manager runs as, can read it (Errno::EAGAIN)'])
        stub_catalog(cmg: { 'git_private_key' => key })

        msg = expect_error(["#{code_management}::git_private_key: could not check that pe-puppet, which Code Manager runs as, can read it (Errno::EAGAIN)."],
                           'peadm/invalid-key-file')
        expect(msg).to end_with('A file that could not be checked may be fine: fix the cause, then try again.')
      end

      it 'reads the file as pe-puppet, with what lstat gave for it' do
        stub_catalog(cmg: { 'git_private_key' => key })
        expect(task).to receive(:read_as_pe_puppet).with(key, having_attributes(ino: File.lstat(key).ino)).and_return([File.binread(key), nil])

        result
      end

      {
        0o646 => 'can be read and written by any user',
        0o644 => 'can be read by any user',
        0o602 => 'can be written by any user',
      }.each do |mode, note|
        it "copies a private key with mode #{'%04o' % mode}, and says it #{note}" do
          File.chmod(mode, key)
          stub_catalog(cmg: { 'git_private_key' => key })

          output = result
          expect(output['_sensitive']['key_files']).to eq("#{code_management}::git_private_key" => [key])
          expect(output['warnings']).to eq([mode_note('private key file', key, "#{code_management}::git_private_key", note)])
        end
      end

      it 'accepts a key of the largest size, and no larger' do
        largest = write(File.join(dir, 'largest.rsa'), "-----BEGIN RSA PRIVATE KEY-----\n".ljust(65_536, 'A'))
        larger = write(File.join(dir, 'larger.rsa'), "-----BEGIN RSA PRIVATE KEY-----\n".ljust(65_537, 'A'))
        stub_catalog(cmg: { 'git_repositories' => [{ 'remote' => 'r', 'private-key' => largest }, { 'remote' => 's', 'private-key' => larger }] })

        msg = expect_error(["the private key file #{larger} named by #{code_management}::git_repositories[1] private-key: it is larger than 65536 bytes."],
                           'peadm/invalid-key-file')
        expect(msg).not_to include(largest)
      end

      # An OAuth token file never needs to be, and a one-line system file such
      # as /etc/hostname or /etc/machine-id looks like one.
      it 'fails for a token file that any user can read, such as /etc/hostname named by mistake' do
        token = write(File.join(dir, 'hostname'), "old-primary.example.com\n", 0o644)
        stub_catalog(cmg: { 'git_oauth_token' => token })

        expect_error(["the OAuth token file #{token} named by #{code_management}::git_oauth_token: any user can read it."], 'peadm/invalid-key-file')
      end

      it 'copies a token file that any user can write but not read, and says so' do
        token = write(File.join(dir, 'token'), "ghp_SECRET\n", 0o602)
        stub_catalog(cmg: { 'git_oauth_token' => token })

        expect(result['warnings']).to eq([mode_note('OAuth token file', token, "#{code_management}::git_oauth_token", 'can be written by any user')])
      end

      it 'says so once for a file that several settings name' do
        File.chmod(0o644, key)
        stub_groups(pe_master(classes: profile('r10k_private_key' => key)))
        stub_catalog(cmg: { 'git_repositories' => [{ 'remote' => 'r', 'private-key' => key }] })

        expect(result['warnings']).to eq([mode_note('private key file', key, "#{code_management}::git_repositories[0] private-key",
                                                    'can be read by any user')])
      end

      it 'lists a file that is not one to copy for each setting that names it' do
        not_a_key = write(File.join(dir, 'not-a-key'), "SECRET\n")
        stub_catalog(cmg: { 'git_private_key' => not_a_key, 'git_repositories' => [{ 'remote' => 'r', 'private-key' => not_a_key }] })

        expect_error(["named by #{code_management}::git_repositories[0] private-key: its first line is not a -----BEGIN ... PRIVATE KEY----- line; " \
                      "the private key file #{not_a_key} named by #{code_management}::git_private_key: its first line is not"], 'peadm/invalid-key-file')
      end

      {
        'a key' => "-----BEGIN OPENSSH PRIVATE KEY-----\nSECRET\n-----END OPENSSH PRIVATE KEY-----\n",
        'text with spaces' => "root:x:0:0:root SECRET:/root:/bin/bash\n",
        'several lines' => "SECRET\nSECRET\n",
        'nothing but a newline' => "\n",
        'characters a token does not have' => "SECRET;rm -rf\n",
        'a byte that is not text' => "ghp_SECRET\xFF\n".b,
        'a byte order mark' => "\xEF\xBB\xBFghp_SECRET\n".b,
      }.each do |what, content|
        it "fails for an OAuth token file that holds #{what}, without its content" do
          token = File.join(dir, 'token').tap { |path| File.write(path, content, perm: 0o600) }
          stub_catalog(cmg: { 'git_repositories' => [{ 'remote' => 'https://a.example.com/a.git', 'oauth-token' => token }] })

          msg = expect_error(["the OAuth token file #{token} named by #{code_management}::git_repositories[0] oauth-token: " \
                              'it does not hold one token (one line of text with no spaces).'], 'peadm/invalid-key-file')
          expect(msg).not_to include('SECRET')
        end
      end

      it 'lists every file that is not one to copy, in one error' do
        directory = File.join(dir, 'sub').tap { |path| Dir.mkdir(path) }
        stub_catalog(cmg: { 'git_private_key' => directory,
                            'git_repositories' => [{ 'remote' => 'r', 'private-key' => File.join(dir, 'missing.rsa') }, { 'remote' => 's', 'private-key' => 'SECRET' }] })

        expect_error(["are not ones to copy: the private key file #{dir}/missing.rsa named by #{code_management}::git_repositories[0] private-key: " \
                      "No such file or directory; the private key file named by #{code_management}::git_repositories[1] private-key, which is not an " \
                      "absolute path with no '..' segment or control character, that does not end in '/' (its value is not printed); the private key file #{directory} named by " \
                      "#{code_management}::git_private_key: it is not a regular file."], 'peadm/invalid-key-file')
      end

      # A key pasted into the setting by mistake must not be printed.
      {
        'a key pasted into the setting' => "-----BEGIN EC PRIVATE KEY-----\nMHcCAQEEIMEjSECRET\n-----END EC PRIVATE KEY-----\n",
        'a relative path' => 'SECRET.rsa',
        "a path with a '..' segment" => '/etc/puppetlabs/../SECRET.rsa',
        'a path with control characters' => "/etc/puppetlabs/\e[31mSECRET\nx.rsa",
        'a value that is not text' => { 'x' => 'SECRET' },
      }.each do |what, value|
        it "fails, naming the setting but not printing the value, for #{what}" do
          stub_catalog(cmg: { 'git_repositories' => [{ 'remote' => 'r', 'private-key' => value }] })

          msg = expect_error(["the private key file named by #{code_management}::git_repositories[0] private-key, which is not an absolute path " \
                              "with no '..' segment or control character, that does not end in '/' (its value is not printed)."], 'peadm/invalid-key-file')
          expect(msg).not_to include('SECRET')
        end
      end

      it "checks the PE Master group's deploy key too, by the profile's name" do
        not_a_key = File.join(dir, 'not-a-key').tap { |path| File.write(path, "SECRET\n", perm: 0o600) }
        stub_groups(pe_master(classes: profile('r10k_private_key' => not_a_key)))
        stub_catalog

        expect_error(["the private key file #{not_a_key} named by #{profile_name}::r10k_private_key in the PE Master node group 'PE Master' (no id): " \
                      'its first line is not'], 'peadm/invalid-key-file')
      end
    end

    # The child really forks here, but read_in_child is stubbed: 'read_in_child'
    # below tests it in this process, with only becoming pe-puppet (which needs
    # root) stubbed.
    describe 'read_as_pe_puppet' do
      let(:pe_puppet) { Struct.new(:uid, :gid).new(990, 990) }
      let(:stat) { File.lstat(__FILE__) }

      # A broken pipe or child would otherwise hang the suite rather than fail.
      around(:each) { |example| Timeout.timeout(20) { example.run } }

      before(:each) do
        allow(Etc).to receive(:getpwnam).with('pe-puppet').and_return(pe_puppet)
      end

      it 'returns what the child read, as binary' do
        allow(task).to receive(:read_in_child) do |_user, _path, _stat, writer|
          writer.write("ghp_\xFF".b)
          0
        end

        content, problem = task.send(:read_as_pe_puppet, '/k.rsa', stat)
        expect([content, problem]).to eq(["ghp_\xFF".b, nil])
        expect(content.encoding).to eq(Encoding::ASCII_8BIT)
      end

      {
        10 => 'pe-puppet, which Code Manager runs as, cannot read it',
        11 => 'it changed while it was being checked: try again',
        12 => 'could not check that pe-puppet, which Code Manager runs as, can read it: the check could not run as pe-puppet (the task must run as root)',
        13 => 'could not check that pe-puppet, which Code Manager runs as, can read it',
        1 => 'could not check that pe-puppet, which Code Manager runs as, can read it',
      }.each do |status, problem|
        it "says why when the child ends with #{status}" do
          allow(task).to receive(:read_in_child).and_return(status)

          expect(task.send(:read_as_pe_puppet, '/k.rsa', stat)).to eq([nil, problem])
        end
      end

      it 'ends the child with 13 for any exception, without its exit handling' do
        marker = File.join(Dir.mktmpdir('pe45912-exit'), 'at_exit-ran')
        allow(task).to receive(:read_in_child) do
          # In the child: an exit handler that must not run.
          at_exit { File.write(marker, 'ran') }
          raise 'unexpected'
        end

        expect(task.send(:read_as_pe_puppet, '/k.rsa', stat)).to eq([nil, 'could not check that pe-puppet, which Code Manager runs as, can read it'])
        expect(File.exist?(marker)).to be(false)
      ensure
        FileUtils.rm_rf(File.dirname(marker))
      end

      it 'says the file could not be checked when the child is killed' do
        allow(task).to receive(:read_in_child).and_raise(Interrupt)

        expect(task.send(:read_as_pe_puppet, '/k.rsa', stat)).to eq([nil, 'could not check that pe-puppet, which Code Manager runs as, can read it'])
      end

      it 'says so when there is no pe-puppet user' do
        allow(Etc).to receive(:getpwnam).with('pe-puppet').and_raise(ArgumentError, "can't find user for pe-puppet")
        expect(Process).not_to receive(:fork)

        expect(task.send(:read_as_pe_puppet, '/k.rsa', stat)).to eq([nil, 'could not check that pe-puppet, which Code Manager runs as, can read it: ' \
                                                                          'there is no pe-puppet user'])
      end

      it 'says so when the child cannot be started' do
        allow(Process).to receive(:fork).and_raise(Errno::EAGAIN)

        expect(task.send(:read_as_pe_puppet, '/k.rsa', stat)).to eq([nil, 'could not check that pe-puppet, which Code Manager runs as, can read it ' \
                                                                          '(Errno::EAGAIN)'])
      end
    end

    describe 'read_in_child' do
      let(:dir) { File.realpath(Dir.mktmpdir('pe45912-child')) }
      let(:key) { File.join(dir, 'id.rsa').tap { |path| File.write(path, "-----BEGIN OPENSSH PRIVATE KEY-----\n", perm: 0o600) } }
      let(:pe_puppet) { Struct.new(:uid, :gid).new(990, 991) }
      let(:pipe) { IO.pipe }

      def child(path, stat)
        status = task.send(:read_in_child, pe_puppet, path, stat, pipe[1])
        pipe[1].close
        [status, pipe[0].read]
      end

      before(:each) do
        allow(Process).to receive(:initgroups)
        allow(Process::GID).to receive(:change_privilege)
        allow(Process::UID).to receive(:change_privilege)
        allow(Process).to receive(:euid).and_return(990)
      end
      after(:each) do
        pipe.each { |io| io.close unless io.closed? }
        FileUtils.rm_rf(dir)
      end

      it 'becomes pe-puppet, groups first, then reads the file into the pipe' do
        expect(Process).to receive(:initgroups).with('pe-puppet', 991).ordered
        expect(Process::GID).to receive(:change_privilege).with(991).ordered
        expect(Process::UID).to receive(:change_privilege).with(990).ordered

        expect(child(key, File.lstat(key))).to eq([0, "-----BEGIN OPENSSH PRIVATE KEY-----\n"])
      end

      it 'reads nothing when it cannot become pe-puppet' do
        allow(Process::UID).to receive(:change_privilege).and_raise(Errno::EPERM)
        expect(File).not_to receive(:open)

        expect(child(key, File.lstat(key))).to eq([12, ''])
      end

      it 'reads nothing when it is still root, as with a pe-puppet user of uid 0' do
        allow(Process).to receive(:euid).and_return(0)
        expect(File).not_to receive(:open)

        expect(child(key, File.lstat(key))).to eq([12, ''])
      end

      it 'says it was denied when pe-puppet cannot open the file' do
        allow(File).to receive(:open).and_call_original
        allow(File).to receive(:open).with(key, anything).and_raise(Errno::EACCES)

        expect(child(key, File.lstat(key))).to eq([10, ''])
      end

      it 'says the file changed when another file is in its place' do
        other = File.join(dir, 'other.rsa').tap { |path| File.write(path, "-----BEGIN OPENSSH PRIVATE KEY-----\n", perm: 0o600) }

        expect(child(key, File.lstat(other))).to eq([11, ''])
      end

      it 'says the file changed when a symbolic link is in its place, without following it' do
        link = File.join(dir, 'link.rsa').tap { |path| File.symlink(key, path) }

        expect(child(link, File.lstat(key))).to eq([11, ''])
      end

      it 'says the file changed when it has been removed' do
        expect(child(File.join(dir, 'gone.rsa'), File.lstat(key))).to eq([11, ''])
      end

      it 'says the file changed when it is on another device' do
        other_device = instance_double(File::Stat, dev: File.lstat(key).dev + 1, ino: File.lstat(key).ino)

        expect(child(key, other_device)).to eq([11, ''])
      end

      it 'says it was denied when opening the file is not permitted' do
        allow(File).to receive(:open).and_call_original
        allow(File).to receive(:open).with(key, anything).and_raise(Errno::EPERM)

        expect(child(key, File.lstat(key))).to eq([10, ''])
      end

      it 'sends at most the largest size' do
        File.write(key, 'A' * 70_000)

        expect(child(key, File.lstat(key))[1].bytesize).to eq(65_536)
      end
    end

    # A migration that may not need the catalog, such as one
    # with its Code Manager settings in the PE Master group's r10k settings
    # only, is not stopped because the agent's cache was cleared. The task
    # says why; peadm::migrate says what that leaves out.
    describe 'without a cached catalog that it can use' do
      def unavailable_note(why)
        "The catalog that this node's agent cached, #{catalog_path}, #{why}, so the Code Manager settings that it used were not read."
      end

      it "says so, and returns the PE Master group's settings only, when no catalog is cached for this node" do
        stub_groups(pe_master(classes: profile(carried), config_data: { code_manager => { 'deploy_pool_size' => 4 } }))
        allow(File).to receive(:read).with(catalog_path).and_raise(Errno::ENOENT, catalog_path)

        expect(result).to eq(
          '_sensitive' => { 'settings' => carried, 'catalog_settings' => {}, 'key_files' => {} },
          'not_carried' => ["#{code_manager}::deploy_pool_size"],
          'secrets' => [],
          'secret_entries' => {},
          'known_hosts_file' => { 'entries' => [], 'hashed' => 0 },
          'catalog' => nil,
          'warnings' => [unavailable_note('does not exist')],
        )
      end

      # Each stub runs in the example (instance_exec).
      {
        'has no profile class' => [-> { stub_catalog(profile_class: false) }, 'has no puppet_enterprise::profile::master class'],
        'is for another node' => [-> { stub_catalog(name: 'other.example.com') }, 'is not for primary.example.com'],
        'is not JSON' => [-> { allow(File).to receive(:read).with(catalog_path).and_return('{"resources": [git@SECRET') }, 'is not JSON'],
        'is a JSON object without resources' => [-> { allow(File).to receive(:read).with(catalog_path).and_return('{"name": "SECRET"}') },
                                                 'is not a Puppet catalog (it has no list of resources)'],
        'is a JSON list' => [-> { allow(File).to receive(:read).with(catalog_path).and_return('["SECRET"]') },
                             'is not a Puppet catalog (it has no list of resources)'],
        'has resources that are not objects' => [-> { allow(File).to receive(:read).with(catalog_path).and_return('{"name": "primary.example.com", "resources": ["SECRET"]}') },
                                                 'is not a Puppet catalog (it has no list of resources)'],
      }.each do |what, (stub, why)|
        it "says why, without quoting the catalog, when the cached catalog #{what}" do
          instance_exec(&stub)

          output = result
          expect(output['warnings']).to eq([unavailable_note(why)])
          expect(output['catalog']).to be_nil
          expect(output['_sensitive']['catalog_settings']).to eq({})
          expect(output.to_json).not_to include('SECRET')
        end
      end

      it "still checks the PE Master group's deploy key" do
        stub_groups(pe_master(classes: profile(carried)))
        allow(File).to receive(:read).with(catalog_path).and_raise(Errno::ENOENT, catalog_path)
        allow(task).to receive(:check_file).with(carried['r10k_private_key'], :key).and_return(problem: 'its first line is not a -----BEGIN ... PRIVATE KEY----- line')

        expect_error(["the private key file #{carried['r10k_private_key']} named by #{profile_name}::r10k_private_key in the PE Master node group"],
                     'peadm/invalid-key-file')
      end

      it 'still lists the SSH host keys file' do
        allow(File).to receive(:read).with(catalog_path).and_raise(Errno::ENOENT, catalog_path)
        allow(task).to receive(:read_known_hosts).and_return("github.com ssh-ed25519 AAAAC3NzaKEY\n")

        expect(result['known_hosts_file']).to eq('entries' => [{ 'hosts' => ['github.com'], 'type' => 'ssh-ed25519' }], 'hashed' => 0)
      end

      it "still checks Puppet Server's conf.d" do
        allow(File).to receive(:read).with(catalog_path).and_raise(Errno::ENOENT, catalog_path)
        allow(task).to receive(:confd_files).and_return('/etc/puppetlabs/puppetserver/conf.d/zz-code-manager.conf' => "code-manager: {\n")

        expect(result['warnings'].last).to start_with('These files in /etc/puppetlabs/puppetserver/conf.d on primary.example.com set Code Manager settings')
      end
    end

    describe 'errors' do
      # Running Puppet would not replace it.
      it 'fails, naming the error, when the cached catalog cannot be read' do
        allow(File).to receive(:read).with(catalog_path).and_raise(Errno::EACCES, catalog_path)

        expect_error(["Could not read the catalog cached at #{catalog_path}: Permission denied."], 'peadm/catalog-unreadable')
      end

      # Only CatalogUnavailable means no catalog: an unexpected error while
      # reading one is still an error, and its message is never printed.
      it 'reports an unexpected error inside reading the catalog as an error, not as no catalog' do
        stub_catalog
        allow(File).to receive(:mtime).with(catalog_path).and_raise(ArgumentError, 'git@SECRET')

        msg = expect_error(["Unexpected error reading the Code Manager settings from #{catalog_path}: ArgumentError at "], 'peadm/catalog-unreadable')
        expect(msg).not_to include('SECRET')
      end

      # A forced error, so the check does not depend on which Ruby errors quote values.
      it 'reports an unexpected error while reading the catalog as one from the catalog, without its message' do
        stub_catalog
        allow(task).to receive(:from_catalog).and_raise(ArgumentError, 'https://user:SECRET@git.example.com/control.git')

        msg = expect_error(["Unexpected error reading the Code Manager settings from #{catalog_path}: ArgumentError at "], 'peadm/catalog-unreadable')
        expect(msg).not_to include('SECRET')
      end

      it 'reports an unexpected error while checking the files as one from the files' do
        stub_catalog
        allow(task).to receive(:file_refs).and_raise(ArgumentError, 'SECRET')

        msg = expect_error(['Unexpected error reading the Code Manager settings from the files the settings name: ArgumentError at '], 'peadm/invalid-key-file')
        expect(msg).not_to include('SECRET')
      end
    end

    # PE-48752: peadm::add_replica copies the files to a new replica.
    # Each kind of file that a setting can name has a label in the output of
    # files_only, which peadm::util::copy_code_manager_files checks for.
    # JSON can carry a string that is not valid UTF-8 (a lone surrogate escape);
    # it is not a safe path, and checking it must not fail the task.
    it 'does not raise on a path that is not valid UTF-8' do
      expect(described_class.new.send(:safe_path?, "/keys/a\xFF.rsa")).to be(false)
    end

    it 'has a label for every kind of file' do
      kinds = (described_class::FILE_SETTINGS.values + described_class::FILE_KEYS.values + [:key]).uniq

      expect(described_class::FILE_LABELS.keys).to match_array(kinds)
    end

    describe 'with files_only: true' do
      let(:task) { described_class.new('files_only' => true) }
      let(:group_key) { carried['r10k_private_key'] }
      let(:group_key_where) { "#{profile_name}::r10k_private_key in the PE Master node group 'PE Master' (no id)" }
      let(:about) { "#{catalog_path}, cached 2026-12-04T05:30:00Z (10 minutes ago), compiled in the environment 'production'" }
      let(:copy_yourself) { 'from primary.example.com to the new replica yourself, to the same path, owned by pe-puppet with mode 0600' }
      let(:repositories) do
        [
          { 'remote' => 'git@a.example.com:a.git', 'private-key' => '/keys/a.rsa' },
          { 'remote' => 'https://b.example.com/b.git', 'oauth-token' => '/tokens/b' },
        ]
      end

      def unavailable_note(why)
        "The catalog that this node's agent cached, #{catalog_path}, #{why}, so the Code Manager settings that it used were not read, and of " \
          "the files that they name only the PE Master node group's r10k_private_key, if it has one, is copied to the new replica. Copy any " \
          'other private key or OAuth token file that Code Manager settings on primary.example.com name (such as git_private_key) ' \
          "#{copy_yourself}."
      end

      before(:each) { stub_groups(pe_master(classes: profile(carried))) }

      it "returns the PE Master group's deploy key and the files that the catalog's settings name, each once, and only those" do
        # git_private_key is the group's r10k_private_key, which the profile
        # passes down.
        stub_catalog(cm: { 'sources' => sources, 'private_key' => '/keys/a.rsa' },
                     cmg: { 'git_private_key' => group_key, 'git_oauth_token' => '/tokens/global', 'git_repositories' => repositories })

        expect(result).to eq(
          'files' => {
            '/keys/a.rsa' => 'private key file',
            '/tokens/global' => 'OAuth token file',
            '/tokens/b' => 'OAuth token file',
            group_key => 'private key file',
          },
          'not_copied' => [],
          'catalog' => about,
        )
      end

      # The setting is not carried by peadm::migrate, but the primary's Code
      # Manager uses the files it names.
      it 'returns the files that a setting holding a secret names' do
        stub_catalog(cmg: { 'git_repositories' => [{ 'remote' => 'https://git.example.com/a.git', 'password' => 'SECRET', 'private-key' => '/keys/secret.rsa' }] })

        output = result
        expect(output['files']).to eq('/keys/secret.rsa' => 'private key file', group_key => 'private key file')
        expect(output.to_json).not_to include('SECRET"')
      end

      it 'checks each file, and lists one that is not to be copied, with why, instead of failing' do
        stub_groups(pe_master)
        stub_catalog(cmg: { 'git_private_key' => '/keys/global.rsa', 'git_oauth_token' => 'not/a/path', 'git_repositories' => repositories })
        allow(task).to receive(:check_file).with('/keys/global.rsa', :key).and_return(problem: 'it is empty')

        output, status = run_task
        expect(status).to be_nil
        parsed = JSON.parse(output.first)
        expect(parsed['files']).to eq('/keys/a.rsa' => 'private key file', '/tokens/b' => 'OAuth token file')
        expect(parsed['not_copied']).to eq([
                                             "the private key file /keys/global.rsa named by #{code_management}::git_private_key: it is empty",
                                             "the OAuth token file named by #{code_management}::git_oauth_token, which is not an absolute path with no '..' " \
                                             "segment or control character, that does not end in '/' (its value is not printed)",
                                           ])
        expect(output.first).not_to include('not/a/path')
      end

      it "lists the PE Master group's deploy key when it is not to be copied" do
        stub_catalog
        allow(task).to receive(:check_file).with(group_key, :key).and_return(problem: 'pe-puppet, which Code Manager runs as, cannot read it')

        output = result
        expect(output['files']).to eq({})
        expect(output['not_copied']).to eq(["the private key file #{group_key} named by #{group_key_where}: pe-puppet, which Code Manager runs as, cannot read it"])
      end

      it 'notes a file that any user can read, which is copied all the same' do
        stub_catalog
        allow(task).to receive(:check_file).with(group_key, :key).and_return(note: 'can be read by any user')

        output = result
        expect(output['files']).to eq(group_key => 'private key file')
        expect(output['warnings']).to eq([
                                           "The private key file #{group_key} named by #{group_key_where} on primary.example.com can be read by any user. " \
                                           'It is copied all the same, to a regular file with mode 0600 at the same path on the new replica, owned by pe-puppet.',
                                         ])
      end

      it 'returns no files when no setting names one' do
        stub_groups(pe_master)
        stub_catalog

        expect(result).to eq('files' => {}, 'not_copied' => [], 'catalog' => about)
      end

      it "does not check the SSH host keys file or Puppet Server's conf.d, which the copy does not carry" do
        stub_catalog
        expect(task).not_to receive(:read_known_hosts)
        expect(task).not_to receive(:confd_files)

        expect(result).not_to have_key('known_hosts_file')
      end

      # The copy needs only the files, and Bolt prints a task's raw output with
      # --stream, so the settings (r10k_remote can hold a credential) are left out.
      it 'does not return the settings' do
        stub_catalog

        output, = run_task
        expect(JSON.parse(output.first).keys).to contain_exactly('files', 'not_copied', 'catalog')
        expect(output.first).not_to include(carried['r10k_remote'])
      end

      it 'fails when catalog is set too' do
        task = described_class.new('files_only' => true, 'catalog' => true)
        output = []
        allow(STDOUT).to receive(:puts) { |s| output << s }
        expect { task.execute! }.to raise_error(SystemExit)
        expect(JSON.parse(output.first)['_error']).to eq('msg' => 'Set catalog or files_only, not both.', 'kind' => 'peadm/invalid-parameters')
      end

      # The same path as a key for one setting and a token for another: it is
      # copied only if it passes both checks, and the note that it is copied
      # all the same is not given.
      it 'does not copy a file that one setting names and that fails the check for another' do
        stub_catalog(cmg: { 'git_private_key' => '/keys/both', 'git_oauth_token' => '/keys/both' })
        allow(task).to receive(:check_file).with('/keys/both', :key).and_return(note: 'can be read by any user')
        allow(task).to receive(:check_file).with('/keys/both', :token).and_return(problem: 'any user can read it')

        output = result
        expect(output['files']).to eq(group_key => 'private key file')
        expect(output['not_copied']).to eq(["the OAuth token file /keys/both named by #{code_management}::git_oauth_token: any user can read it"])
        expect(output).not_to have_key('warnings')
      end

      # The check order must not matter: the group's deploy key is named last, as a key, and a
      # setting that names it as a token is checked before.
      it 'does not copy a file that fails the check for the token that a setting names, though it passes the one for the key' do
        stub_catalog(cmg: { 'git_oauth_token' => group_key })
        allow(task).to receive(:check_file).with(group_key, :token).and_return(problem: 'any user can read it')
        allow(task).to receive(:check_file).with(group_key, :key).and_return(note: nil)

        output = result
        expect(output['files']).to eq({})
        expect(output['not_copied']).to eq(["the OAuth token file #{group_key} named by #{code_management}::git_oauth_token: any user can read it"])
      end

      # The replica is already provisioned: the group's deploy key, which needs
      # no catalog, is still copied.
      it "notes an unexpected error while it reads the catalog, without its message, and returns the PE Master group's deploy key" do
        stub_catalog(cmg: { 'git_oauth_token' => '/tokens/global' })
        allow(task).to receive(:from_catalog).and_raise(NoMethodError, 'SECRET')

        output, status = run_task
        expect(status).to be_nil
        parsed = JSON.parse(output.first)
        expect(parsed['files']).to eq(group_key => 'private key file')
        expect(parsed['catalog']).to be_nil
        expect(parsed['warnings'].size).to eq(1)
        start = "The catalog that this node's agent cached, #{catalog_path}, could not be used ("
        expect(parsed['warnings'][0]).to match(%r{\A#{Regexp.escape(start)}NoMethodError at [^)]*\), so the Code Manager settings})
        expect(output.first).not_to include('SECRET')
      end

      describe 'without a cached catalog that it can use' do
        it "says so, and returns the PE Master group's deploy key only, when no catalog is cached for this node" do
          allow(File).to receive(:read).with(catalog_path).and_raise(Errno::ENOENT, catalog_path)

          expect(result).to eq(
            'files' => { group_key => 'private key file' },
            'not_copied' => [],
            'catalog' => nil,
            'warnings' => [unavailable_note('does not exist')],
          )
        end

        it 'says so, and does not fail, when the cached catalog is not one it can use' do
          stub_catalog(name: 'other.example.com', cmg: { 'git_private_key' => '/keys/global.rsa' })

          output = result
          expect(output['files']).to eq(group_key => 'private key file')
          expect(output['warnings']).to eq([unavailable_note('is not for primary.example.com')])
        end

        # The replica is already provisioned: the copy goes on with what it has.
        it 'says so, naming the error, and does not fail, when the cached catalog cannot be read' do
          allow(File).to receive(:read).with(catalog_path).and_raise(Errno::EACCES, catalog_path)

          output = result
          expect(output['files']).to eq(group_key => 'private key file')
          expect(output['catalog']).to be_nil
          expect(output['warnings']).to eq([unavailable_note('could not be read (Permission denied)')])
        end
      end

      describe 'a catalog that may be out of date' do
        def missed_note(settings)
          "#{settings} were not read, so the files that they name are not copied: copy those #{copy_yourself}."
        end

        it "uses a catalog older than the PE Master group's settings, with a note" do
          stub_groups(pe_master(classes: profile(carried), config_data: { code_management => { 'git_oauth_token' => '/tokens/new' } }))
          stub_catalog(cmg: { 'git_oauth_token' => '/tokens/old' })

          output = result
          expect(output['files']).to eq('/tokens/old' => 'OAuth token file', group_key => 'private key file')
          expect(output['warnings']).to eq([
                                             "The catalog cached at #{catalog_path} is older than the PE Master node group's settings, which have other " \
                                             "values for: #{code_management}::git_oauth_token. #{missed_note('Code Manager settings changed since then')}",
                                           ])
        end

        it 'says nothing about configuration data that had no effect because the catalog has Code Manager off' do
          stub_groups(pe_master(classes: profile(carried.merge('code_manager_auto_configure' => false)), config_data: { code_manager => { 'deploy_pool_size' => 4 } }))
          stub_catalog_code_manager_off

          expect(result).not_to have_key('warnings')
        end

        it "notes an old catalog, and one compiled in an environment other than the agent's" do
          allow(task).to receive(:now).and_return(Time.utc(2026, 12, 7, 5, 30, 0))
          allow(task).to receive(:agent_setting).with(:environment).and_return('feature_cm')
          stub_catalog

          expect(result['warnings']).to eq([
                                             "The catalog cached at #{catalog_path} is 3 days old, more than twice the agent's run interval (30 minutes) " \
                                             'on primary.example.com, so its agent may be disabled, failing or in noop mode. ' \
                                             "#{missed_note('Code Manager settings changed since then')}",
                                             "The catalog cached at #{catalog_path} was compiled in the environment 'production', but the agent " \
                                             "on primary.example.com is set to 'feature_cm' (expected where the classifier sets its environment). " \
                                             "#{missed_note("Code Manager settings in Hiera data in 'feature_cm' only")}",
                                           ])
        end

        it 'says what to copy when it cannot check the catalog' do
          allow(task).to receive(:agent_setting).with(:runinterval).and_raise(NoMethodError, 'SECRET')
          allow(task).to receive(:agent_setting).with(:environment).and_call_original
          allow(Puppet.settings).to receive(:values).and_raise(Puppet::Settings::SettingsError, 'SECRET')
          stub_catalog

          output, = run_task
          warnings = JSON.parse(output.first)['warnings']
          expect(warnings.size).to eq(2)
          advice = "If you changed Code Manager settings since its last Puppet run, copy the files that they name #{copy_yourself}."
          expect(warnings[0]).to match(%r{\ACould not check the catalog's age on primary\.example\.com \(NoMethodError at [^)]*\)\. #{Regexp.escape(advice)}\z})
          expect(warnings[1]).to eq("The agent's environment setting on primary.example.com is not valid (Puppet::Settings::SettingsError), so the catalog was not " \
                                    "checked against it. If you changed Code Manager settings since its last Puppet run, copy the files that they name #{copy_yourself}.")
          expect(output.first).not_to include('SECRET')
        end
      end
    end
  end
end
