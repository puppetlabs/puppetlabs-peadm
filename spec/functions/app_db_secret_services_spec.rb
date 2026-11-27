# frozen_string_literal: true

require 'spec_helper'

# peadm::app_db_secret_services maps the app database options whose data is
# encrypted with a service's secret keys to that service (PE-47071).
describe 'peadm::app_db_secret_services' do
  let(:mapping) { subject.execute }

  it 'maps each such app database option to its service' do
    is_expected.to run.and_return({ 'infra-assistant' => 'infra-assistant', 'patching' => 'patching-service', 'workflow' => 'workflow-service' })
  end

  # every service in secret_key_services other than the two with their own handling must be mapped,
  # or the keys of its database would silently be left out of migration and custom backups
  it 'maps exactly the services of peadm::secret_key_services that have no handling of their own' do
    services = call_function('peadm::secret_key_services')
    expect(mapping.values).to match_array(services - ['console-services', 'orchestration-services'])
  end

  it 'only names options that peadm::app_db_opts can return' do
    options = call_function('peadm::app_db_opts', '9999.0.0')
    expect(options).to include(*mapping.keys)
  end
end
