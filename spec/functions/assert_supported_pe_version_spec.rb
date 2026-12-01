# frozen_string_literal: true

require 'spec_helper'

describe 'peadm::assert_supported_pe_version' do
  context 'malformed PE versions' do
    it 'rejects a non-version string with a targeted error' do
      is_expected.to run.with_params('ubuntu').and_raise_error(Puppet::ParseError, %r{Unable\ to\ determine\ a\ valid\ PE\ version})
    end

    it 'rejects an empty string with a targeted error' do
      is_expected.to run.with_params('').and_raise_error(Puppet::ParseError, %r{Unable\ to\ determine\ a\ valid\ PE\ version})
    end

    it 'rejects undef (e.g. from a tarball filename with too few hyphen segments) with a targeted error' do
      is_expected.to run.with_params(nil).and_raise_error(Puppet::ParseError, %r{Unable\ to\ determine\ a\ valid\ PE\ version})
    end

    it 'includes tarball filename guidance in the error message' do
      is_expected.to run.with_params('ubuntu').and_raise_error(Puppet::ParseError, %r{tarball\ filename\ follows})
    end

    ['2021.7', '2021', '2021.7.9.1'].each do |bad_version|
      it "rejects a version-like but malformed string '#{bad_version}' with a targeted error" do
        is_expected.to run.with_params(bad_version).and_raise_error(Puppet::ParseError, %r{Unable\ to\ determine\ a\ valid\ PE\ version})
      end
    end

    it 'does not let permit_unsafe_versions bypass the malformed-version check' do
      is_expected.to run.with_params('ubuntu', true).and_raise_error(Puppet::ParseError, %r{Unable\ to\ determine\ a\ valid\ PE\ version})
    end
  end

  context 'invalid PE versions' do
    it 'rejects PE versions that are too new' do
      is_expected.to run.with_params('2035.0.0').and_raise_error(Puppet::ParseError, %r{This\ version\ of\ the})
    end

    it 'rejects PE versions that are too old' do
      is_expected.to run.with_params('2018.1.9').and_raise_error(Puppet::ParseError, %r{This\ version\ of\ the})
    end
  end

  context 'valid PE versions' do
    it 'accepts the minimum supported version' do
      is_expected.to run.with_params('2019.7.0').and_return({ 'supported' => true })
    end

    it 'accepts the newest supported version' do
      is_expected.to run.with_params('2025.1.0').and_return({ 'supported' => true })
    end

    it 'accepts a version in the middle' do
      is_expected.to run.with_params('2019.8.7').and_return({ 'supported' => true })
    end
  end

  context 'pre-release PE versions' do
    it 'accepts a release candidate build inside the supported range' do
      is_expected.to run.with_params('2023.8.14-rc2-6-gdb7ea47').and_return({ 'supported' => true })
    end

    it 'accepts a simple pre-release suffix inside the supported range' do
      is_expected.to run.with_params('2019.8.7-rc1').and_return({ 'supported' => true })
    end

    it 'rejects a pre-release build of a version that is too new' do
      is_expected.to run.with_params('2035.0.0-rc1').and_raise_error(Puppet::ParseError, %r{This\ version\ of\ the})
    end

    it 'rejects a pre-release build of a version that is too old' do
      is_expected.to run.with_params('2018.1.9-rc1').and_raise_error(Puppet::ParseError, %r{This\ version\ of\ the})
    end

    it 'accepts a pre-release build at the lower boundary' do
      is_expected.to run.with_params('2019.7.0-rc1').and_return({ 'supported' => true })
    end

    it 'accepts a pre-release build at the upper boundary' do
      is_expected.to run.with_params('2026.0.0-rc1').and_return({ 'supported' => true })
    end

    it 'rejects a pre-release build just above the upper boundary' do
      is_expected.to run.with_params('2026.1.0-rc1').and_raise_error(Puppet::ParseError, %r{This\ version\ of\ the})
    end

    it 'rejects a pre-release build just below the lower boundary' do
      is_expected.to run.with_params('2019.6.9-rc1').and_raise_error(Puppet::ParseError, %r{This\ version\ of\ the})
    end

    it 'reports an in-range pre-release as supported when unsafe versions are permitted' do
      is_expected.to run.with_params('2023.8.14-rc2-6-gdb7ea47', true).and_return({ 'supported' => true })
    end

    it 'reports an out-of-range pre-release as unsupported when unsafe versions are permitted' do
      is_expected.to run.with_params('2035.0.0-rc1', true).and_return({ 'supported' => false })
    end
  end

  context 'unsafe versions' do
    it 'accepts PE versions that are too old' do
      is_expected.to run.with_params('2018.1.0', true).and_return({ 'supported' => false })
    end

    it 'accepts PE versions that are too new' do
      is_expected.to run.with_params('2035.0.0', true).and_return({ 'supported' => false })
    end

    it 'accepts PE versions that are in the supported range' do
      is_expected.to run.with_params('2019.8.7', true).and_return({ 'supported' => true })
    end
  end
end
