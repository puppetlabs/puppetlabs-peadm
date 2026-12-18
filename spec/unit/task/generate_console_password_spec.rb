require 'spec_helper'
require 'open3'

# PE-49478: peadm_spec::install_test_cluster generates the console admin password
# itself when it is given an empty one. PE's default password policy (puppet_enterprise
# class: password_minimum_length 12, plus at least one number, one uppercase letter, one
# lowercase letter and one special character) rejects a password that misses any of those,
# and drawing 30 characters at random with `tr -dc` misses the number about 3 times in 100.
describe 'peadm_spec::generate_console_password' do
  let(:script) { File.expand_path('../../acceptance/peadm_spec/tasks/generate_console_password.sh', __dir__) }

  # The characters the generator may emit: letters, digits and 30 punctuation characters.
  # '$' is left out because the PE installer interpolates the password inside a
  # double-quoted Puppet string. A backslash is left out too: the `\]` in the generator's
  # `tr` set is an escaped ']', so tr never emits one. Pinning the exact set stops either
  # from creeping in.
  let(:alphabet) do
    (('A'..'Z').to_a + ('a'..'z').to_a + ('0'..'9').to_a + '!"#%&\'()*+,-./:;<=>?@[]^_`{|}~'.chars).freeze
  end

  def generate
    stdout, stderr, status = Open3.capture3('bash', script)
    raise "generator failed (#{status.exitstatus}): #{stderr}" unless status.success?

    stdout
  end

  it 'prints the password alone on one line' do
    expect(generate).to match(%r{\A[^\n]{30}\n\z})
  end

  it 'never returns a password that PE would reject, over 500 runs' do
    passwords = Array.new(500) { generate.chomp }

    # Counts only, so a failure does not print the generated passwords.
    violations = {
      'not 30 characters'      => passwords.reject { |p| p.length == 30 },
      'no digit'               => passwords.grep_v(%r{[0-9]}),
      'no uppercase letter'    => passwords.grep_v(%r{[A-Z]}),
      'no lowercase letter'    => passwords.grep_v(%r{[a-z]}),
      'no special character'   => passwords.grep_v(%r{[^A-Za-z0-9]}),
      'outside the alphabet'   => passwords.reject { |p| p.each_char.all? { |c| alphabet.include?(c) } },
    }.transform_values(&:size).select { |_, count| count.positive? }

    expect(violations).to eq({})
  end
end
