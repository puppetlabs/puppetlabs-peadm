# frozen_string_literal: true

# Deletes a file on the machine running Bolt, like Bolt's `file::delete`, but
# returns a failure as text instead of raising it.
#
# `file::delete` raises a plain Ruby error (Errno::EACCES, for example). A
# plan's `catch_errors` only catches Bolt errors, so it can't catch that: the
# plan ends in a `bolt/pal-error` and skips whatever it still had to do. This
# function lets the plan report the failure, and carry on, in its own way.
#
# A file that is already gone counts as deleted.
#
# @param path The file to delete.
# @return [Optional[String]] Nothing if the file is gone, or why it could not
#   be deleted. The text names the path, which is no secret.
Puppet::Functions.create_function(:'peadm::delete_local_file') do
  dispatch :delete_local_file do
    required_param 'String[1]', :path
    return_type 'Optional[String]'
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
