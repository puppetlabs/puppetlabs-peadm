require 'spec_helper'
require 'open3'
require 'tmpdir'
require 'fileutils'

describe 'peadm::util::ca_backend' do
  include BoltSpec::Plans

  let(:dir) { Dir.mktmpdir('peadm-ca-backend') }

  after(:each) { FileUtils.remove_entry(dir) }

  # Runs the plan against `bootstrap_cfg`, executing its command for real
  # under /bin/sh, and returns the plan result.
  def run_probe(bootstrap_cfg)
    allow_out_message
    allow_any_command.return do |targets:, command:, **|
      stdout, stderr, status = Open3.capture3('/bin/sh', '-c', command)
      results = targets.map do |target|
        if status.success?
          Bolt::Result.new(target, value: { 'stdout' => stdout, 'stderr' => stderr, 'exit_code' => 0 })
        else
          Bolt::Result.new(target, value: { 'stdout' => stdout, 'stderr' => stderr, 'exit_code' => status.exitstatus },
                                   error: { 'msg' => "The command failed with exit code #{status.exitstatus}",
                                            'kind' => 'puppetlabs.tasks/command-error' })
        end
      end
      Bolt::ResultSet.new(results)
    end
    run_plan('peadm::util::ca_backend', 'target' => 'primary', 'bootstrap_cfg' => bootstrap_cfg)
  end

  def bootstrap_cfg(content)
    path = File.join(dir, 'bootstrap.cfg')
    File.write(path, content)
    path
  end

  other_line = 'puppetlabs.services.config.puppet-server-config-service/jruby-puppet-pooled-service'
  database_line = 'puppetlabs.services.ca.database-storage-service/database-storage-service'
  {
    'loads database-storage-service' => [[other_line, database_line], 'database'],
    'loads it with leading whitespace' => [[other_line, "  \t#{database_line}"], 'database'],
    'has it commented out' => [[other_line, "# #{database_line}"], 'filesystem'],
    'has it commented out with leading whitespace' => [[other_line, "  # #{database_line}"], 'filesystem'],
    'does not mention it' => [[other_line, 'puppetlabs.services.ca.certificate-authority-service/certificate-authority-service'], 'filesystem'],
    'is empty' => [[], 'filesystem'],
  }.each do |description, (lines, expected)|
    it "reports #{expected} when bootstrap.cfg #{description}" do
      result = run_probe(bootstrap_cfg(lines.join("\n")))
      expect(result).to be_ok
      expect(result.value).to eq(expected)
    end
  end

  it 'fails when bootstrap.cfg does not exist' do
    result = run_probe(File.join(dir, 'missing.cfg'))
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('bolt/run-failure')
    expect(result.value.details['result_set'].first.value['stderr']).to include('Cannot read')
  end

  it 'fails when bootstrap.cfg cannot be read' do
    skip 'root can read a mode 0000 file' if Process.uid.zero?
    path = bootstrap_cfg('puppetlabs.services.ca.database-storage-service/database-storage-service')
    File.chmod(0o000, path)
    result = run_probe(path)
    expect(result).not_to be_ok
    expect(result.value.kind).to eq('bolt/run-failure')
    expect(result.value.details['result_set'].first.value['stderr']).to include('Cannot read')
  end

  # Anything but exactly 'database' or 'filesystem' (a login banner, an
  # empty result) must stop the plan rather than read as 'filesystem'.
  ['', "Welcome to primary\ndatabase\n", "Database\n"].each do |stdout|
    it "fails when the check prints #{stdout.inspect}" do
      allow_out_message
      allow_any_command.always_return('stdout' => stdout)
      result = run_plan('peadm::util::ca_backend', 'target' => 'primary')
      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/ca-backend-unknown')
    end
  end

  it 'checks /etc/puppetlabs/puppetserver/bootstrap.cfg by default and logs the backend' do
    expect_out_message.with_params('# CA storage backend: database')
    allow_any_command.return do |targets:, command:, **|
      expect(command).to include('/etc/puppetlabs/puppetserver/bootstrap.cfg')
      Bolt::ResultSet.new(targets.map { |t| Bolt::Result.new(t, value: { 'stdout' => "database\n" }) })
    end
    expect(run_plan('peadm::util::ca_backend', 'target' => 'primary').value).to eq('database')
  end
end
