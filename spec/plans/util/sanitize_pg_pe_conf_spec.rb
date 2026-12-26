require 'spec_helper'

describe 'peadm::util::sanitize_pg_pe_conf ' do
  # Include the BoltSpec library functions
  include BoltSpec::Plans

  # The task returns pe.conf as a JSON string; the plan adds the primary and
  # database hosts, uploads it back, and logs only the node, not pe.conf
  # (which can hold credentials).
  it 'merges the primary and database hosts into the pe.conf it read' do
    # An out::message stub only proves its own message was sent; BoltSpec
    # ignores other messages. Record them all to prove pe.conf isn't logged.
    messages = []
    allow(executor).to receive(:publish_event).and_wrap_original do |original, event|
      messages << event[:message] if event[:type] == :message
      original.call(event)
    end
    allow_any_out_message
    expect_task('peadm::read_file').always_return('content' => '{"foo":"bar","db_password":"s3cret"}')
    uploaded = nil
    allow_any_upload.return do |targets:, source:, destination:, **|
      uploaded = JSON.parse(File.read(source))
      # Back to the node it was read from, never the primary.
      expect(targets.map(&:name)).to eq(['db1'])
      expect(destination).to eq('/etc/puppetlabs/enterprise/conf.d/pe.conf')
      Bolt::ResultSet.new(targets.map { |t| Bolt::Result.new(t, value: {}) })
    end

    expect(run_plan('peadm::util::sanitize_pg_pe_conf', 'targets' => 'db1', 'primary_host' => 'primary')).to be_ok
    expect(uploaded).to eq('foo' => 'bar',
                           'db_password' => 's3cret',
                           'puppet_enterprise::puppet_master_host' => 'primary',
                           'puppet_enterprise::puppetdb_database_host' => 'db1')
    expect(messages).to eq(['Sanitizing pe.conf on db1'])
  end

  # PE-48666: a node without pe.conf (not a PE-PostgreSQL server, or PE not
  # installed) must fail naming the file and the node, not with a JSON parse
  # error.
  it 'fails naming the file and the node when pe.conf cannot be read' do
    allow_any_out_message
    expect_task('peadm::read_file').always_return({ 'content' => nil, 'error' => 'File does not exist or is not readable' })

    result = run_plan('peadm::util::sanitize_pg_pe_conf', 'targets' => 'db1', 'primary_host' => 'primary')

    expect(result).not_to be_ok
    expect(result.value.kind).to eq('peadm/file-not-readable')
    expect(result.value.msg).to start_with('Could not read /etc/puppetlabs/enterprise/conf.d/pe.conf on db1: File does not exist or is not readable.')
    expect(result.value.msg).to include('PE-PostgreSQL')
    expect(result.value.details).to include('path' => '/etc/puppetlabs/enterprise/conf.d/pe.conf', 'target' => 'db1')
  end

  # An empty pe.conf (e.g. after an interrupted install) reads successfully
  # but has nothing to update; it must fail naming the file, writing nothing.
  ['', " \n"].each do |content|
    it "fails naming the file and the node when pe.conf is empty (#{content.inspect})" do
      allow_any_out_message
      expect_task('peadm::read_file').always_return('content' => content)
      expect_upload('/etc/puppetlabs/enterprise/conf.d/pe.conf').not_be_called

      result = run_plan('peadm::util::sanitize_pg_pe_conf', 'targets' => 'db1', 'primary_host' => 'primary')

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/file-not-readable')
      expect(result.value.msg).to start_with('/etc/puppetlabs/enterprise/conf.d/pe.conf on db1 is empty or contains only whitespace. Check that')
      expect(result.value.details).to include('path' => '/etc/puppetlabs/enterprise/conf.d/pe.conf', 'target' => 'db1')
    end
  end

  # pe.conf can hold credentials, and a JSON parse error can quote the text
  # it could not parse, so a corrupt pe.conf must fail without echoing it. A
  # JSON value that is not an object can't be merged either.
  ['{"db_password":"s3cret"', '["s3cret"]', 'null'].each do |content|
    it "fails without echoing pe.conf when it is not a JSON object (#{content})" do
      allow_any_out_message
      expect_task('peadm::read_file').always_return('content' => content)
      expect_upload('/etc/puppetlabs/enterprise/conf.d/pe.conf').not_be_called

      result = run_plan('peadm::util::sanitize_pg_pe_conf', 'targets' => 'db1', 'primary_host' => 'primary')

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/pe-conf-invalid')
      expect(result.value.msg).to eq('/etc/puppetlabs/enterprise/conf.d/pe.conf on db1 is not a JSON object, so it cannot be updated. ' \
                                     'Check the file on that node; it is not shown here because it can hold credentials.')
      expect(result.value.details).to include('path' => '/etc/puppetlabs/enterprise/conf.d/pe.conf', 'target' => 'db1')
    end
  end

  # The task's error is a string, but the function must not depend on that,
  # nor print an empty one.
  [{ 'nested' => 'value' }, ''].each do |error|
    it "does not print an error value that is not a non-empty string (#{error.inspect})" do
      allow_any_out_message
      expect_task('peadm::read_file').always_return('content' => nil, 'error' => error)

      result = run_plan('peadm::util::sanitize_pg_pe_conf', 'targets' => 'db1', 'primary_host' => 'primary')

      expect(result).not_to be_ok
      expect(result.value.kind).to eq('peadm/file-not-readable')
      expect(result.value.msg).to start_with('Could not read /etc/puppetlabs/enterprise/conf.d/pe.conf on db1: no content returned.')
    end
  end
end
