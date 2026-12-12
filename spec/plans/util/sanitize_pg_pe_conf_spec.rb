require 'spec_helper'

describe 'peadm::util::sanitize_pg_pe_conf ' do
  # Include the BoltSpec library functions
  include BoltSpec::Plans

  let(:pe_conf_json) do
    JSON.parse File.read(File.expand_path(File.join(fixtures, 'plans', 'pe_conf.json')))
  end

  # The task returns pe.conf as a JSON string; the plan adds the primary and
  # database hosts, uploads it back, and logs only the node, not pe.conf
  # (which can hold credentials).
  it 'merges the primary and database hosts into the pe.conf it read' do
    expect_out_message.with_params('Sanitizing pe.conf on db1')
    expect_task('peadm::read_file').always_return('content' => '{"foo":"bar"}')
    uploaded = nil
    allow_any_upload.return do |targets:, source:, destination:, **|
      uploaded = JSON.parse(File.read(source))
      expect(destination).to eq('/etc/puppetlabs/enterprise/conf.d/pe.conf')
      Bolt::ResultSet.new(targets.map { |t| Bolt::Result.new(t, value: {}) })
    end

    expect(run_plan('peadm::util::sanitize_pg_pe_conf', 'targets' => 'db1', 'primary_host' => 'primary')).to be_ok
    expect(uploaded).to eq('foo' => 'bar',
                           'puppet_enterprise::puppet_master_host' => 'primary',
                           'puppet_enterprise::puppetdb_database_host' => 'db1')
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
end
