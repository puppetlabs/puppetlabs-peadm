# @api private
# @summary Copies the Code Manager deploy key from one PE server to another.
# @param source_host The PE server that has the key: the primary.
# @param target_host The PE server to copy it to: the new replica.
plan peadm::util::copy_deploy_key(
  Peadm::SingleTargetSpec $source_host,
  Peadm::SingleTargetSpec $target_host,
) {
  # Reads the key's path (the r10k_private_key of the source's PE Master node
  # group) and copies that file to the same path on the target, with the same
  # owner, group and mode it has on the source. Does nothing, and says why, if
  # the source has no key or the file isn't there.
  #
  # The key is a secret. It moves as a file (downloaded through the Bolt
  # project's downloads directory, then uploaded, then the local copy is
  # deleted), never as a plan variable or a task result, and nothing the plan
  # prints holds its contents or the remote URL.
  #
  # The target is already a working server when this runs, so a failure is a
  # warning, not a failed plan: the plan prints what to copy by hand
  # (documentation/decisions/0001-failures-that-may-end-with-warnings.md, row 20).
  # Errors that Bolt raises itself, outside _catch_errors, still fail it.
  $source_target = peadm::get_targets($source_host, 1)
  $target_target = peadm::get_targets($target_host, 1)
  $source_name   = $source_target.peadm::certname()
  $target_name   = $target_target.peadm::certname()

  $effect = "Code Manager deploys over SSH may fail on ${target_name} if it is promoted without the key."
  # When the key's path isn't known there is nothing more exact to say.
  $unknown_next = "Next: if ${source_name} has an r10k_private_key set, copy that file to ${target_name} at the same path, with the same owner, group and mode."

  $read = run_task('peadm::get_code_manager_config', $source_target, '_catch_errors' => true).first
  # Bolt wraps _sensitive in Sensitive when it parses real task output; unwrap
  # also accepts a plain value.
  $read_error = if !$read.ok {
    $read.error.message
  } elsif $read['_sensitive'].unwrap !~ Struct[{ 'settings' => Hash }] {
    'peadm::get_code_manager_config returned output in an unexpected form'
  }
  if $read_error {
    out::message(@("MSG"/L))
      WARN  Couldn't read the Code Manager settings on ${source_name}, so no deploy key was copied to ${target_name} \
      (${read_error}). ${effect} ${unknown_next}
      |- MSG
    return()
  }
  # The task says which node group it read when that group is not named 'PE
  # Master', when it chose between several, or when it could not tell which
  # group is the PE Infrastructure group (names and ids only), and Bolt shows
  # the task's stderr only with --stream. The messages below name "the PE
  # Master node group", so print those notes first, as peadm::migrate does.
  $read_notes = $read['warnings'] ? {
    Array[String[1]] => $read['warnings'],
    default          => [],
  }
  $read_notes.each |$note| {
    out::message("Warning: ${note}")
  }

  $deploy_key = $read['_sensitive'].unwrap['settings']['r10k_private_key']
  if $deploy_key =~ Undef {
    out::message(@("MSG"/L))
      No Code Manager deploy key (r10k_private_key) is set in the PE Master node group on ${source_name}, \
      so none is copied to ${target_name}. A key set elsewhere, such as in Hiera, is not read: \
      copy it by hand if there is one.
      |- MSG
    return()
  }

  # The path is used in commands run as root, so it has to be a file under /
  # with no '..' segment, as peadm::migrate checks it. It also must not hold a
  # control character, a Unicode format character (such as a right-to-left
  # override) or a line or paragraph separator, which would change how the
  # messages below show it.
  # It is not printed when it fails this check, since a key pasted into the
  # setting by mistake would be printed with it.
  unless $deploy_key =~ Pattern[/\A(?!.*\/\.\.(?:\/|\z))\/[^[:cntrl:]\p{Cf}\p{Zl}\p{Zp}]*[^\/[:cntrl:]\p{Cf}\p{Zl}\p{Zp}]\z/] {
    out::message(@("MSG"/L))
      WARN  r10k_private_key on ${source_name} is not an absolute file path (with no '..' segment or control character), \
      so no deploy key was copied to ${target_name}. ${effect} Next: set r10k_private_key on ${source_name} to the key's \
      absolute path, then copy that file to ${target_name} at that path, with the same owner, group and mode.
      |- MSG
    return()
  }

  # stdlib::shell_escape, not shellquote: for a path that has a ' and a !
  # shellquote writes "...\!..." in double quotes, which a shell reads as
  # another path.
  $escaped_key = stdlib::shell_escape($deploy_key)
  $copy_failed = "WARN  Couldn't copy the Code Manager deploy key ${deploy_key} from ${source_name} to ${target_name}"
  $copy_next   = "Next: copy ${deploy_key} from ${source_name} to ${target_name}, with the same owner, group and mode."

  # Bolt hands the plan a command's output as it came, valid UTF-8 or not, and
  # matching or stripping text that is not valid raises: that would fail the
  # plan after the target is provisioned. So every piece of command output is
  # sanitized first (see peadm::sanitize_log_text), here and below.
  #
  # `test -f` exits 1, and prints nothing, when the path is not a file. A
  # failure to run the command (or an exit 1 with a message, such as a refusal
  # from sudo) says nothing about the file, so it is a warning, not a skip.
  $file_check = run_command("test -f ${escaped_key}", $source_target, '_catch_errors' => true).first
  $file_check_text = $file_check['merged_output'] ? {
    String  => peadm::sanitize_log_text($file_check['merged_output'], 1000).strip,
    default => '',
  }
  unless $file_check.ok {
    if $file_check['exit_code'] == 1 and empty($file_check_text) {
      out::message(@("MSG"/L))
        The Code Manager deploy key ${deploy_key} is not a file on ${source_name}, so it is not copied to ${target_name}. \
        Check r10k_private_key on ${source_name}.
        |- MSG
    } else {
      $file_check_output = empty($file_check_text) ? {
        true    => '',
        default => ": ${file_check_text}",
      }
      out::message(@("MSG"/L))
        ${copy_failed} (couldn't check that it is a file on ${source_name}: \
        ${peadm::sanitize_log_text($file_check.error.message, 1000)}${file_check_output}). ${effect} ${copy_next}
        |- MSG
    }
    return()
  }

  # The key's owner, group and mode on the source: PE gives it to pe-puppet, but
  # the plan doesn't assume that. -L, because a key that is a symlink has the
  # attributes of the file it points to, which is what the download copies when
  # Bolt connects as the key's reader (with run-as, Bolt copies the link itself
  # and the download may fail, which is a warning below); without it stat
  # describes the link (always mode 777). stat prints the mode without leading
  # zeros, and UNKNOWN for a name the source can't resolve, which is not a name
  # to pass to chown. The names and the mode are interpolated into a command
  # below, so anything that doesn't match the pattern is rejected.
  $stat = run_command("stat -L -c '%U %G %a' ${escaped_key}", $source_target, '_catch_errors' => true).first
  $stat_line = $stat['stdout'] ? {
    String  => peadm::sanitize_log_text($stat['stdout'], 1000).strip,
    default => '',
  }
  $attributes = $stat_line.match(/\A((?!UNKNOWN )[A-Za-z0-9_][A-Za-z0-9_.@-]*\$?) ((?!UNKNOWN )[A-Za-z0-9_][A-Za-z0-9_.@-]*\$?) ([0-7]{1,4})\z/)
  $stat_text = $stat['merged_output'] ? {
    String  => peadm::sanitize_log_text($stat['merged_output'], 1000).strip,
    default => '',
  }
  $stat_output = empty($stat_text) ? {
    true    => '',
    default => ": ${stat_text}",
  }
  $attributes_error = if !$stat.ok {
    "${peadm::sanitize_log_text($stat.error.message, 1000)}${stat_output}"
  } elsif $attributes =~ Undef {
    # What stat printed holds no secret, and says which name was rejected.
    "stat printed unexpected output: '${stat_line[0, 100]}'"
  }
  if $attributes_error {
    out::message(@("MSG"/L))
      ${copy_failed} (couldn't read its owner, group and mode on ${source_name}: ${attributes_error}). \
      ${effect} ${copy_next}
      |- MSG
    return()
  }
  $owner = $attributes[1]
  $group = $attributes[2]
  $mode  = $attributes[3]

  # Through the Bolt project's downloads directory, as peadm::migrate copies the
  # key between primaries. The local copy keeps the key's own mode (at least
  # 0600), so a key with group or other read bits is private only because the
  # directory is (see peadm::private_download_dir). The local copy is deleted
  # whether or not the copy to the target works.
  $private_error = peadm::private_download_dir('code-manager-key')
  if $private_error {
    out::message(@("MSG"/L))
      ${copy_failed} (couldn't make the Bolt project's downloads/code-manager-key directory private: ${private_error}). \
      ${effect} ${copy_next}
      |- MSG
    return()
  }
  $download = download_file($deploy_key, 'code-manager-key', $source_target, '_catch_errors' => true).first
  if $download.ok {
    # As peadm::install does: the directory may not exist yet.
    $directory = run_command("mkdir -p ${stdlib::shell_escape(dirname($deploy_key))}", $target_target, '_catch_errors' => true).first
    $upload = $directory.ok ? {
      true    => upload_file($download['path'], $deploy_key, $target_target, '_catch_errors' => true).first,
      default => $directory,
    }
    $copy = $upload.ok ? {
      true    => run_command("chown ${owner}:${group} ${escaped_key} && chmod ${mode} ${escaped_key}", $target_target, '_catch_errors' => true).first,
      default => $upload,
    }
    # See peadm::delete_local_file for why this is not file::delete.
    $local_error = peadm::delete_local_file($download['path'])
  } else {
    $copy = $download
    $local_error = undef
  }

  if $copy.ok {
    out::message("Copied the Code Manager deploy key ${deploy_key} from ${source_name} to ${target_name} (owner ${owner}:${group}, mode ${mode}).")
    # The key is on the target, but a secret is left on this machine.
    if $local_error {
      out::message(@("MSG"/L))
        WARN  The Code Manager deploy key ${deploy_key} was copied from ${source_name} to ${target_name}, but its copy \
        ${download['path']} on this machine could not be deleted (${local_error}). Next: delete ${download['path']}.
        |- MSG
    }
  } else {
    # A failed command's error message only gives the exit code; its output
    # says why.
    $copy_text = $copy['merged_output'] ? {
      String  => peadm::sanitize_log_text($copy['merged_output'], 1000).strip,
      default => '',
    }
    $copy_output = empty($copy_text) ? {
      true    => '',
      default => ": ${copy_text}",
    }
    # Bolt's message for a failed file transfer comes from net-scp as binary
    # text, which quotes the path; next to a UTF-8 path with a non-ASCII
    # character Puppet can't join the two, so sanitize it too.
    $copy_error = peadm::sanitize_log_text($copy.error.message, 1000)
    # Where a secret may be left: on the target after a failed copy, or on this
    # machine (a download cut short leaves a partial file whose path the plan
    # does not know).
    $partial = $download.ok ? {
      true    => " The key or its directory may already be on ${target_name}.",
      default => " A partial copy may be left in the Bolt project's downloads/code-manager-key directory: delete it.",
    }
    $local_note = $local_error ? {
      String  => " The copy ${download['path']} on this machine could not be deleted either (${local_error}): delete it yourself.",
      default => '',
    }
    out::message(@("MSG"/L))
      ${copy_failed} (${copy_error}${copy_output}).${partial}${local_note} ${effect} ${copy_next}
      |- MSG
  }
}
