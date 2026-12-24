# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'tmpdir'
require 'fileutils'

# PE-49478: peadm_spec::install_test_cluster makes up the console admin password when it is given
# an empty one. PE's password policy (the password_minimum_length and *_required console settings)
# wants at least 12 characters with a digit, an uppercase letter, a lowercase letter and a special
# character, and RBAC refuses anything else late in the install. A bare 30-character draw misses
# the digit about 3 times in 100, so the task draws again until every class is there.
#
# Only the digit rule is missed often enough for a sample of real draws to notice (the other
# classes about 1 time in 20,000), so the rules and the attempt limit are pinned with a stand-in
# `tr` that returns scripted draws, the way code_manager_spec.rb stubs commands. A sample of real
# draws stays on top as a smoke test.
describe 'peadm_spec::generate_console_password' do
  let(:script) { File.expand_path('../../acceptance/peadm_spec/tasks/generate_console_password.sh', __dir__) }

  # The characters the generator may emit: letters, digits and 30 punctuation characters. '$' and a
  # backslash are not in it (the task says why), and pinning the exact set stops either creeping in.
  let(:alphabet) do
    (('A'..'Z').to_a + ('a'..'z').to_a + ('0'..'9').to_a + '!"#%&\'()*+,-./:;<=>?@[]^_`{|}~'.chars).freeze
  end

  def run_script(env = {})
    Open3.capture3(env, 'bash', script)
  end

  def generate
    stdout, stderr, status = run_script
    raise "generator failed (#{status.exitstatus}): #{stderr}" unless status.success?

    stdout
  end

  context 'with the real tr' do
    it 'prints the password alone on one line' do
      expect(generate).to match(%r{\A[^\n]{30}\n\z})
    end

    it 'meets the policy and stays inside the alphabet on every one of 200 runs' do
      passwords = Array.new(200) { generate.chomp }

      # Counts only, so a failure does not print the generated passwords.
      violations = {
        'not 30 characters'    => passwords.reject { |p| p.length == 30 },
        'no digit'             => passwords.grep_v(%r{[0-9]}),
        'no uppercase letter'  => passwords.grep_v(%r{[A-Z]}),
        'no lowercase letter'  => passwords.grep_v(%r{[a-z]}),
        'no special character' => passwords.grep_v(%r{[^A-Za-z0-9]}),
        'outside the alphabet' => passwords.reject { |p| p.each_char.all? { |c| alphabet.include?(c) } },
      }.transform_values(&:size).select { |_, count| count.positive? }

      expect(violations).to eq({})
    end
  end

  context 'with a tr that returns scripted draws' do
    let(:stub_dir) { Dir.mktmpdir('generate_console_password_spec') }
    let(:good) { 'Valid-Passw0rd-Valid-Passw0rd-' }

    after(:each) { FileUtils.remove_entry(stub_dir) }

    # Puts a `tr` first on PATH that prints the next line of `draws` on each call and keeps
    # printing the last one once they run out. It counts its calls in the file `calls`.
    def stub_tr(draws)
      File.write(File.join(stub_dir, 'draws'), draws.map { |draw| "#{draw}\n" }.join)
      File.write(File.join(stub_dir, 'calls'), "0\n")
      tr = File.join(stub_dir, 'tr')
      File.write(tr, <<~SH)
        #!/bin/sh
        n=$(( $(cat '#{stub_dir}/calls') + 1 ))
        echo "$n" > '#{stub_dir}/calls'
        d=$(sed -n "${n}p" '#{stub_dir}/draws')
        [ -n "$d" ] || d=$(tail -n 1 '#{stub_dir}/draws')
        printf '%s' "$d"
      SH
      FileUtils.chmod(0o755, tr)
    end

    def run_with_stub
      run_script('PATH' => "#{stub_dir}:#{ENV.fetch('PATH')}")
    end

    def tr_calls
      File.read(File.join(stub_dir, 'calls')).to_i
    end

    # Each draw below breaks exactly one rule.
    {
      'no digit'             => 'Abcdefghijklmnopqrstuvwxyz!abc',
      'no uppercase letter'  => 'abcdefghijklmnopqrstuvwxyz12!4',
      'no lowercase letter'  => 'ABCDEFGHIJKLMNOPQRSTUVWXYZ12!4',
      'no special character' => 'Abcdefghijklmnopqrstuvwxyz1234',
      'only 29 characters'   => 'Abcdefghijklmnopqrstuvwxyz1!a',
      'a backslash'          => 'Abcdefghijklmnopqrstuvwxyz1!\\a',
      'a dollar sign'        => 'Abcdefghijklmnopqrstuvwxyz1!$a',
    }.each do |reason, draw|
      it "draws again when a draw has #{reason}" do
        stub_tr([draw, good])
        stdout, _stderr, status = run_with_stub

        expect(status).to be_success
        expect(stdout).to eq("#{good}\n")
        expect(tr_calls).to eq(2)
      end
    end

    it 'takes the first draw when it meets the policy' do
      stub_tr([good])
      stdout, _stderr, status = run_with_stub

      expect(status).to be_success
      expect(stdout).to eq("#{good}\n")
      expect(tr_calls).to eq(1)
    end

    it 'gives up with an error when tr never returns a usable draw' do
      stub_tr([''])
      stdout, stderr, status = run_with_stub

      expect(status.exitstatus).to eq(1)
      expect(stdout).to be_empty
      expect(stderr).to match(%r{no 30-character draw met the policy after 100 attempts})
      expect(tr_calls).to eq(100)
    end
  end
end
