# frozen_string_literal: true

require 'spec_helper'

# peadm::app_db_secret_services maps the app database options whose data is
# encrypted with a service's secret keys to that service (PE-47071).
describe 'peadm::app_db_secret_services' do
  let(:mapping) { subject.execute }

  it 'maps each such app database option to its service' do
    is_expected.to run.and_return({ 'infra-assistant' => 'infra-assistant', 'patching' => 'patching-service', 'workflow' => 'workflow-service' })
  end

  it 'only names services that peadm::secret_key_services lists' do
    services = File.read(File.expand_path('../../functions/secret_key_services.pp', __dir__))
    mapping.each_value { |service| expect(services).to include("'#{service}'") }
  end

  it 'only names options that peadm::app_db_opts can return' do
    options = ['inventory', 'hac', 'patching', 'infra-assistant', 'workflow', 'code-manager']
    expect(options).to include(*mapping.keys)
  end
end
