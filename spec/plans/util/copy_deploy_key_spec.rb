# frozen_string_literal: true

require 'spec_helper'
require 'shellwords'
require 'tmpdir'

# peadm::util::copy_deploy_key copies the Code Manager deploy key from the
# primary to a replica (PE-48752). The key is a secret, so it moves as a file
# (download, then upload, then the local copy is deleted), never as a plan
# variable or task result, and nothing the plan prints holds its contents. The
# replica is already provisioned when this runs, so a failure is a warning
# (documentation/decisions/0001-failures-that-may-end-with-warnings.md, row 20)
# that says what to copy by hand.
describe 'peadm::util::copy_deploy_key' do
  include BoltSpec::Plans

  let(:params) { { 'source_host' => 'primary', 'target_host' => 'replica' } }
  let(:key_path) { '/etc/puppetlabs/puppetserver/ssh/id-control_repo.rsa' }
  let(:key_contents) { 'KEY-CONTENTS-THAT-MUST-NOT-APPEAR' }
  let(:remote_secret) { 'REMOTE-SECRET' }
  let(:remote) { "https://user:#{remote_secret}@git.example.com/control.git" }
  let(:code_manager_settings) { { 'r10k_remote' => remote, 'r10k_private_key' => key_path } }
  # What `stat -L -c '%U %G %a'` prints for the key on the primary.
  let(:stat_output) { "pe-puppet pe-puppet 400\n" }
  let(:download_dir) { Dir.mktmpdir('pe48752') }
  let(:local_key) { File.join(download_dir, 'id-control_repo.rsa').tap { |path| File.write(path, key_contents) } }
  let(:command_log) { [] }
  let(:effect) { 'Code Manager deploys over SSH may fail on replica if it is promoted without the key.' }
  let(:copy_failed) { "WARN  Couldn't copy the Code Manager deploy key #{key_path} from primary to replica" }
  let(:copy_next) { "Next: copy #{key_path} from primary to replica, with the same owner, group and mode." }
  let(:unknown_next) { 'Next: if primary has an r10k_private_key set, copy that file to replica at the same path, with the same owner, group and mode.' }
  let(:bad_path_next) do
    "Next: set r10k_private_key on primary to the key's absolute path, then copy that file to replica at that path, with the same owner, group and mode."
  end
  # Where download_file puts the local copy: under the downloads directory of
  # the Bolt project BoltSpec runs plans in.
  let(:private_dir) { Bolt::Project.default_project.downloads + 'code-manager-key' }

  after(:each) { FileUtils.rm_rf(download_dir) }

  # BoltSpec compares out::message stubs with ==, so use a matcher object that
  # "equals" any message containing all the given texts. Give every text one
  # expectation needs to a single matcher: BoltSpec tries the latest stub first,
  # so a second expectation for the same message takes it over and the earlier
  # one then fails as never called.
  def message_containing(*texts)
    matcher = Object.new
    matcher.define_singleton_method(:to_str) { "message-containing-#{texts.join('+')}" }
    matcher.define_singleton_method(:==) { |message| texts.all? { |text| message.to_s.include?(text) } }
    matcher
  end

  # Nothing the plan prints may hold the key or the remote URL. Call this after
  # an example's own expect_out_message: the latest stub wins, so one installed
  # earlier would be shadowed by a later expectation that matches the same
  # message. This covers out::message, which is all the plan prints: BoltSpec
  # cannot capture log:: output, so a log call would not be seen.
  def refuse_secrets!
    [key_contents, remote_secret].each do |secret|
      expect_out_message.with_params(message_containing(secret)).not_be_called
    end
  end

  # Nothing may say the key was copied when it was not.
  def refuse_copied!
    expect_out_message.with_params(message_containing('Copied the Code Manager deploy key')).not_be_called
  end

  # The settings of the primary's PE Master group, as
  # peadm::get_code_manager_config reports them, with its notes on which node
  # group it read when there are any. _sensitive is wrapped in Sensitive as
  # real Bolt does when it parses task output.
  def stub_settings!(settings = code_manager_settings, warnings = nil)
    output = {
      '_sensitive' => Puppet::Pops::Types::PSensitiveType::Sensitive.new({ 'settings' => settings }),
      'not_carried' => [],
    }
    output['warnings'] = warnings unless warnings.nil?
    allow_task('peadm::get_code_manager_config').with_targets(['primary']).always_return(output)
  end

  def command_result(target, command, stdout: '', stderr: '', exit_code: 0)
    Bolt::Result.for_command(target, { 'stdout' => stdout, 'stderr' => stderr, 'merged_output' => stdout + stderr, 'exit_code' => exit_code },
                             'command', command, [])
  end

  # Records every command as [target names, command], in run order. Commands
  # have an empty, successful result unless `responses` maps them to
  # command_result arguments.
  def stub_commands!(responses = {})
    allow_any_command.return do |targets:, command:, **_kwargs|
      command_log << [targets.map(&:name), command]
      Bolt::ResultSet.new(targets.map { |target| command_result(target, command, **responses.fetch(command, {})) })
    end
  end

  # -L: a key that is a symlink has the owner, group and mode of the file it
  # points to, which is what the download copies. Without it stat describes the
  # link itself (always mode 777).
  def stat_command(path = key_path)
    "stat -L -c '%U %G %a' #{path}"
  end

  def chown_command(owner_group, mode, path = key_path)
    "chown #{owner_group} #{path} && chmod #{mode} #{path}"
  end

  # What download_file returns: the local copy of the file.
  def downloaded(targets, path = local_key)
    Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'path' => path }) })
  end

  def stub_download!(remote_path = key_path, local_path = local_key)
    allow_download(remote_path).return { |targets:, **_kwargs| downloaded(targets, local_path) }
  end

  # Everything a successful copy needs. Individual examples layer expectations
  # on top, or replace a step with a failing one (the latest stub wins).
  def stub_copy!(responses = {})
    allow_out_message
    stub_settings!
    stub_commands!({ stat_command => { stdout: stat_output } }.merge(responses))
    stub_download!
    allow_any_upload
  end

  # The commands the copy ran, without the target names.
  def command_names
    command_log.map(&:last)
  end

  it 'copies the key to the same path on the target, with the owner, group and mode it has on the source' do
    stub_copy!
    # Into the directory peadm::private_download_dir made private.
    expect_download(key_path).with_targets(['primary']).with_destination(private_dir).return { |targets:, **_kwargs| downloaded(targets) }
    expect_upload(local_key).with_destination(key_path).with_targets(['replica'])
    expect_out_message.with_params(message_containing("Copied the Code Manager deploy key #{key_path} from primary to replica",
                                                      'owner pe-puppet:pe-puppet, mode 400'))

    expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    expect(command_log).to eq([
                                [['primary'], "test -f #{key_path}"],
                                [['primary'], stat_command],
                                [['replica'], 'mkdir -p /etc/puppetlabs/puppetserver/ssh'],
                                [['replica'], chown_command('pe-puppet:pe-puppet', '400')],
                              ])
    # The copy on this machine is deleted.
    expect(File.exist?(local_key)).to be(false)
  end

  # A mutation that hardcodes the owner, group or mode (as peadm::install
  # does, mode 0600) would pass the example above, which uses pe-puppet and 400.
  it "applies whatever owner, group and mode the source's copy has" do
    stub_copy!(stat_command => { stdout: "root deploy 640\n" })

    expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    expect(command_names).to include(chown_command('root:deploy', '640'))
  end

  # stat prints the mode without leading zeros (mode 000 as 0), and the names
  # can have upper case letters, dots, @ and a trailing $ (domain accounts).
  {
    "svc@example.com Domain-Users 40\n" => 'svc@example.com:Domain-Users 40',
    "Upper_1 Grp.x 0\n"                => 'Upper_1:Grp.x 0',
    "WIN$ pe-puppet 4400\n"            => 'WIN$:pe-puppet 4400',
  }.each do |output, expected|
    it "applies an owner, group and mode that stat prints as #{output.strip.inspect}" do
      stub_copy!(stat_command => { stdout: output })
      owner_group, mode = expected.split

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_names).to include(chown_command(owner_group, mode))
    end
  end

  # The path comes from the classifier and is used in commands run as root, so
  # it is escaped, and the plan never lets the shell expand it. The upload goes
  # to the path itself, not to its escaped form. A path with a ' and a ! (which
  # a quoting that wraps in double quotes turns into a different path) is one of
  # them.
  {
    '/etc/puppetlabs/ssh/$(touch /tmp/pwned)/id_rsa' => ['/etc/puppetlabs/ssh/\$\(touch\ /tmp/pwned\)/id_rsa',
                                                         '/etc/puppetlabs/ssh/\$\(touch\ /tmp/pwned\)'],
    "/etc/puppetlabs/it's!/key"                      => ["/etc/puppetlabs/it\\'s\\!/key", "/etc/puppetlabs/it\\'s\\!"],
  }.each do |path, (escaped, escaped_directory)|
    it "escapes a key path that holds shell characters (#{path})" do
      allow_out_message
      stub_settings!('r10k_private_key' => path)
      stub_commands!(stat_command(escaped) => { stdout: stat_output })
      stub_download!(path)
      expect_upload(local_key).with_destination(path).with_targets(['replica'])

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_names).to eq([
                                    "test -f #{escaped}",
                                    stat_command(escaped),
                                    "mkdir -p #{escaped_directory}",
                                    chown_command('pe-puppet:pe-puppet', '400', escaped),
                                  ])
    end
  end

  # The contents move as a file. The tasks that would put them in a plan
  # variable or a task parameter are never called.
  it 'never reads the key into the plan' do
    stub_copy!
    expect_task('peadm::read_file').not_be_called
    expect_task('peadm::mkdir_p_file').not_be_called

    expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
  end

  # stat's owner, group and mode come from its stdout only, so a warning from
  # sudo on stderr does not stop the copy.
  it 'copies the key when sudo prints a warning next to what stat prints' do
    stub_copy!(stat_command => { stdout: stat_output, stderr: "sudo: unable to resolve host primary\n" })
    expect_out_message.with_params(message_containing("Copied the Code Manager deploy key #{key_path} from primary to replica",
                                                      'owner pe-puppet:pe-puppet, mode 400'))

    expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
  end

  # Only a '..' segment is refused, not two dots inside a name.
  it "copies a key whose file name has '..' inside it" do
    path = '/etc/puppetlabs/puppetserver/ssh/id..rsa'
    allow_out_message
    stub_settings!('r10k_private_key' => path)
    stub_commands!(stat_command(path) => { stdout: stat_output })
    stub_download!(path)
    expect_upload(local_key).with_destination(path).with_targets(['replica'])

    expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
  end

  it 'prints neither the key nor the remote URL' do
    stub_copy!
    refuse_secrets!

    expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
  end

  # The local copy gets the key's own mode, at least 0600, in a directory that
  # download_file would otherwise create with the default mode. A key with
  # group or other read bits stays private because the directory is 0700.
  it "makes the Bolt project's downloads/code-manager-key directory private before it downloads the key" do
    stub_copy!(stat_command => { stdout: "pe-puppet pe-puppet 640\n" })
    FileUtils.mkdir_p(private_dir)
    File.chmod(0o755, private_dir)

    expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    expect(File.stat(private_dir).mode & 0o777).to eq(0o700)
  end

  # The task says which node group it read when it is not one named
  # 'PE Master', or when it chose between several (names and ids only). The
  # messages below name "the PE Master node group", so the plan prints those
  # notes first, as peadm::migrate does.
  it "prints the task's notes on which node group it read" do
    stub_copy!
    note = "The Code Manager settings are read from the node group 'Acme Primary Config' (1234), " \
           'which is directly under the PE Infrastructure group and has the puppet_enterprise::profile::master class, ' \
           "not from a node group named 'PE Master'."
    stub_settings!(code_manager_settings, [note])
    expect_out_message.with_params("Warning: #{note}")

    expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
  end

  it 'prints no notes when the task returns something else than a list of them' do
    stub_copy!
    stub_settings!(code_manager_settings, 'not a list')
    expect_out_message.with_params(message_containing('Warning: ')).not_be_called

    expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
  end

  describe 'when there is nothing to copy' do
    it 'says so and runs nothing when the source has no deploy key set' do
      allow_out_message
      stub_settings!('r10k_remote' => 'https://git.example.com/control.git')
      stub_commands!
      expect_download(key_path).not_be_called
      expect_out_message.with_params('No Code Manager deploy key (r10k_private_key) is set in the PE Master node group on primary, ' \
                                     'so none is copied to replica. A key set elsewhere, such as in Hiera, is not read: ' \
                                     'copy it by hand if there is one.')
      expect_out_message.with_params(message_containing('WARN')).not_be_called

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_log).to be_empty
    end

    # `test -f` exits 1, and prints nothing, for a path that is not a regular
    # file (or a link to one). Any other failure says nothing about the file.
    it 'says so and copies nothing when the key is not a file on the source' do
      stub_copy!("test -f #{key_path}" => { stderr: '', exit_code: 1 })
      expect_download(key_path).not_be_called
      expect_upload(local_key).not_be_called
      expect_out_message.with_params("The Code Manager deploy key #{key_path} is not a file on primary, so it is not copied to replica. " \
                                     'Check r10k_private_key on primary.')

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_names).to eq(["test -f #{key_path}"])
    end
  end

  # Each failure leaves the replica usable, so the plan carries on with a
  # warning that names the cause and says what to copy by hand.
  describe 'when something fails' do
    it "warns when the source's Code Manager settings cannot be read" do
      allow_out_message
      allow_task('peadm::get_code_manager_config').error_with('kind' => 'peadm/pe-master-group-missing',
                                                              'msg' => "The classifier at https://primary:4433/classifier-api/v1/groups has no 'PE Master' node group.")
      stub_commands!
      expect_out_message.with_params(message_containing(
                                       "WARN  Couldn't read the Code Manager settings on primary, so no deploy key was copied to replica",
                                       "has no 'PE Master' node group",
                                       effect,
                                       unknown_next,
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_log).to be_empty
    end

    # Not a Hash of settings: nothing, or something else under _sensitive.
    [{}, { '_sensitive' => { 'settings' => 'not a hash' } }].each do |output|
      it "warns when the settings come back in an unexpected form (#{output})" do
        allow_out_message
        allow_task('peadm::get_code_manager_config').always_return(output)
        stub_commands!
        expect_out_message.with_params(message_containing(
                                         "WARN  Couldn't read the Code Manager settings on primary",
                                         'peadm::get_code_manager_config returned output in an unexpected form',
                                         unknown_next,
                                       ))
        refuse_secrets!
        refuse_copied!

        expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
        expect(command_log).to be_empty
      end
    end

    # The value may be anything, including a key pasted in by mistake, or text
    # that moves the cursor, so the warning never prints it.
    ['id_control_repo.rsa', '/etc/puppetlabs/../root/.ssh/id_rsa', '/etc/puppetlabs/ssh/',
     "/etc/puppetlabs/ssh/id\rrsa", "/etc/\e[2Kpuppetlabs/id_rsa", "/etc/puppetlabs/ssh/id\nrsa", '/etc/puppetlabs/ssh/..',
     "/etc/puppetlabs/ssh/id\t_rsa", "/etc/puppetlabs/ssh/id\u202Ersa", "/etc/puppetlabs/ssh/id\u200Ersa",
     "/etc/puppetlabs/ssh/id\u2028rsa", "/etc/puppetlabs/ssh/id\u2029rsa"].each do |bad_path|
      it "warns, without printing it, when r10k_private_key is not an absolute file path (#{bad_path.inspect})" do
        allow_out_message
        stub_settings!('r10k_private_key' => bad_path)
        stub_commands!
        expect_out_message.with_params(message_containing(
                                         "WARN  r10k_private_key on primary is not an absolute file path (with no '..' segment or control character), " \
                                         'so no deploy key was copied to replica.',
                                         effect,
                                         bad_path_next,
                                       ))
        expect_out_message.with_params(message_containing(bad_path)).not_be_called
        refuse_secrets!
        refuse_copied!

        expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
        expect(command_log).to be_empty
      end
    end

    # Exit 1 is "not a file". A failure to run the command says nothing about
    # the file, so it is a warning, not a skip.
    it 'warns, and copies nothing, when it cannot be checked whether the key is a file' do
      stub_copy!("test -f #{key_path}" => { stderr: 'sudo: a password is required', exit_code: 2 })
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       "couldn't check that it is a file on primary",
                                       'The command failed with exit code 2',
                                       'sudo: a password is required',
                                       effect,
                                       copy_next,
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_names).to eq(["test -f #{key_path}"])
    end

    # A command that exits 1 but says something did not just find a missing
    # file: a refusal from sudo exits 1 too.
    it 'warns, and copies nothing, when test -f exits 1 with an error message' do
      stub_copy!("test -f #{key_path}" => { stderr: 'sudo: you are not allowed to run this command', exit_code: 1 })
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       "couldn't check that it is a file on primary",
                                       'sudo: you are not allowed to run this command',
                                       copy_next,
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_names).to eq(["test -f #{key_path}"])
    end

    # Only exit 1 with no output means "not a file". Any other exit code, even
    # with no output, says nothing about the file.
    it 'warns, and copies nothing, when test -f fails silently with an exit code other than 1' do
      stub_copy!("test -f #{key_path}" => { exit_code: 2 })
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing(copy_failed, "couldn't check that it is a file on primary: The command failed with exit code 2)",
                                                        copy_next))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    # A result Bolt builds from an error (a lost connection, a refused login) has
    # no output and no exit code.
    it 'warns, and copies nothing, when it cannot reach the source to check the key' do
      stub_copy!
      allow_command("test -f #{key_path}").error_with('kind' => 'puppetlabs.tasks/connect-error', 'msg' => 'Failed to connect to primary: no route to host')
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing(copy_failed,
                                                        "couldn't check that it is a file on primary: Failed to connect to primary: no route to host)",
                                                        copy_next))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    it "warns, and copies nothing, when it cannot reach the source to read the key's owner, group and mode" do
      stub_copy!
      allow_command(stat_command).error_with('kind' => 'puppetlabs.tasks/connect-error', 'msg' => 'Failed to connect to primary: no route to host')
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing(copy_failed,
                                                        "couldn't read its owner, group and mode on primary: Failed to connect to primary: no route to host)",
                                                        copy_next))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    it "warns, and downloads nothing, when the Bolt project's downloads directory cannot be made private" do
      stub_copy!
      allow(FileUtils).to receive(:mkdir_p).and_call_original
      allow(FileUtils).to receive(:mkdir_p).with(private_dir, any_args).and_raise(Errno::EACCES, private_dir.to_s)
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing(copy_failed,
                                                        "couldn't make the Bolt project's downloads/code-manager-key directory private: Permission denied",
                                                        effect, copy_next))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    # Stripping text that ends in a byte that is not valid UTF-8 raises, which
    # would fail add_replica after the replica is provisioned.
    it 'warns, and does not fail, when the failed file check ends its output with a byte that is not valid UTF-8' do
      stub_copy!("test -f #{key_path}" => { stderr: "sudo: caf\xE9\n", exit_code: 1 })
      expect_out_message.with_params(message_containing(copy_failed, "couldn't check that it is a file on primary", 'sudo: caf?'))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    it 'warns, and does not fail, when a failed stat ends its output with a byte that is not valid UTF-8' do
      stub_copy!(stat_command => { stderr: "stat: caf\xE9\n", exit_code: 1 })
      expect_out_message.with_params(message_containing(copy_failed, "couldn't read its owner, group and mode on primary", 'stat: caf?'))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    # net-scp's error message is binary (ASCII-8BIT) text, and scp quotes the
    # path in it. Puppet can't put that next to a UTF-8 path that has a
    # non-ASCII character, so the message is sanitized first.
    it 'warns, and does not fail, when the upload fails with a binary error message for a path with a non-ASCII character' do
      path = "/etc/puppetlabs/puppetserver/ssh/cl\u00e9.rsa"
      allow_out_message
      stub_settings!('r10k_private_key' => path)
      stub_commands!(stat_command(Shellwords.escape(path)) => { stdout: stat_output })
      stub_download!(path)
      allow_upload(local_key).error_with('kind' => 'puppetlabs.tasks/upload-error',
                                         'msg' => "SCP did not finish successfully (1): scp: #{path}: Read-only file system".b)
      expect_out_message.with_params(message_containing("WARN  Couldn't copy the Code Manager deploy key #{path} from primary to replica",
                                                        'Read-only file system'))
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    it "warns when the key's owner, group and mode cannot be read" do
      stub_copy!(stat_command => { stderr: "stat: cannot statx '#{key_path}': Permission denied", exit_code: 1 })
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       "couldn't read its owner, group and mode on primary",
                                       'Permission denied',
                                       effect,
                                       copy_next,
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_names).to eq(["test -f #{key_path}", stat_command])
    end

    # stat prints UNKNOWN for an owner or group with no entry. It is not a name
    # to pass to chown. What it printed is in the warning, since that tells the
    # operator which name was rejected.
    ['UNKNOWN root 600', 'root UNKNOWN 600', 'root root', 'root root 0o600', 'root root 60000', 'root root 8',
     'ro ot root 600', '-root root 600', 'root root 600; rm -rf /'].each do |output|
      it "warns when stat prints something else than an owner, group and mode (#{output})" do
        stub_copy!(stat_command => { stdout: "#{output}\n" })
        expect_download(key_path).not_be_called
        expect_out_message.with_params(message_containing(
                                         copy_failed,
                                         "couldn't read its owner, group and mode on primary: stat printed unexpected output: '#{output}'",
                                         copy_next,
                                       ))
        refuse_secrets!
        refuse_copied!

        expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
        expect(command_names).to eq(["test -f #{key_path}", stat_command])
      end
    end

    # Bolt hands the plan a command's output as it came, valid UTF-8 or not (a
    # name from a legacy passwd entry, a message in another locale). Matching or
    # stripping such text raises, which would fail add_replica after the replica
    # is provisioned, so it is sanitized first.
    it 'warns, and does not fail, when stat prints a name that is not valid UTF-8' do
      stub_copy!(stat_command => { stdout: "j\xFCrgen root 600\n" })
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       "stat printed unexpected output: 'j?rgen root 600'",
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    it 'warns, and does not fail, when a failing command ends its output with a byte that is not valid UTF-8' do
      stub_copy!(chown_command('pe-puppet:pe-puppet', '400') => { stderr: "chown: invalid user: caf\xE9\n", exit_code: 1 })
      expect_out_message.with_params(message_containing(copy_failed, 'chown: invalid user: caf?'))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(File.exist?(local_key)).to be(false)
    end

    # What it prints of an unexpected stat output is one line, and capped.
    it 'prints at most the first 100 characters of an unexpected stat output, on one line' do
      stub_copy!(stat_command => { stdout: "root root 600\n#{'x' * 200}\n" })
      expect_out_message.with_params(message_containing("stat printed unexpected output: 'root root 600 #{'x' * 86}'"))
      expect_out_message.with_params(message_containing("\n")).not_be_called
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    it 'warns, and writes nothing to the target, when the download fails' do
      stub_copy!
      allow_download(key_path).error_with('kind' => 'puppetlabs.tasks/connect-error', 'msg' => 'Failed to connect to primary: no route to host')
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       'Failed to connect to primary: no route to host',
                                       "A partial copy may be left in the Bolt project's downloads/code-manager-key directory: delete it.",
                                       copy_next,
                                     ))
      # Nothing was written to the target, so the warning must not say it may have been.
      expect_out_message.with_params(message_containing('may already be on')).not_be_called
      expect_upload(local_key).not_be_called
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_log.map(&:first).flatten.uniq).to eq(['primary'])
    end

    it "warns with the command's output, deletes the local copy and uploads nothing, when the directory cannot be made" do
      stub_copy!('mkdir -p /etc/puppetlabs/puppetserver/ssh' => { stderr: 'mkdir: cannot create directory: Read-only file system', exit_code: 1 })
      expect_upload(local_key).not_be_called
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       'The command failed with exit code 1',
                                       'Read-only file system',
                                       'The key or its directory may already be on replica.',
                                       copy_next,
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(File.exist?(local_key)).to be(false)
    end

    it 'warns, deletes the local copy and does not change ownership, when the upload fails' do
      stub_copy!
      allow_upload(local_key).error_with('kind' => 'puppetlabs.tasks/connect-error', 'msg' => 'Failed to connect to replica: connection refused')
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       'Failed to connect to replica: connection refused',
                                       'The key or its directory may already be on replica.',
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(command_names.grep(%r{\Achown })).to be_empty
      expect(File.exist?(local_key)).to be(false)
    end

    it "warns with the command's output and deletes the local copy when the ownership cannot be set" do
      stub_copy!(chown_command('pe-puppet:pe-puppet', '400') => { stderr: "chown: invalid group: 'pe-puppet:pe-puppet'", exit_code: 1 })
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       "chown: invalid group: 'pe-puppet:pe-puppet'",
                                       'The key or its directory may already be on replica.',
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
      expect(File.exist?(local_key)).to be(false)
    end

    # The key is on the target, but a secret is left on this machine, so the
    # warning says where. Deleting a directory fails (EISDIR or EPERM) whoever
    # runs this, so the stub hands the plan the download directory as the copy.
    def stub_undeletable_download!
      stub_download!(key_path, download_dir)
    end

    it 'warns, naming the local copy, when it cannot be deleted' do
      stub_copy!
      stub_undeletable_download!
      expect_out_message.with_params(message_containing(
                                       "Copied the Code Manager deploy key #{key_path} from primary to replica",
                                     ))
      expect_out_message.with_params(message_containing(
                                       "WARN  The Code Manager deploy key #{key_path} was copied from primary to replica, but its copy #{download_dir} on this machine could not be deleted",
                                       "Next: delete #{download_dir}.",
                                     ))
      refuse_secrets!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end

    # The worst case: the copy failed and the secret is still on this machine.
    it 'warns about both when the copy fails and the local copy cannot be deleted either' do
      stub_copy!(chown_command('pe-puppet:pe-puppet', '400') => { stderr: 'chown: failed', exit_code: 1 })
      stub_undeletable_download!
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       'chown: failed',
                                       "The copy #{download_dir} on this machine could not be deleted either",
                                       'delete it yourself.',
                                       copy_next,
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_deploy_key', params)).to be_ok
    end
  end
end
