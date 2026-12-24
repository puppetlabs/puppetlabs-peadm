# @api private
#
# @summary The output of a command or task result as one valid UTF-8 line
#   without colour codes, for matching or for an error message.
#
# Bolt's error message for a failed command or task is only "The command (or
# task) failed with exit code N"; the reason is in the output. A command's
# output is in `stdout` and `stderr`, a task's in `_output` (its stdout; Bolt
# puts a failed task's stderr in the error message only when stdout is empty).
#
# @param result
#   A command or task result.
# @param tail
#   When given, return the last this many characters of the output, prefixed
#   with "..." when cut, and Bolt's error message when there is no output (a
#   connection failure, or a task that printed nothing). When the cut drops
#   the first "Error:" message (a Puppet run reports it before many lines of
#   skipped resources), that message comes first.
#
# @return [String] The cleaned-up output.
function peadm::result_output(
  Result                $result,
  Optional[Integer[1]]  $tail = undef,
) >> String {
  $value = $result.value
  $raw = peadm::sanitize_log_text("${value['stdout']} ${value['stderr']} ${value['_output']}", 1048576)
  $output = regsubst($raw, /\e\[[0-9;]*m/, '', 'G').strip

  if $tail =~ Undef {
    $output
  } elsif $output.empty {
    $result.error ? {
      undef   => '',
      default => $result.error.message,
    }
  } elsif $output.length > $tail {
    $end = $output[-$tail, $tail]
    # The first error message (at the start or after a space, not inside a
    # word such as "SSLError:"), up to the next Puppet log level or cut at 300
    # characters.
    $first_error = $output.match(/(?<=\A| )Error: (?:(?! (?:Debug|Info|Notice|Warning|Error): ).){1,300}/)
    if $first_error =~ Undef {
      "...${end}"
    } elsif $first_error[0] in $end {
      "...${end}"
    } else {
      "${first_error[0]} ...${end}"
    }
  } else {
    $output
  }
}
