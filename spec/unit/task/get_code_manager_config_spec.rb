# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../tasks/get_code_manager_config'

# PE-45912: peadm::migrate reads the old primary's Code Manager settings with
# this task, so it can install the new primary with the same r10k remote.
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
end
