require 'spec_helper'

describe 'peadm::util::sanitize_pg_pe_conf ' do
  # Include the BoltSpec library functions
  include BoltSpec::Plans

  let(:pe_conf_json) do
    JSON.parse File.read(File.expand_path(File.join(fixtures, 'plans', 'pe_conf.json')))
  end

  it 'Runs' do
    allow_any_out_message
    #  1) peadm::util::sanitize_pg_pe_conf  Runs
    # Failure/Error: expect(run_plan('peadm::util::sanitize_pg_pe_conf', 'targets' => 'foo,bar', 'primary_host' => 'pe-server-d8b317-0.us-west1-a.c.davidsand.internal')).to be_ok
    # expected `#<Bolt::PlanResult:0x00007fd37d94b8a0 @value=#<Bolt::PAL::PALError: undefined method `start_with?' for #<Hash:0x00007fd36e30b350>>, @status="failure">.ok?` to be truthy, got false
    pending('a lack of support for functions requires a workaround to be written')
    expect_task('peadm::read_file').always_return('content' => pe_conf_json)
    expect(run_plan('peadm::util::sanitize_pg_pe_conf', 'targets' => 'foo,bar', 'primary_host' => 'pe-server-d8b317-0.us-west1-a.c.davidsand.internal')).to be_ok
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
  end
end
