# @api private
#
# @summary The content of a file read with the peadm::read_file task, or fail
#   the plan with a message that names the file and the node.
#
# peadm::read_file succeeds even when the file is missing, unreadable or not a
# regular file: it returns `content => undef` and an `error`. Callers that use
# the content directly then fail with an unclear type or parse error
# (PE-48666). If the file exists but can't be read or decoded, the task itself
# fails, so run_task stops the plan before this function is reached.
#
# An empty (or whitespace-only) file also fails: none of the files read this
# way is usable empty, and an empty pe_version or pe_build, for example after
# an interrupted install, would otherwise pass an empty version on and fail
# later with an unclear error. It uses the same kind, peadm/file-not-readable,
# as a missing file, with a message that says the file is empty.
#
# @param result
#   The peadm::read_file result for one target.
# @param path
#   The path that was read.
# @param hint
#   What the operator should check, e.g. that PE is installed on the node.
#
# @return [String] The file's content, which is never empty or only whitespace.
function peadm::read_file_content(
  Result $result,
  String $path,
  String $hint,
) >> String {
  $certname = $result.target.peadm::certname()
  $details = { 'path' => $path, 'target' => $certname }
  $content = $result.value['content']
  if $content =~ String and !$content.strip.empty {
    $content
  } elsif $content =~ String {
    fail_plan("${path} on ${certname} is empty or contains only whitespace. ${hint}", 'peadm/file-not-readable', $details)
  } else {
    # The task returns error as a string, but don't depend on that, and don't
    # print an empty reason.
    $error = $result.value['error']
    $reason = if $error =~ String[1] { $error } else { 'no content returned' }
    fail_plan("Could not read ${path} on ${certname}: ${reason}. ${hint}", 'peadm/file-not-readable', $details)
  }
}
