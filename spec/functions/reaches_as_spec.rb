# frozen_string_literal: true

require 'spec_helper'

describe 'peadm::reaches_as' do
  include BoltSpec::BoltContext
  around(:each) do |example|
    in_bolt_context do
      example.run
    end
  end

  let(:target) { inventory.get_target('new.example.com') }

  it 'is true for the name of the target' do
    is_expected.to run.with_params('new.example.com', target).and_return(true)
  end

  # Bolt looks names up case-sensitively, while == on Strings ignores case.
  it 'is false for a name that differs only in case' do
    is_expected.to run.with_params('New.example.com', target).and_return(false)
  end

  it 'is false for another name' do
    is_expected.to run.with_params('other.example.com', target).and_return(false)
  end
end
