# frozen_string_literal: true

require 'spec_helper'

describe 'peadm::pe_db_names' do
  # The databases every supported PE version has had for the life of this
  # function. Every other case is these plus whatever that release added.
  original = [
    'pe-activity',
    'pe-classifier',
    'pe-inventory',
    'pe-orchestrator',
    'pe-rbac',
  ]

  context 'PE versions older than 2023.8' do
    it 'returns only the original databases' do
      is_expected.to run.with_params('2021.7.9').and_return(original)
    end
  end

  context 'PE 2023.8 and later' do
    it 'adds the host-action-collector database' do
      is_expected.to run.with_params('2023.8.0').and_return(original + ['pe-hac'])
    end
  end

  context 'pre-release PE builds' do
    it 'treats an RC build as its release version' do
      is_expected.to run.with_params('2023.8.14-rc2-6-gdb7ea47').and_return(original + ['pe-hac'])
    end

    it 'does not treat an RC of an earlier release as the later release' do
      is_expected.to run.with_params('2025.2.9-rc1').and_return(original + ['pe-hac', 'pe-patching'])
    end

    # An RC is treated as its release version: it gets the database list of the
    # release it is a candidate for, at every threshold in the function.
    it 'gives a 2025.0.0 RC the patching database' do
      is_expected.to run.with_params('2025.0.0-rc1').and_return(original + ['pe-hac', 'pe-patching'])
    end

    it 'gives a 2025.3.0 RC the infra-assistant database' do
      is_expected.to run.with_params('2025.3.0-rc1').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant'],
      )
    end

    it 'gives a 2025.6.0 RC the workflow database' do
      is_expected.to run.with_params('2025.6.0-rc1').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow'],
      )
    end

    it 'gives a 2025.11.0 RC the certificate authority database' do
      is_expected.to run.with_params('2025.11.0-rc1').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-ca'],
      )
    end

    it 'gives a 2026.0.0 RC the code-manager database' do
      is_expected.to run.with_params('2026.0.0-rc1').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-ca', 'pe-code-manager'],
      )
    end

    it 'does not give a 2025.10.9 RC the certificate authority database' do
      is_expected.to run.with_params('2025.10.9-rc1').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow'],
      )
    end

    it 'does not give a 2025.5.9 RC the workflow database' do
      is_expected.to run.with_params('2025.5.9-rc1').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant'],
      )
    end
  end

  context 'PE 2025.0 and later' do
    it 'adds the patching database' do
      is_expected.to run.with_params('2025.0.0').and_return(original + ['pe-hac', 'pe-patching'])
    end
  end

  context 'PE 2025.3 and later' do
    it 'adds the infra-assistant database' do
      is_expected.to run.with_params('2025.3.0').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant'],
      )
    end
  end

  context 'PE 2025.6 and later' do
    it 'adds the workflow database' do
      is_expected.to run.with_params('2025.6.0').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow'],
      )
    end

    it 'does not add the CA database to the release just before it' do
      is_expected.to run.with_params('2025.10.0').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow'],
      )
    end
  end

  context 'PE 2025.11 and later' do
    it 'adds the CA database' do
      is_expected.to run.with_params('2025.11.0').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-ca'],
      )
    end

    it 'still returns the 2025.11 set for a later 2025.x release' do
      is_expected.to run.with_params('2025.12.0').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-ca'],
      )
    end
  end

  context 'PE 2026.0 and later' do
    it 'adds the code-manager database, keeping the CA database' do
      is_expected.to run.with_params('2026.0.0').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-ca', 'pe-code-manager'],
      )
    end

    # Every branch in this function is an open-ended SemVerRange, so a 2026.x
    # version satisfies '>= 2025.11.0' and '>= 2025.6.0' too. If the 2026 case
    # is not matched first, 2026 silently falls through to an older set and
    # loses 'pe-code-manager'.
    it 'does not fall through to an older set on a later 2026 release' do
      is_expected.to run.with_params('2026.4.0').and_return(
        original + ['pe-hac', 'pe-patching', 'pe-infra-assistant', 'pe-workflow', 'pe-ca', 'pe-code-manager'],
      )
    end
  end
end
