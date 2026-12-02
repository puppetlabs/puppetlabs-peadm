# frozen_string_literal: true

# @summary Deletes a file on the machine running Bolt, returning a failure as text instead of raising it.
Puppet::Functions.create_function(:'peadm::delete_local_file') do
  # Like Bolt's `file::delete`, but `file::delete` raises a plain Ruby error
  # (Errno::EACCES, for example). A plan's `catch_errors` only catches Bolt
  # errors, so it can't catch that: the plan ends in a `bolt/pal-error` and
  # skips whatever it still had to do. This function lets the plan report the
  # failure, and carry on, in its own way. A file that is already gone counts
  # as deleted.
  #
  # @param path The file to delete.
  # @return Nothing if the file is gone, or why it could not be deleted. The
  #   text names the path, which is no secret.
  dispatch :delete_local_file do
    required_param 'String[1]', :path
    return_type 'Variant[Undef, String[1]]'
  end

  def delete_local_file(path)
    File.delete(path)
    nil
  rescue Errno::ENOENT
    nil
  rescue SystemCallError => e
    e.message
  end
end
