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
# @param result
#   The peadm::read_file result for one target.
# @param path
#   The path that was read.
# @param hint
#   What the operator should check, e.g. that PE is installed on the node.
#
# @return [String] The file's content.
function peadm::read_file_content(
  Result $result,
  String $path,
  String $hint,
) >> String {
  $content = $result.value['content']
  if $content =~ String {
    $content
  } else {
    $reason = $result.value['error'] ? {
      undef   => 'no content returned',
      default => $result.value['error'],
    }
    fail_plan(
      "Could not read ${path} on ${result.target.peadm::certname()}: ${reason}. ${hint}",
      'peadm/file-not-readable',
      { 'path' => $path, 'target' => $result.target.peadm::certname() },
    )
  }
}
