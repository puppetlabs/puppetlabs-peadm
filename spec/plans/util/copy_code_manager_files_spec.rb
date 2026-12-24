# frozen_string_literal: true

require 'spec_helper'
require 'shellwords'
require 'tmpdir'
require_relative '../../../tasks/get_code_manager_config'

# peadm::util::copy_code_manager_files copies the Code Manager private key and
# OAuth token files from the primary to a replica (PE-48752): those that
# peadm::get_code_manager_config's files_only returns, which it has checked.
# Each goes to the same path, with mode 0600, owned by pe-puppet, as
# peadm::migrate copies them to a new primary. The files are secrets, so each
# moves as a file (download, then upload, then the local copy is deleted),
# never as a plan variable or task result, and nothing the plan prints holds
# its contents. On the replica, each is uploaded into a directory that only
# root can enter and moved into place from there. The replica is already
# provisioned when this runs, so a failure is a warning
# (documentation/decisions/0001-failures-that-may-end-with-warnings.md, row 20)
# that says what to copy by hand.
describe 'peadm::util::copy_code_manager_files' do
  include BoltSpec::Plans

  let(:params) { { 'source_host' => 'primary', 'target_host' => 'replica' } }
  let(:key_path) { '/etc/puppetlabs/puppetserver/ssh/id-control_repo.rsa' }
  let(:token_path) { '/etc/puppetlabs/puppetserver/tokens/github.token' }
  let(:key_contents) { 'KEY-CONTENTS-THAT-MUST-NOT-APPEAR' }
  let(:catalog) { "/opt/puppetlabs/puppet/cache/client_data/catalog/primary.json, cached 2026-12-14T05:30:00Z (10 minutes ago), compiled in the environment 'production'" }
  # What mktemp prints on the replica: the private directory.
  let(:staging) { '/tmp/peadm-code-manager.AbC123xyz0' }
  let(:mktemp_command) { 'mktemp -d /tmp/peadm-code-manager.XXXXXXXXXX' }
  let(:download_dir) { Dir.mktmpdir('pe48752') }
  let(:local_key) { File.join(download_dir, 'id-control_repo.rsa').tap { |path| File.write(path, key_contents) } }
  let(:local_token) { File.join(download_dir, 'github.token').tap { |path| File.write(path, 'TOKEN') } }
  let(:command_log) { [] }
  let(:effect) { 'Code Manager deploys that use it may fail on replica if it is promoted without it.' }
  let(:copy_failed) { "WARN  Couldn't copy the Code Manager private key file #{key_path} from primary to replica" }
  let(:copy_next) { "Next: copy #{key_path} to the same path on replica, owned by pe-puppet with mode 0600." }
  let(:read_next) do
    'Next: copy the files that Code Manager settings on primary name (r10k_private_key, and any such as git_private_key, or the ' \
      'private-key or oauth-token of a git_repositories entry) to the same paths on replica, owned by pe-puppet with mode 0600.'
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

  # Nothing the plan prints may hold a file's contents. Call this after an
  # example's own expect_out_message: the latest stub wins, so one installed
  # earlier would be shadowed by a later expectation that matches the same
  # message. This covers out::message, which is all the plan prints: BoltSpec
  # cannot capture log:: output, so a log call would not be seen.
  def refuse_secrets!
    expect_out_message.with_params(message_containing(key_contents)).not_be_called
  end

  # Nothing may say a file was copied when it was not.
  def refuse_copied!
    expect_out_message.with_params(message_containing('Copied the Code Manager')).not_be_called
  end

  # What peadm::get_code_manager_config's files_only reports: the files to
  # copy, by path, each with what it is; the files it did not pass, with why;
  # the catalog it read, or nil; and its notes, when there are any. No
  # setting's value.
  def task_output(files, warnings, not_copied, catalog)
    output = { 'files' => files, 'not_copied' => not_copied, 'catalog' => catalog }
    output['warnings'] = warnings unless warnings.nil?
    output
  end

  def stub_settings!(files = { key_path => 'private key file' }, warnings: nil, not_copied: [], catalog: self.catalog)
    allow_task('peadm::get_code_manager_config')
      .with_targets(['primary'])
      .with_params('files_only' => true, '_catch_errors' => true)
      .always_return(task_output(files, warnings, not_copied, catalog))
  end

  def command_result(target, command, stdout: '', stderr: '', exit_code: 0)
    Bolt::Result.for_command(target, { 'stdout' => stdout, 'stderr' => stderr, 'merged_output' => stdout + stderr, 'exit_code' => exit_code },
                             'command', command, [])
  end

  # Records every command as [target names, command], in run order. Commands
  # have an empty, successful result, except mktemp, which prints the private
  # directory, unless `responses` maps them to command_result arguments.
  def stub_commands!(responses = {})
    responses = { mktemp_command => { stdout: "#{staging}\n" } }.merge(responses)
    allow_any_command.return do |targets:, command:, **_kwargs|
      command_log << [targets.map(&:name), command]
      Bolt::ResultSet.new(targets.map { |target| command_result(target, command, **responses.fetch(command, {})) })
    end
  end

  # Where the index-th file is uploaded on the replica.
  def staged(index = 0)
    "#{staging}/#{index}"
  end

  # Gives the index-th file the mode and owner peadm::migrate gives a file it
  # copies to a new primary, in the private directory, then moves it to its
  # path, replacing a symbolic link there rather than writing through it.
  def place_command(path = key_path, index = 0, directory = File.dirname(path))
    "umask 022 && mkdir -p #{directory} && chmod 0600 #{staged(index)} && chown pe-puppet:pe-puppet #{staged(index)} && mv -fT #{staged(index)} #{path}"
  end

  def cleanup_command
    "rm -rf #{staging}"
  end

  # What download_file returns: the local copy of the file.
  def downloaded(targets, path = local_key)
    Bolt::ResultSet.new(targets.map { |target| Bolt::Result.new(target, value: { 'path' => path }) })
  end

  def stub_download!(remote_path = key_path, local_path = local_key)
    allow_download(remote_path).return { |targets:, **_kwargs| downloaded(targets, local_path) }
  end

  # Everything a successful copy of the key needs. Individual examples layer
  # expectations on top, or replace a step with a failing one (the latest stub
  # wins).
  def stub_copy!(responses = {})
    allow_out_message
    stub_settings!
    stub_commands!(responses)
    stub_download!
    allow_any_upload
  end

  # The commands the copy ran, without the target names.
  def command_names
    command_log.map(&:last)
  end

  # The plan checks the labels that the task gives each file: if either side
  # changed them, the plan would take the task's whole output as unexpected and
  # copy nothing, with every other spec here passing.
  it 'checks for the labels that the task gives the files' do
    plan = File.read(File.join(__dir__, '../../../plans/util/copy_code_manager_files.pp'))
    labels = plan[%r{Hash\[Peadm::Code_manager_file_path, Enum\[([^\]]*)\]\]}, 1].scan(%r{'([^']+)'}).flatten

    expect(labels).to match_array(GetCodeManagerConfig::FILE_LABELS.values)
  end

  it 'copies the key to the same path on the target, with mode 0600, owned by pe-puppet' do
    stub_copy!
    expect_task('peadm::get_code_manager_config').with_targets(['primary'])
                                                 .with_params('files_only' => true, '_catch_errors' => true)
                                                 .always_return(task_output({ key_path => 'private key file' }, nil, [], catalog))
    # Into the directory peadm::private_download_dir made private.
    expect_download(key_path).with_targets(['primary']).with_destination(private_dir).return { |targets:, **_kwargs| downloaded(targets) }
    expect_upload(local_key).with_destination(staged).with_targets(['replica'])
    expect_out_message.with_params("Copied the Code Manager private key file #{key_path} from primary to replica, owned by pe-puppet with mode 0600.")

    expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    expect(command_log).to eq([
                                [['replica'], mktemp_command],
                                [['replica'], place_command],
                                [['replica'], cleanup_command],
                              ])
    # The copy on this machine is deleted.
    expect(File.exist?(local_key)).to be(false)
  end

  # The group's deploy key and the files that the catalog's settings name, such
  # as a git_repositories entry's oauth-token, each once, in path order.
  it 'copies every file the task returns, each as what it is' do
    stub_copy!
    stub_settings!({ token_path => 'OAuth token file', key_path => 'private key file' })
    stub_download!(token_path, local_token)
    expect_upload(local_key).with_destination(staged(0)).with_targets(['replica'])
    expect_upload(local_token).with_destination(staged(1)).with_targets(['replica'])
    expect_out_message.with_params("Copied the Code Manager private key file #{key_path} from primary to replica, owned by pe-puppet with mode 0600.")
    expect_out_message.with_params("Copied the Code Manager OAuth token file #{token_path} from primary to replica, owned by pe-puppet with mode 0600.")

    expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    expect(command_names).to eq([mktemp_command, place_command, place_command(token_path, 1), cleanup_command])
    expect([local_key, local_token].map { |path| File.exist?(path) }).to eq([false, false])
  end

  # The path comes from a setting and is used in commands run as root, so
  # it is escaped, and the plan never lets the shell expand it. A path with a
  # ' and a ! (which a quoting that wraps in double quotes turns into a
  # different path) is one of them.
  {
    '/etc/puppetlabs/ssh/$(touch /tmp/pwned)/id_rsa' => ['/etc/puppetlabs/ssh/\$\(touch\ /tmp/pwned\)/id_rsa',
                                                         '/etc/puppetlabs/ssh/\$\(touch\ /tmp/pwned\)'],
    "/etc/puppetlabs/it's!/key"                      => ["/etc/puppetlabs/it\\'s\\!/key", "/etc/puppetlabs/it\\'s\\!"],
  }.each do |path, (escaped, escaped_directory)|
    it "escapes a path that holds shell characters (#{path})" do
      allow_out_message
      stub_settings!({ path => 'private key file' })
      stub_commands!
      stub_download!(path)
      expect_upload(local_key).with_destination(staged).with_targets(['replica'])

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_names).to eq([mktemp_command, place_command(escaped, 0, escaped_directory), cleanup_command])
    end
  end

  # The contents move as a file. The tasks that would put them in a plan
  # variable or a task parameter are never called.
  it 'never reads a file into the plan' do
    stub_copy!
    expect_task('peadm::read_file').not_be_called
    expect_task('peadm::mkdir_p_file').not_be_called

    expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
  end

  it "prints no file's contents" do
    stub_copy!
    refuse_secrets!

    expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
  end

  # The local copy gets the file's own mode, at least 0600, in a directory that
  # download_file would otherwise create with the default mode. A file with
  # group or other read bits stays private because the directory is 0700.
  it "makes the Bolt project's downloads/code-manager-key directory private before it downloads a file" do
    stub_copy!
    FileUtils.mkdir_p(private_dir)
    File.chmod(0o755, private_dir)

    expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    expect(File.stat(private_dir).mode & 0o777).to eq(0o700)
  end

  # The task says which node group it read when it is not one named
  # 'PE Master', what a catalog that it could not use leaves for the operator
  # to copy, and a file that any user can read. The plan prints those notes
  # first, as peadm::migrate does.
  it "prints the task's notes" do
    stub_copy!
    note = 'The catalog that this node\'s agent cached, /opt/puppetlabs/puppet/cache/client_data/catalog/primary.json, does not exist, ' \
           'so the Code Manager settings that it used were not read.'
    stub_settings!(warnings: [note])
    expect_out_message.with_params("Warning: #{note}")

    expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
  end

  it 'says so and runs nothing when no setting names a file' do
    allow_out_message
    stub_settings!({})
    stub_commands!
    expect_out_message.with_params('No Code Manager private key or OAuth token file is named on primary (by r10k_private_key in the ' \
                                   'PE Master node group, or by a setting in its cached catalog), so none is copied to replica.')
    expect_out_message.with_params(message_containing('WARN')).not_be_called

    expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    expect(command_log).to be_empty
  end

  # The task's note says why the catalog was not read, and what to copy by
  # hand; this line must not claim that the catalog names nothing.
  it 'does not say that the catalog names nothing when it was not read' do
    allow_out_message
    note = "The catalog that this node's agent cached, /opt/puppetlabs/puppet/cache/client_data/catalog/primary.json, does not exist, " \
           'so the Code Manager settings that it used were not read.'
    stub_settings!({}, warnings: [note], catalog: nil)
    stub_commands!
    expect_out_message.with_params("Warning: #{note}")
    expect_out_message.with_params('No Code Manager private key or OAuth token file is named on primary (by r10k_private_key in the ' \
                                   "PE Master node group; the settings in primary's cached catalog were not read), so none is copied to replica.")

    expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    expect(command_log).to be_empty
  end

  # Each failure leaves the replica usable, so the plan carries on with a
  # warning that names the cause and says what to copy by hand.
  describe 'when something fails' do
    # A file that the task did not pass, such as a symbolic link, or a key
    # file that holds no key, is named with why, and the others are copied.
    it 'warns about each file the task did not pass, and copies the others' do
      problem = "the private key file /etc/puppetlabs/puppetserver/ssh/link.rsa named by git_private_key in the catalog: it is a symbolic link to #{key_path}"
      stub_copy!
      stub_settings!(not_copied: [problem])
      expect_out_message.with_params(message_containing(
                                       "WARN  Not copied from primary to replica: #{problem}.",
                                       'Code Manager deploys that use that file may fail on replica if it is promoted without it.',
                                       'Next: check that file on primary, or the setting that names it; if Code Manager there uses the file, ' \
                                       'copy it to the same path on replica, owned by pe-puppet with mode 0600.',
                                     ))
      expect_out_message.with_params("Copied the Code Manager private key file #{key_path} from primary to replica, owned by pe-puppet with mode 0600.")

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_names).to eq([mktemp_command, place_command, cleanup_command])
    end

    # The warning about each file is enough: there is something named.
    it 'does not say that nothing is named when the task passed no file' do
      allow_out_message
      stub_settings!({}, not_copied: ['the private key file named by git_private_key in the catalog: it is empty'])
      stub_commands!
      expect_out_message.with_params(message_containing('WARN  Not copied from primary to replica'))
      expect_out_message.with_params(message_containing('No Code Manager private key')).not_be_called

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_log).to be_empty
    end

    it "warns when the source's Code Manager settings cannot be read" do
      allow_out_message
      allow_task('peadm::get_code_manager_config').error_with('kind' => 'peadm/pe-master-group-missing',
                                                              'msg' => "The classifier at https://primary:4433/classifier-api/v1/groups has no 'PE Master' node group.")
      stub_commands!
      expect_out_message.with_params(message_containing(
                                       "WARN  Couldn't read the Code Manager settings on primary, so no Code Manager file was copied to replica",
                                       "has no 'PE Master' node group",
                                       'Code Manager deploys may fail on replica if it is promoted without the private key and OAuth token files that they use.',
                                       read_next,
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_log).to be_empty
    end

    # Not what files_only returns: nothing, no list of files or of files not
    # copied, or something else in them. Paths are checked again, as
    # peadm::migrate checks them, since the plan runs commands as root with
    # them.
    {
      'nothing' => {},
      'no files' => { 'not_copied' => [], 'catalog' => nil },
      'files that are not a Hash' => { 'files' => [], 'not_copied' => [], 'catalog' => nil },
      'a file that is not a key or token file' => { 'files' => { '/etc/x' => 'file' }, 'not_copied' => [], 'catalog' => nil },
      'an empty path' => { 'files' => { '' => 'private key file' }, 'not_copied' => [], 'catalog' => nil },
      'a relative path' => { 'files' => { 'keys/a.rsa' => 'private key file' }, 'not_copied' => [], 'catalog' => nil },
      "a path with a '..' segment" => { 'files' => { '/keys/../etc/shadow' => 'private key file' }, 'not_copied' => [], 'catalog' => nil },
      'a path with a line break' => { 'files' => { "/keys/a\nb.rsa" => 'private key file' }, 'not_copied' => [], 'catalog' => nil },
      'no list of files not copied' => { 'files' => {}, 'catalog' => nil },
      'a file not copied that is not text' => { 'files' => {}, 'not_copied' => [1], 'catalog' => nil },
      'no catalog' => { 'files' => {}, 'not_copied' => [] },
      'a catalog that is not text' => { 'files' => {}, 'not_copied' => [], 'catalog' => 1 },
      'notes that are not a list of text' => { 'files' => {}, 'not_copied' => [], 'catalog' => nil, 'warnings' => 'not a list' },
    }.each do |what, output|
      it "warns when the task's output has #{what}" do
        allow_out_message
        allow_task('peadm::get_code_manager_config').always_return(output)
        stub_commands!
        expect_out_message.with_params(message_containing(
                                         "WARN  Couldn't read the Code Manager settings on primary",
                                         'peadm::get_code_manager_config returned output in an unexpected form',
                                         read_next,
                                       ))
        refuse_secrets!
        refuse_copied!

        expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
        expect(command_log).to be_empty
      end
    end

    it "warns, and downloads nothing, when the Bolt project's downloads directory cannot be made private" do
      stub_copy!
      stub_settings!({ token_path => 'OAuth token file', key_path => 'private key file' })
      allow(FileUtils).to receive(:mkdir_p).and_call_original
      allow(FileUtils).to receive(:mkdir_p).with(private_dir, any_args).and_raise(Errno::EACCES, private_dir.to_s)
      expect_download(key_path).not_be_called
      expect_download(token_path).not_be_called
      expect_out_message.with_params(message_containing(
                                       "WARN  Couldn't copy the Code Manager files #{key_path}, #{token_path} from primary to replica (couldn't make the " \
                                       "Bolt project's downloads/code-manager-key directory private: Permission denied",
                                       'Code Manager deploys that use them may fail on replica if it is promoted without them.',
                                       'Next: copy them to the same paths on replica, owned by pe-puppet with mode 0600.',
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_log).to be_empty
    end

    it 'warns, and downloads nothing, when it cannot make the private directory on the target' do
      stub_copy!(mktemp_command => { stderr: "mktemp: failed to create directory via template: No space left on device\n", exit_code: 1 })
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing(
                                       "WARN  Couldn't copy the Code Manager files #{key_path} from primary to replica (couldn't make a private " \
                                       'directory on replica to upload them to: The command failed with exit code 1: mktemp: failed to create directory via ' \
                                       'template: No space left on device',
                                       'Next: copy them to the same paths on replica, owned by pe-puppet with mode 0600.',
                                     ))
      refuse_copied!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_names).to eq([mktemp_command])
    end

    # Its output goes into commands run as root, so it must be a plain path.
    ['', "/tmp/a b\n", "/tmp/x;rm -rf /\n", "tmp.abc\n", "/tmp\n", "/var/tmp/peadm-code-manager.AbC123xyz0\n", "/tmp/peadm-code-manager.AbC123xyz\n",
     "/tmp/peadm-code-manager.AbC123xyz01\n", "/tmp/peadm-code-manager.AbC123xy;0\n", "/tmp/peadm-code-manager.$(reboot)x\n",
     "/tmp/peadm-code-manager.AbC1/../..\n", "/tmp/peadm-code-manager.AbC123xyz0\n/etc\n"].each do |output|
      it "warns, and downloads nothing, when mktemp prints something else than a plain path (#{output.inspect})" do
        stub_copy!(mktemp_command => { stdout: output })
        expect_download(key_path).not_be_called
        expect_out_message.with_params(message_containing("couldn't make a private directory on replica to upload them to: mktemp printed unexpected output"))
        refuse_copied!

        expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
        expect(command_names).to eq([mktemp_command])
      end
    end

    # A failure with no output at all, such as a dropped connection, has no
    # stdout or merged_output.
    def connection_failed(_command)
      Bolt::Result.from_exception(Bolt::Target.new('replica'), Bolt::Error.new('connection refused', 'bolt/connect-error'), action: 'command')
    end

    it 'warns, and downloads nothing, when mktemp fails with no output' do
      allow_out_message
      stub_settings!
      allow_any_command.return do |targets:, command:, **_kwargs|
        command_log << [targets.map(&:name), command]
        Bolt::ResultSet.new(targets.map { |_target| connection_failed(command) })
      end
      expect_download(key_path).not_be_called
      expect_out_message.with_params(message_containing("couldn't make a private directory on replica to upload them to: connection refused"))
      refuse_copied!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_names).to eq([mktemp_command])
    end

    it 'warns, naming the directory, when it cannot be deleted and the command gave no output' do
      stub_copy!
      allow_command(cleanup_command).return do |targets:, **_kwargs|
        Bolt::ResultSet.new(targets.map { |_target| connection_failed(cleanup_command) })
      end
      expect_out_message.with_params(message_containing("WARN  Couldn't delete the directory #{staging} on replica", '(connection refused)',
                                                        "Next: delete #{staging} on replica."))

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    end

    # One file failing does not stop the others.
    it 'warns about a file it cannot copy and goes on to the next one' do
      stub_copy!
      stub_settings!({ token_path => 'OAuth token file', key_path => 'private key file' })
      allow_download(key_path).error_with('kind' => 'puppetlabs.tasks/download-error', 'msg' => "scp: #{key_path}: Permission denied")
      stub_download!(token_path, local_token)
      expect_out_message.with_params(message_containing(copy_failed, 'Permission denied', effect, copy_next))
      expect_out_message.with_params("Copied the Code Manager OAuth token file #{token_path} from primary to replica, owned by pe-puppet with mode 0600.")

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_names).to eq([mktemp_command, place_command(token_path, 1), cleanup_command])
    end

    # net-scp's error message is binary (ASCII-8BIT) text, and scp quotes the
    # path in it. Puppet can't put that next to a UTF-8 path that has a
    # non-ASCII character, so the message is sanitized first.
    it 'warns, and does not fail, when the upload fails with a binary error message for a path with a non-ASCII character' do
      path = '/etc/puppetlabs/puppetserver/ssh/clé.rsa'
      allow_out_message
      stub_settings!({ path => 'private key file' })
      stub_commands!
      stub_download!(path)
      allow_upload(local_key).error_with('kind' => 'puppetlabs.tasks/upload-error',
                                         'msg' => "SCP did not finish successfully (1): scp: #{staged}: No space left on device".b)
      expect_out_message.with_params(message_containing("WARN  Couldn't copy the Code Manager private key file #{path} from primary to replica",
                                                        'No space left on device'))
      refuse_copied!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    end

    # Bolt hands the plan a command's output as it came, valid UTF-8 or not (a
    # message in another locale). Stripping such text raises, which would fail
    # add_replica after the replica is provisioned, so it is sanitized first.
    it 'warns, and does not fail, when a failing command ends its output with a byte that is not valid UTF-8' do
      stub_copy!(place_command => { stderr: "chown: invalid user: caf\xE9\n", exit_code: 1 })
      expect_out_message.with_params(message_containing(copy_failed, 'chown: invalid user: caf?'))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(File.exist?(local_key)).to be(false)
    end

    it 'warns, and writes nothing to the target but the private directory, when the download fails' do
      stub_copy!
      allow_download(key_path).error_with('kind' => 'puppetlabs.tasks/connect-error', 'msg' => 'Failed to connect to primary: no route to host')
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       'Failed to connect to primary: no route to host',
                                       "A partial copy may be left in the Bolt project's downloads/code-manager-key directory: delete it.",
                                       effect,
                                       copy_next,
                                     ))
      # Nothing was written to the file's path, so the warning must not say it may have been.
      expect_out_message.with_params(message_containing('may already be on')).not_be_called
      expect_upload(local_key).not_be_called
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_names).to eq([mktemp_command, cleanup_command])
    end

    it 'warns, deletes the local copy and puts nothing in place, when the upload fails' do
      stub_copy!
      allow_upload(local_key).error_with('kind' => 'puppetlabs.tasks/connect-error', 'msg' => 'Failed to connect to replica: connection refused')
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       'Failed to connect to replica: connection refused',
                                       effect,
                                       copy_next,
                                     ))
      # Nothing was put at the file's path or in its directory.
      expect_out_message.with_params(message_containing('may already be on')).not_be_called
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_names).to eq([mktemp_command, cleanup_command])
      expect(File.exist?(local_key)).to be(false)
    end

    it "warns with the command's output and deletes the local copy when the file cannot be put in place" do
      stub_copy!(place_command => { stderr: 'mkdir: cannot create directory: Read-only file system', exit_code: 1 })
      expect_out_message.with_params(message_containing(
                                       copy_failed,
                                       'The command failed with exit code 1',
                                       'Read-only file system',
                                       'The file, or its directory, may already be on replica.',
                                       copy_next,
                                     ))
      refuse_secrets!
      refuse_copied!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      expect(command_names).to eq([mktemp_command, place_command, cleanup_command])
      expect(File.exist?(local_key)).to be(false)
    end

    # A copy whose move failed may still be in it.
    it 'warns, naming it, when the private directory on the target cannot be deleted' do
      stub_copy!(cleanup_command => { stderr: 'rm: cannot remove: Device or resource busy', exit_code: 1 })
      expect_out_message.with_params("Copied the Code Manager private key file #{key_path} from primary to replica, owned by pe-puppet with mode 0600.")
      expect_out_message.with_params(message_containing(
                                       "WARN  Couldn't delete the directory #{staging} on replica, which may hold a copy of a Code Manager file",
                                       'rm: cannot remove: Device or resource busy',
                                       "Next: delete #{staging} on replica.",
                                     ))

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    end

    # The file is on the target, but a secret is left on this machine, so the
    # warning says where. Deleting a directory fails (EISDIR or EPERM) whoever
    # runs this, so the stub hands the plan the download directory as the copy.
    def stub_undeletable_download!
      stub_download!(key_path, download_dir)
    end

    it 'warns, naming the local copy, when it cannot be deleted' do
      stub_copy!
      stub_undeletable_download!
      expect_out_message.with_params("Copied the Code Manager private key file #{key_path} from primary to replica, owned by pe-puppet with mode 0600.")
      expect_out_message.with_params(message_containing(
                                       "WARN  The Code Manager private key file #{key_path} was copied from primary to replica, but its copy #{download_dir} on this machine " \
                                       'could not be deleted',
                                       "Next: delete #{download_dir}.",
                                     ))
      refuse_secrets!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    end

    # The next download would first empty the downloads directory, outside
    # _catch_errors, and fail add_replica on the copy that could not be
    # deleted, so the plan stops and names the files it did not try.
    it 'stops, naming the files it did not try, when a copy on this machine cannot be deleted' do
      stub_copy!
      stub_settings!({ key_path => 'private key file', token_path => 'OAuth token file' })
      stub_undeletable_download!
      expect_download(token_path).not_be_called
      expect_out_message.with_params(message_containing(
                                       "WARN  Didn't copy the Code Manager files #{token_path} from primary to replica, as a copy on this machine could not be deleted.",
                                       'Next: copy them to the same paths on replica, owned by pe-puppet with mode 0600.',
                                     ))
      refuse_secrets!

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
      # The private directory on the target is still deleted.
      expect(command_names.last).to eq(cleanup_command)
    end

    it 'does not say it stopped when the copy that could not be deleted was the last one' do
      stub_copy!
      stub_undeletable_download!
      expect_out_message.with_params(message_containing("WARN  Didn't copy")).not_be_called

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    end

    # The worst case: the copy failed and the secret is still on this machine.
    it 'warns about both when the copy fails and the local copy cannot be deleted either' do
      stub_copy!(place_command => { stderr: 'chown: failed', exit_code: 1 })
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

      expect(run_plan('peadm::util::copy_code_manager_files', params)).to be_ok
    end
  end
end
