# frozen_string_literal: true

require 'fileutils'

# @summary Makes a directory under the Bolt project's downloads directory that only the user running Bolt can enter.
Puppet::Functions.create_function(:'peadm::private_download_dir') do
  # download_file writes to <project>/downloads/<destination>/<target>/. It
  # creates those directories with the default mode, and the local copy gets
  # the source file's mode (at least 0600), so a secret with group or other
  # read bits could be read by other users of this machine. Call this with the
  # same destination first: download_file only empties an existing directory,
  # it does not recreate it, so everything under it stays private.
  #
  # The mode bits are POSIX permissions: on Windows they don't change who can
  # read the directory.
  #
  # @param destination The destination directory given to download_file: one
  #   plain directory name, so only a directory under downloads/ is touched.
  # @return Nothing when the directory is ready, or why it could not be made
  #   private. The text names the path, which is no secret.
  dispatch :private_download_dir do
    required_param 'Pattern[/\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z/]', :destination
    return_type 'Variant[Undef, String[1]]'
  end

  def private_download_dir(destination)
    dir = Puppet.lookup(:bolt_project).downloads + destination
    FileUtils.mkdir_p(dir, mode: 0o700)
    # mkdir_p leaves an existing directory's mode as it is.
    File.chmod(0o700, dir)
    nil
  rescue SystemCallError => e
    e.message
  end
end
